// Park and lake activation zones from OpenStreetMap — the processing core of
// tool/park_zones/build_park_zones.dart (see docs/park-zones.md): reference
// loading, the OSM candidate scan (spatial grid), matching
// (lib/refdata/park_match.dart), lake bands (buffer step), geometry
// simplification, chunking, regions, the index and publishing.
//
// Bare-Dart (no Flutter, no `pub get`): dart: imports and RELATIVE imports of
// pure-Dart app files only, so it runs on the PC, in Docker and in tests.

import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import '../../lib/config/tuning.dart';
import '../../lib/map/park_boundary.dart'
    show ParkElement, ParkPolygon, distanceToBoundaryM, parkShapesAlike, polygonContains, simplifyRing;
import '../../lib/models/poi_category.dart';
import '../../lib/refdata/activation_rules.dart';
import '../../lib/refdata/park_match.dart';
import '../../lib/refdata/park_zones.dart';
import '../../lib/refdata/playground_packs.dart';
import '../src/digest.dart';
import 'countries.dart';

/// Bumped when the matching or geometry algorithm changes (recorded in the
/// index; a changed algorithm changes the content and so the version).
const parkZonesAlgo = 2;

const osmAttribution = '© OpenStreetMap contributors, ODbL 1.0 (https://www.openstreetmap.org/copyright)';

/// OSM key carrying a program's reference codes (`communication:amateur_radio:pota`).
String osmRefKeyFor(String programId) => 'communication:amateur_radio:$programId';

/// Values of `boundary` / `leisure` that make an element a park candidate
/// (the same set as the app's live Overpass query).
const parkTagValues = {'protected_area', 'national_park', 'nature_reserve', 'park'};

class ParkZoneParams {
  /// Douglas–Peucker tolerance (m) for small parks.
  final double baseTolM;

  /// Larger parks: this fraction of the extent (bbox diagonal), up to [maxRelTolM].
  final double relTol;
  final double maxRelTolM;

  /// Points per reference; the tolerance grows ×1.5 until the shape fits.
  final int maxPoints;

  /// Holes smaller than max([minHoleM2], [minHoleFrac] × the part) are dropped.
  final double minHoleM2;
  final double minHoleFrac;

  /// Parts smaller than this are dropped (the largest part is always kept).
  final double minPartM2;

  /// Tagged elements count within this distance (m) of the reference point.
  final int tagSearchM;

  /// A park found by name must contain the point or come within this (m).
  final int nameNearM;

  final int scale;
  final int chunkMaxRefs;
  final int chunkMaxBytes;

  const ParkZoneParams({
    this.baseTolM = 15,
    this.relTol = 0.0005,
    this.maxRelTolM = 60,
    this.maxPoints = 5000,
    this.minHoleM2 = 2000,
    this.minHoleFrac = 0.002,
    this.minPartM2 = 1000,
    this.tagSearchM = ZoneTuning.parkTagSearchM,
    this.nameNearM = ZoneTuning.parkNameNearM,
    this.scale = 100000,
    this.chunkMaxRefs = 1500,
    this.chunkMaxBytes = 300000,
  });

  Map<String, Object> toJson() => {
        'baseTolM': baseTolM,
        'relTol': relTol,
        'maxRelTolM': maxRelTolM,
        'maxPoints': maxPoints,
        'minHoleM2': minHoleM2,
        'minHoleFrac': minHoleFrac,
        'minPartM2': minPartM2,
        'tagSearchM': tagSearchM,
        'nameNearM': nameNearM,
        'chunkMaxRefs': chunkMaxRefs,
        'chunkMaxBytes': chunkMaxBytes,
      };
}

// ── References ───────────────────────────────────────────────────────────────

/// Park: inside the boundary. Lake: within [RefPoint.zoneM] of the water.
enum ZoneRefKind { park, lake }

class RefPoint {
  final String program;
  final String ref;
  final String name;
  final double lat;
  final double lon;

  /// Last TSV column (POTA: location `US-ME,US-NH`).
  final String extra;

  ZoneRefKind kind = ZoneRefKind.park;

  /// Lakes: band width (m) around the water.
  int zoneM = 0;

  /// ISO country (from the POTA location, else the nearest POTA reference).
  String country = '';

  final tagCands = <ParkElement>[];
  final cands = <ParkElement>[];

  RefPoint(this.program, this.ref, this.name, this.lat, this.lon, this.extra);

  @override
  String toString() => '$program:$ref';
}

/// Rows of an `assets/refs/<program>.tsv` table (header line skipped).
List<RefPoint> parseRefsTsv(String program, String text) {
  final out = <RefPoint>[];
  for (final line in const LineSplitter().convert(text)) {
    if (line.isEmpty || line.startsWith('#')) continue;
    final c = line.split('\t');
    if (c.length < 4) continue;
    final lat = double.tryParse(c[2]), lon = double.tryParse(c[3]);
    if (lat == null || lon == null || lat.abs() > 90 || lon.abs() > 180) continue;
    if (lat == 0 && lon == 0) continue;
    out.add(RefPoint(program, normaliseParkRef(c[0]), c[1].trim(), lat, lon, c.length > 7 ? c[7].trim() : ''));
  }
  return out;
}

/// The zone kind of [ref] from the rule table: park for `insideArea`, lake
/// for "within N m of the water's edge" (`radius`, not from the point);
/// null for anything else.
({ZoneRefKind kind, int zoneM})? zoneKindOf(PoiCategory c, String ref) {
  final r = ruleFor(c, ref);
  if (r == null) return null;
  if (r.zone == ZoneKind.insideArea) return (kind: ZoneRefKind.park, zoneM: 0);
  if (r.zone == ZoneKind.radius && !r.zoneFromPoint && r.zoneMeters > 0) {
    return (kind: ZoneRefKind.lake, zoneM: r.zoneMeters);
  }
  return null;
}

/// Keeps the park and lake references of [tables] (program id → TSV
/// text); sorted by program then ref, de-duplicated.
List<RefPoint> zoneRefsFromTables(Map<String, String> tables) {
  final out = <RefPoint>[];
  for (final e in tables.entries) {
    final c = PoiCategory.byId(e.key);
    if (c == null || !c.isReference) continue;
    final seen = <String>{};
    for (final r in parseRefsTsv(e.key, e.value)) {
      final k = zoneKindOf(c, r.ref);
      if (k == null || !seen.add(r.ref)) continue;
      r
        ..kind = k.kind
        ..zoneM = k.zoneM;
      out.add(r);
    }
  }
  out.sort((a, b) {
    final p = a.program.compareTo(b.program);
    return p != 0 ? p : a.ref.compareTo(b.ref);
  });
  return out;
}

/// ISO code of a POTA location (`US-ME,US-NH` → `US`), '' if none.
String countryOfPotaLocation(String loc) {
  final first = loc.split(',').first.trim();
  final d = first.indexOf('-');
  final cc = (d > 0 ? first.substring(0, d) : first).toUpperCase();
  return RegExp(r'^[A-Z]{2}$').hasMatch(cc) ? cc : '';
}

/// Sets [RefPoint.country]: POTA from its location column; everything else
/// from the nearest POTA reference (within [maxKm]) of [pota].
void assignCountries(List<RefPoint> refs, List<RefPoint> pota, {double maxKm = 500}) {
  final grid = _PointGrid(1.0);
  for (final p in pota) {
    p.country = countryOfPotaLocation(p.extra);
    if (p.country.isNotEmpty) grid.add(p);
  }
  for (final r in refs) {
    if (r.program == 'pota') {
      r.country = countryOfPotaLocation(r.extra);
      if (r.country.isNotEmpty) continue;
    }
    RefPoint? best;
    var bestD = double.infinity;
    int? foundAt;
    final maxRing = (maxKm / 100).ceil() + 1;
    for (var ring = 0; ring <= maxRing; ring++) {
      for (final p in grid.ring(r.lat, r.lon, ring)) {
        final d = _approxDistM(r.lat, r.lon, p.lat, p.lon);
        if (d < bestD || (d == bestD && best != null && p.ref.compareTo(best.ref) < 0)) {
          bestD = d;
          best = p;
        }
      }
      // One more ring after the first hit can still hold a nearer point
      // (approximate at high latitudes; good enough for a country).
      if (best != null) foundAt ??= ring;
      if (foundAt != null && ring > foundAt) break;
    }
    r.country = best != null && bestD <= maxKm * 1000 ? best.country : '';
  }
}

double _approxDistM(double lat1, double lon1, double lat2, double lon2) {
  final kx = 111320 * math.cos((lat1 + lat2) / 2 * math.pi / 180);
  var dLon = (lon2 - lon1).abs();
  if (dLon > 180) dLon = 360 - dLon;
  final dx = dLon * kx, dy = (lat2 - lat1) * 110574;
  return math.sqrt(dx * dx + dy * dy);
}

/// Points in square cells of [cellDeg] degrees; longitude wraps at ±180.
class _PointGrid {
  final double cellDeg;
  final int _lonCells;
  final _cells = <int, List<RefPoint>>{};
  _PointGrid(this.cellDeg) : _lonCells = (360 / cellDeg).round();

  bool get isEmpty => _cells.isEmpty;

  int _latIdx(double lat) => ((lat + 90) / cellDeg).floor();
  int _lonIdx(double lon) => (((lon + 180) / cellDeg).floor()) % _lonCells;
  int _key(int la, int lo) => la * 100000 + lo;

  void add(RefPoint p) => _cells.putIfAbsent(_key(_latIdx(p.lat), _lonIdx(p.lon)), () => []).add(p);

  /// Points in the cells at Chebyshev distance exactly [k] from the cell of the point.
  Iterable<RefPoint> ring(double lat, double lon, int k) sync* {
    final la0 = _latIdx(lat), lo0 = _lonIdx(lon);
    for (var dla = -k; dla <= k; dla++) {
      for (var dlo = -k; dlo <= k; dlo++) {
        if (dla.abs() != k && dlo.abs() != k) continue;
        final c = _cells[_key(la0 + dla, (lo0 + dlo) % _lonCells)];
        if (c != null) yield* c;
      }
    }
  }

  /// Points in cells overlapping the box (west may be > east across ±180).
  Iterable<RefPoint> box(double s, double w, double n, double e) sync* {
    final la0 = _latIdx(math.max(-90, s)), la1 = _latIdx(math.min(89.999999, n));
    int lo0, nLo;
    if (e - w >= 360) {
      lo0 = 0;
      nLo = _lonCells;
    } else {
      lo0 = _lonIdx(w);
      final lo1 = _lonIdx(e);
      nLo = ((lo1 - lo0) % _lonCells) + 1;
    }
    for (var la = la0; la <= la1; la++) {
      for (var i = 0; i < nLo; i++) {
        final c = _cells[_key(la, (lo0 + i) % _lonCells)];
        if (c != null) yield* c;
      }
    }
  }
}

// ── OSM scan ─────────────────────────────────────────────────────────────────

bool _keepTag(String k) =>
    isParkNameKey(k) ||
    k == 'boundary' ||
    k == 'leisure' ||
    k == 'natural' ||
    k == 'water' ||
    k == 'waterway' ||
    k == 'landuse' ||
    isParkDesignationKey(k) ||
    k.startsWith('communication:amateur_radio:');

/// Water body: natural=water (any water=*, lagoons included), natural=bay,
/// landuse=reservoir, waterway=riverbank.
bool isWaterElement(Map<String, String> t) =>
    t['natural'] == 'water' ||
    t['natural'] == 'bay' ||
    t['landuse'] == 'reservoir' ||
    t['waterway'] == 'riverbank' ||
    t.containsKey('water');

/// A bay: its outline is the coast plus a closing line drawn across open
/// water, so it is matched by containment only when no other water body
/// contains the point (a harbour basin, a lagoon mapped as water).
/// osmium exports only closed ways and multipolygons as areas, so an
/// unclosed bay way never reaches the matcher.
bool isBroadWater(Map<String, String> t) => t['natural'] == 'bay';

/// Rivers and canals are matched by name only, never just because the
/// reference point lies in them.
const riverWaterValues = {'river', 'canal', 'stream', 'ditch', 'drain', 'stream_pool', 'rapids', 'moat'};

bool isContainableWater(Map<String, String> t) =>
    isWaterElement(t) && t['waterway'] != 'riverbank' && !riverWaterValues.contains(t['water']);

/// Park candidate: boundary/leisure in [parkTagValues] with a name.
bool isParkElement(Map<String, String> t) =>
    (parkTagValues.contains(t['boundary']) || parkTagValues.contains(t['leisure'])) &&
    (t['name'] ?? '').trim().isNotEmpty;

/// Collects, for each reference, the OSM elements that could be its zone:
/// elements tagged with its code (within [ParkZoneParams.tagSearchM]);
/// parks: named parks matching its name whose bounding box comes within
/// [ParkZoneParams.nameNearM]; lakes: water bodies whose bounding box
/// contains the point, and named ones matching within nameNearM. Only those
/// elements are kept in memory.
///
/// Per line: the small `properties` object is decoded first; the bounding
/// box is read straight from the coordinate bytes; the geometry is decoded
/// only when a reference is near (one grid lookup, never a scan of all
/// references).
class ParkScanner {
  final List<RefPoint> refs;
  final ParkZoneParams params;
  final _parks = _PointGrid(0.25);
  final _lakes = _PointGrid(0.25);
  final _byKey = <String, Map<String, RefPoint>>{}; // osm key → ref → point
  final Set<String> _programs;

  int lines = 0, relevant = 0, decoded = 0, kept = 0, tagFar = 0, keptPoints = 0;

  ParkScanner(this.refs, {this.params = const ParkZoneParams()}) : _programs = {for (final r in refs) r.program} {
    for (final r in refs) {
      (r.kind == ZoneRefKind.lake ? _lakes : _parks).add(r);
      _byKey.putIfAbsent(osmRefKeyFor(r.program), () => {})[r.ref] = r;
    }
  }

  bool get hasParks => !_parks.isEmpty;
  bool get hasLakes => !_lakes.isEmpty;

  /// OSM keys carrying reference codes of the programs in scope.
  List<String> get osmRefKeys => [for (final p in _programs.toList()..sort()) osmRefKeyFor(p)];

  static final _propsKey = utf8.encode('"properties":');
  static final _coordsKey = utf8.encode('"coordinates":');

  /// One line of `osmium export -f geojsonseq -a type,id` (text form).
  void addLine(String line) => addLineBytes(Uint8List.fromList(utf8.encode(line)));

  /// One line as bytes (may be a view into a larger buffer; not kept).
  void addLineBytes(Uint8List b) {
    lines++;
    var start = 0, end = b.length;
    while (start < end && (b[start] == 0x1E || b[start] == 0x20)) {
      start++;
    }
    while (end > start && (b[end - 1] == 0x0A || b[end - 1] == 0x0D || b[end - 1] == 0x20)) {
      end--;
    }
    if (end - start < 20) return;
    final p = _lastIndexOf(b, _propsKey, start, end);
    if (p < 0 || b[end - 1] != 0x7D) return;
    final Object? props;
    try {
      props = jsonDecode(utf8.decode(Uint8List.sublistView(b, p + _propsKey.length, end - 1)));
    } on FormatException {
      return;
    }
    if (props is! Map) return;
    final type = props['@type'], id = props['@id'];
    if (type is! String || id is! num) return;
    final tags = <String, String>{
      for (final e in props.entries)
        if (e.key is String && e.value is String && _keepTag(e.key as String)) e.key as String: e.value as String,
    };
    final park = hasParks && isParkElement(tags);
    final water = hasLakes && isWaterElement(tags);
    final tagged = <RefPoint>[];
    for (final e in tags.entries) {
      final m = _byKey[e.key];
      if (m == null) continue;
      for (final v in e.value.split(';')) {
        final r = m[normaliseParkRef(v)];
        if (r != null && !tagged.contains(r)) tagged.add(r);
      }
    }
    if (!park && !water && tagged.isEmpty) return;
    relevant++;
    final c = _indexOf(b, _coordsKey, start, p);
    if (c < 0) return;
    final bb = _bboxOfNumbers(b, c + _coordsKey.length, p);
    if (bb == null) return;
    // Who could use it? (cheap: bbox only)
    final nearM = params.nameNearM.toDouble();
    final dLat = nearM / 110574;
    final cosLat = math.cos(math.min(89.0, math.max(bb.s.abs(), bb.n.abs())) * math.pi / 180);
    final dLon = math.min(180.0, nearM / (111320 * cosLat));
    bool inBox(RefPoint r) =>
        r.lat >= bb.s - dLat && r.lat <= bb.n + dLat && _lonIn(r.lon, bb.w - dLon, bb.e + dLon);
    final near = <RefPoint>[
      if (park)
        for (final r in _parks.box(bb.s - dLat, bb.w - dLon, bb.n + dLat, bb.e + dLon))
          if (inBox(r)) r,
      if (water)
        for (final r in _lakes.box(bb.s - dLat, bb.w - dLon, bb.n + dLat, bb.e + dLon))
          if (inBox(r)) r,
    ];
    if (near.isEmpty && tagged.isEmpty) return;
    final names = parkNamesOf(tags).toList();
    final containable = water && isContainableWater(tags);
    final des = near.isEmpty ? TagDesignations.none : parkTagDesignations(tags);
    final named = <RefPoint>[
      for (final r in near)
        if (names.any((n) => parkNameScore(n, r.name, tagDesignations: des) > 0)) r,
    ];
    final inside = <RefPoint>[
      if (containable)
        for (final r in near)
          if (r.kind == ZoneRefKind.lake &&
              r.lat >= bb.s && r.lat <= bb.n && _lonIn(r.lon, bb.w, bb.e) && !named.contains(r))
            r,
    ];
    if (tagged.isEmpty && named.isEmpty && inside.isEmpty) return;
    // Decode the geometry.
    final Object? g;
    try {
      g = (jsonDecode(utf8.decode(Uint8List.sublistView(b, start, end))) as Map)['geometry'];
    } catch (_) {
      return;
    }
    decoded++;
    final polys = polygonsFromGeoJson(g);
    if (polys.isEmpty) return;
    final el = ParkElement(type, id.toInt(), tags, polys);
    var keep = false;
    for (final r in tagged) {
      if (_within(polys, bb, r.lat, r.lon, params.tagSearchM.toDouble())) {
        r.tagCands.add(el);
        keep = true;
      } else {
        tagFar++;
      }
    }
    for (final r in named) {
      r.cands.add(el);
      keep = true;
    }
    for (final r in inside) {
      if (polys.any((q) => polygonContains(q, r.lat, r.lon))) {
        r.cands.add(el);
        keep = true;
      }
    }
    if (keep) {
      kept++;
      keptPoints += polys.fold(0, (n, p) => n + p.pointCount);
    }
  }
}

int _lastIndexOf(Uint8List b, List<int> pat, int start, int end) {
  outer:
  for (var i = end - pat.length; i >= start; i--) {
    for (var k = 0; k < pat.length; k++) {
      if (b[i + k] != pat[k]) continue outer;
    }
    return i;
  }
  return -1;
}

int _indexOf(Uint8List b, List<int> pat, int start, int end) {
  outer:
  for (var i = start; i <= end - pat.length; i++) {
    for (var k = 0; k < pat.length; k++) {
      if (b[i + k] != pat[k]) continue outer;
    }
    return i;
  }
  return -1;
}

/// Bounding box of the numbers in b[from, to) read as lon, lat pairs.
_BBox? _bboxOfNumbers(Uint8List b, int from, int to) {
  var s = 90.0, n = -90.0, w = 180.0, e = -180.0;
  var isLat = false, count = 0;
  var i = from;
  while (i < to) {
    final c = b[i];
    if (c == 0x2D || (c >= 0x30 && c <= 0x39)) {
      final st = i;
      var neg = false;
      if (c == 0x2D) {
        neg = true;
        i++;
      }
      var v = 0.0;
      while (i < to && b[i] >= 0x30 && b[i] <= 0x39) {
        v = v * 10 + (b[i] - 0x30);
        i++;
      }
      if (i < to && b[i] == 0x2E) {
        i++;
        var f = 0.1;
        while (i < to && b[i] >= 0x30 && b[i] <= 0x39) {
          v += (b[i] - 0x30) * f;
          f /= 10;
          i++;
        }
      }
      if (i < to && (b[i] == 0x65 || b[i] == 0x45)) {
        i++;
        while (i < to && (b[i] == 0x2B || b[i] == 0x2D || (b[i] >= 0x30 && b[i] <= 0x39))) {
          i++;
        }
        v = double.parse(String.fromCharCodes(b, st, i)).abs();
      }
      if (neg) v = -v;
      if (isLat) {
        if (v < s) s = v;
        if (v > n) n = v;
      } else {
        if (v < w) w = v;
        if (v > e) e = v;
      }
      isLat = !isLat;
      count++;
    } else {
      i++;
    }
  }
  if (count < 6 || s > n || w > e) return null;
  // Bounding box is approximate (fast float parse): widen by ~1 m.
  return (s: s - 1e-5, w: w - 1e-5, n: n + 1e-5, e: e + 1e-5);
}

bool _lonIn(double lon, double w, double e) {
  if (e - w >= 360) return true;
  double norm(double x) => ((x + 180) % 360 + 360) % 360 - 180;
  final a = norm(w), b = norm(e), x = norm(lon);
  return a <= b ? x >= a && x <= b : x >= a || x <= b;
}

typedef _BBox = ({double s, double w, double n, double e});

_BBox _bbox(List<ParkPolygon> polys) {
  var s = 90.0, n = -90.0, w = 180.0, e = -180.0;
  for (final p in polys) {
    final r = p.outer;
    for (var i = 0; i < r.length; i += 2) {
      s = math.min(s, r[i]);
      n = math.max(n, r[i]);
      w = math.min(w, r[i + 1]);
      e = math.max(e, r[i + 1]);
    }
  }
  return (s: s, w: w, n: n, e: e);
}

bool _within(List<ParkPolygon> polys, _BBox bb, double lat, double lon, double m) {
  final dLat = m / 110574;
  if (lat < bb.s - dLat || lat > bb.n + dLat) return false;
  if (polys.any((p) => polygonContains(p, lat, lon))) return true;
  return distanceToBoundaryM(polys, lat, lon) <= m;
}

/// GeoJSON Polygon / MultiPolygon → polygons with open interleaved
/// `[lat, lon, …]` rings (Float64List). Rings with fewer than 3 points are
/// dropped; a polygon without its outer ring is dropped.
List<ParkPolygon> polygonsFromGeoJson(Object? g) {
  if (g is! Map) return const [];
  final c = g['coordinates'];
  if (c is! List) return const [];
  final List polys;
  if (g['type'] == 'Polygon') {
    polys = [c];
  } else if (g['type'] == 'MultiPolygon') {
    polys = c;
  } else {
    return const [];
  }
  final out = <ParkPolygon>[];
  for (final p in polys) {
    if (p is! List || p.isEmpty) continue;
    final outer = _ringOf(p[0]);
    if (outer == null) continue;
    out.add(ParkPolygon(outer, [
      for (var k = 1; k < p.length; k++)
        if (_ringOf(p[k]) case final h?) h,
    ]));
  }
  return out;
}

Float64List? _ringOf(Object? r) {
  if (r is! List) return null;
  var n = r.length;
  if (n >= 2) {
    final a = r.first, b = r.last;
    if (a is List && b is List && a.length >= 2 && b.length >= 2 && a[0] == b[0] && a[1] == b[1]) n--;
  }
  if (n < 3) return null;
  final out = Float64List(n * 2);
  for (var i = 0; i < n; i++) {
    final pt = r[i];
    if (pt is! List || pt.length < 2 || pt[0] is! num || pt[1] is! num) return null;
    out[2 * i] = (pt[1] as num).toDouble();
    out[2 * i + 1] = (pt[0] as num).toDouble();
  }
  return out;
}

// ── Matching ─────────────────────────────────────────────────────────────────

/// The verdict for one reference, before its geometry is built.
class RefMatch {
  final RefPoint ref;
  final ParkZoneMatch match;
  final String reason;
  final List<ParkPolygon> polygons;
  final List<ParkOsmId> osmIds;
  final String osmName;
  const RefMatch(this.ref, this.match, this.reason, this.polygons, this.osmIds, this.osmName);
}

class RefResult {
  final RefPoint ref;
  final ParkZoneMatch match;

  /// Why there is no zone ('no candidate', 'too far', 'several contain the
  /// point', 'equally near', 'empty geometry'), '' when matched.
  final String reason;
  final ParkZoneEntry entry;
  final int pointCount;
  const RefResult(this.ref, this.match, this.reason, this.entry, this.pointCount);
}

/// Chooses the element(s) of [r] among its candidates (lib/refdata/park_match.dart).
RefMatch matchRef(RefPoint r, {ParkZoneParams params = const ParkZoneParams()}) {
  final seen = <ParkElement>{};
  final els = [
    for (final e in [...r.tagCands, ...r.cands])
      if (seen.add(e)) e,
  ];
  final key = osmRefKeyFor(r.program);
  final v = chooseZoneCandidate<ParkElement>(
    els,
    refName: r.name,
    tagged: (e) => r.tagCands.contains(e) && _tagHas(e.tags[key], r.ref),
    names: (e) => parkNamesOf(e.tags),
    contains: (e) => e.polygons.any((p) => polygonContains(p, r.lat, r.lon)),
    distanceM: (e) => distanceToBoundaryM(e.polygons, r.lat, r.lon),
    nameNearM: params.nameNearM.toDouble(),
    water: r.kind == ZoneRefKind.lake,
    containable: (e) => isContainableWater(e.tags),
    broadWater: (e) => isBroadWater(e.tags),
    designations: (e) => parkTagDesignations(e.tags),
    rank: (e) => parkElementRank(e.type, e.tags),
    sameShape: (a, b) => parkShapesAlike(a.polygons, b.polygons),
  );
  final kind = switch (v.kind) {
    ZoneVerdictKind.tag => ParkZoneMatch.tag,
    ZoneVerdictKind.name => ParkZoneMatch.name,
    ZoneVerdictKind.contains => ParkZoneMatch.contains,
    ZoneVerdictKind.ambiguous => ParkZoneMatch.ambiguous,
    ZoneVerdictKind.none => ParkZoneMatch.none,
  };
  final picked = [...v.picked]..sort((a, b) => a.type != b.type ? a.type.compareTo(b.type) : a.id.compareTo(b.id));
  return RefMatch(
    r,
    kind,
    v.reason,
    [for (final e in picked) ...e.polygons],
    [for (final e in picked) ParkOsmId(e.type, e.id)],
    picked.isEmpty ? '' : (picked.first.tags['name'] ?? '').trim(),
  );
}

bool _tagHas(String? v, String ref) => v != null && v.split(';').any((x) => normaliseParkRef(x) == ref);

/// Grows each job's polygons by `meters` (water ∪ band); one result per job.
typedef ZoneBuffer = Future<List<List<ParkPolygon>>> Function(List<({List<ParkPolygon> polys, int meters})> jobs);

/// Builds the entries: lake matches are buffered first (one [buffer] call
/// for all of them), then every zone is simplified and quantised.
Future<List<RefResult>> finishMatches(List<RefMatch> ms, ZoneBuffer buffer,
    {ParkZoneParams params = const ParkZoneParams()}) async {
  final lakeIdx = <int>[];
  for (var i = 0; i < ms.length; i++) {
    if (ms[i].ref.kind == ZoneRefKind.lake && ms[i].polygons.isNotEmpty) lakeIdx.add(i);
  }
  final buffered = lakeIdx.isEmpty
      ? const <List<ParkPolygon>>[]
      : await buffer([
          for (final i in lakeIdx) (polys: preSimplify(ms[i].polygons, params.baseTolM / 3), meters: ms[i].ref.zoneM),
        ]);
  if (buffered.length != lakeIdx.length) throw StateError('buffer: ${buffered.length} results for ${lakeIdx.length} lakes');
  final grown = <int, List<ParkPolygon>>{for (var k = 0; k < lakeIdx.length; k++) lakeIdx[k]: buffered[k]};
  return [for (var i = 0; i < ms.length; i++) buildResult(ms[i], grown[i] ?? ms[i].polygons, params: params)];
}

/// Runs the buffer step through tool/park_zones/buffer_zones.py: writes
/// `lakes-buffer-in.jsonl` into [work], calls [run] with the input and output
/// file names (bare, relative to [work]) and reads the result back. One
/// result per job, in order; the files are removed afterwards.
Future<List<List<ParkPolygon>>> bufferViaScript(List<({List<ParkPolygon> polys, int meters})> jobs, Directory work,
    Future<void> Function(String inName, String outName) run) async {
  const inName = 'lakes-buffer-in.jsonl', outName = 'lakes-buffer-out.jsonl';
  final inF = File('${work.path}/$inName'), outF = File('${work.path}/$outName');
  final sink = inF.openWrite();
  for (var i = 0; i < jobs.length; i++) {
    sink.writeln(jsonEncode({
      'i': i,
      'm': jobs[i].meters,
      'p': [
        for (final p in jobs[i].polys) [[...p.outer], for (final h in p.holes) [...h]],
      ],
    }));
  }
  await sink.close();
  if (outF.existsSync()) outF.deleteSync();
  await run(inName, outName);
  final out = List<List<ParkPolygon>?>.filled(jobs.length, null);
  for (final line in outF.readAsLinesSync()) {
    if (line.trim().isEmpty) continue;
    final j = jsonDecode(line) as Map;
    out[j['i'] as int] = [
      for (final p in j['p'] as List)
        ParkPolygon(Float64List.fromList([for (final v in (p as List)[0] as List) (v as num).toDouble()]), [
          for (final h in p.skip(1)) Float64List.fromList([for (final v in h as List) (v as num).toDouble()]),
        ]),
    ];
  }
  if (out.any((x) => x == null)) throw StateError('buffer: missing results');
  inF.deleteSync();
  outF.deleteSync();
  return [for (final x in out) x!];
}

/// Douglas–Peucker at [tolM] on every ring (collapsed rings dropped) — to
/// shrink what is sent to the buffer step.
List<ParkPolygon> preSimplify(List<ParkPolygon> polys, double tolM) => [
      for (final p in polys)
        if (simplifyRing(p.outer, tolM) case final o?)
          ParkPolygon(o, [
            for (final h in p.holes)
              if (simplifyRing(h, tolM) case final s?) s,
          ]),
    ];

RefResult buildResult(RefMatch m, List<ParkPolygon> polys, {ParkZoneParams params = const ParkZoneParams()}) {
  final r = m.ref;
  if (m.polygons.isEmpty) {
    return RefResult(r, m.match, m.reason, ParkZoneEntry(ref: r.ref, match: m.match), 0);
  }
  final geo = buildZoneGeometry(polys, params: params);
  if (geo.parts.isEmpty) {
    return RefResult(r, ParkZoneMatch.none, 'empty geometry',
        ParkZoneEntry(ref: r.ref, match: ParkZoneMatch.none, osmIds: m.osmIds), 0);
  }
  var flags = geo.flags;
  if (m.osmIds.length > 1) flags |= ParkZone.flagSeveralElements;
  final lake = r.kind == ZoneRefKind.lake;
  if (lake) flags |= ParkZone.flagLakeBand;
  return RefResult(
    r,
    m.match,
    '',
    ParkZoneEntry(
      ref: r.ref,
      match: m.match,
      flags: flags,
      toleranceM: geo.tolM,
      zoneMeters: lake ? r.zoneM : 0,
      osmIds: m.osmIds,
      osmName: m.osmName,
      parts: geo.parts,
    ),
    geo.points,
  );
}

// ── Geometry ─────────────────────────────────────────────────────────────────

typedef ZoneGeometry = ({List<List<List<int>>> parts, int flags, int tolM, int points});

/// Simplifies, filters, quantises and orients [polys] (see docs/park-zones.md
/// §2). Deterministic.
ZoneGeometry buildZoneGeometry(List<ParkPolygon> polys, {ParkZoneParams params = const ParkZoneParams()}) {
  if (polys.isEmpty) return (parts: const [], flags: 0, tolM: 0, points: 0);
  final bb = _bbox(polys);
  final midLat = (bb.s + bb.n) / 2;
  final hM = (bb.n - bb.s) * 110574, wM = (bb.e - bb.w) * 111320 * math.cos(midLat * math.pi / 180);
  final extent = math.sqrt(hM * hM + wM * wM);
  var tol = math.max(params.baseTolM, math.min(extent * params.relTol, params.maxRelTolM)).ceilToDouble();
  final scale = params.scale;
  while (true) {
    var dropped = false;
    final parts = <({List<List<int>> rings, double area})>[];
    for (final p in polys) {
      final o = _prepRing(p.outer, tol, scale, outer: true);
      if (o == null) {
        dropped = true;
        continue;
      }
      final holes = <List<int>>[];
      for (final h in p.holes) {
        final q = _prepRing(h, tol, scale, outer: false);
        if (q == null || q.area < math.max(params.minHoleM2, params.minHoleFrac * o.area)) {
          dropped = true;
          continue;
        }
        holes.add(q.ring);
      }
      holes.sort(_cmpRing);
      parts.add((rings: [o.ring, ...holes], area: o.area));
    }
    if (parts.isEmpty) return (parts: const [], flags: 0, tolM: tol.round(), points: 0);
    parts.sort((a, b) {
      final c = b.area.compareTo(a.area);
      return c != 0 ? c : _cmpRing(a.rings.first, b.rings.first);
    });
    final keptParts = <List<List<int>>>[parts.first.rings];
    for (final p in parts.skip(1)) {
      if (p.area >= params.minPartM2) {
        keptParts.add(p.rings);
      } else {
        dropped = true;
      }
    }
    final points = keptParts.fold<int>(0, (n, p) => n + p.fold<int>(0, (m, r) => m + r.length ~/ 2));
    if (points > params.maxPoints && tol < 100000) {
      tol = (tol * 1.5).ceilToDouble();
      continue;
    }
    var flags = 0;
    if (keptParts.length > 1) flags |= ParkZone.flagMultipart;
    if (keptParts.any((p) => p.length > 1)) flags |= ParkZone.flagHoles;
    if (tol > params.baseTolM) flags |= ParkZone.flagCoarse;
    if (dropped) flags |= ParkZone.flagPartsDropped;
    return (parts: keptParts, flags: flags, tolM: tol.round(), points: points);
  }
}

int _cmpRing(List<int> a, List<int> b) {
  for (var i = 0; i < math.min(a.length, b.length); i++) {
    final c = a[i].compareTo(b[i]);
    if (c != 0) return c;
  }
  return a.length.compareTo(b.length);
}

/// Simplified (local metres), quantised, de-duplicated, oriented (outer
/// counter-clockwise, hole clockwise, in lon/lat axes) and rotated to start
/// at its smallest (lat, lon). Null when it collapses below 3 points.
({List<int> ring, double area})? _prepRing(List<double> ring, double tolM, int scale, {required bool outer}) {
  final s = simplifyRing(ring, tolM);
  if (s == null) return null;
  final q = <int>[];
  for (var i = 0; i < s.length; i += 2) {
    final la = (s[i] * scale).round(), lo = (s[i + 1] * scale).round();
    if (q.length >= 2 && q[q.length - 2] == la && q[q.length - 1] == lo) continue;
    q
      ..add(la)
      ..add(lo);
  }
  while (q.length >= 4 && q[0] == q[q.length - 2] && q[1] == q[q.length - 1]) {
    q.length -= 2;
  }
  if (q.length < 6) return null;
  // Signed area (x = lon, y = lat), relative to the first point.
  var a2 = 0.0;
  final n = q.length ~/ 2;
  final x0 = q[1], y0 = q[0];
  for (var i = 0; i < n; i++) {
    final j = (i + 1) % n;
    final xi = (q[2 * i + 1] - x0).toDouble(), yi = (q[2 * i] - y0).toDouble();
    final xj = (q[2 * j + 1] - x0).toDouble(), yj = (q[2 * j] - y0).toDouble();
    a2 += xi * yj - xj * yi;
  }
  if (a2 == 0) return null;
  final ccw = a2 > 0;
  var pts = q;
  if (ccw != outer) {
    pts = List<int>.filled(q.length, 0);
    for (var i = 0; i < n; i++) {
      pts[2 * i] = q[2 * (n - 1 - i)];
      pts[2 * i + 1] = q[2 * (n - 1 - i) + 1];
    }
  }
  var start = 0;
  for (var i = 1; i < n; i++) {
    final c = pts[2 * i].compareTo(pts[2 * start]);
    if (c < 0 || (c == 0 && pts[2 * i + 1] < pts[2 * start + 1])) start = i;
  }
  final out = [...pts.sublist(2 * start), ...pts.sublist(0, 2 * start)];
  final lat = (y0 / scale) * math.pi / 180;
  final areaM2 = a2.abs() / 2 * (110574 / scale) * (111320 * math.cos(lat) / scale);
  return (ring: out, area: areaM2);
}

// ── Chunks, regions, index ───────────────────────────────────────────────────

class BuiltChunk {
  final String program;
  final String group;
  final String from;
  final String file;
  final List<ParkZoneEntry> entries;
  final Uint8List bytes;
  final String country;
  BuiltChunk(this.program, this.group, this.from, this.file, this.entries, this.bytes, this.country);
}

class BuiltSet {
  final List<BuiltChunk> chunks;
  final Map<String, Object?> index; // without version / generated / contentSha256
  final String contentSha256;
  BuiltSet(this.chunks, this.index, this.contentSha256);
}

/// Region group of a country: the playground pack containing it, else 'other'.
({String id, String name}) regionGroupOf(String country) {
  for (final p in playgroundPacks) {
    if (p.countries.contains(country)) return (id: p.id, name: p.name);
  }
  return (id: 'other', name: 'Other regions');
}

/// Splits [results] into chunks per program and group (≤ chunkMaxRefs refs
/// and ≤ chunkMaxBytes each), assigns each chunk a country (majority of its
/// refs) and builds the index body (programs, regions). Deterministic.
BuiltSet buildChunks(List<RefResult> results,
    {ParkZoneParams params = const ParkZoneParams(), Map<String, Object?> extra = const {}}) {
  final byProg = <String, Map<String, List<RefResult>>>{};
  for (final r in results) {
    byProg.putIfAbsent(r.ref.program, () => {}).putIfAbsent(parkGroupKey(r.ref.ref), () => []).add(r);
  }
  final chunks = <BuiltChunk>[];
  final programsJson = <String, Object?>{};
  for (final prog in byProg.keys.toList()..sort()) {
    final groups = byProg[prog]!;
    final groupsJson = <String, Object?>{};
    final counts = <String, int>{for (final k in ParkZoneMatch.values) k.name: 0};
    var refCount = 0;
    for (final g in groups.keys.toList()..sort()) {
      final rs = groups[g]!..sort((a, b) => a.ref.ref.compareTo(b.ref.ref));
      final pieces = <List<RefResult>>[];
      var cur = <RefResult>[];
      var curBytes = 0;
      for (final r in rs) {
        refCount++;
        counts[r.match.name] = counts[r.match.name]! + 1;
        final size = encodeParkZoneChunk([r.entry], scale: params.scale).length;
        if (cur.isNotEmpty && (cur.length >= params.chunkMaxRefs || curBytes + size > params.chunkMaxBytes)) {
          pieces.add(cur);
          cur = [];
          curBytes = 0;
        }
        cur.add(r);
        curBytes += size;
      }
      if (cur.isNotEmpty) pieces.add(cur);
      final list = <Object?>[];
      for (var i = 0; i < pieces.length; i++) {
        final p = pieces[i];
        final file = pieces.length == 1
            ? '$prog-${escapeParkFileKey(g)}.bin'
            : '$prog-${escapeParkFileKey(g)}-${i + 1}.bin';
        final entries = [for (final r in p) r.entry];
        final bytes = encodeParkZoneChunk(entries, scale: params.scale);
        final c = BuiltChunk(prog, g, p.first.ref.ref, file, entries, bytes, _majorityCountry(p));
        chunks.add(c);
        list.add({'from': c.from, 'f': file, 'n': entries.length, 'b': bytes.length});
      }
      groupsJson[g] = list;
    }
    programsJson[prog] = {
      'osmKey': osmRefKeyFor(prog),
      'count': refCount,
      'matched': counts['tag']! + counts['name']! + counts['contains']!,
      ...counts,
      'groups': groupsJson,
    };
  }
  // Regions: countries, then their groups.
  final byCountry = <String, List<BuiltChunk>>{};
  for (final c in chunks) {
    byCountry.putIfAbsent(c.country, () => []).add(c);
  }
  final regions = <String, Object?>{};
  final groupFiles = <String, List<BuiltChunk>>{};
  final groupNames = <String, String>{};
  for (final cc in byCountry.keys.toList()..sort()) {
    final cs = byCountry[cc]!;
    final g = regionGroupOf(cc);
    groupNames[g.id] = g.name;
    groupFiles.putIfAbsent(g.id, () => []).addAll(cs);
    regions[cc] = _regionJson(isoCountryNames[cc] ?? (cc == 'XX' ? 'Unknown country' : cc), 'country', g.id, cs);
  }
  for (final g in groupFiles.keys.toList()..sort()) {
    regions[g] = _regionJson(groupNames[g]!, 'group', '', groupFiles[g]!);
  }
  final index = <String, Object?>{
    'format': parkZonesFormat,
    'scale': params.scale,
    'algo': parkZonesAlgo,
    ...extra,
    'attribution': osmAttribution,
    'licence': 'ODbL-1.0',
    'params': params.toJson(),
    'programs': programsJson,
    'regions': regions,
  };
  return BuiltSet(chunks, index, contentHash(chunks, {'algo': parkZonesAlgo, 'programs': programsJson, 'regions': regions}));
}

Map<String, Object?> _regionJson(String name, String kind, String group, List<BuiltChunk> cs) {
  final files = [for (final c in cs) c.file]..sort();
  return {
    'name': name,
    'kind': kind,
    if (group.isNotEmpty) 'group': group,
    'files': files,
    'bytes': cs.fold<int>(0, (n, c) => n + c.bytes.length),
    'refs': cs.fold<int>(0, (n, c) => n + c.entries.length),
    'zones': cs.fold<int>(0, (n, c) => n + c.entries.where((e) => e.parts.isNotEmpty).length),
  };
}

String _majorityCountry(List<RefResult> rs) {
  final n = <String, int>{};
  for (final r in rs) {
    if (r.ref.country.isNotEmpty) n[r.ref.country] = (n[r.ref.country] ?? 0) + 1;
  }
  if (n.isEmpty) return 'XX';
  final keys = n.keys.toList()..sort((a, b) => n[b]! != n[a]! ? n[b]!.compareTo(n[a]!) : a.compareTo(b));
  return keys.first;
}

/// SHA-256 over every chunk (name + its SHA-256, sorted by name) and the
/// canonical JSON of [meta].
String contentHash(List<BuiltChunk> chunks, Map<String, Object?> meta) {
  final b = StringBuffer();
  for (final c in [...chunks]..sort((a, b) => a.file.compareTo(b.file))) {
    b.write('${c.file}\t${sha256Hex(c.bytes)}\n');
  }
  b.write(jsonEncode(meta));
  return sha256Hex(utf8.encode(b.toString()));
}

// ── Validation and publishing ────────────────────────────────────────────────

class PublishResult {
  final bool changed;
  final int version;
  final List<String> removed;
  const PublishResult(this.changed, this.version, this.removed);
}

/// Checks every chunk decodes to exactly what was encoded; throws StateError.
void validateChunks(BuiltSet set) {
  final names = <String>{};
  for (final c in set.chunks) {
    if (!names.add(c.file)) throw StateError('duplicate chunk file ${c.file}');
    final chunk = ParkZoneChunk.parse(c.bytes);
    if (chunk.length != c.entries.length) throw StateError('${c.file}: ${chunk.length} != ${c.entries.length} entries');
    for (final e in c.entries) {
      final z = chunk.zone(e.ref);
      if (z == null) throw StateError('${c.file}: ${e.ref} missing');
      if (z.match != e.match || z.flags != e.flags || z.toleranceM != e.toleranceM ||
          z.zoneMeters != e.zoneMeters ||
          z.osmName != e.osmName) {
        throw StateError('${c.file}: ${e.ref} header differs');
      }
      if (z.osmIds.length != e.osmIds.length || z.parts.length != e.parts.length) {
        throw StateError('${c.file}: ${e.ref} ids/parts differ');
      }
      for (var p = 0; p < e.parts.length; p++) {
        if (z.parts[p].length != e.parts[p].length) throw StateError('${c.file}: ${e.ref} rings differ');
        for (var k = 0; k < e.parts[p].length; k++) {
          final want = e.parts[p][k], got = z.parts[p][k];
          if (want.length != got.length) throw StateError('${c.file}: ${e.ref} ring length differs');
          for (var i = 0; i < want.length; i++) {
            if ((got[i] * _scaleOf(set)).round() != want[i]) {
              throw StateError('${c.file}: ${e.ref} point differs');
            }
          }
        }
      }
    }
  }
}

int _scaleOf(BuiltSet s) => (s.index['scale'] as num).toInt();

/// Writes [set] to [out] unless its content equals the published one:
/// validates, refuses a shrink of matched zones > 10 % against the previous
/// index of the same scope (unless [allowShrink]), bumps the version iff the
/// content changed, writes chunks first and `index.json` last (atomic
/// renames), then removes chunk files no longer listed.
PublishResult publishParkZones(Directory out, BuiltSet set, {bool allowShrink = false, String generated = ''}) {
  validateChunks(set);
  final programs = set.index['programs'] as Map<String, Object?>;
  var matched = 0;
  for (final p in programs.values) {
    final m = (p as Map)['matched'] as int, n = p['count'] as int;
    matched += m;
    if (n >= 50 && m == 0) throw StateError('no zone matched for a program with $n references');
  }
  if (matched == 0) throw StateError('no zone matched at all');
  out.createSync(recursive: true);
  final idxFile = File('${out.path}/index.json');
  Map<String, Object?>? prev;
  if (idxFile.existsSync()) {
    try {
      prev = (jsonDecode(idxFile.readAsStringSync()) as Map).cast<String, Object?>();
    } catch (_) {
      prev = null;
    }
  }
  final prevVersion = (prev?['version'] as num?)?.toInt() ?? 0;
  if (prev != null && prev['contentSha256'] == set.contentSha256) {
    return PublishResult(false, prevVersion, const []);
  }
  if (prev != null && prev['scope'] == set.index['scope'] && !allowShrink) {
    final pp = (prev['programs'] as Map?) ?? const {};
    for (final e in pp.entries) {
      final before = ((e.value as Map)['matched'] as num?)?.toInt() ?? 0;
      final now = ((programs[e.key] as Map?)?['matched'] as num?)?.toInt() ?? 0;
      if (now < before * 0.9) {
        throw StateError('${e.key}: matched zones shrink $before → $now (> 10 %); --allow-shrink to accept');
      }
    }
  }
  final version = prevVersion + 1;
  for (final c in set.chunks) {
    final tmp = File('${out.path}/${c.file}.tmp');
    tmp.writeAsBytesSync(c.bytes, flush: true);
    tmp.renameSync('${out.path}/${c.file}');
  }
  final index = <String, Object?>{
    'format': set.index['format'],
    'version': version,
    if (generated.isNotEmpty) 'generated': generated,
    'contentSha256': set.contentSha256,
    ...set.index,
  };
  final tmp = File('${idxFile.path}.tmp')..writeAsStringSync(const JsonEncoder.withIndent(' ').convert(index), flush: true);
  tmp.renameSync(idxFile.path);
  final listed = {for (final c in set.chunks) c.file};
  final removed = <String>[];
  for (final f in out.listSync().whereType<File>()) {
    final n = f.uri.pathSegments.last;
    if ((n.endsWith('.bin') || n.endsWith('.bin.tmp')) && !listed.contains(n)) {
      f.deleteSync();
      removed.add(n);
    }
  }
  removed.sort();
  return PublishResult(true, version, removed);
}
