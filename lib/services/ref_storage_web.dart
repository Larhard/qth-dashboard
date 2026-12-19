/// Web stand-in for downloaded reference-list storage: the planner uses the
/// lists bundled at build time only (most program sites block browser CORS),
/// so there is no storage. See ref_storage.dart.
library;

import '../refdata/ref_table.dart';

class RefStorage {
  RefStorage._();

  /// Always null on web: no downloaded copies.
  static Future<RefStorage?> open() async => null;

  Future<RefTable> load(String id) => throw UnsupportedError('no downloaded reference lists on web');
  Future<void> write(String id, String text) => throw UnsupportedError('no downloaded reference lists on web');
  Future<void> delete(String id) async {}
}
