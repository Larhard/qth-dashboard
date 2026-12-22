/// The web planner app shell: theme (same black / Palette look as the phone
/// app, day or strict-red night) around [PlannerScreen].
library;

import 'package:flutter/material.dart';

import '../map/basemap_layer.dart';
import '../map/tile_cache/tile_cache_backend.dart' show TileCacheAdmin;
import '../services/activation_zone_service.dart' show ActivationZoneService;
import '../services/offline_bridge.dart' show OfflineBridge;
import '../services/pinned_zones_service.dart' show PinnedZones;
import '../theme/material_theme.dart';
import '../theme/palette.dart';
import 'planner_activations.dart';
import 'planner_controller.dart';
import 'planner_screen.dart';

class PlannerApp extends StatelessWidget {
  final PlannerController controller;

  /// Test hook: basemap loader for "Basemap only" (defaults to the bundled one).
  final BasemapStore? basemapStore;

  /// Test hook: activation import / export file access.
  final PlannerActivationIo activationIo;

  /// Loads the selected POI's activation zone (tests inject one).
  final ActivationZoneService? zoneService;

  /// Pinned zones (tests inject one; default [PinnedZones.instance]).
  final PinnedZones? pinnedZones;

  /// Offline mode bridge (tests inject a fake; default: the browser's).
  final OfflineBridge? offline;

  /// Online-tile cache behind "Map tile cache…" (tests inject one; default:
  /// the platform's, IndexedDB in the browser).
  final TileCacheAdmin? tileCache;

  const PlannerApp(
      {super.key,
      required this.controller,
      this.basemapStore,
      this.activationIo = const PlannerActivationIo(),
      this.zoneService,
      this.pinnedZones,
      this.offline,
      this.tileCache});

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: controller,
      builder: (context, _) => MaterialApp(
        title: 'QTH Planner',
        debugShowCheckedModeBanner: false,
        theme: plannerTheme(controller.dayMode),
        home: PlannerScreen(
            controller: controller,
            basemapStore: basemapStore,
            activationIo: activationIo,
            zoneService: zoneService,
            pinnedZones: pinnedZones,
            offline: offline,
            tileCache: tileCache),
      ),
    );
  }
}

/// The phone app's theme ([paletteTheme]: full Palette scheme, black surfaces,
/// Palette ripples / tooltips / text / cards so nothing grey, pink or white shows
/// at night — also on the licence page) plus the planner's desktop extras.
ThemeData plannerTheme(bool dayMode) {
  final p = Palette.of(dayMode);
  return paletteTheme(p).copyWith(
    inputDecorationTheme: InputDecorationTheme(
      isDense: true,
      hintStyle: TextStyle(color: p.textDim),
      labelStyle: TextStyle(color: p.textSecondary),
      enabledBorder: OutlineInputBorder(borderSide: BorderSide(color: p.border)),
      focusedBorder: OutlineInputBorder(borderSide: BorderSide(color: p.textSecondary)),
      border: OutlineInputBorder(borderSide: BorderSide(color: p.border)),
    ),
    dialogTheme: DialogThemeData(
      backgroundColor: p.sheetBg,
      surfaceTintColor: Colors.transparent,
      titleTextStyle: TextStyle(color: p.textPrimary, fontSize: 18),
      contentTextStyle: TextStyle(color: p.textSecondary, fontSize: 14),
    ),
    popupMenuTheme: PopupMenuThemeData(
      color: p.sheetBg,
      surfaceTintColor: Colors.transparent,
      textStyle: TextStyle(color: p.textPrimary, fontSize: 14),
    ),
    snackBarTheme: SnackBarThemeData(
      backgroundColor: p.snackBg,
      contentTextStyle: TextStyle(color: p.pick(kDFg1, kN1)),
      actionTextColor: p.nav,
    ),
    textButtonTheme: TextButtonThemeData(style: TextButton.styleFrom(foregroundColor: p.nav)),
    progressIndicatorTheme: ProgressIndicatorThemeData(color: p.nav, linearTrackColor: Colors.transparent),
    listTileTheme: ListTileThemeData(textColor: p.textPrimary, iconColor: p.textSecondary),
  );
}
