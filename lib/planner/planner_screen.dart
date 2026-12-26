/// Main planner layout: toolbar, POI category chips (multi-select), the map
/// with search / legend / POI details on top, and the waypoint side panel.
///
/// Keyboard (S30): the screen is the [PlannerCommandHost] of the command
/// registry (planner_shortcuts.dart); the app shell (planner_app.dart) feeds
/// it the keys.
library;

import 'dart:math' as math;

import 'package:flutter/gestures.dart' show kSecondaryMouseButton;
import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart' show CameraFit, KeyboardOptions, LatLngBounds, MapCamera, MapController;
import 'package:get_storage/get_storage.dart';
import 'package:latlong2/latlong.dart' show LatLng;
import 'package:url_launcher/url_launcher.dart' as launcher;

import '../config/tuning.dart';
import '../map/activation_zone.dart' show ActivationZoneShape, ZoneSource;
import '../map/basemap_layer.dart';
import '../map/map_projection.dart' show zoomToShowRadius;
import '../map/map_tiles.dart' show attributionLinkFor, mapAttributionText;
import '../map/nav_layers.dart';
import '../map/poi_activation.dart';
import '../map/poi_source.dart';
import '../map/qth_map.dart';
import '../map/search_area_layer.dart';
import '../map/tile_cache/platform_tile_cache.dart';
import '../map/tile_cache/tile_cache_backend.dart' show TileCacheAdmin;
import '../map/tile_cache/tile_cache_settings_tile.dart' show showTileCacheDialog;
import '../models/activation_log.dart';
import '../models/city.dart';
import '../models/poi_category.dart';
import '../models/pinned_zone.dart';
import '../models/poi_hit.dart';
import '../models/poi_user_data.dart';
import '../refdata/ref_table.dart';
import '../services/activation_service.dart';
import '../services/activation_zone_service.dart';
import '../services/offline_bridge.dart';
import '../services/pinned_zones_service.dart';
import '../services/web_offline.dart';
import '../services/zone_overlap_finder.dart';
import '../theme/palette.dart';
import '../utils/formatting.dart' show loadSpeedUnit;
import '../widgets/activation_filter_chip.dart'
    show RatingFilterChip, ratingFilterIcon, ratingFilterMenuItems, ratingFilterTooltip;
import '../widgets/pinned_zones_ui.dart';
import '../widgets/bandplan_screen.dart' show openBandplan;
import '../widgets/keyboard_nav.dart';
import '../widgets/position_formats.dart';
import '../widgets/program_guide_screen.dart' show openProgramList;
import 'planner_activations.dart';
import 'planner_controller.dart';
import 'planner_geo.dart';
import 'planner_geo_browser.dart';
import 'planner_gpx.dart';
import 'planner_keys_ui.dart';
import 'planner_my_location.dart';
import 'planner_offline.dart';
import 'planner_router.dart';
import 'planner_search.dart';
import 'planner_shortcuts.dart';
import 'planner_widgets.dart';
import 'poi_details.dart';

class PlannerScreen extends StatefulWidget {
  final PlannerController controller;
  final BasemapStore? basemapStore;

  /// Activation import / export file access (tests inject fakes).
  final PlannerActivationIo activationIo;

  /// Opens an external link (attribution → licence page); default: a new
  /// browser tab via url_launcher.
  final Future<bool> Function(Uri url)? openLink;

  const PlannerScreen(
      {super.key,
      required this.controller,
      this.basemapStore,
      this.activationIo = const PlannerActivationIo(),
      this.openLink,
      this.zoneService,
      this.pinnedZones,
      this.overlapFinder,
      this.offline,
      this.tileCache,
      this.geo,
      this.nav,
      this.keys});

  /// "Use my location" (optional, off by default); default: the browser's
  /// geolocation ([browserGeoSource]; none off the web, so not offered).
  final GeoSource? geo;

  /// Where the app shell's key handler finds this screen's commands (null:
  /// no keyboard shortcuts).
  final PlannerKeys? keys;

  /// The address router (planner_router.dart): opens POI details / search /
  /// screens from the address and keeps the address in step with the map.
  /// Null: no addresses (the screens are pushed directly).
  final PlannerNavigation? nav;

  /// The online-tile cache behind "Map tile cache…" (default: the platform's,
  /// IndexedDB in the browser; none → no menu entry).
  final TileCacheAdmin? tileCache;

  /// Offline mode ("Make available offline…"); default: the browser's
  /// ([webOfflineBridge]; none off the web, so no menu entry).
  final OfflineBridge? offline;

  /// Loads the selected POI's activation zone (default: the app's service).
  final ActivationZoneService? zoneService;

  /// Pinned zones (default: [PinnedZones.instance]) and the "Find
  /// overlapping" search (default: a [ZoneOverlapFinder] over [zoneService]).
  final PinnedZones? pinnedZones;
  final ZoneOverlapFinder? overlapFinder;

  @override
  State<PlannerScreen> createState() => _PlannerScreenState();
}

class _PlannerScreenState extends State<PlannerScreen>
    with SingleTickerProviderStateMixin
    implements PlannerCommandHost {
  final _map = MapController();

  /// The page's scaffold: non-modal POI details from the search results.
  final _scaffold = GlobalKey<ScaffoldState>();

  /// The non-modal POI details sheet while open (Esc / Back close it).
  PersistentBottomSheetController? _nonModalSheet;

  void _closeNonModal() {
    final s = _nonModalSheet;
    _nonModalSheet = null;
    s?.close();
  }

  /// The map legend folded to a chip (null: not chosen — folded on a phone,
  /// open on a desktop). Remembered across visits.
  static const legendFoldedKey = 'planner_legend_folded';
  bool? _legendFolded = GetStorage().read<bool>(legendFoldedKey);

  void _setLegendFolded(bool v) {
    setState(() => _legendFolded = v);
    GetStorage().write(legendFoldedKey, v);
  }

  /// The map's keyboard focus (a click on the map takes it back from a field).
  late final _mapFocus = FocusNode(debugLabel: 'planner map', onKeyEvent: _onMapKey);

  /// Every command (keys, palette, help, tooltips): planner_shortcuts.dart.
  /// Rebuilt when the bar programs change ([_onBar]: the digits follow them).
  late List<PlannerCommand> _commands = plannerCommands(this);
  late List<PoiCategory> _barSeen = c.pinnedCategories;
  late final PlannerKeyDispatcher _keys = PlannerKeyDispatcher(commands: _commands);
  late final PaletteRecents _recents = PaletteRecents(
    read: () => GetStorage().read<List<dynamic>>(paletteRecentKey)?.map((e) => '$e').toList(),
    write: (ids) => GetStorage().write(paletteRecentKey, ids),
  );
  static const paletteRecentKey = 'planner_palette_recent';

  PlannerCommand _cmd(String id) => _commands.firstWhere((c) => c.id == id);

  /// The ⋮ menu (`M` opens it) and the waypoint panel (`W` focuses it).
  final _menuKey = GlobalKey<PopupMenuButtonState<_More>>();
  final _panelKey = GlobalKey<WaypointPanelState>();

  /// Keyboard pans / zooms: one animation, retargeted by each press.
  /// Created on the first key move.
  AnimationController? _camAnimC;
  AnimationController get _camAnim => _camAnimC ??= AnimationController(
      vsync: this, duration: const Duration(milliseconds: PlannerTuning.keyCameraAnimMs))
    ..addListener(_camTick)
    ..addStatusListener((s) {
      if (s == AnimationStatus.completed) _camTo = null;
    });
  LatLng? _camFrom, _camTo;
  double _zFrom = 0, _zTo = 0;
  bool? _panelOpen; // null → decided by window width on first build
  late final PlannerView _startView;
  final _searchKey = GlobalKey<PlannerSearchBoxState>();

  /// The address last acted on (own navigation sets it first, so only
  /// addresses from outside — first load, Back / Forward — are applied).
  PlannerLocation? _applied;

  /// The POI whose details sheet is open.
  PoiHit? _sheetHit;

  // Click detection on the map (Add mode / right-click), see _onPointerUp.
  Offset? _downPos;
  Duration _downTime = Duration.zero;
  int _downButtons = 0;
  LatLng? _pendingAdd;

  PlannerController get c => widget.controller;
  ActivationService get _act => ActivationService.instance;

  // Save the map view right away when the tab is hidden / closed.
  late final _lifecycle = AppLifecycleListener(onHide: c.flushView, onInactive: c.flushView);

  /// The selected POI's estimated activation zone, following
  /// [PlannerController.selectedPoi] (set while its details sheet is open).
  late final ZoneSelection _zone = ZoneSelection(service: widget.zoneService);

  /// Pinned zones (kept after the details close) and their common area.
  late final PinnedZones _pins = widget.pinnedZones ?? PinnedZones.instance;
  late final ZoneOverlapFinder _finder = widget.overlapFinder ?? ZoneOverlapFinder(service: widget.zoneService);
  bool _finding = false;

  /// Offline mode (web only; null elsewhere).
  late final OfflineController? _offline = _makeOffline();

  OfflineController? _makeOffline() {
    final b = widget.offline ?? webOfflineBridge();
    if (b == null) return null;
    return OfflineController(
      bridge: b,
      readSelection: () => GetStorage().read<List<dynamic>>(offlineSelectionKey)?.map((e) => '$e').toList(),
      saveSelection: (g) => GetStorage().write(offlineSelectionKey, g),
    );
  }

  void _onOfflineUpdate() {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
      content: const Text('A new version of the planner is ready.'),
      duration: const Duration(seconds: 10),
      action: SnackBarAction(label: 'Reload', onPressed: () => _offline?.applyUpdate()),
    ));
  }

  late final TileCacheAdmin? _tileCache = widget.tileCache ?? platformTileCacheAdmin();

  /// "Use my location" (planner_my_location.dart): off until the user turns it on.
  late final MyLocationController _myLoc = MyLocationController(
    source: widget.geo ?? browserGeoSource(),
    readOn: () => GetStorage().read<bool>(MyLocationController.storageKey) ?? false,
    writeOn: (on) => GetStorage().write(MyLocationController.storageKey, on),
  )
    ..onMessage = _safeSnack
    ..onCentre = _centreOn;

  /// The map was centred on the own position and not moved since: the
  /// address bar keeps its old view (the position never goes into an address
  /// or the history).
  bool _atMyLocation = false;

  /// What a searched locator / MGRS reference / coordinates cover (drawn
  /// until the search is cleared or another result is shown).
  GeoArea? _searchArea;

  void _onMyLoc() {
    if (mounted) setState(() {});
  }

  /// "Go to my location": the map button turns the feature on ([turnOn]: an
  /// explicit click; the browser may prompt); the key only hints while off.
  void _goToMyLocation({bool turnOn = false}) {
    final l = _myLoc;
    if (!l.available) {
      if (l.offered) _snack('My location is unavailable: ${l.unavailableReason ?? 'not supported'}');
      return;
    }
    if (!l.isOn) {
      if (turnOn) {
        l.setOn(true, centre: true);
      } else {
        _snack('My location is off — turn it on in the ⋮ menu or with the location button');
      }
      return;
    }
    if (!l.goTo()) _snack('Waiting for your position…');
  }

  void _centreOn(GeoFix f) {
    final cam = _camera;
    if (cam == null || !mounted) return;
    _camAnimC?.stop();
    _camTo = null;
    _atMyLocation = true;
    _map.move(LatLng(f.lat, f.lon), math.max(cam.zoom, PlannerTuning.locationGoToZoom));
  }

  void _openTileCache() {
    final t = _tileCache;
    if (t != null) showTileCacheDialog(context, dayMode: c.dayMode, cache: t, inBrowser: true);
  }

  void _openOffline() {
    final o = _offline;
    if (o != null) showOfflineDialog(context, controller: o, dayMode: c.dayMode);
  }

  @override
  void initState() {
    super.initState();
    final l = widget.nav?.location;
    if (l is MapLocation && l.hasView) {
      _startView = (lat: l.lat!, lon: l.lon!, zoom: l.zoom!);
      c.viewChanged(l.lat!, l.lon!, l.zoom!); // saved like a pan: the next visit opens here
    } else {
      _startView = c.initialView;
    }
    widget.nav?.addListener(_onNav);
    c.settledView.addListener(_onSettled);
    // The first address (POI, search, unknown…) once the map is laid out.
    WidgetsBinding.instance.addPostFrameCallback((_) => _onNav());
    _lifecycle; // create the listener
    _offline?.updates.addListener(_onOfflineUpdate);
    _offline?.refreshStatus();
    c.addListener(_syncZone);
    c.addListener(_onBar);
    _pins.addListener(_onPins);
    _pins.ensureLoaded(); // the planner may look park boundaries up online
    final keys = widget.keys;
    if (keys != null) {
      keys.dispatcher = _keys;
      keys.mapFocus = _mapFocus;
    }
    _myLoc.addListener(_onMyLoc);
    _myLoc.init(); // resumes only if it was on and the browser would not prompt
  }

  void _onPins() {
    if (mounted) setState(() {});
  }

  void _syncZone() {
    final sel = c.selectedPoi;
    if (!identical(sel, _zone.hit)) _zone.select(sel);
  }

  @override
  void dispose() {
    if (identical(widget.keys?.dispatcher, _keys)) widget.keys!.dispatcher = null;
    if (identical(widget.keys?.mapFocus, _mapFocus)) widget.keys!.mapFocus = null;
    _keys.dispose();
    _camAnimC?.dispose();
    _mapFocus.dispose();
    widget.nav?.removeListener(_onNav);
    c.settledView.removeListener(_onSettled);
    c.removeListener(_syncZone);
    c.removeListener(_onBar);
    _pins.removeListener(_onPins);
    _zone.dispose();
    _offline?.updates.removeListener(_onOfflineUpdate);
    _offline?.dispose();
    _myLoc.removeListener(_onMyLoc);
    _myLoc.dispose(); // stops the watch
    _lifecycle.dispose();
    c.flushView();
    _map.dispose();
    super.dispose();
  }

  // ── Address (planner_router.dart) ─────────────────────────────────────────

  void _onNav() {
    final nav = widget.nav;
    if (nav == null || !mounted) return;
    final l = nav.location;
    if (l == _applied) return;
    _applied = l;
    _apply(nav, l);
  }

  /// Shows an address that came from outside (first load, Back / Forward).
  Future<void> _apply(PlannerNavigation nav, PlannerLocation l) async {
    // Leaving a POI's address closes its details (not under a screen page).
    if (_sheetHit != null && l is! PoiLocation && l is! BandplanLocation && l is! GuidesLocation) _closeSheet();
    switch (l) {
      case MapLocation():
        // Back / Forward to a map entry does not move the map (closing a POI
        // or search goes back too, and must not jump away from what was
        // just shown): the entry takes the current view instead.
        final v = c.currentView;
        final now = MapLocation.at(v.lat, v.lon, v.zoom);
        if (l.hasView && now != null && now != l) _replace(nav, now);
      case PoiLocation():
        await _openRef(nav, l);
      case SearchLocation():
        await c.idle; // search the layers being loaded too
        if (!mounted || nav.location != l) return;
        final box = _searchKey.currentState;
        if (box != null && box.text != l.query) box.search(l.query);
      case UnknownLocation(:final uri):
        _snack('Unknown address: ${uri.path}');
        _replace(nav, const MapLocation());
      case BandplanLocation() || GuidesLocation():
        break; // pages of the router
    }
  }

  void _replace(PlannerNavigation nav, PlannerLocation l) {
    _applied = l;
    nav.replace(l);
  }

  void _go(PlannerNavigation nav, PlannerLocation l) {
    _applied = l;
    nav.go(l);
  }

  /// /poi/<program>/<ref>: centre the reference and open its details. A
  /// hand-typed /poi/<ref> (no program) is looked up in every program: one
  /// → its full address (replaceState); several → the user picks; none →
  /// a note. Never guessed.
  Future<void> _openRef(PlannerNavigation nav, PoiLocation l) async {
    final open = _sheetHit;
    if (open != null && open.isRef && poiRefId(open.ref!.ref) == poiRefId(l.ref) &&
        (l.program == null || l.program == open.category.id)) {
      return; // already showing it
    }
    final hits = await c.findRefs(l.ref, program: l.program);
    if (!mounted || nav.location != l) return;
    if (hits.isEmpty) {
      final p = l.program == null ? null : PoiCategory.byId(l.program!);
      _snack('Reference ${l.ref} not found${p == null ? '' : ' in ${p.tag}'}');
      _replace(nav, const MapLocation());
      return;
    }
    final hit = hits.length == 1 ? hits.single : await _chooseProgram(l.ref, hits);
    if (!mounted || nav.location != l) return;
    if (hit == null) {
      _replace(nav, const MapLocation()); // chooser dismissed
      return;
    }
    final canonical = PoiLocation(hit.ref!.ref, program: hit.category.id);
    if (l.program == null) {
      c.setEnabled(hit.category, true);
      _replace(nav, canonical);
    }
    if (_sheetHit != null) _closeSheet();
    final z = c.currentView.zoom;
    _flyTo(hit.lat, hit.lon, z < PlannerTuning.flyToZoom ? PlannerTuning.flyToZoom : z);
    _showPoi(hit, at: l.program == null ? canonical : l);
  }

  /// The same code in several programs (e.g. GMA and HEMA): which one.
  Future<PoiHit?> _chooseProgram(String ref, List<PoiHit> hits) {
    final p = Palette.of(c.dayMode);
    // Keyboard: the first one focused, j k / arrows move, Enter picks, or
    // its digit picks at once.
    return showDialog<PoiHit>(
      context: context,
      builder: (ctx) => DialogKeys(
        keys: {
          for (final (i, h) in hits.indexed)
            if (i < 9) KeyChord.char('${i + 1}'): () => Navigator.pop(ctx, h),
        },
        child: SimpleDialog(
          key: const ValueKey('poi_program_chooser'),
          title: Text('$ref is in ${hits.length} programs', style: TextStyle(color: p.textPrimary, fontSize: 18)),
          children: [
            for (final (i, h) in hits.indexed)
              InkWell(
                key: ValueKey('poi_program_${h.category.id}'),
                autofocus: i == 0,
                onTap: () => Navigator.pop(ctx, h),
                child: Padding(
                  padding: const EdgeInsets.symmetric(vertical: 10, horizontal: 24),
                  child: keyLabel(i < 9 ? '${i + 1}' : '', '${h.category.label} — ${h.label}',
                      dayMode: c.dayMode, style: TextStyle(color: p.textPrimary)),
                ),
              ),
          ],
        ),
      ),
    );
  }

  /// Pops the POI details (and anything opened from them) down to the map page.
  void _closeSheet() {
    _sheetHit = null;
    _closeNonModal();
    Navigator.of(context).popUntil((r) => r.settings is Page);
  }

  /// The camera came to rest: a map address follows it (replaceState).
  void _onSettled() {
    final nav = widget.nav, v = c.settledView.value;
    if (nav == null || v == null || !mounted) return;
    final l = nav.location;
    if (l is! MapLocation) return; // POI / search / screens keep their address
    if (_atMyLocation) return; // never the own position in the address
    final m = MapLocation.at(v.lat, v.lon, v.zoom);
    if (m == null || m == l) return;
    // "/" stays "/" until the map is moved away from where it opened.
    if (!l.hasView && m == MapLocation.at(_startView.lat, _startView.lon, _startView.zoom)) return;
    _replace(nav, m);
  }

  // ── Map interaction ───────────────────────────────────────────────────────

  void _onPointerDown(PointerDownEvent e) {
    // A click on the map takes the keyboard back from a text field.
    if (!_mapFocus.hasPrimaryFocus) _mapFocus.requestFocus();
    _downPos = e.localPosition;
    _downTime = e.timeStamp;
    _downButtons = e.buttons;
  }

  void _onPointerUp(PointerUpEvent e) {
    final start = _downPos;
    _downPos = null;
    if (start == null) return;
    final isClick = (e.localPosition - start).distance <= PlannerTuning.clickSlopPx &&
        (e.timeStamp - _downTime).inMilliseconds <= PlannerTuning.clickMaxMs;
    if (!isClick) return;
    final LatLng at;
    try {
      at = _map.camera.screenOffsetToLatLng(e.localPosition);
    } catch (_) {
      return; // map not laid out yet
    }
    if (_downButtons & kSecondaryMouseButton != 0) {
      _addAt(at);
    } else if (c.addMode) {
      // The map's own tap (POI hit) is resolved in the same event dispatch,
      // after this listener; if it hits a POI, _onTapPoi adds the POI instead.
      _pendingAdd = at;
      Future.microtask(() {
        final p = _pendingAdd;
        _pendingAdd = null;
        if (p != null && mounted) _addAt(p);
      });
    }
  }

  void _onTapPoi(PoiHit hit) {
    if (_pendingAdd != null) {
      _pendingAdd = null;
      c.addPoi(hit);
      _openPanel();
      return;
    }
    _showPoi(hit);
  }

  /// The phone's detail sheet (rules, points, reference link) + "Add as
  /// waypoint". A reference gets its address (/poi/<ref>, a history entry;
  /// [at]: already there); closing the sheet goes back.
  /// [nonModal]: from the search results — the sheet takes at most
  /// [nonModalShare] of the map and leaves the map and the result list usable.
  void _showPoi(PoiHit hit, {PoiLocation? at, bool nonModal = false}) {
    hit = _myLoc.fromHere(hit); // distance / bearing from "my location" (when on)
    final nav = widget.nav;
    PoiLocation? loc = at;
    if (nav != null && hit.isRef && loc == null) {
      loc = PoiLocation(hit.ref!.ref, program: hit.category.id);
      _go(nav, loc);
    }
    _sheetHit = hit;
    c.selectPoi(hit);
    showPlannerPoiDetails(context,
        hit: hit,
        dayMode: c.dayMode,
        scaffold: nonModal ? _scaffold.currentState : null,
        maxHeight: nonModal ? _mapHeight() * nonModalShare : null,
        onSheet: (s) {
          _nonModalSheet = s;
          s.closed.whenComplete(() {
            if (identical(_nonModalSheet, s)) _nonModalSheet = null; // dragged / replaced
          });
        },
        position: _myLoc.position,
        zone: _zone,
        zoneActions: hit.isRef
            ? ZonePinActions(
                hit: hit,
                dayMode: c.dayMode,
                pins: _pins,
                zone: _zone,
                onFindOverlapping: (shape) => _findOverlapping(hit, shape))
            : null, onAddWaypoint: () {
      c.addPoi(hit);
      _openPanel();
    }, onShowPlaygrounds: (_, r) {
      c.setEnabled(PoiCategory.playground, true);
      double px = 600;
      try {
        final sz = _map.camera.nonRotatedSize;
        px = sz.width < sz.height ? sz.width : sz.height;
      } catch (_) {}
      _flyTo(hit.lat, hit.lon, zoomToShowRadius(hit.lat, r, px));
    }).whenComplete(() {
      if (identical(_sheetHit, hit)) _sheetHit = null;
      if (c.selectedPoi == hit) c.selectPoi(null);
      // Closed in the app (not by Back / a new address): leave its address.
      if (loc != null && mounted && nav!.location == loc) nav.close();
    });
  }

  /// "Find overlapping" from a POI's details (categories shown on the map).
  Future<void> _findOverlapping(PoiHit h, ActivationZoneShape shape) async {
    if (_finding) return;
    _finding = true;
    try {
      final tables = {
        for (final s in c.sources)
          if (s case RefPoiSource(:final table)) s.category: table,
      };
      final r = await _finder.find(h, shape, tables);
      if (!mounted) return;
      await showOverlapResults(context, base: h, search: r, pins: _pins, dayMode: c.dayMode, unit: loadSpeedUnit());
    } finally {
      _finding = false;
    }
  }

  void _showBounds(({double south, double west, double north, double east}) b) {
    try {
      _map.fitCamera(CameraFit.bounds(
        bounds: LatLngBounds(LatLng(b.south, b.west), LatLng(b.north, b.east)),
        padding: const EdgeInsets.all(60),
        maxZoom: 17,
      ));
    } catch (_) {}
  }

  /// The selected POI's zone unless it is pinned and drawn already.
  ActivationZoneShape? _drawnSelection(ZoneState z) {
    final h = z.hit;
    if (h == null || !h.isRef || !_pins.visible) return z.shape;
    final key = PinnedZoneRef.keyOfHit(h);
    return _pins.isPinnedKey(key) && _pins.stateOf(key).shape != null ? null : z.shape;
  }

  // Pinned POI positions for the marker rings, rebuilt when the pins change.
  (int, List<LatLng>)? _pinPoints;

  List<LatLng> get _pinnedPoints {
    final rev = _pins.revision;
    final memo = _pinPoints;
    if (memo != null && memo.$1 == rev) return memo.$2;
    final pts = [for (final p in _pins.pins) LatLng(p.lat, p.lon)];
    _pinPoints = (rev, pts);
    return pts;
  }

  void _addAt(LatLng p) {
    c.addWaypoint(p.latitude, p.longitude);
    _openPanel();
  }

  void _openPanel() {
    if (_panelOpen != true) setState(() => _panelOpen = true);
  }

  void _flyTo(double lat, double lon, [double zoom = PlannerTuning.flyToZoom]) {
    _atMyLocation = false;
    _map.move(LatLng(lat, lon), zoom);
  }

  // ── Search ────────────────────────────────────────────────────────────────

  /// What a search looks in: the loaded tables and city lists of the shown
  /// categories (unfiltered).
  (Map<PoiCategory, RefTable>, Map<PoiCategory, List<City>>) _searchInputs() {
    final tables = <PoiCategory, RefTable>{};
    final cities = <PoiCategory, List<City>>{};
    for (final s in c.sources) {
      switch (s) {
        case RefPoiSource():
          tables[s.category] = s.table;
        case CityPoiSource():
          cities[s.category] = s.cities;
        case RefSubsetPoiSource():
          tables[s.category] = s.table;
        case FilteredPoiSource():
          break; // the controller's sources are unfiltered
      }
    }
    return (tables, cities);
  }

  int _warmGen = 0;

  /// The search box got the keyboard: build the search keys of the shown
  /// tables now, in slices, while the query is typed (the first search over
  /// many programs would otherwise build them all first). A newer warm-up or
  /// leaving the planner stops it; a search shares a build in progress.
  void _warmSearch() {
    final gen = ++_warmGen;
    final (tables, cities) = _searchInputs();
    warmSearchKeys(tables: tables, cities: cities, cancelled: () => !mounted || gen != _warmGen);
  }

  Future<List<SearchResult>> _search(String q,
      {void Function(SearchProgress progress)? onProgress, bool Function()? cancelled}) async {
    final (tables, cities) = _searchInputs();
    final sw = Stopwatch()..start();
    // Key build (first search over a table) and the scan both run in short
    // slices, so the page stays live (a full scan of a big table is 25–40 ms).
    final r = await poiSearchSliced(q,
        tables: tables,
        cities: cities,
        notes: _act.user,
        showRestricted: _act.showRestricted,
        onProgress: onProgress,
        cancelled: () => !mounted || (cancelled?.call() ?? false));
    debugPrint('[planner] search "$q": ${r.length} results in ${sw.elapsedMilliseconds}ms');
    return r;
  }

  /// A search was run: its address (/search?q=…; a new entry, then rewritten
  /// by further searches).
  void _onQuery(String q) {
    final nav = widget.nav, text = q.trim();
    if (nav == null || text.isEmpty) return;
    final l = SearchLocation(text);
    nav.location is SearchLocation ? _replace(nav, l) : _go(nav, l);
  }

  /// The search was cleared: the address becomes the map's again.
  void _onSearchCleared() {
    if (_searchArea != null) setState(() => _searchArea = null);
    final nav = widget.nav;
    if (nav == null || nav.location is! SearchLocation) return;
    final v = c.currentView;
    _replace(nav, MapLocation.at(v.lat, v.lon, v.zoom) ?? const MapLocation());
  }

  /// Share of the map the non-modal details sheet may take.
  static const nonModalShare = 0.45;

  double _mapHeight() {
    try {
      return _map.camera.nonRotatedSize.height;
    } catch (_) {
      return 600;
    }
  }

  /// The only result of a search opens on its own (no list to click
  /// through): the full details sheet, as from the map.
  void _openSingleResult(SearchResult r) {
    if (r.hit != null) {
      _showResult(r);
      _showPoi(r.hit!);
    } else {
      _showPosition(r);
    }
  }

  /// A clicked search result: the map centres it (in the part above the
  /// details sheet), its details open without covering the result list, and
  /// the list stays — the next result is one click away.
  void _pickResult(SearchResult r) {
    if (r.hit != null) {
      if (_searchArea != null) setState(() => _searchArea = null);
      _atMyLocation = false;
      _map.move(LatLng(r.lat, r.lon), r.zoom, offset: Offset(0, -_mapHeight() * nonModalShare / 2));
      _showPoi(r.hit!, nonModal: true);
    } else {
      _showPosition(r); // moves the map itself (once), above its sheet
    }
  }

  /// Moves the map to [r]: a searched area (locator, MGRS, coordinates) is
  /// drawn and fitted in view ([bottomFree]: room left below it for the
  /// details sheet); a POI is flown to.
  void _showResult(SearchResult r, {double bottomFree = 0}) {
    final area = r.hit == null ? r.area : null;
    if (area != _searchArea) setState(() => _searchArea = area);
    if (area == null || area.isPointLike()) {
      _flyTo(r.lat, r.lon, r.zoom);
      return;
    }
    _atMyLocation = false;
    try {
      _map.fitCamera(CameraFit.bounds(
        bounds: LatLngBounds(LatLng(area.south, area.west), LatLng(area.north, area.east)),
        padding: EdgeInsets.fromLTRB(60, 60, 60, 60 + bottomFree),
        maxZoom: 18,
      ));
    } catch (_) {}
  }

  /// A searched position's details: what the text covers and the point in
  /// every notation (a tap copies), plus "Add as waypoint".
  void _showPosition(SearchResult r) {
    double h = 600;
    try {
      h = _map.camera.nonRotatedSize.height;
    } catch (_) {}
    // The sheet takes at most half the map (its content scrolls); the area is
    // fitted in the half above it.
    const sheetShare = 0.5;
    _showResult(r, bottomFree: h * sheetShare);
    final p = Palette.of(c.dayMode);
    void add(BuildContext ctx) {
      Navigator.pop(ctx);
      c.addWaypoint(r.lat, r.lon, name: r.kind == SearchKind.coordinates ? '' : r.title);
      _openPanel();
    }

    showModalBottomSheet<void>(
      context: context,
      backgroundColor: p.sheetBg,
      isScrollControlled: true,
      useSafeArea: true,
      constraints: BoxConstraints(maxWidth: 600, maxHeight: h * sheetShare),
      barrierColor: Colors.black26,
      shape: const RoundedRectangleBorder(borderRadius: BorderRadius.vertical(top: Radius.circular(12))),
      // Keyboard as the POI sheet: a adds it, Esc / q close.
      builder: (ctx) => DialogKeys(
        autofocus: true,
        keys: {const KeyChord.char('a'): () => add(ctx)},
        child: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(20, 16, 20, 16),
        child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text(r.title,
              key: const ValueKey('plannerPositionTitle'),
              style: TextStyle(fontSize: 20, fontWeight: FontWeight.w700, color: p.textPrimary)),
          const SizedBox(height: 4),
          Text(r.subtitle, style: TextStyle(fontSize: 14, color: p.textSecondary)),
          const SizedBox(height: 12),
          Wrap(alignment: WrapAlignment.end, spacing: 8, runSpacing: 4, children: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: Text('Close', style: TextStyle(color: p.textDim)),
            ),
            FilledButton.icon(
              key: const ValueKey('plannerPositionAdd'),
              style: FilledButton.styleFrom(
                backgroundColor: p.nav.withValues(alpha: 0.25),
                foregroundColor: p.textPrimary,
                side: BorderSide(color: p.nav),
              ),
              onPressed: () => add(ctx),
              icon: const Icon(Icons.add_location_alt_outlined, size: 18),
              label: keyLabel('a', 'Add as waypoint', dayMode: c.dayMode),
            ),
          ]),
          const SizedBox(height: 4),
          PositionFormats(lat: r.lat, lon: r.lon, area: r.area, dayMode: c.dayMode),
        ]),
      ),
      ),
    );
  }

  // ── GPX ───────────────────────────────────────────────────────────────────

  void _snack(String text) {
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(text)));
  }

  Future<void> _openGpx() async {
    try {
      final f = await pickGpxFile();
      if (f == null) return;
      final r = c.importGpx(f.text);
      _openPanel();
      _snack('${f.name}: ${r.added} added'
          '${r.skipped > 0 ? ', ${r.skipped} already in the list' : ''}'
          '${r.renamed > 0 ? ', ${r.renamed} renamed' : ''}');
    } catch (e) {
      _snack('Could not read GPX: $e');
    }
  }

  Future<void> _saveGpx() async {
    if (c.waypoints.isEmpty) {
      _snack('No waypoints to save');
      return;
    }
    final name = gpxFileName(DateTime.now());
    try {
      if (await saveGpxFile(c.exportGpx(), name)) {
        _snack('Saved $name (${c.waypoints.length} waypoints) — import it on the phone in Waypoints');
      }
    } catch (e) {
      _snack('Could not save GPX: $e');
    }
  }

  // ── Activations ───────────────────────────────────────────────────────────

  void _onMore(_More m) => switch (m) {
        _More.programGuides => widget.nav != null
            ? _go(widget.nav!, const GuidesLocation())
            : openProgramList(context, dayMode: c.dayMode),
        _More.bandplan => widget.nav != null
            ? _go(widget.nav!, const BandplanLocation())
            : openBandplan(context,
                dayMode: c.dayMode, lat: c.currentView.lat, lon: c.currentView.lon, from: 'the map centre'),
        _More.importActivations =>
          importActivations(context, dayMode: c.dayMode, io: widget.activationIo, snack: _safeSnack),
        _More.exportActivations => exportActivations(io: widget.activationIo, snack: _safeSnack),
        _More.openGpx => _openGpx(),
        _More.saveGpx => _saveGpx(),
        _More.offline => _openOffline(),
        _More.tileCache => _openTileCache(),
        _More.myLocation => _myLoc.toggle(),
        _More.androidApp => _openAndroidPage(),
        _More.shortcuts => showHelp(),
        _More.licences => showLicensePage(
            context: context,
            applicationName: 'QTH Planner',
            applicationLegalese: 'Map and data credits (OpenStreetMap, OpenTopoMap, GUGiK, '
                'Natural Earth, GeoNames, ham programs) are listed with the package licences.',
          ),
      };

  /// The server's Android download page (deploy/android/index.html, served at
  /// /android/ next to the planner — docs/android-distribution.md). Opens in
  /// a new tab so the planner keeps its state.
  static final androidPage = Uri.base.resolve('/android/');

  /// Same tab: the page is part of this site, so the browser's Back button
  /// (and the page's own "Back to the map" link) returns to the planner.
  void _openAndroidPage() => (widget.openLink ??
      (u) => launcher.launchUrl(u, webOnlyWindowName: '_self'))(androidPage);

  void _safeSnack(String text) {
    if (mounted) _snack(text);
  }

  // ── Keyboard (PlannerCommandHost; keys and palette: planner_shortcuts.dart) ──

  @override
  bool get dayMode => c.dayMode;

  @override
  void toggleNight() => c.toggleDayMode();

  @override
  void showHint(String text) => _snack(text);

  @override
  void showHelp() => showShortcutHelp(context, dayMode: c.dayMode, commands: _commands);

  @override
  Future<void> openPalette(KeyContext from) async {
    final e = await showCommandPalette(context,
        dayMode: c.dayMode,
        entries: (q) => paletteEntries(q, _commands, host: this, context: from, recent: _recents.ids));
    if (e == null || !mounted) return;
    final cmd = e.command;
    if (cmd != null) {
      _recents.use(cmd.id);
      _keys.run(cmd, from);
    } else {
      e.action?.call();
    }
  }

  @override
  void escape(KeyContext from) {
    if (from == KeyContext.screen) {
      final nav = widget.nav;
      nav != null ? nav.close() : Navigator.maybePop(context);
      return;
    }
    if (c.addMode) {
      c.setAddMode(false);
      return;
    }
    // A result's details (non-modal, over the map) first.
    if (_nonModalSheet != null) {
      _closeNonModal();
      return;
    }
    // The search: the highlight first, then the results and the text.
    final box = _searchKey.currentState;
    if (box != null && box.clearSelection()) return;
    if (box != null && !box.isClear) {
      box.clear();
      return;
    }
    if (c.selectedPoi != null) c.selectPoi(null);
  }

  @override
  void toggleBandplan() {
    final nav = widget.nav;
    if (nav != null && nav.location is BandplanLocation) return nav.close();
    _onMore(_More.bandplan);
  }

  @override
  void toggleGuides() {
    final nav = widget.nav;
    if (nav != null && nav.location is GuidesLocation) return nav.close();
    _onMore(_More.programGuides);
  }

  MapCamera? get _camera {
    try {
      return _map.camera;
    } catch (_) {
      return null; // not laid out yet
    }
  }

  @override
  void pan(double fx, double fy, int count) {
    final cam = _camera;
    if (cam == null) return;
    final size = cam.nonRotatedSize;
    final z = _camTo != null ? _zTo : cam.zoom;
    final one = Offset(fx * size.width, fy * size.height);
    final ww = cam.getWorldWidthAtZoom(z);
    final cur = cam.projectAtZoom(cam.center, z);
    var p = cam.projectAtZoom(_camTo ?? cam.center, z) + one * count.toDouble();
    // Key repeat must not run the target far ahead of the camera (per axis,
    // so presses on both axes still add up).
    var lead = p - cur;
    if (lead.dx.abs() > ww / 2) lead = lead.translate(lead.dx > 0 ? -ww : ww, 0); // across ±180°
    const steps = PlannerTuning.keyPanMaxLeadSteps;
    final n = math.max(count.toDouble(), steps);
    final mx = math.max(one.dx.abs() * n, size.width * PlannerTuning.keyPanFraction * steps);
    final my = math.max(one.dy.abs() * n, size.height * PlannerTuning.keyPanFraction * steps);
    p = cur + Offset(lead.dx.clamp(-mx, mx), lead.dy.clamp(-my, my));
    final x = (p.dx % ww + ww) % ww, y = p.dy.clamp(0.0, ww);
    _animateTo(cam.unprojectAtZoom(Offset(x, y), z), z);
  }

  @override
  void zoomBy(double delta) {
    final cam = _camera;
    if (cam == null) return;
    var z = (_camTo != null ? _zTo : cam.zoom) + delta;
    final lead = math.max(delta.abs(), PlannerTuning.keyPanMaxLeadSteps);
    z = z.clamp(cam.zoom - lead, cam.zoom + lead).clamp(MapTuning.minZoom, MapTuning.maxZoom).toDouble();
    _animateTo(_camTo ?? cam.center, z);
  }

  @override
  void zoomTo(double zoom) {
    final cam = _camera;
    if (cam != null) _animateTo(_camTo ?? cam.center, zoom.clamp(MapTuning.minZoom, MapTuning.maxZoom).toDouble());
  }

  @override
  void goTo(double lat, double lon) {
    final cam = _camera;
    if (cam == null) return;
    _camAnimC?.stop();
    _camTo = null;
    _flyTo(lat, lon, math.max(cam.zoom, PlannerTuning.flyToZoom));
  }

  void _animateTo(LatLng to, double zoom) {
    final cam = _camera;
    if (cam == null) return;
    _atMyLocation = false;
    _camFrom = cam.center;
    _zFrom = cam.zoom;
    _camTo = to;
    _zTo = zoom;
    _camAnim.forward(from: 0);
  }

  void _camTick() {
    final from = _camFrom, to = _camTo;
    if (from == null || to == null) return;
    final t = Curves.easeOutCubic.transform(_camAnim.value);
    var dLon = to.longitude - from.longitude;
    if (dLon > 180) dLon -= 360;
    if (dLon < -180) dLon += 360;
    var lon = from.longitude + dLon * t;
    if (lon > 180) lon -= 360;
    if (lon < -180) lon += 360;
    _map.move(LatLng(from.latitude + (to.latitude - from.latitude) * t, lon), _zFrom + (_zTo - _zFrom) * t);
  }

  @override
  void focusSearch() => _searchKey.currentState?.focus();

  // While a search runs, n / N and Enter are kept for its results.
  @override
  bool get hasSearchResults {
    final box = _searchKey.currentState;
    return box != null && (box.hasResults || box.isSearching);
  }

  @override
  void searchStep(int delta) => _searchKey.currentState?.move(delta);

  @override
  bool get hasSearchSelection {
    final box = _searchKey.currentState;
    return box != null && (box.hasSelection || box.isSearching);
  }

  @override
  void openSearchSelection() {
    final box = _searchKey.currentState;
    if (box == null) return;
    box.isSearching ? box.openWhenReady() : box.openSelected();
  }

  /// The map has the keyboard while search results are listed (or a search
  /// runs): ↓ / ↑ and Ctrl+N / Ctrl+P move the highlight in the list
  /// instead of panning (h j k l still pan; Ctrl+K stays the palette). A
  /// pending count ("3↓") is the dispatcher's: a pan.
  KeyEventResult _onMapKey(FocusNode node, KeyEvent e) {
    if (!node.hasPrimaryFocus || !isKeyPress(e) || c.addMode || _keys.pending.value != null) {
      return KeyEventResult.ignored;
    }
    final k = chordOf(e);
    if (k == null || k == const KeyChord.ctrl('j') || k == const KeyChord.ctrl('k')) return KeyEventResult.ignored;
    final d = listMoveOf(k, vim: false);
    final box = _searchKey.currentState;
    if (d == 0 || box == null || !(box.hasResults || box.isSearching)) return KeyEventResult.ignored;
    box.move(d);
    return KeyEventResult.handled;
  }

  @override
  List<PoiCategory> get layers => c.categories;

  @override
  List<PoiCategory> get barLayers => c.pinnedCategories;

  /// The pinned programs changed: new digits for the keys, help and palette.
  void _onBar() {
    final b = c.pinnedCategories;
    if (listEquals(b, _barSeen)) return;
    _barSeen = b;
    _commands = plannerCommands(this);
    _keys.commands = _commands;
  }

  @override
  bool isLayerOn(PoiCategory cat) => c.isEnabled(cat);

  @override
  void setLayer(PoiCategory cat, bool on) => c.setEnabled(cat, on);

  @override
  void openProgramPicker() => showProgramPicker(context, controller: c);

  @override
  bool get canOffline => _offline != null;

  @override
  void openOffline() => _openOffline();

  @override
  bool get canTileCache => _tileCache != null;

  @override
  void openTileCache() => _openTileCache();

  @override
  void toggleWaypoints() {
    final open = _panelOpen ?? MediaQuery.sizeOf(context).width >= PlannerTuning.panelAutoCollapseWidth;
    setState(() => _panelOpen = !open);
  }

  @override
  void showLicences() => _onMore(_More.licences);

  @override
  bool get canLocate => _myLoc.available;

  @override
  void toggleMyLocation() => _myLoc.toggle();

  @override
  void goToMyLocation() => _goToMyLocation();

  @override
  void soloLayer(PoiCategory cat) => c.solo(cat);

  @override
  void toggleAllPrograms() => c.toggleAllPrograms();

  @override
  bool get addMode => c.addMode;

  @override
  void toggleAddMode() => c.setAddMode(!c.addMode);

  @override
  void addAtCentre() {
    final cam = _camera;
    if (cam != null) _addAt(_camTo ?? cam.center);
  }

  @override
  void openMenu() => _menuKey.currentState?.showButtonMenu();

  @override
  void focusWaypoints() {
    void focus() {
      if (!mounted) return;
      if (!(_panelKey.currentState?.focusList() ?? false)) {
        _snack('No waypoints yet — press a, then Enter, to add one at the map centre');
      }
    }

    // The panel is up: the list gets the keyboard now, so the very next key
    // (↓ / j) moves in it. A post-frame callback alone would wait for some
    // other frame — in a browser the next ↓ panned the map first.
    if (_panelKey.currentState?.mounted ?? false) return focus();
    _openPanel();
    WidgetsBinding.instance.addPostFrameCallback((_) => focus());
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  @override
  void openGpx() => _openGpx();

  @override
  void saveGpx() => _saveGpx();

  @override
  void importActivationLog() => _onMore(_More.importActivations);

  @override
  void exportActivationLog() => _onMore(_More.exportActivations);

  // ── Build ─────────────────────────────────────────────────────────────────

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(listenable: c, builder: (context, _) => _build(context));
  }

  /// POIs of [cat] the filters hide: the activation filter's refs (in the log
  /// — few; no table scan) plus, by default, the avoided ones (stored ids),
  /// or with "Favourites" everything but the shown favourites (estimated
  /// from the stored ids). No table scan.
  int _hiddenCount(PoiCategory cat) {
    final byDate = !cat.isReference || _act.filter == ActivationFilter.all
        ? const <String>{}
        : _act.hiddenRefs(cat);
    final total = c.pointCount(cat);
    // Restricted playgrounds hidden by the "Private" toggle (cached per table).
    final restricted = cat == PoiCategory.playground && !_act.showRestricted
        ? total - (c.sourceOf(cat) == null ? total : publicPlaygrounds(c.sourceOf(cat)!).length)
        : 0;
    if (!_act.favouritesOnly) {
      final avoided = _act.ratingFilter.hidesAvoided
          ? _act.user.avoidedFor(cat).where((id) => !byDate.contains(id)).length
          : 0;
      return byDate.length + avoided + restricted;
    }
    final shown = _act.user.favouritesFor(cat).where((id) => !byDate.contains(id)).length;
    return total > shown ? total - shown : 0;
  }

  /// Tap on the attribution line: the licence page of OSM-based tiles or
  /// OSM-derived POIs (playgrounds) shown.
  VoidCallback? _attributionTap() {
    final url = attributionLinkFor(
        mapAttributionText(c.tiles.tiles.attribution,
            osmPoi: c.sources.any((s) => s.category.isOsmDerived) ||
                _zone.value.shape?.source == ZoneSource.park ||
                (_pins.visible && _pins.shapes.any((z) => z.source == ZoneSource.park))));
    if (url == null) return null;
    return () => (widget.openLink ?? launcher.launchUrl)(url);
  }

  Widget _build(BuildContext context) {
    final p = Palette.of(c.dayMode);
    final size = MediaQuery.sizeOf(context);
    final width = size.width;
    // Phone layout (narrow window) / landscape phone (short window): decided
    // by the window size, never the platform.
    final compact = width < PlannerTuning.compactMaxWidth;
    final short = !compact && size.height < PlannerTuning.shortMaxHeight;
    final panelOpen = _panelOpen ?? width >= PlannerTuning.panelAutoCollapseWidth;

    final panel = WaypointPanel(key: _panelKey, controller: c, onFlyTo: (w) => _flyTo(w.lat, w.lon));
    final Widget body;
    if (compact && size.height >= size.width) {
      // Portrait phone: the list under the map.
      body = Column(children: [
        Expanded(child: _mapArea(p, compact: true)),
        if (panelOpen) ...[
          Divider(height: 1, color: p.divider),
          SizedBox(
              key: const ValueKey('planner_panel_bottom'),
              height: size.height * PlannerTuning.compactPanelHeightFraction,
              child: panel),
        ],
      ]);
    } else {
      body = Row(children: [
        Expanded(child: _mapArea(p, compact: compact, short: short)),
        if (panelOpen) ...[
          VerticalDivider(width: 1, color: p.divider),
          SizedBox(
            width: compact || short
                ? math.min(PlannerTuning.panelWidth, width * 0.45)
                : PlannerTuning.panelWidth,
            child: panel,
          ),
        ],
      ]);
    }

    // Keys arrive through the app shell's handler (planner_app.dart; Esc etc.
    // in [escape]); this node keeps the keyboard on the map page.
    return Focus(
        focusNode: _mapFocus,
        autofocus: true,
        child: Scaffold(
          key: _scaffold,
          appBar: AppBar(
            titleSpacing: 12,
            title: Text('QTH Planner',
                maxLines: 1, overflow: TextOverflow.ellipsis, style: TextStyle(color: p.textPrimary, fontSize: 18)),
            actions: compact ? _compactActions(p, panelOpen) : _wideActions(p, width, panelOpen),
          ),
          body: Column(
            children: [
              if (compact)
                _compactTools(p)
              else if (!short)
                CategoryChips(controller: c),
              Divider(height: 1, color: p.divider),
              Expanded(child: body),
            ],
          ),
        ),
    );
  }

  /// The wide window's toolbar (unchanged desktop layout).
  List<Widget> _wideActions(Palette p, double width, bool panelOpen) => [
        ValueListenableBuilder<int>(
          valueListenable: _act.revision,
          builder: (_, __, ___) => Row(mainAxisSize: MainAxisSize.min, children: [
            _ShowMenu(dayMode: c.dayMode, service: _act, compact: width < PlannerTuning.showLabelMinWidth),
            _RatingFilterButton(dayMode: c.dayMode, service: _act),
            if (c.isEnabled(PoiCategory.playground)) _RestrictedToggle(dayMode: c.dayMode, service: _act),
          ]),
        ),
        _TilesMenu(controller: c, compact: width < PlannerTuning.showLabelMinWidth),
        IconButton(
          key: const ValueKey('planner_bandplan_button'),
          tooltip: _cmd(Cmd.bandplan).tip(),
          icon: Icon(_More.bandplan.icon),
          onPressed: toggleBandplan,
        ),
        IconButton(
          key: const ValueKey('planner_guides_button'),
          tooltip: _cmd(Cmd.guides).tip(),
          icon: Icon(_More.programGuides.icon),
          onPressed: toggleGuides,
        ),
        IconButton(
          tooltip: 'Open GPX (adds its waypoints)',
          icon: const Icon(Icons.file_open_outlined),
          onPressed: _openGpx,
        ),
        IconButton(
          tooltip: 'Save GPX (download — import it on the phone)',
          icon: const Icon(Icons.download_outlined),
          onPressed: _saveGpx,
        ),
        if (_offline case final OfflineController o)
          OfflineIndicator(controller: o, dayMode: c.dayMode, onOpen: _openOffline),
        _moreMenu(compact: false),
        IconButton(
          key: const ValueKey('planner_help_button'),
          tooltip: _cmd(Cmd.help).tip(),
          icon: const Icon(Icons.keyboard_outlined),
          onPressed: showHelp,
        ),
        _nightButton(),
        _panelButton(panelOpen),
        const SizedBox(width: 4),
      ];

  /// The phone toolbar: offline state, day / night, waypoints, ⋮ (bandplan,
  /// guides, GPX, location, offline, shortcuts, licences). The `?` button
  /// stays in the ⋮ menu only.
  List<Widget> _compactActions(Palette p, bool panelOpen) => [
        if (_offline case final OfflineController o)
          OfflineIndicator(controller: o, dayMode: c.dayMode, onOpen: _openOffline),
        _nightButton(),
        _panelButton(panelOpen),
        _moreMenu(compact: true),
      ];

  /// Phone layout: one row under the toolbar — "Programs (N on)" (the chips'
  /// sheet) and the map filters / background, scrolling sideways if the text
  /// is large.
  Widget _compactTools(Palette p) => SizedBox(
        key: const ValueKey('planner_compact_tools'),
        height: 52,
        child: SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
          child: Row(children: [
            ProgramsButton(controller: c),
            const SizedBox(width: 4),
            ValueListenableBuilder<int>(
              valueListenable: _act.revision,
              builder: (_, __, ___) => Row(mainAxisSize: MainAxisSize.min, children: [
                SizedBox(height: 48, child: _ShowMenu(dayMode: c.dayMode, service: _act, compact: true)),
                _RatingFilterButton(dayMode: c.dayMode, service: _act),
                if (c.isEnabled(PoiCategory.playground)) _RestrictedToggle(dayMode: c.dayMode, service: _act),
              ]),
            ),
            SizedBox(height: 48, child: _TilesMenu(controller: c, compact: true)),
          ]),
        ),
      );

  Widget _moreMenu({required bool compact}) => _MoreMenu(
      menuKey: _menuKey,
      dayMode: c.dayMode,
      onSelected: _onMore,
      offline: _offline != null,
      tileCache: _tileCache != null,
      myLocation: _myLoc.offered ? _myLoc : null,
      compact: compact,
      keyOf: (m) => switch (m) {
            _More.programGuides => _cmd(Cmd.guides).keys.first.label,
            _More.bandplan => _cmd(Cmd.bandplan).keys.first.label,
            _More.shortcuts => _cmd(Cmd.help).keys.first.label,
            _More.openGpx => ':e',
            _More.saveGpx => ':w',
            _ => null,
          });

  Widget _nightButton() => IconButton(
        key: const ValueKey('planner_night_button'),
        tooltip: c.dayMode ? _cmd(Cmd.night).tip('Night mode (red)') : _cmd(Cmd.day).tip('Day mode'),
        icon: Icon(c.dayMode ? Icons.nightlight_outlined : Icons.wb_sunny_outlined),
        onPressed: c.toggleDayMode,
      );

  Widget _panelButton(bool panelOpen) => IconButton(
        key: const ValueKey('planner_panel_button'),
        tooltip: panelOpen ? 'Hide waypoints' : 'Show waypoints',
        icon: Icon(panelOpen ? Icons.view_sidebar : Icons.view_sidebar_outlined),
        onPressed: () => setState(() => _panelOpen = !panelOpen),
      );

  /// The map and what floats on it. [compact]: phone layout (full-width
  /// search, overlays clear of the attribution line); [short]: a landscape
  /// phone ("Programs" button beside the search instead of the chips).
  Widget _mapArea(Palette p, {bool compact = false, bool short = false}) =>
      LayoutBuilder(builder: (context, box) => _mapStack(context, p, box.biggest, compact: compact, short: short));

  Widget _mapStack(BuildContext context, Palette p, Size area, {required bool compact, required bool short}) {
    // Search box: 360 wide, or the map's width less the margins.
    var searchW = math.min(360.0, area.width - 20);
    // Landscape phone: room for "Programs (N on)" beside the search box.
    if (short) searchW = math.max(180.0, math.min(searchW, area.width - 200));
    final small = compact || short;
    // Overlays at the bottom stay above the attribution line (which may wrap
    // to two lines on a narrow map): licence requirement.
    final legendBottom = small ? 44.0 : 22.0;
    // The legend never runs into the search box (a row: 11 px text + gaps).
    final rowH = MediaQuery.textScalerOf(context).scale(13) + 4;
    var legendRows = ((area.height - legendBottom - 76 - 14) / rowH).floor();
    // Open on a phone: at most a third of the map — less the padding and
    // border (≈ 16) and the "Legend" header row.
    if (small) legendRows = math.min(legendRows, ((area.height / 3 - 16 - rowH) / rowH).floor());
    final legendFolded = _legendFolded ?? small; // phones start folded
    return Stack(
      children: [
        Positioned.fill(
          child: MouseRegion(
            cursor: c.addMode ? SystemMouseCursors.precise : MouseCursor.defer,
            child: Listener(
              onPointerDown: _onPointerDown,
              onPointerUp: _onPointerUp,
              child: ValueListenableBuilder<int>(
                valueListenable: _act.revision,
                builder: (_, rev, __) => ValueListenableBuilder<ZoneState>(
                  valueListenable: _zone,
                  builder: (_, zone, __) => QthMap(
                  dayMode: c.dayMode,
                  controller: _map,
                  initialCenter: LatLng(_startView.lat, _startView.lon),
                  initialZoom: _startView.zoom,
                  onPositionChanged: (cam, gesture) {
                    if (gesture) _atMyLocation = false;
                    c.viewChanged(cam.center.latitude, cam.center.longitude, cam.zoom);
                  },
                  tiles: c.tiles.tiles,
                  showBasemap: c.tiles.showBasemap,
                  basemapStore: widget.basemapStore,
                  poiSources: applyRestrictedFilter(c.sources, showRestricted: _act.showRestricted),
                  onAttributionTap: _attributionTap(),
                  activation: PoiActivation(
                      log: _act.log,
                      filter: _act.filter,
                      user: _act.user,
                      ratingFilter: _act.ratingFilter,
                      revision: rev,
                      logRevision: _act.logRevision,
                      favouritesRevision: _act.favouritesRevision),
                  clusterCellPx: PlannerTuning.clusterCellPx,
                  nav: NavOverlay(waypoints: c.waypoints, target: c.active),
                  onTapPoi: _onTapPoi,
                  // The planner's own keys move the camera (no double moves).
                  keyboardOptions: const KeyboardOptions(
                      enableArrowKeysPanning: false, performLeapTriggerDuration: null, autofocus: false),
                  onTapWaypoint: (w) {
                    c.selectWaypoint(w.id);
                    _openPanel();
                  },
                  onLongPress: _addAt,
                  zone: _drawnSelection(zone),
                  pinnedZones: _pins.visible ? _pins.shapes : const [],
                  commonArea: _pins.visible ? _pins.common.polygons : const [],
                  pinnedPoints: _pinnedPoints,
                  children: [
                    if (_searchArea != null) SearchAreaLayer(area: _searchArea!, dayMode: c.dayMode),
                    // Only this layer rebuilds on a new fix.
                    if (_myLoc.isOn) MyLocationLayer(fix: _myLoc.fix, dayMode: c.dayMode),
                  ],
                ),
                ),
              ),
            ),
          ),
        ),
        if (!_pins.isEmpty)
          Positioned(
            top: c.addMode && compact ? 122 : 66,
            left: 10,
            width: searchW,
            child: ZonesBar(
              pins: _pins,
              dayMode: c.dayMode,
              unit: loadSpeedUnit(),
              onOpen: () => showPinnedZonesSheet(context,
                  pins: _pins, dayMode: c.dayMode, unit: loadSpeedUnit(), onShow: _showBounds),
              onCentre: () {
                final b = pinnedFocusBounds(_pins);
                if (b != null) _showBounds(b);
              },
            ),
          ),
        if (c.anyLoading)
          const Positioned(top: 0, left: 0, right: 0, child: LinearProgressIndicator(minHeight: 3)),
        Positioned(
          top: 10,
          left: 10,
          width: searchW,
          child: PlannerSearchBox(
              key: _searchKey,
              dayMode: c.dayMode,
              compact: small,
              maxListHeight: math.max(96.0, math.min(340.0, area.height - 80)),
              onSearch: _search,
              onWarmUp: _warmSearch,
              onPick: _pickResult,
              onOpenSingle: _openSingleResult,
              onQuery: _onQuery,
              onCleared: _onSearchCleared,
              onSelect: _showResult,
              onSubmitted: _mapFocus.requestFocus),
        ),
        Positioned(
          right: 10,
          bottom: 30,
          child: KeyCountHint(pending: _keys.pending, dayMode: c.dayMode),
        ),
        // Landscape phone: the programs beside the search box (no chips row).
        if (short)
          Positioned(
            top: 10,
            left: searchW + 20,
            right: 10,
            child: Align(alignment: Alignment.centerLeft, child: ProgramsButton(controller: c, overlay: true)),
          ),
        if (_myLoc.available)
          Positioned(
            right: 10,
            bottom: small ? 52 : 64,
            child: _MyLocationButton(
                state: _myLoc.state,
                dayMode: c.dayMode,
                tooltip: _cmd(Cmd.goToMyLocation)
                    .tip(_myLoc.isOn ? 'Go to my location' : 'Go to my location (turns location on)'),
                onPressed: () => _goToMyLocation(turnOn: true)),
          ),
        // Add mode by keyboard: Enter places the waypoint at this cross.
        if (c.addMode && !compact)
          Positioned.fill(
            child: IgnorePointer(
              child: Center(
                  child: Icon(Icons.add, key: const ValueKey('planner_add_crosshair'), size: 28, color: p.nav)),
            ),
          ),
        if (c.addMode)
          compact
              ? Positioned(
                  top: 66,
                  left: 10,
                  right: 10,
                  child: AddModeBanner(dayMode: c.dayMode, compact: true, onCancel: () => c.setAddMode(false)),
                )
              : Positioned(
                  top: short ? 66 : 10,
                  right: 10,
                  child: AddModeBanner(dayMode: c.dayMode, onCancel: () => c.setAddMode(false)),
                ),
        Positioned(
          left: 10,
          bottom: legendBottom,
          child: ValueListenableBuilder<int>(
            valueListenable: _act.revision,
            builder: (_, __, ___) =>
                MapLegend(
                    controller: c,
                    hiddenCount: _hiddenCount,
                    maxRows: math.max(1, legendRows),
                    collapsed: legendFolded,
                    onToggle: () => _setLegendFolded(!legendFolded)),
          ),
        ),
      ],
    );
  }
}

/// "Show: …" — which POIs the map shows by activation date (same choices and
/// labels as the phone's Nearby list; persisted in [ActivationService]).
class _ShowMenu extends StatelessWidget {
  final bool dayMode;
  final ActivationService service;

  /// Narrow window: icon only (highlighted when filtering; label in the tooltip).
  final bool compact;
  const _ShowMenu({required this.dayMode, required this.service, this.compact = false});

  @override
  Widget build(BuildContext context) {
    final p = Palette.of(dayMode);
    final f = service.filter;
    final on = f != ActivationFilter.all;
    return PopupMenuButton<ActivationFilter>(
      key: const ValueKey('planner_show_menu'),
      tooltip: compact ? 'Show: ${f.label}' : 'Show POIs by activation',
      initialValue: f,
      onSelected: service.setFilter,
      itemBuilder: (_) => [
        for (final v in ActivationFilter.values)
          CheckedPopupMenuItem(value: v, checked: v == f, child: Text(v.label, style: TextStyle(color: p.textPrimary))),
      ],
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 8),
        child: Row(mainAxisSize: MainAxisSize.min, children: [
          Icon(on ? Icons.filter_alt : Icons.filter_alt_outlined, color: on ? p.textPrimary : p.textSecondary),
          if (!compact) ...[
            const SizedBox(width: 6),
            Text('Show: ${f.label}',
                style: TextStyle(
                    color: on ? p.textPrimary : p.textSecondary,
                    fontSize: 13,
                    fontWeight: on ? FontWeight.w700 : FontWeight.w400)),
          ],
          Icon(Icons.arrow_drop_down, color: p.textSecondary),
        ]),
      ),
    );
  }
}

enum _More {
  programGuides('Program guides', Icons.checklist),
  bandplan('Bandplan', Icons.settings_input_antenna),
  // Phone layout only (on a wide window these are toolbar buttons).
  openGpx('Open GPX (adds its waypoints)…', Icons.file_open_outlined),
  saveGpx('Save GPX (download)', Icons.download_outlined),
  importActivations('Import activations (ADIF / backup)…', Icons.upload_file_outlined),
  exportActivations('Export activations…', Icons.save_alt_outlined),
  offline('Make available offline…', Icons.offline_pin_outlined),
  tileCache('Map tile cache…', Icons.cached),
  myLocation('Use my location', Icons.my_location),
  androidApp('Get the Android app (APK)', Icons.android),
  shortcuts('Keyboard shortcuts', Icons.keyboard_outlined),
  licences('Licences & data credits', Icons.info_outline);

  final String label;
  final IconData icon;
  const _More(this.label, this.icon);
}

/// Overflow menu: program guides, bandplan, activation log import / export, licences +
/// data credits.
class _MoreMenu extends StatelessWidget {
  final bool dayMode;
  final ValueChanged<_More> onSelected;

  /// Offers "Make available offline…" (web planner only).
  final bool offline;
  /// Offers "Map tile cache…".
  final bool tileCache;

  /// "Use my location" (a checked entry with its state); null: not offered.
  final MyLocationController? myLocation;

  /// The key of an item (shown at its right), null for none.
  final String? Function(_More)? keyOf;

  /// Phone layout: also offers the GPX open / save of the wide toolbar.
  final bool compact;
  const _MoreMenu(
      {required this.dayMode,
      required this.onSelected,
      this.offline = false,
      this.tileCache = false,
      this.myLocation,
      this.keyOf,
      this.compact = false,
      this.menuKey});

  /// Lets `M` open the menu.
  final GlobalKey<PopupMenuButtonState<_More>>? menuKey;

  bool _offers(_More m) => switch (m) {
        _More.offline => offline,
        _More.tileCache => tileCache,
        _More.openGpx || _More.saveGpx => compact,
        _ => true,
      };

  @override
  Widget build(BuildContext context) {
    final p = Palette.of(dayMode);
    return KeyedSubtree(
      key: const ValueKey('planner_more_menu'),
      child: PopupMenuButton<_More>(
      key: menuKey,
      tooltip: 'Program guides, bandplan, activations import / export, shortcuts, licences',
      icon: Icon(Icons.more_vert, color: p.textSecondary),
      onSelected: onSelected,
      itemBuilder: (_) => [
        for (final m in _More.values)
          if (m == _More.myLocation && myLocation != null)
            _locationItem(myLocation!, p)
          else if (m != _More.myLocation && _offers(m))
            PopupMenuItem(
              value: m,
              child: Row(children: [
                Icon(m.icon, color: p.textSecondary, size: 20),
                const SizedBox(width: 12),
                Flexible(child: Text(m.label, style: TextStyle(color: p.textPrimary))),
                if (compact ? null : keyOf?.call(m) case final k?) ...[
                  const SizedBox(width: 16),
                  Text(k, style: TextStyle(color: p.textDim, fontSize: 12, fontFamily: 'monospace')),
                ],
              ]),
            ),
      ],
      ),
    );
  }

  /// "Use my location" with a check box and its state / privacy note.
  PopupMenuItem<_More> _locationItem(MyLocationController l, Palette p) {
    final on = l.isOn;
    return PopupMenuItem(
      key: const ValueKey('planner_my_location_toggle'),
      value: _More.myLocation,
      enabled: l.available,
      child: Row(children: [
        Icon(on ? Icons.my_location : Icons.location_disabled_outlined, color: p.textSecondary, size: 20),
        const SizedBox(width: 12),
        Flexible(
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: [
            Text(_More.myLocation.label, style: TextStyle(color: l.available ? p.textPrimary : p.textDim)),
            Text(l.subtitle,
                key: const ValueKey('planner_my_location_subtitle'),
                style: TextStyle(color: p.textDim, fontSize: 12)),
          ]),
        ),
        const SizedBox(width: 16),
        Icon(on ? Icons.check_box : Icons.check_box_outline_blank,
            color: on ? p.textPrimary : p.textDim, size: 20),
      ]),
    );
  }
}

/// The map's "Go to my location" button (state as its icon).
class _MyLocationButton extends StatelessWidget {
  final MyLocationState state;
  final bool dayMode;
  final String tooltip;
  final VoidCallback onPressed;
  const _MyLocationButton(
      {required this.state, required this.dayMode, required this.tooltip, required this.onPressed});

  @override
  Widget build(BuildContext context) {
    final p = Palette.of(dayMode);
    final icon = switch (state) {
      MyLocationState.on => Icons.my_location,
      MyLocationState.starting => Icons.location_searching,
      _ => Icons.location_disabled_outlined,
    };
    return Material(
      color: p.sheetBg,
      shape: CircleBorder(side: BorderSide(color: p.border)),
      child: IconButton(
        key: const ValueKey('planner_my_location_button'),
        tooltip: tooltip,
        icon: Icon(icon, color: state == MyLocationState.on ? p.textPrimary : p.textSecondary),
        onPressed: onPressed,
      ),
    );
  }
}

class _TilesMenu extends StatelessWidget {
  final PlannerController controller;

  /// Narrow window: icon only (the background's name in the tooltip).
  final bool compact;
  const _TilesMenu({required this.controller, this.compact = false});

  @override
  Widget build(BuildContext context) {
    final p = Palette.of(controller.dayMode);
    return PopupMenuButton<PlannerTiles>(
      tooltip: compact ? 'Map background: ${controller.tiles.shortLabel}' : 'Map background',
      initialValue: controller.tiles,
      onSelected: controller.setTiles,
      itemBuilder: (_) => [
        for (final t in PlannerTiles.values)
          CheckedPopupMenuItem(
              value: t, checked: t == controller.tiles, child: Text(t.label, style: TextStyle(color: p.textPrimary))),
      ],
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 8),
        child: Row(mainAxisSize: MainAxisSize.min, children: [
          Icon(Icons.layers_outlined, color: p.textSecondary),
          if (!compact) ...[
            const SizedBox(width: 6),
            Text(controller.tiles.shortLabel, style: TextStyle(color: p.textSecondary, fontSize: 13)),
          ],
          Icon(Icons.arrow_drop_down, color: p.textSecondary),
        ]),
      ),
    );
  }
}

/// Rating filter next to "Show: …": a menu — All (avoided POIs dimmed) /
/// Default (avoided hidden) / Favourites only (persisted in
/// [ActivationService], shared with the phone's [RatingFilterChip]).
class _RatingFilterButton extends StatelessWidget {
  final bool dayMode;
  final ActivationService service;
  const _RatingFilterButton({required this.dayMode, required this.service});

  @override
  Widget build(BuildContext context) {
    final p = Palette.of(dayMode);
    final f = service.ratingFilter;
    final on = f != PoiRatingFilter.normal;
    return PopupMenuButton<PoiRatingFilter>(
      key: const ValueKey('planner_rating_filter'),
      tooltip: ratingFilterTooltip(f).replaceAll('tap', 'click'),
      initialValue: f,
      color: p.sheetBg,
      onSelected: service.setRatingFilter,
      itemBuilder: (_) => ratingFilterMenuItems(p, f),
      icon: Icon(ratingFilterIcon(f), color: on ? p.textPrimary : p.textSecondary),
    );
  }
}

/// "Private playgrounds" toggle, shown while the Playgrounds layer is on:
/// restricted ones (private, customers or residents only…) are hidden by
/// default (persisted in [ActivationService], like the phone's chip).
class _RestrictedToggle extends StatelessWidget {
  final bool dayMode;
  final ActivationService service;
  const _RestrictedToggle({required this.dayMode, required this.service});

  @override
  Widget build(BuildContext context) {
    final p = Palette.of(dayMode);
    final on = service.showRestricted;
    return IconButton(
      key: const ValueKey('planner_show_restricted'),
      tooltip: on ? 'Private playgrounds shown — click to hide' : 'Private playgrounds hidden — click to show',
      isSelected: on,
      icon: Icon(on ? Icons.lock_open : Icons.lock_outline, color: on ? p.textPrimary : p.textSecondary),
      onPressed: () => service.setShowRestricted(!on),
    );
  }
}
