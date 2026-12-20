/// Web-Mercator helpers shared by the map layers. Pure Dart.
///
/// Layers keep geometry in "unit" coordinates — the Web-Mercator square scaled
/// to [0, 1] on both axes (x east, y south), the same projection flutter_map's
/// default `Epsg3857` uses. A screen pixel is then
/// `unit * worldWidth - pixelOrigin`, so cached geometry never needs to be
/// re-projected while panning or zooming.
library;

import 'dart:math' as math;

/// Web-Mercator latitude limit (matches flutter_map's EPSG:3857).
const double kMercatorMaxLat = 85.05112877980659;

/// Equatorial circumference used by EPSG:3857 (metres).
const double kEarthCircumferenceM = 40075016.68557849;

/// Longitude → unit x (unwrapped: 180° → 1.0, 540° → 2.0).
double unitX(double lon) => lon / 360 + 0.5;

/// Latitude → unit y (0 = north edge, 1 = south edge), clamped to the
/// Web-Mercator limit.
double unitY(double lat) {
  final la = lat < -kMercatorMaxLat ? -kMercatorMaxLat : (lat > kMercatorMaxLat ? kMercatorMaxLat : lat);
  final s = math.sin(la * math.pi / 180);
  return 0.5 - math.log((1 + s) / (1 - s)) / (4 * math.pi);
}

/// Unit x → longitude (unwrapped).
double lonOfUnitX(double x) => (x - 0.5) * 360;

/// Unit y → latitude.
double latOfUnitY(double y) {
  final n = math.pi * (1 - 2 * y);
  return math.atan((math.exp(n) - math.exp(-n)) / 2) * 180 / math.pi;
}

/// Screen pixels per metre at [lat] for a map whose world is [worldWidth] px.
double pixelsPerMetre(double lat, double worldWidth) {
  final c = math.cos(lat * math.pi / 180);
  return worldWidth / (kEarthCircumferenceM * (c < 1e-6 ? 1e-6 : c));
}

/// The visible area of a map in unit coordinates. [x0] may be negative and
/// [x1] above 1 when the view crosses the antimeridian or shows several
/// world copies (low zoom).
class MapViewport {
  final double x0, y0, x1, y1;

  /// World size in screen pixels at the current zoom (256 · 2^zoom).
  final double worldWidth;

  const MapViewport(this.x0, this.y0, this.x1, this.y1, this.worldWidth);

  /// From a flutter_map camera's pixel origin / size / world width.
  factory MapViewport.fromPixels(double originX, double originY, double width, double height,
          double worldWidth) =>
      MapViewport(originX / worldWidth, originY / worldWidth, (originX + width) / worldWidth,
          (originY + height) / worldWidth, worldWidth);

  double get width => x1 - x0;
  double get height => y1 - y0;

  /// This viewport grown by [fraction] of its size on every side (y clamped to
  /// the world).
  MapViewport padded(double fraction) {
    final dx = width * fraction, dy = height * fraction;
    return MapViewport(x0 - dx, math.max(0, y0 - dy), x1 + dx, math.min(1, y1 + dy), worldWidth);
  }

  /// True when [other] lies entirely inside this viewport. y is compared
  /// clamped to the world ([0, 1]): there is nothing to show above the north
  /// or below the south edge, and [padded] areas are clamped the same way — so
  /// a view taller than the world (low zoom, tall screen) is still served.
  bool contains(MapViewport other) =>
      other.x0 >= x0 &&
      other.x1 <= x1 &&
      math.max(0.0, other.y0) >= y0 &&
      math.min(1.0, other.y1) <= y1;

  /// Geographic bounds (west/east unwrapped, so west < east always; a span
  /// ≥ 360° means the whole world).
  double get west => lonOfUnitX(x0);
  double get east => lonOfUnitX(x1);
  double get north => latOfUnitY(math.max(0, y0));
  double get south => latOfUnitY(math.min(1, y1));

  /// Integer world-copy shifts k for which `[a + k, b + k]` (unit x) overlaps
  /// this viewport, as an inclusive range.
  (int, int) copiesFor(double a, double b) =>
      ((x0 - b).ceil(), (x1 - a).floor());

  @override
  String toString() => 'MapViewport($x0, $y0, $x1, $y1, w=$worldWidth)';
}

/// Shortest horizontal offset in unit x from [from] to [to], accounting for
/// world wrap (result in [-0.5, 0.5)).
double wrapDeltaX(double from, double to) {
  final d = (to - from + 0.5) % 1.0; // Dart % is non-negative for a positive divisor
  return d - 0.5;
}

/// Zoom at which a circle of [radiusM] around latitude [lat] spans about a
/// third of [viewPx] screen pixels (e.g. "show the playgrounds within X m"),
/// clamped to 12…17.
double zoomToShowRadius(double lat, double radiusM, double viewPx) {
  final cosLat = math.max(0.05, math.cos(lat * math.pi / 180));
  final metresPerPx = (2 * radiusM) / (viewPx / 3);
  final z = math.log(156543.03392 * cosLat / metresPerPx) / math.ln2;
  return z.clamp(12.0, 17.0).toDouble();
}
