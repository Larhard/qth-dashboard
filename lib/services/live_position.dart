import 'package:flutter/foundation.dart';
import 'package:geolocator/geolocator.dart';

/// The latest foreground GPS fix, published by the dashboard's single
/// navigation position stream (HomeScreen → SensorLifecycle).
///
/// Screens pushed on top of the dashboard (e.g. the map) listen here instead
/// of opening a second GPS stream: the dashboard stays mounted and its stream
/// keeps running at the navigation power profile while they are visible, so a
/// listener costs nothing extra. Publishing with no listeners is a no-op.
/// Only foreground (screen-on) fixes are published.
abstract final class LivePosition {
  static final notifier = ValueNotifier<Position?>(null);

  static void publish(Position p) => notifier.value = p;
}
