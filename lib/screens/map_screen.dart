import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_map/flutter_map.dart' show CameraFit, LatLngBounds, MapCamera, MapController, Marker, MarkerLayer;
import 'package:geolocator/geolocator.dart';
import 'package:get_storage/get_storage.dart';
import 'package:latlong2/latlong.dart' show LatLng;
import 'package:url_launcher/url_launcher.dart' as launcher;

import '../config/tuning.dart';
import '../map/activation_zone.dart' show ActivationZoneShape, ZoneSource;
import '../map/search_area_layer.dart';
import '../map/basemap_layer.dart' show BasemapStore;
import '../map/map_projection.dart' show zoomToShowRadius;
import '../map/map_tiles.dart';
import '../map/nav_layers.dart';
import '../map/poi_activation.dart';
import '../map/poi_source.dart';
import '../map/qth_map.dart';
import '../map/zone_geometry.dart' show distanceToRegionM;
import '../models/city.dart';
import '../models/pinned_zone.dart';
import '../models/poi_category.dart';
import '../models/poi_hit.dart';
import '../models/waypoint.dart';
import '../refdata/poi_search.dart';
import '../refdata/ref_table.dart';
import '../services/activation_service.dart';
import '../services/activation_zone_service.dart';
import '../widgets/bandplan_screen.dart';
import '../services/anchor_service.dart';
import '../services/city_service.dart';
import '../services/gugik_tiles.dart';
import '../services/live_position.dart';
import '../services/offline_map_service.dart';
import '../services/pinned_zones_service.dart';
import '../services/poi_service.dart';
import '../services/reference_service.dart';
import '../services/screen_data_keep.dart';
import '../services/waypoint_service.dart';
import '../services/zone_overlap_finder.dart';
import '../settings/display_settings.dart';
import '../theme/material_theme.dart' show paletteActionStyle;
import '../theme/palette.dart';
import '../utils/coordinate_utils.dart' show formatLatF, formatLonF;
import '../utils/formatting.dart';
import '../utils/geo_utils.dart';
import '../widgets/activation_filter_chip.dart';
import '../widgets/city_detail_sheet.dart';
import '../widgets/map_search_panel.dart';
import '../widgets/position_formats.dart';
import '../widgets/pinned_zones_ui.dart';
import '../widgets/ref_detail_sheet.dart';
import 'offline_maps_screen.dart';

/// Raster layer under the overlays. The bundled vector basemap is always drawn
/// underneath, so the map stays usable offline (and where online tiles fail).
enum MapSource {
  basemap('basemap', 'Offline basemap'),
  file('file', 'Offline map file'),
  osm('osm', 'OpenStreetMap (online)'),
  openTopo('topo', 'OpenTopoMap (online)'),
  gugikOrtho('ortho', 'Poland – aerial photo (GUGiK, online)');

  final String id;
  final String label;
  const MapSource(this.id, this.label);

  bool get isOnline => this == osm || this == openTopo || this == gugikOrtho;
}

/// The source to show: the saved choice when still possible; with nothing
/// saved, the imported map file if installed, else the offline basemap. A saved
/// "file" whose map was removed falls back to the basemap.
MapSource resolveMapSource(String? savedId, {required bool fileAvailable}) {
  final saved = MapSource.values.where((m) => m.id == savedId).firstOrNull;
  if (saved == null) return fileAvailable ? MapSource.file : MapSource.basemap;
  if (saved == MapSource.file && !fileAvailable) return MapSource.basemap;
  return saved;
}

/// Opening view: the current position at [PhoneMapTuning.initialZoom]; with no
/// position at all, the last viewed camera ([savedCamera] = [lat, lon, zoom]),
/// else the active target / MOB ([focus]), else a default region. An old camera
/// is never restored when a position is available.
({LatLng center, double zoom}) initialMapView({LatLng? position, List? savedCamera, LatLng? focus}) {
  if (position != null) return (center: position, zoom: PhoneMapTuning.initialZoom);
  if (savedCamera != null && savedCamera.length == 3 && savedCamera.every((e) => e is num)) {
    final lat = (savedCamera[0] as num).toDouble(), lon = (savedCamera[1] as num).toDouble();
    final z = (savedCamera[2] as num).toDouble();
    if (lat.abs() <= 90 && lon.abs() <= 180 && z >= MapTuning.minZoom && z <= MapTuning.maxZoom) {
      return (center: LatLng(lat, lon), zoom: z);
    }
  }
  if (focus != null) return (center: focus, zoom: PhoneMapTuning.initialZoom);
  return (center: const LatLng(PhoneMapTuning.noFixLat, PhoneMapTuning.noFixLon), zoom: PhoneMapTuning.noFixZoom);
}

/// Follow-me: whether moving the camera to [to] would visibly change the view —
/// false when [to] is within [PhoneMapTuning.followMinMovePx] screen pixels of
/// the current centre (GPS jitter while standing / at anchor) and no zoom-in is
/// requested ([minZoom] at or below the current zoom).
bool followMoveNeeded(MapCamera camera, LatLng to, {double? minZoom}) {
  if (minZoom != null && minZoom > camera.zoom) return true;
  final d = camera.projectAtZoom(to) - camera.projectAtZoom(camera.center);
  return d.distance >= PhoneMapTuning.followMinMovePx;
}

/// Where the map screen gets its POI data. The default ([ServicePoiData]) reads
/// the app services; tests inject fakes.
abstract class MapPoiData {
  /// Categories that can be shown (enabled in Settings and with data).
  List<PoiCategory> get available;

  /// Categories shown when the screen opens.
  Set<PoiCategory> get initialSelection;

  void saveSelection(Set<PoiCategory> selected);

  /// The source if its data is already in memory (no loading), else null.
  PoiSource? sourceNow(PoiCategory c);

  /// Loads the category's data (may take a second for big reference lists).
  Future<PoiSource?> load(PoiCategory c);

  /// The category was switched off on the map: free its data unless something
  /// else (the dashboard's current category) still uses it.
  void unload(PoiCategory c);

  /// The screen is closing: free what it loaded.
  void release();
}

/// [MapPoiData] over PoiService / CityService / ReferenceService.
class ServicePoiData implements MapPoiData {
  const ServicePoiData();

  @override
  List<PoiCategory> get available => PoiService.instance.active;

  /// The persisted list selection (shared with the Nearby POI list) — by
  /// default every enabled category but the playgrounds
  /// ([PoiService.defaultListSelection]), so the map shows many programs at
  /// once for planning.
  @override
  Set<PoiCategory> get initialSelection {
    final avail = available;
    final s = PoiService.instance.listSelection.where(avail.contains).toSet();
    return s.isNotEmpty ? s : PoiService.instance.defaultListSelection.where(avail.contains).toSet();
  }

  @override
  void saveSelection(Set<PoiCategory> selected) => PoiService.instance.setListSelection(selected);

  @override
  PoiSource? sourceNow(PoiCategory c) {
    final mode = PoiService.cityModeOf(c);
    if (mode != null) {
      final all = CityService.instance.allForMode(mode);
      return all.isEmpty ? null : CityPoiSource(c, all);
    }
    final t = ReferenceService.instance.table(c);
    return t == null ? null : RefPoiSource(c, t);
  }

  @override
  Future<PoiSource?> load(PoiCategory c) async {
    final now = sourceNow(c);
    if (now != null) return now;
    // A city/port list loads lazily (in the background) since the audit:
    // opened right after start, the map must wait for it, not miss the layer.
    final mode = PoiService.cityModeOf(c);
    if (mode != null) {
      await CityService.instance.ensureMode(mode);
      return sourceNow(c);
    }
    if (!c.hasRefTable) return null;
    final t = await ReferenceService.instance.load(c);
    return t == null ? null : RefPoiSource(c, t);
  }

  @override
  void unload(PoiCategory c) {
    if (c.hasRefTable && !PoiService.instance.dashboardCategories.contains(c)) ReferenceService.instance.unload(c);
  }

  /// Back to the dashboard's table alone, after a while (a table costs about
  /// its file size in RAM; see [ScreenDataKeep]).
  @override
  void release() => ScreenDataKeep.instance.releaseLater();
}

/// Offline planning map (phone). Reached from the Waypoints screen menu only —
/// never from the dashboard (anti-misclick, CONSTITUTION §5.8).
///
/// Shows the bundled vector basemap, optionally under raster tiles chosen with
/// the layers button ([MapSource]: the active offline MBTiles file, or online
/// OpenStreetMap / OpenTopoMap / the GUGiK aerial photo when the user picks them — usable offline,
/// online only on explicit choice and only for the tiles in view, no
/// prefetch), every selected POI category at once (clustered), saved
/// waypoints, the active target, MOB points and the anchor circle when armed.
/// The "Show: …" chip filters POIs by last activation ([ActivationService]
/// filter, persisted and shared with the Nearby list) and the rating chip
/// picks All / Default (avoided POIs hidden) / Favourites (combinable); hidden
/// POIs leave the clusters, shown activated ones get a ring, favourites a
/// star, avoided ones (All only) are dimmed and struck through. Playgrounds with
/// restricted access are left out unless the "Private" chip is on. Tapping an
/// OpenStreetMap-based attribution opens the OSM copyright page.
///
/// Search (app bar): reference code, name, note text, coordinates or a
/// Maidenhead locator over the categories loaded on the map — the shared
/// pure-Dart search of the web planner ([poiSearch]), run on the keyboard's
/// Search action only, fully offline. Back closes the search first.
///
/// Pops with `true` when a navigation target was picked, so the Waypoints
/// screen closes too and the dashboard refreshes.
///
/// GPS / battery: this screen opens NO position stream. The dashboard stays
/// mounted underneath with its single navigation stream (charger-aware power
/// profile) and publishes each foreground fix to [LivePosition]; the map
/// listens only while it is mounted. Nothing is published while the screen is
/// off, so the map does no work then. No timers; repaints only on a fix, a
/// gesture or a data change.
class MapScreen extends StatefulWidget {
  final Position? position;
  final bool dayMode;
  final SpeedUnit speedUnit;
  final CoordFormat coordFormat;
  final LocatorType locatorType;

  /// Live fixes (default: [LivePosition.notifier]).
  final ValueListenable<Position?>? positionUpdates;

  /// Test seams.
  final MapPoiData poiData;
  final BasemapStore? basemapStore;

  /// Builds a NEW offline raster layer each call (default: [OfflineMapService]);
  /// null = no imported map. Called again whenever the file layer is re-selected,
  /// because flutter_map disposes the provider when its layer goes away.
  final Future<MapTiles?> Function()? loadTiles;

  /// Opens an external link (attribution → licence page); default: the
  /// browser via url_launcher.
  final Future<bool> Function(Uri url)? openLink;

  /// Loads the selected POI's activation zone (default: the app's service).
  final ActivationZoneService? zoneService;

  /// Pinned zones (default: [PinnedZones.instance]) and the "Find
  /// overlapping" search (default: a [ZoneOverlapFinder] over [zoneService]).
  final PinnedZones? pinnedZones;
  final ZoneOverlapFinder? overlapFinder;

  const MapScreen({
    super.key,
    required this.position,
    required this.dayMode,
    required this.speedUnit,
    required this.coordFormat,
    required this.locatorType,
    this.positionUpdates,
    this.poiData = const ServicePoiData(),
    this.basemapStore,
    this.loadTiles,
    this.openLink,
    this.zoneService,
    this.pinnedZones,
    this.overlapFinder,
  });

  @override
  State<MapScreen> createState() => _MapScreenState();
}

class _MapScreenState extends State<MapScreen> {
  Palette get _pal => Palette.of(widget.dayMode);
  final _controller = MapController();
  late final ValueListenable<Position?> _updates;

  Position? _pos;
  bool _follow = true;
  late Set<PoiCategory> _selected;
  late final List<PoiCategory> _available;
  final _sources = <PoiCategory, PoiSource>{};
  final _loading = <PoiCategory>{};
  bool _loaderRunning = false;
  static const _sourceKey = 'map_source';
  static const _cameraKey = 'map_camera';
  MapSource _source = MapSource.basemap;
  bool _fileAvailable = false;

  /// Why the last attempt to open the offline map file failed (shown when the
  /// user picks "Offline map file"); null when it opened or none is installed.
  String? _fileError;

  /// An offline map is installed — "Offline map file" stays in the layer menu
  /// even when it can't be opened, so the user learns why instead of the
  /// entry silently missing.
  bool get _fileListed => _fileAvailable || (widget.loadTiles == null && OfflineMapService.instance.maps.isNotEmpty);
  MapTiles _tiles = const NoTiles();

  /// The selected POI's estimated activation zone (while its sheet is open).
  late final ZoneSelection _zone = ZoneSelection(service: widget.zoneService);

  /// Pinned zones (kept after the sheet closes) and their common area.
  late final PinnedZones _pins = widget.pinnedZones ?? PinnedZones.instance;
  late final ZoneOverlapFinder _finder = widget.overlapFinder ?? ZoneOverlapFinder(service: widget.zoneService);
  bool _finding = false;

  // Search (S20): open = the app bar shows the field; [_results] null = none yet.
  bool _searchOpen = false;
  bool _searching = false;
  List<SearchResult>? _results;
  int _searchGen = 0; // bumped on close / new search: a late answer is dropped
  final _searchText = TextEditingController();
  final _searchFocus = FocusNode();

  /// Marker of a picked coordinate / locator result (until the next search).
  LatLng? _searchMark;
  // What a searched locator / MGRS / coordinates cover (drawn; null: a pin).
  GeoArea? _searchArea;

  late final LatLng _initialCenter;
  late final double _initialZoom;

  @override
  void initState() {
    super.initState();
    ScreenDataKeep.instance.opened();
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    _updates = widget.positionUpdates ?? LivePosition.notifier;
    // Current position first: the fix handed in, else the dashboard's last one.
    _pos = widget.position ?? _updates.value;
    _updates.addListener(_onFix);

    final view = initialMapView(
      position: _pos == null ? null : LatLng(_pos!.latitude, _pos!.longitude),
      savedCamera: GetStorage().read<List>(_cameraKey),
      focus: switch (WaypointService.instance.active ?? WaypointService.instance.emergency) {
        final w? => LatLng(w.lat, w.lon),
        null => null,
      },
    );
    _initialCenter = view.center;
    _initialZoom = view.zoom;

    _available = widget.poiData.available;
    _selected = widget.poiData.initialSelection.where(_available.contains).toSet();
    _syncSources();
    _loadTiles();
    _pins.addListener(_onPins);
    if (widget.loadTiles == null) OfflineMapService.instance.revision.addListener(_onOfflineMaps);
    _pins.ensureLoaded(); // pinned zones: circles / bundled summits / saved parks, no request
  }

  void _onPins() {
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    _updates.removeListener(_onFix);
    // Remember the view — used next time only if there is no position at all.
    try {
      final c = _controller.camera;
      GetStorage().write(_cameraKey, [c.center.latitude, c.center.longitude, c.zoom]);
    } catch (_) {}
    widget.poiData.release();
    ScreenDataKeep.instance.closed();
    // P11: free the detailed basemap levels (the overview level stays for the dashboard).
    (widget.basemapStore ?? BasemapStore.instance).trim();
    _pins.removeListener(_onPins);
    OfflineMapService.instance.revision.removeListener(_onOfflineMaps);
    _controller.dispose();
    _zone.dispose();
    _searchText.dispose();
    _searchFocus.dispose();
    super.dispose();
  }

  Future<MapTiles?> _buildFileTiles() async {
    _fileError = null;
    try {
      return await (widget.loadTiles ?? _offlineTiles)();
    } catch (e) {
      _fileError = '$e';
      // A broken map file must not break the map; the reason is shown when
      // the user picks the file layer.
      return null;
    }
  }

  /// The installed maps changed (e.g. a region update finished while this
  /// screen is open): when the file layer shows a map that is no longer the
  /// active one, switch to the active map — the old provider is disposed,
  /// closing its database, so a replaced file can be deleted
  /// ([OfflineMapService.removeSuperseded]).
  Future<void> _onOfflineMaps() async {
    final svc = OfflineMapService.instance;
    final active = svc.info?.fileName;
    if (_source != MapSource.file || _fileSwitching || active == null || svc.isOpen(active)) return;
    _fileSwitching = true;
    try {
      final t = await _buildFileTiles();
      if (!mounted || _source != MapSource.file) {
        if (t is ProviderTiles) t.provider.dispose();
        return;
      }
      setState(() {
        _fileAvailable = t != null;
        _source = t == null ? MapSource.basemap : MapSource.file;
        _tiles = t ?? const NoTiles();
      });
    } finally {
      _fileSwitching = false;
    }
  }

  bool _fileSwitching = false;

  /// Picks the initial source. The probe provider is used when the file layer
  /// is shown, otherwise disposed at once (it holds the database open).
  Future<void> _loadTiles() async {
    final probe = await _buildFileTiles();
    if (!mounted) {
      if (probe is ProviderTiles) probe.provider.dispose();
      return;
    }
    _fileAvailable = probe != null;
    final src = resolveMapSource(GetStorage().read<String>(_sourceKey), fileAvailable: _fileAvailable);
    if (src != MapSource.file && probe is ProviderTiles) probe.provider.dispose();
    setState(() {
      _source = src;
      _tiles = src == MapSource.file ? probe! : _tilesFor(src);
    });
  }

  static MapTiles _tilesFor(MapSource s) => switch (s) {
        MapSource.osm => OnlineTiles.osm,
        MapSource.openTopo => OnlineTiles.openTopoMap,
        MapSource.gugikOrtho => GugikOrtho.tiles,
        _ => const NoTiles(),
      };

  Future<void> _selectSource(MapSource s) async {
    if (s == _source) return;
    GetStorage().write(_sourceKey, s.id);
    if (s == MapSource.file) {
      final t = await _buildFileTiles(); // fresh provider: the last one was disposed
      if (!mounted) {
        if (t is ProviderTiles) t.provider.dispose();
        return;
      }
      if (t == null) {
        setState(() => _fileAvailable = false);
        _snack(_fileError == null
            ? 'The offline map file could not be opened.'
            : 'The offline map file could not be opened: $_fileError');
        return;
      }
      setState(() {
        _source = s;
        _tiles = t;
      });
      return;
    }
    setState(() {
      _source = s;
      _tiles = _tilesFor(s);
    });
  }

  /// Offline maps (downloads / installed maps), with the visible area for the
  /// aerial-photo download. On return the file layer is rebuilt: the active
  /// map may have changed, been added or removed.
  Future<void> _openOfflineMaps() async {
    MapBounds? view;
    try {
      final b = _controller.camera.visibleBounds;
      view = MapBounds(b.west, b.south, b.east, b.north);
    } catch (_) {}
    await Navigator.push(context,
        MaterialPageRoute(builder: (_) => OfflineMapsScreen(dayMode: widget.dayMode, viewBounds: view)));
    if (!mounted) return;
    final t = await _buildFileTiles();
    if (!mounted) {
      if (t is ProviderTiles) t.provider.dispose();
      return;
    }
    if (_source == MapSource.file || (t != null && !_fileAvailable && _source == MapSource.basemap)) {
      // Show the (new) active map file; none left → basemap.
      setState(() {
        _fileAvailable = t != null;
        _source = t == null ? MapSource.basemap : MapSource.file;
        _tiles = t ?? const NoTiles();
      });
      GetStorage().write(_sourceKey, _source.id);
    } else {
      if (t is ProviderTiles) t.provider.dispose();
      setState(() => _fileAvailable = t != null);
    }
  }

  /// Bandplan for the GPS position, else the map centre (region choice).
  void _openBandplan() {
    final p = _pos;
    if (p != null) {
      openBandplan(context, dayMode: widget.dayMode, lat: p.latitude, lon: p.longitude);
      return;
    }
    LatLng? c;
    try {
      c = _controller.camera.center;
    } catch (_) {}
    openBandplan(context, dayMode: widget.dayMode, lat: c?.latitude, lon: c?.longitude, from: 'the map centre');
  }

  Widget _sourceMenu() => PopupMenuButton<Object>(
        tooltip: 'Map layer',
        icon: Icon(_source.isOnline ? Icons.public : Icons.layers_outlined, color: _pal.textDim),
        color: _pal.sheetBg,
        onSelected: (v) => v is MapSource ? _selectSource(v) : _openOfflineMaps(),
        itemBuilder: (_) => [
          for (final m in MapSource.values)
            if (m != MapSource.file || _fileListed)
              PopupMenuItem<Object>(
                value: m,
                child: Row(children: [
                  Icon(m == _source ? Icons.radio_button_checked : Icons.radio_button_unchecked,
                      size: 18, color: m == _source ? _pal.textPrimary : _pal.textDim),
                  const SizedBox(width: 12),
                  Flexible(
                    child: Text(m.label,
                        overflow: TextOverflow.ellipsis, style: TextStyle(color: _pal.textSecondary)),
                  ),
                ]),
              ),
          const PopupMenuDivider(),
          PopupMenuItem<Object>(
            value: 'offline',
            child: Row(children: [
              Icon(Icons.download_for_offline_outlined, size: 18, color: _pal.textDim),
              const SizedBox(width: 12),
              Text('Offline maps…', style: TextStyle(color: _pal.textSecondary)),
            ]),
          ),
        ],
      );

  static Future<MapTiles?> _offlineTiles() async {
    await OfflineMapService.instance.ensureLoaded();
    return OfflineMapService.instance.buildTiles();
  }

  // ── POI sources ────────────────────────────────────────────────────────────

  /// Adds what is in memory now; queues the rest for loading one table at a
  /// time (peak memory / CPU stay at one reference list), each shown as it arrives.
  void _syncSources() {
    for (final c in _selected) {
      if (_sources.containsKey(c)) continue;
      final s = widget.poiData.sourceNow(c);
      if (s != null) {
        _sources[c] = s;
      } else {
        _loading.add(c);
      }
    }
    _runLoader();
  }

  Future<void> _runLoader() async {
    if (_loaderRunning) return;
    _loaderRunning = true;
    try {
      while (mounted) {
        final next = PoiCategory.values.where((c) => _loading.contains(c) && _selected.contains(c));
        if (next.isEmpty) break;
        final c = next.first;
        PoiSource? s;
        try {
          s = await widget.poiData.load(c);
        } catch (_) {
          s = null;
        }
        if (!mounted) return;
        final keep = _selected.contains(c);
        setState(() {
          _loading.remove(c);
          if (s != null && keep) _sources[c] = s;
        });
        // Switched off while it was loading → free it again.
        if (s != null && !keep) widget.poiData.unload(c);
      }
    } finally {
      _loaderRunning = false;
    }
    if (mounted) setState(() => _loading.removeWhere((c) => !_selected.contains(c)));
  }

  /// Switching a category off frees its source and (unless the dashboard uses
  /// it) its table — the map can show many big lists, so memory follows what
  /// is on screen. Switching it back on reloads it.
  void _toggle(PoiCategory c, bool on) {
    setState(() {
      if (on) {
        _selected.add(c);
      } else {
        _selected.remove(c);
        _sources.remove(c);
      }
    });
    widget.poiData.saveSelection(_selected);
    if (on) {
      _syncSources();
    } else if (!_loading.contains(c)) {
      widget.poiData.unload(c); // a load in flight is freed when it lands
    }
  }

  List<PoiSource> get _visibleSources => applyRestrictedFilter([
        for (final c in PoiCategory.values)
          if (_selected.contains(c) && _sources[c] != null) _sources[c]!,
      ], showRestricted: ActivationService.instance.showRestricted);

  /// "Playgrounds within X m" tapped on a POI's sheet: the playground layer
  /// on, the camera on the POI at a zoom that shows the circle.
  void _showPlaygroundsAround(double lat, double lon, double radiusM) {
    if (!_available.contains(PoiCategory.playground)) {
      _snack('No playground data on this phone.');
      return;
    }
    if (!_selected.contains(PoiCategory.playground)) _toggle(PoiCategory.playground, true);
    setState(() => _follow = false);
    double px = 360;
    try {
      px = math.min(_controller.camera.nonRotatedSize.width, _controller.camera.nonRotatedSize.height);
    } catch (_) {}
    try {
      _controller.move(LatLng(lat, lon), zoomToShowRadius(lat, radiusM, px));
    } catch (_) {}
  }

  // ── Position / camera ─────────────────────────────────────────────────────

  void _onFix() {
    final p = _updates.value;
    if (p == null || !mounted) return;
    final first = _pos == null;
    setState(() => _pos = p);
    // The first fix after opening without a position zooms in to the local view
    // (unless the user has panned — that turned follow off).
    if (_follow) {
      _moveTo(LatLng(p.latitude, p.longitude),
          minZoom: first ? PhoneMapTuning.initialZoom : null, skipTiny: true);
    }
  }

  void _moveTo(LatLng to, {double? minZoom, bool skipTiny = false}) {
    try {
      final cam = _controller.camera;
      // Follow-me skips sub-pixel GPS jitter: no camera move, no map repaint.
      if (skipTiny && !followMoveNeeded(cam, to, minZoom: minZoom)) return;
      final z = cam.zoom;
      _controller.move(to, minZoom == null ? z : math.max(z, minZoom));
    } catch (_) {
      // Map not laid out yet — the initial centre already covers it.
    }
  }

  void _onCamera(MapCamera _, bool hasGesture) {
    if (hasGesture && _follow) setState(() => _follow = false);
  }

  void _recentre() {
    final p = _pos;
    if (p == null) {
      _snack('Waiting for a GPS fix…');
      return;
    }
    _moveTo(LatLng(p.latitude, p.longitude), minZoom: PhoneMapTuning.recentreMinZoom);
  }

  /// The one position button: re-centre and follow (panning by hand turns
  /// follow off again — [_onCamera]).
  void _recentreAndFollow() {
    if (!_follow) setState(() => _follow = true);
    _recentre();
  }

  NavOverlay _nav() {
    final p = _pos;
    final ws = WaypointService.instance;
    final an = AnchorService.instance;
    final heading = p != null && p.speed >= GpsTuning.trkHeadingMinSpeed && !p.heading.isNaN && p.heading >= 0
        ? p.heading
        : null;
    return NavOverlay(
      position: p == null ? null : LatLng(p.latitude, p.longitude),
      headingDeg: heading,
      accuracyM: p?.accuracy,
      waypoints: ws.waypoints,
      target: ws.active,
      anchor: an.isActive && an.anchorLat != null && an.anchorLon != null
          ? AnchorCircle(LatLng(an.anchorLat!, an.anchorLon!), an.radiusM)
          : null,
    );
  }

  // ── Actions ────────────────────────────────────────────────────────────────

  void _snack(String msg) => ScaffoldMessenger.of(context)
    ..clearSnackBars()
    ..showSnackBar(SnackBar(
      content: Text(msg, style: TextStyle(color: _pal.textSecondary, fontSize: 13)),
      backgroundColor: _pal.snackBg,
      behavior: SnackBarBehavior.floating,
      duration: const Duration(milliseconds: 1800),
    ));

  ButtonStyle get _actionStyle => paletteActionStyle(_pal);

  Future<void> _onTapPoi(PoiHit h) async {
    _zone.select(h);
    final go = await showModalBottomSheet<bool>(
      context: context,
      backgroundColor: Colors.transparent,
      isScrollControlled: true,
      builder: (sheetCtx) => Stack(
        alignment: Alignment.bottomCenter,
        children: [
          // The sheet's content ends with room for the floating button, so it
          // never covers a row or the activation dates' remove buttons.
          h.isRef
              ? RefDetailSheet(
                  hit: h, dayMode: widget.dayMode, position: _pos, speedUnit: widget.speedUnit,
                  coordFormat: widget.coordFormat, locatorType: widget.locatorType,
                  bottomInset: RefDetailSheet.floatingActionInset,
                  zone: _zone,
                  zoneActions: ZonePinActions(
                    hit: h,
                    dayMode: widget.dayMode,
                    pins: _pins,
                    zone: _zone,
                    onFindOverlapping: (shape) => _findOverlapping(h, shape),
                  ),
                  onShowPlaygrounds: (hits, r) {
                    Navigator.pop(sheetCtx, false);
                    _showPlaygroundsAround(h.lat, h.lon, r);
                  })
              : CityDetailSheet(
                  nc: (city: h.city!, distKm: h.distKm, bearingDeg: h.bearingDeg),
                  dayMode: widget.dayMode, position: _pos, speedUnit: widget.speedUnit,
                  coordFormat: widget.coordFormat, locatorType: widget.locatorType,
                  bottomInset: RefDetailSheet.floatingActionInset),
          Positioned(
            right: 16 + MediaQuery.paddingOf(sheetCtx).right,
            bottom: 16 + MediaQuery.paddingOf(sheetCtx).bottom, // above the system nav bar
            child: FilledButton.icon(
              key: const ValueKey('mapNavigateHere'),
              style: _actionStyle,
              onPressed: () => Navigator.pop(sheetCtx, true),
              icon: const Icon(Icons.navigation_outlined),
              label: const Text('Navigate here'),
            ),
          ),
        ],
      ),
    );
    if (!mounted) return;
    if (identical(_zone.hit, h)) _zone.select(null);
    if (go == true) _navigate(h.label, h.lat, h.lon);
  }

  /// "Find overlapping" from a POI's sheet: nearby references of the
  /// categories loaded on the map whose zones overlap [h]'s (one search per
  /// tap; parks online only now, and only when connected).
  Future<void> _findOverlapping(PoiHit h, ActivationZoneShape shape) async {
    if (_finding) return;
    _finding = true;
    _snack('Looking for overlapping zones…');
    try {
      final tables = {
        for (final e in _sources.entries)
          if (e.value case RefPoiSource(:final table)) e.key: table,
      };
      final r = await _finder.find(h, shape, tables);
      if (!mounted) return;
      ScaffoldMessenger.of(context).clearSnackBars();
      await showOverlapResults(context,
          base: h, search: r, pins: _pins, dayMode: widget.dayMode, unit: widget.speedUnit);
    } finally {
      _finding = false;
    }
  }

  /// Fits the camera to [b] (follow-me off).
  /// Fits [b] in view; [bottom]: room kept free below it (a sheet).
  void _showBounds(({double south, double west, double north, double east}) b, {double bottom = 48}) {
    setState(() => _follow = false);
    try {
      _controller.fitCamera(CameraFit.bounds(
        bounds: LatLngBounds(LatLng(b.south, b.west), LatLng(b.north, b.east)),
        padding: EdgeInsets.fromLTRB(48, 48, 48, bottom),
        maxZoom: 17,
      ));
    } catch (_) {}
  }

  // Distance from the user to the common area, memoised per result and fix.
  (Object?, double, double, double?)? _distMemo;

  double? _commonDistanceM() {
    final p = _pos;
    final c = _pins.common;
    if (p == null || c.status != CommonStatus.ready || c.area.isEmpty) return null;
    final m = _distMemo;
    if (m != null && identical(m.$1, c.area) && m.$2 == p.latitude && m.$3 == p.longitude) return m.$4;
    final d = distanceToRegionM(p.latitude, p.longitude, c.area.polygons);
    _distMemo = (c.area, p.latitude, p.longitude, d);
    return d;
  }

  Future<void> _openPinnedZones() => showPinnedZonesSheet(context,
      pins: _pins,
      dayMode: widget.dayMode,
      unit: widget.speedUnit,
      distanceM: _commonDistanceM,
      onShow: _showBounds,
      onNavigate: (lat, lon) => _navigate('Common area (${_pins.common.zones} zones)', lat, lon));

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

  void _navigate(String name, double lat, double lon) {
    HapticFeedback.mediumImpact();
    WaypointService.instance.navigateTo(name, lat, lon);
    Navigator.pop(context, true);
  }

  Future<void> _onTapWaypoint(Waypoint w) async {
    final ws = WaypointService.instance;
    final isActive = ws.activeId == w.id;
    final p = _pos;
    final color = w.isEmergency ? _pal.emergency : _pal.mapWaypoint;
    final action = await showModalBottomSheet<String>(
      context: context,
      backgroundColor: _pal.sheetBg,
      shape: const RoundedRectangleBorder(borderRadius: BorderRadius.vertical(top: Radius.circular(12))),
      builder: (sheetCtx) => SafeArea(
        // Scrolls when it does not fit (landscape: the sheet is capped at 9/16
        // of the screen height).
        child: SingleChildScrollView(
          padding: const EdgeInsets.fromLTRB(20, 16, 20, 16),
          child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(w.name,
                maxLines: 3,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: 20, fontWeight: FontWeight.w700, color: color)),
            const SizedBox(height: 4),
            Text('${formatLatF(w.lat, widget.coordFormat)}  ${formatLonF(w.lon, widget.coordFormat)}',
                style: TextStyle(fontSize: 14, color: _pal.textSecondary)),
            if (p != null)
              Text(
                  '${bearing(p.latitude, p.longitude, w.lat, w.lon).round()}°  ·  '
                  '${formatDistanceUnit(haversineKm(p.latitude, p.longitude, w.lat, w.lon), widget.speedUnit)}',
                  style: TextStyle(fontSize: 14, color: _pal.textDim)),
            const SizedBox(height: 16),
            Wrap(alignment: WrapAlignment.end, spacing: 8, runSpacing: 4, children: [
              TextButton(
                onPressed: () => Navigator.pop(sheetCtx),
                child: Text('Close', style: TextStyle(color: _pal.textDim)),
              ),
              if (w.isEmergency)
                OutlinedButton.icon(
                  key: const ValueKey('mapMobDelete'),
                  style: OutlinedButton.styleFrom(side: BorderSide(color: _pal.emergency)),
                  onPressed: () => Navigator.pop(sheetCtx, 'delete'),
                  icon: Icon(Icons.delete_outline, color: _pal.emergency),
                  label: Text('Delete', style: TextStyle(color: _pal.emergency)),
                ),
              if (isActive)
                OutlinedButton.icon(
                  style: OutlinedButton.styleFrom(side: BorderSide(color: _pal.border)),
                  onPressed: () => Navigator.pop(sheetCtx, 'stop'),
                  icon: Icon(Icons.close, color: _pal.textSecondary),
                  label: Text('Stop navigating', style: TextStyle(color: _pal.textSecondary)),
                )
              else
                FilledButton.icon(
                  style: _actionStyle,
                  onPressed: () => Navigator.pop(sheetCtx, 'go'),
                  icon: const Icon(Icons.navigation_outlined),
                  label: const Text('Navigate'),
                ),
            ]),
          ]),
        ),
      ),
    );
    if (!mounted) return;
    if (action == 'delete') {
      await _confirmDeleteMob(w);
    } else if (action == 'stop') {
      ws.deactivate();
      setState(() {});
      _snack('Navigation stopped');
    } else if (action == 'go') {
      HapticFeedback.mediumImpact();
      ws.setActive(w.id);
      Navigator.pop(context, true);
    }
  }

  /// Deletes a MOB marker after a confirmation (a safety marker must not go
  /// with one tap). Removing it also clears the MOB state and stops navigation
  /// to it ([WaypointService.remove]).
  Future<void> _confirmDeleteMob(Waypoint w) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (d) => AlertDialog(
        backgroundColor: _pal.sheetBg,
        surfaceTintColor: Colors.transparent,
        title: Text('Delete ${w.name}?', style: TextStyle(color: _pal.textPrimary)),
        content: Text('The MOB marker is removed from the map and the waypoint list.',
            style: TextStyle(color: _pal.textSecondary)),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(d, false),
            child: Text('Cancel', style: TextStyle(color: _pal.textDim)),
          ),
          TextButton(
            key: const ValueKey('mapMobDeleteConfirm'),
            onPressed: () => Navigator.pop(d, true),
            child: Text('Delete', style: TextStyle(color: _pal.emergency)),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    WaypointService.instance.remove(w.id);
    setState(() {});
    _snack('${w.name} deleted');
  }

  /// Long press → confirm dialog with a name (the dialog is the anti-misclick step).
  Future<void> _onLongPress(LatLng at) async {
    HapticFeedback.selectionClick();
    final name = await showDialog<String>(
      context: context,
      builder: (_) => _AddWaypointDialog(
        pal: _pal,
        coords: '${formatLatF(at.latitude, widget.coordFormat)}  ${formatLonF(at.longitude, widget.coordFormat)}',
      ),
    );
    if (name == null || !mounted) return;
    final w = WaypointService.instance.addManual(name, at.latitude, at.longitude);
    setState(() {});
    _snack('Waypoint "${w.name}" added');
  }

  // ── Search ─────────────────────────────────────────────────────────────────

  void _openSearch() {
    setState(() {
      _searchOpen = true;
      _results = null;
      _searchMark = null;
      _searchArea = null;
    });
    // The last query stays, selected, so typing replaces it.
    _searchText.selection = TextSelection(baseOffset: 0, extentOffset: _searchText.text.length);
    // Explicit focus (keyboard up): the map's own keyboard focus would win
    // over the field's autofocus.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _searchOpen) _searchFocus.requestFocus();
    });
  }

  void _closeSearch() {
    _searchGen++;
    _searchFocus.unfocus();
    setState(() {
      _searchOpen = false;
      _searching = false;
      _results = null;
    });
  }

  /// Runs on the keyboard's Search action only (never per keystroke), over the
  /// categories shown and loaded — the same inputs as the web planner: the
  /// unfiltered tables (the Show / rating chips do not hide results), the
  /// user's notes, restricted playgrounds only with the "Private" chip on.
  /// Both the first-time key build and the scan run in ~8 ms slices
  /// ([poiSearchSliced]), so frames keep coming while e.g. the playground
  /// table is indexed and scanned.
  Future<void> _runSearch(String query) async {
    final q = query.trim();
    if (q.isEmpty) return;
    final gen = ++_searchGen;
    final tables = <PoiCategory, RefTable>{};
    final cities = <PoiCategory, List<City>>{};
    for (final c in PoiCategory.values) {
      final s = _selected.contains(c) ? _sources[c] : null;
      switch (s) {
        case RefPoiSource():
          tables[c] = s.table;
        case RefSubsetPoiSource():
          tables[c] = s.table;
        case CityPoiSource():
          cities[c] = s.cities;
        case FilteredPoiSource() || null:
          break;
      }
    }
    setState(() {
      _searching = true;
      _results = null;
    });
    final sw = Stopwatch()..start();
    final act = ActivationService.instance;
    final r = await poiSearchSliced(q,
        tables: tables,
        cities: cities,
        notes: act.user,
        showRestricted: act.showRestricted,
        cancelled: () => !mounted || gen != _searchGen);
    if (!mounted || gen != _searchGen) return;
    debugPrint('[map] search "$q": ${r.length} results in ${sw.elapsedMilliseconds}ms');
    if (r.length == 1) {
      _pickResult(r.first); // same as the planner: a single hit opens at once
      return;
    }
    setState(() {
      _searching = false;
      _results = r;
    });
  }

  /// Closes the search, moves the map to [r] (the planner's fly-to zoom; a
  /// locator's zoom follows its precision) and opens the POI's sheet, or for
  /// coordinates / locators drops a marker and offers Navigate / Add waypoint.
  void _pickResult(SearchResult r) {
    _closeSearch();
    final at = LatLng(r.lat, r.lon);
    final area = r.hit == null ? r.area : null;
    final drawn = area != null && !area.isPointLike();
    setState(() {
      _follow = false;
      _searchMark = r.hit == null && !drawn ? at : null;
      _searchArea = drawn ? area : null;
    });
    if (drawn) {
      // The whole area the notation covers, above the details sheet.
      _showBounds(searchAreaBounds(area), bottom: 48 + MediaQuery.sizeOf(context).height * 0.5);
    } else {
      try {
        _controller.move(at, r.zoom);
      } catch (_) {}
    }
    final h = r.hit;
    if (h == null) {
      _onSearchPoint(r);
      return;
    }
    // The search's hit measures from itself; the sheet shows distance from us.
    final p = _pos;
    _onTapPoi(p == null
        ? h
        : h.isRef
            ? PoiHit.ref(h.category, h.ref!, p.latitude, p.longitude)
            : PoiHit.city(h.category, h.city!, p.latitude, p.longitude));
  }

  Future<void> _onSearchPoint(SearchResult r) async {
    final p = _pos;
    final action = await showModalBottomSheet<String>(
      context: context,
      backgroundColor: _pal.sheetBg,
      shape: const RoundedRectangleBorder(borderRadius: BorderRadius.vertical(top: Radius.circular(12))),
      builder: (sheetCtx) => SafeArea(
        child: SingleChildScrollView(
          padding: const EdgeInsets.fromLTRB(20, 16, 20, 16),
          child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(r.title,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: 20, fontWeight: FontWeight.w700, color: _pal.textPrimary)),
            const SizedBox(height: 4),
            Text(r.subtitle, style: TextStyle(fontSize: 14, color: _pal.textSecondary)),
            if (p != null)
              Text(
                  '${bearing(p.latitude, p.longitude, r.lat, r.lon).round()}°  ·  '
                  '${formatDistanceUnit(haversineKm(p.latitude, p.longitude, r.lat, r.lon), widget.speedUnit)}',
                  style: TextStyle(fontSize: 14, color: _pal.textDim)),
            const SizedBox(height: 12),
            Wrap(alignment: WrapAlignment.end, spacing: 8, runSpacing: 4, children: [
              TextButton(
                onPressed: () => Navigator.pop(sheetCtx),
                child: Text('Close', style: TextStyle(color: _pal.textDim)),
              ),
              OutlinedButton.icon(
                key: const ValueKey('mapSearchAddWaypoint'),
                style: OutlinedButton.styleFrom(side: BorderSide(color: _pal.border)),
                onPressed: () => Navigator.pop(sheetCtx, 'add'),
                icon: Icon(Icons.add_location_alt_outlined, color: _pal.textSecondary),
                label: Text('Add waypoint', style: TextStyle(color: _pal.textSecondary)),
              ),
              FilledButton.icon(
                key: const ValueKey('mapSearchNavigate'),
                style: _actionStyle,
                onPressed: () => Navigator.pop(sheetCtx, 'go'),
                icon: const Icon(Icons.navigation_outlined),
                label: const Text('Navigate here'),
              ),
            ]),
            const SizedBox(height: 4),
            // Every notation, a tap copies (the area: what the text covers).
            PositionFormats(lat: r.lat, lon: r.lon, area: r.area, dayMode: widget.dayMode),
          ]),
        ),
      ),
    );
    if (!mounted) return;
    if (action == 'go') {
      _navigate(r.title, r.lat, r.lon);
    } else if (action == 'add') {
      await _onLongPress(LatLng(r.lat, r.lon)); // the same name dialog (confirm step)
    }
  }

  Widget _searchField() => TextField(
        key: const ValueKey('mapSearchField'),
        controller: _searchText,
        focusNode: _searchFocus,
        autofocus: true,
        textInputAction: TextInputAction.search,
        style: TextStyle(color: _pal.textPrimary, fontSize: 16),
        cursorColor: _pal.textPrimary,
        decoration: InputDecoration(
          isDense: true,
          border: InputBorder.none,
          hintText: 'Reference, name, note, lat lon, locator',
          hintStyle: TextStyle(color: _pal.textDim, fontSize: 15),
        ),
        onSubmitted: _runSearch,
      );

  // ── UI ─────────────────────────────────────────────────────────────────────

  /// The selected POI's zone, unless it is pinned and drawn already (a zone
  /// is never drawn twice).
  ActivationZoneShape? _drawnSelection(ZoneState z) {
    final h = z.hit;
    if (h == null || !h.isRef || !_pins.visible) return z.shape;
    final key = PinnedZoneRef.keyOfHit(h);
    return _pins.isPinnedKey(key) && _pins.stateOf(key).shape != null ? null : z.shape;
  }

  /// "Show: …" activation filter, the rating filter (All / Default /
  /// Favourites) and, with
  /// playgrounds available, the "Private" playgrounds toggle (persisted;
  /// shared with the Nearby list).
  Widget _activationMenu() => ValueListenableBuilder<int>(
        valueListenable: ActivationService.instance.revision,
        builder: (context, rev, child) => Row(mainAxisSize: MainAxisSize.min, children: [
          ActivationFilterChip(dayMode: widget.dayMode),
          RatingFilterChip(dayMode: widget.dayMode),
          if (_available.contains(PoiCategory.playground)) RestrictedPlaygroundsChip(dayMode: widget.dayMode),
        ]),
      );

  /// Tap on the attribution line: the licence page of OSM-based tiles or
  /// OSM-derived POIs (playgrounds) shown.
  VoidCallback? _attributionTap() {
    final url = attributionLinkFor(mapAttributionText(_tiles.attribution,
        osmPoi: _selected.any((c) => c.isOsmDerived && _sources[c] != null) ||
            _zone.value.shape?.source == ZoneSource.park ||
            (_pins.visible && _pins.shapes.any((z) => z.source == ZoneSource.park))));
    if (url == null) return null;
    return () => (widget.openLink ?? _openExternal)(url);
  }

  static Future<bool> _openExternal(Uri url) =>
      launcher.launchUrl(url, mode: launcher.LaunchMode.externalApplication);

  /// Chip row. The right edge fades out, so chips cut off at 360 dp read as
  /// "more this way" (the filters after the categories start off-screen);
  /// the end padding lets the last chip scroll fully clear of the fade.
  Widget _filters() => SizedBox(
        height: 44,
        child: RepaintBoundary(
        child: ShaderMask(
          key: const ValueKey('mapChipsFade'),
          blendMode: BlendMode.dstIn,
          // Only the alpha of the gradient matters (dstIn): no colour is drawn.
          shaderCallback: (r) => LinearGradient(
            colors: const [Colors.black, Colors.black, Colors.transparent],
            stops: [0, r.width <= 0 ? 1 : (1 - 32 / r.width).clamp(0.0, 1.0), 1],
          ).createShader(r),
          child: ListView(
          scrollDirection: Axis.horizontal,
          padding: const EdgeInsets.fromLTRB(12, 0, 40, 0),
          // Categories first (what the map shows), the filters after them —
          // at 360 dp the filter chips would otherwise push the categories off
          // screen (U2-2).
          children: [
            for (final c in _available)
              Padding(
                padding: const EdgeInsets.only(right: 6),
                child: FilterChip(
                  label: Text(c.tag,
                      style: TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w700,
                          color: _selected.contains(c) ? Colors.black : _pal.poi(c))),
                  selected: _selected.contains(c),
                  onSelected: (v) => _toggle(c, v),
                  showCheckmark: false,
                  selectedColor: _pal.poi(c),
                  backgroundColor: _pal.tileBg,
                  side: BorderSide(color: _pal.poi(c).withValues(alpha: 0.7)),
                ),
              ),
            _activationMenu(),
          ],
        ),
        ),
        ),
      );

  Widget _mapButton({Key? key, required String tooltip, required IconData icon, required Color color,
          required VoidCallback onPressed}) =>
      Padding(
        key: key,
        padding: const EdgeInsets.only(top: 10),
        child: Material(
          color: _pal.sheetBg.withValues(alpha: 0.9),
          shape: CircleBorder(side: BorderSide(color: _pal.border)),
          child: IconButton(
            tooltip: tooltip,
            iconSize: 26,
            padding: const EdgeInsets.all(12),
            icon: Icon(icon, color: color),
            onPressed: onPressed,
          ),
        ),
      );

  @override
  Widget build(BuildContext context) {
    final loading = _loading.any(_selected.contains);
    final pos = _pos;
    return PopScope(
      // Back closes the search first, then leaves the map.
      canPop: !_searchOpen,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop && _searchOpen) _closeSearch();
      },
      child: Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(
        backgroundColor: Colors.black,
        iconTheme: IconThemeData(color: _pal.textDim),
        title: _searchOpen
            ? _searchField()
            : Text('Map', style: TextStyle(fontSize: 18, fontWeight: FontWeight.w600, color: _pal.textDim)),
        actions: _searchOpen
            ? [
                IconButton(
                  key: const ValueKey('mapSearchClose'),
                  tooltip: 'Close search',
                  icon: Icon(Icons.close, color: _pal.textDim),
                  onPressed: _closeSearch,
                ),
              ]
            : [
                IconButton(
                  key: const ValueKey('mapSearchButton'),
                  tooltip: 'Search',
                  icon: Icon(Icons.search, color: _pal.textDim),
                  onPressed: _openSearch,
                ),
                IconButton(
                  key: const ValueKey('mapBandplanButton'),
                  tooltip: 'Bandplan',
                  icon: Icon(Icons.settings_input_antenna, color: _pal.textDim),
                  onPressed: _openBandplan,
                ),
                _sourceMenu(),
              ],
      ),
      body: Column(children: [
        if (_available.isNotEmpty) _filters(),
        SizedBox(
          height: 2,
          child: loading
              ? LinearProgressIndicator(color: _pal.textDim, backgroundColor: Colors.black)
              : null,
        ),
        Expanded(
          child: Stack(children: [
            ValueListenableBuilder<int>(
              valueListenable: ActivationService.instance.revision,
              builder: (context, rev, _) => ValueListenableBuilder<ZoneState>(
                valueListenable: _zone,
                builder: (context, zone, _) => QthMap(
                dayMode: widget.dayMode,
                controller: _controller,
                initialCenter: _initialCenter,
                initialZoom: _initialZoom,
                tiles: _tiles,
                basemapStore: widget.basemapStore,
                poiSources: _visibleSources,
                nav: _nav(),
                onTapPoi: _onTapPoi,
                onTapWaypoint: _onTapWaypoint,
                onLongPress: _onLongPress,
                onPositionChanged: _onCamera,
                onAttributionTap: _attributionTap(),
                activation: PoiActivation(
                  log: ActivationService.instance.log,
                  filter: ActivationService.instance.filter,
                  user: ActivationService.instance.user,
                  ratingFilter: ActivationService.instance.ratingFilter,
                  revision: rev,
                  logRevision: ActivationService.instance.logRevision,
                  favouritesRevision: ActivationService.instance.favouritesRevision,
                ),
                zone: _drawnSelection(zone),
                pinnedZones: _pins.visible ? _pins.shapes : const [],
                commonArea: _pins.visible ? _pins.common.polygons : const [],
                pinnedPoints: _pinnedPoints,
                children: [
                  if (_searchArea != null) SearchAreaLayer(area: _searchArea!, dayMode: widget.dayMode),
                  if (_searchMark != null)
                    MarkerLayer(markers: [
                      Marker(
                        point: _searchMark!,
                        width: 40,
                        height: 40,
                        alignment: Alignment.topCenter, // the pin's tip on the point
                        child: Icon(Icons.place, key: const ValueKey('mapSearchMarker'), size: 40, color: _pal.nav),
                      ),
                    ]),
                ],
              ),
              ),
            ),
            if (!_pins.isEmpty)
              Positioned(
                top: 8,
                left: 8 + MediaQuery.paddingOf(context).left,
                right: 8 + MediaQuery.paddingOf(context).right,
                child: Align(
                  alignment: Alignment.topLeft,
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 520),
                    child: ZonesBar(
                      pins: _pins,
                      dayMode: widget.dayMode,
                      unit: widget.speedUnit,
                      distanceM: _commonDistanceM(),
                      onOpen: _openPinnedZones,
                      onCentre: () {
                        final b = pinnedFocusBounds(_pins);
                        if (b != null) _showBounds(b);
                      },
                    ),
                  ),
                ),
              ),
            // Edge-to-edge: stay clear of the system navigation bar (bottom in
            // portrait, side in landscape) and above the attribution, which
            // must stay fully readable (licence) — it wraps to several lines
            // on a narrow phone or at a large text scale.
            Positioned.fill(
              child: LayoutBuilder(
                builder: (context, box) => Align(
                  alignment: Alignment.bottomRight,
                  child: Padding(
                    padding: EdgeInsets.only(
                      right: 12 + MediaQuery.paddingOf(context).right,
                      bottom: mapButtonsBottomGap(context, box.maxWidth, _tiles.attribution) +
                          MediaQuery.paddingOf(context).bottom,
                    ),
                    child: Column(mainAxisSize: MainAxisSize.min, children: [
                      // Filled + position colour while following; outline when not.
                      _mapButton(
                        key: const ValueKey('mapFollow'),
                        tooltip: _follow ? 'Following my position' : 'Re-centre and follow my position',
                        icon: _follow ? Icons.my_location : Icons.location_searching,
                        color: _follow ? _pal.mapPosition : _pal.textSecondary,
                        onPressed: _recentreAndFollow,
                      ),
                    ]),
                  ),
                ),
              ),
            ),
            if (_searchOpen && (_searching || _results != null))
              Positioned.fill(
                child: LayoutBuilder(
                  builder: (context, box) => Align(
                    alignment: Alignment.topCenter,
                    child: ConstrainedBox(
                      constraints: BoxConstraints(maxHeight: box.maxHeight * 0.75),
                      child: MapSearchPanel(
                        dayMode: widget.dayMode,
                        results: _results,
                        searching: _searching,
                        from: pos == null ? null : (lat: pos.latitude, lon: pos.longitude),
                        unit: widget.speedUnit,
                        onPick: _pickResult,
                      ),
                    ),
                  ),
                ),
              ),
          ]),
        ),
      ]),
      ),
    );
  }
}

/// Gap between the map's bottom (above the system bar) and the map buttons:
/// the height of the attribution box ([MapAttribution]: 10 pt text, 1 px
/// padding, wrapped at the map's [mapWidth] less its 4 px side padding) plus a
/// margin, at least 28. Measured for the longest text the map may show (with
/// the OSM POI credit), so the buttons never cover a line of it.
double mapButtonsBottomGap(BuildContext context, double mapWidth, String tilesAttribution) {
  final text = mapAttributionText(tilesAttribution, osmPoi: true);
  if (text.isEmpty || mapWidth <= 8) return 28;
  final tp = TextPainter(
    text: TextSpan(text: text, style: DefaultTextStyle.of(context).style.merge(const TextStyle(fontSize: 10))),
    textDirection: TextDirection.ltr,
    textScaler: MediaQuery.textScalerOf(context),
  )..layout(maxWidth: mapWidth - 8);
  final h = tp.height + 2;
  tp.dispose();
  return math.max(28, h + 8);
}

/// "Add waypoint here?" — pops the (possibly empty) name, or null on Cancel.
/// Owns its text controller so it outlives the dialog's exit animation.
class _AddWaypointDialog extends StatefulWidget {
  final Palette pal;
  final String coords;
  const _AddWaypointDialog({required this.pal, required this.coords});

  @override
  State<_AddWaypointDialog> createState() => _AddWaypointDialogState();
}

class _AddWaypointDialogState extends State<_AddWaypointDialog> {
  final _ctrl = TextEditingController();

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final pal = widget.pal;
    return AlertDialog(
      backgroundColor: pal.sheetBg,
      scrollable: true, // landscape + keyboard leaves little height
      title: Text('Add waypoint here?', style: TextStyle(color: pal.textPrimary)),
      content: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
        Text(widget.coords, style: TextStyle(color: pal.textSecondary, fontSize: 13)),
        const SizedBox(height: 8),
        TextField(
          controller: _ctrl,
          autofocus: true,
          style: TextStyle(color: pal.textPrimary),
          cursorColor: pal.textPrimary,
          decoration: InputDecoration(
            labelText: 'Name (optional)',
            labelStyle: TextStyle(color: pal.textDim),
            enabledBorder: UnderlineInputBorder(borderSide: BorderSide(color: pal.border)),
            focusedBorder: UnderlineInputBorder(borderSide: BorderSide(color: pal.focus)),
          ),
          onSubmitted: (v) => Navigator.pop(context, v),
        ),
      ]),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context),
            child: Text('Cancel', style: TextStyle(color: pal.textDim))),
        TextButton(onPressed: () => Navigator.pop(context, _ctrl.text),
            child: Text('Add', style: TextStyle(color: pal.textPrimary))),
      ],
    );
  }
}
