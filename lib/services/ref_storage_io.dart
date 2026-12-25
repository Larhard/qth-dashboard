/// Native (dart:io) storage of downloaded reference lists. See ref_storage.dart.
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show compute;
import 'package:path_provider/path_provider.dart';

import '../models/ham_ref.dart';
import '../refdata/cell_file.dart';
import '../refdata/playgrounds.dart';
import '../refdata/poi_pack.dart';
import '../refdata/ref_table.dart';
import 'bundled_asset.dart';
import 'derived_file.dart';

export 'bundled_asset.dart';

/// Directory holding downloaded `<id>.tsv` files, POI packs (`packs/`) and
/// the extracted cell-sorted copies of bundled tables (`bundled/<id>.qcel`,
/// see `refdata/cell_file.dart`). The parsed tables kept between starts
/// ([derived_file.dart]) live in the app's CACHE directory (`refs-derived/`):
/// rebuilt on any miss, so Android may clear them, and auto-backup leaves
/// them out.
class RefStorage {
  final String _path;
  final String _derivedDir;
  RefStorage._(this._path, this._derivedDir);

  /// The storage, or null if the platform has none (never null on Android).
  /// Temp files a killed write left behind are deleted first (no load runs
  /// yet, so none of them is being written).
  static Future<RefStorage?> open() async {
    try {
      final path = '${(await getApplicationSupportDirectory()).path}/refs';
      String cache;
      try {
        cache = (await getApplicationCacheDirectory()).path;
      } catch (_) {
        cache = '$path/..'; // no cache directory: next to the data
      }
      final s = RefStorage._(path, '$cache/refs-derived');
      await s._deleteLeftovers();
      return s;
    } catch (_) {
      return null;
    }
  }

  Future<void> _deleteLeftovers() async {
    for (final dir in [_derivedDir, '$_path/bundled', '$_path/packs', _path]) {
      try {
        final d = Directory(dir);
        if (!await d.exists()) continue;
        await for (final f in d.list(followLinks: false)) {
          if (f is File && f.path.endsWith('.part')) await f.delete();
        }
      } catch (_) {}
    }
  }

  /// Reads and indexes a downloaded file in ONE background isolate (no copy
  /// of a 14 MB String between isolates).
  /// What was derived from the file is kept in `derived/<id>.qtbl`
  /// ([_derivedPath]) and restored next time while the file is unchanged.
  /// The bundled list's derived file is dropped then (no longer used).
  Future<RefTable> load(String id) {
    _deleteQuietly(_derivedPath(id));
    return compute(_tableFromFile, ('$_path/$id.tsv', _derivedPath('dl-$id')));
  }

  static void _deleteQuietly(String path) {
    try {
      final f = File(path);
      if (f.existsSync()) f.deleteSync();
    } catch (_) {}
  }

  /// Writes [text] as `<id>.tsv` atomically (temp file + rename).
  Future<void> write(String id, String text) async {
    final dir = Directory(_path);
    await dir.create(recursive: true);
    final tmp = File('$_path/$id.tsv.part');
    await tmp.writeAsString(text, flush: true);
    await tmp.rename('$_path/$id.tsv'); // atomic swap
  }

  /// Deletes `<id>.tsv` and its derived file if present (errors ignored).
  Future<void> delete(String id) async {
    for (final p in ['$_path/$id.tsv', _derivedPath('dl-$id')]) {
      try {
        final f = File(p);
        if (await f.exists()) await f.delete();
      } catch (_) {}
    }
  }

  // ── POI packs (<app-support>/refs/packs/<id>.tsv) ─────────────────────────

  String _packPath(String packId) => '$_path/packs/${packFileStem(packId)}.tsv';

  String _copyPath(String id) => '$_path/bundled/$id.qcel';

  /// Derived file of a loaded table ([readDerivedFile]): its binary index
  /// (and restricted playground rows), restored on the next load instead of
  /// parsing the list again (SOTA ~0.6 s, playgrounds ~2.3 s on an emulator).
  String _derivedPath(String name) => '$_derivedDir/$name.qtbl';
  String _packCellPath(String packId) => '$_path/packs/${packFileStem(packId)}.qcel';

  /// Whether the extracted copy of bundled table [id] exists and was built
  /// from [stamp] (reads only its header).
  Future<bool> hasBundledCopy(String id, String stamp) async {
    try {
      final raf = await File(_copyPath(id)).open();
      try {
        final total = cellIndexLength(await raf.read(cellHeaderPrefix));
        final length = await raf.length();
        if (total == null || total > length) return false;
        await raf.setPosition(0);
        final idx = CellIndex.parse(await raf.read(total));
        return idx != null && idx.stamp == stamp && idx.dataOffset + idx.dataLength == length;
      } finally {
        await raf.close();
      }
    } catch (_) {
      return false;
    }
  }

  /// The table of bundled asset [bundled] merged with the installed packs
  /// [packIds] (either may be absent), read and indexed in ONE background
  /// isolate. The bundled table comes from its extracted copy when that is
  /// current — the asset bytes never pass through the UI isolate then; the
  /// first time (or after an app / data update) the asset is read once and
  /// the copy written by the worker. Missing pack files are skipped. With
  /// [playground], the restricted rows are computed in the same isolate (see
  /// `restrictedPlaygroundRows`).
  /// With [cacheId], what was derived from the merged data is kept in a
  /// file and restored on the next load while the sources are unchanged.
  Future<(RefTable, Int32List?)> loadMerged(BundledAsset? bundled, List<String> packIds,
          {bool playground = false, String? cacheId}) =>
      _withBundled(
          bundled,
          (src) => compute(_mergedTable, (
                src,
                [for (final id in packIds) _packPath(id)],
                playground,
                cacheId == null ? null : _derivedPath(cacheId),
              )));

  /// Playgrounds within [radiusM] of a point from the bundled table and the
  /// pack files, in a background isolate — nothing is kept in memory (see
  /// `scanPlaygroundsNear`). Each file is read through its cell-sorted copy,
  /// so only the 1° cells around the point are read and parsed; a missing or
  /// stale copy is built once (bundled: from the asset; packs: from the file).
  Future<List<PlaygroundNearHit>> scanPlaygroundsNear(
          BundledAsset? bundled, List<String> packIds, double lat, double lon, double radiusM) =>
      _withBundled(
          bundled,
          (src) => compute(_scanNear, (
                src,
                [for (final id in packIds) (_packPath(id), _packCellPath(id))],
                lat,
                lon,
                radiusM,
              )));

  /// Runs [run] with the worker's view of [bundled]: its current extracted
  /// copy (no bytes), else — or when the copy turns out unusable — the asset
  /// bytes, from which the worker (re)writes the copy.
  Future<T> _withBundled<T>(BundledAsset? bundled, Future<T> Function(_BundledSrc? src) run) async {
    if (bundled == null) return run(null);
    final path = _copyPath(bundled.id);
    if (await hasBundledCopy(bundled.id, bundled.stamp)) {
      try {
        return await run((path: path, stamp: bundled.stamp, bytes: null));
      } catch (_) {
        // Copy deleted or damaged since the check: rebuild from the asset.
      }
    }
    return run((path: path, stamp: bundled.stamp, bytes: await bundled.bytes()));
  }

  /// Installs the downloaded (already checksum-verified) pack file at
  /// [sourcePath] — gzip or plain — as pack [packId] of [categoryId]: it is
  /// decompressed and validated in a background isolate, then swapped in
  /// atomically. The source file is left alone. Throws [FormatException] for a
  /// file that isn't a pack of that category.
  /// Returns the header and the pack version from its `#pack` line (0 if none).
  /// The previous file of the pack stays in place until the new one has been
  /// validated and is renamed over it.
  Future<(RefFileHeader, int)> installPack(String categoryId, String packId, String sourcePath) async {
    await Directory('$_path/packs').create(recursive: true);
    final dest = _packPath(packId);
    final part = File('$dest.part');
    try {
      final r = await compute(_installPack, (categoryId, sourcePath, part.path));
      await part.rename(dest);
      return (RefFileHeader(r.$1, DateTime.parse(r.$2), r.$3), r.$4);
    } catch (_) {
      // A bad file never replaces the installed one, and leaves no .part behind.
      try {
        if (await part.exists()) await part.delete();
      } catch (_) {}
      rethrow;
    }
  }

  /// Size (bytes) of an installed pack file, or 0.
  Future<int> packBytes(String packId) async {
    final f = File(_packPath(packId));
    return await f.exists() ? await f.length() : 0;
  }

  Future<void> deletePack(String packId) async {
    for (final p in [_packPath(packId), _packCellPath(packId)]) {
      try {
        final f = File(p);
        if (await f.exists()) await f.delete();
      } catch (_) {}
    }
  }
}

/// What a worker gets for a bundled table: where its extracted copy lives,
/// the stamp it must carry, and the asset bytes when it must be (re)built.
typedef _BundledSrc = ({String path, String stamp, Uint8List? bytes});

/// The header of the QCEL file open in [raf] (whose first bytes are
/// [prefix]), checked against the file's [length]; null if unusable.
CellIndex? _readIndex(Uint8List prefix, RandomAccessFile raf, int length) {
  final total = cellIndexLength(prefix);
  if (total == null || total > length) return null;
  raf.setPositionSync(0);
  final idx = CellIndex.parse(raf.readSync(total));
  if (idx == null || idx.dataOffset + idx.dataLength != length) return null;
  return idx;
}

/// Writes [bytes] to [path] atomically (unique temp file + rename). Errors
/// (e.g. a full disk) are ignored: the caller still has the data.
void _writeCopy(String path, Uint8List bytes) {
  final tmp = File('$path.${DateTime.now().microsecondsSinceEpoch}.part');
  try {
    tmp.parent.createSync(recursive: true);
    tmp.writeAsBytesSync(bytes, flush: true);
    tmp.renameSync(path);
  } catch (_) {
    try {
      if (tmp.existsSync()) tmp.deleteSync();
    } catch (_) {}
  }
}

/// The data section (a normalized file) of the bundled table [src]: from its
/// copy, or built from the bytes (and the copy written). Throws when the
/// copy is unusable and no bytes were given.
Uint8List _bundledData(_BundledSrc src) {
  final bytes = src.bytes;
  if (bytes == null) {
    final data = cellFileData(File(src.path).readAsBytesSync(), src.stamp);
    if (data == null) throw StateError('stale copy ${src.path}');
    return data;
  }
  final built = buildCellFile(bytes, src.stamp);
  _writeCopy(src.path, built);
  return cellFileData(built, src.stamp)!;
}

/// Byte chunks (whole lines) of the QCEL copy at [path] that can hold rows
/// in the box around ([lat], [lon]) of [radiusM]. A missing / stale copy is
/// built from [source] first (and written); [source] may throw.
List<Uint8List> _nearChunks(String path, String stamp, Uint8List Function() source, double lat, double lon,
    double radiusM) {
  // A slightly larger box than scanPlaygroundsNear's: these chunks only need
  // to contain every candidate; the scan applies the exact tests.
  final dLat = radiusM / 110574.0 * 1.000001 + 1e-9;
  final dLon = boxHalfWidthLonDeg(lat, radiusM) * 1.000001 + 1e-9;
  final f = File(path);
  if (f.existsSync()) {
    RandomAccessFile? raf;
    try {
      raf = f.openSync();
      final idx = _readIndex(raf.readSync(cellHeaderPrefix), raf, raf.lengthSync());
      if (idx != null && idx.stamp == stamp) {
        return [
          for (final (s, e) in idx.rangesForBox(lat - dLat, lat + dLat, lon, dLon))
            (raf..setPositionSync(idx.dataOffset + s)).readSync(e - s),
        ];
      }
    } catch (_) {
      // Unreadable copy: rebuilt below.
    } finally {
      raf?.closeSync();
    }
  }
  final built = buildCellFile(source(), stamp);
  _writeCopy(path, built);
  final idx = CellIndex.parse(built)!;
  return [
    for (final (s, e) in idx.rangesForBox(lat - dLat, lat + dLat, lon, dLon))
      Uint8List.sublistView(built, idx.dataOffset + s, idx.dataOffset + e),
  ];
}

/// Stamp of a pack file's cell copy: its size and modification time (a
/// reinstalled pack is renamed into place, so both change).
String _packStamp(FileStat st) => 'pack:${st.size}:${st.modified.microsecondsSinceEpoch}';

/// Isolate entry: bundled table + pack files → one table (+ restricted rows
/// for playgrounds). With a derived-file path, the index (and rows) stored
/// there for exactly these sources is restored instead of parsing; else
/// what is parsed is stored there.
(RefTable, Int32List?) _mergedTable((_BundledSrc?, List<String>, bool, String?) a) {
  final (src, packPaths, playground, derived) = a;
  // The sources' stats BEFORE reading them: a pack replaced meanwhile only
  // makes the stored key older than the data (a miss next time), never newer.
  final sources = derived == null
      ? null
      : [
          if (src != null) 'b:${src.stamp}',
          for (final p in packPaths)
            if (File(p).statSync() case final st when st.type == FileSystemEntityType.file)
              '${p.substring(p.lastIndexOf('/') + 1)}=${_packStamp(st)}',
        ];
  final bytes = _readMerged(src == null ? null : _bundledData(src), packPaths);
  final key = sources == null ? null : _derivedKey(sources, bytes.length, playground);
  return _restoreOrParse(bytes, derived, key, playground);
}

/// Key of a derived file: the formats it depends on, the sources it was
/// built from — the bundled data's version stamp (its copy is rebuilt when
/// that changes), each pack file's size and modification time (a pack is
/// renamed into place when installed or updated, so both change) — and the
/// merged length. A source added, updated or removed is a miss. Not a hash
/// of the data: hashing the ~1 M playground rows cost ~0.9 s per start on
/// the phone, more than restoring saves.
String _derivedKey(List<String> sources, int length, bool playground) =>
    't${RefTable.binaryFormatVersion}${playground ? '|r$restrictedRowsCacheFormat' : ''}|$length|'
    '${sources.join('|')}';

/// [bytes]' table (+ restricted rows with [playground]): from the derived
/// file at [path] when it holds [key], else parsed — and then stored there.
(RefTable, Int32List?) _restoreOrParse(Uint8List bytes, String? path, String? key, bool playground) {
  if (path != null && key != null) {
    final s = readDerivedFile(path, key);
    if (s != null && s.length == (playground ? 2 : 1)) {
      final t = RefTable.fromBinary(s[0], bytes);
      final r = t == null || !playground ? null : decodeRestrictedRows(s[1], t.length);
      if (t != null && !t.isEmpty && (!playground || r != null)) return (t, r);
    }
  }
  final RefTable table;
  Int32List? restricted;
  if (playground) {
    final d = playgroundTableFromBytes(bytes);
    (table, restricted) = (d.table, d.restricted);
  } else {
    table = RefTable.fromBytes(bytes);
  }
  if (path != null && key != null && !table.isEmpty) {
    writeDerivedFile(path, key, [
      table.binaryParts(),
      if (restricted != null) [Uint8List.sublistView(restricted)],
    ]);
  }
  return (table, restricted);
}

/// [bundled] and the existing [packPaths] in one buffer, as [concatRefFiles]
/// lays them out — the pack files are read straight into it (no separate
/// copy per pack, no second concatenation copy). A single source is used as is.
Uint8List _readMerged(Uint8List? bundled, List<String> packPaths) {
  final packs = [for (final p in packPaths) File(p)].where((f) => f.existsSync()).toList();
  final sizes = [for (final f in packs) f.lengthSync()];
  if (packs.isEmpty) return bundled ?? Uint8List(0);
  if ((bundled == null || bundled.isEmpty) && packs.length == 1) return packs.single.readAsBytesSync();
  var len = 0;
  if (bundled != null && bundled.isNotEmpty) len += bundled.length + 1;
  for (final n in sizes) {
    len += n + 1;
  }
  final out = Uint8List(len);
  var at = 0;
  void lineBreak() {
    if (at > 0 && out[at - 1] != 0x0A) out[at++] = 0x0A;
  }

  if (bundled != null && bundled.isNotEmpty) {
    out.setRange(0, bundled.length, bundled);
    at = bundled.length;
    lineBreak();
  }
  for (var i = 0; i < packs.length; i++) {
    final raf = packs[i].openSync();
    try {
      var got = 0;
      while (got < sizes[i]) {
        final n = raf.readIntoSync(out, at + got, at + sizes[i]);
        if (n <= 0) break;
        got += n;
      }
      at += got;
    } finally {
      raf.closeSync();
    }
    lineBreak();
  }
  return Uint8List.sublistView(out, 0, at);
}

/// Isolate entry: playgrounds near a point, from the cell copies of the
/// bundled table and the packs (only the cells around the point are read).
List<PlaygroundNearHit> _scanNear((_BundledSrc?, List<(String, String)>, double, double, double) a) {
  final (src, packs, lat, lon, radiusM) = a;
  final chunks = <Uint8List>[
    if (src != null)
      ..._nearChunks(src.path, src.stamp, () => src.bytes ?? (throw StateError('stale copy ${src.path}')), lat, lon,
          radiusM),
  ];
  for (final (tsv, cell) in packs) {
    final f = File(tsv);
    if (!f.existsSync()) continue;
    chunks.addAll(_nearChunks(cell, _packStamp(f.statSync()), f.readAsBytesSync, lat, lon, radiusM));
  }
  return scanPlaygroundsNear(chunks, lat, lon, radiusM);
}

/// Isolate entry: decompress + validate + write `<dest>.part`. Returns the
/// header as plain values (category, yyyy-mm-dd, count) and the pack version.
(String, String, int, int) _installPack((String, String, String) a) {
  final (categoryId, src, part) = a;
  var bytes = File(src).readAsBytesSync();
  if (isGzip(bytes)) bytes = Uint8List.fromList(gzip.decode(bytes));
  final h = validatePack(bytes, categoryId);
  File(part).writeAsBytesSync(bytes, flush: true);
  return (h.categoryId, h.date.toIso8601String().substring(0, 10), h.count, PoiPackMeta.of(bytes)?.version ?? 0);
}

/// Isolate entry: read a downloaded reference file and index it (restored
/// from / stored to the derived file at the second path).
RefTable _tableFromFile((String, String) a) {
  final (path, derived) = a;
  final f = File(path);
  final st = f.statSync(); // before reading: a later rewrite only makes it a miss
  final bytes = f.readAsBytesSync();
  return _restoreOrParse(bytes, derived, _derivedKey(['dl=${_packStamp(st)}'], bytes.length, false), false).$1;
}
