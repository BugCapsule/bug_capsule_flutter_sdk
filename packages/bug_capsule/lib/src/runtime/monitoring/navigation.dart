import 'package:flutter/widgets.dart';

import '../experience_link.dart';
import 'hub.dart';

/// Screen transactions and navigation breadcrumbs for `Navigator` apps:
///
/// ```dart
/// MaterialApp(navigatorObservers: [BugCapsuleNavigatorObserver()], ...)
/// ```
///
/// Each page route that becomes visible starts a `navigation` transaction
/// named after the route (ids in path-like names become `:id`) and ends the
/// previous screen's. Dialogs and other popup routes are ignored. Apps using
/// `BugCapsuleGoRouter` get the same from it and do not need this observer.
///
/// With `BugCapsuleExperience` started, the same page routes are its screen
/// visits (push, pop and replace become `nav.change`).
class BugCapsuleNavigatorObserver extends NavigatorObserver {
  /// [routeName] names a route (default: `route.settings.name`; unnamed
  /// routes are skipped). Return a pattern, never ids.
  BugCapsuleNavigatorObserver({this.routeName});

  final String? Function(Route<dynamic> route)? routeName;

  @override
  void didPush(Route<dynamic> route, Route<dynamic>? previousRoute) {
    _track(added: route);
    _changed(route, previousRoute, 'push');
  }

  @override
  void didReplace({Route<dynamic>? newRoute, Route<dynamic>? oldRoute}) {
    _track(added: newRoute, removed: oldRoute);
    _changed(newRoute, oldRoute, 'replace');
  }

  /// Closing a dialog or popup returns to the same screen: not a navigation.
  @override
  void didPop(Route<dynamic> route, Route<dynamic>? previousRoute) {
    _track(removed: route);
    if (route is PageRoute) _changed(previousRoute, route, 'pop');
  }

  @override
  void didRemove(Route<dynamic> route, Route<dynamic>? previousRoute) =>
      _track(removed: route);

  /// EA-58d: the navigator's route stack, for finding the screen being
  /// recorded (the top page of the innermost visible navigator).
  void _track({Route<dynamic>? added, Route<dynamic>? removed}) {
    ExperienceLink.navigatorChanged(
      navigator,
      added: added,
      removed: removed,
      name: _name,
    );
  }

  /// EA-58d: a route change in a navigator that is out of view (an
  /// inactive `IndexedStack` tab) is not the screen.
  bool _hidden() {
    final nav = navigator;
    final hidden = ExperienceLink.navigatorHidden;
    if (nav == null || hidden == null) return false;
    try {
      return hidden(nav);
    } catch (_) {
      return false;
    }
  }

  void _changed(Route<dynamic>? to, Route<dynamic>? from, String kind) {
    if (to is! PageRoute) return;
    final hub = MonitoringHub.current;
    // EA-58e/58f: hidden navigators, and the pages a router integration
    // names, never become the screen. Pageless routes (an imperative push)
    // do, with no navigator: the router's screens are not synced.
    final out = _hidden();
    final owned = ExperienceLink.routerOwns(to);
    final hidden = out || owned;
    // EA-58f: back from a pageless route onto the router's page: the
    // router's screen again (the router itself does not see the pop).
    final restore =
        owned &&
        kind == 'pop' &&
        from is PageRoute &&
        !ExperienceLink.routerOwns(from) &&
        !out;
    if (restore) {
      final screen = ExperienceLink.routerScreen;
      if (screen == null) {
      } else if (ExperienceLink.listening) {
        ExperienceLink.route(screen, kind);
      } else {
        ExperienceLink.noteRoute(() => screen);
      }
    }
    if (hub == null && !ExperienceLink.listening) {
      if (hidden) return;
      // Nothing listens: the app's routeName callback is not called; the
      // route is named only if Experience Analytics starts on it.
      final ref = WeakReference<Route<dynamic>>(to);
      ExperienceLink.noteRoute(() {
        final r = ref.target;
        return r == null ? null : _name(r);
      });
      return;
    }
    String? name;
    try {
      name = _name(to);
    } catch (_) {
      return; // never break navigation
    }
    if (name == null) return;
    if (hidden) {
      // Not the screen (or named by the router); monitoring still sees it.
    } else if (ExperienceLink.listening) {
      ExperienceLink.route(
        name,
        kind,
        navigator: ExperienceLink.routerOwnsScreens ? null : navigator,
      );
    } else {
      ExperienceLink.noteRoute(() => name);
    }
    if (hub == null) return;
    try {
      hub.navigationBreadcrumb(name, from: from == null ? null : _name(from));
      hub.onNavigation(name);
    } catch (_) {
      // Monitoring never breaks navigation.
    }
  }

  String? _name(Route<dynamic> route) =>
      routeName == null ? route.settings.name : routeName!(route);
}
