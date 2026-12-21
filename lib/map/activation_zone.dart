/// The estimated activation zone of a selected program POI, drawn on the map
/// (phone map and web planner): which shape a program gets ([zonePlanFor]),
/// the shape itself ([ActivationZoneShape]) and its layer
/// ([ActivationZoneLayer], under the POI markers, above the tiles).
///
/// Web-safe like the rest of `lib/map/`: Flutter, flutter_map, latlong2 and
/// pure-Dart app layers only. Loading the shapes (bundled summit zones, the
/// online park boundary) is done by `services/activation_zone_service.dart`.
library;

import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/widgets.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:latlong2/latlong.dart' show LatLng;

import '../config/tuning.dart';
import '../models/poi_category.dart';
import '../refdata/activation_rules.dart';
import '../theme/palette.dart';
import 'zone_geometry.dart';

/// Where a zone shape comes from (also the label in the detail sheet).
enum ZoneSource {
  /// [ZoneKind.radius] measured from the reference point: exact.
  circle,

  /// [ZoneKind.vertical]: precomputed from the Copernicus 30 m elevation model.
  summit,

  /// [ZoneKind.insideArea]: the park boundary from OpenStreetMap (online).
  park,
}

/// What can be drawn for a reference: a circle of [radiusM], the bundled
/// summit zone of [programId], or the online park boundary (matched by the
/// OSM tag [osmRefKey] when the program has one, else by name).
class ZonePlan {
  final ZoneSource source;
  final double radiusM;
  final String programId;
  final String? osmRefKey;
  const ZonePlan._(this.source, {this.radiusM = 0, this.programId = '', this.osmRefKey});

  @override
  String toString() => 'ZonePlan($source, r=$radiusM, $programId, $osmRefKey)';
}

/// OSM keys carrying a program's reference code (taginfo, 2026-12: the
/// `communication:amateur_radio:*` keys are the only ones in use; values like
/// `US-0001`, `VKFF-0001`, sometimes `;`-separated).
const osmRefKeys = <PoiCategory, String>{
  PoiCategory.pota: 'communication:amateur_radio:pota',
  PoiCategory.wwff: 'communication:amateur_radio:wwff',
};

/// The zone to draw for [ref] of [c], or null when nothing can be drawn
/// honestly: islands, unknown rules, and radius zones not measured from the
/// reference point (LLOTA / ZLOTA lakes: "within N m of the water's edge" —
/// we do not have the shoreline, and a circle around the point would be wrong).
ZonePlan? zonePlanFor(PoiCategory c, String? ref) {
  if (!c.isReference) return null;
  final rule = ruleFor(c, ref);
  if (rule == null) return null;
  return switch (rule.zone) {
    ZoneKind.radius when rule.zoneFromPoint && rule.zoneMeters > 0 =>
      ZonePlan._(ZoneSource.circle, radiusM: rule.zoneMeters.toDouble()),
    ZoneKind.vertical when rule.zoneMeters > 0 => ZonePlan._(ZoneSource.summit, programId: c.id),
    ZoneKind.insideArea => ZonePlan._(ZoneSource.park, programId: c.id, osmRefKey: osmRefKeys[c]),
    _ => null,
  };
}

/// One polygon: outer ring and holes (open rings, first point not repeated).
class ZonePolygon {
  final List<LatLng> outer;
  final List<List<LatLng>> holes;
  const ZonePolygon(this.outer, [this.holes = const []]);
}

/// A zone ready to draw. Immutable; the layer caches its flutter_map polygons
/// per shape, so keep the same instance while the selection lasts.
class ActivationZoneShape {
  final PoiCategory category;
  final ZoneSource source;
  final List<ZonePolygon> polygons;

  /// Summit zones: cut at the size cap (the real zone is larger).
  final bool capped;

  /// Summit zones: the DEM summit was at the edge of the search circle (the
  /// listed coordinates may be off).
  final bool uncertainSummit;

  const ActivationZoneShape({
    required this.category,
    required this.source,
    required this.polygons,
    this.capped = false,
    this.uncertainSummit = false,
  });

  /// Total vertices (for size checks).
  int get pointCount =>
      polygons.fold(0, (n, p) => n + p.outer.length + p.holes.fold(0, (m, h) => m + h.length));

  /// A circle of [radiusM] around the point.
  factory ActivationZoneShape.circle(PoiCategory c, double lat, double lon, double radiusM) =>
      ActivationZoneShape(category: c, source: ZoneSource.circle, polygons: [
        ZonePolygon(circleRing(lat, lon, radiusM)),
      ]);

  /// From interleaved `[lat0, lon0, lat1, lon1, …]` rings (ring 0 outer, the
  /// others holes) — the summit-zone reader's and the park parser's format.
  static ZonePolygon polygonFromFlat(List<double> outer, [List<List<double>> holes = const []]) =>
      ZonePolygon(_ring(outer), [for (final h in holes) _ring(h)]);

  static List<LatLng> _ring(List<double> flat) => [
        for (var i = 0; i + 1 < flat.length; i += 2) _ll(flat[i], flat[i + 1]),
      ];
}

/// latlong2 asserts the ranges; a shape touching a pole or the antimeridian
/// is clamped there (drawn squashed rather than wrapped — rare for zones).
LatLng _ll(double lat, double lon) => LatLng(lat.clamp(-90.0, 90.0), lon.clamp(-180.0, 180.0));

/// A circle of [radiusM] metres around ([lat], [lon]) as [segments] points on
/// the sphere (destination-point formula, so it stays round in metres at any
/// latitude: the longitude span grows with 1 / cos(lat)).
List<LatLng> circleRing(double lat, double lon, double radiusM, [int segments = ZoneTuning.circleSegments]) {
  const r = 6371008.8;
  final d = radiusM / r;
  final p1 = lat * math.pi / 180, l1 = lon * math.pi / 180;
  final sinP1 = math.sin(p1), cosP1 = math.cos(p1), sinD = math.sin(d), cosD = math.cos(d);
  return List.generate(segments, (i) {
    final b = 2 * math.pi * i / segments;
    final p2 = math.asin(sinP1 * cosD + cosP1 * sinD * math.cos(b));
    final l2 = l1 + math.atan2(math.sin(b) * sinD * cosP1, cosD - sinP1 * math.sin(p2));
    var lonDeg = l2 * 180 / math.pi;
    if (lonDeg > 180) lonDeg -= 360;
    if (lonDeg < -180) lonDeg += 360;
    // Keep the ring on one side of the antimeridian (clamped, not wrapped).
    if ((lonDeg - lon).abs() > 180) lonDeg = lon > 0 ? 180 : -180;
    return _ll(p2 * 180 / math.pi, lonDeg);
  }, growable: false);
}

/// Convenience for interleaved Float64 rings (summit zones).
ZonePolygon zonePolygonFromRings(List<Float64List> rings) =>
    ActivationZoneShape.polygonFromFlat(rings.first, rings.skip(1).toList());

/// Draws [shape] as a translucent fill + outline in the category colour
/// ([Palette.poi]; night: pure red, alpha only). Put it above the tiles and
/// under the POI markers. The flutter_map polygons are built once per shape
/// and day/night mode, not per frame.
class ActivationZoneLayer extends StatefulWidget {
  final ActivationZoneShape shape;
  final bool dayMode;
  const ActivationZoneLayer({super.key, required this.shape, required this.dayMode});

  /// The fill and outline colours of [c] (exposed for tests).
  static ({Color fill, Color border}) colors(PoiCategory c, bool dayMode) {
    final base = Palette.of(dayMode).poi(c);
    return (fill: base.withValues(alpha: ZoneTuning.fillAlpha), border: base);
  }

  @override
  State<ActivationZoneLayer> createState() => _ActivationZoneLayerState();
}

class _ActivationZoneLayerState extends State<ActivationZoneLayer> {
  late List<Polygon> _polygons = _build();

  @override
  void didUpdateWidget(ActivationZoneLayer old) {
    super.didUpdateWidget(old);
    if (!identical(old.shape, widget.shape) || old.dayMode != widget.dayMode) _polygons = _build();
  }

  List<Polygon> _build() {
    final c = ActivationZoneLayer.colors(widget.shape.category, widget.dayMode);
    return [
      for (final p in widget.shape.polygons)
        if (p.outer.length >= 3)
          Polygon(
            points: p.outer,
            holePointsList: p.holes.isEmpty ? null : p.holes,
            color: c.fill,
            borderColor: c.border,
            borderStrokeWidth: ZoneTuning.strokeWidth,
          ),
    ];
  }

  @override
  Widget build(BuildContext context) => IgnorePointer(child: PolygonLayer(polygons: _polygons));
}

// ── Pinned zones and their common area (S17) ────────────────────────────────

final _regionMemo = Expando<GeoRegion>('zoneRegion');

/// [shape] as interleaved lat/lon rings for `zone_geometry.dart` (built once
/// per shape instance).
GeoRegion regionOfShape(ActivationZoneShape shape) => _regionMemo[shape] ??= [
      for (final p in shape.polygons)
        if (p.outer.length >= 3)
          [
            _flat(p.outer),
            for (final h in p.holes)
              if (h.length >= 3) _flat(h),
          ],
    ];

Float64List _flat(List<LatLng> ring) {
  final out = Float64List(ring.length * 2);
  for (var i = 0; i < ring.length; i++) {
    out[2 * i] = ring[i].latitude;
    out[2 * i + 1] = ring[i].longitude;
  }
  return out;
}

/// The geometry result as drawable polygons.
List<ZonePolygon> zonePolygonsOfRegion(GeoRegion r) => [
      for (final p in r)
        if (p.isNotEmpty) ActivationZoneShape.polygonFromFlat(p.first, p.skip(1).toList()),
    ];

/// Pinned zones (each like [ActivationZoneLayer]) and, on top, their common
/// area with a stronger fill and outline ([Palette.mapZoneCommon]; night:
/// pure red). flutter_map polygons are rebuilt only when the shape list, the
/// common area or day/night change (the caller keeps the same instances).
class PinnedZonesLayer extends StatefulWidget {
  final List<ActivationZoneShape> shapes;
  final List<ZonePolygon> common;
  final bool dayMode;
  const PinnedZonesLayer({super.key, required this.shapes, this.common = const [], required this.dayMode});

  /// Fill and outline of the common area (exposed for tests).
  static ({Color fill, Color border}) commonColors(bool dayMode) {
    final base = Palette.of(dayMode).mapZoneCommon;
    return (fill: base.withValues(alpha: ZoneTuning.commonFillAlpha), border: base);
  }

  @override
  State<PinnedZonesLayer> createState() => _PinnedZonesLayerState();
}

class _PinnedZonesLayerState extends State<PinnedZonesLayer> {
  late List<Polygon> _polygons = _build();

  @override
  void didUpdateWidget(PinnedZonesLayer old) {
    super.didUpdateWidget(old);
    if (!identical(old.shapes, widget.shapes) ||
        !identical(old.common, widget.common) ||
        old.dayMode != widget.dayMode) {
      _polygons = _build();
    }
  }

  List<Polygon> _build() {
    final cc = PinnedZonesLayer.commonColors(widget.dayMode);
    return [
      for (final shape in widget.shapes)
        for (final p in shape.polygons)
          if (p.outer.length >= 3)
            () {
              final c = ActivationZoneLayer.colors(shape.category, widget.dayMode);
              return Polygon(
                points: p.outer,
                holePointsList: p.holes.isEmpty ? null : p.holes,
                color: c.fill,
                borderColor: c.border,
                borderStrokeWidth: ZoneTuning.strokeWidth,
              );
            }(),
      for (final p in widget.common)
        if (p.outer.length >= 3)
          Polygon(
            points: p.outer,
            holePointsList: p.holes.isEmpty ? null : p.holes,
            color: cc.fill,
            borderColor: cc.border,
            borderStrokeWidth: ZoneTuning.commonStrokeWidth,
          ),
    ];
  }

  @override
  Widget build(BuildContext context) => IgnorePointer(child: PolygonLayer(polygons: _polygons));
}

/// A ring around each pinned POI's position ([Palette.mapZonePin]), above
/// the POI markers, so a pinned reference stands out even inside a cluster.
class PinnedMarkersLayer extends StatelessWidget {
  final List<LatLng> points;
  final bool dayMode;
  const PinnedMarkersLayer({super.key, required this.points, required this.dayMode});

  @override
  Widget build(BuildContext context) {
    final c = Palette.of(dayMode).mapZonePin;
    return IgnorePointer(
      child: CircleLayer(circles: [
        for (final p in points)
          CircleMarker(
            point: p,
            radius: ZoneTuning.pinRingRadiusPx,
            color: c.withValues(alpha: 0),
            borderColor: c,
            borderStrokeWidth: ZoneTuning.pinRingStrokePx,
          ),
      ]),
    );
  }
}
