/// Native (dart:io) storage of downloaded reference lists. See ref_storage.dart.
library;

import 'dart:io';

import 'package:flutter/foundation.dart' show compute;
import 'package:path_provider/path_provider.dart';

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
}

/// Isolate entry: read a downloaded reference file and index it.
RefTable _tableFromFile(String path) => RefTable.fromBytes(File(path).readAsBytesSync());
