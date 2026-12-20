/// Reader for the precomputed summit activation zones (`assets/zones/`).
/// Pure Dart, web-safe (no dart:io, no 64-bit bit tricks).
///
/// The zones are built on the PC from the Copernicus GLO-30 DEM by
/// `tool/summit_zones/make_zones.py` (format: docs/summit-zones.md). They are
/// split into small chunk files per program and reference association (or
/// region, for big associations), so a lookup loads one chunk of a few kB to a
/// few hundred kB, never the whole set. Files are fetched through a caller-given
/// [ZoneBytesLoader] (rootBundle on the phone, the same asset fetch on the web).
///
/// Cost: `index.json` (tens of kB) is parsed once; a chunk is parsed into a
/// ref → offset map on first use (one pass over its bytes, ~1 ms for the largest
/// chunk) and kept in a small LRU; a polygon is decoded only when asked for.
library;

import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:typed_data';

/// Loads one file of `assets/zones/` by bare name (`index.json`,
/// `sota-SP.bin`); null when it does not exist.
typedef ZoneBytesLoader = Future<Uint8List?> Function(String fileName);

/// Highest index/chunk format this reader understands.
const summitZonesFormat = 1;

class SummitZone {
  static const flagCapped = 1;
  static const flagSearchEdge = 2;

  final int flags;

  /// DEM elevation of the summit cell, metres (the zone is >= this − zoneMeters).
  final int demAltM;

  /// The DEM summit (the highest cell near the listed point).
  final double summitLat;
  final double summitLon;

  /// Ring 0 is the outer boundary, the others are holes. Each ring is
  /// interleaved `[lat0, lon0, lat1, lon1, …]`, open (first point not repeated).
  final List<Float64List> rings;

  const SummitZone({
    required this.flags,
    required this.demAltM,
    required this.summitLat,
    required this.summitLon,
    required this.rings,
  });

  /// The zone reached the size cap and was cut there (plateau, very low hill):
  /// the real zone is larger than drawn.
  bool get capped => flags & flagCapped != 0;

  /// The highest point was at the edge of the search circle around the listed
  /// point: the listed coordinates may be off, treat the zone with caution.
  bool get summitAtSearchEdge => flags & flagSearchEdge != 0;
}

/// `index.json`.
class SummitZonesIndex {
  final int format;
  final int version;
  final int scale;
  final String attribution;

  /// program id → (zoneMeters, chunk key → file name).
  final Map<String, ({int zoneMeters, int count, Map<String, String> chunks})> programs;

  SummitZonesIndex._(this.format, this.version, this.scale, this.attribution, this.programs);

  /// Null when [bytes] is not a valid index.
  static SummitZonesIndex? parse(Uint8List bytes) {
    try {
      final j = jsonDecode(utf8.decode(bytes)) as Map<String, dynamic>;
      final progs = <String, ({int zoneMeters, int count, Map<String, String> chunks})>{};
      final pj = (j['programs'] as Map<String, dynamic>?) ?? const {};
      for (final e in pj.entries) {
        final p = e.value as Map<String, dynamic>;
        final chunks = <String, String>{};
        for (final c in (p['chunks'] as Map<String, dynamic>).entries) {
          chunks[c.key] = (c.value as Map<String, dynamic>)['f'] as String;
        }
        progs[e.key] = (
          zoneMeters: (p['zoneMeters'] as num).toInt(),
          count: (p['count'] as num?)?.toInt() ?? 0,
          chunks: chunks,
        );
      }
      return SummitZonesIndex._(
        (j['format'] as num).toInt(),
        (j['version'] as num?)?.toInt() ?? 0,
        (j['scale'] as num).toInt(),
        (j['attribution'] as String?) ?? '',
        progs,
      );
    } catch (_) {
      return null;
    }
  }

  bool get supported => format <= summitZonesFormat && scale > 0;

  /// File name of the chunk that holds [ref] of [programId], or null.
  String? chunkFileFor(String programId, String ref) {
    final p = programs[programId];
    if (p == null) return null;
    final r = normaliseZoneRef(ref);
    return p.chunks[zoneRegionKey(r)] ?? p.chunks[zoneAssocKey(r)];
  }
}

/// Reference codes are stored upper-case (`sp/bz-001` finds `SP/BZ-001`).
String normaliseZoneRef(String ref) => ref.trim().toUpperCase();

/// Association part of a reference: before the first '/', else before the
/// last '-', else '_'. Mirrors `codec.assoc_key`.
String zoneAssocKey(String ref) {
  final s = ref.indexOf('/');
  if (s >= 0) return ref.substring(0, s);
  final d = ref.lastIndexOf('-');
  if (d >= 0) return ref.substring(0, d);
  return '_';
}

/// Region part: before the last '-', else the association. Mirrors
/// `codec.region_key`.
String zoneRegionKey(String ref) {
  final d = ref.lastIndexOf('-');
  return d >= 0 ? ref.substring(0, d) : zoneAssocKey(ref);
}

/// One parsed chunk: an index of entry offsets; bodies decoded on demand.
class SummitZoneChunk {
  final Uint8List _b;
  final int scale;
  final Map<String, int> _bodyAt; // ref → offset of the body

  SummitZoneChunk._(this._b, this.scale, this._bodyAt);

  int get length => _bodyAt.length;
  Iterable<String> get refs => _bodyAt.keys;

  /// Throws [FormatException] on a malformed chunk.
  factory SummitZoneChunk.parse(Uint8List b) {
    if (b.length < 4 || b[0] != 0x51 || b[1] != 0x53 || b[2] != 0x5A || b[3] != 0x31) {
      throw const FormatException('summit zones: bad chunk magic');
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
    if (r.pos != b.length) throw const FormatException('summit zones: trailing bytes');
    if (scale <= 0) throw const FormatException('summit zones: bad scale');
    return SummitZoneChunk._(b, scale, at);
  }

  /// The zone of [ref] (any case), or null.
  SummitZone? zone(String ref) {
    final at = _bodyAt[normaliseZoneRef(ref)];
    if (at == null) return null;
    final r = _Reader(_b, at);
    final flags = r.varint();
    final alt = r.zigzag();
    var lat = r.zigzag();
    var lon = r.zigzag();
    final s = scale.toDouble();
    final sLat = lat / s, sLon = lon / s;
    final rc = r.varint();
    final rings = <Float64List>[];
    for (var k = 0; k < rc; k++) {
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
    return SummitZone(flags: flags, demAltM: alt, summitLat: sLat, summitLon: sLon, rings: rings);
  }
}

class _Reader {
  final Uint8List b;
  int pos;
  _Reader(this.b, this.pos);

  void need(int n) {
    if (n < 0 || pos + n > b.length) throw const FormatException('summit zones: truncated');
  }

  /// Unsigned LEB128, by multiplication (exact up to 2^53 on the web too).
  int varint() {
    var v = 0;
    var mul = 1;
    while (true) {
      if (pos >= b.length) throw const FormatException('summit zones: truncated');
      final x = b[pos++];
      v += (x & 0x7F) * mul;
      if (x < 0x80) return v;
      mul *= 128;
      if (mul > 0x20000000000000) throw const FormatException('summit zones: varint too long');
    }
  }

  int zigzag() {
    final u = varint();
    return u.isEven ? u ~/ 2 : -((u + 1) ~/ 2);
  }
}

/// Lazy zone lookup over files from a [ZoneBytesLoader].
class SummitZones {
  final ZoneBytesLoader _load;
  final int maxChunks;

  SummitZones(this._load, {this.maxChunks = 6});

  Future<SummitZonesIndex?>? _index;
  final _chunks = LinkedHashMap<String, Future<SummitZoneChunk?>>();

  /// How many chunk files were loaded (for tests / load-count checks).
  int get chunkLoads => _chunkLoads;
  int _chunkLoads = 0;

  /// The index, loaded once. Null when missing, invalid or of a newer format.
  Future<SummitZonesIndex?> index() => _index ??= _loadIndex();

  Future<SummitZonesIndex?> _loadIndex() async {
    final b = await _load('index.json');
    final idx = b == null ? null : SummitZonesIndex.parse(b);
    return idx != null && idx.supported ? idx : null;
  }

  /// Zone of [ref] of program [programId] (e.g. 'sota'), or null when it is not
  /// a vertical-zone program, the reference has no zone, or no data is bundled.
  Future<SummitZone?> polygonFor(String programId, String ref) async {
    final idx = await index();
    final file = idx?.chunkFileFor(programId, ref);
    if (file == null) return null;
    final chunk = await _chunk(file);
    return chunk?.zone(ref);
  }

  Future<SummitZoneChunk?> _chunk(String file) {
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

  Future<SummitZoneChunk?> _loadChunk(String file) async {
    _chunkLoads++;
    final b = await _load(file);
    if (b == null) return null;
    try {
      return SummitZoneChunk.parse(b);
    } on FormatException {
      return null;
    }
  }
}
