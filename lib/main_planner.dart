/// Entry point of the web planner ("QTH Planner"): a PC-browser map for
/// planning — online OSM / OpenTopoMap tiles, the bundled POI lists, waypoints
/// moved to / from the phone as GPX.
///
///   flutter build web --release -t lib/main_planner.dart   (scripts/build_web.*)
///
/// Addresses are plain paths (/bandplan, /poi/sota/SP/TA-010, /map?lat=…;
/// lib/planner/planner_routes.dart); the server answers those paths with
/// index.html (deploy/nginx/qth.conf, docs/hosting.md).
///
/// Keep this import graph web-safe: no dart:io, no platform channels, no
/// flutter_compass / geolocator-driven screens, no flutter_map_mbtiles.
library;

import 'services/memory_caps.dart';
import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/services.dart' show BrowserContextMenu;
import 'package:flutter/widgets.dart';
import 'package:flutter_web_plugins/url_strategy.dart' show usePathUrlStrategy;
import 'package:get_storage/get_storage.dart';

import 'planner/planner_app.dart';
import 'planner/planner_controller.dart';
import 'planner/planner_data.dart';
import 'services/activation_service.dart';
import 'services/data_licence_registry.dart';
import 'services/reference_service.dart';
import 'services/waypoint_service.dart';

Future<void> main() async {
  usePathUrlStrategy(); // /bandplan, not /#/bandplan (no-op off the web)
  WidgetsFlutterBinding.ensureInitialized();
  applyMemoryCaps(); // image cache cap (phone browsers)
  registerDataLicences(); // map / data credits on the licences page (More menu)
  // Right-click on the map adds a waypoint instead of the browser menu.
  if (kIsWeb) await BrowserContextMenu.disableContextMenu();
  await GetStorage.init(); // localStorage on web
  WaypointService.instance.load();
  ActivationService.instance.init(); // activation dates + "Show" filter (localStorage)
  await ReferenceService.instance.init(); // bundled manifest only on web
  runApp(PlannerApp(controller: PlannerController(data: ServicePlannerData())));
}
