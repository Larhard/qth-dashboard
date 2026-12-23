// Shared by the tile cache tests: an in-memory [TileRecordStore] (the web
// cache's IndexedDB store, minus the browser) and a behaviour contract that
// every [TileCacheBackend] + [TileCacheAdmin] must pass — the phone's SQLite
// cache (test/tile_cache_io_test.dart), the web cache over the fake store
// (test/web_tile_cache_test.dart) and over real IndexedDB in Chrome
// (test/tile_cache_web_idb_test.dart, `flutter test --platform chrome`).
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:qth_dashboard/config/tuning.dart';
import 'package:qth_dashboard/map/tile_cache/web_tile_cache.dart';

class _Rec {
  final String source;
  final int size;
  int access;
  int staleAt;
  int? lastModified;
  String? etag;
  final Uint8List bytes;
  _Rec(this.source, this.size, this.access, this.staleAt, this.lastModified, this.etag, this.bytes);
}

/// [TileRecordStore] in memory, same semantics as the IndexedDB one.
class FakeTileRecordStore implements TileRecordStore {
  final _tiles = <String, _Rec>{};
  final _sources = <String, (int, int)>{};
  int? _cap;

  /// Transactions run (tests: batching).
  int transactions = 0;
  int touchTransactions = 0;

  /// Makes the next put fail like a full quota.
  bool failNextPut = false;

  /// Makes the next put fail with this error instead (e.g. a transient
  /// abort: `TileStoreException('AbortError', …)`).
  Object? failNextPutWith;

  /// Set by tests: the connection was closed under the cache.
  bool closed = false;

  @override
  bool get isClosed => closed;

  int get debugScanBytes => _tiles.values.fold(0, (a, r) => a + r.size);
  int? debugAccess(String id) => _tiles[id]?.access;
  bool has(String id) => _tiles.containsKey(id);

  Future<T> _tx<T>(T Function() body) async {
    transactions++;
    return body();
  }

  StoredTile _tile(_Rec r) =>
      StoredTile(bytes: r.bytes, staleAtMs: r.staleAt, lastModifiedMs: r.lastModified, etag: r.etag);

  void _touch(Map<String, int> access) => access.forEach((id, t) {
        final r = _tiles[id];
        if (r != null && r.access < t) r.access = t;
      });

  int get _total => _sources.values.fold(0, (a, v) => a + v.$1);

  void _add(String s, int b, int n) {
    final (ob, on) = _sources[s] ?? (0, 0);
    if (on + n <= 0) {
      _sources.remove(s);
    } else {
      _sources[s] = (ob + b, on + n);
    }
  }

  @override
  Future<int?> readCap() => _tx(() => _cap);
  @override
  Future<void> writeCap(int capBytes) => _tx(() => _cap = capBytes);
  @override
  Future<Map<String, SourceUsage>> usage() =>
      _tx(() => {for (final e in _sources.entries) e.key: SourceUsage(e.value.$1, e.value.$2)});
  @override
  Future<StoredTile?> get(String id) => _tx(() => _tiles[id] == null ? null : _tile(_tiles[id]!));
  @override
  Future<List<StoredTile?>> getMany(List<String> ids) =>
      _tx(() => [for (final id in ids) _tiles[id] == null ? null : _tile(_tiles[id]!)]);
  @override
  Future<int?> staleAt(String id) => _tx(() => _tiles[id]?.staleAt);

  @override
  Future<int> put(String id, String source,
      {required int now,
      required int staleAtMs,
      int? lastModifiedMs,
      String? etag,
      Uint8List? bytes,
      Map<String, int> access = const {},
      PreloadInsert? preload}) {
    if (failNextPut) {
      failNextPut = false;
      return Future.error(const TileStoreException('QuotaExceededError', 'fake'));
    }
    if (failNextPutWith case final Object e) {
      failNextPutWith = null;
      return Future.error(e);
    }
    return _tx(() {
      _touch(access);
      final old = _tiles[id];
      if (bytes == null) {
        if (old != null) {
          old
            ..access = now
            ..staleAt = staleAtMs;
          if (lastModifiedMs != null) old.lastModified = lastModifiedMs;
          if (etag != null) old.etag = etag;
        }
      } else {
        var a = now;
        if (preload != null) {
          if (old != null) {
            a = old.access; // keeps its place (the batch's reads already applied)
          } else {
            a = preloadAccessFrom(preload, [
              for (final c in preload.children)
                [_tiles[c]?.access, access[c]].whereType<int>().fold<int?>(null, (m, v) => m == null || v > m ? v : m),
            ]);
            if ((access[id] ?? a) > a) a = access[id]!;
          }
        }
        _tiles[id] = _Rec(source, bytes.length, a, staleAtMs, lastModifiedMs, etag, Uint8List.fromList(bytes));
        _add(source, bytes.length - (old?.size ?? 0), old == null ? 1 : 0);
        if (preload != null && old == null && a > preload.base) {
          _touch({for (var d = 0; d < preload.ancestors.length; d++) preload.ancestors[d]: a + d + 1});
        }
      }
      return _total;
    });
  }

  @override
  Future<List<int>> oldestAccess(int bytes) => _tx(() {
        final out = <int>[];
        var sum = 0;
        for (final r in _lruOrder()) {
          if (sum >= bytes) break;
          sum += r.value.size;
          out.add(r.value.access);
        }
        return out;
      });

  List<MapEntry<String, _Rec>> _lruOrder() => _tiles.entries.toList()
    ..sort((a, b) {
      final c = a.value.access.compareTo(b.value.access);
      return c != 0 ? c : a.key.compareTo(b.key);
    });

  @override
  Future<void> touch(Map<String, int> access) {
    touchTransactions++;
    return _tx(() => _touch(access));
  }

  @override
  Future<({int removed, int total})> evict(int targetBytes, int maxRows) => _tx(() {
        var total = _total, removed = 0;
        if (total <= targetBytes) return (removed: 0, total: total);
        for (final e in _lruOrder()) {
          if (total <= targetBytes || removed >= maxRows) break;
          _tiles.remove(e.key);
          _add(e.value.source, -e.value.size, -1);
          total -= e.value.size;
          removed++;
        }
        return (removed: removed, total: total);
      });

  @override
  Future<void> clear() => _tx(() {
        _tiles.clear();
        _sources.clear();
      });
}

/// One cache under test.
class CacheUnderTest {
  final TileCacheBackend backend;
  final TileCacheAdmin admin;

  /// Waits until fire-and-forget writes (and any eviction) are done.
  final Future<void> Function() settle;
  const CacheUnderTest(this.backend, this.admin, this.settle);
}

/// The behaviour every tile cache shares. [open] returns a cache over the
/// same storage each time it is called within one test (a restart);
/// [fresh] is called once per test to start from empty storage.
void tileCacheContract(String label,
    {required Future<void> Function() fresh, required Future<CacheUnderTest> Function() open}) {
  group('$label contract:', () {
    const a = 'a.example', b = 'b.example';
    TileKey k(int z, int x, int y, [String s = a]) => (source: s, z: z, x: x, y: y);
    Uint8List blob(int n, [int fill = 1]) => Uint8List(n)..fillRange(0, n, fill);
    Future<void> tick() => Future<void>.delayed(const Duration(milliseconds: 3));

    setUp(fresh);

    test('put / get / staleAt round trip; usage per source; survives a restart', () async {
      var c = await open();
      c.backend.acquire();
      c.backend.put(k(3, 1, 2), staleAtMs: 5000, lastModifiedMs: 400, etag: '"e1"', bytes: blob(10, 7));
      c.backend.put(k(4, 0, 0, b), staleAtMs: 1, bytes: blob(3));
      await c.settle();
      final t = (await c.backend.get(k(3, 1, 2)))!;
      expect(t.bytes, blob(10, 7));
      expect(t.staleAtMs, 5000);
      expect(t.lastModifiedMs, 400);
      expect(t.etag, '"e1"');
      expect(await c.backend.get(k(3, 1, 3)), isNull);
      expect(await c.backend.staleAt(k(4, 0, 0, b)), 1);
      expect(await c.backend.staleAt(k(4, 0, 1, b)), isNull);
      final s = (await c.admin.stats())!;
      expect(s.totalBytes, 13);
      expect(s.capBytes, 100 * 1000 * 1000);
      expect(s.sources, {a: const SourceUsage(10, 1), b: const SourceUsage(3, 1)});
      expect(s.sources.keys.first, a, reason: 'largest first');
      c.backend.release();

      c = await open();
      c.backend.acquire();
      expect((await c.backend.get(k(3, 1, 2)))!.bytes, blob(10, 7));
      expect((await c.admin.stats())!.totalBytes, 13);
      c.backend.release();
    });

    test('304 (no bytes) refreshes metadata, keeps bytes and etag; ignored for a missing tile; replace keeps counters exact',
        () async {
      final c = await open();
      c.backend.acquire();
      c.backend.put(k(1, 0, 0), staleAtMs: 10, etag: '"x"', lastModifiedMs: 5, bytes: blob(4));
      c.backend.put(k(1, 0, 0), staleAtMs: 99999);
      c.backend.put(k(1, 1, 1), staleAtMs: 1);
      c.backend.put(k(1, 1, 0), staleAtMs: 1, bytes: blob(100));
      c.backend.put(k(1, 1, 0), staleAtMs: 2, bytes: blob(30));
      await c.settle();
      final t = (await c.backend.get(k(1, 0, 0)))!;
      expect(t.staleAtMs, 99999);
      expect(t.etag, '"x"');
      expect(t.lastModifiedMs, 5);
      expect(t.bytes, blob(4));
      expect(await c.backend.get(k(1, 1, 1)), isNull);
      expect((await c.admin.stats())!.sources[a], const SourceUsage(34, 2));
      c.backend.release();
    });

    test('fallback: nearest ancestor within the levels and the children at z+1', () async {
      final c = await open();
      c.backend.acquire();
      c.backend.put(k(4, 2, 3), staleAtMs: 1, bytes: blob(2, 4)); // 2 levels above (6, 8..11, 12..15)
      c.backend.put(k(7, 20, 26), staleAtMs: 1, bytes: blob(2, 7)); // child (dx 0, dy 0) of (6, 10, 13)
      c.backend.put(k(7, 21, 27), staleAtMs: 1, bytes: blob(2, 8)); // child (1, 1)
      await c.settle();
      final fb = await c.backend.fallback(k(6, 10, 13), 4);
      expect(fb.dz, 2);
      expect(fb.ancestor!.bytes, blob(2, 4));
      expect(fb.children.keys.toSet(), {(0, 0), (1, 1)});
      expect(fb.children[(1, 1)]!.bytes, blob(2, 8));
      expect((await c.backend.fallback(k(6, 10, 13), 1)).ancestor, isNull, reason: 'beyond the levels asked');
      expect((await c.backend.fallback(k(6, 40, 40), 4)).isEmpty, isTrue);
      c.backend.release();
    });

    test('fallback: the highest cached zoom wins (z15 missing, z12 + z9 cached → z12), down to z0', () async {
      final c = await open();
      c.backend.acquire();
      const far = 4102444800000; // 2100: fresh
      TileKey up(int d) => k(15 - d, 17000 >> d, 11000 >> d);
      c.backend.put(up(3), staleAtMs: far, bytes: blob(2, 12));
      c.backend.put(up(6), staleAtMs: far, bytes: blob(2, 9));
      c.backend.put(up(15), staleAtMs: far, bytes: blob(2, 0));
      await c.settle();
      var fb = await c.backend.fallback(k(15, 17000, 11000), TileCacheTuning.ancestorLevels);
      expect(fb.dz, 3);
      expect(fb.ancestor!.bytes, blob(2, 12));
      // A neighbour in another z12 tile but the same z9 one: z9.
      fb = await c.backend.fallback(k(15, 17000 + 8, 11000), TileCacheTuning.ancestorLevels);
      expect(fb.dz, 6);
      expect(fb.ancestor!.bytes, blob(2, 9));
      // Far away: only z0 has it.
      fb = await c.backend.fallback(k(15, 1, 1), TileCacheTuning.ancestorLevels);
      expect(fb.dz, 15);
      c.backend.release();
    });

    test('LRU: an ancestor is evicted after the descendants that use it', () async {
      final c = await open();
      await c.admin.setCap(5000);
      c.backend.acquire();
      c.backend.put(k(9, 0, 0), staleAtMs: 1, bytes: blob(100)); // the oldest write…
      await c.settle();
      await tick();
      c.backend.put(k(10, 1, 1), staleAtMs: 1, bytes: blob(1000)); // …but its child marks it used
      await c.settle();
      await tick();
      for (var i = 0; i < 4; i++) {
        c.backend.put(k(14, 100 + i, 0), staleAtMs: 1, bytes: blob(1000));
        await c.settle();
        await tick();
      } // 5100 > 5000 → down to ≤ 4500: one tile goes
      expect(await c.backend.staleAt(k(10, 1, 1)), isNull, reason: 'the least recently used deep tile');
      expect(await c.backend.staleAt(k(9, 0, 0)), isNotNull, reason: 'its ancestor stays');
      c.backend.release();
    });

    test('LRU: over the cap the least recently used tiles go, down to 90 %; a read keeps a tile', () async {
      final c = await open();
      await c.admin.setCap(5000);
      c.backend.acquire();
      for (var i = 0; i < 4; i++) {
        c.backend.put(k(10, i, 0), staleAtMs: 1, bytes: blob(1000));
        await c.settle();
        await tick();
      }
      expect(await c.backend.get(k(10, 0, 0)), isNotNull); // the oldest, now read
      await tick();
      c.backend.put(k(10, 4, 0), staleAtMs: 1, bytes: blob(1000)); // 5000: at the cap
      await c.settle();
      await tick();
      c.backend.put(k(10, 5, 0), staleAtMs: 1, bytes: blob(1000)); // 6000 > 5000 → down to 4500
      await c.settle();
      final s = (await c.admin.stats())!;
      expect(s.totalBytes, 4000);
      expect(await c.backend.get(k(10, 0, 0)), isNotNull, reason: 'read recently');
      expect(await c.backend.staleAt(k(10, 1, 0)), isNull, reason: 'least recently used');
      expect(await c.backend.staleAt(k(10, 2, 0)), isNull);
      expect(await c.backend.staleAt(k(10, 5, 0)), isNotNull);
      c.backend.release();
    });

    test('setCap trims at once; 0 = off (emptied, nothing stored); clear empties; the cap persists', () async {
      var c = await open();
      c.backend.acquire();
      for (var i = 0; i < 10; i++) {
        c.backend.put(k(10, i, 0), staleAtMs: 1, bytes: blob(1000));
      }
      await c.settle();
      expect((await c.admin.stats())!.totalBytes, 10000);
      var s = (await c.admin.setCap(5000))!;
      expect(s.capBytes, 5000);
      expect(s.totalBytes, lessThanOrEqualTo(4500));
      c.backend.release();

      c = await open();
      expect((await c.admin.stats())!.capBytes, 5000, reason: 'cap kept across a restart');
      s = (await c.admin.clear())!;
      expect(s.totalBytes, 0);
      expect(s.sources, isEmpty);
      c.backend.acquire();
      c.backend.put(k(1, 0, 0), staleAtMs: 1, bytes: blob(5));
      await c.settle();
      s = (await c.admin.setCap(0))!;
      expect(s.capBytes, 0);
      expect(s.totalBytes, 0, reason: 'off empties the cache');
      c.backend.put(k(1, 0, 0), staleAtMs: 1, bytes: blob(5));
      await c.settle();
      expect(await c.backend.get(k(1, 0, 0)), isNull, reason: 'off: nothing stored');
      c.backend.release();
    });

    test('preload: stored older than viewed tiles (evicted first); the cap guard keeps recently used tiles',
        () async {
      final c = await open();
      await c.admin.setCap(5000);
      c.backend.acquire();
      expect(await c.backend.preloadRoom(1000), isTrue, reason: 'empty: fits');
      Future<void> put(TileKey key, {bool preload = false}) async {
        c.backend.put(key, staleAtMs: 1, bytes: blob(1000), preload: preload);
        await c.settle();
        await tick();
      }

      await put(k(14, 1, 1));
      await put(k(14, 50, 50), preload: true);
      await put(k(14, 2, 2));
      await put(k(14, 3, 3));
      await put(k(14, 4, 4)); // 5000: at the cap
      expect(await c.backend.preloadRoom(100), isFalse,
          reason: 'room would evict a tile used / preloaded minutes ago: no thrash');
      await put(k(14, 5, 5)); // 6000 → down to 4500: two go
      expect(await c.backend.staleAt(k(14, 50, 50)), isNull, reason: 'the preloaded, never viewed tile first');
      expect(await c.backend.staleAt(k(14, 1, 1)), isNull, reason: 'then the least recently viewed');
      expect(await c.backend.staleAt(k(14, 2, 2)), isNotNull);
      expect(await c.backend.staleAt(k(13, 25, 25)), isNull);
      await c.admin.setCap(0);
      expect(await c.backend.preloadRoom(1), isFalse, reason: 'cache off');
      c.backend.release();
    });

    test('preload: a preloaded parent of a viewed tile is kept with it (never older than its child)', () async {
      final c = await open();
      await c.admin.setCap(3500);
      c.backend.acquire();
      c.backend.put(k(14, 8, 8), staleAtMs: 1, bytes: blob(1000)); // viewed
      await c.settle();
      await tick();
      c.backend.put(k(13, 4, 4), staleAtMs: 1, bytes: blob(1000), preload: true); // its parent
      await c.settle();
      await tick();
      c.backend.put(k(14, 100, 100), staleAtMs: 1, bytes: blob(1000)); // viewed later
      await c.settle();
      await tick();
      c.backend.put(k(14, 101, 100), staleAtMs: 1, bytes: blob(1000)); // 4000 > 3500 → ≤ 3150: one goes
      await c.settle();
      expect(await c.backend.staleAt(k(14, 8, 8)), isNull, reason: 'the least recently viewed');
      expect(await c.backend.staleAt(k(13, 4, 4)), isNotNull, reason: 'its parent outlives it');
      c.backend.release();
    });

    test('no user (refs 0): reads give nothing and writes are ignored', () async {
      final c = await open();
      c.backend.put(k(1, 0, 0), staleAtMs: 1, bytes: blob(5));
      await c.settle();
      expect(await c.backend.get(k(1, 0, 0)), isNull);
      c.backend.acquire();
      expect(await c.backend.get(k(1, 0, 0)), isNull);
      c.backend.release();
    });
  });
}
