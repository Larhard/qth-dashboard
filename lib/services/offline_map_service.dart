import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_map_mbtiles/flutter_map_mbtiles.dart';
import 'package:get_storage/get_storage.dart';
import 'package:path_provider/path_provider.dart';
// Transitive dependency of flutter_map_mbtiles (mbtiles → sqlite3). Used to read
// the raw metadata table so validation does not depend on mbtiles' parser,
// which throws on non-numeric zooms or unknown `type` values.
import 'package:sqlite3/sqlite3.dart';

import '../map/map_tiles.dart';

/// A user-imported raster MBTiles file shown under the map overlays (phone only).
///
/// PHONE-ONLY: this file imports flutter_map_mbtiles / sqlite3 (dart:ffi) and
/// must never be reachable from the web planner's import graph.
///
/// No network, ever: the file comes from the device (Android document picker);
/// the native side streams it straight into the app-support directory so a
/// multi-GB file is never loaded into memory.
class OfflineMapService {
  OfflineMapService._();
  static final instance = OfflineMapService._();

  static const _ch = MethodChannel('qth_helper/file_picker');
  static final _store = GetStorage();
  static const _key = 'offline_map';
  static const _dirName = 'offline_map';

  Directory? _dir;
  OfflineMapInfo? _info;
  bool _loaded = false;

  /// The installed map, if any (call [ensureLoaded] first).
  OfflineMapInfo? get info => _info;

  String? get path => _info == null || _dir == null ? null : '${_dir!.path}/${_info!.fileName}';

  /// Reads the persisted description and checks the file is still there.
  /// Lazy (first map / settings visit) so app start pays nothing.
  Future<OfflineMapInfo?> ensureLoaded() async {
    if (_loaded) return _info;
    _dir ??= Directory('${(await getApplicationSupportDirectory()).path}/$_dirName');
    final raw = _store.read<Map>(_key);
    OfflineMapInfo? info;
    if (raw != null) {
      try {
        info = OfflineMapInfo.fromJson(Map<String, dynamic>.from(raw));
      } catch (_) {}
    }
    if (info != null && !File('${_dir!.path}/${info.fileName}').existsSync()) info = null;
    if (info == null && raw != null) await _store.remove(_key);
    _info = info;
    _loaded = true;
    return info;
  }

  /// Lets the user pick a file, copies it into app storage and validates it.
  /// Returns null when the user cancelled. Throws [OfflineMapException] with a
  /// user-facing message when the file can't be used (the copy is deleted).
  Future<OfflineMapInfo?> import() async {
    await ensureLoaded();
    final dir = _dir!;
    if (!dir.existsSync()) dir.createSync(recursive: true);
    final tmp = File('${dir.path}/import.tmp');
    if (tmp.existsSync()) tmp.deleteSync();

    final Map? picked;
    try {
      picked = await _ch.invokeMethod<Map>('pickFileToPath', {'dest': tmp.path});
    } on PlatformException catch (e) {
      if (tmp.existsSync()) tmp.deleteSync();
      throw OfflineMapException(e.code == 'NO_SPACE'
          ? 'Not enough free storage for this map file.'
          : 'Could not copy the file: ${e.message ?? e.code}');
    }
    if (picked == null) return null; // cancelled

    final name = '${picked['name'] ?? 'map.mbtiles'}';
    final OfflineMapInfo info;
    try {
      final meta = await compute(readMbtilesMetadata, tmp.path);
      final fileName = 'map_${DateTime.now().millisecondsSinceEpoch}.mbtiles';
      info = validateMbtiles(meta, fileName: fileName, displayName: name, sizeBytes: tmp.lengthSync());
    } on FormatException catch (e) {
      if (tmp.existsSync()) tmp.deleteSync();
      throw OfflineMapException(e.message);
    } catch (e) {
      if (tmp.existsSync()) tmp.deleteSync();
      throw const OfflineMapException('This file is not a readable MBTiles (SQLite) map.');
    }

    // One map at a time: drop the previous file(s), then move the new one in.
    // A fresh file name per import means no map screen can hold the new path open.
    for (final f in dir.listSync().whereType<File>()) {
      if (f.path != tmp.path) {
        try {
          f.deleteSync();
        } catch (_) {}
      }
    }
    tmp.renameSync('${dir.path}/${info.fileName}');
    _info = info;
    await _store.write(_key, info.toJson());
    return info;
  }

  /// Deletes the installed map.
  Future<void> remove() async {
    await ensureLoaded();
    final p = path;
    _info = null;
    await _store.remove(_key);
    if (p != null) {
      try {
        File(p).deleteSync();
      } catch (_) {}
    }
  }

  /// Tiles for one map screen, or null when no map is installed. Build ONCE per
  /// map screen: flutter_map disposes the provider (closing the database) when
  /// the map goes away.
  ProviderTiles? buildTiles() {
    final i = _info, p = path;
    if (i == null || p == null) return null;
    return ProviderTiles(
      provider: MbTilesTileProvider.fromPath(path: p),
      attribution: i.attribution,
      minNativeZoom: i.minZoom ?? 0,
      maxNativeZoom: i.maxZoom ?? 19,
    );
  }
}

class OfflineMapException implements Exception {
  final String message;
  const OfflineMapException(this.message);
  @override
  String toString() => message;
}

/// What the app knows about the installed MBTiles file.
class OfflineMapInfo {
  /// File name inside the app's offline-map directory.
  final String fileName;

  /// Tileset name (metadata `name`, else the picked file's name).
  final String name;

  /// png / jpg / webp.
  final String format;
  final int sizeBytes;

  /// west, south, east, north (degrees) or null when unknown.
  final List<double>? bounds;
  final int? minZoom;
  final int? maxZoom;

  /// Plain-text attribution shown on the map (never empty).
  final String attribution;

  const OfflineMapInfo({
    required this.fileName,
    required this.name,
    required this.format,
    required this.sizeBytes,
    required this.attribution,
    this.bounds,
    this.minZoom,
    this.maxZoom,
  });

  Map<String, dynamic> toJson() => {
        'file': fileName,
        'name': name,
        'format': format,
        'size': sizeBytes,
        'attribution': attribution,
        if (bounds != null) 'bounds': bounds,
        if (minZoom != null) 'minZoom': minZoom,
        if (maxZoom != null) 'maxZoom': maxZoom,
      };

  factory OfflineMapInfo.fromJson(Map<String, dynamic> j) => OfflineMapInfo(
        fileName: j['file'] as String,
        name: j['name'] as String,
        format: j['format'] as String,
        sizeBytes: (j['size'] as num).toInt(),
        attribution: j['attribution'] as String,
        bounds: (j['bounds'] as List?)?.map((e) => (e as num).toDouble()).toList(),
        minZoom: (j['minZoom'] as num?)?.toInt(),
        maxZoom: (j['maxZoom'] as num?)?.toInt(),
      );

  /// e.g. "1.4 GB" / "350 MB".
  String get sizeText => formatBytes(sizeBytes);

  String get zoomText => minZoom == null && maxZoom == null ? 'zoom ?' : 'zoom ${minZoom ?? '?'}–${maxZoom ?? '?'}';

  String get boundsText {
    final b = bounds;
    if (b == null) return 'bounds unknown';
    String f(double v) => v.toStringAsFixed(2);
    return 'W ${f(b[0])} S ${f(b[1])} E ${f(b[2])} N ${f(b[3])}';
  }
}

/// Fallback attribution when the file has none.
const kOfflineMapDefaultAttribution = 'Offline map';

String formatBytes(int b) {
  if (b >= 1 << 30) return '${(b / (1 << 30)).toStringAsFixed(1)} GB';
  if (b >= 1 << 20) return '${(b / (1 << 20)).toStringAsFixed(b >= 100 << 20 ? 0 : 1)} MB';
  if (b >= 1 << 10) return '${(b / (1 << 10)).toStringAsFixed(0)} kB';
  return '$b B';
}

/// Raw facts read from an MBTiles file: the metadata table as strings plus the
/// keys `_hasTiles` ('1' if a `tiles` table/view exists), `_tileMagic` (hex of
/// the first bytes of one tile, only when `format` is missing) and
/// `_minZoom`/`_maxZoom` from the tiles (only when the metadata lacks them).
///
/// Opens the file read-only. Runs in a background isolate via [compute]
/// (top-level function). Throws if the file is not an SQLite database.
Map<String, String> readMbtilesMetadata(String path) {
  final db = sqlite3.open(path, mode: OpenMode.readOnly);
  try {
    final out = <String, String>{};
    final hasMeta = db.select("SELECT 1 FROM sqlite_master WHERE name = 'metadata'").isNotEmpty;
    if (hasMeta) {
      for (final row in db.select('SELECT name, value FROM metadata')) {
        final k = row['name'], v = row['value'];
        if (k is String && v != null) out[k.toLowerCase()] = '$v';
      }
    }
    final hasTiles = db.select("SELECT 1 FROM sqlite_master WHERE name = 'tiles'").isNotEmpty;
    out['_hasTiles'] = hasTiles ? '1' : '0';
    if (hasTiles) {
      if (!out.containsKey('format')) {
        final r = db.select('SELECT substr(tile_data, 1, 12) AS head FROM tiles LIMIT 1');
        final head = r.isEmpty ? null : r.first['head'];
        if (head is List<int>) {
          out['_tileMagic'] = head.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
        }
      }
      if (!out.containsKey('minzoom') || !out.containsKey('maxzoom')) {
        final r = db.select('SELECT MIN(zoom_level) AS lo, MAX(zoom_level) AS hi FROM tiles');
        if (r.isNotEmpty) {
          if (r.first['lo'] != null) out['_minZoom'] = '${r.first['lo']}';
          if (r.first['hi'] != null) out['_maxZoom'] = '${r.first['hi']}';
        }
      }
    }
    return out;
  } finally {
    db.close();
  }
}

/// Tile format from the first bytes of a tile (hex), or null if unknown.
/// gzip / raw protobuf → 'pbf'.
String? sniffTileFormat(String hex) {
  if (hex.startsWith('89504e47')) return 'png';
  if (hex.startsWith('ffd8ff')) return 'jpg';
  if (hex.startsWith('52494646') && hex.length >= 24 && hex.substring(16, 24) == '57454250') return 'webp';
  if (hex.startsWith('1f8b')) return 'pbf';
  return null;
}

/// Normalises a metadata `format` value (also accepts media types).
String? normaliseFormat(String? f) => switch (f?.trim().toLowerCase()) {
      'png' || 'image/png' => 'png',
      'jpg' || 'jpeg' || 'image/jpeg' || 'image/jpg' => 'jpg',
      'webp' || 'image/webp' => 'webp',
      'pbf' || 'mvt' || 'application/x-protobuf' || 'application/vnd.mapbox-vector-tile' => 'pbf',
      null || '' => null,
      final other => other,
    };

/// Validates facts from [readMbtilesMetadata]. Throws [FormatException] with a
/// user-facing message for vector (pbf) files, unknown formats or files
/// without tiles.
OfflineMapInfo validateMbtiles(
  Map<String, String> meta, {
  required String fileName,
  required String displayName,
  required int sizeBytes,
}) {
  if (meta['_hasTiles'] != '1') {
    throw const FormatException('This file has no map tiles — is it an MBTiles file?');
  }
  final format = normaliseFormat(meta['format']) ??
      (meta['_tileMagic'] == null ? null : sniffTileFormat(meta['_tileMagic']!));
  if (format == 'pbf') {
    throw const FormatException('This is a vector MBTiles file (pbf). Only raster maps '
        '(PNG, JPEG or WebP tiles) can be shown — export the map as raster tiles.');
  }
  if (format == null || !const {'png', 'jpg', 'webp'}.contains(format)) {
    throw FormatException('Unsupported tile format "${meta['format'] ?? 'unknown'}". '
        'Only raster MBTiles (PNG, JPEG or WebP) are supported.');
  }

  List<double>? bounds;
  final parts = meta['bounds']?.split(',').map((s) => double.tryParse(s.trim())).toList();
  if (parts != null && parts.length == 4 && parts.every((v) => v != null)) {
    final b = parts.cast<double>();
    if (b[0] >= -180 && b[2] <= 180 && b[1] >= -90 && b[3] <= 90 && b[1] < b[3]) bounds = b;
  }

  int? zoom(String key, String fallback) {
    final v = double.tryParse(meta[key]?.trim() ?? '') ?? double.tryParse(meta[fallback] ?? '');
    return v?.round().clamp(0, 24);
  }

  final name = meta['name']?.trim();
  final attr = plainAttribution(meta['attribution']);
  return OfflineMapInfo(
    fileName: fileName,
    name: name == null || name.isEmpty ? displayName : name,
    format: format,
    sizeBytes: sizeBytes,
    bounds: bounds,
    minZoom: zoom('minzoom', '_minZoom'),
    maxZoom: zoom('maxzoom', '_maxZoom'),
    attribution: attr.isEmpty ? kOfflineMapDefaultAttribution : attr,
  );
}

/// MBTiles `attribution` is often HTML (`<a href=…>© OpenStreetMap</a>`):
/// strip tags, decode the common entities, collapse whitespace.
String plainAttribution(String? html) {
  if (html == null) return '';
  var s = html.replaceAll(RegExp(r'<[^>]*>'), ' ');
  s = s
      .replaceAll('&copy;', '©')
      .replaceAll('&nbsp;', ' ')
      .replaceAll('&lt;', '<')
      .replaceAll('&gt;', '>')
      .replaceAll('&quot;', '"')
      .replaceAll('&#39;', "'")
      .replaceAll('&amp;', '&');
  s = s.replaceAllMapped(RegExp(r'&#(\d{1,6});'), (m) {
    final c = int.parse(m[1]!);
    return c > 0 && c <= 0x10FFFF ? String.fromCharCode(c) : ' ';
  });
  return s.replaceAll(RegExp(r'\s+'), ' ').trim();
}
