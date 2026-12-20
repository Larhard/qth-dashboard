/// Native (dart:io) storage of downloaded reference lists. See ref_storage.dart.
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show compute;
import 'package:path_provider/path_provider.dart';

import '../models/ham_ref.dart';
import '../refdata/playgrounds.dart';
import '../refdata/poi_pack.dart';
import '../refdata/ref_table.dart';

/// Directory holding downloaded `<id>.tsv` files.
class RefStorage {
  final String _path;
  RefStorage._(this._path);

  /// The storage, or null if the platform has none (never null on Android).
  static Future<RefStorage?> open() async {
    try {
      return RefStorage._('${(await getApplicationSupportDirectory()).path}/refs');
    } catch (_) {
      return null;
    }
  }

  /// Reads and indexes a downloaded file in ONE background isolate (no copy
  /// of a 14 MB String between isolates).
  Future<RefTable> load(String id) => compute(_tableFromFile, '$_path/$id.tsv');

  /// Writes [text] as `<id>.tsv` atomically (temp file + rename).
  Future<void> write(String id, String text) async {
    final dir = Directory(_path);
    await dir.create(recursive: true);
    final tmp = File('$_path/$id.tsv.part');
    await tmp.writeAsString(text, flush: true);
    await tmp.rename('$_path/$id.tsv'); // atomic swap
  }

  /// Deletes `<id>.tsv` if present (errors ignored).
  Future<void> delete(String id) async {
    try {
      final f = File('$_path/$id.tsv');
      if (await f.exists()) await f.delete();
    } catch (_) {}
  }

  // ── POI packs (<app-support>/refs/packs/<id>.tsv) ─────────────────────────

  String _packPath(String packId) => '$_path/packs/${packFileStem(packId)}.tsv';

  /// [bundled] (may be null) merged with the installed packs [packIds] into
  /// one table, read and indexed in ONE background isolate. Missing pack files
  /// are skipped. With [playground], the restricted rows are computed in the
  /// same isolate (see `restrictedPlaygroundRows`).
  Future<(RefTable, Int32List?)> loadMerged(Uint8List? bundled, List<String> packIds, {bool playground = false}) =>
      compute(_mergedTable, (bundled, [for (final id in packIds) _packPath(id)], playground));

  /// Playgrounds within [radiusM] of a point, scanned straight from [bundled]
  /// and the pack files in a background isolate — nothing is kept in memory
  /// (see `scanPlaygroundsNear`).
  Future<List<PlaygroundNearHit>> scanPlaygroundsNear(
          Uint8List? bundled, List<String> packIds, double lat, double lon, double radiusM) =>
      compute(_scanNear, (bundled, [for (final id in packIds) _packPath(id)], lat, lon, radiusM));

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
    try {
      final f = File(_packPath(packId));
      if (await f.exists()) await f.delete();
    } catch (_) {}
  }
}

/// Isolate entry: bundled bytes + pack files → one table (+ restricted rows
/// for playgrounds).
(RefTable, Int32List?) _mergedTable((Uint8List?, List<String>, bool) a) {
  final bytes = _readMerged(a.$1, a.$2);
  if (!a.$3) return (RefTable.fromBytes(bytes), null);
  final d = playgroundTableFromBytes(bytes);
  return (d.table, d.restricted);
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

/// Isolate entry: playgrounds near a point, straight from the files.
List<PlaygroundNearHit> _scanNear((Uint8List?, List<String>, double, double, double) a) {
  final files = <Uint8List>[
    if (a.$1 != null) a.$1!,
    for (final p in a.$2)
      if (File(p).existsSync()) File(p).readAsBytesSync(),
  ];
  return scanPlaygroundsNear(files, a.$3, a.$4, a.$5);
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

/// Isolate entry: read a downloaded reference file and index it.
RefTable _tableFromFile(String path) => RefTable.fromBytes(File(path).readAsBytesSync());
