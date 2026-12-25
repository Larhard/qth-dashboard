import 'dart:async';

import 'package:flutter/widgets.dart';

import '../config/tuning.dart';
import '../models/poi_category.dart';
import 'poi_service.dart';
import 'reference_service.dart';

/// Keeps the reference tables the map / Nearby list loaded for a short while
/// after they close ([PoiTuning.screenTablesKeep]), so going back in does not
/// read and index all of them again (seconds of CPU with the world
/// playground table).
///
/// Only while the app is in front: going to the background or a system memory
/// warning frees them at once, so the background / overlay footprint stays
/// that of the dashboard's table alone.
class ScreenDataKeep with WidgetsBindingObserver {
  ScreenDataKeep._();
  static final instance = ScreenDataKeep._();

  int _screens = 0; // map / Nearby screens open
  bool _pending = false; // closed screens left tables to free
  bool _observing = false;
  Timer? _timer;

  /// A screen showing many tables opened: nothing is freed under it.
  void opened() {
    _screens++;
    _timer?.cancel();
  }

  /// Such a screen closed (call after [releaseLater]).
  void closed() {
    if (_screens > 0) _screens--;
    _schedule();
  }

  /// Free every table but the dashboard's, later.
  void releaseLater() {
    final keep = PoiService.instance.dashboardCategories;
    if (!PoiCategory.values.any((c) => !keep.contains(c) && ReferenceService.instance.isLoaded(c))) {
      return; // nothing extra is loaded: no timer
    }
    if (!_observing) {
      _observing = true;
      WidgetsBinding.instance.addObserver(this);
    }
    _pending = true;
    _schedule();
  }

  /// Frees now what was waiting (no-op while a screen is open).
  void releaseNow() {
    if (_screens > 0 || !_pending) return;
    _timer?.cancel();
    _pending = false;
    ReferenceService.instance.retainOnly(PoiService.instance.dashboardCategories);
  }

  void _schedule() {
    if (_screens > 0 || !_pending) return;
    _timer?.cancel();
    _timer = Timer(PoiTuning.screenTablesKeep, releaseNow);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused || state == AppLifecycleState.detached) releaseNow();
  }

  @override
  void didHaveMemoryPressure() => releaseNow();
}
