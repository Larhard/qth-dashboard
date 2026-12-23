/// The web planner app shell: theme (same black / Palette look as the phone
/// app, day or strict-red night) and the address router (planner_router.dart:
/// the map [PlannerScreen] with the bandplan / program guide screens above
/// it, bookmarkable plain-path addresses).
library;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../map/basemap_layer.dart';
import '../map/tile_cache/tile_cache_backend.dart' show TileCacheAdmin;
import '../models/poi_category.dart';
import '../services/activation_zone_service.dart' show ActivationZoneService;
import '../services/offline_bridge.dart' show OfflineBridge;
import '../services/pinned_zones_service.dart' show PinnedZones;
import '../theme/material_theme.dart';
import '../theme/palette.dart';
import '../widgets/bandplan_screen.dart' show BandplanScreen;
import '../widgets/program_guide_screen.dart' show ProgramGuideScreen, ProgramListScreen;
import 'planner_activations.dart';
import 'planner_controller.dart';
import 'planner_geo.dart' show GeoSource;
import 'planner_history.dart';
import 'planner_router.dart';
import 'planner_screen.dart';
import 'planner_shortcuts.dart';

class PlannerApp extends StatefulWidget {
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

  /// "Use my location" (tests inject a fake; default: the browser's
  /// geolocation, off until the user turns it on).
  final GeoSource? geo;

  /// The browser's Back (default: `window.history.back()` on the web, none
  /// elsewhere); tests inject a fake browser history.
  final VoidCallback? Function() historyBack;

  const PlannerApp(
      {super.key,
      required this.controller,
      this.basemapStore,
      this.activationIo = const PlannerActivationIo(),
      this.zoneService,
      this.pinnedZones,
      this.offline,
      this.tileCache,
      this.geo,
      this.historyBack = browserHistoryBack});

  @override
  State<PlannerApp> createState() => _PlannerAppState();
}

class _PlannerAppState extends State<PlannerApp> {
  PlannerController get c => widget.controller;

  /// The keyboard: the map screen attaches its command dispatcher here.
  final _keys = PlannerKeys();

  late final PlannerRouterDelegate _router = PlannerRouterDelegate(
    historyBack: widget.historyBack(),
    buildMap: (_) => PlannerScreen(
        controller: c,
        nav: _router,
        basemapStore: widget.basemapStore,
        activationIo: widget.activationIo,
        zoneService: widget.zoneService,
        pinnedZones: widget.pinnedZones,
        offline: widget.offline,
        tileCache: widget.tileCache,
        geo: widget.geo,
        keys: _keys),
    screensFor: _screens,
  );

  /// The screens above the map for an address (bandplan, program guides).
  List<PlannerScreenPage> _screens(PlannerLocation l) {
    switch (l) {
      case BandplanLocation(:final band, :final region):
        final v = c.currentView;
        return [
          (
            key: const ValueKey('planner_bandplan'),
            child: BandplanScreen(
                key: ValueKey(l),
                dayMode: c.dayMode,
                lat: v.lat,
                lon: v.lon,
                from: 'the map centre',
                initialBand: band,
                region: region),
          ),
        ];
      case GuidesLocation(:final program):
        final cat = program == null ? null : PoiCategory.byId(program);
        return [
          (
            key: const ValueKey('planner_guides'),
            child: ProgramListScreen(
                dayMode: c.dayMode, onOpen: (cat) => _router.go(GuidesLocation(program: cat.id))),
          ),
          if (cat != null)
            (key: ValueKey('planner_guide_${cat.id}'), child: ProgramGuideScreen(category: cat, dayMode: c.dayMode)),
        ];
      case MapLocation() || PoiLocation() || SearchLocation() || UnknownLocation():
        return const [];
    }
  }

  @override
  void dispose() {
    _router.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: c,
      builder: (context, _) => MaterialApp.router(
        title: 'QTH Planner',
        debugShowCheckedModeBanner: false,
        theme: plannerTheme(c.dayMode),
        routerDelegate: _router,
        routeInformationParser: const PlannerRouteParser(),
        // Above the Router (so every page's keys pass here), below the app's
        // default shortcuts (so Esc still dismisses dialogs).
        builder: (context, child) => Focus(
          canRequestFocus: false,
          skipTraversal: true,
          onKeyEvent: _onKey,
          child: child ?? const SizedBox.shrink(),
        ),
      ),
    );
  }

  /// The planner's shortcuts (planner_shortcuts.dart): only with a page in
  /// front (dialogs, sheets, menus and the palette handle their own keys —
  /// Esc closes them) and no text field focused (there Esc leaves the field).
  KeyEventResult _onKey(FocusNode _, KeyEvent e) {
    final d = _keys.dispatcher;
    if (d == null || e is KeyUpEvent) return KeyEventResult.ignored;
    Route<dynamic>? top;
    _router.navigatorKey.currentState?.popUntil((r) {
      top = r; // the topmost route (nothing is popped)
      return true;
    });
    if (top is PopupRoute) return KeyEventResult.ignored;
    final focus = FocusManager.instance.primaryFocus;
    if (focus?.context?.findAncestorStateOfType<EditableTextState>() != null) {
      if (e is KeyDownEvent && e.logicalKey == LogicalKeyboardKey.escape) {
        focus!.unfocus();
        return KeyEventResult.handled;
      }
      return KeyEventResult.ignored;
    }
    final l = _router.location;
    final where = l is BandplanLocation || l is GuidesLocation ? KeyContext.screen : KeyContext.map;
    return d.handle(chordOf(e), where, repeat: e is KeyRepeatEvent);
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
