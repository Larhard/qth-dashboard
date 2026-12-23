/// Web planner: built reference tables in the browser's Cache Storage (S22).
///
/// A reload otherwise re-parses every TSV on the main thread (SOTA ~1–2.5 s,
/// the world playground table 5–14 s). An entry holds a table's binary index
/// ([RefTable.binaryParts], ~28 bytes per row) keyed by the content hash of
/// the file's bytes ([contentHashHex]: SubtleCrypto, in 2 MB chunks) + the binary format version
/// ([refTableCacheKey]); the file itself still comes from the asset (browser
/// HTTP cache), so it is never stored twice.
///
/// Every failure — no secure context (http on a non-local host), private
/// mode, a full quota, a corrupt entry — means "no cache": the caller parses
/// as before. The first one is logged once with debugPrint.
library;

import 'dart:js_interop';
import 'dart:js_interop_unsafe';

import 'package:flutter/foundation.dart';
import 'package:web/web.dart' as web;

import '../config/tuning.dart';
import 'ref_table_cache.dart';

class WebTableCache implements RefTableCache {
  WebTableCache._();

  /// The cache, or null where Cache Storage / SubtleCrypto are unavailable
  /// (both need a secure context: https or localhost).
  static RefTableCache? open() {
    try {
      if (!web.window.isSecureContext) return _off('not a secure context');
      if (!web.window.has('caches') || !web.window.has('crypto')) return _off('no Cache Storage');
      return WebTableCache._();
    } catch (e) {
      return _off(e);
    }
  }

  static bool _logged = false;
  static Null _off(Object why) {
    _log(why);
    return null;
  }

  static void _log(Object why) {
    if (_logged) return;
    _logged = true;
    debugPrint('[table cache] off/failed, parsing instead: $why');
  }

  Future<web.Cache>? _cache;
  bool _swept = false;

  Future<web.Cache> _open() => _cache ??= web.window.caches.open(TableCacheTuning.cacheName).toDart;

  static String _url(String key) => '${TableCacheTuning.keyPath}$key';

  @override
  Future<String?> keyFor(String id, Uint8List source) async {
    try {
      return refTableCacheKey(id, await contentHashHex(source, _sha256));
    } catch (e) {
      _log(e);
      return null;
    }
  }

  static Future<Uint8List> _sha256(Uint8List bytes) async {
    final d = await web.window.crypto.subtle.digest('SHA-256'.toJS, bytes.toJS).toDart;
    return (d as JSArrayBuffer).toDart.asUint8List();
  }

  @override
  Future<Uint8List?> read(String key) async {
    try {
      final r = await (await _open()).match(_url(key).toJS).toDart;
      if (r == null) return null;
      return (await r.arrayBuffer().toDart).toDart.asUint8List();
    } catch (e) {
      _log(e);
      return null;
    }
  }

  @override
  Future<void> write(String id, String key, List<Uint8List> parts) async {
    try {
      final cache = await _open();
      // The Blob copies the views natively: no Dart-side concatenation.
      final blob = web.Blob(<JSAny>[for (final p in parts) p.toJS].toJS);
      await cache.put(_url(key).toJS, web.Response(blob)).toDart;
      for (final req in (await cache.keys().toDart).toDart) {
        final url = req.url;
        final at = url.lastIndexOf('/');
        final k = at < 0 ? url : url.substring(at + 1);
        if (k != key && isRefTableCacheKeyOf(k, id)) await cache.delete(req).toDart;
      }
      if (!_swept) {
        _swept = true;
        for (final name in (await web.window.caches.keys().toDart).toDart) {
          final n = name.toDart;
          if (n.startsWith(TableCacheTuning.cacheNamePrefix) && n != TableCacheTuning.cacheName) {
            await web.window.caches.delete(n).toDart;
          }
        }
      }
    } catch (e) {
      _log(e); // e.g. QuotaExceededError: the table just isn't cached
    }
  }
}
