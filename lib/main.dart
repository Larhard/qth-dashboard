import 'package:flutter/material.dart';
import 'utils/units.dart';
import 'package:flutter/services.dart' show SystemChrome, SystemUiMode;
import 'package:get_storage/get_storage.dart';
import 'screens/home_screen.dart';
import 'services/data_licence_registry.dart';
import 'services/activation_service.dart';
import 'services/city_service.dart';
import 'services/poi_service.dart';
import 'services/reference_service.dart';
import 'services/waypoint_service.dart';
import 'utils/app_info.dart';

void main() async {
  WidgetsFlutterBinding.ensureInitialized();
  SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
  registerDataLicences(); // data notices on the licences page (shared with the planner)
  await GetStorage.init();
  await AppInfo.load(); // version from pubspec via package metadata
  WaypointService.instance.load();
  await CityService.instance.load();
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
    final p = Palette.of(_dayMode);
    return MaterialApp(
      title: 'QTH Dashboard',
      debugShowCheckedModeBanner: false,
      theme: ThemeData.dark().copyWith(
        scaffoldBackgroundColor: Colors.black,
        // Disable M3 scroll-under surface tint (turns AppBars grey on scroll).
        appBarTheme: const AppBarTheme(
          backgroundColor: Colors.black,
          scrolledUnderElevation: 0,
          surfaceTintColor: Colors.transparent,
          elevation: 0,
        ),
        bottomSheetTheme: const BottomSheetThemeData(
          backgroundColor: Colors.black,
          surfaceTintColor: Colors.transparent,
          elevation: 0,
        ),
        colorScheme: const ColorScheme.dark(
          surface: Colors.black,
          surfaceTint: Colors.transparent,
        ),
        // Ink ripple / tap highlight — default white causes a grey flash in
        // night mode.  Use palette colours so every InkWell stays on-theme.
        splashColor:     p.rippleMuted.withValues(alpha: 0.22),
        highlightColor:  p.pick(kDFg3, kN1).withValues(alpha: 0.10),
        // TabBar overlay specifically — overlayColor takes precedence over
        // splashColor inside a TabBar so we set it explicitly as well.
        tabBarTheme: TabBarThemeData(
          overlayColor: WidgetStateProperty.resolveWith((states) {
            if (states.contains(WidgetState.pressed)) {
              return p.rippleMuted.withValues(alpha: 0.22);
            }
            if (states.contains(WidgetState.hovered)) {
              return p.rippleMuted.withValues(alpha: 0.10);
            }
            return Colors.transparent;
          }),
        ),
        // Tooltips: mode-aware so day and night each get the correct palette.
        //   Day  — matches snackbars: dark charcoal bg (kDSnackBg) + near-white text (kDFg1)
        //   Night — no greys allowed: near-black red bg (kNBg) + primary red text (kN1)
        tooltipTheme: TooltipThemeData(
          decoration: BoxDecoration(
            color: p.snackBg,
            borderRadius: BorderRadius.circular(4),
          ),
          textStyle: TextStyle(
            color: p.pick(kDFg1, kN1),
            fontSize: 12,
            fontWeight: FontWeight.w400,
          ),
          waitDuration: const Duration(milliseconds: 600),
        ),
      ),
      home: const HomeScreen(),
    );
  }
}
