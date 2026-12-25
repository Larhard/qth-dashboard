/// Web stand-in for downloaded reference-list storage: the planner uses the
/// lists bundled at build time only (most program sites block browser CORS),
/// so there is no storage. See ref_storage.dart.
library;

import 'dart:typed_data';

import '../models/ham_ref.dart';
import '../refdata/playgrounds.dart' show PlaygroundNearHit;
import '../refdata/ref_table.dart';
import 'bundled_asset.dart';

export 'bundled_asset.dart';

class RefStorage {
  RefStorage._();

  /// Always null on web: no downloaded copies.
  static Future<RefStorage?> open() async => null;

  Future<RefTable> load(String id) => throw UnsupportedError('no downloaded reference lists on web');
  Future<void> write(String id, String text) => throw UnsupportedError('no downloaded reference lists on web');
  Future<void> delete(String id) async {}

  Future<bool> hasBundledCopy(String id, String stamp) async => false;
  Future<(RefTable, Int32List?)> loadMerged(BundledAsset? bundled, List<String> packIds,
          {bool playground = false, String? cacheId}) =>
      throw UnsupportedError('no POI packs on web');
  Future<List<PlaygroundNearHit>> scanPlaygroundsNear(
          BundledAsset? bundled, List<String> packIds, double lat, double lon, double radiusM) =>
      throw UnsupportedError('no playground scan on web');
  Future<(RefFileHeader, int)> installPack(String categoryId, String packId, String sourcePath) =>
      throw UnsupportedError('no POI packs on web');
  Future<int> packBytes(String packId) async => 0;
  Future<void> deletePack(String packId) async {}
}
