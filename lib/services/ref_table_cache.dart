/// Persistent cache of built reference tables (S22) — the interface the web
/// planner's [ReferenceService] path uses, so tests can inject a fake. The
/// real one is `WebTableCache` (browser Cache Storage, `web_table_cache.dart`);
/// there is none on the phone. Pure Dart.
library;

import 'dart:convert';
import 'dart:math' as math;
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

/// `<id>-<content hash of the file ([contentHashHex]), lower-case hex>-f<binary
/// format version>`: the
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

/// The content hash part of [key] (as made by [refTableCacheKey]), or null.
String? refTableCacheHashOf(String key) => _keyShape.firstMatch(key)?.group(2);

/// Bytes per SHA-256 call in [contentHashHex]: ~2 MB hash in a few ms, so
/// no single call is a long task on the page's thread (SubtleCrypto hashes
/// the 34 MB playground table synchronously: 100–240 ms in one task).
const contentHashChunkBytes = 2 << 20;

/// Content identity of [source] as 64 lower-case hex digits, hashed with
/// [sha256] (one call per chunk, each in its own event-loop task):
///  - up to [chunk] bytes: the file's own SHA-256;
///  - bigger: SHA-256 of a tag (chunk size and file length) followed by the
///    SHA-256 of each [chunk]-byte piece in order: a hash tree of depth 1,
///    as collision-resistant as the plain hash, so any change to the bytes
///    (or the chunk size) changes it.
Future<String> contentHashHex(Uint8List source, Future<Uint8List> Function(Uint8List bytes) sha256,
    {int chunk = contentHashChunkBytes}) async {
  if (source.length <= chunk) return hexOf(await sha256(source));
  final b = BytesBuilder(copy: false)..add(utf8.encode('qth-chunked-sha256:$chunk:${source.length}\n'));
  for (var off = 0; off < source.length; off += chunk) {
    b.add(await sha256(Uint8List.sublistView(source, off, math.min(off + chunk, source.length))));
    // A new event-loop task per chunk: Chrome resolves SubtleCrypto digests
    // as microtasks, so awaiting them alone would still run every chunk in
    // one task.
    await Future<void>.delayed(Duration.zero);
  }
  return hexOf(await sha256(b.takeBytes()));
}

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
