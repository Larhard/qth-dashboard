/// Playgrounds (OpenStreetMap `leisure=playground`): the row model, the compact
/// file format and the parsers for every source the data comes from.
///
/// Pure Dart (no Flutter, no dart:io) — shared by the build tool
/// (`tool/fetch_playgrounds.dart`), the app's table loading and the online
/// fallback (`services/playground_online.dart`).
///
/// ## File format
/// The normalized reference format of `models/ham_ref.dart` (header line
/// `#qthrefs 1 playground <date> <count>`, 8 tab-separated columns), written
/// compactly so `RefTable` / `HamRef.fromTsv` read it unchanged:
///
///     ref  name  lat  lon  [alt  points  bonus  extra]
///
/// * `ref`  — OSM type letter + id: `n123` (node), `w456` (way), `r789`
///   (relation); links to openstreetmap.org (see `refdata/ref_links.dart`).
/// * `name` — only when tagged (≈3 % are), else empty.
/// * `lat`/`lon` — 5 decimals (≈1 m) with trailing zeros dropped. Areas
///   (≈80 % of playgrounds are mapped as areas) use the centre of their
///   bounding box, like Overpass `out center`.
/// * The last four columns are written only when `extra` is not empty
///   (alt/points/bonus stay empty = 0). `extra` holds comma-separated flags
///   ([PlaygroundFlags]): `R` restricted access, `a3-12` ages, `F` fee,
///   `W`/`Wl`/`Wn` wheelchair yes/limited/no.
///
/// The file is a Derived Database of OpenStreetMap and is published under the
/// ODbL 1.0 (see `config/data_licences.dart`).
library;

import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';

import '../config/tuning.dart';
import '../models/ham_ref.dart';
import '../utils/geo_utils.dart';
import 'activation_rules.dart';
import 'poi_pack.dart';
import 'ref_table.dart';

/// OSM object types and their one-letter ref prefixes.
enum OsmType {
  node('n'),
  way('w'),
  relation('r');

  final String letter;
  const OsmType(this.letter);

  static OsmType? parse(String s) => switch (s.trim().toLowerCase()) {
        'node' || 'n' => OsmType.node,
        'way' || 'w' => OsmType.way,
        'relation' || 'r' => OsmType.relation,
        _ => null,
      };
}

/// `access=*` values that make a playground "restricted" (hidden by default in
/// the app, shown marked when the user asks): private / no, customers of a
/// shop or restaurant, members, residents of a housing estate, pupils.
const restrictedAccessValues = {
  'private', 'no', 'customers', 'members', 'residents', 'permit', 'students', 'pupils',
};

/// True when an OSM `access` value restricts who may use the playground.
/// Several values (`yes;customers`) count as restricted only if every part is.
bool isRestrictedAccess(String? access) {
  if (access == null) return false;
  final parts = access.toLowerCase().split(';').map((s) => s.trim()).where((s) => s.isNotEmpty).toList();
  return parts.isNotEmpty && parts.every(restrictedAccessValues.contains);
}

/// Optional attributes of a playground, encoded in the `extra` column.
class PlaygroundFlags {
  final bool restricted;
  final int? minAge;
  final int? maxAge;
  final bool fee;

  /// `yes` / `limited` / `no`, or null when untagged.
  final String? wheelchair;

  const PlaygroundFlags({this.restricted = false, this.minAge, this.maxAge, this.fee = false, this.wheelchair});

  static const none = PlaygroundFlags();

  bool get isEmpty => !restricted && minAge == null && maxAge == null && !fee && wheelchair == null;

  /// From OSM tag values (any may be null).
  factory PlaygroundFlags.fromTags({String? access, String? minAge, String? maxAge, String? fee, String? wheelchair}) {
    final wc = switch (wheelchair?.trim().toLowerCase()) {
      'yes' || 'designated' => 'yes',
      'limited' => 'limited',
      'no' => 'no',
      _ => null,
    };
    final f = fee?.trim().toLowerCase();
    return PlaygroundFlags(
      restricted: isRestrictedAccess(access),
      minAge: _age(minAge),
      maxAge: _age(maxAge),
      fee: f == 'yes' || (f != null && f.startsWith('yes')),
      wheelchair: wc,
    );
  }

  /// Leading integer of an age tag ("3", "3 years", "14+"); null if none or absurd.
  static int? _age(String? v) {
    if (v == null) return null;
    final m = RegExp(r'^\s*(\d{1,2})').firstMatch(v);
    if (m == null) return null;
    final n = int.parse(m.group(1)!);
    return n <= 18 ? n : null;
  }

  String encode() {
    final t = <String>[
      if (restricted) 'R',
      if (minAge != null || maxAge != null) 'a${minAge ?? ''}-${maxAge ?? ''}',
      if (fee) 'F',
      if (wheelchair == 'yes') 'W',
      if (wheelchair == 'limited') 'Wl',
      if (wheelchair == 'no') 'Wn',
    ];
    return t.join(',');
  }

  static PlaygroundFlags decode(String extra) {
    if (extra.isEmpty) return none;
    var restricted = false, fee = false;
    int? minAge, maxAge;
    String? wc;
    for (final t in extra.split(',')) {
      switch (t) {
        case 'R':
          restricted = true;
        case 'F':
          fee = true;
        case 'W':
          wc = 'yes';
        case 'Wl':
          wc = 'limited';
        case 'Wn':
          wc = 'no';
        default:
          if (t.startsWith('a')) {
            final dash = t.indexOf('-');
            if (dash > 0) {
              minAge = int.tryParse(t.substring(1, dash));
              maxAge = int.tryParse(t.substring(dash + 1));
            }
          }
      }
    }
    return PlaygroundFlags(restricted: restricted, minAge: minAge, maxAge: maxAge, fee: fee, wheelchair: wc);
  }

  /// "3–12 y", "from 3 y", "up to 12 y", or null.
  String? get agesLabel {
    if (minAge != null && maxAge != null) return '$minAge–$maxAge y';
    if (minAge != null) return 'from $minAge y';
    if (maxAge != null) return 'up to $maxAge y';
    return null;
  }

  @override
  bool operator ==(Object o) =>
      o is PlaygroundFlags &&
      o.restricted == restricted &&
      o.minAge == minAge &&
      o.maxAge == maxAge &&
      o.fee == fee &&
      o.wheelchair == wheelchair;

  @override
  int get hashCode => Object.hash(restricted, minAge, maxAge, fee, wheelchair);

  @override
  String toString() => 'PlaygroundFlags(${encode()})';
}

/// One playground.
class Playground {
  final OsmType type;
  final int osmId;
  final String name;
  final double lat;
  final double lon;
  final PlaygroundFlags flags;

  const Playground({
    required this.type,
    required this.osmId,
    this.name = '',
    required this.lat,
    required this.lon,
    this.flags = PlaygroundFlags.none,
  });

  /// Stable id, e.g. "w456" — the `ref` column.
  String get ref => '${type.letter}$osmId';

  /// Private / customers-only / residents… (hidden by default in the app).
  bool get isRestricted => flags.restricted;

  /// Parses a ref ("n123") back into type + id; null if malformed.
  static ({OsmType type, int id})? parseRef(String ref) {
    final r = ref.trim();
    if (r.length < 2) return null;
    final t = OsmType.parse(r[0]);
    final id = int.tryParse(r.substring(1));
    if (t == null || id == null || id <= 0) return null;
    return (type: t, id: id);
  }

  /// From a row of a playground table (see the file format above).
  static Playground? fromHamRef(HamRef h) {
    final p = parseRef(h.ref);
    if (p == null) return null;
    return Playground(
        type: p.type, osmId: p.id, name: h.name, lat: h.lat, lon: h.lon, flags: PlaygroundFlags.decode(h.extra));
  }

  HamRef toHamRef() => HamRef(ref: ref, name: name, lat: lat, lon: lon, extra: flags.encode());

  /// One compact row of the file format (no line break).
  String toRow() {
    final b = StringBuffer()
      ..write(ref)
      ..write('\t')
      ..write(_cleanName(name))
      ..write('\t')
      ..write(formatCoord(lat))
      ..write('\t')
      ..write(formatCoord(lon));
    final extra = flags.encode();
    if (extra.isNotEmpty) {
      b
        ..write('\t\t\t\t')
        ..write(extra);
    }
    return b.toString();
  }

  static String _cleanName(String s) => s.replaceAll(RegExp(r'[\t\r\n]+'), ' ').trim();

  /// Valid coordinates (and not the "unknown" 0,0).
  bool get hasValidCoords =>
      lat.isFinite && lon.isFinite && lat.abs() <= 90 && lon.abs() <= 180 && !(lat == 0 && lon == 0);

  @override
  bool operator ==(Object o) =>
      o is Playground &&
      o.type == type &&
      o.osmId == osmId &&
      o.name == name &&
      o.lat == lat &&
      o.lon == lon &&
      o.flags == flags;

  @override
  int get hashCode => Object.hash(type, osmId, name, lat, lon, flags);

  @override
  String toString() => 'Playground($ref, $lat, $lon, ${flags.encode()})';
}

/// 5 decimals, trailing zeros (and a bare dot) dropped: 52.1 → "52.1",
/// -0.000001 → "0".
String formatCoord(double v) {
  var s = v.toStringAsFixed(5);
  if (s.contains('.')) {
    s = s.replaceFirst(RegExp(r'0+$'), '');
    if (s.endsWith('.')) s = s.substring(0, s.length - 1);
  }
  return s == '-0' ? '0' : s;
}

/// Category id written in the file header.
const playgroundCategoryId = 'playground';

/// Serializes [items] as a playground table: de-duplicated by ref (the last
/// wins), sorted by ref type then id (stable diffs, good gzip ratio), with the
/// `#qthrefs` header and, for a pack, the [PoiPackMeta] line.
String encodePlaygroundFile(DateTime date, Iterable<Playground> items, {PoiPackMeta? meta}) {
  final byRef = <String, Playground>{};
  for (final p in items) {
    if (p.hasValidCoords) byRef[p.ref] = p;
  }
  final list = byRef.values.toList()
    ..sort((a, b) {
      final t = a.type.index.compareTo(b.type.index);
      return t != 0 ? t : a.osmId.compareTo(b.osmId);
    });
  final b = StringBuffer(RefFileHeader(playgroundCategoryId, date, list.length).encode());
  if (meta != null) {
    b
      ..write('\n')
      ..write(meta.encode());
  }
  for (final p in list) {
    b
      ..write('\n')
      ..write(p.toRow());
  }
  b.write('\n');
  return b.toString();
}

/// Parses a playground table back (tests, tooling).
List<Playground> decodePlaygroundFile(String text) => [
      for (final line in const LineSplitter().convert(text))
        if (HamRef.fromTsv(line) case final h?)
          if (Playground.fromHamRef(h) case final p?) p,
    ];

// ── Overpass ─────────────────────────────────────────────────────────────────

/// Tag columns requested from Overpass, in order.
const _tagCols = ['name', 'access', 'min_age', 'max_age', 'fee', 'wheelchair'];

/// Overpass QL selecting every playground inside the areas tagged with ISO
/// 3166 code [iso] (a country "PL" or a subdivision "US-CA"), as tab-separated
/// CSV with the centre of each way / relation (`out center`).
String overpassAreaCsvQuery(String iso, {int timeoutS = 900}) {
  final key = iso.contains('-') ? 'ISO3166-2' : 'ISO3166-1';
  return '[out:csv(::type,::id,::lat,::lon,${_tagCols.join(',')};false;"\\t")][timeout:$timeoutS];'
      'area["$key"="$iso"]["boundary"="administrative"]->.a;'
      'nwr[leisure=playground](area.a);out center qt;';
}

/// Overpass QL for playgrounds inside a bounding box, as JSON with tags and
/// centres (the online fallback).
String overpassBboxJsonQuery(double south, double west, double north, double east, {int timeoutS = 25}) =>
    '[out:json][timeout:$timeoutS];'
    'nwr[leisure=playground](${formatCoord(south)},${formatCoord(west)},${formatCoord(north)},${formatCoord(east)});'
    'out center tags qt;';

/// Overpass sometimes answers HTTP 200 with an error page (runtime error,
/// "rate_limited", timeout). True when [body] is such an error instead of data.
bool isOverpassErrorBody(String body) {
  final head = body.length > 2000 ? body.substring(0, 2000) : body;
  return head.contains('<html') ||
      head.contains('<?xml') ||
      head.contains('runtime error') ||
      head.contains('runtime remark') ||
      head.startsWith('# ') ||
      RegExp(r'"remark"\s*:\s*"runtime error').hasMatch(head);
}

/// Parses Overpass CSV produced by [overpassAreaCsvQuery]. Rows with a bad
/// type / id / coordinates are skipped.
List<Playground> parseOverpassCsv(String body) {
  final out = <Playground>[];
  for (final line in const LineSplitter().convert(body)) {
    if (line.isEmpty) continue;
    final p = line.split('\t');
    if (p.length < 4) continue;
    final type = OsmType.parse(p[0]);
    final id = int.tryParse(p[1]);
    final lat = double.tryParse(p[2]), lon = double.tryParse(p[3]);
    if (type == null || id == null || lat == null || lon == null) continue;
    String? col(int i) => i < p.length && p[i].trim().isNotEmpty ? p[i].trim() : null;
    final pg = Playground(
      type: type,
      osmId: id,
      name: col(4) ?? '',
      lat: _round5(lat),
      lon: _round5(lon),
      flags: PlaygroundFlags.fromTags(access: col(5), minAge: col(6), maxAge: col(7), fee: col(8), wheelchair: col(9)),
    );
    if (pg.hasValidCoords) out.add(pg);
  }
  return out;
}

/// Parses Overpass JSON (`out center tags`): nodes carry lat/lon, ways and
/// relations a `center`. Throws [FormatException] when [body] is not
/// Overpass JSON (an error page).
List<Playground> parseOverpassJson(String body) {
  final Object? root;
  try {
    root = jsonDecode(body);
  } on FormatException {
    throw const FormatException('not an Overpass JSON answer');
  }
  if (root is! Map || root['elements'] is! List) throw const FormatException('no "elements" in the answer');
  final remark = root['remark'];
  if (remark is String && remark.contains('error')) throw FormatException(remark);
  final out = <Playground>[];
  for (final e in root['elements'] as List) {
    if (e is! Map) continue;
    final type = OsmType.parse('${e['type'] ?? ''}');
    final id = e['id'];
    if (type == null || id is! num) continue;
    final c = e['center'];
    final lat = (e['lat'] ?? (c is Map ? c['lat'] : null)), lon = (e['lon'] ?? (c is Map ? c['lon'] : null));
    if (lat is! num || lon is! num) continue;
    final tags = e['tags'] is Map ? (e['tags'] as Map) : const {};
    if (tags['leisure'] != null && tags['leisure'] != 'playground') continue;
    String? t(String k) => tags[k] is String ? tags[k] as String : null;
    final pg = Playground(
      type: type,
      osmId: id.toInt(),
      name: (t('name') ?? '').trim(),
      lat: _round5(lat.toDouble()),
      lon: _round5(lon.toDouble()),
      flags: PlaygroundFlags.fromTags(
          access: t('access'), minAge: t('min_age'), maxAge: t('max_age'), fee: t('fee'), wheelchair: t('wheelchair')),
    );
    if (pg.hasValidCoords) out.add(pg);
  }
  return out;
}

// ── osmium (Geofabrik extracts) ──────────────────────────────────────────────

/// One line of `osmium export -f geojsonseq -a type,id`: a playground feature
/// with its representative point (bounding-box centre of the geometry, as
/// Overpass `out center`). Null for features that aren't playgrounds (osmium
/// also exports tagged member nodes) or have no usable geometry.
Playground? playgroundFromGeoJsonFeature(String line) {
  var s = line.trim();
  if (s.isEmpty) return null;
  if (s.codeUnitAt(0) == 0x1E) s = s.substring(1); // RFC 8142 record separator
  final Object? f;
  try {
    f = jsonDecode(s);
  } on FormatException {
    return null;
  }
  if (f is! Map) return null;
  final props = f['properties'];
  if (props is! Map || props['leisure'] != 'playground') return null;
  final type = OsmType.parse('${props['@type'] ?? ''}');
  final id = props['@id'];
  if (type == null || id is! num) return null;
  final g = f['geometry'];
  if (g is! Map) return null;
  var minLat = double.infinity, maxLat = double.negativeInfinity;
  var minLon = double.infinity, maxLon = double.negativeInfinity;
  void walk(Object? c) {
    if (c is List && c.length >= 2 && c[0] is num && c[1] is num) {
      final lon = (c[0] as num).toDouble(), lat = (c[1] as num).toDouble();
      if (lat < minLat) minLat = lat;
      if (lat > maxLat) maxLat = lat;
      if (lon < minLon) minLon = lon;
      if (lon > maxLon) maxLon = lon;
    } else if (c is List) {
      for (final x in c) {
        walk(x);
      }
    }
  }

  walk(g['coordinates']);
  if (!minLat.isFinite) return null;
  String? t(String k) => props[k] is String ? props[k] as String : null;
  final pg = Playground(
    type: type,
    osmId: id.toInt(),
    name: (t('name') ?? '').trim(),
    lat: _round5((minLat + maxLat) / 2),
    lon: _round5((minLon + maxLon) / 2),
    flags: PlaygroundFlags.fromTags(
        access: t('access'), minAge: t('min_age'), maxAge: t('max_age'), fee: t('fee'), wheelchair: t('wheelchair')),
  );
  return pg.hasValidCoords ? pg : null;
}

double _round5(double v) => (v * 100000).roundToDouble() / 100000;

// ── Restricted access and "playgrounds near a point" (app side) ──────────────

/// True when a row's `extra` column (the flags) marks the playground as
/// restricted (`R`), without decoding the other flags.
bool isRestrictedExtra(String extra) {
  if (extra.isEmpty) return false;
  for (final t in extra.split(',')) {
    if (t == 'R') return true;
  }
  return false;
}

/// Rows (ascending) of a playground [table] flagged restricted (`R`). One pass
/// over the raw bytes, no per-row allocation (≈ 560 k rows for Europe).
Int32List restrictedPlaygroundRows(RefTable table) {
  final b = table.rawBytes;
  final out = <int>[];
  for (var i = 0; i < table.length; i++) {
    final end = table.rowEnd(i);
    var p = table.rowStart(i), tabs = 0;
    while (p < end && tabs < 7) {
      if (b[p] == 0x09) tabs++;
      p++;
    }
    if (tabs < 7) continue; // no flags column
    // Tokens of the flags column: "R" alone between commas / ends.
    var tokStart = p;
    for (var q = p; q <= end; q++) {
      if (q == end || b[q] == 0x2C || b[q] == 0x09) {
        if (q - tokStart == 1 && b[tokStart] == 0x52) {
          out.add(i);
          break;
        }
        if (q < end && b[q] == 0x09) break;
        tokStart = q + 1;
      }
    }
  }
  return Int32List.fromList(out);
}

/// One playground found near a point.
typedef PlaygroundNear = ({int row, double distM});

/// Playgrounds of [table] within [radiusM] metres of ([lat], [lon]), nearest
/// first; restricted ones only with [includeRestricted]. Uses the table's grid
/// (a box around the point), so it is cheap even on the 560 k-row Europe table.
List<PlaygroundNear> playgroundsNear(RefTable table, double lat, double lon, double radiusM,
    {bool includeRestricted = false}) {
  if (table.isEmpty || radiusM <= 0) return const [];
  final dLat = radiusM / 110574.0;
  final cosLat = math.cos(lat * math.pi / 180).abs();
  final dLon = cosLat < 1e-6 ? 360.0 : radiusM / (111320.0 * cosLat);
  final cand = table.indicesInBounds(lat - dLat, lon - dLon, lat + dLat, lon + dLon, limit: 100000);
  final out = <PlaygroundNear>[];
  for (final i in cand) {
    final d = haversineKm(lat, lon, table.lats[i], table.lons[i]) * 1000;
    if (d > radiusM) continue;
    if (!includeRestricted && isRestrictedExtra(table.row(i).extra)) continue;
    out.add((row: i, distM: d));
  }
  out.sort((a, b) => a.distM.compareTo(b.distM));
  return out;
}

/// Radius (m) of "Playgrounds within X m" for a program POI with [rule]: the
/// activation zone's radius when it is measured from the reference point
/// (bunkers, towers, castles…), else [PlaygroundTuning.nearRadiusM].
double playgroundSearchRadiusM(ActivationRule? rule) =>
    rule != null && rule.zone == ZoneKind.radius && rule.zoneFromPoint && rule.zoneMeters > 0
        ? rule.zoneMeters.toDouble()
        : PlaygroundTuning.nearRadiusM;

/// Tag facts of a playground as short phrases for lists and sheets, e.g.
/// `['ages 3–12', 'fee', 'wheelchair: limited', 'restricted access']`.
List<String> playgroundFacts(PlaygroundFlags f) => [
      if (f.minAge != null || f.maxAge != null)
        switch ((f.minAge, f.maxAge)) {
          (final a?, final b?) => 'ages $a–$b',
          (final a?, null) => 'ages $a+',
          (null, final b?) => 'ages up to $b',
          _ => '',
        },
      if (f.fee) 'fee',
      if (f.wheelchair != null) 'wheelchair: ${f.wheelchair}',
      if (f.restricted) 'restricted access',
    ];
