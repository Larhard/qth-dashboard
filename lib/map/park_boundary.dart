/// Park boundaries from OpenStreetMap for the activation zone of park
/// programs (POTA, WWFF, ZLOTA parks): the Overpass query, the parser of its
/// JSON answer (ways and multipolygon relations: outer/inner member ways
/// joined into rings), the choice of the element that is THE park, and
/// simplification for drawing. Pure Dart (no Flutter), web-safe; the request
/// itself is made by `services/activation_zone_service.dart`.
///
/// Matching, in order (anything unclear draws nothing):
///  1. elements tagged with the reference code (`osmRefKeys` in
///     activation_zone.dart, e.g. `communication:amateur_radio:pota=US-0001`)
///     — all of them (a park may be mapped as several areas);
///  2. else the best-named element (`name`, `name:*`, `official_name`, …;
///     names stating different designations never match) that contains the
///     reference point — several equally good are ambiguous unless they are
///     one area mapped twice;
///  3. else the nearest such named element within [ZoneTuning.parkNameNearM].
/// The rules are refdata/park_match.dart, shared with the PC build of the
/// precomputed zones (docs/park-zones.md).
library;

import 'dart:convert';
import 'dart:math' as math;

import '../config/tuning.dart';
import '../refdata/park_match.dart';

export '../refdata/park_match.dart' show normaliseParkName, parkNamesMatch;

/// One polygon as interleaved `[lat0, lon0, lat1, lon1, …]` open rings.
class ParkPolygon {
  final List<double> outer;
  final List<List<double>> holes;
  const ParkPolygon(this.outer, [this.holes = const []]);

  int get pointCount => (outer.length + holes.fold<int>(0, (n, h) => n + h.length)) ~/ 2;
}

/// One way or relation of the answer, assembled into polygons.
class ParkElement {
  final String type;
  final int id;
  final Map<String, String> tags;
  final List<ParkPolygon> polygons;
  const ParkElement(this.type, this.id, this.tags, this.polygons);
}

class ParkMatch {
  final List<ParkPolygon> polygons;

  /// 'tag' or 'name'.
  final String how;

  /// e.g. `relation/123`.
  final List<String> osmIds;
  final String? name;
  const ParkMatch(this.polygons, this.how, this.osmIds, this.name);

  int get pointCount => polygons.fold(0, (n, p) => n + p.pointCount);
}

String _q(String s) => s.replaceAll(r'\', r'\\').replaceAll('"', r'\"');

String _c(double v) => v.toStringAsFixed(6);

/// Overpass QL: the areas containing the point, protected areas / parks near
/// it, and (with [refKey]) everything tagged with the reference code within
/// [tagSearchM]; full geometry (`out geom`).
String parkBoundaryQuery(
  double lat,
  double lon, {
  String? refKey,
  String? ref,
  int timeoutS = ZoneTuning.parkServerTimeoutS,
  int tagSearchM = ZoneTuning.parkTagSearchM,
  int nameNearM = ZoneTuning.parkNameNearM,
}) {
  final at = '${_c(lat)},${_c(lon)}';
  const park = r'[~"^(boundary|leisure)$"~"^(protected_area|national_park|nature_reserve|park)$"]';
  final b = StringBuffer('[out:json][timeout:$timeoutS];is_in($at)->.a;(')
    ..write('way(pivot.a)["name"]$park;rel(pivot.a)["name"]$park;')
    ..write('way(around:$nameNearM,$at)["name"]$park;rel(around:$nameNearM,$at)["name"]$park;');
  if (refKey != null && ref != null && ref.trim().isNotEmpty) {
    final k = _q(refKey);
    // Exact value, or one of a ';'-separated list (case-insensitive).
    final re = _q('(^|;) *${RegExp.escape(ref.trim())} *(;|\$)');
    b.write('way["$k"~"$re",i](around:$tagSearchM,$at);rel["$k"~"$re",i](around:$tagSearchM,$at);');
  }
  b.write(');out geom;');
  return b.toString();
}

/// Parses an Overpass `out geom` JSON answer into elements with polygons.
/// Ways must be closed; relations are assembled from their outer / inner
/// member ways (unclosable rings are dropped, holes go to the outer ring that
/// contains them). Elements without a polygon are left out.
/// Throws [FormatException] when [body] is not an Overpass JSON answer.
List<ParkElement> parseParkElements(String body) {
  final Object? j;
  try {
    j = jsonDecode(body);
  } catch (e) {
    throw FormatException('park boundary: not JSON ($e)');
  }
  if (j is! Map || j['elements'] is! List) throw const FormatException('park boundary: no elements');
  final out = <ParkElement>[];
  for (final e in j['elements'] as List) {
    if (e is! Map) continue;
    final type = e['type'], id = e['id'];
    if (type is! String || id is! num) continue;
    final tags = <String, String>{
      if (e['tags'] case final Map t)
        for (final x in t.entries)
          if (x.key is String && x.value is String) x.key as String: x.value as String,
    };
    List<ParkPolygon> polys;
    if (type == 'way') {
      final g = _geom(e['geometry']);
      polys = g != null && g.length >= 8 && _closed(g) ? [ParkPolygon(_open(g))] : const [];
    } else if (type == 'relation') {
      final outers = <List<double>>[], inners = <List<double>>[];
      for (final m in (e['members'] as List?) ?? const []) {
        if (m is! Map || m['type'] != 'way') continue;
        final g = _geom(m['geometry']);
        if (g == null || g.length < 4) continue;
        (m['role'] == 'inner' ? inners : outers).add(g);
      }
      polys = assembleMultipolygon(outers, inners);
    } else {
      continue;
    }
    if (polys.isNotEmpty) out.add(ParkElement(type, id.toInt(), tags, polys));
  }
  return out;
}

List<double>? _geom(Object? g) {
  if (g is! List) return null;
  final r = <double>[];
  for (final p in g) {
    if (p is! Map) return null; // a member partly outside the answer: unusable
    final lat = p['lat'], lon = p['lon'];
    if (lat is! num || lon is! num) return null;
    r
      ..add(lat.toDouble())
      ..add(lon.toDouble());
  }
  return r;
}

bool _closed(List<double> g) => g[0] == g[g.length - 2] && g[1] == g[g.length - 1];

/// Without the repeated last point.
List<double> _open(List<double> g) => _closed(g) ? g.sublist(0, g.length - 2) : g;

/// Joins way pieces (interleaved lat/lon) into closed rings by shared end
/// points; pieces that cannot be closed are dropped. Rings are returned open.
List<List<double>> joinRings(List<List<double>> pieces) {
  String key(List<double> g, bool end) =>
      end ? '${g[g.length - 2]},${g[g.length - 1]}' : '${g[0]},${g[1]}';
  final rings = <List<double>>[];
  final open = <List<double>?>[];
  for (final p in pieces) {
    if (p.length < 4) continue;
    if (p.length >= 8 && _closed(p)) {
      rings.add(_open(p));
    } else {
      open.add(p);
    }
  }
  // Endpoint → indices of open pieces touching it.
  final at = <String, List<int>>{};
  for (var i = 0; i < open.length; i++) {
    at.putIfAbsent(key(open[i]!, false), () => []).add(i);
    at.putIfAbsent(key(open[i]!, true), () => []).add(i);
  }
  for (var i = 0; i < open.length; i++) {
    final first = open[i];
    if (first == null) continue;
    open[i] = null;
    final ring = List<double>.of(first);
    final startKey = key(ring, false);
    var ok = false;
    for (var guard = 0; guard <= open.length; guard++) {
      final endKey = key(ring, true);
      if (endKey == startKey && ring.length >= 8) {
        ok = true;
        break;
      }
      int? next;
      for (final j in at[endKey] ?? const <int>[]) {
        if (open[j] != null) {
          next = j;
          break;
        }
      }
      if (next == null) break;
      var piece = open[next]!;
      open[next] = null;
      if (key(piece, false) != endKey) piece = _reversed(piece);
      ring.addAll(piece.sublist(2));
    }
    if (ok) rings.add(_open(ring));
  }
  return rings;
}

List<double> _reversed(List<double> g) {
  final r = List<double>.filled(g.length, 0);
  for (var i = 0; i < g.length; i += 2) {
    r[g.length - 2 - i] = g[i];
    r[g.length - 1 - i] = g[i + 1];
  }
  return r;
}

/// Multipolygon assembly: outer and inner pieces joined into rings; each hole
/// is attached to the outer ring that contains it (dropped if none does).
List<ParkPolygon> assembleMultipolygon(List<List<double>> outerPieces, List<List<double>> innerPieces) {
  final outers = joinRings(outerPieces);
  final holes = <List<List<double>>>[for (final _ in outers) []];
  for (final h in joinRings(innerPieces)) {
    for (var i = 0; i < outers.length; i++) {
      if (pointInRing(h[0], h[1], outers[i])) {
        holes[i].add(h);
        break;
      }
    }
  }
  return [for (var i = 0; i < outers.length; i++) ParkPolygon(outers[i], holes[i])];
}

/// Even-odd test of ([lat], [lon]) against an open interleaved ring.
bool pointInRing(double lat, double lon, List<double> ring) {
  var inside = false;
  final n = ring.length ~/ 2;
  for (var i = 0, j = n - 1; i < n; j = i++) {
    final yi = ring[2 * i], xi = ring[2 * i + 1], yj = ring[2 * j], xj = ring[2 * j + 1];
    if ((yi > lat) != (yj > lat) && lon < (xj - xi) * (lat - yi) / (yj - yi) + xi) inside = !inside;
  }
  return inside;
}

/// Inside the outer ring and not in a hole.
bool polygonContains(ParkPolygon p, double lat, double lon) =>
    pointInRing(lat, lon, p.outer) && !p.holes.any((h) => pointInRing(lat, lon, h));

/// Shortest distance (m) from the point to any ring edge of [polys].
double distanceToBoundaryM(List<ParkPolygon> polys, double lat, double lon) {
  final kx = 111320 * math.cos(lat * math.pi / 180), ky = 110574.0;
  var best = double.infinity;
  void ring(List<double> r) {
    final n = r.length ~/ 2;
    for (var i = 0, j = n - 1; i < n; j = i++) {
      final ax = (r[2 * j + 1] - lon) * kx, ay = (r[2 * j] - lat) * ky;
      final bx = (r[2 * i + 1] - lon) * kx, by = (r[2 * i] - lat) * ky;
      final dx = bx - ax, dy = by - ay;
      final len2 = dx * dx + dy * dy;
      final t = len2 == 0 ? 0.0 : (-(ax * dx + ay * dy) / len2).clamp(0.0, 1.0);
      final px = ax + t * dx, py = ay + t * dy;
      best = math.min(best, math.sqrt(px * px + py * py));
    }
  }

  for (final p in polys) {
    ring(p.outer);
    p.holes.forEach(ring);
  }
  return best;
}

bool _tagMatches(ParkElement e, String key, String ref) {
  final v = e.tags[key];
  if (v == null) return false;
  final r = ref.trim().toUpperCase();
  return v.split(';').any((x) => x.trim().toUpperCase() == r);
}

/// Picks the park of reference [ref] named [name] at ([lat], [lon]) from
/// [elements] (see the library doc; the rules are the shared matcher
/// [chooseZoneCandidate] of refdata/park_match.dart, also used by the PC
/// build of the precomputed zones), or null when none matches or the match
/// is ambiguous.
ParkMatch? chooseParkBoundary(
  List<ParkElement> elements, {
  required double lat,
  required double lon,
  required String ref,
  required String name,
  String? refKey,
  double nameNearM = ZoneTuning.parkNameNearM + 0.0,
}) {
  // Overpass may list an element twice (in several input sets).
  final seen = <String>{};
  final els = [
    for (final e in elements)
      if (seen.add('${e.type}/${e.id}')) e,
  ];
  final v = chooseZoneCandidate<ParkElement>(
    els,
    refName: name,
    tagged: (e) => refKey != null && _tagMatches(e, refKey, ref),
    names: (e) => parkNamesOf(e.tags),
    contains: (e) => e.polygons.any((p) => polygonContains(p, lat, lon)),
    distanceM: (e) => distanceToBoundaryM(e.polygons, lat, lon),
    nameNearM: nameNearM,
    designations: (e) => parkTagDesignations(e.tags),
    rank: (e) => parkElementRank(e.type, e.tags),
    sameShape: (a, b) => parkShapesAlike(a.polygons, b.polygons),
  );
  if (!v.matched) return null;
  final how = v.kind == ZoneVerdictKind.tag ? 'tag' : 'name';
  return ParkMatch([for (final e in v.picked) ...e.polygons], how, [for (final e in v.picked) '${e.type}/${e.id}'],
      v.picked.first.tags['name']);
}

/// The same area mapped twice (a way and a relation, a park and a reserve
/// with one outline): areas within 2 % and bounding boxes within
/// max(30 m, 1 % of the extent) on every side.
bool parkShapesAlike(List<ParkPolygon> a, List<ParkPolygon> b) {
  final x = _shapeStats(a), y = _shapeStats(b);
  if (x == null || y == null) return false;
  final big = math.max(x.area, y.area);
  if (big <= 0 || (x.area - y.area).abs() > 0.02 * big) return false;
  final ky = 110574.0, kx = 111320 * math.cos((x.s + x.n) / 2 * math.pi / 180);
  final extent = math.max((x.n - x.s) * ky, (x.e - x.w) * kx);
  final tol = math.max(30, 0.01 * extent);
  return ((x.s - y.s) * ky).abs() <= tol &&
      ((x.n - y.n) * ky).abs() <= tol &&
      ((x.w - y.w) * kx).abs() <= tol &&
      ((x.e - y.e) * kx).abs() <= tol;
}

({double area, double s, double w, double n, double e})? _shapeStats(List<ParkPolygon> polys) {
  var s = 90.0, n = -90.0, w = 180.0, e = -180.0;
  for (final p in polys) {
    for (var i = 0; i + 1 < p.outer.length; i += 2) {
      s = math.min(s, p.outer[i]);
      n = math.max(n, p.outer[i]);
      w = math.min(w, p.outer[i + 1]);
      e = math.max(e, p.outer[i + 1]);
    }
  }
  if (s > n) return null;
  final ky = 110574.0, kx = 111320 * math.cos((s + n) / 2 * math.pi / 180);
  double ringArea(List<double> r) {
    var a2 = 0.0;
    final c = r.length ~/ 2;
    for (var i = 0; i < c; i++) {
      final j = (i + 1) % c;
      a2 += (r[2 * i + 1] - w) * kx * (r[2 * j] - s) * ky - (r[2 * j + 1] - w) * kx * (r[2 * i] - s) * ky;
    }
    return a2.abs() / 2;
  }

  var area = 0.0;
  for (final p in polys) {
    area += ringArea(p.outer);
    for (final h in p.holes) {
      area -= ringArea(h);
    }
  }
  return (area: area, s: s, w: w, n: n, e: e);
}

/// Douglas–Peucker on an open ring (local metres), keeping at least a
/// triangle; null when the ring collapses.
List<double>? simplifyRing(List<double> ring, double tolM) {
  final n = ring.length ~/ 2;
  if (n < 3) return null;
  if (n <= 4 || tolM <= 0) return ring;
  final lat0 = ring[0];
  final kx = 111320 * math.cos(lat0 * math.pi / 180), ky = 110574.0;
  double x(int i) => ring[2 * (i % n) + 1] * kx;
  double y(int i) => ring[2 * (i % n)] * ky;
  final keep = List<bool>.filled(n + 1, false)
    ..[0] = true
    ..[n] = true; // index n = the first point again (closed)
  final stack = <(int, int)>[(0, n)];
  final tol2 = tolM * tolM;
  while (stack.isNotEmpty) {
    final (a, b) = stack.removeLast();
    if (b - a < 2) continue;
    final ax = x(a), ay = y(a), dx = x(b) - ax, dy = y(b) - ay;
    final len2 = dx * dx + dy * dy;
    var best = -1.0;
    var bi = -1;
    for (var i = a + 1; i < b; i++) {
      final px = x(i) - ax, py = y(i) - ay;
      double d2;
      if (len2 == 0) {
        d2 = px * px + py * py;
      } else {
        final t = ((px * dx + py * dy) / len2).clamp(0.0, 1.0);
        final ex = px - t * dx, ey = py - t * dy;
        d2 = ex * ex + ey * ey;
      }
      if (d2 > best) {
        best = d2;
        bi = i;
      }
    }
    if (best > tol2) {
      keep[bi] = true;
      stack
        ..add((a, bi))
        ..add((bi, b));
    }
  }
  final out = <double>[];
  for (var i = 0; i < n; i++) {
    if (keep[i]) out.addAll([ring[2 * i], ring[2 * i + 1]]);
  }
  return out.length >= 6 ? out : null;
}

/// Simplifies for drawing: [ZoneTuning.parkSimplifyM], doubled until at most
/// [maxPoints] points remain. Collapsed rings (and polygons) are dropped.
List<ParkPolygon> simplifyParkPolygons(List<ParkPolygon> polys,
    {double tolM = ZoneTuning.parkSimplifyM, int maxPoints = ZoneTuning.parkMaxPoints}) {
  var tol = tolM;
  while (true) {
    final out = <ParkPolygon>[];
    for (final p in polys) {
      final o = simplifyRing(p.outer, tol);
      if (o == null) continue;
      out.add(ParkPolygon(o, [
        for (final h in p.holes)
          if (simplifyRing(h, tol) case final s?) s,
      ]));
    }
    final count = out.fold<int>(0, (n, p) => n + p.pointCount);
    if (count <= maxPoints || tol > 100000) return out;
    tol *= 2;
  }
}

/// Parse + choose + simplify in one call (run it off the UI thread for big
/// answers). Null when nothing matches.
ParkMatch? parkBoundaryFromOverpass(
  String body, {
  required double lat,
  required double lon,
  required String ref,
  required String name,
  String? refKey,
}) {
  final m = chooseParkBoundary(parseParkElements(body), lat: lat, lon: lon, ref: ref, name: name, refKey: refKey);
  if (m == null) return null;
  final s = simplifyParkPolygons(m.polygons);
  return s.isEmpty ? null : ParkMatch(s, m.how, m.osmIds, m.name);
}
