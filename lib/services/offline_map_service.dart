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
import 'gugik_tiles.dart';

/// Raster MBTiles files shown under the map overlays (phone only): imported
/// from the device, downloaded from the catalogue / a link, or the GUGiK aerial
/// photo downloader. Several maps can be installed; ONE is active (shown by the
/// map's "Offline map file" layer).
///
/// PHONE-ONLY: this file imports flutter_map_mbtiles / sqlite3 (dart:ffi) and
/// must never be reachable from the web planner's import graph.
///
/// No network here: files come from the device (Android document picker, the
/// native side streams it into the app-support directory so a multi-GB file is
/// never loaded into memory) or from [installFromFile] (downloads).
class OfflineMapService {
  OfflineMapService._();
  static final instance = OfflineMapService._();

  static const _ch = MethodChannel('qth_helper/file_picker');
  static final _store = GetStorage();
  static const _legacyKey = 'offline_map'; // S4: one map
  static const _listKey = 'offline_maps';
  static const _activeKey = 'offline_map_active';
  // fileName → "size:mtimeMs" of the file as last repaired / checked
  // ([repairMbtilesMetadata] runs once per file version, not every launch).
  static const _repairedKey = 'offline_map_repaired';
  static const _dirName = 'offline_map';

  Directory? _dir;
  final _maps = <OfflineMapInfo>[];
  String? _active;
  bool _loaded = false;

  /// Bumps when maps are installed, removed or the active one changes.
  final revision = ValueNotifier<int>(0);

  /// The active map, if any (call [ensureLoaded] first).
  OfflineMapInfo? get info {
    for (final m in _maps) {
      if (m.fileName == _active) return m;
    }
    return _maps.isEmpty ? null : _maps.first;
  }

  /// Every installed map, newest last.
  List<OfflineMapInfo> get maps => List.unmodifiable(_maps);

  /// The directory holding installed maps (after [ensureLoaded]).
  Directory? get directory => _dir;

  String? get path => pathOf(info);

  String? pathOf(OfflineMapInfo? m) => m == null || _dir == null ? null : '${_dir!.path}/${m.fileName}';

  /// Reads the persisted list and checks the files are still there.
  /// Lazy (first map / settings visit) so app start pays nothing. Concurrent
  /// callers share one load (an install never races the orphan clean-up).
  Future<OfflineMapInfo?> ensureLoaded() async {
    if (_loaded) return info;
    final f = _loading ??= _load();
    try {
      return await f;
    } finally {
      if (identical(_loading, f)) _loading = null;
    }
  }

  Future<OfflineMapInfo?>? _loading;

  /// Installed map files and their SQLite sidecars (`-wal`, `-shm`, `-journal`).
  static final _mapFileName = RegExp(r'^(map_.*\.mbtiles)(-wal|-shm|-journal)?$');

  /// Deletes files left by a kill at a bad moment: a map moved in but never
  /// listed (install interrupted before it was saved) and a stale `import.tmp`.
  /// Runs once per load, before any install can start (installs await the load).
  void _deleteOrphans(Iterable<OfflineMapInfo> listed) {
    final dir = _dir!;
    if (!dir.existsSync()) return;
    final keep = {for (final m in listed) m.fileName};
    for (final f in dir.listSync().whereType<File>()) {
      final n = f.uri.pathSegments.last;
      final m = _mapFileName.firstMatch(n);
      if (n == 'import.tmp' || (m != null && !keep.contains(m[1]))) {
        try {
          f.deleteSync();
        } catch (_) {}
      }
    }
  }

  Future<OfflineMapInfo?> _load() async {
    _dir ??= Directory('${(await getApplicationSupportDirectory()).path}/$_dirName');
    final list = <OfflineMapInfo>[];
    var dirty = false;
    final rawList = _store.read<List>(_listKey);
    final legacy = _store.read<Map>(_legacyKey);
    for (final raw in [...?rawList, if (legacy != null) legacy]) {
      try {
        list.add(OfflineMapInfo.fromJson(Map<String, dynamic>.from(raw as Map)));
      } catch (_) {
        dirty = true;
      }
    }
    final before = list.length;
    list.removeWhere((m) => !File('${_dir!.path}/${m.fileName}').existsSync());
    _deleteOrphans(list);
    _maps
      ..clear()
      ..addAll(list);
    // Maps installed before the metadata repair existed (e.g. our region maps
    // with a date `version`) could not be opened by the map layer. Once per
    // file version: a file whose size + mtime match the stamp saved after its
    // last repair / check is not opened again.
    final stamps = _repairStamps();
    final newStamps = <String, String>{};
    for (final m in list) {
      final path = '${_dir!.path}/${m.fileName}';
      final before = fileStamp(path);
      if (before != null && stamps[m.fileName] == before) {
        newStamps[m.fileName] = before;
        continue;
      }
      try {
        await compute(repairMbtilesMetadata, [path, m.format]);
        repairRuns++;
        final after = fileStamp(path);
        if (after != null) newStamps[m.fileName] = after;
      } catch (_) {}
    }
    if (!mapEquals(stamps, newStamps)) await _store.write(_repairedKey, newStamps);
    _active = _store.read<String>(_activeKey) ?? (legacy == null ? null : list.lastOrNull?.fileName);
    if (dirty || legacy != null || list.length != before) await _persist();
    if (legacy != null) await _store.remove(_legacyKey);
    _loaded = true;
    return info;
  }

  Map<String, String> _repairStamps() {
    final raw = _store.read<Map>(_repairedKey);
    return raw == null ? {} : {for (final e in raw.entries) '${e.key}': '${e.value}'};
  }

  /// Saves [fileName]'s current stamp (after an install's repair).
  Future<void> _stampRepaired(String fileName) async {
    final st = fileStamp(pathOf(_maps.firstWhere((m) => m.fileName == fileName))!);
    if (st == null) return;
    await _store.write(_repairedKey, {..._repairStamps(), fileName: st});
  }

  /// "size:mtimeMs" of the file at [path], or null when it can't be read.
  @visibleForTesting
  static String? fileStamp(String path) {
    try {
      final st = File(path).statSync();
      if (st.type == FileSystemEntityType.notFound) return null;
      return '${st.size}:${st.modified.millisecondsSinceEpoch}';
    } catch (_) {
      return null;
    }
  }

  /// Test hook: how many metadata repairs ran on load.
  @visibleForTesting
  int repairRuns = 0;

  Future<void> _persist() async {
    if (_maps.isEmpty) {
      await _store.remove(_listKey);
      await _store.remove(_activeKey);
    } else {
      await _store.write(_listKey, [for (final m in _maps) m.toJson()]);
      await _store.write(_activeKey, info!.fileName);
    }
    revision.value++;
  }

  /// Makes [fileName] the map shown by the "Offline map file" layer.
  Future<void> setActive(String fileName) async {
    await ensureLoaded();
    if (!_maps.any((m) => m.fileName == fileName)) return;
    _active = fileName;
    await _persist();
  }

  /// Lets the user pick a file, copies it into app storage and validates it.
  /// Returns null when the user cancelled. Throws [OfflineMapException] with a
  /// user-facing message when the file can't be used (the copy is deleted).
  /// The new map becomes the active one.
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
    return installFromFile(tmp.path, displayName: '${picked['name'] ?? 'map.mbtiles'}');
  }

  /// Validates the MBTiles at [path] and MOVES it into the map directory
  /// (rename: same file system as the app-support dir, no copy), then makes it
  /// the active map. [fallbackAttribution] is used when the file's metadata
  /// has none (e.g. the catalogue's attribution). Throws [OfflineMapException]
  /// when the file can't be used — the file is deleted then.
  Future<OfflineMapInfo> installFromFile(String path,
      {required String displayName, String? fallbackAttribution}) async {
    await ensureLoaded();
    final dir = _dir!;
    if (!dir.existsSync()) dir.createSync(recursive: true);
    final src = File(path);
    void drop() {
      try {
        if (src.existsSync()) src.deleteSync();
      } catch (_) {}
    }

    OfflineMapInfo info;
    try {
      final meta = await compute(readMbtilesMetadata, path);
      final fileName = 'map_${DateTime.now().microsecondsSinceEpoch}.mbtiles';
      info = validateMbtiles(meta, fileName: fileName, displayName: displayName, sizeBytes: src.lengthSync());
    } on FormatException catch (e) {
      drop();
      throw OfflineMapException(e.message);
    } catch (e) {
      drop();
      throw const OfflineMapException('This file is not a readable MBTiles (SQLite) map.');
    }
    try {
      await compute(repairMbtilesMetadata, [path, info.format]);
    } catch (_) {
      // Best effort: an unrepairable file still installs; the map reports it.
    }
    if (info.attribution == kOfflineMapDefaultAttribution &&
        fallbackAttribution != null && fallbackAttribution.trim().isNotEmpty) {
      info = info.withAttribution(fallbackAttribution.trim());
    }
    try {
      src.renameSync('${dir.path}/${info.fileName}');
    } on FileSystemException {
      // Different file system (should not happen inside app support): copy.
      await src.copy('${dir.path}/${info.fileName}');
      drop();
    }
    _maps.add(info);
    _active = info.fileName;
    await _persist();
    await _stampRepaired(info.fileName); // repaired above: not again on the next start
    return info;
  }

  /// Deletes an installed map ([fileName], default: the active one).
  Future<void> remove([String? fileName]) async {
    await ensureLoaded();
    final m = fileName == null ? info : _maps.where((m) => m.fileName == fileName).firstOrNull;
    if (m == null) return;
    final p = pathOf(m);
    _maps.remove(m);
    if (_active == m.fileName) _active = _maps.lastOrNull?.fileName;
    await _persist();
    if (p != null) {
      try {
        File(p).deleteSync();
      } catch (_) {}
    }
  }

  /// Deletes [fileName], the version a newly installed map [keep] replaced
  /// (a region update), and returns the bytes it used — or null when nothing
  /// was removed: [fileName] isn't installed, is [keep], or is still the
  /// active map (never deleted), or [keep] isn't installed. A map open on a
  /// map screen right now leaves the list at once and its file is deleted
  /// when that screen closes the database (it switches to the new active
  /// map on [revision]); a kill before that leaves an orphan the next load
  /// deletes.
  Future<int?> removeSuperseded(String fileName, {required String keep}) async {
    await ensureLoaded();
    final m = _maps.where((m) => m.fileName == fileName).firstOrNull;
    if (m == null || fileName == keep || !_maps.any((x) => x.fileName == keep)) return null;
    if (info?.fileName == fileName) return null; // still the active map
    final bytes = _bytesOnDisk(fileName) ?? m.sizeBytes;
    _maps.remove(m);
    await _store.write(_repairedKey, {..._repairStamps()}..remove(fileName));
    await _persist();
    if ((_openCount[fileName] ?? 0) > 0) {
      _deleteWhenClosed.add(fileName);
    } else {
      _deleteFiles(fileName);
    }
    return bytes;
  }

  /// The map file and its SQLite sidecars, bytes (null: no main file).
  int? _bytesOnDisk(String fileName) {
    final dir = _dir;
    if (dir == null) return null;
    final main = File('${dir.path}/$fileName');
    if (!main.existsSync()) return null;
    var n = main.lengthSync();
    for (final sfx in const ['-wal', '-shm', '-journal']) {
      final f = File('${dir.path}/$fileName$sfx');
      if (f.existsSync()) n += f.lengthSync();
    }
    return n;
  }

  void _deleteFiles(String fileName) {
    final dir = _dir;
    if (dir == null) return;
    for (final sfx in const ['', '-wal', '-shm', '-journal']) {
      try {
        final f = File('${dir.path}/$fileName$sfx');
        if (f.existsSync()) f.deleteSync();
      } catch (_) {}
    }
  }

  /// Map files with an open tile provider (a map screen shows them).
  final _openCount = <String, int>{};
  final _deleteWhenClosed = <String>{};

  /// Whether a tile provider of [fileName] is open (a map screen shows it).
  bool isOpen(String fileName) => (_openCount[fileName] ?? 0) > 0;

  void _closed(String fileName) {
    final n = (_openCount[fileName] ?? 1) - 1;
    if (n > 0) {
      _openCount[fileName] = n;
      return;
    }
    _openCount.remove(fileName);
    if (_deleteWhenClosed.remove(fileName) && !_maps.any((m) => m.fileName == fileName)) _deleteFiles(fileName);
  }

  /// Tiles for one map screen, or null when no map is installed. Build ONCE per
  /// map screen: flutter_map disposes the provider (closing the database) when
  /// the map goes away.
  ProviderTiles? buildTiles() {
    final i = info, p = path;
    if (i == null || p == null) return null;
    final name = i.fileName;
    _openCount[name] = (_openCount[name] ?? 0) + 1;
    return ProviderTiles(
      provider: _TrackedMbTilesProvider(p, () => _closed(name)),
      attribution: i.attribution,
      minNativeZoom: i.minZoom ?? 0,
      maxNativeZoom: i.maxZoom ?? 19,
      // Our orthophoto download (and other GUGiK exports) are aerial photos:
      // night mode must not invert them. Detected from the attribution the
      // ortho downloader writes into the MBTiles metadata.
      photo: GugikOrtho.isOrthoAttribution(i.attribution),
    );
  }

  /// Test seam: forget the in-memory state so the next [ensureLoaded] re-reads storage.
  @visibleForTesting
  void resetForTest() {
    _loaded = false;
    _loading = null;
    _maps.clear();
    _active = null;
    _openCount.clear();
    _deleteWhenClosed.clear();
    repairRuns = 0;
  }
}

/// [MbTilesTileProvider] that reports when it closed its database (so a
/// replaced map file can be deleted once no map screen reads it).
class _TrackedMbTilesProvider extends MbTilesTileProvider {
  _TrackedMbTilesProvider(String path, this._onClosed) : super.fromPath(path: path);
  final VoidCallback _onClosed;
  bool _disposed = false;

  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    try {
      super.dispose();
    } finally {
      _onClosed();
    }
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

  OfflineMapInfo withAttribution(String a) => OfflineMapInfo(
      fileName: fileName, name: name, format: format, sizeBytes: sizeBytes,
      attribution: a, bounds: bounds, minZoom: minZoom, maxZoom: maxZoom);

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
/// keys `_hasTiles` ('1' if a `tiles` table/view exists), `_anyTile` ('1' if it
/// has at least one row, only when `_hasTiles`), `_tileMagic` (hex of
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
      out['_anyTile'] = db.select('SELECT 1 FROM tiles LIMIT 1').isEmpty ? '0' : '1';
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

/// Makes an MBTiles file's metadata readable by `package:mbtiles` (used by
/// the map layer), which throws on values it can't parse — and the map then
/// can't show the file at all. Our own region maps (before 2026-12-22) stored
/// `version` as a date ("2026.12.20"); other tools write odd `type`, `bounds`
/// or zoom values. Fixes in place (the file lives in app storage): a dotted
/// date version becomes its digits ("20261220"), any other unparsable
/// numeric / bounds / center / type value is removed (all optional), a
/// missing `name` / `format` is filled in ([format] = the validated format).
/// Returns how many rows changed (0 = file untouched). Idempotent; runs in a
/// background isolate via [compute] with `[path, format]`.
int repairMbtilesMetadata(List<String> args) {
  final path = args[0], format = args.length > 1 ? args[1] : null;
  final db = sqlite3.open(path);
  try {
    if (db.select("SELECT 1 FROM sqlite_master WHERE name = 'metadata'").isEmpty) return 0;
    final meta = <String, String>{};
    for (final row in db.select('SELECT name, value FROM metadata')) {
      final k = row['name'], v = row['value'];
      if (k is String && v != null) meta[k] = '$v';
    }
    bool isNum(String v) => double.tryParse(v.trim()) != null;
    bool nums(String v, int n) {
      final parts = v.split(',');
      return parts.length == n && parts.every(isNum);
    }

    final set = <String, String>{}, drop = <String>[];
    meta.forEach((k, v) {
      switch (k) {
        case 'version':
          if (!isNum(v)) {
            final digits = v.replaceAll(RegExp(r'[^0-9]'), '');
            if (digits.isNotEmpty && digits.length <= 15) {
              set[k] = digits;
            } else {
              drop.add(k);
            }
          }
        case 'minzoom' || 'maxzoom':
          if (!isNum(v)) drop.add(k);
        case 'bounds':
          if (!nums(v, 4)) drop.add(k);
        case 'center':
          if (!nums(v, 3)) drop.add(k);
        case 'type':
          if (v != 'baselayer' && v != 'overlay') drop.add(k);
      }
    });
    if (!meta.containsKey('name')) set['name'] = 'Offline map';
    if (!meta.containsKey('format') && format != null) set['format'] = format;
    if (set.isEmpty && drop.isEmpty) return 0;
    db.execute('BEGIN');
    for (final k in drop) {
      db.execute('DELETE FROM metadata WHERE name = ?', [k]);
    }
    for (final e in set.entries) {
      db.execute('INSERT OR REPLACE INTO metadata (name, value) VALUES (?, ?)', [e.key, e.value]);
    }
    db.execute('COMMIT');
    return set.length + drop.length;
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
/// without tiles (no table, or an empty one).
OfflineMapInfo validateMbtiles(
  Map<String, String> meta, {
  required String fileName,
  required String displayName,
  required int sizeBytes,
}) {
  if (meta['_hasTiles'] != '1') {
    throw const FormatException('This file has no map tiles — is it an MBTiles file?');
  }
  if (meta['_anyTile'] == '0') {
    throw const FormatException('This map file is empty — it contains no tiles.');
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
