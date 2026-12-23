/// The browser's [GeoSource] (see planner_geo.dart), chosen at compile time:
///   • `planner_geo_web.dart` — navigator.geolocation via package:web;
///   • `planner_geo_io.dart`  — phone / desktop / tests: none.
library;

export 'planner_geo_web.dart' if (dart.library.io) 'planner_geo_io.dart';
