/// Persistent cache of built reference tables (S22) — the interface the web
/// planner's [ReferenceService] path uses, so tests can inject a fake. The
/// real one is `WebTableCache` (browser Cache Storage, `web_table_cache.dart`);
/// there is none on the phone. Pure Dart.
library;

import 'dart:typed_data';

import '../refdata/ref_table.dart';

abstract interface class RefTableCache {
  /// Cache key of the table built from [source] (the file's bytes) for
  /// category [id] — see [refTableCacheKey]. Null when the content hash
  /// can't be computed (then nothing is read or written).
  Future<String?> keyFor(String id, Uint8List source);

  /// The stored binary index for [key] ([RefTable.binaryParts]), or null
  /// (miss, or the cache is unusable). Never throws.
  Future<Uint8List?> read(String key);

  /// Stores [parts] (concatenated) under [key] and deletes [id]'s entries
  /// with other keys (older file contents or binary format versions). Never
  /// throws; a full quota or a missing cache just means no entry.
  Future<void> write(String id, String key, List<Uint8List> parts);
}

/// `<id>-<sha256 of the file, lower-case hex>-f<binary format version>`: the
/// file's content identity (never just its name — a rebuilt list can keep its
/// name, size and date) plus the layout version, so a cached index is only
/// used for exactly the bytes and the code it was built for.
String refTableCacheKey(String id, String sha256Hex, {int format = RefTable.binaryFormatVersion}) =>
    '$id-${sha256Hex.toLowerCase()}-f$format';

final _keyShape = RegExp(r'^(.+)-([0-9a-f]{64})-f(\d+)$');

/// Whether [key] (as made by [refTableCacheKey]) belongs to category [id] —
/// for deleting a category's stale entries without touching another
/// category whose id merely starts the same way.
bool isRefTableCacheKeyOf(String key, String id) => _keyShape.firstMatch(key)?.group(1) == id;

/// Lower-case hex of [bytes] (a digest).
String hexOf(Uint8List bytes) {
  const digits = '0123456789abcdef';
  final b = StringBuffer();
  for (final x in bytes) {
    b
      ..write(digits[x >> 4])
      ..write(digits[x & 15]);
  }
  return b.toString();
}
