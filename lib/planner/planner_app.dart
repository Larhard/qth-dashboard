/// The web planner app shell: theme (same black / Palette look as the phone
/// app, day or strict-red night) and the address router (planner_router.dart:
/// the map [PlannerScreen] with the bandplan / program guide screens above
/// it, bookmarkable plain-path addresses).
library;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../map/basemap_layer.dart';
import '../map/qth_map.dart' show QthMap;
import '../map/tile_cache/tile_cache_backend.dart' show TileCacheAdmin;
import '../models/poi_category.dart';
import '../services/activation_zone_service.dart' show ActivationZoneService;
import '../services/offline_bridge.dart' show OfflineBridge;
import '../services/pinned_zones_service.dart' show PinnedZones;
import '../theme/material_theme.dart';
import '../theme/palette.dart';
import '../widgets/bandplan_screen.dart' show BandplanScreen;
import '../widgets/keyboard_nav.dart';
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

  /// Opens an external link (tests inject a fake); default: url_launcher.
  final Future<bool> Function(Uri url)? openLink;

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
      this.openLink,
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
        openLink: widget.openLink,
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
            (
              key: ValueKey('planner_guide_${cat.id}'),
              child: ProgramGuideScreen(
                  category: cat,
                  dayMode: c.dayMode,
                  // h / l: the neighbour's guide in place of this one.
                  onOpenProgram: (next) => _router.replace(GuidesLocation(program: next.id))),
            ),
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
        builder: (context, child) => FocusRing(
          color: Palette.of(c.dayMode).day ? Palette.of(c.dayMode).focus : Palette.of(c.dayMode).textPrimary,
          child: Focus(
            canRequestFocus: false,
            skipTraversal: true,
            onKeyEvent: _onKey,
            child: child ?? const SizedBox.shrink(),
          ),
        ),
      ),
    );
  }

  /// The planner's keys, in layers (the deepest widget sees a key first:
  /// screens, dialogs, the picker and the palette handle their own keys):
  ///
  /// - a dialog / sheet / menu in front: the generic keys (j k / arrows
  ///   move between controls, Ctrl+D / PgDn scroll, q closes; Esc, Enter
  ///   and Space are Flutter's own);
  /// - a text field focused: only Esc (leaves the field);
  /// - a page pushed over the router (licences, bandplan settings, a guide
  ///   opened from POI details): Esc / q go back, the general commands
  ///   (? : d b g) work, then the generic keys;
  /// - the map page with a control focused (Tab): arrows / h j k l move
  ///   between controls, Esc gives the keyboard back to the map, Enter /
  ///   Space press the control; other keys are commands;
  /// - else the command registry (planner_shortcuts.dart).
  KeyEventResult _onKey(FocusNode _, KeyEvent e) {
    final d = _keys.dispatcher;
    if (d == null || e is KeyUpEvent) return KeyEventResult.ignored;
    final nav = _router.navigatorKey.currentState;
    Route<dynamic>? top;
    nav?.popUntil((r) {
      top = r; // the topmost route (nothing is popped)
      return true;
    });
    final chord = chordOf(e);
    final repeat = e is KeyRepeatEvent;
    final focus = FocusManager.instance.primaryFocus;
    void back() {
      if (!repeat) nav?.maybePop();
    }

    if (top is PopupRoute) {
      if (textInputFocused()) return KeyEventResult.ignored;
      return genericNavKey(chord, within: focus?.context, close: back);
    }
    if (textInputFocused()) {
      if (e is KeyDownEvent && e.logicalKey == LogicalKeyboardKey.escape) {
        focus!.unfocus(disposition: UnfocusDisposition.previouslyFocusedChild);
        return KeyEventResult.handled;
      }
      return KeyEventResult.ignored;
    }
    if (top != null && top!.settings is! Page) {
      if (chord == KeyChord.esc || chord == const KeyChord.char('q')) {
        back();
        return KeyEventResult.handled;
      }
      final r = d.handle(chord, KeyContext.screen, repeat: repeat);
      if (r == KeyEventResult.handled) return r;
      return genericNavKey(chord, within: focus?.context, close: back);
    }
    final l = _router.location;
    final where = l is BandplanLocation || l is GuidesLocation ? KeyContext.screen : KeyContext.map;
    if (where == KeyContext.map && _onControl(focus) && chord != null) {
      if (chord == KeyChord.esc) {
        _keys.mapFocus?.requestFocus();
        return KeyEventResult.handled;
      }
      if (chord == KeyChord.enter || chord == KeyChord.space) return KeyEventResult.ignored;
      final v = chord.ctrl ? 0 : listMoveOf(chord);
      if (v != 0) {
        moveFocus(v);
        return KeyEventResult.handled;
      }
      if (chord == KeyChord.left || chord == const KeyChord.char('h') || chord == KeyChord.right ||
          chord == const KeyChord.char('l')) {
        moveFocus(chord == KeyChord.left || chord == const KeyChord.char('h') ? -1 : 1, horizontal: true);
        return KeyEventResult.handled;
      }
    }
    return d.handle(chord, where, repeat: repeat);
  }

  /// A control of the map page has the keyboard (not the map, not a scope).
  bool _onControl(FocusNode? f) {
    if (f == null || f is FocusScopeNode || f.skipTraversal || identical(f, _keys.mapFocus)) return false;
    return f.context?.findAncestorWidgetOfExactType<QthMap>() == null;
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
