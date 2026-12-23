/// The web planner's persistent online-tile cache (S27): [WebTileCache] over
/// IndexedDB ([IdbTileStore]).
///
/// WEB-ONLY (dart:js_interop, package:web; no Flutter import, so a plain
/// `dart compile js` entry can exercise it in a browser). Reached through
/// `platform_tile_cache.dart`'s conditional export only (the web build's
/// default branch); the phone app takes `tile_cache_io.dart` instead.
///
/// Why IndexedDB and not Cache Storage for the bytes: measured in headless
/// Chrome on 2000 tiles of 20 kB (docs/tile-cache.md), IndexedDB put ≈ 2 ms,
/// get ≈ 0.9 ms, evicting 1000 tiles in one transaction ≈ 2 s; Cache Storage
/// put ≈ 4.7 ms, match + read ≈ 25 ms, delete ≈ 21 ms per entry. IndexedDB
/// also keeps the bytes, the LRU index and the per-source counters in one
/// transaction (no drift after a crash) and needs no secure context.
///
/// Database `qth_tile_cache` (v1):
///   • `tiles`   id → {s: source, n: size, a: last access, t: stale at,
///                m: Last-Modified | null, e: ETag | null}; index `a` (LRU);
///   • `bytes`   id → the image bytes (Uint8Array), read only when shown;
///   • `sources` host → {b: bytes, n: tiles} (exact counters, updated in the
///                same transaction as every write / delete);
///   • `state`   'cap' → the chosen cap in bytes.
/// Ids are `source/z/x/y` ([tileRecordId]).
///
/// Every failure (no IndexedDB, a private window that refuses it, a full
/// quota) means "no cache": tiles load from the network as before.
library;

import 'dart:async';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';
import 'dart:typed_data';

import 'package:web/web.dart' as web;

import '../../config/tuning.dart';
import 'web_tile_cache.dart';

/// The platform cache (see `platform_tile_cache.dart`).
TileCacheBackend? platformTileCache() => _cache;

/// The same cache for the planner's "Map tile cache" dialog.
TileCacheAdmin? platformTileCacheAdmin() => _cache;

final WebTileCache _cache = WebTileCache(openStore: IdbTileStore.open, estimate: _estimate, log: _log);

void _log(String m) => web.console.log(m.toJS);

Future<StorageEstimate?> _estimate() async {
  // navigator.storage exists only in secure contexts (https, localhost).
  if (!web.window.isSecureContext || !web.window.navigator.has('storage')) return null;
  final e = await web.window.navigator.storage.estimate().toDart;
  return (quota: e.quota, usage: e.usage);
}

const _tiles = 'tiles', _bytes = 'bytes', _sources = 'sources', _state = 'state';

class IdbTileStore implements TileRecordStore {
  final web.IDBDatabase _db;
  bool _closed = false;
  IdbTileStore._(this._db) {
    // A future version of the planner in another tab wants to upgrade.
    _db.onversionchange = ((web.Event _) {
      _closed = true;
      _db.close();
    }).toJS;
    // The browser closed it (storage cleared, …).
    _db.onclose = ((web.Event _) {
      _closed = true;
    }).toJS;
  }

  @override
  bool get isClosed => _closed;

  /// Opens (creating if needed) the database; null without IndexedDB.
  static Future<TileRecordStore?> open({String name = TileCacheTuning.webDbName}) {
    if (!web.window.has('indexedDB')) return Future.value(null);
    final c = Completer<TileRecordStore?>();
    final req = web.window.indexedDB.open(name, 1);
    req.onupgradeneeded = ((web.Event _) {
      final db = req.result as web.IDBDatabase;
      final names = db.objectStoreNames;
      if (!names.contains(_tiles)) db.createObjectStore(_tiles).createIndex('a', 'a'.toJS);
      if (!names.contains(_bytes)) db.createObjectStore(_bytes);
      if (!names.contains(_sources)) db.createObjectStore(_sources);
      if (!names.contains(_state)) db.createObjectStore(_state);
    }).toJS;
    req.onsuccess = ((web.Event _) => c.complete(IdbTileStore._(req.result as web.IDBDatabase))).toJS;
    req.onerror = ((web.Event _) {
      if (!c.isCompleted) c.completeError(StateError('IndexedDB open: ${_err(req.error)}'));
    }).toJS;
    return c.future;
  }

  static String _err(web.DOMException? e) => e == null ? 'error' : '${e.name}: ${e.message}';

  /// The transaction's error, its DOMException name kept ([isQuotaError]
  /// tells a full quota from a transient abort by it).
  static TileStoreException _txError(web.IDBTransaction tx) {
    final e = tx.error;
    return TileStoreException(e?.name ?? 'AbortError', e?.message ?? 'transaction aborted');
  }

  /// Runs [body] in one transaction; completes when it commits.
  Future<void> _run(List<String> stores, String mode, void Function(web.IDBTransaction tx) body) {
    final c = Completer<void>();
    final web.IDBTransaction tx;
    try {
      tx = _db.transaction([for (final s in stores) s.toJS].toJS, mode);
    } catch (e) {
      // InvalidStateError: the connection is closing / closed.
      _closed = true;
      return Future.error(TileStoreException('InvalidStateError', '$e'));
    }
    void fail(web.Event _) {
      if (!c.isCompleted) c.completeError(_txError(tx));
    }

    tx.oncomplete = ((web.Event _) {
      if (!c.isCompleted) c.complete();
    }).toJS;
    tx.onerror = fail.toJS;
    tx.onabort = fail.toJS;
    try {
      body(tx);
    } catch (e) {
      try {
        tx.abort();
      } catch (_) {}
      if (!c.isCompleted) c.completeError(e);
    }
    return c.future;
  }

  static void _on(web.IDBRequest r, void Function(JSAny? result) f) {
    r.onsuccess = ((web.Event _) => f(r.result)).toJS;
  }

  static int _int(JSObject o, String k) => (o[k] as JSNumber).toDartInt;
  static int? _intOrNull(JSObject o, String k) => (o[k] as JSNumber?)?.toDartInt;

  static StoredTile _tile(JSObject meta, JSAny bytes) => StoredTile(
        bytes: (bytes as JSUint8Array).toDart,
        staleAtMs: _int(meta, 't'),
        lastModifiedMs: _intOrNull(meta, 'm'),
        etag: (meta['e'] as JSString?)?.toDart,
      );

  /// Reads every source counter, then calls [done] with them.
  static void _readSources(web.IDBObjectStore src, void Function(Map<String, (int, int)> m) done) {
    final out = <String, (int, int)>{};
    final cur = src.openCursor();
    _on(cur, (r) {
      final c = r as web.IDBCursorWithValue?;
      if (c == null) return done(out);
      final v = c.value as JSObject;
      out[(c.primaryKey as JSString).toDart] = (_int(v, 'b'), _int(v, 'n'));
      c.continue_();
    });
  }

  static JSObject _counter(int b, int n) => JSObject()
    ..['b'] = b.toJS
    ..['n'] = n.toJS;

  /// Writes [access] times (existing tiles only; never moves one back).
  static void _touchIn(web.IDBObjectStore tiles, Map<String, int> access) {
    access.forEach((id, t) {
      _on(tiles.get(id.toJS), (r) {
        final o = r as JSObject?;
        if (o == null || _int(o, 'a') >= t) return;
        o['a'] = t.toJS;
        tiles.put(o, id.toJS);
      });
    });
  }

  @override
  Future<int?> readCap() async {
    int? cap;
    await _run([_state], 'readonly', (tx) {
      _on(tx.objectStore(_state).get('cap'.toJS), (r) => cap = (r as JSNumber?)?.toDartInt);
    });
    return cap;
  }

  @override
  Future<void> writeCap(int capBytes) =>
      _run([_state], 'readwrite', (tx) => tx.objectStore(_state).put(capBytes.toJS, 'cap'.toJS));

  @override
  Future<Map<String, SourceUsage>> usage() async {
    var m = <String, (int, int)>{};
    await _run([_sources], 'readonly', (tx) => _readSources(tx.objectStore(_sources), (r) => m = r));
    return {for (final e in m.entries) e.key: SourceUsage(e.value.$1, e.value.$2)};
  }

  @override
  Future<StoredTile?> get(String id) async => (await getMany([id])).first;

  @override
  Future<List<StoredTile?>> getMany(List<String> ids) async {
    final out = List<StoredTile?>.filled(ids.length, null);
    await _run([_tiles, _bytes], 'readonly', (tx) {
      final tiles = tx.objectStore(_tiles), bytes = tx.objectStore(_bytes);
      for (var i = 0; i < ids.length; i++) {
        final key = ids[i].toJS;
        JSObject? meta;
        _on(tiles.get(key), (r) => meta = r as JSObject?);
        // Requests complete in order: the meta is known when the bytes come.
        _on(bytes.get(key), (r) {
          if (meta != null && r != null) out[i] = _tile(meta!, r);
        });
      }
    });
    return out;
  }

  @override
  Future<int?> staleAt(String id) async {
    int? t;
    await _run([_tiles], 'readonly', (tx) {
      _on(tx.objectStore(_tiles).get(id.toJS), (r) {
        if (r != null) t = _int(r as JSObject, 't');
      });
    });
    return t;
  }

  @override
  Future<int> put(
    String id,
    String source, {
    required int now,
    required int staleAtMs,
    int? lastModifiedMs,
    String? etag,
    Uint8List? bytes,
    Map<String, int> access = const {},
    PreloadInsert? preload,
  }) async {
    var total = 0;
    // A view on a larger buffer would be stored with the whole buffer.
    final own = bytes == null || (bytes.offsetInBytes == 0 && bytes.lengthInBytes == bytes.buffer.lengthInBytes)
        ? bytes
        : Uint8List.fromList(bytes);
    await _run([_tiles, _bytes, _sources], 'readwrite', (tx) {
      final tiles = tx.objectStore(_tiles), data = tx.objectStore(_bytes), src = tx.objectStore(_sources);
      void readTotal() => _readSources(src, (m) => total = m.values.fold(0, (a, v) => a + v.$1));
      _touchIn(tiles, access);
      final key = id.toJS;
      _on(tiles.get(key), (r) {
        final old = r as JSObject?;
        if (own == null) {
          if (old != null) {
            old['a'] = now.toJS;
            old['t'] = staleAtMs.toJS;
            if (lastModifiedMs != null) old['m'] = lastModifiedMs.toJS;
            if (etag != null) old['e'] = etag.toJS;
            tiles.put(old, key);
          }
          readTotal();
          return;
        }
        final oldSize = old == null ? 0 : _int(old, 'n');
        void write(int a) {
          tiles.put(
              JSObject()
                ..['s'] = source.toJS
                ..['n'] = own.length.toJS
                ..['a'] = a.toJS
                ..['t'] = staleAtMs.toJS
                ..['m'] = lastModifiedMs?.toJS
                ..['e'] = etag?.toJS,
              key);
          data.put(own.toJS, key);
          _on(src.get(source.toJS), (r) {
            final c = r as JSObject?;
            final b = (c == null ? 0 : _int(c, 'b')) + own.length - oldSize;
            final n = (c == null ? 0 : _int(c, 'n')) + (old == null ? 1 : 0);
            src.put(_counter(b, n), source.toJS);
            readTotal();
          });
        }

        if (preload == null) return write(now);
        if (old != null) {
          // Re-fetched ahead of viewing: keeps its place in the LRU order
          // (and any read in this batch, which this put would overwrite).
          final a = _int(old, 'a'), t = access[id];
          return write(t != null && t > a ? t : a);
        }
        // New: above its cached children (stored or read in this batch).
        final kids = preload.children;
        final got = List<int?>.filled(kids.length, null);
        var left = kids.length;
        for (var i = 0; i < kids.length; i++) {
          _on(tiles.get(kids[i].toJS), (r) {
            final o = r as JSObject?;
            final stored = o == null ? null : _int(o, 'a'), batch = access[kids[i]];
            got[i] = stored == null ? batch : (batch == null || batch < stored ? stored : batch);
            if (--left > 0) return;
            var a = preloadAccessFrom(preload, got);
            final mine = access[id]; // a descendant read before it existed
            if (mine != null && mine > a) a = mine;
            write(a);
            if (a > preload.base) {
              _touchIn(tiles, {
                for (var d = 0; d < preload.ancestors.length; d++) preload.ancestors[d]: a + d + 1,
              });
            }
          });
        }
      });
    });
    return total;
  }

  @override
  Future<List<int>> oldestAccess(int bytes) async {
    final out = <int>[];
    var sum = 0;
    if (bytes <= 0) return out;
    await _run([_tiles], 'readonly', (tx) {
      // Oldest access first (index `a`, ties by id), as eviction walks it.
      _on(tx.objectStore(_tiles).index('a').openCursor(), (r) {
        final c = r as web.IDBCursorWithValue?;
        if (c == null) return;
        final v = c.value as JSObject;
        sum += _int(v, 'n');
        out.add(_int(v, 'a'));
        if (sum < bytes) c.continue_();
      });
    });
    return out;
  }

  @override
  Future<void> touch(Map<String, int> access) =>
      access.isEmpty ? Future.value() : _run([_tiles], 'readwrite', (tx) => _touchIn(tx.objectStore(_tiles), access));

  @override
  Future<({int removed, int total})> evict(int targetBytes, int maxRows) async {
    var removed = 0, total = 0;
    await _run([_tiles, _bytes, _sources], 'readwrite', (tx) {
      final tiles = tx.objectStore(_tiles), data = tx.objectStore(_bytes), src = tx.objectStore(_sources);
      _readSources(src, (counters) {
        total = counters.values.fold(0, (a, v) => a + v.$1);
        if (total <= targetBytes) return;
        final freed = <String, (int, int)>{};
        void finish() {
          freed.forEach((s, f) {
            final (b, n) = counters[s] ?? (0, 0);
            if (n - f.$2 <= 0) {
              src.delete(s.toJS);
            } else {
              src.put(_counter(b - f.$1, n - f.$2), s.toJS);
            }
          });
        }

        // Oldest access first (index `a`, ties by id).
        _on(tiles.index('a').openCursor(), (r) {
          final c = r as web.IDBCursorWithValue?;
          if (c == null || total <= targetBytes || removed >= maxRows) return finish();
          final v = c.value as JSObject;
          final size = _int(v, 'n');
          final s = (v['s'] as JSString).toDart;
          final f = freed[s] ?? (0, 0);
          freed[s] = (f.$1 + size, f.$2 + 1);
          data.delete(c.primaryKey);
          c.delete();
          total -= size;
          removed++;
          c.continue_();
        });
      });
    });
    return (removed: removed, total: total);
  }

  @override
  Future<void> clear() => _run([_tiles, _bytes, _sources], 'readwrite', (tx) {
        tx.objectStore(_tiles).clear();
        tx.objectStore(_bytes).clear();
        tx.objectStore(_sources).clear();
      });
}
