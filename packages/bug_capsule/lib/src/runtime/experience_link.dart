import 'dart:io';

import 'package:flutter/widgets.dart';

import '../core/redaction.dart';
import 'config.dart';
import 'remote_config.dart';

/// Runtime → Experience Analytics signals. Null hooks change nothing: an
/// app that never calls `BugCapsuleExperience.start` runs exactly as before.
abstract interface class ExperienceHooks {
  void onLifecycle(AppLifecycleState state);
  void onCollectionDisabled();
  Future<void> onLocalDataCleared();
  void onRemoteConfig();

  /// An error reported to monitoring (or captured as a failure): the
  /// monitoring event id, the active trace and, once it is queued, the
  /// capsule id. Never the message.
  void onError({
    String? eventId,
    String? traceId,
    Future<String?>? capsule,
    required bool handled,
    required String kind,
  });
  Future<void> dispose();
}

/// What Experience Analytics reads from the SDK runtime (not exported).
abstract interface class ExperienceRuntime {
  BugCapsuleConfig get config;
  BugCapsuleBackendConfig? get backend;
  Future<Directory?> storageRoot();

  /// Null without a backend, or after collection was switched off.
  RemoteConfigController? get remote;

  /// Collection consent on, capture enabled in the app config, no replay.
  bool get collecting;
  String get sdkVersion;
  String? get release;
  String get environment;

  /// The current release-health session id (crash-free linkage).
  String? get monitoringSid;
  String? get traceId;

  /// The capsule capture decision for this process (contract §6.2).
  String get captureDecision;
  Redactor get redactor;
  ExperienceHooks? get hooks;
  set hooks(ExperienceHooks? value);
}

/// Shared registry between the runtime, the navigation integrations and
/// Experience Analytics.
abstract final class ExperienceLink {
  /// Set by `BugCapsule.init` (outside replay), cleared on dispose.
  static ExperienceRuntime? runtime;

  /// The last page route the navigation integrations saw (also before
  /// Experience Analytics started), used as the initial screen.
  static String? lastRoute;

  /// Called by the navigation integrations with the route name or pattern
  /// and `push`, `pop`, `replace` or `back`.
  static void Function(String name, String kind)? routeListener;

  /// The consent choice saved on the device, read at `BugCapsule.init` (so
  /// `BugCapsuleExperience.consent` is right before `start()`).
  static ({bool? analytics, bool? recording})? savedConsent;

  /// Called once when `BugCapsule.init` sets [runtime] (a consent choice
  /// made before init is saved then).
  static void Function()? onRuntimeReady;

  /// The last page route of an observer, named only when needed: the app's
  /// `routeName` callback is not called while Experience Analytics is off.
  static String? Function()? _lazyLast;

  static void noteRoute(String? Function() name) => _lazyLast = name;

  static String? get lastRouteName {
    final lazy = _lazyLast;
    if (lazy != null) {
      _lazyLast = null;
      try {
        lastRoute = lazy() ?? lastRoute;
      } catch (_) {}
    }
    return lastRoute;
  }

  static bool get listening => routeListener != null;

  /// [navigator]: EA-58d, the navigator the route is in (null from
  /// integrations that have none, such as GoRouter's delegate).
  static void route(String name, String kind, {NavigatorState? navigator}) {
    _lazyLast = null;
    lastRoute = name;
    lastNavigator = navigator == null ? null : WeakReference(navigator);
    try {
      routeListener?.call(name, kind);
    } catch (_) {
      // Analytics never break navigation.
    }
  }

  /// EA-58e (D145 b): set when a router integration (`BugCapsuleGoRouter`)
  /// is attached. Its full matched location template is then the only name
  /// of the pages it builds (page-backed routes, `settings is Page`):
  /// navigator observers keep each navigator's routes (visibility,
  /// direction) but never name those. EA-58f (D148 b): pageless routes
  /// (an imperative `Navigator.push`) still name the screen.
  static bool routerOwnsScreens = false;

  /// EA-58f: the router's current screen (its last pattern), restored when
  /// a pageless route is popped back onto one of its pages.
  static String? routerScreen;

  /// EA-58f: whether [route] is a page the router integration names.
  static bool routerOwns(Route<dynamic>? route) =>
      routerOwnsScreens && route?.settings is Page<Object?>;

  /// EA-58d: the navigator of the last [route] (null when unknown).
  static WeakReference<NavigatorState>? lastNavigator;

  /// EA-58d: whether a navigator is out of view (an inactive tab, a page
  /// under an opaque route). Set by Experience Analytics; while null every
  /// navigator counts as visible. A hidden navigator's routes never become
  /// the screen.
  static bool Function(NavigatorState navigator)? navigatorHidden;

  /// EA-58d: the routes of every observed navigator, bottom to top, held
  /// weakly, so Experience Analytics can find the screen being recorded:
  /// the top page route of the innermost visible navigator.
  static final List<EaNavigatorRoutes> navigators = [];

  static EaNavigatorRoutes? _routesOf(NavigatorState? nav, bool create) {
    if (nav == null) return null;
    navigators.removeWhere((r) => r.navigator.target == null);
    for (final r in navigators) {
      if (identical(r.navigator.target, nav)) return r;
    }
    if (!create) return null;
    final r = EaNavigatorRoutes(WeakReference(nav));
    navigators.add(r);
    return r;
  }

  /// Records a route change of [nav]: [added] on top (or in place of
  /// [removed]), [removed] taken out. [name] names a page route as the
  /// observer does.
  static void navigatorChanged(
    NavigatorState? nav, {
    Route<dynamic>? added,
    Route<dynamic>? removed,
    required String? Function(Route<dynamic>) name,
  }) {
    try {
      final r = _routesOf(nav, added != null);
      if (r == null) return;
      r.name = name;
      r.routes.removeWhere((w) => w.target == null || !w.target!.isActive);
      final at = removed == null
          ? -1
          : r.routes.indexWhere((w) => identical(w.target, removed));
      if (at >= 0) r.routes.removeAt(at);
      if (added != null) {
        r.routes.removeWhere((w) => identical(w.target, added));
        r.routes.insert(at >= 0 ? at : r.routes.length, WeakReference(added));
      }
    } catch (_) {
      // Analytics never break navigation.
    }
  }
}

/// EA-58d: one observed navigator's routes, bottom to top.
final class EaNavigatorRoutes {
  EaNavigatorRoutes(this.navigator);
  final WeakReference<NavigatorState> navigator;
  final List<WeakReference<Route<dynamic>>> routes = [];
  String? Function(Route<dynamic>) name = (r) => r.settings.name;

  /// The top route that is a page (dialogs, sheets and other popups sit
  /// over the page they belong to), or null.
  PageRoute<dynamic>? get topPage {
    for (final w in routes.reversed) {
      final r = w.target;
      if (r is PageRoute && r.isActive) return r;
    }
    return null;
  }
}
