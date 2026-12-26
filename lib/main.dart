import 'services/memory_caps.dart';
import 'package:flutter/material.dart';
import 'utils/units.dart';
import 'package:flutter/services.dart' show SystemChrome, SystemUiMode;
import 'package:get_storage/get_storage.dart';
import 'screens/home_screen.dart';
import 'theme/material_theme.dart';
import 'widgets/anchor_alarm_overlay.dart';
import 'widgets/covered_route_aware.dart';
import 'services/data_licence_registry.dart';
import 'services/activation_service.dart';
import 'services/city_service.dart';
import 'services/poi_service.dart';
import 'services/reference_service.dart';
import 'services/waypoint_service.dart';
import 'utils/app_info.dart';

void main() async {
  WidgetsFlutterBinding.ensureInitialized();
  applyMemoryCaps(); // image cache cap (2 GB phones)
  SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
  registerDataLicences(); // data notices on the licences page (shared with the planner)
  await GetStorage.init();
  await AppInfo.load(); // version from pubspec via package metadata
  WaypointService.instance.load();
  // City / port lists load on demand (PoiService.init preloads the shown
  // one); the dashboard shows no POI until it is in (as for a reference table
  // still loading), never another list's place (§5.4).
  CityService.instance.startLazy();
  await ReferenceService.instance.init(); // bundled + downloaded reference lists
  PoiService.instance.init(); // enabled categories, current cycle position
  ActivationService.instance.init(); // activation dates + list / map filter
  runApp(const QthHelperApp());
}

// QthHelperApp is stateful so the Material theme can react to day/night toggles
// and give tooltips (and any future theme-level overrides) the correct palette.
class QthHelperApp extends StatefulWidget {
  const QthHelperApp({super.key});

  @override
  State<QthHelperApp> createState() => _QthHelperAppState();
}

class _QthHelperAppState extends State<QthHelperApp> {
  bool _dayMode = GetStorage().read<bool>('day_mode') ?? true;
  VoidCallback? _modeListener;

  @override
  void initState() {
    super.initState();
    // Rebuild the theme whenever the user toggles day / night mode.
    _modeListener = GetStorage().listenKey(
      'day_mode',
      (value) => setState(() => _dayMode = value as bool? ?? true),
    );
  }

  @override
  void dispose() {
    _modeListener?.call(); // cancels the GetStorage listener
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'QTH Dashboard',
      debugShowCheckedModeBanner: false,
      // Full Palette scheme (lib/theme/material_theme.dart): no M3 purple /
      // white defaults leak into buttons, chips, text selection or the licence
      // page at night.
      theme: paletteTheme(Palette.of(_dayMode)),
      // HomeScreen pauses its compass / UI refresh while a page covers it.
      navigatorObservers: [appRouteObserver],
      // The anchor alarm overlay sits ABOVE the Navigator: it covers every
      // route, dialog and sheet and the dashboard's waiting / blocked states.
      builder: (context, child) =>
          AnchorAlarmHost(dayMode: _dayMode, child: child ?? const SizedBox.shrink()),
      home: const HomeScreen(),
    );
  }
}
