/// Polygon geometry for activation zones: the common area (intersection) of
/// several zones, its area, a point inside it, distances and the gap between
/// two zones that do not overlap.
///
/// Pure Dart (dart:math, dart:typed_data only) — web-safe and callable from a
/// background isolate (`compute`). Own implementation instead of a package:
/// the pub.dev options were either heavy (dart_jts: a full JTS port), not
/// maintained / not null-safe enough to trust (polybool ports) or not
/// web-safe (Clipper via FFI); our inputs are small (≤ 3000 points per park,
/// ≤ 12 zones) and only intersection is needed.
///
/// Method (edge classification, "overlay by winding"):
///  1. Project every zone into a local metric plane (equirectangular around
///     the centre of the zones' common bounding box; longitudes unwrapped
///     relative to it, so the ±180° meridian is handled; distortion stays
///     well under 1 % across a few tens of km, fine for an estimate).
///  2. Snap vertices to a 1 mm grid; orient rings (outer CCW, holes CW).
///  3. Node all edges of both operands against each other (sweep over x):
///     proper crossings, T-junctions and collinear overlaps all split edges
///     at exactly the same snapped point.
///  4. Keep a split edge iff the point just LEFT of its midpoint is inside
///     both regions and the point just RIGHT is not (inside = non-zero
///     winding over all rings of a region, via a y-strip index). This one
///     rule handles holes, multipart zones, overlapping parts of one zone,
///     identical polygons (coincident edges kept once), touching edges and
///     vertices (dropped: no area).
///  5. Link the kept edges into rings (at a vertex with several outgoing
///     edges, the first one clockwise from the incoming edge's reverse), CCW
///     rings are outers, CW rings holes (assigned to the smallest outer that
///     contains them); slivers under [minAreaM2] are dropped.
/// N zones are intersected one after another (the result stays small).
library;

import 'dart:math' as math;
import 'dart:typed_data';

/// One zone or result polygon set: polygons of rings, each ring interleaved
/// `[lat0, lon0, lat1, lon1, …]` (open: first point not repeated), ring 0 the
/// outer boundary, the others holes.
typedef GeoPolygon = List<Float64List>;
typedef GeoRegion = List<GeoPolygon>;

/// Rings smaller than this (m²) are numerical slivers: dropped.
const double minAreaM2 = 1.0;

const double _earthR = 6371008.8;
const double _degM = _earthR * math.pi / 180;

/// Vertices are snapped to this grid (m).
const double _grid = 0.001;

/// The common area of the input zones.
class CommonArea {
  /// Polygons in lat/lon (see [GeoRegion]); empty when the zones do not overlap.
  final GeoRegion polygons;

  /// Total area (m²), holes subtracted.
  final double areaM2;

  /// A point inside the largest part (for "navigate here" / centring), or
  /// null when empty.
  final ({double lat, double lon})? inside;

  /// Only for exactly two zones that do not overlap: the smallest distance
  /// between their boundaries (m); null otherwise.
  final double? gapM;

  /// Bounding box of the result (south, west, north, east), null when empty.
  final ({double south, double west, double north, double east})? bounds;

  const CommonArea(this.polygons, this.areaM2, {this.inside, this.gapM, this.bounds});

  bool get isEmpty => polygons.isEmpty;

  static const empty = CommonArea([], 0);
}

/// Bounding box of [r] (lat/lon); null when it has no points. Longitudes are
/// unwrapped relative to the first point (a box may exceed ±180).
({double south, double west, double north, double east})? regionBounds(GeoRegion r, {double? refLon}) {
  double s = 90, n = -90, w = double.infinity, e = -double.infinity;
  double? ref = refLon;
  for (final p in r) {
    for (final ring in p) {
      for (var i = 0; i + 1 < ring.length; i += 2) {
        final lat = ring[i];
        ref ??= ring[i + 1];
        final lon = ref + _wrap(ring[i + 1] - ref);
        if (lat < s) s = lat;
        if (lat > n) n = lat;
        if (lon < w) w = lon;
        if (lon > e) e = lon;
      }
    }
  }
  if (w > e) return null;
  return (south: s, west: w, north: n, east: e);
}

double _wrap(double dLon) {
  var d = (dLon + 180) % 360;
  if (d < 0) d += 360;
  return d - 180;
}

/// Local equirectangular projection (metres) around ([lat0], [lon0]).
class _Proj {
  final double lat0, lon0, kx;
  _Proj(this.lat0, this.lon0) : kx = _degM * math.cos(lat0 * math.pi / 180).clamp(0.01, 1.0);
  double x(double lon) => _wrap(lon - lon0) * kx;
  double y(double lat) => (lat - lat0) * _degM;
  double lat(double y) => (lat0 + y / _degM).clamp(-90.0, 90.0);
  double lon(double x) => _wrap(lon0 + x / kx);
}

// ── Metric rings ────────────────────────────────────────────────────────────

/// A ring in the plane: snapped vertices (grid units, i.e. mm) as int pairs
/// [x0, y0, x1, y1, …], open.
typedef _Ring = List<int>;

int _snap(double m) => (m / _grid).round();

double _ringArea2(_Ring r) {
  // Twice the signed area in grid units² (CCW positive).
  var a = 0.0;
  final n = r.length ~/ 2;
  for (var i = 0; i < n; i++) {
    final j = (i + 1) % n;
    a += r[2 * i].toDouble() * r[2 * j + 1] - r[2 * j].toDouble() * r[2 * i + 1];
  }
  return a;
}

/// Projects [poly]'s rings, snapped, de-duplicated, oriented (outer CCW,
/// holes CW). Degenerate rings are dropped.
List<_Ring> _projectPolygon(GeoPolygon poly, _Proj p) {
  final out = <_Ring>[];
  for (var k = 0; k < poly.length; k++) {
    final ring = poly[k];
    final r = <int>[];
    for (var i = 0; i + 1 < ring.length; i += 2) {
      final x = _snap(p.x(ring[i + 1])), y = _snap(p.y(ring[i]));
      final m = r.length;
      if (m >= 2 && r[m - 2] == x && r[m - 1] == y) continue;
      r
        ..add(x)
        ..add(y);
    }
    while (r.length >= 4 && r[0] == r[r.length - 2] && r[1] == r[r.length - 1]) {
      r.removeRange(r.length - 2, r.length);
    }
    if (r.length < 6) {
      if (k == 0) return const []; // no outer → no polygon
      continue;
    }
    final a = _ringArea2(r);
    if (a == 0) {
      if (k == 0) return const [];
      continue;
    }
    final wantCcw = k == 0;
    if ((a > 0) != wantCcw) _reverse(r);
    out.add(r);
  }
  return out;
}

void _reverse(_Ring r) {
  final n = r.length ~/ 2;
  for (var i = 0, j = n - 1; i < j; i++, j--) {
    final x = r[2 * i], y = r[2 * i + 1];
    r[2 * i] = r[2 * j];
    r[2 * i + 1] = r[2 * j + 1];
    r[2 * j] = x;
    r[2 * j + 1] = y;
  }
}

// ── Segments, noding ───────────────────────────────────────────────────────

class _Seg {
  final int x1, y1, x2, y2;
  final int owner; // 0 = A, 1 = B
  List<int>? cuts; // extra split points [x, y, …] (grid units)
  _Seg(this.x1, this.y1, this.x2, this.y2, this.owner);
  int get minX => x1 < x2 ? x1 : x2;
  int get maxX => x1 > x2 ? x1 : x2;
  int get minY => y1 < y2 ? y1 : y2;
  int get maxY => y1 > y2 ? y1 : y2;
  void cut(int x, int y) {
    if ((x == x1 && y == y1) || (x == x2 && y == y2)) return;
    (cuts ??= <int>[])
      ..add(x)
      ..add(y);
  }
}

void _addSegs(List<_Ring> rings, int owner, List<_Seg> out) {
  for (final r in rings) {
    final n = r.length ~/ 2;
    for (var i = 0; i < n; i++) {
      final j = (i + 1) % n;
      out.add(_Seg(r[2 * i], r[2 * i + 1], r[2 * j], r[2 * j + 1], owner));
    }
  }
}

/// Whether (px, py) lies within 1 grid unit of segment s's interior; then it
/// becomes a split point of s.
void _cutIfOn(_Seg s, int px, int py) {
  if ((px == s.x1 && py == s.y1) || (px == s.x2 && py == s.y2)) return;
  final dx = (s.x2 - s.x1).toDouble(), dy = (s.y2 - s.y1).toDouble();
  final l2 = dx * dx + dy * dy;
  if (l2 == 0) return;
  final t = ((px - s.x1) * dx + (py - s.y1) * dy) / l2;
  if (t <= 0 || t >= 1) return;
  final cx = s.x1 + t * dx, cy = s.y1 + t * dy;
  final ex = px - cx, ey = py - cy;
  if (ex * ex + ey * ey <= 1.0) s.cut(px, py);
}

void _node(_Seg a, _Seg b) {
  // T-junctions and collinear overlaps: endpoints lying on the other segment.
  _cutIfOn(a, b.x1, b.y1);
  _cutIfOn(a, b.x2, b.y2);
  _cutIfOn(b, a.x1, a.y1);
  _cutIfOn(b, a.x2, a.y2);
  // Proper crossing.
  final d1x = (a.x2 - a.x1).toDouble(), d1y = (a.y2 - a.y1).toDouble();
  final d2x = (b.x2 - b.x1).toDouble(), d2y = (b.y2 - b.y1).toDouble();
  final den = d1x * d2y - d1y * d2x;
  if (den == 0) return;
  final ox = (b.x1 - a.x1).toDouble(), oy = (b.y1 - a.y1).toDouble();
  final t = (ox * d2y - oy * d2x) / den;
  final u = (ox * d1y - oy * d1x) / den;
  if (t <= 0 || t >= 1 || u <= 0 || u >= 1) return;
  final px = (a.x1 + t * d1x).round(), py = (a.y1 + t * d1y).round();
  a.cut(px, py);
  b.cut(px, py);
}

/// Splits every segment where it meets a segment of the other operand
/// (sweep over x). Only segments inside the operands' common bounding box
/// ([box]: minX, minY, maxX, maxY) can meet one. Segments of the same
/// operand are not noded against each other: a ring set is assumed free of
/// self-crossings (zones with several parts are normalised first, see
/// [_normalise]).
void _nodeAll(List<_Seg> all, List<int> box) {
  final segs = [
    for (final s in all)
      if (s.maxX >= box[0] - 1 && s.minX <= box[2] + 1 && s.maxY >= box[1] - 1 && s.minY <= box[3] + 1) s,
  ]..sort((p, q) => p.minX.compareTo(q.minX));
  final active = [<_Seg>[], <_Seg>[]];
  for (final s in segs) {
    final sMin = s.minX;
    final other = active[1 - s.owner];
    other.removeWhere((o) => o.maxX < sMin - 1);
    final sMinY = s.minY - 1, sMaxY = s.maxY + 1;
    for (final o in other) {
      if (o.maxY < sMinY || o.minY > sMaxY) continue;
      _node(s, o);
    }
    active[s.owner].add(s);
  }
}

/// minX, minY, maxX, maxY of [rings] (grid units).
List<int> _box(List<_Ring> rings) {
  var x0 = 1 << 52, y0 = 1 << 52, x1 = -(1 << 52), y1 = -(1 << 52);
  for (final r in rings) {
    for (var i = 0; i + 1 < r.length; i += 2) {
      if (r[i] < x0) x0 = r[i];
      if (r[i] > x1) x1 = r[i];
      if (r[i + 1] < y0) y0 = r[i + 1];
      if (r[i + 1] > y1) y1 = r[i + 1];
    }
  }
  return [x0, y0, x1, y1];
}

/// A directed split edge.
class _Edge {
  final int x1, y1, x2, y2, owner;
  const _Edge(this.x1, this.y1, this.x2, this.y2, this.owner);
}

List<_Edge> _split(List<_Seg> segs) {
  final out = <_Edge>[];
  for (final s in segs) {
    final c = s.cuts;
    if (c == null) {
      out.add(_Edge(s.x1, s.y1, s.x2, s.y2, s.owner));
      continue;
    }
    final dx = (s.x2 - s.x1).toDouble(), dy = (s.y2 - s.y1).toDouble();
    final l2 = dx * dx + dy * dy;
    final pts = <(double, int, int)>[
      for (var i = 0; i + 1 < c.length; i += 2) (((c[i] - s.x1) * dx + (c[i + 1] - s.y1) * dy) / l2, c[i], c[i + 1]),
    ]..sort((p, q) => p.$1.compareTo(q.$1));
    var px = s.x1, py = s.y1;
    for (final (_, x, y) in pts) {
      if (x == px && y == py) continue;
      out.add(_Edge(px, py, x, y, s.owner));
      px = x;
      py = y;
    }
    if (px != s.x2 || py != s.y2) out.add(_Edge(px, py, s.x2, s.y2, s.owner));
  }
  return out;
}

// ── Winding (point in region) ──────────────────────────────────────────────

/// Edges of one region bucketed by horizontal strips, for winding numbers.
class _Strips {
  final double y0, h;
  final List<List<_Edge>> buckets;
  _Strips._(this.y0, this.h, this.buckets);

  factory _Strips(List<_Edge> edges) {
    if (edges.isEmpty) return _Strips._(0, 1, const []);
    var lo = edges.first.y1, hi = lo;
    for (final e in edges) {
      lo = math.min(lo, math.min(e.y1, e.y2));
      hi = math.max(hi, math.max(e.y1, e.y2));
    }
    final n = (edges.length ~/ 4).clamp(1, 4096);
    final h = math.max(1.0, (hi - lo + 1) / n);
    final b = List.generate(n, (_) => <_Edge>[], growable: false);
    for (final e in edges) {
      if (e.y1 == e.y2) continue; // horizontal edges never cross a horizontal ray
      final i0 = ((math.min(e.y1, e.y2) - lo) / h).floor().clamp(0, n - 1);
      final i1 = ((math.max(e.y1, e.y2) - lo) / h).floor().clamp(0, n - 1);
      for (var i = i0; i <= i1; i++) {
        b[i].add(e);
      }
    }
    return _Strips._(lo.toDouble(), h, b);
  }

  /// Winding number of (px, py) (non-zero = inside).
  int winding(double px, double py) {
    if (buckets.isEmpty) return 0;
    final i = ((py - y0) / h).floor();
    if (i < 0 || i >= buckets.length) return 0;
    var w = 0;
    for (final e in buckets[i]) {
      final ay = e.y1.toDouble(), by = e.y2.toDouble();
      if (ay <= py && by > py) {
        if (_isLeft(e, px, py) > 0) w++;
      } else if (by <= py && ay > py) {
        if (_isLeft(e, px, py) < 0) w--;
      }
    }
    return w;
  }

  static double _isLeft(_Edge e, double px, double py) =>
      (e.x2 - e.x1) * (py - e.y1) - (px - e.x1) * (e.y2 - e.y1).toDouble();
}

// ── Intersection of two metric regions ─────────────────────────────────────

/// Polygons as rings (first CCW outer, then CW holes).
typedef _Poly = List<_Ring>;

List<_Poly> _intersect2(List<_Ring> a, List<_Ring> b) {
  if (a.isEmpty || b.isEmpty) return const [];
  final ba = _box(a), bb = _box(b);
  final box = [math.max(ba[0], bb[0]), math.max(ba[1], bb[1]), math.min(ba[2], bb[2]), math.min(ba[3], bb[3])];
  if (box[0] > box[2] || box[1] > box[3]) return const [];
  final segs = <_Seg>[];
  _addSegs(a, 0, segs);
  _addSegs(b, 1, segs);
  _nodeAll(segs, box);
  final edges = _split(segs);
  final sa = _Strips([for (final e in edges) if (e.owner == 0) e]);
  final sb = _Strips([for (final e in edges) if (e.owner == 1) e]);

  bool inBoth(double x, double y) => sa.winding(x, y) != 0 && sb.winding(x, y) != 0;

  final kept = <_Edge>[];
  final seen = <String>{};
  for (final e in edges) {
    // Outside the common box an edge cannot bound the intersection.
    if (math.max(e.x1, e.x2) < box[0] ||
        math.min(e.x1, e.x2) > box[2] ||
        math.max(e.y1, e.y2) < box[1] ||
        math.min(e.y1, e.y2) > box[3]) {
      continue;
    }
    final dx = (e.x2 - e.x1).toDouble(), dy = (e.y2 - e.y1).toDouble();
    final len = math.sqrt(dx * dx + dy * dy);
    if (len == 0) continue;
    // Probe 0.4 grid units either side (below snapping noise of 0.5).
    final off = math.min(0.4, len * 0.25);
    final nx = -dy / len * off, ny = dx / len * off;
    final mx = e.x1 + dx / 2, my = e.y1 + dy / 2;
    final left = inBoth(mx + nx, my + ny);
    final right = inBoth(mx - nx, my - ny);
    if (left == right) continue;
    final f = left ? e : _Edge(e.x2, e.y2, e.x1, e.y1, e.owner);
    if (seen.add('${f.x1},${f.y1},${f.x2},${f.y2}')) kept.add(f);
  }
  return _assemble(kept);
}

/// Links directed edges (interior on the left) into rings and groups them
/// into polygons.
List<_Poly> _assemble(List<_Edge> edges) {
  if (edges.isEmpty) return const [];
  final out = <String, List<int>>{};
  for (var i = 0; i < edges.length; i++) {
    (out['${edges[i].x1},${edges[i].y1}'] ??= <int>[]).add(i);
  }
  final used = List<bool>.filled(edges.length, false);
  final rings = <_Ring>[];
  for (var s = 0; s < edges.length; s++) {
    if (used[s]) continue;
    final ring = <int>[];
    var cur = s;
    var ok = false;
    for (var guard = 0; guard <= edges.length; guard++) {
      used[cur] = true;
      final e = edges[cur];
      ring
        ..add(e.x1)
        ..add(e.y1);
      final start = edges[s];
      if (e.x2 == start.x1 && e.y2 == start.y1) {
        ok = true;
        break;
      }
      final cands = out['${e.x2},${e.y2}'];
      int? next;
      if (cands != null) {
        // First outgoing edge clockwise from the reverse of the incoming one
        // (keeps faces that touch at a vertex apart).
        final rx = (e.x1 - e.x2).toDouble(), ry = (e.y1 - e.y2).toDouble();
        var best = double.infinity;
        for (final c in cands) {
          if (used[c]) continue;
          final o = edges[c];
          final ox = (o.x2 - o.x1).toDouble(), oy = (o.y2 - o.y1).toDouble();
          var ccw = math.atan2(rx * oy - ry * ox, rx * ox + ry * oy);
          if (ccw <= 0) ccw += 2 * math.pi;
          final cw = 2 * math.pi - ccw;
          final a = cw <= 0 ? 2 * math.pi : cw;
          if (a < best) {
            best = a;
            next = c;
          }
        }
      }
      if (next == null) break; // open chain (numerical leftovers): dropped
      cur = next;
    }
    if (ok && ring.length >= 6) rings.add(ring);
  }

  final minA2 = 2 * minAreaM2 / (_grid * _grid);
  final outers = <(_Ring, double)>[];
  final holes = <_Ring>[];
  for (final r in rings) {
    final a = _ringArea2(r);
    if (a.abs() < minA2) continue;
    if (a > 0) {
      outers.add((r, a));
    } else {
      holes.add(r);
    }
  }
  if (outers.isEmpty) return const [];
  outers.sort((p, q) => p.$2.compareTo(q.$2)); // smallest first
  final polys = [
    for (final (r, _) in outers) <_Ring>[r]
  ];
  for (final h in holes) {
    // A point just inside the region next to the hole (left of its first edge).
    final dx = (h[2] - h[0]).toDouble(), dy = (h[3] - h[1]).toDouble();
    final len = math.sqrt(dx * dx + dy * dy);
    final off = math.min(0.4, len * 0.25);
    final px = h[0] + dx / 2 - dy / len * off, py = h[1] + dy / 2 + dx / len * off;
    for (var i = 0; i < outers.length; i++) {
      if (_ringWinding(outers[i].$1, px, py) != 0) {
        polys[i].add(h);
        break;
      }
    }
  }
  return polys;
}

int _ringWinding(_Ring r, double px, double py) {
  var w = 0;
  final n = r.length ~/ 2;
  for (var i = 0; i < n; i++) {
    final j = (i + 1) % n;
    final ax = r[2 * i].toDouble(), ay = r[2 * i + 1].toDouble();
    final bx = r[2 * j].toDouble(), by = r[2 * j + 1].toDouble();
    final isLeft = (bx - ax) * (py - ay) - (px - ax) * (by - ay);
    if (ay <= py && by > py) {
      if (isLeft > 0) w++;
    } else if (by <= py && ay > py) {
      if (isLeft < 0) w--;
    }
  }
  return w;
}

int _polysWinding(List<_Ring> rings, double px, double py) {
  var w = 0;
  for (final r in rings) {
    w += _ringWinding(r, px, py);
  }
  return w;
}

// ── Public API ──────────────────────────────────────────────────────────────

/// The intersection of all [zones]. Two or more zones expected; one zone is
/// returned as is (normalised); none → empty.
CommonArea commonArea(List<GeoRegion> zones) {
  final nonEmpty = zones.where((z) => z.any((p) => p.isNotEmpty && p.first.length >= 6)).toList();
  if (nonEmpty.isEmpty || nonEmpty.length < zones.length) return CommonArea.empty;

  // Projection centre: the middle of the zones' common bounding box (or of
  // the first zone when they do not share one).
  final ref = _firstLon(nonEmpty.first);
  double s = -90, n = 90, w = -double.infinity, e = double.infinity;
  final boxes = [for (final z in nonEmpty) regionBounds(z, refLon: ref)!];
  for (final b in boxes) {
    s = math.max(s, b.south);
    n = math.min(n, b.north);
    w = math.max(w, b.west);
    e = math.min(e, b.east);
  }
  final boxesMeet = s <= n && w <= e;
  final b0 = boxes.first;
  final proj = boxesMeet ? _Proj((s + n) / 2, (w + e) / 2) : _Proj((b0.south + b0.north) / 2, (b0.west + b0.east) / 2);

  final metric = [for (final z in nonEmpty) _normalise(_projectRegion(z, proj))];

  List<_Poly> result;
  if (!boxesMeet) {
    result = const [];
  } else {
    result = metric.first;
    var acc = [for (final p in result) ...p];
    for (var i = 1; i < metric.length && acc.isNotEmpty; i++) {
      result = _intersect2(acc, [for (final p in metric[i]) ...p]);
      acc = [for (final p in result) ...p];
    }
  }

  double? gap;
  if (result.isEmpty && metric.length == 2) gap = _gapM(metric[0], metric[1]);
  if (result.isEmpty) return CommonArea(const [], 0, gapM: gap);

  var area2 = 0.0;
  _Poly? largest;
  var largestA = -1.0;
  for (final p in result) {
    var a = 0.0;
    for (final r in p) {
      a += _ringArea2(r);
    }
    area2 += a;
    if (a > largestA) {
      largestA = a;
      largest = p;
    }
  }
  final inside = _insidePoint(largest!);
  final geo = <GeoPolygon>[
    for (final p in result)
      [
        for (final r in p) _toGeo(r, proj),
      ],
  ];
  return CommonArea(
    geo,
    area2 / 2 * _grid * _grid,
    inside: (lat: proj.lat(inside.$2 * _grid), lon: proj.lon(inside.$1 * _grid)),
    bounds: regionBounds(geo),
  );
}

/// Whether [a] and [b] share an area of at least [minAreaM2].
bool zonesOverlap(GeoRegion a, GeoRegion b) => !commonArea([a, b]).isEmpty;

/// Distance (m) from ([lat], [lon]) to [region]: 0 inside, else to the
/// nearest boundary point. Accurate near the region (local projection);
/// beyond ~100 km use a great-circle distance instead.
double distanceToRegionM(double lat, double lon, GeoRegion region) {
  final b = regionBounds(region);
  if (b == null) return double.infinity;
  final proj = _Proj((b.south + b.north) / 2, (b.west + b.east) / 2);
  final px = proj.x(lon), py = proj.y(lat);
  var inside = 0;
  var best = double.infinity;
  for (final p in region) {
    for (final ring in p) {
      final n = ring.length ~/ 2;
      for (var i = 0; i < n; i++) {
        final j = (i + 1) % n;
        final ax = proj.x(ring[2 * i + 1]), ay = proj.y(ring[2 * i]);
        final bx = proj.x(ring[2 * j + 1]), by = proj.y(ring[2 * j]);
        best = math.min(best, _segDist(px, py, ax, ay, bx, by));
        if ((ay <= py && by > py) || (by <= py && ay > py)) {
          if (ax + (py - ay) / (by - ay) * (bx - ax) > px) inside++;
        }
      }
    }
  }
  // Even-odd: independent of the rings' orientation.
  return inside.isOdd ? 0 : best;
}

/// Area (m²) of [region] (holes subtracted), in a local projection.
double regionAreaM2(GeoRegion region) {
  final b = regionBounds(region);
  if (b == null) return 0;
  final proj = _Proj((b.south + b.north) / 2, (b.west + b.east) / 2);
  var total = 0.0;
  for (final p in region) {
    for (var k = 0; k < p.length; k++) {
      final ring = p[k];
      final n = ring.length ~/ 2;
      var a = 0.0;
      for (var i = 0; i < n; i++) {
        final j = (i + 1) % n;
        a += proj.x(ring[2 * i + 1]) * proj.y(ring[2 * j]) - proj.x(ring[2 * j + 1]) * proj.y(ring[2 * i]);
      }
      total += k == 0 ? a.abs() / 2 : -a.abs() / 2;
    }
  }
  return total;
}

double _firstLon(GeoRegion z) {
  for (final p in z) {
    for (final r in p) {
      if (r.length >= 2) return r[1];
    }
  }
  return 0;
}

/// A zone of several polygons may have overlapping parts (several OSM
/// elements of one park): merged by intersecting the zone with itself, which
/// nodes the parts against each other. One polygon is taken as is.
List<_Poly> _normalise(List<_Poly> zone) {
  if (zone.length < 2) return zone;
  final all = [for (final p in zone) ...p];
  return _intersect2(all, all);
}

List<_Poly> _projectRegion(GeoRegion z, _Proj p) => [
      for (final poly in z)
        if (_projectPolygon(poly, p) case final rings when rings.isNotEmpty) rings,
    ];

Float64List _toGeo(_Ring r, _Proj p) {
  final n = r.length ~/ 2;
  final out = Float64List(n * 2);
  for (var i = 0; i < n; i++) {
    out[2 * i] = p.lat(r[2 * i + 1] * _grid);
    out[2 * i + 1] = p.lon(r[2 * i] * _grid);
  }
  return out;
}

double _segDist(double px, double py, double ax, double ay, double bx, double by) {
  final dx = bx - ax, dy = by - ay;
  final l2 = dx * dx + dy * dy;
  var t = l2 == 0 ? 0.0 : ((px - ax) * dx + (py - ay) * dy) / l2;
  t = t.clamp(0.0, 1.0);
  final ex = px - (ax + t * dx), ey = py - (ay + t * dy);
  return math.sqrt(ex * ex + ey * ey);
}

/// A point inside polygon [p] (grid units): its centroid when inside, else
/// the middle of the widest inside run of the horizontal line through it.
(double, double) _insidePoint(_Poly p) {
  final outer = p.first;
  final n = outer.length ~/ 2;
  var cx = 0.0, cy = 0.0, a = 0.0;
  for (var i = 0; i < n; i++) {
    final j = (i + 1) % n;
    final x0 = outer[2 * i].toDouble(), y0 = outer[2 * i + 1].toDouble();
    final x1 = outer[2 * j].toDouble(), y1 = outer[2 * j + 1].toDouble();
    final f = x0 * y1 - x1 * y0;
    a += f;
    cx += (x0 + x1) * f;
    cy += (y0 + y1) * f;
  }
  if (a == 0) return (outer[0].toDouble(), outer[1].toDouble());
  cx /= 3 * a;
  cy /= 3 * a;
  if (_polysWinding(p, cx, cy) != 0) return (cx, cy);
  // Scanline through the centroid (nudged off vertices).
  final y = cy + 0.37;
  final xs = <double>[];
  for (final r in p) {
    final m = r.length ~/ 2;
    for (var i = 0; i < m; i++) {
      final j = (i + 1) % m;
      final ay = r[2 * i + 1].toDouble(), by = r[2 * j + 1].toDouble();
      if ((ay <= y && by > y) || (by <= y && ay > y)) {
        final ax = r[2 * i].toDouble(), bx = r[2 * j].toDouble();
        xs.add(ax + (y - ay) / (by - ay) * (bx - ax));
      }
    }
  }
  xs.sort();
  var best = -1.0;
  (double, double) at = (outer[0].toDouble(), outer[1].toDouble());
  for (var i = 0; i + 1 < xs.length; i += 2) {
    final wdt = xs[i + 1] - xs[i];
    if (wdt > best) {
      best = wdt;
      at = ((xs[i] + xs[i + 1]) / 2, y);
    }
  }
  return at;
}

/// Smallest distance (m) between the boundaries of two disjoint regions.
/// Vertex-to-segment both ways; very large pairs are thinned (≈ 1 % error at
/// most, it is an estimate) to keep it under ~4 M distance computations.
double _gapM(List<_Poly> a, List<_Poly> b) {
  final ra = [for (final p in a) ...p], rb = [for (final p in b) ...p];
  int count(List<_Ring> rs) => rs.fold(0, (n, r) => n + r.length ~/ 2);
  final na = count(ra), nb = count(rb);
  if (na == 0 || nb == 0) return double.infinity;
  final stride = math.max(1, (na * nb / 4e6).ceil());
  double oneWay(List<_Ring> pts, List<_Ring> segs, int step) {
    var best = double.infinity;
    for (final r in pts) {
      final n = r.length ~/ 2;
      for (var i = 0; i < n; i += step) {
        final px = r[2 * i].toDouble(), py = r[2 * i + 1].toDouble();
        for (final s in segs) {
          final m = s.length ~/ 2;
          for (var k = 0; k < m; k++) {
            final l = (k + 1) % m;
            final d = _segDist(px, py, s[2 * k].toDouble(), s[2 * k + 1].toDouble(), s[2 * l].toDouble(),
                s[2 * l + 1].toDouble());
            if (d < best) best = d;
          }
        }
      }
    }
    return best;
  }

  final g = math.min(oneWay(ra, rb, stride), oneWay(rb, ra, stride));
  return g * _grid;
}
