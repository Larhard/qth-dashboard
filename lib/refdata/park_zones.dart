/// Precomputed park and lake activation zones: the park boundary of each
/// reference of every `ZoneKind.insideArea` program (POTA, WWFF, ZLOTA parks),
/// and for programs whose zone is "within N m of the water's edge"
/// (`ZoneKind.radius` with `zoneFromPoint: false`: LLOTA, ZLOTA lakes) the
/// lake plus that band, taken
/// from OpenStreetMap on the PC by `tool/park_zones/build_park_zones.dart`
/// (format: docs/park-zones.md). The data is too big for the APK: it is served
/// per chunk from the VPS and as downloadable region packs.
///
/// Pure Dart, web-safe (no dart:io, no 64-bit bit tricks). Holds BOTH the
/// reader ([ParkZones]) and the writer ([encodeParkZoneChunk]) so the build
/// tool and the app share one codec.
///
/// Cost: `index.json` is parsed once; a chunk (≤ ~300 kB) is indexed on first
/// use (one pass over its bytes, ref → offset) and kept in a small LRU; an
/// entry's geometry is decoded only when asked for.
library;

import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:typed_data';

/// Loads one file of the park-zone set by bare name (`index.json`,
/// `pota-PL.bin`); null when it does not exist (not downloaded, offline, …).
typedef ParkZoneBytesLoader = Future<Uint8List?> Function(String fileName);

/// Highest index/chunk format this reader understands.
const parkZonesFormat = 1;

/// Chunk magic "QPZ1".
const _magic = [0x51, 0x50, 0x5A, 0x31];

/// How a reference was matched to its OSM park.
enum ParkZoneMatch {
  /// No OSM element found (or none close enough): no zone.
  none(0),

  /// The OSM element(s) carry the reference code
  /// (`communication:amateur_radio:<program>`); every tagged element is used.
  tag(1),

  /// A park whose name matches the reference name and that contains the
  /// reference point (or, if none does, the nearest within 1 km).
  name(2),

  /// Several parks match equally well by name: no zone is drawn.
  ambiguous(3),

  /// Water only: the one water body containing the reference point (its
  /// name did not match or it has none).
  contains(4);

  final int code;
  const ParkZoneMatch(this.code);

  static ParkZoneMatch fromCode(int c) =>
      c >= 0 && c < values.length ? values[c] : ParkZoneMatch.none;
}

/// One OSM element (`relation/123`).
class ParkOsmId {
  /// 'node', 'way' or 'relation'.
  final String type;
  final int id;
  const ParkOsmId(this.type, this.id);

  static const _types = ['node', 'way', 'relation'];

  int get _typeCode => _types.indexOf(type);

  @override
  String toString() => '$type/$id';

  @override
  bool operator ==(Object o) => o is ParkOsmId && o.type == type && o.id == id;

  @override
  int get hashCode => Object.hash(type, id);
}

/// One polygon of a park: ring 0 is the outer boundary (counter-clockwise),
/// the others its holes (clockwise). Each ring is interleaved
/// `[lat0, lon0, lat1, lon1, …]`, open (first point not repeated).
typedef ParkZonePart = List<Float64List>;

class ParkZone {
  /// Several polygons (a park mapped in pieces, or several tagged elements).
  static const flagMultipart = 1;

  /// At least one polygon has holes (enclaves that are not the park).
  static const flagHoles = 2;

  /// Simplified harder than the base tolerance (very large or very detailed
  /// park): the drawn edge may be off by up to [toleranceM].
  static const flagCoarse = 4;

  /// The tag matched several OSM elements.
  static const flagSeveralElements = 8;

  /// Small parts or holes were left out.
  static const flagPartsDropped = 16;

  /// Lake zone: the water body grown by [zoneMeters] (water ∪ band; islands
  /// farther than [zoneMeters] from the shore stay holes).
  static const flagLakeBand = 32;

  final ParkZoneMatch match;
  final int flags;

  /// Douglas–Peucker tolerance used (m): the drawn edge is within this of
  /// the OSM boundary.
  final int toleranceM;

  /// Lake zones: the band width (m) around the water; 0 for parks.
  final int zoneMeters;

  final List<ParkOsmId> osmIds;

  /// OSM `name` of the (first) matched element; '' when none.
  final String osmName;

  /// Empty for [ParkZoneMatch.none] / [ParkZoneMatch.ambiguous].
  final List<ParkZonePart> parts;

  const ParkZone({
    required this.match,
    this.flags = 0,
    this.toleranceM = 0,
    this.zoneMeters = 0,
    this.osmIds = const [],
    this.osmName = '',
    this.parts = const [],
  });

  bool get lakeBand => flags & flagLakeBand != 0;

  bool get hasZone => parts.isNotEmpty;
  bool get multipart => flags & flagMultipart != 0;
  bool get hasHoles => flags & flagHoles != 0;
  bool get coarse => flags & flagCoarse != 0;

  int get pointCount => parts.fold(0, (n, p) => n + p.fold<int>(0, (m, r) => m + r.length ~/ 2));

  /// Inside an outer ring and not in one of its holes (even-odd per ring).
  bool contains(double lat, double lon) {
    for (final p in parts) {
      if (p.isEmpty || !_inRing(lat, lon, p[0])) continue;
      var inHole = false;
      for (var k = 1; k < p.length && !inHole; k++) {
        inHole = _inRing(lat, lon, p[k]);
      }
      if (!inHole) return true;
    }
    return false;
  }

  static bool _inRing(double lat, double lon, Float64List r) {
    var inside = false;
    final n = r.length ~/ 2;
    for (var i = 0, j = n - 1; i < n; j = i++) {
      final yi = r[2 * i], xi = r[2 * i + 1], yj = r[2 * j], xj = r[2 * j + 1];
      if ((yi > lat) != (yj > lat) && lon < (xj - xi) * (lat - yi) / (yj - yi) + xi) inside = !inside;
    }
    return inside;
  }
}

/// Reference codes are stored upper-case.
String normaliseParkRef(String ref) => ref.trim().toUpperCase();

/// Group of a reference: the text before the last '-' (`PL-0910` → `PL`,
/// `SPFF-0001` → `SPFF`, `ZLP/WK-0118` → `ZLP/WK`), else before the first
/// '/' (`ZLL/1068` → `ZLL`), else `_`.
String parkGroupKey(String ref) {
  final d = ref.lastIndexOf('-');
  if (d > 0) return ref.substring(0, d);
  final s = ref.indexOf('/');
  return s > 0 ? ref.substring(0, s) : '_';
}

/// Escapes every character outside `A–Z a–z 0–9` as `_XX` (UTF-8 hex) for
/// file names: `ZLP/WK` → `ZLP_2FWK`. Upper-case letters are kept.
String escapeParkFileKey(String key) {
  final b = StringBuffer();
  for (final c in utf8.encode(key)) {
    final ok = (c >= 0x30 && c <= 0x39) || (c >= 0x41 && c <= 0x5A) || (c >= 0x61 && c <= 0x7A);
    if (ok) {
      b.writeCharCode(c);
    } else {
      b.write('_${c.toRadixString(16).toUpperCase().padLeft(2, '0')}');
    }
  }
  return b.toString();
}

// ── Index ────────────────────────────────────────────────────────────────────

/// One chunk file of a group: refs from [from] (inclusive) up to the next
/// chunk's `from`.
class ParkZoneChunkRef {
  final String from;
  final String file;
  final int count;
  final int bytes;
  const ParkZoneChunkRef(this.from, this.file, this.count, this.bytes);
}

/// A downloadable set of chunk files (a country or a group of countries).
class ParkZoneRegion {
  final String id;
  final String name;

  /// 'country' or 'group'.
  final String kind;

  /// The group a country belongs to ('' for groups).
  final String group;
  final List<String> files;
  final int bytes;
  final int refs;
  const ParkZoneRegion(this.id, this.name, this.kind, this.group, this.files, this.bytes, this.refs);
}

/// `index.json`.
class ParkZonesIndex {
  final int format;
  final int version;
  final int scale;
  final String attribution;
  final String contentSha256;

  /// program id → group key → chunks sorted by `from`.
  final Map<String, Map<String, List<ParkZoneChunkRef>>> programs;
  final Map<String, ParkZoneRegion> regions;

  ParkZonesIndex._(this.format, this.version, this.scale, this.attribution, this.contentSha256, this.programs,
      this.regions);

  /// Null when [bytes] is not a valid index.
  static ParkZonesIndex? parse(Uint8List bytes) {
    try {
      final j = jsonDecode(utf8.decode(bytes)) as Map<String, dynamic>;
      final progs = <String, Map<String, List<ParkZoneChunkRef>>>{};
      for (final e in ((j['programs'] as Map<String, dynamic>?) ?? const {}).entries) {
        final groups = <String, List<ParkZoneChunkRef>>{};
        for (final g in ((e.value as Map<String, dynamic>)['groups'] as Map<String, dynamic>).entries) {
          groups[g.key] = [
            for (final c in g.value as List)
              ParkZoneChunkRef(
                (c as Map<String, dynamic>)['from'] as String,
                c['f'] as String,
                (c['n'] as num?)?.toInt() ?? 0,
                (c['b'] as num?)?.toInt() ?? 0,
              ),
          ]..sort((a, b) => a.from.compareTo(b.from));
        }
        progs[e.key] = groups;
      }
      final regions = <String, ParkZoneRegion>{};
      for (final e in ((j['regions'] as Map<String, dynamic>?) ?? const {}).entries) {
        final r = e.value as Map<String, dynamic>;
        regions[e.key] = ParkZoneRegion(
          e.key,
          (r['name'] as String?) ?? e.key,
          (r['kind'] as String?) ?? 'country',
          (r['group'] as String?) ?? '',
          [for (final f in (r['files'] as List?) ?? const []) f as String],
          (r['bytes'] as num?)?.toInt() ?? 0,
          (r['refs'] as num?)?.toInt() ?? 0,
        );
      }
      return ParkZonesIndex._(
        (j['format'] as num).toInt(),
        (j['version'] as num?)?.toInt() ?? 0,
        (j['scale'] as num).toInt(),
        (j['attribution'] as String?) ?? '',
        (j['contentSha256'] as String?) ?? '',
        progs,
        regions,
      );
    } catch (_) {
      return null;
    }
  }

  bool get supported => format <= parkZonesFormat && scale > 0;

  /// File name of the chunk that would hold [ref] of [programId], or null.
  String? chunkFileFor(String programId, String ref) {
    final groups = programs[programId];
    if (groups == null) return null;
    final r = normaliseParkRef(ref);
    final chunks = groups[parkGroupKey(r)];
    if (chunks == null || chunks.isEmpty) return null;
    // The last chunk whose first ref is <= r.
    var lo = 0, hi = chunks.length - 1;
    while (lo < hi) {
      final mid = (lo + hi + 1) ~/ 2;
      if (chunks[mid].from.compareTo(r) <= 0) {
        lo = mid;
      } else {
        hi = mid - 1;
      }
    }
    return chunks[lo].file;
  }
}

// ── Chunk codec ──────────────────────────────────────────────────────────────

/// One parsed chunk: an index of entry offsets; bodies decoded on demand.
class ParkZoneChunk {
  final Uint8List _b;
  final int scale;
  final Map<String, int> _bodyAt; // ref → offset of the body

  ParkZoneChunk._(this._b, this.scale, this._bodyAt);

  int get length => _bodyAt.length;
  Iterable<String> get refs => _bodyAt.keys;

  /// Throws [FormatException] on a malformed chunk.
  factory ParkZoneChunk.parse(Uint8List b) {
    if (b.length < 4 || b[0] != _magic[0] || b[1] != _magic[1] || b[2] != _magic[2] || b[3] != _magic[3]) {
      throw const FormatException('park zones: bad chunk magic');
    }
    final r = _Reader(b, 4);
    final scale = r.varint();
    final n = r.varint();
    final at = HashMap<String, int>();
    for (var i = 0; i < n; i++) {
      final len = r.varint();
      r.need(len);
      final ref = utf8.decode(Uint8List.sublistView(b, r.pos, r.pos + len), allowMalformed: true);
      r.pos += len;
      final bodyLen = r.varint();
      r.need(bodyLen);
      at[ref] = r.pos;
      r.pos += bodyLen;
    }
    if (r.pos != b.length) throw const FormatException('park zones: trailing bytes');
    if (scale <= 0) throw const FormatException('park zones: bad scale');
    return ParkZoneChunk._(b, scale, at);
  }

  /// The entry of [ref] (any case), or null when the chunk has none.
  /// Throws [FormatException] on a malformed body.
  ParkZone? zone(String ref) {
    final at = _bodyAt[normaliseParkRef(ref)];
    if (at == null) return null;
    final r = _Reader(_b, at);
    final match = ParkZoneMatch.fromCode(r.varint());
    final flags = r.varint();
    final tol = r.varint();
    final zoneM = r.varint();
    final nIds = r.varint();
    final ids = <ParkOsmId>[];
    for (var i = 0; i < nIds; i++) {
      final v = r.varint();
      final t = v % 4;
      ids.add(ParkOsmId(ParkOsmId._types[t < 3 ? t : 0], (v - t) ~/ 4));
    }
    final nameLen = r.varint();
    r.need(nameLen);
    final name = utf8.decode(Uint8List.sublistView(_b, r.pos, r.pos + nameLen), allowMalformed: true);
    r.pos += nameLen;
    final s = scale.toDouble();
    var lat = 0, lon = 0;
    final nParts = r.varint();
    final parts = <ParkZonePart>[];
    for (var p = 0; p < nParts; p++) {
      final nRings = r.varint();
      final rings = <Float64List>[];
      for (var k = 0; k < nRings; k++) {
        final n = r.varint();
        final ring = Float64List(n * 2);
        for (var i = 0; i < n; i++) {
          lat += r.zigzag();
          lon += r.zigzag();
          ring[2 * i] = lat / s;
          ring[2 * i + 1] = lon / s;
        }
        rings.add(ring);
      }
      parts.add(rings);
    }
    return ParkZone(match: match, flags: flags, toleranceM: tol, zoneMeters: zoneM, osmIds: ids, osmName: name, parts: parts);
  }
}

/// One entry to encode, geometry already quantised: per part, rings of
/// interleaved integer `[lat, lon, …]` in units of 1/scale degree.
class ParkZoneEntry {
  final String ref;
  final ParkZoneMatch match;
  final int flags;
  final int toleranceM;
  final int zoneMeters;
  final List<ParkOsmId> osmIds;
  final String osmName;
  final List<List<List<int>>> parts;
  const ParkZoneEntry({
    required this.ref,
    required this.match,
    this.flags = 0,
    this.toleranceM = 0,
    this.zoneMeters = 0,
    this.osmIds = const [],
    this.osmName = '',
    this.parts = const [],
  });
}

/// Encodes a chunk (entries sorted by ref; refs must be unique and
/// normalised). Deterministic.
Uint8List encodeParkZoneChunk(List<ParkZoneEntry> entries, {int scale = 100000}) {
  final sorted = [...entries]..sort((a, b) => a.ref.compareTo(b.ref));
  final out = _Writer()
    ..bytes(_magic)
    ..varint(scale)
    ..varint(sorted.length);
  String? prev;
  for (final e in sorted) {
    if (e.ref != normaliseParkRef(e.ref)) throw ArgumentError('ref not normalised: ${e.ref}');
    if (e.ref == prev) throw ArgumentError('duplicate ref ${e.ref}');
    prev = e.ref;
    final body = _Writer()
      ..varint(e.match.code)
      ..varint(e.flags)
      ..varint(e.toleranceM)
      ..varint(e.zoneMeters)
      ..varint(e.osmIds.length);
    for (final id in e.osmIds) {
      final t = id._typeCode;
      if (t < 0) throw ArgumentError('bad OSM type ${id.type}');
      body.varint(id.id * 4 + t);
    }
    final name = utf8.encode(e.osmName);
    body
      ..varint(name.length)
      ..bytes(name)
      ..varint(e.parts.length);
    var lat = 0, lon = 0;
    for (final p in e.parts) {
      body.varint(p.length);
      for (final ring in p) {
        if (ring.length.isOdd) throw ArgumentError('odd ring of ${e.ref}');
        body.varint(ring.length ~/ 2);
        for (var i = 0; i < ring.length; i += 2) {
          body
            ..zigzag(ring[i] - lat)
            ..zigzag(ring[i + 1] - lon);
          lat = ring[i];
          lon = ring[i + 1];
        }
      }
    }
    final rb = utf8.encode(e.ref);
    final bb = body.take();
    out
      ..varint(rb.length)
      ..bytes(rb)
      ..varint(bb.length)
      ..bytes(bb);
  }
  return out.take();
}

class _Writer {
  final _b = BytesBuilder(copy: false);
  final _tmp = <int>[];

  void bytes(List<int> b) => _b.add(b is Uint8List ? b : Uint8List.fromList(b));

  /// Unsigned LEB128 by division (exact up to 2^53 on the web too).
  void varint(int v) {
    if (v < 0) throw ArgumentError('negative varint $v');
    _tmp.clear();
    while (v >= 0x80) {
      _tmp.add((v % 128) | 0x80);
      v = v ~/ 128;
    }
    _tmp.add(v);
    _b.add(Uint8List.fromList(_tmp));
  }

  void zigzag(int v) => varint(v >= 0 ? v * 2 : -v * 2 - 1);

  Uint8List take() => _b.takeBytes();
}

class _Reader {
  final Uint8List b;
  int pos;
  _Reader(this.b, this.pos);

  void need(int n) {
    if (n < 0 || pos + n > b.length) throw const FormatException('park zones: truncated');
  }

  /// Unsigned LEB128, by multiplication (exact up to 2^53 on the web too).
  int varint() {
    var v = 0;
    var mul = 1;
    while (true) {
      if (pos >= b.length) throw const FormatException('park zones: truncated');
      final x = b[pos++];
      v += (x & 0x7F) * mul;
      if (x < 0x80) return v;
      mul *= 128;
      if (mul > 0x20000000000000) throw const FormatException('park zones: varint too long');
    }
  }

  int zigzag() {
    final u = varint();
    return u.isEven ? u ~/ 2 : -((u + 1) ~/ 2);
  }
}

// ── Lookup ───────────────────────────────────────────────────────────────────

/// Lazy park-zone lookup over files from a [ParkZoneBytesLoader] (the VPS, a
/// downloaded region pack, or a test directory).
class ParkZones {
  final ParkZoneBytesLoader _load;
  final int maxChunks;

  ParkZones(this._load, {this.maxChunks = 6});

  Future<ParkZonesIndex?>? _index;
  final _chunks = LinkedHashMap<String, Future<ParkZoneChunk?>>();

  /// How many chunk files were loaded (for tests / load-count checks).
  int get chunkLoads => _chunkLoads;
  int _chunkLoads = 0;

  /// The index, loaded once. Null when missing, invalid or of a newer format.
  Future<ParkZonesIndex?> index() => _index ??= _loadIndex();

  Future<ParkZonesIndex?> _loadIndex() async {
    final b = await _load('index.json');
    final idx = b == null ? null : ParkZonesIndex.parse(b);
    return idx != null && idx.supported ? idx : null;
  }

  /// The stored entry of [ref] of program [programId] (e.g. 'pota'),
  /// including "no match" / "ambiguous" verdicts; null when the data has no
  /// entry (unknown ref, chunk not available, no data).
  Future<ParkZone?> lookup(String programId, String ref) async {
    final idx = await index();
    final file = idx?.chunkFileFor(programId, ref);
    if (file == null) return null;
    final chunk = await _chunk(file);
    try {
      return chunk?.zone(ref);
    } on FormatException {
      return null;
    }
  }

  /// The park polygon(s) of [ref], or null when there is no drawable zone.
  Future<ParkZone?> polygonFor(String programId, String ref) async {
    final z = await lookup(programId, ref);
    return z != null && z.hasZone ? z : null;
  }

  Future<ParkZoneChunk?> _chunk(String file) {
    final hit = _chunks.remove(file);
    if (hit != null) {
      _chunks[file] = hit; // most recent last
      return hit;
    }
    final f = _loadChunk(file);
    _chunks[file] = f;
    while (_chunks.length > maxChunks) {
      _chunks.remove(_chunks.keys.first);
    }
    return f;
  }

  Future<ParkZoneChunk?> _loadChunk(String file) async {
    _chunkLoads++;
    final b = await _load(file);
    if (b == null) {
      _chunks.remove(file); // not cached: a later download may provide it
      return null;
    }
    try {
      return ParkZoneChunk.parse(b);
    } on FormatException {
      return null;
    }
  }
}
