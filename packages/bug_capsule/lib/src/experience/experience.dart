import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/gestures.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/widgets.dart';

import '../runtime/experience_link.dart';
import 'engine.dart';
import 'gestures.dart';
import 'inspector.dart';
import 'options.dart';
import 'recorder.dart';
import 'scrub_worker.dart';
import 'store.dart';
import 'transport.dart';

export 'mask.dart' show BugCapsuleMask;
export 'options.dart';

/// Test hooks: transport, clock, randomness, timers, recorder, isolate.
@visibleForTesting
class ExperienceTestOverrides {
  const ExperienceTestOverrides({
    this.transport,
    this.clock,
    this.random,
    this.timers,
    this.recorderFactory,
    this.compute,
    this.scrubber,
  });
  final ExperienceTransport? transport;
  final EaClock? clock;
  final Random? random;
  final EaTimers? timers;

  /// Replaces the frame recorder (return null for "unsupported").
  final RecorderFactory? recorderFactory;

  /// Runs recorder work inline instead of in an isolate.
  final EaCompute? compute;

  /// D68 c: the scrub worker. With overrides and no worker, values are
  /// scrubbed inline (as `ExperienceEngine.scrubber` null).
  final EaScrubber Function()? scrubber;
}

/// Experience Analytics for Flutter: session analytics (screens, taps,
/// gestures, scrolls, navigation, errors, freezes, custom events, outcomes)
/// and, separately sampled, masked visual session recording. Opt-in and
/// off by default; capsule capture, monitoring and their defaults are
/// unchanged.
///
/// ```dart
/// BugCapsule.init(
///   config: const BugCapsuleConfig(token: 'bcsdk.v1.…'),
///   appRunner: () async {
///     await BugCapsuleExperience.start(); // nothing is captured yet
///     runApp(const MyApp());
///   },
/// );
/// // after the user agreed:
/// await BugCapsuleExperience.setConsent(analytics: true, recording: false);
/// BugCapsuleExperience.track('checkout_started', {'step': 1});
/// ```
///
/// Nothing is captured until all of these hold: [start] ran after
/// `BugCapsule.init`, the user granted the `analytics` purpose
/// ([setConsent]), BugCapsule collection is on (`setCollectionEnabled`),
/// and the project config enables Experience Analytics. Recording also
/// needs the `recording` purpose, [ExperienceOptions.recordingEnabled], the
/// project's recording setting, and the session to be sampled.
abstract final class BugCapsuleExperience {
  static _Controller? _controller;
  static Future<ExperienceStatus>? _starting;
  static bool? _pendingAnalytics;
  static bool? _pendingRecording;

  @visibleForTesting
  static ExperienceTestOverrides? debugOverrides;

  /// Starts Experience Analytics (after `BugCapsule.init`, e.g. in its
  /// `appRunner`). Safe before consent: nothing is captured until
  /// `setConsent(analytics: true)`. Calling it again returns the status.
  static Future<ExperienceStatus> start([
    ExperienceOptions options = const ExperienceOptions(),
  ]) {
    final c = _controller;
    if (c != null) return Future.value(c.status());
    return _starting ??= _start(options).whenComplete(() => _starting = null);
  }

  static Future<ExperienceStatus> _start(ExperienceOptions options) async {
    await _persisting;
    final rt = ExperienceLink.runtime;
    if (rt == null) {
      debugPrint(
        '[bugcapsule] BugCapsuleExperience.start() needs BugCapsule.init() '
        'first; Experience Analytics is off',
      );
      return _offStatus();
    }
    try {
      final c = await _Controller.create(
        rt,
        options,
        debugOverrides,
        _pendingAnalytics,
        _pendingRecording,
      );
      if (c == null) return _offStatus();
      _pendingAnalytics = null;
      _pendingRecording = null;
      _controller = c;
      c.start();
      return c.status();
    } catch (e) {
      debugPrint('[bugcapsule] Experience Analytics could not start: $e');
      return _offStatus();
    }
  }

  /// Stops capture and deletes queued (unsent) Experience Analytics data on
  /// this device. The consent choice stays.
  static Future<void> stop() async {
    await _starting;
    final c = _controller;
    _controller = null;
    await c?.stop();
  }

  /// The user's choice for each purpose, persisted on the device. Both are
  /// off until granted; `recording` needs `analytics`. Withdrawing a purpose
  /// stops it at once and deletes what it had queued. Null leaves a purpose
  /// unchanged. Callable before [start] (applied when it starts).
  static Future<void> setConsent({bool? analytics, bool? recording}) async {
    final rec = analytics == false ? false : recording;
    await _starting;
    final c = _controller;
    if (c == null) {
      if (analytics != null) _pendingAnalytics = analytics;
      if (rec != null) _pendingRecording = rec;
      if (analytics == false) _pendingRecording = false;
      // Saved (and a withdrawal applied) at once, started or not (D38);
      // before `BugCapsule.init` there is no storage yet: saved at init.
      if (ExperienceLink.runtime != null) {
        await (_persisting = _persistPending(
          analyticsWithdrawn: analytics == false,
          recordingWithdrawn: rec == false,
        ));
      } else {
        final aw = analytics == false || _withdrawnBeforeInit.$1;
        final rw = rec == false || _withdrawnBeforeInit.$2;
        _withdrawnBeforeInit = (aw, rw);
        ExperienceLink.onRuntimeReady = () {
          final (a, r) = _withdrawnBeforeInit;
          _withdrawnBeforeInit = (false, false);
          _persisting = _persistPending(
            analyticsWithdrawn: a,
            recordingWithdrawn: r,
          );
        };
      }
      return;
    }
    await c.setConsent(analytics, rec);
  }

  static Future<void>? _persisting;
  static (bool, bool) _withdrawnBeforeInit = (false, false);

  /// Writes the pending choice and deletes what a withdrawn purpose had
  /// stored on the device (queues, session, device id; consent stays).
  static Future<void> _persistPending({
    required bool analyticsWithdrawn,
    required bool recordingWithdrawn,
  }) async {
    try {
      final root = await ExperienceLink.runtime?.storageRoot();
      if (root == null) return;
      final saved = await ExperienceStore.readConsent(root);
      final a = _pendingAnalytics ?? saved.analytics;
      var r = _pendingRecording ?? saved.recording;
      if (a != true && r != null) r = false;
      await ExperienceStore.writeConsent(root, analytics: a, recording: r);
      ExperienceLink.savedConsent = (analytics: a, recording: r);
      if (analyticsWithdrawn) {
        await ExperienceStore.clearCollected(root);
      } else if (recordingWithdrawn) {
        await ExperienceStore.clearChunks(root);
      }
    } catch (e) {
      debugPrint('[bugcapsule] Experience Analytics consent not saved: $e');
    }
  }

  /// The current consent: `(analytics, recording)`. Before `start()` it is
  /// the choice passed to [setConsent], else the one saved on the device
  /// (known shortly after `BugCapsule.init`).
  static ({bool analytics, bool recording}) get consent {
    final c = _controller;
    if (c == null) {
      // Not started: the pending choice, else the one saved on the device.
      final saved = ExperienceLink.savedConsent;
      final a = (_pendingAnalytics ?? saved?.analytics) == true;
      final r = (_pendingRecording ?? saved?.recording) == true;
      return (analytics: a, recording: a && r);
    }
    return (
      analytics: c.consentAnalytics,
      recording: c.consentAnalytics && c.consentRecording,
    );
  }

  /// Links this session, from now on only (D6), to [userId]; a different
  /// id than the current one ends the session and starts a new one with a
  /// new device id. Sent only when the project enables identity; the server
  /// stores a keyed hash, never the id.
  static void identify(String userId) =>
      _controller?.guarded((c) => c.engine.identify(userId, c.mono, c.wall));

  /// Logout / account switch: ends the session and rotates the device id;
  /// nothing carries over.
  static void reset() =>
      _controller?.guarded((c) => c.engine.reset(c.mono, c.wall));

  /// Names the current screen (a pattern like `checkout/payment`, never an
  /// id) and starts a new screen visit.
  static void setScreenName(String name) =>
      _controller?.guarded((c) => c.engine.setScreenName(name, c.mono, c.wall));

  /// A custom event. [properties]: String, num, bool or null values; keys
  /// must be on the project's property allowlist (and the app's, if set).
  static void track(String name, [Map<String, Object?>? properties]) =>
      _controller?.guarded(
        (c) => c.engine.track(
          name,
          properties == null ? null : Map.of(properties),
          c.mono,
          c.wall,
        ),
      );

  /// A business outcome seen by the app. Always stored as untrusted: send
  /// trusted outcomes from your server (`POST /v1/experience/outcomes`).
  static void outcome(
    String name,
    OutcomeStatus status, [
    Map<String, Object?>? properties,
  ]) => _controller?.guarded(
    (c) => c.engine.outcome(
      name,
      status,
      properties == null ? null : Map.of(properties),
      c.mono,
      c.wall,
    ),
  );

  /// Layout version for heatmap compatibility (`layoutRev`).
  static void setLayoutVersion(String? version) =>
      _controller?.guarded((c) => c.engine.setLayoutVersion(version));

  /// Seals buffered events and uploads queued batches and recording chunks
  /// now.
  static Future<void> flush() async => _controller?.engine.flushNow();

  static ExperienceStatus get status => _controller?.status() ?? _offStatus();

  static ExperienceStatus _offStatus() => ExperienceStatus(
    state: ExperienceState.off,
    analyticsConsent: _pendingAnalytics == true,
    recordingConsent: _pendingAnalytics == true && _pendingRecording == true,
  );

  @visibleForTesting
  static ExperienceEngine? get debugEngine => _controller?.engine;

  @visibleForTesting
  static Recorder? get debugRecorder => _controller?.lastRecorder;

  @visibleForTesting
  static Future<void> resetForTest() async {
    await _starting;
    final c = _controller;
    _controller = null;
    await c?.dispose();
    _pendingAnalytics = null;
    _pendingRecording = null;
    await _persisting;
    _persisting = null;
    _withdrawnBeforeInit = (false, false);
    ExperienceLink.onRuntimeReady = null;
    debugOverrides = null;
    ExperienceLink.lastRoute = null;
    ExperienceLink.lastNavigator = null;
    ExperienceLink.routerOwnsScreens = false;
    ExperienceLink.routerScreen = null;
    ExperienceLink.navigators.clear();
  }
}

/// Binds the engine to the SDK runtime and to Flutter (pointers, routes,
/// lifecycle, frames).
class _Controller implements ExperienceHooks {
  _Controller._(
    this.rt,
    this.options,
    this.overrides,
    this.root,
    this.store,
    this.consentAnalytics,
    this.consentRecording,
    this.recordingAnswered,
  ) : clock = overrides?.clock ?? SystemEaClock();

  final ExperienceRuntime rt;
  final ExperienceOptions options;
  final ExperienceTestOverrides? overrides;
  final Directory root;
  final ExperienceStore store;
  final EaClock clock;
  bool consentAnalytics;
  bool consentRecording;
  bool recordingAnswered;
  late final ExperienceEngine engine;
  late final _FlutterHost host;
  final _classifier = GestureClassifier();
  final Map<int, EaHit?> _downs = {};
  final Map<String, double> _maxDepth = {};
  TimingsCallback? _timings;
  bool _routeInstalled = false;
  bool _disposed = false;
  Recorder? lastRecorder;

  int get mono => clock.mono();
  int get wall => clock.wall();

  static Future<_Controller?> create(
    ExperienceRuntime rt,
    ExperienceOptions options,
    ExperienceTestOverrides? overrides,
    bool? pendingAnalytics,
    bool? pendingRecording,
  ) async {
    final root = await rt.storageRoot();
    if (root == null) {
      debugPrint(
        '[bugcapsule] Experience Analytics needs local storage; it is off',
      );
      return null;
    }
    final store = await ExperienceStore.open(root, now: overrides?.clock?.wall);
    final saved = await ExperienceStore.readConsent(root);
    final analytics = pendingAnalytics ?? saved.analytics ?? false;
    var recording = pendingRecording ?? saved.recording;
    if (!analytics) recording = recording == null ? null : false;
    if (pendingAnalytics != null || pendingRecording != null) {
      await ExperienceStore.writeConsent(
        root,
        analytics: analytics,
        recording: recording,
      );
    }
    final c = _Controller._(
      rt,
      options,
      overrides,
      root,
      store,
      analytics,
      recording == true,
      recording != null,
    );
    c.host = _FlutterHost(rt, options, c);
    final backend = rt.backend;
    final transport =
        overrides?.transport ??
        (backend == null ? null : HttpExperienceTransport(backend));
    c.engine = ExperienceEngine(
      host: c.host,
      options: options,
      store: store,
      transport: transport,
      clock: c.clock,
      consent: () => EaConsent(
        c.consentAnalytics,
        c.consentAnalytics && c.consentRecording,
        c.recordingAnswered,
      ),
      timers: overrides?.timers,
      random: overrides?.random,
      recorderFactory: overrides?.recorderFactory ?? c._frameRecorder,
    );
    // D68 c: scrubbing never runs on the UI isolate: a background isolate on
    // native platforms, idle-time slices between values on the web.
    c.engine.scrubber = overrides != null
        ? overrides.scrubber?.call()
        : kIsWeb
        ? EaSlicedScrubber(
            () => rt.redactor,
            between: () => SchedulerBinding.instance.scheduleTask<void>(
              () {},
              Priority.idle,
            ),
          )
        : EaIsolateScrubber(() => rt.redactor);
    return c;
  }

  Recorder? _frameRecorder(RecorderHost h) => lastRecorder = FrameRecorder(
    h,
    mono: clock.mono,
    foreground: () {
      final s = SchedulerBinding.instance.lifecycleState;
      return s == null || s == AppLifecycleState.resumed;
    },
    compute: overrides?.compute,
  );

  void guarded(void Function(_Controller c) fn) {
    if (_disposed) return;
    try {
      fn(this);
      _afterChange();
    } catch (e) {
      host.log('experience call failed: $e');
    }
  }

  void start() {
    rt.hooks = this;
    ExperienceLink.routeListener = _onRoute;
    ExperienceLink.navigatorHidden = _navigatorHidden;
    engine.start();
    _afterChange();
  }

  /// Installs or removes the platform hooks to match the engine state, and
  /// opens the first screen visit.
  void _afterChange() {
    if (_disposed) return;
    final on = engine.capturing;
    if (on && !_routeInstalled) {
      GestureBinding.instance.pointerRouter.addGlobalRoute(_onPointer);
      _routeInstalled = true;
      _timings = _onTimings;
      SchedulerBinding.instance.addTimingsCallback(_timings!);
    } else if (!on && _routeInstalled) {
      _uninstall();
    }
    if (on && engine.screen == null) {
      // EA-58d: the visible page, not the last route any navigator
      // reported (every IndexedStack tab reports its first route).
      // EA-58e: never while a router integration names the screens.
      // EA-58f: only a pageless page (an imperative push) then.
      final shown = _recordedRoute();
      if (shown != null && !ExperienceLink.routerOwnsScreens) {
        _screenNav = WeakReference(shown.$2);
      }
      final name =
          shown?.$1 ??
          ExperienceLink.lastRouteName ??
          WidgetsBinding.instance.platformDispatcher.defaultRouteName;
      engine.newVisit(_mapName(name), 'initial', null, mono, wall);
      _refreshLayoutAfterFrame();
    }
  }

  static bool _navigatorHidden(NavigatorState nav) =>
      EaInspector.hiddenElement(nav.context as Element);

  /// EA-58d: the navigator whose page is the current screen (null when the
  /// screen came from elsewhere: GoRouter, `setScreenName`, the default).
  WeakReference<NavigatorState>? _screenNav;

  /// The recorded page's name and navigator ([EaInspector.recordedPage]).
  (String, NavigatorState)? _recordedRoute() {
    try {
      final found = EaInspector.recordedPage();
      if (found == null) return null;
      final (page, nav) = found;
      if (ExperienceLink.routerOwns(page)) return null;
      for (final r in ExperienceLink.navigators) {
        if (identical(r.navigator.target, nav)) {
          final name = r.name(page);
          return name == null ? null : (name, nav);
        }
      }
    } catch (_) {}
    return null;
  }

  /// EA-58d (D143): a tab switch shows another navigator's page without a
  /// route event: when the visible observed navigator is no longer the
  /// screen's, its top page becomes the screen (`nav.change` kind
  /// `replace`). Screens from other sources are left alone.
  void _syncScreen() {
    if (_disposed || !engine.capturing) return;
    final current = _screenNav;
    if (current == null) return;
    final shown = _recordedRoute();
    if (shown == null || identical(shown.$2, current.target)) return;
    _screenNav = WeakReference(shown.$2);
    _visit(shown.$1, 'replace');
  }

  var _syncScheduled = false;

  /// [_syncScreen] once the frame a tap may have changed is built.
  void _syncAfterFrame() {
    if (_syncScheduled || _disposed) return;
    _syncScheduled = true;
    SchedulerBinding.instance.addPostFrameCallback((_) {
      _syncScheduled = false;
      _syncScreen();
    });
  }

  /// A pushed page is built a frame after its route event: its screen
  /// view's layout direction is read again then.
  void _refreshLayoutAfterFrame() {
    if (_disposed) return;
    SchedulerBinding.instance.addPostFrameCallback((_) {
      if (_disposed) return;
      guarded((c) => c.engine.refreshScreenLayout());
    });
  }

  void _uninstall() {
    _applyRoutes();
    if (_routeInstalled) {
      try {
        GestureBinding.instance.pointerRouter.removeGlobalRoute(_onPointer);
      } catch (_) {}
      _routeInstalled = false;
    }
    final t = _timings;
    if (t != null) {
      try {
        SchedulerBinding.instance.removeTimingsCallback(t);
      } catch (_) {}
      _timings = null;
    }
    _downs.clear();
  }

  String _mapName(String raw) {
    try {
      return options.screenNameMapper?.call(raw) ?? raw;
    } catch (_) {
      return raw;
    }
  }

  /// Route changes made while a pointer is down. Flutter gives a pointer-up
  /// to the gesture recognizers (whose callback may navigate) before global
  /// routes, so without this the tap would land on the next screen and lose
  /// its `ui.response`.
  final List<(String, String, WeakReference<NavigatorState>?)> _pendingRoutes =
      [];

  void _onRoute(String name, String kind) {
    if (_disposed) return;
    final nav = ExperienceLink.lastNavigator;
    if (_downs.isNotEmpty) {
      _pendingRoutes.add((name, kind, nav));
      if (_pendingRoutes.length == 1) scheduleMicrotask(_applyRoutes);
      return;
    }
    _screenNav = nav;
    _visit(name, kind);
  }

  void _applyRoutes() {
    if (_pendingRoutes.isEmpty) return;
    final routes = List.of(_pendingRoutes);
    _pendingRoutes.clear();
    for (final (name, kind, nav) in routes) {
      _screenNav = nav;
      _visit(name, kind);
    }
  }

  void _visit(String name, String kind) {
    if (_disposed) return;
    guarded(
      (c) =>
          c.engine.newVisit(_mapName(name), 'navigation', kind, c.mono, c.wall),
    );
    _refreshLayoutAfterFrame();
  }

  ExperienceStatus status() {
    final (batches, chunks) = engine.queued();
    final s = engine.stats;
    return ExperienceStatus(
      state: engine.state,
      sessionId: engine.capturing ? engine.session?.id : null,
      recording: engine.session?.recState?.wire,
      analyticsConsent: consentAnalytics,
      recordingConsent: consentAnalytics && consentRecording,
      recorded: s.recorded,
      sealed: s.sealed,
      dropped: s.dropped,
      sent: s.sent,
      rejected: s.rejected,
      queuedBatches: batches,
      queuedChunks: chunks,
      propsDroppedBudget: s.propsDroppedBudget,
      eventsDroppedBudget: s.eventsDroppedBudget,
    );
  }

  Future<void> setConsent(bool? analytics, bool? recording) async {
    final wasA = consentAnalytics;
    final wasR = consentAnalytics && consentRecording;
    if (analytics != null) consentAnalytics = analytics;
    if (recording != null) {
      consentRecording = recording;
      recordingAnswered = true;
    }
    if (!consentAnalytics) consentRecording = false;
    await ExperienceStore.writeConsent(
      root,
      analytics: consentAnalytics,
      recording: recordingAnswered ? consentRecording : null,
    );
    ExperienceLink.savedConsent = (
      analytics: consentAnalytics,
      recording: recordingAnswered ? consentRecording : null,
    );
    final nowR = consentAnalytics && consentRecording;
    if (wasA && !consentAnalytics) {
      engine.onAnalyticsConsentWithdrawn();
    } else if (wasR && !nowR) {
      engine.onRecordingConsentWithdrawn();
    } else {
      engine.evaluate();
    }
    _afterChange();
    await store.settle();
  }

  Future<void> stop() async {
    _disposed = true;
    _uninstall();
    if (identical(rt.hooks, this)) rt.hooks = null;
    if (ExperienceLink.routeListener == _onRoute) {
      ExperienceLink.routeListener = null;
    }
    if (ExperienceLink.navigatorHidden == _navigatorHidden) {
      ExperienceLink.navigatorHidden = null;
    }
    await engine.stop();
    await engine.scrubber?.close();
  }

  // ---------------------------------------------------------------- hooks

  @override
  void onLifecycle(AppLifecycleState state) {
    if (_disposed) return;
    switch (state) {
      case AppLifecycleState.paused ||
          AppLifecycleState.hidden ||
          AppLifecycleState.detached:
        if (engine.session?.backgroundAt == null) {
          engine.onBackground(mono, wall);
        }
      case AppLifecycleState.resumed:
        engine.onForeground(mono, wall);
      case AppLifecycleState.inactive:
        break;
    }
    _afterChange();
  }

  @override
  void onCollectionDisabled() {
    if (_disposed) return;
    engine.onCollectionDisabled();
    _afterChange();
  }

  @override
  Future<void> onLocalDataCleared() async {
    if (_disposed) return;
    await engine.onLocalDataCleared();
    _afterChange();
  }

  @override
  void onRemoteConfig() {
    if (_disposed) return;
    engine.evaluate();
    _afterChange();
  }

  @override
  void onError({
    String? eventId,
    String? traceId,
    Future<String?>? capsule,
    required bool handled,
    required String kind,
  }) {
    if (_disposed || !engine.capturing) return;
    final m = mono;
    final w = wall;
    void emit(String? capsuleId) {
      if (_disposed) return;
      engine.error(
        errorEventId: eventId,
        traceId: traceId,
        capsuleId: capsuleId,
        handled: handled,
        kind: kind,
        mono: m,
        wall: w,
      );
    }

    if (capsule == null) return emit(null);
    // The capsule id is known once it is queued (≈ 300 ms); the event keeps
    // the error's own time.
    unawaited(
      capsule
          .timeout(const Duration(milliseconds: 1500), onTimeout: () => null)
          .then(emit, onError: (Object _) => emit(null)),
    );
  }

  @override
  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    _uninstall();
    if (identical(rt.hooks, this)) rt.hooks = null;
    if (ExperienceLink.routeListener == _onRoute) {
      ExperienceLink.routeListener = null;
    }
    if (ExperienceLink.navigatorHidden == _navigatorHidden) {
      ExperienceLink.navigatorHidden = null;
    }
    await engine.dispose();
    await engine.scrubber?.close();
    if (identical(BugCapsuleExperience._controller, this)) {
      BugCapsuleExperience._controller = null;
    }
  }

  // ---------------------------------------------------------- autocapture

  void _onTimings(List<ui.FrameTiming> timings) {
    if (_disposed || !engine.capturing) return;
    final threshold = options.frozenFrameThreshold.inMilliseconds;
    for (final t in timings) {
      final ms = t.totalSpan.inMilliseconds;
      if (ms >= threshold) {
        guarded((c) => c.engine.freeze(ms, 'jank', c.mono, c.wall));
      }
    }
  }

  void _onPointer(PointerEvent e) {
    if (_disposed || !engine.capturing) return;
    try {
      final t = e.timeStamp.inMilliseconds;
      switch (e) {
        case PointerDownEvent():
          _syncScreen();
          _classifier.down(e.pointer, e.position.dx, e.position.dy, t);
          _downs[e.pointer] = EaInspector.hitTest(e.position, e.viewId);
          engine.activity(mono);
        case PointerMoveEvent():
          _classifier.move(e.pointer, e.position.dx, e.position.dy);
        case PointerUpEvent():
          final hit = _downs.remove(e.pointer);
          final gestures = _classifier.up(
            e.pointer,
            e.position.dx,
            e.position.dy,
            t,
          );
          for (final g in gestures) {
            _onGesture(g, hit, e.viewId);
          }
          _applyRoutes();
          _syncAfterFrame();
        case PointerCancelEvent():
          _downs.remove(e.pointer);
          _classifier.cancel(e.pointer);
          _applyRoutes();
        default:
          break;
      }
    } catch (err) {
      host.log('pointer handling failed: $err');
    }
  }

  void _onGesture(Gesture g, EaHit? hit, int viewId) {
    if (hit == null) return;
    final m = mono;
    final w = wall;
    switch (g) {
      case TapGesture() || DoubleTapGesture() || LongPressGesture()
          when engine.scrubber != null:
        // D68 c: capture only (no regex, no scrub); the element is resolved
        // off the UI isolate and the event added in order.
        final raw = EaInspector.capture(
          hit,
          elementText: engine.eff?.elementText ?? false,
        );
        if (raw == null) return;
        engine.interactionCaptured(
          switch (g) {
            DoubleTapGesture() => 'ui.double_tap',
            LongPressGesture() => 'ui.long_press',
            _ => 'ui.tap',
          },
          raw,
          g is LongPressGesture ? {'durationMs': g.durationMs} : null,
          m,
          w,
        );
      case TapGesture() || DoubleTapGesture() || LongPressGesture():
        final sw = Stopwatch()..start();
        final target = EaInspector.resolve(
          hit,
          elementText: engine.eff?.elementText ?? false,
          scrub: host.scrub,
        );
        // D66 b: a tap whose element key and label took longer than the
        // budget is dropped.
        if (target == null || engine.overBudget(sw)) return;
        final type = switch (g) {
          DoubleTapGesture() => 'ui.double_tap',
          LongPressGesture() => 'ui.long_press',
          _ => 'ui.tap',
        };
        engine.interaction(
          type,
          target,
          g is LongPressGesture ? {'durationMs': g.durationMs} : null,
          m,
          w,
        );
      case DragGesture():
        final scrollable = EaInspector.scrollableFor(hit, vertical: g.vertical);
        if (scrollable != null) {
          _reportScrollLater(scrollable, g.vertical);
          return;
        }
        if (g.durationMs > GestureClassifier.swipeMaxMs) return;
        final size = EaInspector.viewSize(viewId);
        if (size == null || size.isEmpty) return;
        final dist = g.vertical
            ? g.dy.abs() / size.height
            : g.dx.abs() / size.width;
        engine.swipe(
          g.x / size.width,
          g.y / size.height,
          g.direction,
          dist,
          m,
          w,
        );
    }
  }

  /// One `ui.scroll` per settle: the position is read after the fling.
  void _reportScrollLater(ScrollableState s, bool vertical) {
    final visit = engine.screen?.visitId;
    Timer(const Duration(milliseconds: 600), () {
      if (_disposed || !engine.capturing || !s.mounted) return;
      if (engine.screen?.visitId != visit || visit == null) return;
      try {
        final p = s.position;
        if (!p.hasPixels ||
            !p.hasContentDimensions ||
            !p.hasViewportDimension) {
          return;
        }
        final viewport = p.viewportDimension;
        final total = p.maxScrollExtent - p.minScrollExtent + viewport;
        if (total <= 0) return;
        // How far the content has moved from its visual top (from the
        // minimum extent; a reversed list starts at its bottom).
        final moved =
            s.axisDirection == AxisDirection.up ||
                s.axisDirection == AxisDirection.left
            ? p.maxScrollExtent - p.pixels
            : p.pixels - p.minScrollExtent;
        // EA-58b (D136): the reach is the deepest visible visual-bottom
        // position, in the same top-down frame as tap positions; for a
        // list that is not reversed this is the same value as before.
        final depth = ((moved + viewport) / total).clamp(0.0, 1.0);
        final best = max(_maxDepth[visit] ?? 0.0, depth);
        _maxDepth
          ..clear()
          ..[visit] = best;
        final v = host.view();
        // EA-58 (r2-contract v0.13): the scrollable's own frame. `h` is its
        // height, the offset is measured from its minimum extent (from the
        // visual top for a reversed list), and only a vertical scroll has a
        // document height, so `(scrollY + h) / docH` is 1 at the end.
        final box = s.context.findRenderObject();
        final boxH = box is RenderBox && box.hasSize
            ? box.size.height
            : (vertical ? viewport : 0.0);
        final extent = max(0.0, p.maxScrollExtent - p.minScrollExtent);
        final offset = min(100000000, moved.clamp(0.0, extent).round());
        final h = boxH.round();
        guarded(
          (c) => c.engine.scroll(
            best,
            {
              'w': v['w'],
              'h': h >= 1 && h <= 20000 ? h : v['h'],
              if (vertical) 'scrollY': offset,
              if (!vertical) 'scrollX': offset,
              if (vertical) 'docH': min(100000000, total.round()),
            },
            c.mono,
            c.wall,
            direction:
                EaInspector.recordedDirection() ??
                EaInspector.screenDirectionOf(s.context),
          ),
        );
      } catch (_) {}
    });
  }
}

/// The engine's view of the SDK runtime and of Flutter.
class _FlutterHost implements ExperienceHost {
  _FlutterHost(this.rt, this.options, this.c);
  final ExperienceRuntime rt;
  final ExperienceOptions options;
  final _Controller c;
  final Set<String> _logged = {};

  @override
  String get sdkVersion => rt.sdkVersion;
  @override
  String? get release => rt.release;
  @override
  String get environment => rt.environment;
  @override
  bool collecting() => rt.collecting;

  @override
  RemoteView? remote() {
    final r = rt.remote;
    if (r == null) return null;
    final cur = r.current;
    return RemoteView(
      fresh: r.isFresh,
      fetchedThisSession: r.fetchedThisSession != null && cur != null,
      enabled: cur?.enabled ?? true,
      rejected: r.rejected,
      block: cur?.experience,
    );
  }

  @override
  void refreshRemote() => unawaited(rt.remote?.refresh() ?? Future.value());
  @override
  String? monitoringSid() => rt.monitoringSid;
  @override
  String? traceId() => rt.traceId;
  @override
  String captureDecision() => rt.captureDecision;

  @override
  Map<String, Object?> device() {
    final dispatcher = WidgetsBinding.instance.platformDispatcher;
    final size = _logicalSize();
    final shortest = size == null ? 0.0 : size.shortestSide;
    final desktop = Platform.isMacOS || Platform.isWindows || Platform.isLinux;
    String? locale;
    try {
      locale = dispatcher.locale.toLanguageTag();
    } catch (_) {}
    final cfg = rt.config;
    return {
      'os': _cut(Platform.operatingSystem, 50),
      'osVersion': _cut(_osVersion(), 50),
      'deviceClass': desktop
          ? 'desktop'
          : shortest >= 600
          ? 'tablet'
          : 'mobile',
      if (locale != null && locale.length <= 35 && locale != 'und')
        'locale': locale,
      if (cfg.appVersion != 'unknown') 'appVersion': _cut(cfg.appVersion, 100),
      if (cfg.appBuild != 'unknown') 'appBuild': _cut(cfg.appBuild, 100),
      'direction': direction(),
    };
  }

  static String _cut(String s, int n) => s.length > n ? s.substring(0, n) : s;

  static String _osVersion() {
    final raw = Platform.operatingSystemVersion;
    final version = RegExp(r'\d+(\.\d+)+').firstMatch(raw)?.group(0);
    return version ?? 'unknown';
  }

  Size? _logicalSize() {
    final v = RendererBinding.instance.renderViews.firstOrNull;
    if (v != null && !v.size.isEmpty) return v.size;
    final views = WidgetsBinding.instance.platformDispatcher.views;
    if (views.isEmpty) return null;
    final fv = views.first;
    return fv.physicalSize / fv.devicePixelRatio;
  }

  @override
  Map<String, Object?> view() {
    final size = _logicalSize();
    final w = max(1, min(20000, (size?.width ?? 1).round()));
    final h = max(1, min(20000, (size?.height ?? 1).round()));
    double? dpr;
    final views = WidgetsBinding.instance.platformDispatcher.views;
    if (views.isNotEmpty) dpr = views.first.devicePixelRatio;
    return {
      'w': w,
      'h': h,
      if (dpr != null && dpr >= 0.5 && dpr <= 8)
        'dpr': (dpr * 100).round() / 100,
      'orientation': h >= w ? 'portrait' : 'landscape',
    };
  }

  /// The screen's text direction (EA-58c, r2-contract v0.15): the top
  /// page's ([EaInspector.topScreenDirection]), else the app's first
  /// `Directionality`, else the locale's. Read on every call (no cache), so
  /// a locale or direction change applies to the next event. Taps and
  /// scrolls use the screen they are on ([EaInspector.screenDirection]).
  @override
  String direction() {
    String? found =
        EaInspector.recordedDirection() ?? EaInspector.topScreenDirection();
    if (found != null) return found;
    try {
      final queue = <Element>[?WidgetsBinding.instance.rootElement];
      var seen = 0;
      while (queue.isNotEmpty && seen++ < 400 && found == null) {
        final e = queue.removeAt(0);
        final w = e.widget;
        if (w is Directionality) {
          found = w.textDirection == TextDirection.rtl ? 'rtl' : 'ltr';
          break;
        }
        e.visitChildElements(queue.add);
      }
    } catch (_) {}
    return found ?? _localeDirection();
  }

  static const _rtl = {
    'ar',
    'he',
    'iw',
    'fa',
    'ur',
    'ps',
    'yi',
    'dv',
    'sd',
    'ug',
    'ckb',
  };

  static String _localeDirection() {
    try {
      final lang = WidgetsBinding
          .instance
          .platformDispatcher
          .locale
          .languageCode
          .toLowerCase();
      return _rtl.contains(lang) ? 'rtl' : 'ltr';
    } catch (_) {
      return 'ltr';
    }
  }

  @override
  String scrub(String text) => rt.redactor.scrubTextAfterShared(text);
  @override
  bool isSensitiveKey(String key) => rt.redactor.isSensitiveKey(key);

  @override
  Future<bool?> unmetered() async {
    final check = options.isUnmeteredNetwork;
    if (check == null) return null;
    try {
      return await check();
    } catch (_) {
      return null;
    }
  }

  @override
  void log(String message) {
    if (_logged.length < 50 && _logged.add(message)) {
      debugPrint('[bugcapsule] experience: $message');
    }
  }
}
