/// Native (dart:io) storage of downloaded reference lists. See ref_storage.dart.
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show compute;
import 'package:path_provider/path_provider.dart';

import '../models/ham_ref.dart';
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
  /// are skipped.
  Future<RefTable> loadMerged(Uint8List? bundled, List<String> packIds) =>
      compute(_mergedTable, (bundled, [for (final id in packIds) _packPath(id)]));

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
    final r = await compute(_installPack, (categoryId, sourcePath, '$dest.part'));
    await File('$dest.part').rename(dest);
    return (RefFileHeader(r.$1, DateTime.parse(r.$2), r.$3), r.$4);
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

/// Isolate entry: bundled bytes + pack files → one table.
RefTable _mergedTable((Uint8List?, List<String>) a) {
  final files = <Uint8List>[
    if (a.$1 != null) a.$1!,
    for (final p in a.$2)
      if (File(p).existsSync()) File(p).readAsBytesSync(),
  ];
  return RefTable.fromBytes(concatRefFiles(files));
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
