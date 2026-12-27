// D68 c: the UI isolate only captures (copies, cuts at 1,024 units,
// enqueues); every scrub runs off it, in a long-lived background isolate on
// native platforms or in idle-time slices between values on the web. Raw
// values live only in memory until scrubbed: nothing raw is persisted or
// sent.
import 'dart:async';
import 'dart:collection';
import 'dart:isolate';

import '../core/redaction.dart';
import 'engine.dart' show EaTarget;
import 'model.dart';
import 'privacy.dart';

/// A string property value longer than [EaPrivacy.maxTextUnits]: the shared
/// rules replace such a value whole (D62 f′) whatever it holds, so its text
/// is not kept.
final class EaOverlong {
  const EaOverlong();
}

/// A property value of a type that is never sent (dropped, as by
/// [EaNormalize.cleanProps]).
final class EaUnsupportedValue {
  const EaUnsupportedValue();
}

/// The capture step: no regex and no scrub, linear in the input.
abstract final class EaCapture {
  static const maxUnits = EaPrivacy.maxTextUnits;

  /// [s] cut to 1,024 units (never splitting a surrogate pair).
  static String cut(String s) => EaPrivacy.cutUnits(s, maxUnits);

  /// The properties that can be kept, in order, with their values copied:
  /// strings over 1,024 units become [EaOverlong], other types than null,
  /// bool, num and String become [EaUnsupportedValue]. Keys off the allowlist
  /// (and not reserved) are only counted: they are dropped without a scrub.
  static (List<(String, Object?)>, int) props(
    Map<String, Object?>? input,
    Set<String> allowlist,
  ) {
    final out = <(String, Object?)>[];
    var skipped = 0;
    if (input == null) return (out, 0);
    for (final MapEntry(:key, value: raw) in input.entries) {
      if (!EaNormalize.reservedPropKeys.contains(key) &&
          !allowlist.contains(key)) {
        skipped++;
        continue;
      }
      final Object? v = switch (raw) {
        null || bool() || int() || double() => raw,
        String() when raw.length > maxUnits => const EaOverlong(),
        String() => raw,
        _ => const EaUnsupportedValue(),
      };
      // An allowlisted key is at most 64 units by the key rule; a longer
      // one is dropped by it whatever its tail holds.
      out.add((key.length > maxUnits ? cut(key) : key, v));
    }
    return (out, skipped);
  }

  /// `text.replaceAll(RegExp(r'\s+'), ' ').trim()` without a regex, cut to
  /// 1,024 units. Null when the collapsed text is longer (such a label is
  /// never sent: the shared rules replace it whole).
  static String? collapsedLabel(String text) {
    final sb = StringBuffer();
    var space = false;
    for (var i = 0; i < text.length; i++) {
      final c = text.codeUnitAt(i);
      if (_isJsSpace(c)) {
        space = true;
        continue;
      }
      if (space) {
        sb.writeCharCode(0x20);
        space = false;
      }
      sb.writeCharCode(c);
    }
    if (space) sb.writeCharCode(0x20);
    final out = sb.toString().trim();
    return out.length > maxUnits ? null : out;
  }

  // `\s` of a non-unicode RegExp.
  static bool _isJsSpace(int c) =>
      c == 0x20 ||
      (c >= 0x09 && c <= 0x0D) ||
      c == 0xA0 ||
      c == 0x1680 ||
      (c >= 0x2000 && c <= 0x200A) ||
      c == 0x2028 ||
      c == 0x2029 ||
      c == 0x202F ||
      c == 0x205F ||
      c == 0x3000 ||
      c == 0xFEFF;
}

/// A tapped control as captured on the UI isolate (D68 c): the developer
/// key candidates, type names and visible text, unscrubbed. [resolve] turns
/// it into the element that [EaInspector.resolve] would have built.
final class EaRawTarget {
  const EaRawTarget({
    required this.keys,
    required this.type,
    required this.path,
    required this.tagType,
    required this.role,
    required this.label,
    required this.box,
    required this.interactive,
    required this.x,
    required this.y,
    this.relX,
    this.relY,
    this.view,
    this.docY,
    this.direction,
    this.repeated = false,
  });

  /// EA-58g (r2-contract v0.16): the control is a lazy list or grid row, or
  /// inside one; its [path] then has `*` for the row step.
  final bool repeated;

  /// `(prefix, value, done)`: a `ValueKey<String>` (`key`) or Semantics
  /// identifier (`id`), trimmed; [done] when value is already the
  /// [EaNormalize.devKey] output (a value over 64 units is always hashed).
  final List<(String, String, bool)> keys;

  /// The control's runtime type, cut to 1,024 units.
  final String type;

  /// The structural path: `(runtime type, index among siblings, siblings)`.
  final List<(String, int, int)> path;
  final String tagType;
  final String? role;

  /// The collapsed visible text (≤ 1,024 units), or null.
  final String? label;
  final Map<String, Object?>? box;
  final bool interactive;
  final double x;
  final double y;
  final double? relX;
  final double? relY;

  /// EA-58 (r2-contract v0.13): the tap's document frame, numbers only:
  /// `{w, h, scrollY, docH}` in logical pixels of the window, and the
  /// touch's document y as a fraction of docH. Null on fixed chrome.
  final Map<String, Object?>? view;
  final double? docY;

  /// EA-58c: `ltr` or `rtl`, the direction of the screen the control is
  /// on when it was touched (never the control's own).
  final String? direction;

  /// The target for [element] with this capture's position and frame.
  EaTarget target(Map<String, Object?> element) => EaTarget(
    element,
    x,
    y,
    relX: relX,
    relY: relY,
    view: view,
    docY: docY,
    direction: direction,
  );

  /// One key candidate as captured.
  static (String, String, bool) keyOf(String prefix, String value) {
    final v = value.trim();
    // `devKey` keeps only identifier-shaped values of ≤ 64 units; any
    // longer one becomes a letter hash of the whole value (no regex).
    return v.length > 64
        ? (prefix, '$prefix#${EaNormalize.letterHash(v)}', true)
        : (prefix, v, false);
  }

  /// The element map, exactly as [EaInspector.resolve] builds it.
  Map<String, Object?> resolve(String Function(String) scrub) {
    String? key;
    for (final (prefix, value, done) in keys) {
      final v = EaNormalize.elementKey(
        done ? value : EaNormalize.devKey(prefix, value),
      );
      if (v != null) {
        key = v;
        break;
      }
    }
    if (key == null) {
      final t = EaNormalize.cleanTypeName(type);
      final sb = StringBuffer();
      for (final (pt, at, n) in path) {
        sb.write(EaNormalize.cleanTypeName(pt));
        if (at == -2) {
          sb.write('.*');
        } else if (n > 1) {
          sb.write('.$at');
        }
        sb.write('/');
      }
      final k = 'type:$t#${EaNormalize.letterHash(sb.toString())}';
      key = EaNormalize.elementKey(k) ?? 'type:$t';
    }
    final element = <String, Object?>{
      'key': key,
      'tag': ?EaNormalize.tag(tagType),
      'role': ?EaNormalize.role(role),
    };
    final text = label;
    if (text != null && text.isNotEmpty) {
      // D56 d, D57: as in EaInspector: sent only when nothing in it was
      // redacted.
      final out = EaNormalize.label(text, scrub);
      if (out != null && out == EaPrivacy.cutWhole(text, 40)) {
        element['label'] = out;
      }
    }
    if (box != null) element['box'] = box;
    element['interactive'] = interactive;
    if (repeated) element['repeated'] = true;
    return element;
  }
}

/// One event's scrub work. [steps] yields between values; the work is
/// identical whichever way it runs.
sealed class EaScrubJob {
  const EaScrubJob();

  Iterable<void> steps(
    String Function(String) scrub,
    bool Function(String) isSensitiveKey,
    EaBudget budget,
  );

  /// The result, after [steps] ran to its end.
  Object? get result;

  /// Runs every step now.
  Object? runNow(
    String Function(String) scrub,
    bool Function(String) isSensitiveKey,
    EaBudget budget,
  ) {
    for (final _ in steps(scrub, isSensitiveKey, budget)) {}
    return result;
  }
}

/// Properties of a `track` or `outcome`. Result: `(props, dropped keys,
/// dropped for the budget)`.
final class EaPropsJob extends EaScrubJob {
  EaPropsJob(this.entries, this.allowlist, this.skipped);
  final List<(String, Object?)> entries;
  final Set<String> allowlist;
  final int skipped;
  (Map<String, Object?>, int, int)? _result;

  @override
  (Map<String, Object?>, int, int)? get result => _result;

  @override
  Iterable<void> steps(
    String Function(String) scrub,
    bool Function(String) isSensitiveKey,
    EaBudget budget,
  ) sync* {
    final props = <String, Object?>{};
    var dropped = skipped;
    for (final (key, raw) in entries) {
      if (!EaNormalize.keepsKey(key, allowlist, isSensitiveKey, props.length)) {
        dropped++;
        continue;
      }
      // Fail closed: once the budget is spent, the rest is dropped unread.
      if (budget.spent) {
        dropped++;
        budget.dropped++;
        continue;
      }
      final (ok, v) = switch (raw) {
        EaUnsupportedValue() => (false, null),
        // Any text over 1,024 units scrubs to the same value.
        EaOverlong() => EaNormalize.cleanValue(_overlong, scrub),
        _ => EaNormalize.cleanValue(raw, scrub),
      };
      if (!ok) {
        dropped++;
      } else {
        props[key] = v;
      }
      yield null;
    }
    _result = (props, dropped, budget.dropped);
  }

  static final _overlong = '\u0000' * (EaPrivacy.maxTextUnits + 1);
}

/// A screen key: [named] (setScreenName) also normalizes the key again, as
/// `newVisit` does. Result: `(key, visit key, over budget)`.
final class EaScreenJob extends EaScrubJob {
  EaScreenJob(this.raw, {required this.named});
  final String raw;
  final bool named;
  (String?, String?, bool)? _result;

  @override
  (String?, String?, bool)? get result => _result;

  @override
  Iterable<void> steps(
    String Function(String) scrub,
    bool Function(String) isSensitiveKey,
    EaBudget budget,
  ) sync* {
    final key = EaNormalize.screenKey(raw, scrub);
    String? visit = key;
    if (named && key != null) {
      yield null;
      visit = EaNormalize.screenKey(key, scrub);
    }
    _result = (key, visit, budget.spent);
  }
}

/// The element of a tap. Result: `(element, over budget)`.
final class EaElementJob extends EaScrubJob {
  EaElementJob(this.target);
  final EaRawTarget target;
  (Map<String, Object?>, bool)? _result;

  @override
  (Map<String, Object?>, bool)? get result => _result;

  @override
  Iterable<void> steps(
    String Function(String) scrub,
    bool Function(String) isSensitiveKey,
    EaBudget budget,
  ) sync* {
    final element = target.resolve(scrub);
    _result = (element, budget.spent);
  }
}

/// Runs scrub jobs off the calling isolate (D68 c).
abstract interface class EaScrubber {
  /// Completes with [job]'s result; with an error when it could not run
  /// (the caller fails closed).
  Future<Object?> run(EaScrubJob job);

  /// Stops the worker; pending jobs fail.
  Future<void> close();
}

/// Native platforms: one long-lived background isolate, jobs in order. The
/// app's [Redactor] is sent once, and again when it changes.
final class EaIsolateScrubber implements EaScrubber {
  EaIsolateScrubber(
    this._redactor, {
    this.budgetMicros = EaBudget.backgroundMicros,
    this.stuckTimeout = stuckAfter,
    this.debugOnSpawn,
  });
  final Redactor Function() _redactor;

  /// The per-event budget (tests lower it).
  final int budgetMicros;

  /// A job unanswered for this long means the isolate is stuck: it is
  /// replaced (its jobs fail closed).
  static const stuckAfter = Duration(seconds: 2);

  /// EA-22n: how long a job may go unanswered before its isolate is killed
  /// and its jobs fail closed, on a timer of its own (no new job needed).
  /// [stuckAfter] unless a test lowers it.
  final Duration stuckTimeout;
  Timer? _watchdog;

  /// EA-22p (R-36-F2), tests only: called with each isolate as soon as it is
  /// spawned, before it gets a job, so a test can listen for its exit.
  final void Function(Isolate isolate)? debugOnSpawn;

  Future<SendPort>? _port;
  final _clock = Stopwatch()..start();
  final _sentAt = <int, Duration>{};
  Isolate? _isolate;
  ReceivePort? _inbox;
  Redactor? _sent;
  var _next = 0;
  final _waiting = <int, Completer<Object?>>{};
  var _closed = false;

  @override
  Future<Object?> run(EaScrubJob job) async {
    if (_closed) throw StateError('scrubber closed');
    _check();
    final port = await (_port ??= _start());
    final r = _redactor();
    if (!identical(r, _sent)) {
      _sent = r;
      port.send(r);
    }
    final id = _next++;
    final c = _waiting[id] = Completer<Object?>();
    _sentAt[id] = _clock.elapsed;
    port.send((id, job, budgetMicros));
    _arm();
    return c.future;
  }

  /// Kills the isolate when its oldest pending job is older than
  /// [stuckTimeout]; otherwise waits until it would be.
  void _check() {
    _watchdog?.cancel();
    _watchdog = null;
    if (_sentAt.isEmpty) return;
    final now = _clock.elapsed;
    if (_sentAt.values.any((t) => now - t >= stuckTimeout)) {
      _isolate?.kill(priority: Isolate.immediate);
      _fail('scrub isolate stuck');
      return;
    }
    _arm();
  }

  void _arm() {
    if (_watchdog != null || _sentAt.isEmpty) return;
    final oldest = _sentAt.values.reduce((a, b) => a < b ? a : b);
    final wait = oldest + stuckTimeout - _clock.elapsed;
    _watchdog = Timer(wait.isNegative ? Duration.zero : wait, _check);
  }

  Future<SendPort> _start() async {
    final inbox = _inbox = ReceivePort();
    final ready = Completer<SendPort>();
    inbox.listen((m) {
      switch (m) {
        case SendPort():
          ready.complete(m);
        case (final int id, final Object? result):
          _sentAt.remove(id);
          _waiting.remove(id)?.complete(result);
        case (final int id, final String error, _):
          _sentAt.remove(id);
          _waiting.remove(id)?.completeError(StateError(error));
        case List():
          // An uncaught error; the exit message follows.
          break;
        case null:
          // The isolate exited: pending jobs fail closed, the next job
          // starts a new one.
          _fail('scrub isolate exited');
      }
    });
    try {
      _isolate = await Isolate.spawn(
        _main,
        inbox.sendPort,
        onExit: inbox.sendPort,
        onError: inbox.sendPort,
        debugName: 'bugcapsule-ea-scrub',
      );
    } catch (e) {
      _port = null;
      inbox.close();
      rethrow;
    }
    debugOnSpawn?.call(_isolate!);
    return ready.future;
  }

  void _fail(String why) {
    _watchdog?.cancel();
    _watchdog = null;
    final pending = _waiting.values.toList();
    _waiting.clear();
    _sentAt.clear();
    for (final c in pending) {
      c.completeError(StateError(why));
    }
    _port = null;
    _sent = null;
    _isolate = null;
    _inbox?.close();
    _inbox = null;
  }

  @override
  Future<void> close() async {
    _closed = true;
    _isolate?.kill(priority: Isolate.immediate);
    _fail('scrubber closed');
  }

  static void _main(SendPort out) {
    final inbox = ReceivePort();
    out.send(inbox.sendPort);
    Redactor? redactor;
    inbox.listen((m) {
      if (m is Redactor) {
        redactor = m;
        return;
      }
      final (int id, EaScrubJob job, int budget) = m as (int, EaScrubJob, int);
      final r = redactor;
      if (r == null) {
        out.send((id, 'no redactor', 0));
        return;
      }
      try {
        final result = job.runNow(
          r.scrubTextAfterShared,
          r.isSensitiveKey,
          EaBudget(budget),
        );
        out.send((id, result));
      } catch (e) {
        out.send((id, 'scrub failed: ${e.runtimeType}', 0));
      }
    });
  }
}

/// The web (no isolates) and fallback: the job runs on the calling isolate
/// one value at a time, waiting for [between] (idle time) after each value.
/// Jobs run in order, one at a time; the budget counts only active time.
final class EaSlicedScrubber implements EaScrubber {
  EaSlicedScrubber(
    this._redactor, {
    Future<void> Function()? between,
    this.budgetMicros = EaBudget.backgroundMicros,
  }) : _between = between ?? (() => Future<void>.delayed(Duration.zero));
  final Redactor Function() _redactor;

  /// The per-event budget of active time (tests lower it).
  final int budgetMicros;
  final Future<void> Function() _between;
  final _jobs = Queue<(EaScrubJob, Completer<Object?>)>();
  var _running = false;
  var _closed = false;

  @override
  Future<Object?> run(EaScrubJob job) {
    if (_closed) return Future.error(StateError('scrubber closed'));
    final c = Completer<Object?>();
    _jobs.add((job, c));
    if (!_running) unawaited(_loop());
    return c.future;
  }

  Future<void> _loop() async {
    _running = true;
    try {
      while (_jobs.isNotEmpty && !_closed) {
        final (job, c) = _jobs.removeFirst();
        try {
          await _between();
          final r = _redactor();
          final budget = EaBudget(budgetMicros);
          for (final _ in job.steps(
            r.scrubTextAfterShared,
            r.isSensitiveKey,
            budget,
          )) {
            budget.pause();
            await _between();
            budget.resume();
          }
          c.complete(job.result);
        } catch (e) {
          c.completeError(e);
        }
      }
    } finally {
      _running = false;
    }
  }

  @override
  Future<void> close() async {
    _closed = true;
    while (_jobs.isNotEmpty) {
      _jobs.removeFirst().$2.completeError(StateError('scrubber closed'));
    }
  }
}
