import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:math';

import 'model.dart';
import 'options.dart';
import 'privacy.dart';
import 'scrub_worker.dart';
import 'store.dart';
import 'transport.dart';

/// The project config as the engine sees it.
class RemoteView {
  const RemoteView({
    required this.fresh,
    required this.fetchedThisSession,
    required this.enabled,
    required this.rejected,
    required this.block,
  });

  final bool fresh;
  final bool fetchedThisSession;

  /// The global capture switch (`enabled`); false = kill switch.
  final bool enabled;

  /// The backend refused the credential.
  final bool rejected;
  final Map<String, Object?>? block;
}

/// What the engine needs from the SDK runtime and the platform (tests pass
/// a fake).
abstract interface class ExperienceHost {
  String get sdkVersion;
  String? get release;
  String get environment;

  /// False when collection (`setCollectionEnabled`) is off, capture is
  /// disabled in the app config, or a replay runs.
  bool collecting();

  /// Null when no backend is configured.
  RemoteView? remote();
  void refreshRemote();
  String? monitoringSid();
  String? traceId();
  String captureDecision();

  /// Safe device context (contract §2.1.2).
  Map<String, Object?> device();

  /// Logical window size and orientation (`{w, h, dpr, orientation}`).
  Map<String, Object?> view();
  String direction();
  String scrub(String text);
  bool isSensitiveKey(String key);

  /// True on an unmetered network, false on a metered one, null unknown.
  Future<bool?> unmetered();
  void log(String message);
}

abstract interface class EaClock {
  int wall();
  int mono();
}

class SystemEaClock implements EaClock {
  final _sw = Stopwatch()..start();
  @override
  int wall() => DateTime.now().millisecondsSinceEpoch;
  @override
  int mono() => _sw.elapsedMilliseconds;
}

/// Timers (tests substitute a manual one).
abstract interface class EaTimers {
  void Function() schedule(Duration delay, void Function() task);
}

class RealEaTimers implements EaTimers {
  @override
  void Function() schedule(Duration delay, void Function() task) {
    final t = Timer(delay, task);
    return t.cancel;
  }
}

class EaConsent {
  const EaConsent(this.analytics, this.recording, this.recordingAnswered);
  final bool analytics;
  final bool recording;
  final bool recordingAnswered;
}

/// The visual recorder (masked frames).
abstract interface class Recorder {
  /// `live` stores chunks; otherwise the last `bufferMs` stay in memory
  /// until [promote].
  void start(bool live);
  void promote();
  void newVisit();

  /// Closes the open chunk now (flush, background).
  void checkpoint();
  void stop();
}

abstract interface class RecorderHost {
  bool get maskAllText;
  int get quality;
  double get fps;
  int get bufferMs;
  String get sessionId;
  int t(int mono);
  String? screenVisitId();
  int nextChunkIndex();

  /// Queues an encoded chunk (gzip JSON); false when recording must stop.
  Future<bool> store(List<int> gzipped);
  bool active();
  void log(String message);
}

typedef RecorderFactory = Recorder? Function(RecorderHost host);

/// Persisted session state (`state.json` → `session`).
class EaSession {
  EaSession({
    required this.id,
    required this.startedAt,
    required this.startMono,
    required this.anonymousId,
    required this.who,
    required this.rate,
    required this.sampled,
    required this.continuationOf,
  });

  final String id;
  final int startedAt;

  /// Session clock origin on this process's monotonic clock (re-anchored
  /// from the wall clock when a session resumes after a process restart).
  int startMono;
  final String anonymousId;
  String? who;
  final double rate;
  final bool sampled;
  final String? continuationOf;
  RecordingState? recState;
  double recRate = 0;
  String? recReason;
  String? lastScreen;
  int nextSeq = 0;

  /// First seq not yet sealed into a persisted batch.
  int sealedNext = 0;
  int events = 0;
  int dropped = 0;
  late int lastActivity = startedAt;
  int? backgroundAt;
  bool ended = false;
  int nextChunk = 0;
  int chunksSent = 0;

  /// Consecutive frames the recorder had to drop in this session (masks
  /// unknown, encode failed); a captured frame resets it. Per session, so a
  /// new session or account never inherits it (D48).
  int framesFailing = 0;

  Map<String, Object?> toJson() => {
    'id': id,
    'startedAt': startedAt,
    'anonymousId': anonymousId,
    'who': who,
    'rate': rate,
    'sampled': sampled,
    'continuationOf': continuationOf,
    'recState': recState?.wire,
    'recRate': recRate,
    'recReason': recReason,
    'lastScreen': lastScreen,
    'sealedNext': sealedNext,
    'events': events,
    'dropped': dropped,
    'lastActivity': lastActivity,
    'backgroundAt': backgroundAt,
    'ended': ended,
    'nextChunk': nextChunk,
    'chunksSent': chunksSent,
  };

  static EaSession? fromJson(Object? raw, int monoNow, int wallNow) {
    if (raw is! Map) return null;
    try {
      final startedAt = (raw['startedAt'] as num).toInt();
      final s = EaSession(
        id: raw['id'] as String,
        startedAt: startedAt,
        startMono: monoNow - (wallNow - startedAt),
        anonymousId: raw['anonymousId'] as String,
        who: raw['who'] as String?,
        rate: (raw['rate'] as num).toDouble(),
        sampled: raw['sampled'] as bool,
        continuationOf: raw['continuationOf'] as String?,
      );
      s
        ..recState = RecordingState.of(raw['recState'])
        ..recRate = (raw['recRate'] as num?)?.toDouble() ?? 0
        ..recReason = raw['recReason'] as String?
        ..lastScreen = raw['lastScreen'] as String?
        ..sealedNext = (raw['sealedNext'] as num?)?.toInt() ?? 0
        ..events = (raw['events'] as num?)?.toInt() ?? 0
        ..dropped = (raw['dropped'] as num?)?.toInt() ?? 0
        ..lastActivity = (raw['lastActivity'] as num?)?.toInt() ?? startedAt
        ..backgroundAt = (raw['backgroundAt'] as num?)?.toInt()
        ..ended = raw['ended'] == true
        ..nextChunk = (raw['nextChunk'] as num?)?.toInt() ?? 0
        ..chunksSent = (raw['chunksSent'] as num?)?.toInt() ?? 0;
      s.nextSeq = s.sealedNext;
      return s;
    } catch (_) {
      return null;
    }
  }
}

class EaScreen {
  EaScreen(this.key, this.visitId, this.source, this.enteredMono, this.override)
    : lastMark = enteredMono;
  final String key;
  final String visitId;
  final String source;
  final int enteredMono;
  final bool override;
  int activeMs = 0;
  int lastMark;
  bool visible = true;
}

/// Element of a ui.* event, resolved on the UI isolate (no text unless
/// allowed).
class EaTarget {
  const EaTarget(
    this.element,
    this.x,
    this.y, {
    this.relX,
    this.relY,
    this.view,
    this.docY,
    this.direction,
  });
  final Map<String, Object?> element;
  final double x;
  final double y;
  final double? relX;
  final double? relY;

  /// EA-58: the document frame of the touch (`{w, h, scrollY, docH}`) and
  /// its document y (0..1); null on fixed chrome.
  final Map<String, Object?>? view;
  final double? docY;

  /// EA-58c: the text direction of the control's screen when it was
  /// touched (r2-contract v0.15).
  final String? direction;
}

class EngineStats {
  /// D66 b, local diagnostic `ea_props_dropped_budget`: properties dropped
  /// because their event's scrub budget was spent.
  int propsDroppedBudget = 0;

  /// Events dropped because their screen or element key took longer than
  /// the budget (`ea_events_dropped_budget`).
  int eventsDroppedBudget = 0;

  /// The local diagnostic counters by name (never sent).
  Map<String, int> get diagnostics => {
    'ea_props_dropped_budget': propsDroppedBudget,
    'ea_events_dropped_budget': eventsDroppedBudget,
  };

  int recorded = 0;
  int sealed = 0;
  int dropped = 0;
  int sent = 0;
  int rejected = 0;
  int purged = 0;
}

/// The Experience Analytics engine: session rules, event pipeline,
/// sampling, consent, kill switch, batching, uploads and recording
/// orchestration. Platform hooks (pointers, routes, frames) live in the
/// Flutter glue; this class is plain Dart so the rules are unit-tested
/// without a device. Event intake is synchronous memory work; disk and
/// network run asynchronously and re-check an epoch after every await, so
/// a purge (consent withdrawn, kill switch) also discards in-flight work.
class ExperienceEngine {
  ExperienceEngine({
    required ExperienceHost host,
    required this.options,
    required this.store,
    required ExperienceTransport? transport,
    required EaClock clock,
    required EaConsent Function() consent,
    EaTimers? timers,
    Random? random,
    RecorderFactory? recorderFactory,
  }) : _host = host,
       _transport = transport,
       _clock = clock,
       _consent = consent,
       _timers = timers ?? RealEaTimers(),
       _random = random ?? Random(),
       _recorderFactory = recorderFactory,
       _layoutVersion = EaNormalize.layoutVersion(options.layoutVersion);

  final ExperienceHost _host;
  final ExperienceOptions options;
  final ExperienceStore store;
  final ExperienceTransport? _transport;
  final EaClock _clock;
  final EaConsent Function() _consent;
  final EaTimers _timers;
  final Random _random;
  final RecorderFactory? _recorderFactory;

  ExperienceState state = ExperienceState.off;
  EffectiveExperience? eff;
  EaSession? session;
  EaScreen? screen;
  final stats = EngineStats();

  /// D66 b: the scrub budget of one event on the calling isolate, in µs.
  int scrubBudgetMicros = EaBudget.uiMicros;

  /// An event whose key took longer than the budget is dropped (D66 b).
  bool overBudget(Stopwatch sw) {
    if (sw.elapsedMicroseconds < scrubBudgetMicros) return false;
    _droppedForBudget();
    return true;
  }

  void _droppedForBudget([String why = 'took longer than the scrub budget']) {
    stats.eventsDroppedBudget++;
    _log('an event was dropped: its key $why');
  }

  // ------------------------------------------- scrub off the UI isolate

  /// D68 c: when set, the values of `track`, `outcome`, screen names and
  /// taps are only captured on the calling isolate (copied, cut at 1,024
  /// units) and scrubbed by this worker within [EaBudget.backgroundMicros]
  /// per event (fail closed, counted). Events wait in memory, in order,
  /// until scrubbed: nothing raw is persisted or sent. Null: scrubbed inline
  /// within [scrubBudgetMicros] (D66 b).
  EaScrubber? scrubber;

  /// Captured events waiting for their scrub, at most (fail closed beyond,
  /// counted).
  static const maxQueuedScrubs = 512;

  final _ops = Queue<_EaOp>();
  var _draining = false;
  var _opsEpoch = 0;
  Completer<void>? _idle;

  /// Captured events waiting for their scrub.
  int get scrubsPending => _ops.length;

  /// A call that arrives while captured events wait for their scrub runs
  /// after them, so events keep their order.
  bool _queued(void Function() again) {
    if (_ops.isEmpty || _draining) return false;
    _ops.add(_EaOp(null, (_, _) => again())..ready = true);
    return true;
  }

  void _scrubThen(
    EaScrubJob job,
    void Function(Object? result, bool failed) apply,
  ) {
    final w = scrubber!;
    if (_ops.length >= maxQueuedScrubs) {
      _droppedForBudget('could not wait: too many events wait for a scrub');
      return;
    }
    final op = _EaOp(job, apply);
    _ops.add(op);
    final ep = _opsEpoch;
    // A worker that does not answer never holds later events back for long:
    // the event fails closed (counted) and the queue moves on.
    w
        .run(job)
        .timeout(scrubTimeout)
        .then(
          (r) {
            if (ep != _opsEpoch) return;
            op
              ..result = r
              ..ready = true;
            _drain();
          },
          onError: (Object e) {
            if (ep != _opsEpoch) return;
            _log('experience scrub failed: $e');
            op
              ..failed = true
              ..ready = true;
            _drain();
          },
        );
  }

  void _drain() {
    if (_draining) return;
    _draining = true;
    try {
      while (_ops.isNotEmpty && _ops.first.ready) {
        final op = _ops.removeFirst();
        try {
          op.apply(op.result, op.failed);
        } catch (e) {
          _log('experience event failed: $e');
        }
      }
    } finally {
      _draining = false;
    }
    if (_ops.isEmpty) {
      final c = _idle;
      _idle = null;
      c?.complete();
    }
  }

  /// Captured, unscrubbed events are discarded (capture stopped).
  void _dropScrubs() {
    _opsEpoch++;
    _ops.clear();
    final c = _idle;
    _idle = null;
    c?.complete();
  }

  /// Completes when every captured event was scrubbed and applied.
  Future<void> whenScrubbed() => _ops.isEmpty
      ? Future<void>.value()
      : (_idle ??= Completer<void>()).future;

  /// The longest one event waits for its scrub before it fails closed.
  Duration scrubTimeout = const Duration(seconds: 2);

  /// How long a flush or shutdown waits for pending scrubs; events still
  /// waiting after it are sealed by a later flush.
  Duration scrubWait = const Duration(seconds: 5);

  Future<void> _awaitScrubs() async {
    if (_ops.isEmpty) return;
    await whenScrubbed().timeout(scrubWait, onTimeout: () {});
  }

  bool _started = false;
  List<EaEvent> _pending = [];
  List<EaEvent> _buffer = [];
  String? _userId;

  /// identify() while not capturing: applied (and emitted) when capture
  /// starts, from the session start on (D39).
  String? _deferredUser;
  String _layoutVersion;
  int _configVersion = 0;
  bool _serverRefused = false;
  bool _haltedPurged = false;
  void Function()? _flushTimer;
  int _lastSessionWrite = 0;

  // Uploads.
  final _failures = [0, 0];
  final _retryAt = [0, 0];
  final _retryTimers = <void Function()?>[null, null];
  int _epoch = 0;

  /// Bumped when only the recording queue is purged (batches unaffected).
  int _chunkEpoch = 0;
  final Set<String> _acked = {};
  Future<void>? _flushing;
  bool _flushAgain = false;

  // Recording.
  Recorder? _recorder;
  int _recStartedAt = 0;
  int _chunkBytes = 0;
  (String, int)? _finishing;

  /// The last tap (seq, mono, visit and, EA-58d, its layout) for
  /// `ui.response` navigation signals.
  (int, int, String?, String?)? _lastTap;

  bool get capturing =>
      state == ExperienceState.active || state == ExperienceState.pending;
  bool get recorderRunning => _recorder != null;
  int get epoch => _epoch;

  void _log(String m) => _host.log(m);

  static const sessionKey = 'session';
  static const anonKey = 'anonymous_id';
  static const ackedKey = 'acked';
  static const recDayKey = 'rec_day';
  static const upDayKey = 'up_day';
  static const backoffBaseMs = 2000;
  static const backoffMaxMs = 5 * 60000;

  /// A tap followed by a screen change within this window got a response.
  /// Before the config is known (same default as the backend).
  static const responseWindowMs = 3000;
  static const recordingMarker = '"recording":{"state":"recording"';
  static const _traced = {
    'error',
    'screen.view',
    'ui.tap',
    'custom',
    'outcome',
    'freeze',
  };

  // --------------------------------------------------------- lifecycle

  void start() {
    if (_started) return;
    _started = true;
    _userId = null; // identify() applies to this process, forward only (D6)
    final acked = store.get(ackedKey);
    if (acked is List) {
      _acked.addAll(acked.whereType<String>().where(EaNormalize.uuid.hasMatch));
    }
    final held = store.get(heldKey);
    if (held is Map) {
      for (final MapEntry(:key, :value) in held.entries) {
        if (key is String && value is List && value.length == 2) {
          final a = value[0];
          final b = value[1];
          if (a is int && b is int) _held[key] = (a, b);
        }
      }
    }
    evaluate();
  }

  /// Re-checks consent, collection, project config and kill switch.
  void evaluate() {
    if (!_started) return;
    final c = _consent();
    if (!c.analytics) return halt(ExperienceState.consentRequired, true);
    if (!_host.collecting()) {
      return halt(ExperienceState.collectionDisabled, true);
    }
    final r = _host.remote();
    if (r == null) return halt(ExperienceState.notConfigured, false);
    // A refusal by the Experience Analytics endpoints holds for this process.
    if (state == ExperienceState.unsupported || _serverRefused) return;
    if (r.rejected || !r.enabled) return halt(ExperienceState.disabled, true);
    // Fail closed: a config fetched in this process, or a cached one within
    // its TTL.
    if (!r.fetchedThisSession && !r.fresh) return _toPending();
    final remote = RemoteExperience.parse(r.block);
    if (remote == null || !remote.enabled) {
      return halt(ExperienceState.disabled, true);
    }
    eff = EffectiveExperience(remote, options);
    if (remote.version > _configVersion) _configVersion = remote.version;
    switch (state) {
      case ExperienceState.active:
        applyRecordingDecision();
      case ExperienceState.sampledOut:
        break;
      default:
        _activate();
    }
  }

  void _toPending() {
    if (capturing) return;
    state = ExperienceState.pending;
    _haltedPurged = false;
  }

  EaSession? _readSession() =>
      EaSession.fromJson(store.get(sessionKey), _clock.mono(), _clock.wall());

  void _writeSession({bool force = true}) {
    final s = session;
    if (s == null) return;
    final now = _clock.wall();
    if (!force && now - _lastSessionWrite < 5000) return;
    _lastSessionWrite = now;
    store.put(sessionKey, s.toJson());
  }

  String anonymousId() {
    final id = store.get(anonKey);
    if (id is String && EaNormalize.uuid.hasMatch(id)) return id;
    final fresh = EaNormalize.newId();
    store.put(anonKey, fresh);
    return fresh;
  }

  void _rotateAnonymousId() => store.put(anonKey, EaNormalize.newId());

  EaSession _newSession({
    required int startedAt,
    required int startMono,
    required String anon,
    String? continuationOf,
  }) {
    final e = eff!;
    return EaSession(
      id: EaNormalize.newId(),
      startedAt: startedAt,
      startMono: startMono,
      anonymousId: anon,
      who: null,
      rate: e.analyticsRate,
      sampled: e.analyticsRate > 0 && _random.nextDouble() < e.analyticsRate,
      continuationOf: continuationOf,
    );
  }

  void _activate() {
    final e = eff;
    if (e == null) return;
    final now = _clock.wall();
    final mono = _clock.mono();
    final prior = _readSession();
    final anon = anonymousId();
    final bg = prior?.backgroundAt;
    final resumable =
        prior != null &&
        !prior.ended &&
        prior.anonymousId == anon &&
        bg != null &&
        now - bg >= 0 &&
        now - bg <= e.backgroundTimeoutMs;
    EaSession s;
    var fresh = false;
    if (resumable) {
      s = prior..backgroundAt = null;
      s.nextSeq = s.sealedNext;
    } else {
      if (prior != null &&
          !prior.ended &&
          prior.sampled &&
          prior.anonymousId == anon) {
        _closeOrphan(prior);
      }
      fresh = true;
      var first = mono;
      var firstWall = now;
      for (final p in _pending) {
        if (p.mono < first) first = p.mono;
        if (p.ts < firstWall) firstWall = p.ts;
      }
      final split =
          prior != null &&
          prior.anonymousId == anon &&
          prior.backgroundAt != null;
      s = _newSession(
        startedAt: firstWall,
        startMono: first,
        anon: anon,
        continuationOf: split ? prior.id : null,
      );
    }
    session = s;
    _writeSession();
    if (!s.sampled) {
      state = ExperienceState.sampledOut;
      _pending = [];
      return;
    }
    state = ExperienceState.active;
    _haltedPurged = false;
    final queued = _pending;
    _pending = [];
    if (fresh) {
      _push(
        base('session.start', s.startMono, s.startedAt)..view = _host.view(),
      );
    }
    final deferred = _deferredUser;
    _deferredUser = null;
    if (deferred != null) _applyIdentify(deferred, null, mono, now);
    // Events buffered before a pending identify are sealed without the
    // user; the identify is emitted at its position (D39).
    for (final e in queued) {
      final user = e.pendingUser;
      if (user == null) {
        _push(e);
      } else {
        _applyIdentify(user, e, e.mono, e.ts);
      }
    }
    applyRecordingDecision();
    _scheduleFlushTimer();
    unawaited(flushNow());
  }

  /// A session the previous process left open: its visit and session end
  /// at its last known activity, so it is not left "in progress".
  void _closeOrphan(EaSession prior) {
    final at = prior.backgroundAt ?? prior.lastActivity;
    final reason = prior.backgroundAt != null ? 'background' : 'abnormal';
    final end =
        base('session.end', prior.startMono + (at - prior.startedAt), at)
          ..props = {'reason': reason}
          ..seq = prior.sealedNext
          ..t = max(0, at - prior.startedAt);
    prior.ended = true;
    unawaited(_sealEvents(prior, [end], _blockFor(prior), _epoch));
    prior.sealedNext++;
  }

  void _scheduleFlushTimer() {
    _flushTimer?.call();
    final every = Duration(seconds: eff?.remote.flushIntervalSeconds ?? 10);
    final ep = _epoch;
    _flushTimer = _timers.schedule(every, () {
      unawaited(flushNow());
      if (ep == _epoch && state == ExperienceState.active) {
        _scheduleFlushTimer();
      }
    });
  }

  /// Stops capture. [purge] also deletes queued batches/chunks and the
  /// session.
  void halt(ExperienceState next, bool purge) {
    if (state == next && (!purge || _haltedPurged)) return;
    _haltedPurged = purge;
    state = next;
    _dropScrubs();
    _flushTimer?.call();
    _flushTimer = null;
    _stopRecorder();
    if (!purge) {
      // A buffered identify still applies when capture comes back.
      for (final p in _pending) {
        if (p.pendingUser != null) _deferredUser = p.pendingUser;
      }
    }
    _pending = [];
    _buffer = [];
    screen = null;
    _lastTap = null;
    if (purge) {
      _purgeLocal();
      session = null;
      store.remove(sessionKey);
      _userId = null;
      _deferredUser = null;
    }
  }

  void _purgeLocal() {
    stats.purged++;
    _epoch++;
    for (var i = 0; i < 2; i++) {
      _failures[i] = 0;
      _retryAt[i] = 0;
      _retryTimers[i]?.call();
      _retryTimers[i] = null;
    }
    _acked.clear();
    _held.clear();
    _finishing = null;
    store.remove(ackedKey);
    store.remove(heldKey);
    unawaited(store.purge());
  }

  /// `stop()`: capture ends, queued data is deleted.
  Future<void> stop() async {
    halt(ExperienceState.off, true);
    _started = false;
    await store.settle();
  }

  /// SDK shutdown: buffered events are sealed (kept for the next launch).
  Future<void> dispose() async {
    _flushTimer?.call();
    _flushTimer = null;
    for (final t in _retryTimers) {
      t?.call();
    }
    _stopRecorder();
    await _awaitScrubs();
    await _sealBuffer();
    state = ExperienceState.off;
    _started = false;
    _epoch++;
    await store.settle();
  }

  /// Consent withdrawn for analytics: stop and delete everything queued.
  void onAnalyticsConsentWithdrawn() {
    halt(ExperienceState.consentRequired, true);
    store.remove(anonKey); // the device id goes too
  }

  /// Consent withdrawn for recording: queued chunks go, analytics continue.
  void onRecordingConsentWithdrawn() {
    purgeChunks();
    applyRecordingDecision();
  }

  void onCollectionDisabled() => halt(ExperienceState.collectionDisabled, true);

  /// `BugCapsule.clearLocalData()`: queues, session and device id go;
  /// capture (if on) restarts fresh. Consent stays.
  Future<void> onLocalDataCleared() async {
    final was = capturing;
    _haltedPurged = false;
    halt(ExperienceState.off, true);
    await store.clear();
    if (was && _started) evaluate();
  }

  // ----------------------------------------------------------- events

  EaEvent base(String type, int mono, int wall) =>
      EaEvent(EaNormalize.newId(), type, mono, wall);

  /// Adds an event from autocapture or the API (null when not capturing).
  EaEvent? add(EaEvent e) {
    if (!capturing) return null;
    final sc = screen;
    if (sc != null &&
        e.screenKey == null &&
        e.type != 'session.start' &&
        e.type != 'session.end') {
      e
        ..screenKey = sc.key
        ..screenVisitId = sc.visitId;
    }
    // A ui event needs a screen (validator).
    if (e.type.startsWith('ui.') && e.screenKey == null) return null;
    if (e.type.startsWith('ui.') || e.type == 'screen.view') {
      e.layoutRev ??= _layoutRev();
    }
    if (e.traceId == null && _traced.contains(e.type)) {
      e.traceId = EaNormalize.traceId(_host.traceId());
    }
    if (utf8.encode(e.json()).length > Ea.maxEventBytes - 200) {
      e.props = null;
      e.element = e.element == null
          ? null
          : (Map.of(e.element!)..remove('label'));
      if (utf8.encode(e.json()).length > Ea.maxEventBytes - 200) {
        stats.dropped++;
        return null;
      }
    }
    if (state == ExperienceState.pending) {
      if (_pending.length < Ea.maxPending) {
        _pending.add(e);
      } else {
        stats.dropped++;
      }
      return e;
    }
    _push(e);
    return e;
  }

  void _push(EaEvent e) {
    final s = session;
    if (s == null || state != ExperienceState.active) return;
    final maxEvents = eff?.remote.maxEventsPerSession ?? 5000;
    if (s.events >= maxEvents && !Ea.isControl(e.type)) {
      s.dropped++;
      stats.dropped++;
      return;
    }
    s.events++;
    e
      ..seq = s.nextSeq++
      ..t = max(0, e.mono - s.startMono);
    if (e.type != 'app.lifecycle' &&
        e.type != 'session.end' &&
        e.type != 'freeze' &&
        e.type != 'error') {
      s.lastActivity = max(s.lastActivity, e.ts);
      _writeSession(force: false);
    }
    _buffer.add(e);
    stats.recorded++;
    if (_buffer.length >= Ea.sealAt) unawaited(flushNow());
  }

  String _layoutRev([String? direction]) {
    final v = _host.view();
    final w = (v['w'] as num?)?.toInt() ?? 0;
    final h = (v['h'] as num?)?.toInt() ?? 0;
    return EaNormalize.layoutRev(
      _layoutVersion,
      direction ?? _host.direction(),
      w,
      h,
    );
  }

  void setLayoutVersion(String? v) {
    if (_queued(() => setLayoutVersion(v))) return;
    _layoutVersion = EaNormalize.layoutVersion(v);
  }

  /// Session block of a batch: a snapshot, so a later identify/reset never
  /// changes whom earlier events belong to.
  Map<String, Object?> _blockFor(EaSession s) {
    final c = _consent();
    final st = s.recState ?? RecordingState.disabled;
    return {
      'id': s.id,
      'startedAt': s.startedAt,
      'anonymousId': s.anonymousId,
      // Linked to a person only when the project turned identity on (backend
      // default off) and only forward (D6).
      if (_userId != null &&
          eff?.remote.identityEnabled == true &&
          identical(session, s))
        'userId': _userId,
      if (EaNormalize.uuid.hasMatch(_host.monitoringSid() ?? ''))
        'monitoringSid': _host.monitoringSid()!.toLowerCase(),
      'sampling': {
        'analytics': {
          'rate': s.rate.clamp(0.000001, 1.0),
          'reason': 'sampled_in',
        },
        'recording': {
          'state': _wireRecording(s, st).wire,
          'rate': s.recRate.clamp(0.0, 1.0),
          'reason': ?s.recReason,
        },
        'capsule': {'decision': _host.captureDecision()},
      },
      'consent': {
        'analytics': 'granted',
        'recording': c.recording
            ? 'granted'
            : c.recordingAnswered
            ? 'denied'
            : 'unknown',
      },
      'device': _host.device(),
      if (_configVersion > 0) 'configVersion': _configVersion,
      'continuationOf': ?s.continuationOf,
    };
  }

  /// The server alone sets `budget_exceeded`.
  /// Frames dropped in a row before a live session reports missing media.
  static const framesFailingLimit = 10;

  /// Sessions whose server state may be `unsupported_platform` (a batch
  /// saying so was sealed): the server refuses their chunks (403
  /// `recording_not_active`) until a later batch re-reports `recording`.
  /// Value: (createdMs, n) of the newest such batch. Chunks wait (D48).
  final Map<String, (int, int)> _held = {};
  static const heldKey = 'held';

  bool _chunksAllowed(String sessionId) =>
      _acked.contains(sessionId) && !_held.containsKey(sessionId);

  void _saveHeld() => store.put(heldKey, {
    for (final MapEntry(:key, :value) in _held.entries)
      key: [value.$1, value.$2],
  });

  RecordingState _wireRecording(EaSession s, RecordingState st) {
    if (st == RecordingState.budgetExceeded) {
      return s.chunksSent > 0
          ? RecordingState.partial
          : RecordingState.notSampled;
    }
    // Recording on paper but no frames come out: say so instead of
    // `recording` (missing reason on the server).
    if (st == RecordingState.recording &&
        identical(session, s) &&
        s.framesFailing >= framesFailingLimit) {
      return s.nextChunk > 0
          ? RecordingState.partial
          : RecordingState.unsupportedPlatform;
    }
    return st;
  }

  String _batchJson(
    Map<String, Object?> block,
    List<EaEvent> events,
    int dropped,
  ) {
    final head = jsonEncode({
      'schema': Ea.schema,
      'sentAt': 0,
      'sdk': {'name': Ea.sdkName, 'version': _cut(_host.sdkVersion, 50)},
      'platform': Ea.platform,
      if (_host.release != null) 'release': _cut(_host.release!, 200),
      'environment': _cut(_host.environment, 64),
      // D46: screen keys are Flutter route names / screen names, already in
      // the backend's canonical form.
      'routeMode': EaPrivacy.routeModeNative,
      if (dropped > 0) 'dropped': dropped,
      'session': block,
    });
    final sb = StringBuffer(head.substring(0, head.length - 1))
      ..write(',"events":[');
    for (var i = 0; i < events.length; i++) {
      if (i > 0) sb.write(',');
      sb.write(events[i].json());
    }
    sb.write(']}');
    return sb.toString();
  }

  static String _cut(String s, int n) => s.length > n ? s.substring(0, n) : s;

  QueueLimits _batchLimits() {
    final remoteBytes = eff?.remote.offlineQueueBytes;
    return QueueLimits(
      options.queueMaxBatches.clamp(1, 10000),
      remoteBytes != null && remoteBytes > 0
          ? min(options.queueMaxBytes, remoteBytes)
          : options.queueMaxBytes,
      options.queueMaxAge.inMilliseconds,
    );
  }

  QueueLimits _chunkLimits() => QueueLimits(
    options.chunkQueueMaxCount.clamp(1, 1000),
    options.chunkQueueMaxBytes,
    options.chunkQueueMaxAge.inMilliseconds,
  );

  /// Writes [events] of [s] as persisted batches (≤ 500 events, ≤ 1 MiB).
  Future<void> _sealEvents(
    EaSession s,
    List<EaEvent> events,
    Map<String, Object?> block,
    int ep,
  ) async {
    var i = 0;
    while (i < events.length) {
      var bytes = 0;
      var n = 0;
      final jsons = <String>[];
      while (i + n < events.length &&
          n < Ea.maxEventsPerBatch &&
          bytes < Ea.maxBatchRawBytes - Ea.maxEventBytes) {
        final j = events[i + n].json();
        jsons.add(j);
        bytes += j.length + 1;
        n++;
      }
      final slice = events.sublist(i, i + n);
      i += n;
      if (ep != _epoch) return; // purged meanwhile
      final dropped = s.dropped;
      s.dropped = 0;
      final body = utf8.encode(_batchJson(block, slice, dropped));
      final r = await store.enqueue(
        QueueKind.batch,
        s.id,
        body,
        _batchLimits(),
        events: slice.length,
        carried: dropped,
      );
      if (ep != _epoch) return;
      if (r.kept) stats.sealed += slice.length;
      final rec = r.record;
      if (rec != null && _saysMissing(block)) {
        // Chunks of this session wait for a batch sealed after this one
        // that re-reports `recording` (D48).
        _held[s.id] = (rec.createdMs, rec.n);
        _saveHeld();
      }
      // Queue bounds hit (offline too long): the oldest went; their count
      // travels in the next batch of their own session.
      _chargeLoss(r, also: s);
      s.sealedNext = max(s.sealedNext, slice.last.seq + 1);
    }
  }

  static bool _saysMissing(Map<String, Object?> block) {
    final sampling = block['sampling'];
    final rec = sampling is Map ? sampling['recording'] : null;
    return rec is Map &&
        rec['state'] == RecordingState.unsupportedPlatform.wire;
  }

  /// States the server takes chunks in (backend `ACCEPTING`).
  static final _accepting = RegExp(
    r'"recording":\{"state":"(?:recording|recorded|partial|upload_failed)"',
  );

  /// Counts lost events and reports them with the session they belong to:
  /// the current one, or [also] (a session still sealing). Losses of an
  /// ended session can no longer be reported and only count locally.
  void _chargeLoss(QueueLoss r, {EaSession? also}) {
    stats.dropped += r.events;
    r.bySession.forEach((id, n) {
      final cur = session;
      if (cur != null && cur.id == id) {
        cur.dropped += n;
      } else if (also != null && also.id == id && !also.ended) {
        also.dropped += n;
      }
    });
  }

  /// Seals the buffered events now.
  Future<void> _sealBuffer() async {
    final s = session;
    if (s == null || _buffer.isEmpty) return;
    final items = _buffer;
    _buffer = [];
    await _sealEvents(s, items, _blockFor(s), _epoch);
    if (identical(session, s)) _writeSession();
  }

  // ----------------------------------------------------------- uploads

  /// Seals and uploads both queues. Calls arriving during a flush run one
  /// more flush afterwards.
  Future<void> flushNow() {
    final running = _flushing;
    if (running != null) {
      _flushAgain = true;
      return running;
    }
    final f = _flushing = () async {
      try {
        await _awaitScrubs();
        do {
          _flushAgain = false;
          await _flushOnce();
        } while (_flushAgain && state == ExperienceState.active);
      } catch (e) {
        _log('experience flush failed: $e');
      } finally {
        _flushing = null;
      }
    }();
    return f;
  }

  Future<void> _flushOnce() async {
    if (state != ExperienceState.active) return;
    _recorder?.checkpoint();
    await _sealBuffer();
    await _upload(QueueKind.batch);
    if (_acked.isNotEmpty) await _upload(QueueKind.chunk);
  }

  /// Frames come out again after a run of dropped ones: the batch that
  /// re-reports `recording` goes first, then the held chunks (D48).
  void _framesResumed(EaSession s) {
    if (!identical(session, s)) return;
    if (_buffer.isNotEmpty) unawaited(flushNow());
  }

  Future<bool> _uploadAllowed(QueueKind kind) async {
    if (state != ExperienceState.active) return false;
    final c = _consent();
    if (!c.analytics || !_host.collecting()) return false;
    final r = _host.remote();
    if (r == null || r.rejected || !r.enabled) return false;
    if (kind == QueueKind.chunk) {
      if (_acked.isEmpty || !c.recording) return false;
      final e = eff;
      if (e == null) return false;
      // The device budget applies to recordings; analytics stay complete.
      if (_uploadedToday() >= e.remote.maxUploadBytesPerDevicePerDay) {
        return false;
      }
      if (e.wifiOnly && await _host.unmetered() != true) return false;
    }
    return true;
  }

  /// One upload pass per queue at a time (a retry timer and a flush can
  /// both ask); a request during a pass runs one more pass after it.
  final _uploading = <Future<void>?>[null, null];
  final _uploadAgain = [false, false];

  Future<void> _upload(QueueKind kind) {
    final idx = kind.index;
    final running = _uploading[idx];
    if (running != null) {
      _uploadAgain[idx] = true;
      return running;
    }
    late final Future<void> pass;
    pass = () async {
      try {
        do {
          _uploadAgain[idx] = false;
          await _uploadPass(kind);
        } while (_uploadAgain[idx]);
      } finally {
        if (identical(_uploading[idx], pass)) _uploading[idx] = null;
      }
    }();
    return _uploading[idx] = pass;
  }

  Future<void> _uploadPass(QueueKind kind) async {
    final t = _transport;
    if (t == null) return;
    final idx = kind.index;
    if (_retryAt[idx] > _clock.wall()) return;
    final ep = _epoch;
    final cep = _chunkEpoch;
    bool stale() =>
        ep != _epoch || (kind == QueueKind.chunk && cep != _chunkEpoch);
    final lost = await store.expire(
      kind,
      kind == QueueKind.batch ? _batchLimits() : _chunkLimits(),
    );
    if (stale()) return;
    _chargeLoss(lost);
    for (final rec in store.list(kind)) {
      if (stale() || !await _uploadAllowed(kind)) return;
      if (stale()) return;
      if (kind == QueueKind.chunk && !_chunksAllowed(rec.sessionId)) continue;
      List<int> body;
      try {
        body = await rec.read();
      } catch (_) {
        await store.delete(rec);
        continue;
      }
      if (stale()) return;
      EaSendResult result;
      try {
        result = kind == QueueKind.batch
            ? await t.sendBatch(
                withSentAt(body, _clock.wall(), _attempts[rec.file.path] ?? 1),
              )
            : await t.sendChunk(body);
      } catch (e) {
        result = EaRetry('$e');
      }
      if (stale()) return; // purged while in flight: forget the result
      switch (result) {
        case EaRetry(:final retryAfter):
          _failures[idx]++;
          if (kind == QueueKind.batch) {
            if (_attempts.length > 1000) _attempts.clear();
            _attempts.update(rec.file.path, (n) => n + 1, ifAbsent: () => 2);
          }
          final exp = min(
            backoffMaxMs,
            backoffBaseMs * (1 << min(_failures[idx] - 1, 16)),
          );
          var delay = (exp * (0.8 + _random.nextDouble() * 0.4)).round();
          final ra = retryAfter?.inMilliseconds;
          if (ra != null && ra > delay) delay = ra;
          _retryAt[idx] = _clock.wall() + delay;
          _retryTimers[idx]?.call();
          _retryTimers[idx] = _timers.schedule(
            Duration(milliseconds: delay),
            () {
              _retryTimers[idx] = null;
              if (!stale()) unawaited(_retryUpload(kind));
            },
          );
          return;
        case EaDisabled() || EaUnsupported():
          _onRefused(kind, result);
          return;
        case EaOk() || EaRejected():
          _attempts.remove(rec.file.path);
          _failures[idx] = 0;
          _retryAt[idx] = 0;
          await store.delete(rec);
          if (stale()) return;
          _onResult(kind, rec, body, result);
      }
    }
  }

  Future<void> _retryUpload(QueueKind kind) async {
    await _upload(kind);
    if (kind == QueueKind.batch && _acked.isNotEmpty) {
      await _upload(QueueKind.chunk);
    }
  }

  void _onRefused(QueueKind kind, EaSendResult result) {
    final unsupported = result is EaUnsupported;
    if (kind == QueueKind.chunk) {
      // Recording refused (project recording off): analytics continue.
      endRecording(
        unsupported
            ? RecordingState.unsupportedPlatform
            : (session?.chunksSent ?? 0) > 0
            ? RecordingState.partial
            : RecordingState.disabled,
      );
      purgeChunks();
      return;
    }
    if (unsupported) {
      _log(
        'this backend has no Experience Analytics (404); off for this process, '
        'queued data kept',
      );
      halt(ExperienceState.unsupported, false);
      return;
    }
    _log(
      'the backend refused Experience Analytics (403 capture_disabled); '
      'capture stopped and the queue deleted',
    );
    _serverRefused = true;
    halt(ExperienceState.disabled, true);
    _host.refreshRemote();
  }

  void _onResult(
    QueueKind kind,
    QueueRecord rec,
    List<int> body,
    EaSendResult result,
  ) {
    if (result is EaRejected) {
      stats.rejected++;
      if (kind == QueueKind.chunk && result.code == 'quota_exceeded') {
        endRecording(RecordingState.budgetExceeded);
        purgeChunks();
      }
      return;
    }
    final json = (result as EaOk).json;
    final sess = json['session'];
    final directive = sess is Map ? sess['recording'] : null;
    if (kind == QueueKind.chunk) {
      if (session?.id == rec.sessionId) session!.chunksSent++;
      _addUploaded(rec.size);
      if (directive == 'stop' &&
          session?.recState == RecordingState.recording) {
        endRecording(RecordingState.budgetExceeded);
        purgeChunks();
      }
      return;
    }
    stats.sent++;
    final rejected = json['rejected'];
    if (rejected is List) stats.rejected += rejected.length;
    final held = _held[rec.sessionId];
    if (held != null &&
        (rec.createdMs > held.$1 ||
            (rec.createdMs == held.$1 && rec.n > held.$2)) &&
        _accepting.hasMatch(utf8.decode(body, allowMalformed: true))) {
      // Batches go in order: the server has seen the missing-media batch
      // and now this one saying `recording` again. Held chunks may go.
      _held.remove(rec.sessionId);
      _saveHeld();
      unawaited(_upload(QueueKind.chunk));
    }
    // The server accepts chunks once a batch told it this session is
    // recording (contract §2.2).
    if (directive != 'stop' &&
        json['reason'] != 'consent_denied' &&
        utf8.decode(body, allowMalformed: true).contains(recordingMarker)) {
      _acked.add(rec.sessionId);
      while (_acked.length > 20) {
        _acked.remove(_acked.first);
      }
      store.put(ackedKey, _acked.toList());
    }
    if (directive == 'stop' && session?.recState == RecordingState.recording) {
      // Server directive (e.g. project recording budget used up).
      endRecording(
        (session?.chunksSent ?? 0) > 0
            ? RecordingState.partial
            : RecordingState.budgetExceeded,
      );
      purgeChunks();
    }
    final v = json['configVersion'];
    if (v is int && v > _configVersion) {
      _configVersion = v;
      _host.refreshRemote();
    }
  }

  /// Milliseconds until the next retry of [kind] (0 when not backing off).
  int backoffMs(QueueKind kind) => max(0, _retryAt[kind.index] - _clock.wall());

  /// Batch bodies are stored with `"sentAt":0`; the send time is written in
  /// at upload (contract §3.3).
  /// Send attempts per queued batch file in this process (`attempt` on the
  /// wire; it restarts at 1 after a process restart, `sentAt` is new on
  /// every attempt either way).
  final Map<String, int> _attempts = {};

  static List<int> withSentAt(List<int> body, int sentAt, [int attempt = 1]) {
    final s = utf8.decode(body);
    final head = attempt > 1
        ? '"sentAt":$sentAt,"attempt":${min(attempt, 10000)},'
        : '"sentAt":$sentAt,';
    return utf8.encode(s.replaceFirst('"sentAt":0,', head));
  }

  // ----------------------------------------------------------- screens

  void _accrue(int at) {
    final sc = screen;
    if (sc == null) return;
    if (sc.visible) sc.activeMs += (at - sc.lastMark).clamp(0, Ea.idleMs);
    sc.lastMark = at;
  }

  /// Marks user activity for active dwell.
  void activity(int mono) {
    if (_queued(() => activity(mono))) return;
    _accrue(mono);
  }

  /// Ends the current visit (screen.leave) and starts a new one
  /// (screen.view). [navKind] null: no `nav.change` (initial screen).
  void newVisit(
    String rawKey,
    String source,
    String? navKind,
    int mono,
    int wall, {
    bool override = false,
  }) {
    if (!capturing) return;
    if (eff != null && !eff!.autocapture.screens && !override) return;
    if (scrubber != null) {
      _scrubThen(EaScreenJob(EaCapture.cut(rawKey), named: false), (r, bad) {
        final (key, _, over) = bad ? (null, null, true) : r! as _ScreenResult;
        if (over) return _droppedForBudget(bad ? 'could not be scrubbed' : '');
        if (key == null || !capturing) return;
        if (eff != null && !eff!.autocapture.screens && !override) return;
        _visit(key, source, navKind, mono, wall, override);
      });
      return;
    }
    _newVisitInline(rawKey, source, navKind, mono, wall, override);
  }

  void _newVisitInline(
    String rawKey,
    String source,
    String? navKind,
    int mono,
    int wall,
    bool override,
  ) {
    if (!capturing) return;
    if (eff != null && !eff!.autocapture.screens && !override) return;
    final sw = Stopwatch()..start();
    final key = EaNormalize.screenKey(rawKey, _host.scrub);
    if (key == null || overBudget(sw)) return;
    _visit(key, source, navKind, mono, wall, override);
  }

  void _visit(
    String key,
    String source,
    String? navKind,
    int mono,
    int wall,
    bool override,
  ) {
    final prev = screen;
    if (prev != null && prev.key == key && !override) return;
    if (prev != null) {
      final tap = _lastTap;
      if (tap != null &&
          tap.$3 == prev.visitId &&
          mono - tap.$2 >= 0 &&
          mono - tap.$2 <= (eff?.remote.responseWindowMs ?? responseWindowMs)) {
        // The tap that led here got a response (input to dead-tap detection).
        add(
          // EA-58d: in the layout of the tap it answers, not of the screen
          // being opened.
          base('ui.response', mono, wall)
            ..layoutRev = tap.$4
            ..props = {
              'forSeq': tap.$1,
              'kind': 'navigation',
              'afterMs': mono - tap.$2,
            },
        );
      }
      _lastTap = null;
      if (navKind != null && eff?.autocapture.navigation != false) {
        add(
          base('nav.change', mono, wall)
            ..props = {'from': prev.key, 'to': key, 'kind': navKind},
        );
      }
      _leave(prev, false, mono, wall);
    }
    screen = EaScreen(key, EaNormalize.newId(), source, mono, override);
    add(
      base('screen.view', mono, wall)
        ..view = _host.view()
        ..props = {'source': source},
    );
    final s = session;
    if (s != null) {
      s.lastScreen = key;
      _writeSession();
    }
    _recorder?.newVisit();
    _recordingTrigger(screenKey: key);
  }

  /// EA-58d: recomputes the layout of the current visit's `screen.view`
  /// while it is still unsent. A pushed page is built a frame after its
  /// route event, so its own `Directionality` is known only then.
  void refreshScreenLayout() {
    if (_queued(refreshScreenLayout)) return;
    final sc = screen;
    if (sc == null || !capturing) return;
    for (final list in [_buffer, _pending]) {
      for (final e in list.reversed) {
        if (e.type == 'screen.view' && e.screenVisitId == sc.visitId) {
          e.layoutRev = _layoutRev();
          return;
        }
      }
    }
  }

  void _leave(EaScreen sc, bool exit, int mono, int wall) {
    _accrue(mono);
    add(
      base('screen.leave', mono, wall)
        ..screenKey = sc.key
        ..screenVisitId = sc.visitId
        ..props = {'activeMs': sc.activeMs, 'exit': exit},
    );
  }

  /// App override: a pattern like `checkout/payment` (never an id); starts
  /// a new visit.
  void setScreenName(String name, int mono, int wall) {
    if (scrubber != null) {
      if (!capturing) return;
      _scrubThen(EaScreenJob(EaCapture.cut(name), named: true), (r, bad) {
        final (key, visit, over) = bad
            ? (null, null, true)
            : r! as _ScreenResult;
        if (!over && key == null) {
          return _log('setScreenName ignored: empty name');
        }
        if (over) return _droppedForBudget(bad ? 'could not be scrubbed' : '');
        if (screen?.key == key || !capturing || visit == null) return;
        _visit(
          visit,
          'override',
          screen != null ? 'push' : null,
          mono,
          wall,
          true,
        );
      });
      return;
    }
    final sw = Stopwatch()..start();
    final key = EaNormalize.screenKey(name, _host.scrub);
    if (key == null) return _log('setScreenName ignored: empty name');
    if (overBudget(sw)) return;
    if (screen?.key == key) return;
    newVisit(
      key,
      'override',
      screen != null ? 'push' : null,
      mono,
      wall,
      override: true,
    );
  }

  // -------------------------------------------------------- interactions

  /// A logical tap / double tap / long press with its resolved element.
  void interaction(
    String type,
    EaTarget target,
    Map<String, Object?>? props,
    int mono,
    int wall,
  ) {
    if (_queued(() => interaction(type, target, props, mono, wall))) return;
    final e = eff;
    if (e == null && state != ExperienceState.pending) return;
    if (e != null) {
      if (type == 'ui.tap' && !e.autocapture.taps) return;
      if ((type == 'ui.double_tap' || type == 'ui.long_press') &&
          !e.autocapture.gestures) {
        return;
      }
    }
    _accrue(mono);
    final ev = base(type, mono, wall)
      ..element = target.element
      ..pos = {
        'x': EaNormalize.unit(target.x),
        'y': EaNormalize.unit(target.y),
        if (target.relX != null) 'relX': EaNormalize.unit(target.relX!),
        if (target.relY != null) 'relY': EaNormalize.unit(target.relY!),
        if (target.docY != null && target.view != null)
          'docY': EaNormalize.unit(target.docY!),
      };
    // EA-58: the frame the docY is measured in (r2-contract v0.13).
    if (target.docY != null && target.view != null) {
      ev.view = Map.of(target.view!);
    }
    // EA-58c: the direction of the screen the control is on, read when it
    // was touched (never the control's own, never cached).
    final dir = target.direction;
    if (dir == 'ltr' || dir == 'rtl') ev.layoutRev = _layoutRev(dir);
    if (props != null && props.isNotEmpty) ev.props = Map.of(props);
    final added = add(ev);
    if (added != null && type == 'ui.tap' && added.seq >= 0) {
      _lastTap = (added.seq, mono, screen?.visitId, added.layoutRev);
    }
  }

  void swipe(
    double x,
    double y,
    String direction,
    double distance,
    int mono,
    int wall,
  ) {
    if (_queued(() => swipe(x, y, direction, distance, mono, wall))) return;
    if (eff?.autocapture.gestures == false) return;
    _accrue(mono);
    add(
      base('ui.swipe', mono, wall)
        ..pos = {'x': EaNormalize.unit(x), 'y': EaNormalize.unit(y)}
        ..props = {
          'direction': direction,
          'distance': EaNormalize.unit(distance),
        },
    );
  }

  /// [direction]: EA-58c, the text direction of the scrolled widget's
  /// screen.
  void scroll(
    double maxDepth,
    Map<String, Object?> view,
    int mono,
    int wall, {
    String? direction,
  }) {
    if (_queued(
      () => scroll(maxDepth, view, mono, wall, direction: direction),
    )) {
      return;
    }
    if (eff?.autocapture.scroll == false) return;
    _accrue(mono);
    final ev = base('ui.scroll', mono, wall)
      ..view = view
      ..props = {'maxDepth': EaNormalize.unit(maxDepth)};
    if (direction == 'ltr' || direction == 'rtl') {
      ev.layoutRev = _layoutRev(direction);
    }
    add(ev);
  }

  void error({
    String? errorEventId,
    String? traceId,
    String? capsuleId,
    required bool handled,
    required String kind,
    required int mono,
    required int wall,
  }) {
    if (_queued(
      () => error(
        errorEventId: errorEventId,
        traceId: traceId,
        capsuleId: capsuleId,
        handled: handled,
        kind: kind,
        mono: mono,
        wall: wall,
      ),
    )) {
      return;
    }
    if (eff?.autocapture.errors == false) return;
    final ev = base('error', mono, wall)
      ..props = {'handled': handled, 'kind': _cut(kind, 40)}
      ..errorEventId = EaNormalize.eventUuid(errorEventId)
      ..traceId = EaNormalize.traceId(traceId)
      ..capsuleId = EaNormalize.capsuleId(capsuleId);
    add(ev);
    _recordingTrigger(error: true);
  }

  void freeze(int durationMs, String kind, int mono, int wall) {
    if (_queued(() => freeze(durationMs, kind, mono, wall))) return;
    if (eff?.autocapture.freezes == false) return;
    add(
      base('freeze', mono, wall)
        ..props = {'durationMs': durationMs.clamp(0, 3600000), 'kind': kind},
    );
    _recordingTrigger(freeze: true);
  }

  // ----------------------------------------------------------- lifecycle

  void onBackground(int mono, int wall) {
    if (_queued(() => onBackground(mono, wall))) return;
    if (state == ExperienceState.sampledOut) {
      session?.backgroundAt = wall;
      _writeSession();
      return;
    }
    if (state != ExperienceState.active) return;
    add(base('app.lifecycle', mono, wall)..props = {'state': 'background'});
    _accrue(mono);
    screen?.visible = false;
    session?.backgroundAt = wall;
    _writeSession();
    _recorder?.checkpoint();
    unawaited(flushNow());
  }

  /// Back in the foreground: the same session within the background
  /// timeout (an external payment app returns here), else a new one.
  void onForeground(int mono, int wall) {
    if (_queued(() => onForeground(mono, wall))) return;
    final s = session;
    final timeout = eff?.backgroundTimeoutMs ?? 30000;
    switch (state) {
      case ExperienceState.active:
        final bg = s?.backgroundAt;
        if (s != null && bg != null && wall - bg > timeout) {
          _rollover('background', false, mono, wall);
          return;
        }
        s?.backgroundAt = null;
        final sc = screen;
        if (sc != null) {
          sc
            ..visible = true
            ..lastMark = mono;
        }
        if (bg != null) {
          add(
            base('app.lifecycle', mono, wall)..props = {'state': 'foreground'},
          );
        }
        _writeSession();
      case ExperienceState.sampledOut:
        final bg = s?.backgroundAt;
        if (s != null && bg != null && wall - bg > timeout) {
          // A new session gets a new sampling decision.
          session = null;
          store.remove(sessionKey);
          state = ExperienceState.pending;
          evaluate();
        } else {
          s?.backgroundAt = null;
        }
      default:
        evaluate();
    }
  }

  /// Ends the current session (screen.leave + session.end), seals it and
  /// starts a new one.
  void _rollover(String reason, bool newIdentity, int mono, int wall) {
    final old = session;
    final e = eff;
    if (old == null || e == null) return;
    final sc = screen;
    final bgWall = old.backgroundAt;
    final endWall = reason == 'background' && bgWall != null ? bgWall : wall;
    final endMono = reason == 'background' && bgWall != null
        ? mono - (wall - bgWall)
        : mono;
    if (sc != null) {
      _bufferDirect(
        old,
        base('screen.leave', endMono, endWall)
          ..screenKey = sc.key
          ..screenVisitId = sc.visitId
          ..props = {'activeMs': sc.activeMs, 'exit': true},
      );
    }
    _bufferDirect(
      old,
      base('session.end', endMono, endWall)..props = {'reason': reason},
    );
    old.ended = true;
    final items = _buffer;
    _buffer = [];
    final block = _blockFor(old);
    unawaited(_sealEvents(old, items, block, _epoch));
    store.put(sessionKey, old.toJson());
    if (newIdentity) {
      _userId = null;
      _rotateAnonymousId();
    }
    _finishRecording();
    _chunkBytes = 0;
    _lastTap = null;
    final s = _newSession(
      startedAt: wall,
      startMono: mono,
      anon: anonymousId(),
      continuationOf: reason == 'background' ? old.id : null,
    );
    session = s;
    screen = null;
    _writeSession();
    if (!s.sampled) {
      state = ExperienceState.sampledOut;
      return;
    }
    _push(base('session.start', mono, wall)..view = _host.view());
    if (sc != null) {
      _newVisitInline(sc.key, 'initial', null, mono, wall, false);
    }
    applyRecordingDecision();
    unawaited(flushNow());
  }

  void _bufferDirect(EaSession s, EaEvent e) {
    e
      ..seq = s.nextSeq++
      ..t = max(0, e.mono - s.startMono);
    _buffer.add(e);
    stats.recorded++;
  }

  // ------------------------------------------------------------ identity

  /// Links this session (from now on) to [id]; a different user than the
  /// current one starts a new session with a new device id.
  void identify(String id, int mono, int wall) {
    if (id.isEmpty || id.length > 200) {
      return _log('identify ignored: userId must be 1-200 characters');
    }
    if (_queued(() => identify(id, mono, wall))) return;
    if (state == ExperienceState.pending) {
      // Config not known yet: buffered at its position, never stamped on
      // the events before it (D39).
      add(base('identity.identify', mono, wall)..pendingUser = id);
      return;
    }
    if (session == null || state != ExperienceState.active) {
      _deferredUser = id;
      return;
    }
    _applyIdentify(id, null, mono, wall);
  }

  /// Links the active session to [id] from this point on. [buffered] is
  /// the identify event buffered while pending, if any.
  void _applyIdentify(String id, EaEvent? buffered, int mono, int wall) {
    final s = session;
    if (s == null || state != ExperienceState.active) return;
    final who = EaNormalize.identityHash(id, s.anonymousId);
    if (s.who == who) {
      _userId = id;
      return;
    }
    var rolled = false;
    if (s.who != null) {
      // Account switch: the previous user's session ends; nothing carries
      // over.
      _rollover('reset', true, mono, wall);
      rolled = true;
    } else {
      // Linked forward only (D6): events before this call are sealed now,
      // without the user id.
      final items = _buffer;
      _buffer = [];
      if (items.isNotEmpty) {
        unawaited(_sealEvents(s, items, _blockFor(s), _epoch));
      }
    }
    _userId = id;
    final cur = session;
    if (cur == null) return;
    cur.who = EaNormalize.identityHash(id, cur.anonymousId);
    _writeSession();
    if (buffered != null && !rolled) {
      buffered.pendingUser = null;
      _push(buffered);
    } else {
      add(base('identity.identify', mono, wall));
    }
  }

  /// Logout / account switch: ends the session and rotates the device id.
  void reset(int mono, int wall) {
    if (_queued(() => reset(mono, wall))) return;
    if (state != ExperienceState.active || session == null) {
      _userId = null;
      _deferredUser = null;
      // The previous user's buffered events never reach the next one.
      _pending = [];
      store.remove(sessionKey);
      session = null;
      _rotateAnonymousId();
      if (state == ExperienceState.sampledOut) {
        state = ExperienceState.pending;
        evaluate();
      }
      return;
    }
    add(base('identity.reset', mono, wall));
    _rollover('reset', true, mono, wall);
  }

  // ---------------------------------------------------------- custom API

  void track(String name, Map<String, Object?>? props, int mono, int wall) {
    if (!EaNormalize.isEventName(name)) {
      return _log('track ignored: invalid event name');
    }
    // The backend rejects names that carry a secret; never send them.
    if (EaNormalize.looksSensitive(name)) {
      return _log(
        'track ignored: the event name looks like it carries a secret',
      );
    }
    if (!capturing) return;
    if (scrubber != null) {
      return _propsThen(props, 'track', (clean, trace) {
        add(
          base('custom', mono, wall)
            ..props = (clean..['name'] = name)
            ..traceId = trace,
        );
        _recordingTrigger(event: name);
      });
    }
    final clean = _clean(props, 'track')..['name'] = name;
    add(base('custom', mono, wall)..props = clean);
    _recordingTrigger(event: name);
  }

  /// A business outcome seen by the app: always stored untrusted (trusted
  /// ones come from the server API).
  void outcome(
    String name,
    OutcomeStatus status,
    Map<String, Object?>? props,
    int mono,
    int wall,
  ) {
    if (!EaNormalize.isOutcomeName(name)) {
      return _log('outcome ignored: invalid name');
    }
    if (EaNormalize.looksSensitive(name)) {
      return _log('outcome ignored: the name looks like it carries a secret');
    }
    if (!capturing) return;
    if (scrubber != null) {
      return _propsThen(props, 'outcome', (clean, trace) {
        clean
          ..['name'] = name
          ..['status'] = status.wire;
        add(
          base('outcome', mono, wall)
            ..props = clean
            ..traceId = trace,
        );
        _recordingTrigger(outcome: (name, status.wire));
      });
    }
    final clean = _clean(props, 'outcome')
      ..['name'] = name
      ..['status'] = status.wire;
    add(base('outcome', mono, wall)..props = clean);
    _recordingTrigger(outcome: (name, status.wire));
  }

  /// D68 c: captures [props] now; [then] runs, in order, with the scrubbed
  /// properties and the trace current at the call.
  void _propsThen(
    Map<String, Object?>? props,
    String where,
    void Function(Map<String, Object?> clean, String? trace) then,
  ) {
    final allow = eff?.propertyAllowlist ?? const <String>{};
    final (entries, skipped) = EaCapture.props(props, allow);
    final trace = EaNormalize.traceId(_host.traceId());
    _scrubThen(EaPropsJob(entries, allow, skipped), (r, bad) {
      if (!capturing) return;
      final Map<String, Object?> out;
      if (bad) {
        out = <String, Object?>{};
        if (entries.isNotEmpty) {
          stats.propsDroppedBudget += entries.length;
          _log(
            '$where: dropped ${entries.length} properties: they could not '
            'be scrubbed',
          );
        }
      } else {
        final (kept, dropped, budget) = r! as (Map<String, Object?>, int, int);
        _droppedLog(where, dropped, budget);
        out = Map.of(kept);
      }
      out
        ..remove('name')
        ..remove('status')
        ..remove('outcomeKey')
        ..remove('interactive');
      then(out, trace);
    });
  }

  void _droppedLog(String where, int dropped, int budget) {
    if (budget > 0) {
      stats.propsDroppedBudget += budget;
      _log(
        '$where: dropped $budget properties: the event took longer '
        'than its scrub budget',
      );
    }
    if (dropped > budget) {
      _log(
        '$where: dropped ${dropped - budget} properties not '
        'on the allowlist or invalid',
      );
    }
  }

  /// D68 c: a tap captured on the UI isolate ([EaInspector.capture]); its
  /// element is resolved off it, then the event is added in order.
  void interactionCaptured(
    String type,
    EaRawTarget raw,
    Map<String, Object?>? props,
    int mono,
    int wall,
  ) {
    if (!capturing) return;
    final w = scrubber;
    EaTarget target(Map<String, Object?> element) => raw.target(element);
    if (w == null) {
      return interaction(
        type,
        target(raw.resolve(_host.scrub)),
        props,
        mono,
        wall,
      );
    }
    _scrubThen(EaElementJob(raw), (r, bad) {
      final (element, over) = bad
          ? (const <String, Object?>{}, true)
          : r! as (Map<String, Object?>, bool);
      if (over) return _droppedForBudget(bad ? 'could not be scrubbed' : '');
      interaction(type, target(element), props, mono, wall);
    });
  }

  Map<String, Object?> _clean(Map<String, Object?>? props, String where) {
    final budget = EaBudget(scrubBudgetMicros);
    final (out, dropped) = EaNormalize.cleanProps(
      props,
      eff?.propertyAllowlist ?? const {},
      _host.scrub,
      _host.isSensitiveKey,
      budget: budget,
    );
    if (budget.dropped > 0) {
      stats.propsDroppedBudget += budget.dropped;
      _log(
        '$where: dropped ${budget.dropped} properties: the event took longer '
        'than its scrub budget',
      );
    }
    if (dropped.length > budget.dropped) {
      _log(
        '$where: dropped ${dropped.length - budget.dropped} properties not '
        'on the allowlist or invalid',
      );
    }
    out
      ..remove('name')
      ..remove('status')
      ..remove('outcomeKey')
      ..remove('interactive');
    return out;
  }

  // ----------------------------------------------------------- recording

  void _setRec(EaSession s, RecordingState st, double rate, [String? reason]) {
    s
      ..recState = st
      ..recRate = rate
      ..recReason = reason;
    _writeSession();
  }

  /// Decides (once per session) whether it is recorded, then starts or
  /// stops the recorder.
  void applyRecordingDecision() {
    final s = session;
    final e = eff;
    if (s == null || e == null || state != ExperienceState.active) return;
    if (!e.recordingAllowed) {
      _stopRecorder();
      return _setRec(s, RecordingState.disabled, e.recordingRate);
    }
    if (!_consent().recording) {
      if (s.recState == RecordingState.recording) purgeChunks();
      _stopRecorder();
      return _setRec(s, RecordingState.consentDenied, e.recordingRate);
    }
    if (_recorderFactory == null) {
      return _setRec(s, RecordingState.unsupportedPlatform, e.recordingRate);
    }
    final prev = s.recState;
    if (prev != null &&
        prev != RecordingState.disabled &&
        prev != RecordingState.consentDenied &&
        prev != RecordingState.unsupportedPlatform) {
      if (prev == RecordingState.recording) {
        _startRecorder(true);
      } else if (prev == RecordingState.notSampled &&
          _triggerRules().isNotEmpty) {
        _startRecorder(false);
      }
      return;
    }
    final rule = _matchStaticRule();
    if (rule?.action == 'skip') {
      return _setRec(s, RecordingState.ruleSkipped, 0, 'rule:${rule!.id}');
    }
    final rate = rule?.sampleRate ?? e.recordingRate;
    final sampled = rate > 0 && _random.nextDouble() < rate;
    final reason = rule != null ? 'rule:${rule.id}' : 'random';
    if (sampled &&
        !_takeDailySlot(e.remote.recording.maxSessionsPerDevicePerDay)) {
      return _setRec(s, RecordingState.budgetExceeded, rate, reason);
    }
    _setRec(
      s,
      sampled ? RecordingState.recording : RecordingState.notSampled,
      rate,
      reason,
    );
    if (sampled) {
      _startRecorder(true);
    } else if (_triggerRules().isNotEmpty) {
      _startRecorder(false);
    }
  }

  List<RecordingRule> _rules() => eff?.remote.recording.rules ?? const [];
  List<RecordingRule> _triggerRules() =>
      _rules().where((r) => r.action == 'record' && r.isTrigger).toList();

  RecordingRule? _matchStaticRule() {
    for (final r in _rules()) {
      if (r.isTrigger) continue;
      if (r.platform != null && r.platform != Ea.platform) continue;
      if (r.release != null && r.release != _host.release) continue;
      if (r.screenKey != null && r.screenKey != screen?.key) continue;
      return r;
    }
    return null;
  }

  /// A later event may promote a buffered (not sampled) session.
  void _recordingTrigger({
    String? event,
    (String, String)? outcome,
    bool error = false,
    bool freeze = false,
    String? screenKey,
  }) {
    final s = session;
    if (s == null ||
        s.recState != RecordingState.notSampled ||
        _recorder == null) {
      return;
    }
    for (final r in _triggerRules()) {
      final hit =
          (r.event != null && r.event == event) ||
          (r.outcomeName != null &&
              outcome != null &&
              r.outcomeName == outcome.$1 &&
              (r.outcomeStatus == null || r.outcomeStatus == outcome.$2)) ||
          (r.error == true && error) ||
          (r.freeze == true && freeze);
      if (!hit) continue;
      if (_random.nextDouble() >= r.sampleRate) continue;
      if (!_takeDailySlot(eff!.remote.recording.maxSessionsPerDevicePerDay)) {
        return;
      }
      _setRec(
        s,
        RecordingState.recording,
        r.sampleRate,
        r.error == true ? 'error_trigger' : 'rule:${r.id}',
      );
      _recorder?.promote();
      unawaited(flushNow());
      return;
    }
  }

  String _day(int ms) => DateTime.fromMillisecondsSinceEpoch(
    ms,
    isUtc: true,
  ).toIso8601String().substring(0, 10);

  (String, int)? _counter(String key) {
    final v = store.get(key);
    if (v is! String) return null;
    final p = v.split('|');
    return p.length == 2 ? (p[0], int.tryParse(p[1]) ?? 0) : null;
  }

  /// One recorded session per slot, [maxPerDay] per device and day.
  bool _takeDailySlot(int maxPerDay) {
    final day = _day(_clock.wall());
    final c = _counter(recDayKey);
    final n = c != null && c.$1 == day ? c.$2 : 0;
    if (n >= maxPerDay) return false;
    store.put(recDayKey, '$day|${n + 1}');
    return true;
  }

  int _uploadedToday() {
    final c = _counter(upDayKey);
    return c != null && c.$1 == _day(_clock.wall()) ? c.$2 : 0;
  }

  void _addUploaded(int bytes) =>
      store.put(upDayKey, '${_day(_clock.wall())}|${_uploadedToday() + bytes}');

  void _startRecorder(bool live) {
    if (_recorder != null) return;
    final factory = _recorderFactory;
    final s = session;
    if (factory == null || s == null) return;
    _recStartedAt = _clock.wall();
    Recorder? rec;
    try {
      rec = factory(_recorderHost(s));
    } catch (e) {
      _log('recording could not start: $e');
    }
    if (rec == null) {
      if (s.recState == RecordingState.recording) {
        s.recState = RecordingState.unsupportedPlatform;
      }
      return;
    }
    _recorder = rec;
    rec.start(live);
  }

  RecorderHost _recorderHost(EaSession s) => _EngineRecorderHost(this, s);

  bool _recordingOpen(String sessionId) {
    final live =
        session?.id == sessionId &&
        session?.recState == RecordingState.recording;
    final f = _finishing;
    final ending = f != null && f.$1 == sessionId && _clock.wall() < f.$2;
    return state == ExperienceState.active &&
        (live || ending) &&
        _consent().recording;
  }

  Future<bool> _storeChunk(EaSession s, List<int> body) async {
    if (!_recordingOpen(s.id)) return false;
    if (body.length > Ea.maxChunkWireBytes) {
      _log('a recording chunk was over 1 MiB compressed and was dropped');
      return true;
    }
    _chunkBytes += body.length;
    final e = eff;
    if (e == null) return false;
    if (_chunkBytes > e.remote.recording.maxBytesPerSession ||
        _clock.wall() - _recStartedAt >
            e.remote.recording.maxDurationMinutes * 60000) {
      endRecording(RecordingState.budgetExceeded);
      return false;
    }
    final ep = _epoch;
    final cep = _chunkEpoch;
    await store.enqueue(QueueKind.chunk, s.id, body, _chunkLimits());
    if (ep != _epoch || cep != _chunkEpoch) {
      // Purged while it was written: the purge ran after it (same lock), or
      // delete it now.
      return false;
    }
    if (_chunksAllowed(s.id)) unawaited(_upload(QueueKind.chunk));
    return true;
  }

  /// Stops the recorder and records why the session has no (more) media.
  void endRecording(RecordingState st) {
    _stopRecorder();
    final s = session;
    if (s != null && s.recState != null) {
      s.recState = st;
      _writeSession();
    }
  }

  void _finishRecording() {
    final s = session;
    if (_recorder != null && s?.recState == RecordingState.recording) {
      _finishing = (s!.id, _clock.wall() + 10000);
    }
    _stopRecorder();
  }

  void _stopRecorder() {
    try {
      _recorder?.stop();
    } catch (_) {}
    _recorder = null;
  }

  /// Recording consent withdrawn / refused: queued chunks deleted,
  /// in-flight results ignored.
  void purgeChunks() {
    _stopRecorder();
    _chunkEpoch++;
    _failures[QueueKind.chunk.index] = 0;
    _retryAt[QueueKind.chunk.index] = 0;
    _retryTimers[QueueKind.chunk.index]?.call();
    unawaited(store.purge(QueueKind.chunk));
    if (state == ExperienceState.active) _scheduleFlushTimer();
  }

  (int, int) queued() =>
      (store.list(QueueKind.batch).length, store.list(QueueKind.chunk).length);

  int buffered() => _buffer.length + _pending.length;
}

/// Optional for recorder hosts: whether frames come out (missing-media
/// reporting).
abstract interface class RecorderHealth {
  void frameCaptured();
  void frameDropped();
}

class _EngineRecorderHost implements RecorderHost, RecorderHealth {
  _EngineRecorderHost(this._e, this._s);
  final ExperienceEngine _e;
  final EaSession _s;
  late final EffectiveExperience _eff = _e.eff!;

  @override
  void frameCaptured() {
    final resumed = _s.framesFailing >= ExperienceEngine.framesFailingLimit;
    _s.framesFailing = 0;
    if (resumed) _e._framesResumed(_s);
  }

  @override
  void frameDropped() => _s.framesFailing++;

  @override
  bool get maskAllText => _eff.maskAllText;
  @override
  int get quality => _eff.remote.recording.quality == 'low' ? 40 : 60;
  @override
  double get fps => _eff.remote.recording.fps;
  @override
  int get bufferMs => _eff.remote.recording.bufferSeconds * 1000;
  @override
  String get sessionId => _s.id;
  @override
  int t(int mono) => max(0, mono - _s.startMono);
  @override
  String? screenVisitId() =>
      identical(_e.session, _s) ? _e.screen?.visitId : null;
  @override
  int nextChunkIndex() {
    final i = _s.nextChunk++;
    if (identical(_e.session, _s)) _e._writeSession();
    return i;
  }

  @override
  Future<bool> store(List<int> gzipped) => _e._storeChunk(_s, gzipped);
  @override
  bool active() => _e._recordingOpen(_s.id);
  @override
  void log(String message) => _e._log(message);
}

typedef _ScreenResult = (String?, String?, bool);

/// A captured event waiting for its scrub (D68 c), or a call queued behind
/// one.
final class _EaOp {
  _EaOp(this.job, this.apply);
  final EaScrubJob? job;
  final void Function(Object? result, bool failed) apply;
  Object? result;
  bool failed = false;
  bool ready = false;
}
