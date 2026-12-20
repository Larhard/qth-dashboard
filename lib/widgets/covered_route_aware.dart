import 'package:flutter/widgets.dart';

/// Registered in the phone app's `MaterialApp.navigatorObservers` (main.dart).
/// Only full-page routes count: a dialog or bottom sheet leaves the page
/// underneath visible, so it does not "cover" it.
final RouteObserver<PageRoute<dynamic>> appRouteObserver = RouteObserver<PageRoute<dynamic>>();

/// Knows whether another full page is pushed on top of this one ([covered]).
///
/// A covered page stays mounted but is not visible, so rebuilding it is wasted
/// work — and with an expensive page on top (the map) every frame scheduled
/// below re-rasterises the whole screen. Sensor-driven refreshes go through
/// [refresh], which only updates state while covered; uncovering rebuilds once.
/// [onCovered] / [onUncovered] let the page pause and resume its own sources.
mixin CoveredRouteAware<T extends StatefulWidget> on State<T> implements RouteAware {
  /// The observer to subscribe to (tests may override).
  RouteObserver<PageRoute<dynamic>> get routeObserver => appRouteObserver;

  bool _covered = false;
  PageRoute<dynamic>? _route;

  /// True while another full page is on top of this one.
  bool get covered => _covered;

  /// Called when a page is pushed on top.
  void onCovered() {}

  /// Called when the page on top is popped (before the single rebuild).
  void onUncovered() {}

  /// setState for display refreshes: while [covered], [fn] still runs (state
  /// stays current) but no rebuild is scheduled.
  void refresh([VoidCallback? fn]) {
    if (!mounted) return;
    if (_covered) {
      fn?.call();
      return;
    }
    setState(fn ?? () {});
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final r = ModalRoute.of(context);
    final page = r is PageRoute<dynamic> ? r : null;
    if (page == _route) return;
    if (_route != null) routeObserver.unsubscribe(this);
    _route = page;
    if (page != null) routeObserver.subscribe(this, page);
  }

  @override
  void dispose() {
    if (_route != null) routeObserver.unsubscribe(this);
    super.dispose();
  }

  @override
  void didPushNext() {
    if (_covered) return;
    _covered = true;
    onCovered();
  }

  @override
  void didPopNext() {
    if (!_covered) return;
    _covered = false;
    onUncovered();
    if (mounted) setState(() {});
  }

  @override
  void didPush() {}

  @override
  void didPop() {}
}
