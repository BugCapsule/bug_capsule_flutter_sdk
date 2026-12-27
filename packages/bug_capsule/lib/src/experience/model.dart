import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:pointycastle/digests/sha256.dart';

import '../core/ids.dart';
import 'options.dart';
import 'privacy.dart';

/// Experience Analytics wire model (contract v1 with the run decisions
/// D19–D32: visual media is "recording", never "replay"). Mirrors what the
/// backend's `src/experience/validate.ts` and `recording.ts` accept.
/// Additive: nothing in the capsule or monitoring protocols changes.
abstract final class Ea {
  static const schema = 1;
  static const platform = 'flutter';
  static const sdkName = 'bugcapsule-flutter';

  // Contract §2.1 limits (backend BATCH_LIMITS / RECORDING_LIMITS).
  static const maxEventsPerBatch = 500;
  static const maxEventBytes = 8 * 1024;
  static const maxBatchRawBytes = 1024 * 1024;
  static const maxChunkWireBytes = 1024 * 1024;
  static const maxFramesPerChunk = 20;
  static const maxFrameBytes = 200 * 1024;
  static const maxPropKeys = 50;
  static const maxPropString = 256;
  static const maxScreenKey = 200;
  static const maxElementKey = 200;

  /// Events buffered in memory before they are sealed into a persisted batch.
  static const sealAt = 50;

  /// Events kept while waiting for the project config (nothing leaves the
  /// device meanwhile).
  static const maxPending = 200;

  /// Idle gaps longer than this do not count as active dwell.
  static const idleMs = 30000;

  /// Session-level events kept even when the per-session budget is used up.
  static bool isControl(String type) =>
      type.startsWith('session.') || type.startsWith('identity.');
}

/// Recording states a device may report (backend CLIENT_RECORDING_STATES),
/// plus [budgetExceeded], which is never put on the wire as such.
enum RecordingState {
  recording('recording'),
  recorded('recorded'),
  partial('partial'),
  notSampled('not_sampled'),
  ruleSkipped('rule_skipped'),
  disabled('disabled'),
  consentDenied('consent_denied'),
  unsupportedPlatform('unsupported_platform'),
  uploadFailed('upload_failed'),

  /// Device budget or a server `stop`: reported as `not_sampled` before any
  /// chunk was sent, `partial` after.
  budgetExceeded('budget_exceeded');

  const RecordingState(this.wire);
  final String wire;

  static RecordingState? of(Object? wire) {
    for (final s in values) {
      if (s.wire == wire) return s;
    }
    return null;
  }
}

/// One event (contract §3.1). [seq] and [t] are set when the event enters
/// the session.
class EaEvent {
  EaEvent(this.eventId, this.type, this.mono, this.ts);

  final String eventId;
  final String type;

  /// Session clock source (ms on the engine's monotonic clock).
  final int mono;
  int ts;
  int seq = -1;
  int t = 0;
  String? screenKey;
  String? screenVisitId;
  Map<String, Object?>? element;
  String? layoutRev;
  Map<String, Object?>? pos;
  Map<String, Object?>? view;
  String? errorEventId;
  String? traceId;
  String? capsuleId;
  Map<String, Object?>? props;

  /// An `identity.identify` buffered while the config was pending: the
  /// user it links from its position on (D39). Never serialized.
  String? pendingUser;

  Map<String, Object?> toJson() => {
    'eventId': eventId,
    'seq': seq,
    'type': type,
    't': t,
    'ts': ts,
    'screenKey': ?screenKey,
    'screenVisitId': ?screenVisitId,
    'element': ?element,
    'layoutRev': ?layoutRev,
    'pos': ?pos,
    'view': ?view,
    'errorEventId': ?errorEventId,
    'traceId': ?traceId,
    'capsuleId': ?capsuleId,
    if (props != null && props!.isNotEmpty) 'props': props,
  };

  String json() => jsonEncode(toJson());
}

/// Normalization shared by autocapture and the public API (contract §3.2,
/// §3.5, §3.6). The server applies the same rules again (defense in depth).
/// D66 b: the scrub budget of one event on the calling (UI) isolate. When
/// it is spent the remaining properties are dropped (fail closed), and an
/// event whose screen or element key took longer is dropped.
class EaBudget {
  EaBudget([this.limitMicros = uiMicros]);

  /// 16 ms on the UI isolate (D66 b), when the scrub runs inline.
  static const uiMicros = 16000;

  /// 250 ms off the UI isolate (D68 c): the background isolate, or the
  /// active time of idle-time slices on the web.
  static const backgroundMicros = 250000;

  final int limitMicros;
  final Stopwatch _sw = Stopwatch()..start();

  /// Properties dropped because the budget was spent.
  int dropped = 0;

  bool get spent => _sw.elapsedMicroseconds >= limitMicros;

  /// Time spent so far, in µs (pauses excluded).
  int get elapsedMicros => _sw.elapsedMicroseconds;

  /// D68 c: the time between idle-time slices does not count.
  void pause() => _sw.stop();
  void resume() => _sw.start();
}

abstract final class EaNormalize {
  /// A segment or name carrying a secret (D40, D44, D45, D49; backend
  /// `isSecretSegment`). Decoded by the caller.
  static bool isSecretSegment(String seg) => EaPrivacy.isSecretSegment(seg);

  /// True when [raw] holds a card number in any spelling (D44, D49): any
  /// script's digits, 1–3 separator characters, also behind one or two
  /// percent-encodings.
  static bool containsCard(String raw) =>
      EaPrivacy.hasCardNumber(raw) ||
      EaPrivacy.hasCardNumber(EaPrivacy.percentDecodeTwice(raw));

  /// [raw] with every card number (D44, D49) replaced by `:redacted`,
  /// decoded when an encoding hid one; unchanged when there is none.
  static String redactCards(String raw) {
    var s = raw;
    if (!EaPrivacy.hasCardNumber(s)) {
      final twice = EaPrivacy.percentDecodeTwice(s);
      if (!EaPrivacy.hasCardNumber(twice)) return raw;
      s = twice;
    }
    final out = StringBuffer();
    var at = 0;
    for (final (a, b) in EaPrivacy.cardSpans(s)) {
      out
        ..write(s.substring(at, a))
        ..write(':redacted');
      at = b;
    }
    out.write(s.substring(at));
    return out.toString();
  }

  /// True when the backend's free-text scrubber would change [text].
  static bool looksSensitive(String text) => EaPrivacy.looksSensitive(text);

  static bool isIdLike(String segment) => EaPrivacy.isIdLike(segment);

  static final _propKey = RegExp(r'^[A-Za-z_][A-Za-z0-9_.]{0,63}$');
  static final _eventName = RegExp(r'^[A-Za-z0-9_.:\- ]{1,100}$');
  static final _outcomeName = RegExp(r'^[A-Za-z0-9_.:\-]{1,100}$');
  static final _tag = RegExp(r'^[A-Za-z][A-Za-z0-9_.:-]{0,29}$');
  static final _role = RegExp(r'^[A-Za-z][A-Za-z0-9_-]{0,29}$');
  static const reservedPropKeys = {'value', 'currency', 'step'};

  static bool isEventName(String? name) =>
      name != null && _eventName.hasMatch(name) && name.trim() == name;
  static bool isOutcomeName(String? name) =>
      name != null && _outcomeName.hasMatch(name);
  static bool isPropKey(String key) => _propKey.hasMatch(key);

  static final _templateArg = RegExp(r'\{[^{}/]*\}');

  /// A route or screen name in the backend's canonical form (D46, D47, D50;
  /// `normalizeScreenKey` with `routeMode: native`): URL-shaped routes keep
  /// their path only, plain names keep `#` and `?` as text; every `/`
  /// segment is percent-decoded, NFC, whitespace-collapsed to one space
  /// (never `-`), case kept; secrets become `:redacted`, ids and `{arg}`
  /// placeholders `:id`. Segments the app's own redaction rules ([scrub])
  /// would change become `:redacted` too. The backend re-normalizes it to
  /// the same key. Null when nothing is left.
  static String? screenKey(String? raw, [String Function(String)? scrub]) {
    if (raw == null) return null;
    // D62 f′: cut to 1,024 units before any regex runs.
    final s = EaPrivacy.cutUnits(
      raw,
      EaPrivacy.maxTextUnits,
    ).replaceAll(_templateArg, ':id');
    if (EaPrivacy.collapseSpaces(s).isEmpty) return null;
    final key = EaPrivacy.normalizeScreenKey(s, EaPrivacy.routeModeNative);
    if (scrub == null) return key;
    return key
        .split('/')
        .map(
          (seg) =>
              seg.isEmpty ||
                  seg.startsWith(':') ||
                  _deviceOnce(seg, scrub) == seg
              ? seg
              : ':redacted',
        )
        .join('/');
  }

  static String? tag(String? name) {
    if (name == null) return null;
    final n = cleanTypeName(name);
    final s = n.length > 30 ? n.substring(0, 30) : n;
    return _tag.hasMatch(s) ? s : null;
  }

  static String? role(String? name) {
    if (name == null) return null;
    final s = name.length > 30 ? name.substring(0, 30) : name;
    return _role.hasMatch(s) ? s : null;
  }

  /// `_InkResponseStateWidget` → `InkResponseStateWidget`,
  /// `ValueListenableBuilder<int>` → `ValueListenableBuilder`.
  static String cleanTypeName(String name) {
    var s = name;
    final lt = s.indexOf('<');
    if (lt > 0) s = s.substring(0, lt);
    return s.replaceFirst(RegExp(r'^_+'), '');
  }

  static final _devId = RegExp(r'^[A-Za-z][A-Za-z0-9_.:-]{0,63}$');

  /// A developer key (`ValueKey<String>`, Semantics identifier) as sent:
  /// identifier-shaped values (`checkout_pay`, `cart.item`) are kept; any
  /// value that could be UI text (spaces, punctuation, non-ASCII) or that
  /// carries a secret is replaced by a letter hash, so the text never
  /// leaves the device.
  static String devKey(String prefix, String value) {
    final v = value.trim();
    if (_devId.hasMatch(v) &&
        !isSecretSegment(v) &&
        !containsCard(v) &&
        !looksSensitive(v)) {
      return '$prefix:$v';
    }
    return '$prefix#${letterHash(v)}';
  }

  /// Element keys in the backend's canonical form (`normalizeElementKey`):
  /// cards in any spelling and secret tokens `:redacted`, id-like tokens
  /// `:id`.
  static String? elementKey(String raw) {
    final out = EaPrivacy.normalizeElementKey(raw);
    return out.trim().isEmpty ? null : out;
  }

  /// Free text longer than this is cut before it is scrubbed (cost bound),
  /// then cut again to its field limit after redaction (D49 c).
  static const maxScrubInput = 64 * 1024;

  /// Typed custom properties: ≤ 50 keys matching the key rule; values
  /// String (≤ 256, scrubbed), finite num, bool or null. Sensitive keys and
  /// keys off the allowlist (except value/currency/step) are dropped, never
  /// replaced. Returns the kept props and the dropped keys.
  static (Map<String, Object?>, List<String>) cleanProps(
    Map<String, Object?>? input,
    Set<String> allowlist,
    String Function(String) scrub,
    bool Function(String) isSensitiveKey, {
    EaBudget? budget,
  }) {
    final props = <String, Object?>{};
    final dropped = <String>[];
    if (input == null) return (props, dropped);
    for (final MapEntry(:key, value: raw) in input.entries) {
      if (!keepsKey(key, allowlist, isSensitiveKey, props.length)) {
        dropped.add(key);
        continue;
      }
      // D66 b: once the event's budget is spent, every remaining property
      // is dropped before it is scrubbed (≤ the budget plus one value).
      if (budget != null && budget.spent) {
        dropped.add(key);
        budget.dropped++;
        continue;
      }
      final (ok, v) = cleanValue(raw, scrub);
      if (!ok) {
        dropped.add(key);
        continue;
      }
      props[key] = v;
    }
    return (props, dropped);
  }

  /// Whether the property [key] may be kept when [kept] properties already
  /// are (the key rule, not a sensitive key, on the allowlist or reserved,
  /// under the property limit).
  static bool keepsKey(
    String key,
    Set<String> allowlist,
    bool Function(String) isSensitiveKey,
    int kept,
  ) =>
      isPropKey(key) &&
      !isSensitiveKey(key) &&
      (reservedPropKeys.contains(key) || allowlist.contains(key)) &&
      kept < Ea.maxPropKeys;

  /// One property value as sent, or `(false, null)` when it is dropped.
  static (bool, Object?) cleanValue(
    Object? raw,
    String Function(String) scrub,
  ) {
    switch (raw) {
      case null:
        return (true, null);
      case bool():
        return (true, raw);
      // D49 d: an integer that is a card number is redacted like text.
      case int():
        return (true, EaPrivacy.scrubNumber(raw));
      case double():
        if (!raw.isFinite) return (false, null);
        return (true, EaPrivacy.scrubNumber(raw));
      // N-4/D45: the backend's free-text rules first (cards in any
      // spelling, password-like tokens …), then the app's redactor; both
      // on the whole value, cut afterwards (D49 c). D54: the device
      // redactor never undoes a keep of the shared rules. D53 c: the cut
      // never splits a marker and a cut value is scrubbed again, as the
      // backend's `scrubText` does, so the backend stores it unchanged.
      case String():
        final whole = raw.length > maxScrubInput
            ? raw.substring(0, maxScrubInput)
            : raw;
        return (
          true,
          EaPrivacy.cutWhole(
            deviceScrub(EaPrivacy.scrubText(whole, Ea.maxPropString), scrub),
            Ea.maxPropString,
          ),
        );
      default:
        return (false, null);
    }
  }

  /// D54, D57 e: the device step for a value the shared rules already
  /// scrubbed. [scrub] is the app's device redactor in its Experience form
  /// (`Redactor.scrubTextAfterShared`: every device and app rule except the
  /// old built-in scheme rule; markers left alone). Markers merge, then the
  /// shared rules and the device step alternate until neither changes the
  /// value (at most 4 passes), so what is sent is a backend fixed point and
  /// a second pass changes nothing.
  static String deviceScrub(
    String shared,
    String Function(String) scrub, [
    int max = Ea.maxPropString,
  ]) {
    var out = _deviceOnce(shared, scrub);
    // [shared] is already a fixed point of the shared rules (D53 c): when
    // the device step changed nothing there is nothing to re-check.
    if (out == shared) return out;
    for (var i = 0; i < 3; i++) {
      final again = EaPrivacy.scrubText(out, max);
      final next = again == out ? out : _deviceOnce(again, scrub);
      if (next == out) break;
      out = next;
    }
    return out;
  }

  static String _deviceOnce(String shared, String Function(String) scrub) {
    final out = EaPrivacy.mergeMarkers(scrub(shared));
    if (out == shared || !shared.contains(':redacted')) return out;
    // A device rule that only rewrote `:redacted` as `[REDACTED]` changed
    // nothing that matters.
    return shared.replaceAll(':redacted', EaPrivacy.redacted) == out
        ? shared
        : out;
  }

  /// An element label (D56 d, D57) as the server would store it: dropped
  /// when the shared rules would change it or it holds a marker followed by
  /// more text; then the device step and a cut at 40 units that never splits
  /// a pair or a marker; sent only when the server keeps it unchanged.
  static String? label(String raw, String Function(String) scrub) {
    final text = raw.length > maxScrubInput
        ? raw.substring(0, maxScrubInput)
        : raw;
    if (text.trim().isEmpty) return null;
    final shared = EaPrivacy.safeLabel(text);
    if (shared == null) return null;
    final out = EaPrivacy.cutWhole(deviceScrub(shared, scrub, 40), 40);
    return out.trim().isNotEmpty && EaPrivacy.safeLabel(out) == out
        ? out
        : null;
  }

  /// `<layoutVersion>:<direction>:<orientation>:<widthBucket>` (contract
  /// §3.6), widths in logical pixels.
  static String layoutRev(String version, String direction, int w, int h) {
    final bucket = w < 480
        ? '<480'
        : w < 768
        ? '<768'
        : w < 1024
        ? '<1024'
        : w < 1440
        ? '<1440'
        : '>=1440';
    final v = version.length > 40 ? version.substring(0, 40) : version;
    final s = '$v:$direction:${h >= w ? 'portrait' : 'landscape'}:$bucket';
    return s.length > 64 ? s.substring(0, 64) : s;
  }

  static String layoutVersion(String? v) {
    final s = (v ?? '').replaceAll(RegExp(r'[^A-Za-z0-9._-]'), '');
    return s.length > 40 ? s.substring(0, 40) : s;
  }

  /// 4 decimals in 0..1 (positions and boxes).
  static double unit(double v) {
    if (v.isNaN) return 0;
    return (v.clamp(0.0, 1.0) * 10000).round() / 10000;
  }

  static String sha256Hex(List<int> bytes) {
    final d = SHA256Digest().process(
      bytes is Uint8List ? bytes : Uint8List.fromList(bytes),
    );
    final sb = StringBuffer();
    for (final b in d) {
      sb.write(b.toRadixString(16).padLeft(2, '0'));
    }
    return sb.toString();
  }

  /// FNV-1a 64 of the user id salted with the device id: detects account
  /// switches locally. Never sent; the raw id is never persisted.
  static String identityHash(String userId, String salt) {
    var h = 0xcbf29ce484222325;
    for (final b in utf8.encode('$salt|$userId')) {
      h ^= b;
      h = (h * 0x100000001b3) & 0xFFFFFFFFFFFFFFFF;
    }
    return h.toUnsigned(64).toRadixString(16);
  }

  /// [text] hashed to 8 letters (a–z): stable, and never read as an id by
  /// the SDK or backend normalizers (no digits).
  static String letterHash(String text) {
    final h = BigInt.parse(identityHash(text, 'element'), radix: 16);
    final sb = StringBuffer();
    var v = h;
    final n = BigInt.from(26);
    for (var i = 0; i < 8; i++) {
      sb.writeCharCode(0x61 + (v % n).toInt());
      v = v ~/ n;
    }
    return sb.toString();
  }

  static final uuid = RegExp(
    r'^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$',
  );
  static final _trace = RegExp(r'^[0-9a-f]{32}$');
  static final _capsule = RegExp(r'^[A-Za-z0-9_.:-]{1,100}$');

  /// A monitoring event id as a UUID (32-hex ids get their dashes).
  static String? eventUuid(String? id) {
    if (id == null) return null;
    final v = id.toLowerCase();
    if (uuid.hasMatch(v)) return v;
    if (!_trace.hasMatch(v)) return null;
    return '${v.substring(0, 8)}-${v.substring(8, 12)}-${v.substring(12, 16)}-'
        '${v.substring(16, 20)}-${v.substring(20)}';
  }

  static String? traceId(String? id) =>
      id != null && _trace.hasMatch(id) && id.contains(RegExp('[1-9a-f]'))
      ? id
      : null;

  static String? capsuleId(String? id) =>
      id != null && _capsule.hasMatch(id) ? id : null;

  static String newId() => uuidV4();
}

/// A recording rule from the project (contract §9.2). Conditions this SDK
/// cannot evaluate make the rule invalid (it is ignored, never widened).
class RecordingRule {
  const RecordingRule({
    required this.id,
    required this.action,
    required this.sampleRate,
    this.screenKey,
    this.event,
    this.outcomeName,
    this.outcomeStatus,
    this.error,
    this.freeze,
    this.release,
    this.platform,
  });

  final String id;
  final String action;
  final double sampleRate;
  final String? screenKey;
  final String? event;
  final String? outcomeName;
  final String? outcomeStatus;
  final bool? error;
  final bool? freeze;
  final String? release;
  final String? platform;

  bool get isTrigger =>
      event != null || outcomeName != null || error == true || freeze == true;
}

class EaAutocapture {
  const EaAutocapture({
    this.screens = true,
    this.taps = true,
    this.gestures = true,
    this.scroll = true,
    this.navigation = true,
    this.errors = true,
    this.freezes = true,
  });

  final bool screens;
  final bool taps;
  final bool gestures;
  final bool scroll;
  final bool navigation;
  final bool errors;
  final bool freezes;
}

class EaRemoteRecording {
  const EaRemoteRecording({
    this.enabled = false,
    this.sampleRate = 0,
    this.maskAllText = true,
    this.rules = const [],
    this.bufferSeconds = 30,
    this.maxSessionsPerDevicePerDay = 5,
    this.maxBytesPerSession = 10 * 1024 * 1024,
    this.maxDurationMinutes = 60,
    this.wifiOnly = false,
    this.fps = 2,
    this.quality = 'standard',
  });

  final bool enabled;
  final double sampleRate;
  final bool maskAllText;
  final List<RecordingRule> rules;
  final int bufferSeconds;
  final int maxSessionsPerDevicePerDay;
  final int maxBytesPerSession;
  final int maxDurationMinutes;
  final bool wifiOnly;
  final double fps;
  final String quality;
}

/// The `experience` block of `/v1/sdk/config` (backend
/// `sdkExperienceConfig`). Missing or malformed means off; bad fields fall
/// back to safe values.
class RemoteExperience {
  const RemoteExperience({
    required this.enabled,
    required this.version,
    this.reason,
    this.analyticsSampleRate = 1,
    this.backgroundTimeoutSeconds = 30,
    this.autocapture = const EaAutocapture(),
    this.maxEventsPerSession = 5000,
    this.flushIntervalSeconds = 10,
    this.elementText = false,
    this.identityEnabled = false,
    this.propertyAllowlist = const [],
    this.offlineQueueBytes = 5 * 1024 * 1024,
    this.maxUploadBytesPerDevicePerDay = 20 * 1024 * 1024,
    this.recording = const EaRemoteRecording(),
    this.responseWindowMs = 3000,
  });

  final bool enabled;
  final int version;
  final String? reason;
  final double analyticsSampleRate;
  final int backgroundTimeoutSeconds;
  final EaAutocapture autocapture;
  final int maxEventsPerSession;
  final int flushIntervalSeconds;
  final bool elementText;
  final bool identityEnabled;
  final List<String> propertyAllowlist;
  final int offlineQueueBytes;
  final int maxUploadBytesPerDevicePerDay;
  final EaRemoteRecording recording;

  /// A screen change within this time after a tap is its `ui.response`:
  /// the project's `friction.deadClick` threshold, max(slowMs, deadMs).
  final int responseWindowMs;

  static const _ruleKeys = {
    'screenKey',
    'event',
    'release',
    'platform',
    'error',
    'freeze',
    'outcome',
  };

  static Map<String, Object?> _obj(Object? v) =>
      v is Map ? v.cast<String, Object?>() : const {};
  static bool _bool(Object? v, bool d) => v is bool ? v : d;
  static double _num(Object? v, double d, double lo, double hi) {
    if (v is! num) return d;
    final n = v.toDouble();
    return n.isFinite ? n.clamp(lo, hi).toDouble() : d;
  }

  static String? _str(Object? v, int max) =>
      v is String && v.isNotEmpty && v.length <= max ? v : null;
  static List<String> _strs(Object? v, int max, int len) => v is List
      ? v
            .whereType<String>()
            .where((s) => s.isNotEmpty && s.length <= len)
            .take(max)
            .toList()
      : const [];

  static RecordingRule? _rule(Object? v) {
    final r = _obj(v);
    final id = _str(r['id'], 64);
    if (id == null) return null;
    final action = r['action'];
    if (action != 'record' && action != 'skip') return null;
    final w = _obj(r['when']);
    // A condition this SDK cannot evaluate (urlContains, friction...) must
    // never widen the rule to every session.
    if (w.isEmpty || w.keys.any((k) => !_ruleKeys.contains(k))) return null;
    final outcome = _obj(w['outcome']);
    final rule = RecordingRule(
      id: id,
      action: action as String,
      sampleRate: _num(r['sampleRate'], 1, 0, 1),
      screenKey: _str(w['screenKey'], 200),
      event: _str(w['event'], 100),
      outcomeName: _str(outcome['name'], 100),
      outcomeStatus: _str(outcome['status'], 20),
      error: w['error'] is bool ? w['error'] as bool : null,
      freeze: w['freeze'] is bool ? w['freeze'] as bool : null,
      release: _str(w['release'], 200),
      platform: _str(w['platform'], 20),
    );
    // A condition with an invalid value invalidates the rule.
    final set = [
      rule.screenKey,
      rule.event,
      rule.release,
      rule.platform,
      rule.error,
      rule.freeze,
      rule.outcomeName,
    ].where((x) => x != null).length;
    return set == w.length ? rule : null;
  }

  /// Null (off) when absent or not an object.
  static RemoteExperience? parse(Map<String, Object?>? block) {
    if (block == null) return null;
    final a = _obj(block['analytics']);
    final ac = _obj(a['autocapture']);
    final r = _obj(block['recording']);
    final budgets = _obj(block['budgets']);
    return RemoteExperience(
      enabled: block['enabled'] == true,
      version: _num(block['version'], 0, 0, 2147483647).toInt(),
      reason: _str(block['reason'], 64),
      analyticsSampleRate: _num(a['sampleRate'], 1, 0, 1),
      backgroundTimeoutSeconds: _num(
        a['backgroundTimeoutSeconds'],
        30,
        1,
        7200,
      ).toInt(),
      autocapture: EaAutocapture(
        screens: _bool(ac['screens'], true),
        taps: _bool(ac['taps'], true),
        gestures: _bool(ac['gestures'], true),
        scroll: _bool(ac['scroll'], true),
        navigation: _bool(ac['navigation'], true),
        errors: _bool(ac['errors'], true),
        freezes: _bool(ac['freezes'], true),
      ),
      maxEventsPerSession: _num(
        a['maxEventsPerSession'],
        5000,
        0,
        100000,
      ).toInt(),
      flushIntervalSeconds: _num(a['flushIntervalSeconds'], 10, 1, 300).toInt(),
      elementText: _bool(_obj(block['capture'])['elementText'], false),
      identityEnabled: _bool(_obj(block['identity'])['enabled'], false),
      propertyAllowlist: _strs(block['propertyAllowlist'], 200, 64),
      responseWindowMs: () {
        final dc = _obj(_obj(block['friction'])['deadClick']);
        return max(
          _num(dc['slowMs'], 3000, 100, 60000),
          _num(dc['deadMs'], 3000, 100, 60000),
        ).toInt();
      }(),
      offlineQueueBytes: (_num(budgets['offlineQueueMb'], 5, 0, 100) * 1048576)
          .toInt(),
      maxUploadBytesPerDevicePerDay: _num(
        budgets['maxUploadBytesPerDevicePerDay'],
        20 * 1048576,
        0,
        1024 * 1048576,
      ).toInt(),
      recording: EaRemoteRecording(
        enabled: r['enabled'] == true,
        sampleRate: _num(r['sampleRate'], 0, 0, 1),
        maskAllText: _bool(r['maskAllText'], true),
        rules: [
          for (final x
              in (r['rules'] is List ? r['rules'] as List : const []).take(50))
            ?_rule(x),
        ],
        bufferSeconds: _num(r['bufferSeconds'], 30, 5, 120).toInt(),
        maxSessionsPerDevicePerDay: _num(
          r['maxSessionsPerDevicePerDay'],
          5,
          0,
          1000,
        ).toInt(),
        maxBytesPerSession: _num(
          r['maxBytesPerSession'],
          10 * 1048576,
          0,
          100 * 1048576,
        ).toInt(),
        maxDurationMinutes: _num(
          r['maxDurationMinutes'],
          60,
          1,
          24 * 60,
        ).toInt(),
        wifiOnly: r['uploadOn'] == 'wifi' || r['uploadOn'] == 'unmetered',
        fps: _num(r['fps'], 2, 0.2, 2),
        quality: r['quality'] == 'low' ? 'low' : 'standard',
      ),
    );
  }
}

/// What applies now: `app ∧ remote` for switches, `min` for rates (the
/// existing narrowing rule: the project can only narrow the app).
class EffectiveExperience {
  EffectiveExperience(this.remote, ExperienceOptions app)
    : analyticsRate = _min(app.analyticsSampleRate, remote.analyticsSampleRate),
      recordingAllowed = remote.recording.enabled && app.recordingEnabled,
      recordingRate = _min(
        app.recordingSampleRate,
        remote.recording.sampleRate,
      ),
      autocapture = EaAutocapture(
        screens: remote.autocapture.screens && app.autocaptureScreens,
        taps: remote.autocapture.taps && app.autocaptureTaps,
        gestures: remote.autocapture.gestures && app.autocaptureGestures,
        scroll: remote.autocapture.scroll && app.autocaptureScroll,
        navigation: remote.autocapture.navigation && app.autocaptureScreens,
        errors: remote.autocapture.errors && app.autocaptureErrors,
        freezes: remote.autocapture.freezes && app.autocaptureFreezes,
      ),
      propertyAllowlist = {
        for (final k in remote.propertyAllowlist)
          if (app.propertyAllowlist == null ||
              app.propertyAllowlist!.contains(k))
            k,
      },
      elementText = remote.elementText && app.captureElementText,
      wifiOnly = remote.recording.wifiOnly || app.recordingWifiOnly,
      backgroundTimeoutMs = remote.backgroundTimeoutSeconds * 1000;

  final RemoteExperience remote;
  final double analyticsRate;
  final bool recordingAllowed;
  final double recordingRate;
  final EaAutocapture autocapture;
  final Set<String> propertyAllowlist;
  final bool elementText;

  /// Text is always masked in recordings (D3); there is no unmask.
  final bool maskAllText = true;
  final bool wifiOnly;
  final int backgroundTimeoutMs;

  static double _min(double a, double b) {
    final x = a.isNaN ? 0.0 : a.clamp(0.0, 1.0).toDouble();
    return x < b ? x : b;
  }
}
