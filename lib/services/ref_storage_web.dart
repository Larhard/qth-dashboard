/// Web stand-in for downloaded reference-list storage: the planner uses the
/// lists bundled at build time only (most program sites block browser CORS),
/// so there is no storage. See ref_storage.dart.
library;

import 'dart:typed_data';

import '../models/ham_ref.dart';
import '../refdata/ref_table.dart';

class RefStorage {
  RefStorage._();

  /// Always null on web: no downloaded copies.
  static Future<RefStorage?> open() async => null;

  Future<RefTable> load(String id) => throw UnsupportedError('no downloaded reference lists on web');
  Future<void> write(String id, String text) => throw UnsupportedError('no downloaded reference lists on web');
  Future<void> delete(String id) async {}

  Future<RefTable> loadMerged(Uint8List? bundled, List<String> packIds) =>
      throw UnsupportedError('no POI packs on web');
  Future<(RefFileHeader, int)> installPack(String categoryId, String packId, String sourcePath) =>
      throw UnsupportedError('no POI packs on web');
  Future<int> packBytes(String packId) async => 0;
  Future<void> deletePack(String packId) async {}
}
