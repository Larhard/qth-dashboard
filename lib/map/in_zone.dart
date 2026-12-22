/// "Am I inside this activation zone?" — the per-fix evaluation behind the
/// dashboard's in-zone badge, the map's highlighted zone and the optional
/// entry alert (S24).
///
/// Pure Dart (dart:math, dart:typed_data and `zone_geometry.dart` types only):
/// no Flutter, no I/O. The caller hands in zone shapes it already has offline
/// ([InZoneTarget.region] for summit / park polygons, [InZoneTarget.circle]
/// for radius zones) and a GPS fix; [InZoneEvaluator.evaluate] returns, per
/// zone, inside / edge / outside and the signed distance to the boundary.
///
///  * Polygons: even-odd point-in-polygon over every ring of a polygon (holes
///    are holes whatever their orientation), inside the zone = inside any of
///    its polygons (multipart parks). Distance = nearest boundary segment of
///    any ring. Overlapping parts of one park make an internal "boundary"
///    count as an edge: inside distances err on the small side (shows EDGE
///    sooner, never a false IN ZONE).
///  * Each target is projected ONCE into a local metric plane (equirectangular
///    around its bounding-box centre, longitudes unwrapped relative to it, so
///    zones across the ±180° meridian work); a fix costs one projection, a
///    bounding-box pre-check and, only near the zone, one pass over its
///    vertices.
///  * Circles are exact (great-circle distance to the centre).
///  * Summit zones are the precomputed horizontal polygon: altitude is never
///    used (the GPS altitude is too noisy to block anything).
///
/// Hysteresis ([InZoneEvaluator]): a zone is ENTERED (latched; entry alert)
/// once the fix is inside by at least its accuracy, and LEFT once outside by
/// at least accuracy + [InZoneEvaluator.exitExtraM]; the shown status is EDGE
/// within max(accuracy, [InZoneEvaluator.edgeMinM]) of the boundary, with a
/// small extra band ([InZoneEvaluator.displayHysteresisM]) before it changes
/// back, so GPS jitter at an edge does not flap the badge or the alert.
library;

import 'dart:math' as math;
import 'dart:typed_data';

import 'zone_geometry.dart' show GeoRegion, regionBounds;

/// Shown status of a zone for the current fix.
enum InZoneStatus { outside, edge, inside }

const double _degM = 111319.49079327357; // metres per degree (mean Earth radius)
const double _earthR = 6371008.8;

double _wrap(double dLon) {
  var d = (dLon + 180) % 360;
  if (d < 0) d += 360;
  return d - 180;
}

/// One zone, prepared for repeated point tests. Build once per shape (the
/// projection is done here), reuse for every fix.
class InZoneTarget {
  /// Caller's id (e.g. `sota:SP/BZ-001`); hysteresis state is kept per key.
  final String key;

  // Circle (exact).
  final double _cLat, _cLon, _radius;
  final bool _isCircle;

  // Polygons: projection centre and scale, then per polygon its rings as
  // interleaved projected x, y (metres), and the projected bounding box.
  final double _lat0, _lon0, _kx;
  final List<List<Float64List>> _polys;
  final double _minX, _minY, _maxX, _maxY;

  /// Vertices in the zone (cost estimate; circles count as 1).
  final int vertexCount;

  InZoneTarget.circle(this.key, double lat, double lon, double radiusM)
      : _cLat = lat,
        _cLon = lon,
        _radius = radiusM,
        _isCircle = true,
        _lat0 = lat,
        _lon0 = lon,
        _kx = 0,
        _polys = const [],
        _minX = 0,
        _minY = 0,
        _maxX = 0,
        _maxY = 0,
        vertexCount = 1;

  factory InZoneTarget.region(String key, GeoRegion region) {
    final b = regionBounds(region);
    if (b == null) {
      return InZoneTarget._poly(key, 0, 0, 1, const [], 0, 0, -1, -1, 0);
    }
    final lat0 = (b.south + b.north) / 2;
    final lon0 = _wrap((b.west + b.east) / 2);
    final kx = _degM * math.cos(lat0 * math.pi / 180).clamp(0.01, 1.0);
    double minX = double.infinity, minY = double.infinity, maxX = -double.infinity, maxY = -double.infinity;
    var n = 0;
    final polys = <List<Float64List>>[];
    for (final p in region) {
      final rings = <Float64List>[];
      for (final r in p) {
        final m = r.length ~/ 2;
        if (m < 3) continue;
        final out = Float64List(m * 2);
        for (var i = 0; i < m; i++) {
          final x = _wrap(r[2 * i + 1] - lon0) * kx;
          final y = (r[2 * i] - lat0) * _degM;
          out[2 * i] = x;
          out[2 * i + 1] = y;
          if (x < minX) minX = x;
          if (x > maxX) maxX = x;
          if (y < minY) minY = y;
          if (y > maxY) maxY = y;
        }
        n += m;
        rings.add(out);
      }
      if (rings.isNotEmpty) polys.add(rings);
    }
    if (polys.isEmpty) return InZoneTarget._poly(key, 0, 0, 1, const [], 0, 0, -1, -1, 0);
    return InZoneTarget._poly(key, lat0, lon0, kx, polys, minX, minY, maxX, maxY, n);
  }

  InZoneTarget._poly(this.key, this._lat0, this._lon0, this._kx, this._polys, this._minX, this._minY, this._maxX,
      this._maxY, this.vertexCount)
      : _cLat = 0,
        _cLon = 0,
        _radius = 0,
        _isCircle = false;

  bool get isEmpty => !_isCircle && _polys.isEmpty;

  /// Signed distance (m) from ([lat], [lon]) to the zone's boundary: > 0
  /// inside, < 0 outside. When the point is farther than [farM] outside the
  /// bounding box only a lower bound of the outside distance is returned
  /// (no vertex pass). Empty zones: -infinity.
  double signedDistanceM(double lat, double lon, {double farM = double.infinity}) {
    if (_isCircle) return _radius - _haversineM(lat, lon, _cLat, _cLon);
    if (_polys.isEmpty) return double.negativeInfinity;
    final px = _wrap(lon - _lon0) * _kx, py = (lat - _lat0) * _degM;
    final dx = px < _minX ? _minX - px : (px > _maxX ? px - _maxX : 0.0);
    final dy = py < _minY ? _minY - py : (py > _maxY ? py - _maxY : 0.0);
    if (dx > 0 || dy > 0) {
      final boxDist = math.sqrt(dx * dx + dy * dy);
      if (boxDist > farM) return -boxDist; // outside, and far enough not to matter
    }
    var inside = false;
    var best2 = double.infinity;
    for (final rings in _polys) {
      var crossings = 0;
      for (final r in rings) {
        final m = r.length ~/ 2;
        var ax = r[2 * (m - 1)], ay = r[2 * (m - 1) + 1];
        for (var i = 0; i < m; i++) {
          final bx = r[2 * i], by = r[2 * i + 1];
          // Even-odd crossing (half-open on y: shared vertices counted once).
          if ((ay <= py && by > py) || (by <= py && ay > py)) {
            if (ax + (py - ay) / (by - ay) * (bx - ax) > px) crossings++;
          }
          // Squared distance to the segment.
          final sx = bx - ax, sy = by - ay;
          final l2 = sx * sx + sy * sy;
          var t = l2 == 0 ? 0.0 : ((px - ax) * sx + (py - ay) * sy) / l2;
          if (t < 0) t = 0;
          if (t > 1) t = 1;
          final ex = px - (ax + t * sx), ey = py - (ay + t * sy);
          final d2 = ex * ex + ey * ey;
          if (d2 < best2) best2 = d2;
          ax = bx;
          ay = by;
        }
      }
      if (crossings.isOdd) inside = true;
    }
    final d = math.sqrt(best2);
    return inside ? d : -d;
  }

  static double _haversineM(double lat1, double lon1, double lat2, double lon2) {
    const k = math.pi / 180;
    final dLat = (lat2 - lat1) * k, dLon = _wrap(lon2 - lon1) * k;
    final a = math.sin(dLat / 2) * math.sin(dLat / 2) +
        math.cos(lat1 * k) * math.cos(lat2 * k) * math.sin(dLon / 2) * math.sin(dLon / 2);
    return 2 * _earthR * math.asin(math.min(1.0, math.sqrt(a)));
  }
}

/// One zone's result for one fix.
class InZoneReading {
  final String key;
  final InZoneStatus status;

  /// Signed distance to the boundary (m): > 0 inside. Far outside a polygon's
  /// bounding box only a lower bound.
  final double signedDistM;

  /// Latched "entered" state (hysteresis; drives the entry alert).
  final bool entered;

  const InZoneReading(this.key, this.status, this.signedDistM, this.entered);

  @override
  String toString() => 'InZoneReading($key, $status, ${signedDistM.toStringAsFixed(1)} m, entered=$entered)';
}

/// The result of [InZoneEvaluator.evaluate].
class InZoneUpdate {
  /// Per target key, in target order.
  final Map<String, InZoneReading> readings;

  /// Keys whose latched state switched to entered on THIS fix (not on the
  /// first reading of a zone: no alert for a zone you are already in when
  /// the app starts, the zone is pinned or becomes the dashboard's POI).
  final List<String> entered;

  /// Any shown status or latched state changed compared to the previous fix.
  final bool changed;

  const InZoneUpdate(this.readings, this.entered, this.changed);

  static const empty = InZoneUpdate({}, [], false);
}

class _Latch {
  InZoneStatus status;
  bool entered;
  _Latch(this.status, this.entered);
}

/// Evaluates a set of [InZoneTarget]s for successive fixes, with hysteresis
/// per zone key (kept across [setTargets] for keys that stay).
class InZoneEvaluator {
  /// The EDGE band is max(accuracy, this) on each side of the boundary.
  final double edgeMinM;

  /// Leaving (unlatching) needs accuracy + this outside.
  final double exitExtraM;

  /// Accuracy below this (0 from some devices / mock fixes) counts as this.
  final double minAccuracyM;

  /// Extra distance before a shown status changes back (inside ↔ edge,
  /// edge ↔ outside).
  final double displayHysteresisM;

  InZoneEvaluator({
    this.edgeMinM = 25,
    this.exitExtraM = 10,
    this.minAccuracyM = 5,
    this.displayHysteresisM = 5,
  });

  List<InZoneTarget> _targets = const [];
  final _state = <String, _Latch>{};

  List<InZoneTarget> get targets => _targets;

  /// Replaces the zone set. Hysteresis state of keys no longer present is
  /// dropped (a zone pinned again later starts fresh).
  void setTargets(List<InZoneTarget> targets) {
    _targets = targets;
    final keys = {for (final t in targets) t.key};
    _state.removeWhere((k, _) => !keys.contains(k));
  }

  /// Hysteresis state is cleared (e.g. after a long gap without fixes).
  void reset() => _state.clear();

  InZoneUpdate evaluate(double lat, double lon, double accuracyM) {
    if (_targets.isEmpty) return InZoneUpdate.empty;
    final acc = accuracyM.isFinite && accuracyM > minAccuracyM ? accuracyM : minAccuracyM;
    final band = math.max(acc, edgeMinM);
    final exitAt = acc + exitExtraM;
    // Beyond this outside a zone nothing can change: no vertex pass needed.
    final far = math.max(band + displayHysteresisM, exitAt) + 1;
    final readings = <String, InZoneReading>{};
    final entered = <String>[];
    var changed = false;
    for (final t in _targets) {
      if (t.isEmpty) continue;
      final d = t.signedDistanceM(lat, lon, farM: far);
      final prev = _state[t.key];
      final InZoneStatus status;
      final bool latched;
      if (prev == null) {
        latched = d >= acc;
        status = _status(d, band, null);
        _state[t.key] = _Latch(status, latched);
        changed = true;
      } else {
        var l = prev.entered;
        if (!l && d >= acc) {
          l = true;
          entered.add(t.key);
        } else if (l && d <= -exitAt) {
          l = false;
        }
        latched = l;
        status = _status(d, band, prev.status);
        if (status != prev.status || latched != prev.entered) changed = true;
        prev
          ..status = status
          ..entered = latched;
      }
      readings[t.key] = InZoneReading(t.key, status, d, latched);
    }
    return InZoneUpdate(readings, entered, changed);
  }

  InZoneStatus _status(double d, double band, InZoneStatus? prev) {
    final h = displayHysteresisM;
    if (d >= (prev == InZoneStatus.inside ? band - h : band)) return InZoneStatus.inside;
    if (d <= (prev == InZoneStatus.outside ? -band + h : -band)) return InZoneStatus.outside;
    return InZoneStatus.edge;
  }
}
