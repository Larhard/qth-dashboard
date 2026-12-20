// Offline-map catalogue (`catalog.json`), format version 1.
//
// Contract between the PC tooling that generates and publishes region files
// (scripts/offline_maps/, tool/build_map_catalog.dart) and the phone's
// "download offline map" screen. See docs/offline-maps.md.
//
// Pure Dart (dart:convert only, no package: imports): tool/build_map_catalog.dart
// imports this file by relative path so it runs on a bare Dart VM / Docker
// `dart` image without `pub get`.
//
// Rules:
// - Unknown fields are ignored (forward compatible within a major version).
// - A `format` major version this code does not know → [MapCatalogFormatException]
//   so the app can say "update the app".
// - A single-file region has one part whose url is the .mbtiles itself; parts
//   are concatenated in order to reassemble the file.
// - A part url may be relative: it is resolved against the catalogue's own URL
//   ([resolveCatalogUrl]) when a download job is created.
// - POI packs (downloadable point data such as playgrounds outside Europe) are
//   listed under a separate top-level "poiPacks" key, entries of kind "poi"
//   (see [MapCatalogPoiPack]). Apps that predate them ignore the key, so the
//   catalogue stays format 1. A pack entry with an unknown kind or file
//   format is skipped (a newer app may know it), never an error.

import 'dart:convert';

/// Catalogue format major version this code reads and writes.
const int mapCatalogFormat = 1;

/// The catalogue uses a format version newer than [mapCatalogFormat].
class MapCatalogFormatException implements Exception {
  final int found;
  const MapCatalogFormatException(this.found);
  @override
  String toString() =>
      'MapCatalogFormatException: catalogue format $found is not supported '
      '(this version reads format $mapCatalogFormat) — update the app';
}

/// The catalogue JSON is malformed (missing / wrong-typed required field).
class MapCatalogParseException implements Exception {
  final String message;
  const MapCatalogParseException(this.message);
  @override
  String toString() => 'MapCatalogParseException: $message';
}

/// Geographic bounds in EPSG:4326 degrees.
class MapBounds {
  final double west, south, east, north;
  const MapBounds(this.west, this.south, this.east, this.north);

  /// Smallest box containing all [boxes] (no antimeridian handling — the
  /// catalogue's regions never cross it).
  factory MapBounds.union(Iterable<MapBounds> boxes) {
    final it = boxes.iterator;
    if (!it.moveNext()) throw ArgumentError('empty bounds list');
    var w = it.current.west, s = it.current.south, e = it.current.east, n = it.current.north;
    while (it.moveNext()) {
      final b = it.current;
      if (b.west < w) w = b.west;
      if (b.south < s) s = b.south;
      if (b.east > e) e = b.east;
      if (b.north > n) n = b.north;
    }
    return MapBounds(w, s, e, n);
  }

  /// Parses `[west, south, east, north]` (JSON) or "W,S,E,N" (CLI / MBTiles metadata).
  static MapBounds parse(Object? v) {
    final List<Object?> list;
    if (v is List) {
      list = v;
    } else if (v is String) {
      list = v.split(',').map((s) => double.tryParse(s.trim())).toList();
    } else {
      throw const MapCatalogParseException('bounds must be [west, south, east, north]');
    }
    if (list.length != 4 || list.any((x) => x is! num)) {
      throw const MapCatalogParseException('bounds must be 4 numbers [west, south, east, north]');
    }
    final b = MapBounds(
      (list[0] as num).toDouble(),
      (list[1] as num).toDouble(),
      (list[2] as num).toDouble(),
      (list[3] as num).toDouble(),
    );
    if (b.west >= b.east || b.south >= b.north ||
        b.west < -180 || b.east > 180 || b.south < -90 || b.north > 90) {
      throw MapCatalogParseException('invalid bounds ${b.toJson()}');
    }
    return b;
  }

  bool contains(double lat, double lon) =>
      lat >= south && lat <= north && lon >= west && lon <= east;

  bool intersects(MapBounds o) =>
      o.west <= east && o.east >= west && o.south <= north && o.north >= south;

  List<double> toJson() => [west, south, east, north];

  /// "W,S,E,N" — the MBTiles `metadata.bounds` spelling.
  String toCsv() => '$west,$south,$east,$north';

  @override
  bool operator ==(Object other) =>
      other is MapBounds && other.west == west && other.south == south &&
      other.east == east && other.north == north;
  @override
  int get hashCode => Object.hash(west, south, east, north);
  @override
  String toString() => 'MapBounds(${toCsv()})';
}

/// One downloadable file of a region (the whole .mbtiles or a split part).
class MapCatalogPart {
  final String url;
  final int bytes;
  final String sha256;
  const MapCatalogPart({required this.url, required this.bytes, required this.sha256});

  factory MapCatalogPart.fromJson(Map<String, Object?> j) => MapCatalogPart(
        url: _str(j, 'url'),
        bytes: _int(j, 'bytes'),
        sha256: _sha(j, 'sha256'),
      );

  Map<String, Object?> toJson() => {'url': url, 'bytes': bytes, 'sha256': sha256};

  /// This part with its [url] resolved against the catalogue's own URL, so a
  /// catalogue can list parts relative to itself ("v/2026-12-20/x.tsv.gz").
  /// Absolute URLs are returned unchanged.
  MapCatalogPart resolvedAgainst(String catalogUrl) =>
      MapCatalogPart(url: resolveCatalogUrl(catalogUrl, url), bytes: bytes, sha256: sha256);
}

/// [url] (absolute, or relative to the catalogue) as an absolute URL.
String resolveCatalogUrl(String catalogUrl, String url) {
  final u = Uri.tryParse(url);
  if (u != null && u.hasScheme) return url;
  final base = Uri.tryParse(catalogUrl);
  if (base == null || !base.hasScheme) return url;
  return base.resolve(url).toString();
}

/// One region of the catalogue (a raster MBTiles file).
class MapCatalogRegion {
  final String id;
  final String name;
  final String description;
  final MapBounds bounds;
  final int minZoom;
  final int maxZoom;
  /// Raster tile format inside the MBTiles: "jpg" or "png".
  final String format;
  final String attribution;
  final String license;
  /// ISO date (yyyy-mm-dd) the file was generated.
  final String updated;
  /// Size of the reassembled .mbtiles (= sum of part sizes).
  final int bytes;
  /// SHA-256 (lower-case hex) of the reassembled .mbtiles.
  final String sha256;
  final List<MapCatalogPart> parts;

  const MapCatalogRegion({
    required this.id,
    required this.name,
    this.description = '',
    required this.bounds,
    required this.minZoom,
    required this.maxZoom,
    required this.format,
    required this.attribution,
    this.license = '',
    this.updated = '',
    required this.bytes,
    required this.sha256,
    required this.parts,
  });

  /// More than one part → download all and concatenate in order.
  bool get isSplit => parts.length > 1;

  /// Sum of the part sizes (what the phone actually downloads).
  int get downloadBytes => parts.fold(0, (a, p) => a + p.bytes);

  /// Parts sizes add up to [bytes] (a sanity check for tooling and app).
  bool get partsConsistent => downloadBytes == bytes;

  /// Suggested local file name.
  String get fileName => '$id.mbtiles';

  factory MapCatalogRegion.fromJson(Map<String, Object?> j) {
    final id = _str(j, 'id');
    final partsRaw = j['parts'];
    if (partsRaw is! List || partsRaw.isEmpty) {
      throw MapCatalogParseException('region $id: parts must be a non-empty list');
    }
    final minZ = _int(j, 'minZoom'), maxZ = _int(j, 'maxZoom');
    if (minZ > maxZ || maxZ > 24) {
      throw MapCatalogParseException('region $id: bad zoom range $minZ–$maxZ');
    }
    final format = _str(j, 'format').toLowerCase();
    if (format != 'jpg' && format != 'png' && format != 'webp') {
      throw MapCatalogParseException('region $id: unsupported tile format "$format"');
    }
    return MapCatalogRegion(
      id: id,
      name: _str(j, 'name'),
      description: _optStr(j, 'description'),
      bounds: MapBounds.parse(j['bounds']),
      minZoom: minZ,
      maxZoom: maxZ,
      format: format,
      attribution: _str(j, 'attribution'),
      license: _optStr(j, 'license'),
      updated: _optStr(j, 'updated'),
      bytes: _int(j, 'bytes'),
      sha256: _sha(j, 'sha256'),
      parts: [
        for (final p in partsRaw)
          if (p is Map) MapCatalogPart.fromJson(p.cast<String, Object?>())
          else throw MapCatalogParseException('region $id: part must be an object'),
      ],
    );
  }

  Map<String, Object?> toJson() => {
        'id': id,
        'name': name,
        'description': description,
        'bounds': bounds.toJson(),
        'minZoom': minZoom,
        'maxZoom': maxZoom,
        'format': format,
        'attribution': attribution,
        'license': license,
        'updated': updated,
        'bytes': bytes,
        'sha256': sha256,
        'parts': [for (final p in parts) p.toJson()],
      };
}

/// File formats of POI packs this code can install.
const poiPackFormats = {'tsv', 'tsv.gz'};

/// One downloadable POI pack: a normalized reference table (the app's
/// `#qthrefs` TSV, usually gzip-compressed) for one POI category, merged on the
/// phone with the bundled table of that category. Same download contract as a
/// region: [parts] concatenated in order give the file whose SHA-256 is
/// [sha256].
class MapCatalogPoiPack {
  /// Catalogue id, unique among packs, e.g. "playground-north-america".
  final String id;
  /// Entry kind — always "poi" for now.
  final String kind;
  /// POI category id the pack extends (e.g. "playground").
  final String category;
  final String name;
  final String description;
  final MapBounds bounds;
  /// "tsv" or "tsv.gz" ([poiPackFormats]).
  final String format;
  /// Number of rows (POIs) in the pack.
  final int count;
  /// Monotonic pack version (yyyymmdd of the build); also on the file's
  /// `#pack` line. 0 = not given (then [updated] decides what is newer).
  final int version;
  final String attribution;
  final String license;
  final String updated;
  final int bytes;
  final String sha256;
  final List<MapCatalogPart> parts;

  const MapCatalogPoiPack({
    required this.id,
    this.kind = 'poi',
    required this.category,
    required this.name,
    this.description = '',
    required this.bounds,
    required this.format,
    required this.count,
    this.version = 0,
    required this.attribution,
    this.license = '',
    this.updated = '',
    required this.bytes,
    required this.sha256,
    required this.parts,
  });

  bool get isSplit => parts.length > 1;
  int get downloadBytes => parts.fold(0, (a, p) => a + p.bytes);
  bool get partsConsistent => downloadBytes == bytes;

  /// Suggested local file name of the downloaded pack.
  String get fileName => format == 'tsv.gz' ? '$id.tsv.gz' : '$id.tsv';

  /// True for an entry this code can use (kind "poi", known file format).
  static bool isSupported(Map<String, Object?> j) =>
      (j['kind'] ?? 'poi') == 'poi' && poiPackFormats.contains('${j['format'] ?? ''}'.toLowerCase());

  factory MapCatalogPoiPack.fromJson(Map<String, Object?> j) {
    final id = _str(j, 'id');
    final kind = j['kind'] is String ? j['kind'] as String : 'poi';
    if (kind != 'poi') throw MapCatalogParseException('pack $id: unsupported kind "$kind"');
    final partsRaw = j['parts'];
    if (partsRaw is! List || partsRaw.isEmpty) {
      throw MapCatalogParseException('pack $id: parts must be a non-empty list');
    }
    final format = _str(j, 'format').toLowerCase();
    if (!poiPackFormats.contains(format)) {
      throw MapCatalogParseException('pack $id: unsupported format "$format"');
    }
    return MapCatalogPoiPack(
      id: id,
      kind: kind,
      category: _str(j, 'category'),
      name: _str(j, 'name'),
      description: _optStr(j, 'description'),
      bounds: MapBounds.parse(j['bounds']),
      format: format,
      count: _int(j, 'count'),
      version: j['version'] == null ? 0 : _int(j, 'version'),
      attribution: _str(j, 'attribution'),
      license: _optStr(j, 'license'),
      updated: _optStr(j, 'updated'),
      bytes: _int(j, 'bytes'),
      sha256: _sha(j, 'sha256'),
      parts: [
        for (final p in partsRaw)
          if (p is Map) MapCatalogPart.fromJson(p.cast<String, Object?>())
          else throw MapCatalogParseException('pack $id: part must be an object'),
      ],
    );
  }

  Map<String, Object?> toJson() => {
        'id': id,
        'kind': kind,
        'category': category,
        'name': name,
        'description': description,
        'bounds': bounds.toJson(),
        'format': format,
        'count': count,
        'version': version,
        'attribution': attribution,
        'license': license,
        'updated': updated,
        'bytes': bytes,
        'sha256': sha256,
        'parts': [for (final p in parts) p.toJson()],
      };
}

/// The whole catalogue.
class MapCatalog {
  final int format;
  final String generated;
  final List<MapCatalogRegion> regions;
  /// Downloadable POI packs (top-level "poiPacks"; absent in older catalogues).
  final List<MapCatalogPoiPack> poiPacks;

  const MapCatalog(
      {this.format = mapCatalogFormat, this.generated = '', this.regions = const [], this.poiPacks = const []});

  /// Parses catalogue JSON text. Throws [MapCatalogFormatException] for a
  /// newer major format and [MapCatalogParseException] for malformed input.
  factory MapCatalog.parse(String text) {
    final Object? root;
    try {
      root = jsonDecode(text);
    } on FormatException catch (e) {
      throw MapCatalogParseException('not JSON: ${e.message}');
    }
    if (root is! Map) throw const MapCatalogParseException('catalogue must be a JSON object');
    return MapCatalog.fromJson(root.cast<String, Object?>());
  }

  factory MapCatalog.fromJson(Map<String, Object?> j) {
    final f = j['format'];
    if (f is! num) throw const MapCatalogParseException('missing "format"');
    final major = f.floor();
    if (major > mapCatalogFormat) throw MapCatalogFormatException(major);
    if (major < 1) throw MapCatalogParseException('bad format $f');
    final regionsRaw = j['regions'] ?? const [];
    if (regionsRaw is! List) throw const MapCatalogParseException('"regions" must be a list');
    final regions = <MapCatalogRegion>[];
    final seen = <String>{};
    for (final r in regionsRaw) {
      if (r is! Map) throw const MapCatalogParseException('region must be an object');
      final region = MapCatalogRegion.fromJson(r.cast<String, Object?>());
      if (!seen.add(region.id)) throw MapCatalogParseException('duplicate region id ${region.id}');
      regions.add(region);
    }
    final packsRaw = j['poiPacks'] ?? const [];
    if (packsRaw is! List) throw const MapCatalogParseException('"poiPacks" must be a list');
    final packs = <MapCatalogPoiPack>[];
    final seenPacks = <String>{};
    for (final p in packsRaw) {
      if (p is! Map) throw const MapCatalogParseException('POI pack must be an object');
      final m = p.cast<String, Object?>();
      if (!MapCatalogPoiPack.isSupported(m)) continue; // a newer kind / format
      final pack = MapCatalogPoiPack.fromJson(m);
      if (!seenPacks.add(pack.id)) throw MapCatalogParseException('duplicate POI pack id ${pack.id}');
      packs.add(pack);
    }
    return MapCatalog(format: major, generated: _optStr(j, 'generated'), regions: regions, poiPacks: packs);
  }

  MapCatalogPoiPack? poiPack(String id) {
    for (final p in poiPacks) {
      if (p.id == id) return p;
    }
    return null;
  }

  /// Packs extending POI category [categoryId].
  List<MapCatalogPoiPack> poiPacksFor(String categoryId) =>
      [for (final p in poiPacks) if (p.category == categoryId) p];

  /// A copy with [pack] added, or replacing the pack with the same id.
  MapCatalog withPoiPack(MapCatalogPoiPack pack, {String? generated}) {
    final list = [...poiPacks];
    final i = list.indexWhere((p) => p.id == pack.id);
    if (i >= 0) {
      list[i] = pack;
    } else {
      list.add(pack);
    }
    return MapCatalog(format: format, generated: generated ?? this.generated, regions: regions, poiPacks: list);
  }

  MapCatalogRegion? region(String id) {
    for (final r in regions) {
      if (r.id == id) return r;
    }
    return null;
  }

  /// Sum of all regions' download sizes.
  int get totalBytes => regions.fold(0, (a, r) => a + r.downloadBytes);

  /// A copy with [region] added, or replacing the region with the same id
  /// (keeping its position).
  MapCatalog withRegion(MapCatalogRegion region, {String? generated}) {
    final list = [...regions];
    final i = list.indexWhere((r) => r.id == region.id);
    if (i >= 0) {
      list[i] = region;
    } else {
      list.add(region);
    }
    return MapCatalog(format: format, generated: generated ?? this.generated, regions: list, poiPacks: poiPacks);
  }

  Map<String, Object?> toJson() => {
        'format': format,
        'generated': generated,
        'regions': [for (final r in regions) r.toJson()],
        if (poiPacks.isNotEmpty) 'poiPacks': [for (final p in poiPacks) p.toJson()],
      };

  /// Pretty JSON with a trailing newline (stable diffs).
  String encode() => '${const JsonEncoder.withIndent('  ').convert(toJson())}\n';
}

/// Human-readable size, e.g. "812 MB", "1.9 GB" (decimal units, as phones show).
String formatMapBytes(int bytes) {
  if (bytes < 1000) return '$bytes B';
  const units = ['kB', 'MB', 'GB', 'TB'];
  var v = bytes / 1000;
  var u = 0;
  while (v >= 1000 && u < units.length - 1) {
    v /= 1000;
    u++;
  }
  return '${v >= 100 ? v.toStringAsFixed(0) : v.toStringAsFixed(1)} ${units[u]}';
}

String _str(Map<String, Object?> j, String k) {
  final v = j[k];
  if (v is! String || v.isEmpty) throw MapCatalogParseException('missing or empty "$k"');
  return v;
}

String _optStr(Map<String, Object?> j, String k) {
  final v = j[k];
  return v is String ? v : '';
}

int _int(Map<String, Object?> j, String k) {
  final v = j[k];
  if (v is int && v >= 0) return v;
  if (v is double && v >= 0 && v == v.roundToDouble()) return v.toInt();
  throw MapCatalogParseException('"$k" must be a non-negative integer');
}

final _hex64 = RegExp(r'^[0-9a-f]{64}$');

String _sha(Map<String, Object?> j, String k) {
  final v = _str(j, k).toLowerCase();
  if (!_hex64.hasMatch(v)) throw MapCatalogParseException('"$k" must be 64 hex digits');
  return v;
}
