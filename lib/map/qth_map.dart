/// The shared map widget used by the phone app (offline: bundled vector
/// basemap + optional imported MBTiles) and the web planner (online tiles).
///
/// Web-safe by construction: everything under `lib/map/` imports only
/// Flutter, flutter_map, latlong2 and pure-Dart app layers (models, refdata,
/// config, theme). No dart:io, platform channels, sensors or services.
/// Callers inject data: tiles ([MapTiles]), POIs ([PoiSource]) and nav state
/// ([NavOverlay]); the map never subscribes to GPS itself.
///
/// Battery: no timers and no animations (tiles appear without fade). Layers
/// rebuild only on camera change (gesture / controller move) or new data.
library;

import 'dart:math' as math;

import 'package:flutter/widgets.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:latlong2/latlong.dart' show LatLng;

import '../config/tuning.dart';
import '../models/poi_category.dart';
import '../models/poi_hit.dart';
import '../models/waypoint.dart';
import '../theme/palette.dart';
import 'basemap_layer.dart';
import 'map_projection.dart';
import 'map_tiles.dart';
import 'nav_layers.dart';
import 'poi_activation.dart';
import 'poi_layer.dart';
import 'poi_source.dart';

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
    this.onTapPoi,
    this.onTapWaypoint,
    this.onLongPress,
    this.onTapCluster,
    this.onPositionChanged,
    this.children = const [],
  });

  @override
  State<QthMap> createState() => _QthMapState();
}

class _QthMapState extends State<QthMap> {
  MapController? _own;
  final _poiHolder = PoiSceneHolder();
  GlobalKey _tileKey = GlobalKey();

  MapController get _controller => widget.controller ?? (_own ??= MapController());

  @override
  void didUpdateWidget(QthMap old) {
    super.didUpdateWidget(old);
    if (!_sameTiles(old.tiles, widget.tiles)) _tileKey = GlobalKey();
    if (widget.controller != null && _own != null) {
      _own!.dispose();
      _own = null;
    }
  }

  @override
  void dispose() {
    _own?.dispose();
    super.dispose();
  }

  static bool _sameTiles(MapTiles a, MapTiles b) => switch ((a, b)) {
        (NoTiles(), NoTiles()) => true,
        (OnlineTiles(), OnlineTiles()) => a == b,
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
          userAgentPackageName: t.userAgentPackageName,
          maxNativeZoom: t.maxNativeZoom,
          tileDisplay: const TileDisplay.instantaneous(),
        ),
      ProviderTiles() => TileLayer(
          key: _tileKey,
          tileProvider: t.provider,
          maxNativeZoom: t.maxNativeZoom,
          minNativeZoom: t.minNativeZoom,
          tileDisplay: const TileDisplay.instantaneous(),
        ),
    };
    if (layer == null) return null;
    // GlobalKey: toggling night re-parents the same TileLayer state instead of
    // disposing it (which would dispose the injected provider).
    return widget.dayMode ? layer : ColorFiltered(colorFilter: nightTileFilter(), child: layer);
  }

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
    final attribution = widget.tiles.attribution;
    return FlutterMap(
      mapController: _controller,
      options: MapOptions(
        initialCenter: widget.initialCenter,
        initialZoom: widget.initialZoom,
        minZoom: MapTuning.minZoom,
        maxZoom: MapTuning.maxZoom,
        backgroundColor: p.mapWater,
        // flutter_map draws a grey placeholder grid by default — not pure red.
        backgroundGridOptions: null,
        interactionOptions: const InteractionOptions(
          flags: InteractiveFlag.all & ~InteractiveFlag.rotate,
        ),
        onTap: _onTap,
        onLongPress: widget.onLongPress == null ? null : (_, point) => widget.onLongPress!(point),
        onPositionChanged: widget.onPositionChanged,
      ),
      children: [
        if (widget.showBasemap) BasemapVectorLayer(dayMode: widget.dayMode, store: widget.basemapStore),
        if (tiles != null) tiles,
        if (widget.poiSources.isNotEmpty)
          PoiLayer(
              sources: widget.poiSources,
              dayMode: widget.dayMode,
              holder: _poiHolder,
              activation: widget.activation,
              clusterCellPx: widget.clusterCellPx),
        NavLayer(nav: widget.nav, dayMode: widget.dayMode),
        ...widget.children,
        if (attribution.isNotEmpty) MapAttribution(text: attribution, dayMode: widget.dayMode),
      ],
    );
  }
}

/// Always-visible attribution line (bottom-right), Palette-coloured so night
/// mode stays pure red.
class MapAttribution extends StatelessWidget {
  final String text;
  final bool dayMode;
  const MapAttribution({super.key, required this.text, required this.dayMode});

  @override
  Widget build(BuildContext context) {
    final p = Palette.of(dayMode);
    return Align(
      alignment: Alignment.bottomRight,
      child: IgnorePointer(
        child: Container(
          color: p.mapAttributionBg.withValues(alpha: 0.75),
          padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 1),
          child: Text(text,
              style: TextStyle(color: p.mapAttributionText, fontSize: 10),
              textDirection: TextDirection.ltr),
        ),
      ),
    );
  }
}
