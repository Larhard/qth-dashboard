/// The shared map widget used by the phone app (offline: bundled vector
/// basemap + optional imported MBTiles) and the web planner (online tiles).
///
/// Web-safe by construction: everything under `lib/map/` imports only
/// Flutter, flutter_map, latlong2 and pure-Dart app layers (models, refdata,
/// config, theme). No dart:io, platform channels, sensors or services.
/// Callers inject data: tiles ([MapTiles]), POIs ([PoiSource]) and nav state
/// ([NavOverlay]); the map never subscribes to GPS itself.
///
/// Battery: no timers; the only animation is the fling glide after a drag
/// (a ticker that runs only while the map is gliding, ~1–2 s). Tiles appear
/// without fade. Layers rebuild only on camera change (gesture / controller
/// move) or new data.
///
/// Fling: flutter_map 8's own fling is an overdamped spring towards a target
/// a FIXED distance away (the screen's shorter side) whatever the release
/// speed, covering ~2/3 of it in 0.3 s — a fast flick lurched a constant
/// amount and stopped. It is switched off; [_QthMapState] tracks the release
/// velocity of a one-finger drag itself and glides with
/// [ClampingScrollSimulation] (Android's scroller physics: the distance grows
/// with the release speed, smooth deceleration). The glide stops on the next
/// touch, on any other camera move (re-centre, search, zoom buttons, wheel)
/// and when the map goes away.
///
/// Online tiles: one [TileProvider] (one HTTP client) per online source for
/// the life of the map ([onlineTileProvider]); tiles go through the
/// persistent LRU tile cache (`tile_cache/`, docs/tile-cache.md: SQLite on the
/// phone, IndexedDB in the web planner). Every map event hands the camera to
/// the provider's preload ([CachedTileProvider.viewChanged]: it plans the
/// area around the view once the camera has settled), and the map's
/// [TickerMode] tells it whether the map is shown (no preloading while
/// another screen covers it).
library;

import 'dart:math' as math;

import 'package:flutter/gestures.dart' show VelocityTracker;
import 'package:flutter/scheduler.dart' show Ticker;
import 'package:flutter/widgets.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:latlong2/latlong.dart' show LatLng;

import '../config/tuning.dart';
import '../models/poi_category.dart';
import '../models/poi_hit.dart';
import '../models/waypoint.dart';
import '../theme/palette.dart';
import 'activation_zone.dart';
import 'basemap_layer.dart';
import 'in_zone_layer.dart';
import 'map_projection.dart';
import 'map_tiles.dart';
import 'nav_layers.dart';
import 'poi_activation.dart';
import 'poi_layer.dart';
import 'poi_source.dart';
import 'tile_cache/cached_tile_provider.dart';
import 'tile_cache/platform_tile_cache.dart';

/// A tapped POI cluster.
class PoiClusterTap {
  final PoiCategory category;
  final int count;

  /// Centroid of the cluster's points.
  final LatLng center;
  const PoiClusterTap(this.category, this.count, this.center);
}

class QthMap extends StatefulWidget {
  /// Day (semantic colours) or night (strict pure red, tiles recoloured).
  final bool dayMode;

  /// Optional external controller (move/zoom, read `controller.camera`). If
  /// null the map owns one.
  final MapController? controller;

  final LatLng initialCenter;
  final double initialZoom;

  /// Raster tiles under the overlays. [ProviderTiles.provider] is disposed by
  /// flutter_map when this map (or its tile source) goes away — build a new
  /// provider per map screen.
  final MapTiles tiles;

  /// Draw the bundled vector basemap (under any tiles — it shows where an
  /// imported MBTiles file has no coverage).
  final bool showBasemap;

  /// Basemap loader; defaults to [BasemapStore.instance] (bundled assets).
  final BasemapStore? basemapStore;

  /// Clustered POI categories, drawn in this order (later on top).
  final List<PoiSource> poiSources;

  /// Activated POIs (dates + filter): hidden ones are left out of clusters
  /// and counts, shown ones are drawn as rings. Null = nothing activated.
  final PoiActivation? activation;

  /// POI cluster grid cell (screen px). Phone: [MapTuning.clusterCellPx]; the
  /// desktop planner uses a coarser grid (bigger screen, mouse pointer).
  final double clusterCellPx;

  /// Position, heading, waypoints, active target, MOB, anchor circle.
  final NavOverlay nav;

  /// Estimated activation zone of the selected POI (above the tiles, under
  /// the POI markers); null = none.
  final ActivationZoneShape? zone;

  /// Pinned zones (drawn like [zone]) and their common area (stronger, on
  /// top). Keep the same list instances while nothing changes — the layer
  /// rebuilds its polygons on a new instance.
  final List<ActivationZoneShape> pinnedZones;
  final List<ZonePolygon> commonArea;

  /// Positions of pinned POIs: a ring around their markers.
  final List<LatLng> pinnedPoints;

  /// A single POI was tapped. Distance / bearing are from [NavOverlay.position]
  /// (or from the POI itself — 0 km — when there is no position).
  final ValueChanged<PoiHit>? onTapPoi;

  /// A waypoint marker (including MOB / target) was tapped.
  final ValueChanged<Waypoint>? onTapWaypoint;

  /// Long press anywhere (e.g. "add waypoint here").
  final ValueChanged<LatLng>? onLongPress;

  /// A cluster bubble was tapped. Default (null): zoom in
  /// [MapTuning.clusterTapZoomIn] levels centred on it.
  final ValueChanged<PoiClusterTap>? onTapCluster;

  /// Camera moved; `hasGesture` is true when the user dragged / pinched (use it
  /// to switch off follow-me).
  final void Function(MapCamera camera, bool hasGesture)? onPositionChanged;

  /// Extra widgets on top of the map (buttons, scale…), inside the FlutterMap
  /// so they can use `MapCamera.of(context)`.
  final List<Widget> children;

  /// The attribution line was tapped (e.g. open the OSM copyright page or the
  /// licences screen). Null: the line is not tappable.
  final VoidCallback? onAttributionTap;

  /// flutter_map's own keyboard handling (default: its arrow-key panning).
  /// The web planner passes [KeyboardOptions.disabled]-like options: its own
  /// shortcuts move the camera (no double moves).
  final KeyboardOptions keyboardOptions;

  const QthMap({
    super.key,
    required this.dayMode,
    this.controller,
    this.initialCenter = const LatLng(50, 15),
    this.initialZoom = 4,
    this.tiles = const NoTiles(),
    this.showBasemap = true,
    this.basemapStore,
    this.poiSources = const [],
    this.activation,
    this.clusterCellPx = MapTuning.clusterCellPx,
    this.nav = const NavOverlay(),
    this.zone,
    this.pinnedZones = const [],
    this.commonArea = const [],
    this.pinnedPoints = const [],
    this.onTapPoi,
    this.onTapWaypoint,
    this.onLongPress,
    this.onTapCluster,
    this.onPositionChanged,
    this.children = const [],
    this.onAttributionTap,
    this.keyboardOptions = const KeyboardOptions(),
  });

  @override
  State<QthMap> createState() => _QthMapState();
}

class _QthMapState extends State<QthMap> with SingleTickerProviderStateMixin {
  MapController? _own;
  final _poiHolder = PoiSceneHolder();
  GlobalKey _tileKey = GlobalKey();

  /// Provider of the current online source; owned by the [TileLayer] under
  /// [_tileKey] (flutter_map disposes it with that layer), so a new one is
  /// made exactly when the key changes.
  TileProvider? _online;

  MapController get _controller => widget.controller ?? (_own ??= MapController());

  @override
  void didUpdateWidget(QthMap old) {
    super.didUpdateWidget(old);
    if (!_sameTiles(old.tiles, widget.tiles)) {
      // The old TileLayer goes away with its key and disposes its provider.
      _tileKey = GlobalKey();
      _online = null;
    }
    if (widget.controller != null && _own != null) {
      _own!.dispose();
      _own = null;
    }
  }

  @override
  void dispose() {
    _flingTicker?.dispose();
    _own?.dispose();
    super.dispose();
  }

  // ── Fling (see the library comment) ───────────────────────────────────────

  static const _flingId = 'qthFling';
  final Set<int> _pointers = {};
  VelocityTracker? _tracker;
  int? _trackedPointer;
  bool _multiTouch = false;
  bool _dragged = false;
  Ticker? _flingTicker;
  Simulation? _flingSim;
  Offset _flingDir = Offset.zero;
  Offset _flingStart = Offset.zero;
  double _flingZoom = 0;

  void _onPointerDown(PointerDownEvent e) {
    _stopFling();
    if (_pointers.isEmpty) {
      _multiTouch = false;
      _dragged = false;
      _trackedPointer = e.pointer;
      _tracker = VelocityTracker.withKind(e.kind)..addPosition(e.timeStamp, e.position);
    } else {
      _multiTouch = true;
    }
    _pointers.add(e.pointer);
  }

  void _onPointerMove(PointerMoveEvent e) {
    if (e.pointer == _trackedPointer) _tracker?.addPosition(e.timeStamp, e.position);
  }

  void _onPointerUp(PointerUpEvent e) {
    _pointers.remove(e.pointer);
    if (_pointers.isNotEmpty || e.pointer != _trackedPointer) return;
    final tracker = _tracker;
    _tracker = null;
    _trackedPointer = null;
    if (tracker == null || _multiTouch || !_dragged) return;
    tracker.addPosition(e.timeStamp, e.position);
    final v = tracker.getVelocity().pixelsPerSecond;
    final speed = v.distance;
    if (speed < MapTuning.flingMinVelocity) return;
    _startFling(v / speed, math.min(speed, MapTuning.flingMaxVelocity));
  }

  void _onPointerCancel(PointerCancelEvent e) {
    _pointers.remove(e.pointer);
    if (_pointers.isEmpty) {
      _tracker = null;
      _trackedPointer = null;
    }
  }

  /// The provider whose preload has been given a camera.
  CachedTileProvider? _preloadFed;

  void _preloadView(MapCamera camera) {
    final o = _online;
    if (o is CachedTileProvider) o.viewChanged(camera);
  }

  void _onMapEvent(MapEvent e) {
    _preloadView(e.camera);
    switch (e) {
      case MapEventMove(source: MapEventSource.onDrag):
        _dragged = true;
      case MapEventMove(source: MapEventSource.onMultiFinger):
        _multiTouch = true;
      case MapEventMove(source: MapEventSource.mapController, id: _flingId):
        break; // our own glide step
      case MapEventWithMove() || MapEventRotate():
        _stopFling(); // anything else moved the camera
      default:
        break;
    }
  }

  void _startFling(Offset dir, double speed) {
    final MapCamera cam;
    try {
      cam = _controller.camera;
    } catch (_) {
      return;
    }
    _flingDir = dir;
    _flingZoom = cam.zoom;
    _flingStart = cam.projectAtZoom(cam.center, cam.zoom);
    _flingSim = ClampingScrollSimulation(position: 0, velocity: speed, friction: MapTuning.flingFriction);
    final t = _flingTicker ??= createTicker(_onFlingTick);
    t.stop();
    t.start();
  }

  void _onFlingTick(Duration elapsed) {
    final sim = _flingSim;
    if (sim == null || !mounted) return _stopFling();
    final s = elapsed.inMicroseconds / Duration.microsecondsPerSecond;
    final done = sim.isDone(s);
    // The content follows the finger: the centre moves the other way.
    var p = _flingStart - _flingDir * sim.x(s);
    try {
      final cam = _controller.camera;
      final world = cam.crs.scale(_flingZoom);
      if (cam.crs.replicatesWorldLongitude && world > 0) {
        p = Offset(p.dx % world, p.dy);
      }
      _controller.move(cam.unprojectAtZoom(p, _flingZoom), _flingZoom, id: _flingId);
    } catch (_) {
      return _stopFling();
    }
    if (done) _stopFling();
  }

  void _stopFling() {
    _flingSim = null;
    if (_flingTicker?.isActive ?? false) _flingTicker!.stop();
  }

  /// The fling glide is running (tests).
  @visibleForTesting
  bool get isFlinging => _flingTicker?.isActive ?? false;

  static bool _sameTiles(MapTiles a, MapTiles b) => switch ((a, b)) {
        (NoTiles(), NoTiles()) => true,
        (OnlineTiles(), OnlineTiles()) => (a as OnlineTiles).sameSource(b as OnlineTiles),
        (ProviderTiles(provider: final pa), ProviderTiles(provider: final pb)) => identical(pa, pb),
        _ => false,
      };

  Widget? _tileLayer() {
    final t = widget.tiles;
    final TileLayer? layer = switch (t) {
      NoTiles() => null,
      OnlineTiles() => TileLayer(
          key: _tileKey,
          urlTemplate: t.urlTemplate,
          tileProvider: _online ??= onlineTileProvider(),
          userAgentPackageName: t.userAgentPackageName,
          maxNativeZoom: t.maxNativeZoom,
          tileBounds: _latLngBounds(t.bounds),
          tileDisplay: const TileDisplay.instantaneous(),
        ),
      ProviderTiles() => TileLayer(
          key: _tileKey,
          tileProvider: t.provider,
          maxNativeZoom: t.maxNativeZoom,
          minNativeZoom: t.minNativeZoom,
          tileBounds: _latLngBounds(t.bounds),
          tileDisplay: const TileDisplay.instantaneous(),
        ),
    };
    if (layer == null) return null;
    // GlobalKey: toggling night re-parents the same TileLayer state instead of
    // disposing it (which would dispose the provider).
    return widget.dayMode ? layer : ColorFiltered(colorFilter: nightTileFilter(photo: t.photo), child: layer);
  }

  static LatLngBounds? _latLngBounds(MapBounds? b) =>
      b == null ? null : LatLngBounds(LatLng(b.south, b.west), LatLng(b.north, b.east));

  void _onTap(TapPosition _, LatLng point) {
    final camera = _controller.camera;
    final ww = camera.getWorldWidthAtZoom();
    final ux = unitX(point.longitude), uy = unitY(point.latitude);

    final wps = widget.nav.allWaypoints;
    if (widget.onTapWaypoint != null) {
      final i = hitWaypointIndex(wps, ux, uy, ww);
      if (i != null) {
        widget.onTapWaypoint!(wps[i]);
        return;
      }
    }
    final hit = _poiHolder.scene?.hitTest(ux, uy, ww);
    if (hit == null) return;
    if (hit.isCluster) {
      final tap = PoiClusterTap(hit.source.category, hit.count, LatLng(hit.lat, hit.lon));
      if (widget.onTapCluster != null) {
        widget.onTapCluster!(tap);
      } else {
        _controller.move(tap.center,
            math.min(camera.zoom + MapTuning.clusterTapZoomIn, MapTuning.maxZoom));
      }
      return;
    }
    final from = widget.nav.position;
    final src = hit.source;
    widget.onTapPoi?.call(
        src.hit(hit.index, from?.latitude ?? src.lats[hit.index], from?.longitude ?? src.lons[hit.index]));
  }

  @override
  Widget build(BuildContext context) {
    final p = Palette.of(widget.dayMode);
    final tiles = _tileLayer();
    final online = _online;
    if (online is CachedTileProvider) {
      online.setActive(TickerMode.valuesOf(context).enabled);
      if (!identical(online, _preloadFed)) {
        _preloadFed = online;
        try {
          online.viewChanged(_controller.camera); // a new source on a shown map
        } catch (_) {
          // The map is not built yet: onMapReady gives the first camera.
        }
      }
    }
    final attribution = mapAttributionText(widget.tiles.attribution,
        osmPoi: widget.poiSources.any((s) => s.category.isOsmDerived) ||
            widget.zone?.source == ZoneSource.park ||
            widget.pinnedZones.any((z) => z.source == ZoneSource.park));
    // No categories shown → no stale scene may answer taps.
    if (widget.poiSources.isEmpty) _poiHolder.scene = null;
    final map = FlutterMap(
      mapController: _controller,
      options: MapOptions(
        initialCenter: widget.initialCenter,
        initialZoom: widget.initialZoom,
        minZoom: MapTuning.minZoom,
        maxZoom: MapTuning.maxZoom,
        backgroundColor: p.mapWater,
        // flutter_map draws a grey placeholder grid by default — not pure red.
        backgroundGridOptions: null,
        interactionOptions: InteractionOptions(
          // flutter_map's fling is replaced by our own glide (see above).
          flags: InteractiveFlag.all & ~InteractiveFlag.rotate & ~InteractiveFlag.flingAnimation,
          keyboardOptions: widget.keyboardOptions,
        ),
        onMapEvent: _onMapEvent,
        onMapReady: () => _preloadView(_controller.camera),
        onTap: _onTap,
        onLongPress: widget.onLongPress == null ? null : (_, point) => widget.onLongPress!(point),
        onPositionChanged: widget.onPositionChanged,
      ),
      children: [
        if (widget.showBasemap) BasemapVectorLayer(dayMode: widget.dayMode, store: widget.basemapStore),
        if (tiles != null) tiles,
        if (widget.pinnedZones.isNotEmpty) PinnedZonesLayer(shapes: widget.pinnedZones, dayMode: widget.dayMode),
        if (widget.zone != null) ActivationZoneLayer(shape: widget.zone!, dayMode: widget.dayMode),
        // The common area on top of every zone.
        if (widget.commonArea.isNotEmpty)
          PinnedZonesLayer(shapes: const [], common: widget.commonArea, dayMode: widget.dayMode),
        // The zone(s) the phone's last fix is in (S24; the planner never sets it).
        InZoneHighlightLayer(
            listenable: InZoneHighlight.notifier, drawnPinned: widget.pinnedZones, dayMode: widget.dayMode),
        if (widget.poiSources.isNotEmpty)
          PoiLayer(
              sources: widget.poiSources,
              dayMode: widget.dayMode,
              holder: _poiHolder,
              activation: widget.activation,
              clusterCellPx: widget.clusterCellPx,
              labelHalo: widget.tiles is! NoTiles),
        if (widget.pinnedPoints.isNotEmpty) PinnedMarkersLayer(points: widget.pinnedPoints, dayMode: widget.dayMode),
        NavLayer(nav: widget.nav, dayMode: widget.dayMode),
        ...widget.children,
        if (attribution.isNotEmpty)
          MapAttribution(text: attribution, dayMode: widget.dayMode, onTap: widget.onAttributionTap),
      ],
    );
    // A Listener takes no part in the gesture arena: it only watches the
    // pointers for the release velocity.
    return Listener(
      behavior: HitTestBehavior.translucent,
      onPointerDown: _onPointerDown,
      onPointerMove: _onPointerMove,
      onPointerUp: _onPointerUp,
      onPointerCancel: _onPointerCancel,
      child: map,
    );
  }
}

/// A tile provider for online sources, through the persistent LRU tile cache
/// ([CachedTileProvider] over `platformTileCache()`: the phone's SQLite cache
/// or the web planner's IndexedDB cache; stale tiles shown offline, missing
/// tiles drawn from cached ancestors / children — see docs/tile-cache.md).
/// Without a cache: flutter_map's [NetworkTileProvider], without its own
/// cache. Create one per source and keep it (QthMap does; the [TileLayer]
/// disposes it).
TileProvider onlineTileProvider() {
  final cache = platformTileCache();
  return cache == null
      ? NetworkTileProvider(cachingProvider: const DisabledMapCachingProvider())
      : CachedTileProvider(backend: cache);
}

/// Always-visible attribution line (bottom-right, above the system navigation
/// bar on edge-to-edge screens), Palette-coloured so night mode stays pure
/// red. Tappable when [onTap] is given (e.g. to open the licence page).
class MapAttribution extends StatelessWidget {
  final String text;
  final bool dayMode;
  final VoidCallback? onTap;
  const MapAttribution({super.key, required this.text, required this.dayMode, this.onTap});

  @override
  Widget build(BuildContext context) {
    final p = Palette.of(dayMode);
    final label = Container(
      color: p.mapAttributionBg.withValues(alpha: 0.75),
      padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 1),
      child: Text(text,
          style: TextStyle(
            color: p.mapAttributionText,
            fontSize: 10,
            decoration: onTap == null ? null : TextDecoration.underline,
            decorationColor: p.mapAttributionText,
          ),
          textDirection: TextDirection.ltr),
    );
    return Align(
      alignment: Alignment.bottomRight,
      child: Padding(
        padding: EdgeInsets.only(bottom: MediaQuery.maybePaddingOf(context)?.bottom ?? 0),
        child: onTap == null
            ? IgnorePointer(child: label)
            : Semantics(
                link: true,
                child: GestureDetector(behavior: HitTestBehavior.opaque, onTap: onTap, child: label),
              ),
      ),
    );
  }
}
