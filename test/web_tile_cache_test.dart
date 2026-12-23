import 'dart:async';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart';
import 'package:http/testing.dart';
import 'package:qth_dashboard/config/tuning.dart';
import 'package:qth_dashboard/map/tile_cache/cached_tile_provider.dart';
import 'package:qth_dashboard/map/tile_cache/tile_cache_settings_tile.dart';
import 'package:qth_dashboard/map/tile_cache/web_tile_cache.dart';

import 'tile_cache_contract_support.dart';

/// S27: the web planner's tile cache logic ([WebTileCache]) over an in-memory
/// [TileRecordStore]; the IndexedDB store itself runs the same contract in
/// Chrome (test/tile_cache_web_idb_test.dart).
void main() {
  late FakeTileRecordStore store;
  tileCacheContract('web (fake store)', fresh: () async => store = FakeTileRecordStore(), open: () async {
    final c = WebTileCache(openStore: () async => store, flushDelay: const Duration(hours: 1));
    return CacheUnderTest(c, c, c.idle);
  });

  TileKey k(int z, int x, int y, [String s = 'tile.openstreetmap.org']) => (source: s, z: z, x: x, y: y);
  Uint8List blob(int n) => Uint8List(n);

  group('web cache:', () {
    late int now;
    setUp(() {
      store = FakeTileRecordStore();
      now = 1000;
    });
    WebTileCache make({Future<StorageEstimate?> Function()? estimate, Duration flush = const Duration(hours: 1)}) =>
        WebTileCache(openStore: () async => store, estimate: estimate, clock: () => now, flushDelay: flush);

    test('preload: stored with the preload age (or above its children); the guard looks at what eviction takes',
        () async {
      const day = 86400000;
      now = 400 * day;
      final c = make();
      c.acquire();
      await c.setCap(10000);
      for (var i = 0; i < 9; i++) {
        c.put(k(14, i, 0), staleAtMs: 1, bytes: blob(1000)); // viewed now
      }
      await c.idle();
      expect(await c.preloadRoom(500), isTrue, reason: 'fits under the cap');
      expect(await c.preloadRoom(2000), isFalse, reason: 'would evict tiles viewed just now');
      now += 11 * 60000;
      expect(await c.preloadRoom(2000), isTrue, reason: 'those were viewed > 10 min ago');
      c.put(k(13, 0, 0), staleAtMs: 1, bytes: blob(500), preload: true); // parent of (14,0,0) and (14,1,0)
      c.put(k(13, 40, 40), staleAtMs: 1, bytes: blob(500), preload: true); // nothing below it
      await c.idle();
      expect(store.debugAccess('tile.openstreetmap.org/13/40/40'), now - TileCacheTuning.preloadAgeOffset.inMilliseconds);
      expect(store.debugAccess('tile.openstreetmap.org/13/0/0'), 400 * day + 1, reason: 'above its viewed children');
      expect(store.debugAccess('tile.openstreetmap.org/12/20/20'), isNull);
      expect(await c.preloadRoom(2000), isFalse, reason: 'would evict the preload made just now');
      c.release();
    });

    test('hosts: the CORS-checked tile servers and their subdomains only; never conditional requests', () {
      final c = make();
      expect(c.cachesHost('tile.openstreetmap.org'), isTrue);
      expect(c.cachesHost('a.tile.opentopomap.org'), isTrue);
      expect(c.cachesHost('tile.opentopomap.org'), isTrue);
      expect(c.cachesHost('mapy.geoportal.gov.pl'), isTrue);
      expect(c.cachesHost('evil-tile.openstreetmap.org.example'), isFalse);
      expect(c.cachesHost('tiles.example.com'), isFalse);
      expect(c.conditionalRequests, isFalse);
    });

    test('reads are batched: one touch transaction after the delay (ancestors included), and on release', () async {
      final c = make(flush: const Duration(milliseconds: 30));
      c.acquire();
      c.put(k(10, 8, 8), staleAtMs: 1, bytes: blob(10));
      c.put(k(9, 4, 4), staleAtMs: 1, bytes: blob(10));
      await c.idle();
      now = 5000;
      for (var i = 0; i < 20; i++) {
        await c.get(k(10, 8, 8));
      }
      expect(store.touchTransactions, 0, reason: 'nothing written per read');
      expect(c.pendingAccessCount, 1 + 10, reason: 'the tile and every ancestor to z0');
      await Future<void>.delayed(const Duration(milliseconds: 80));
      expect(store.touchTransactions, 1);
      expect(store.debugAccess('tile.openstreetmap.org/9/4/4'), 5001,
          reason: 'ancestor marked with its child, just after it (evicted after it)');
      now = 6000;
      await c.get(k(10, 8, 8));
      c.release();
      await c.idle();
      expect(store.touchTransactions, 2, reason: 'last user gone: pending reads written');
      expect(store.debugAccess('tile.openstreetmap.org/10/8/8'), 6000);
    });

    test('S29: the tiles asked for in one pass are read in ONE transaction', () async {
      final c = make();
      c.acquire();
      for (var x = 0; x < 4; x++) {
        c.put(k(12, x, 7), staleAtMs: 99, bytes: blob(10 + x));
      }
      await c.idle();
      final before = store.transactions;
      // A zoom step: flutter_map starts every new tile synchronously.
      final keys = [for (var x = 0; x < 6; x++) k(12, x, 7)];
      final got = await Future.wait([for (final key in keys) c.get(key)]);
      expect(store.transactions - before, 1, reason: 'one getMany, not one transaction per tile');
      expect(c.readBatches, 1);
      expect([for (final t in got) t?.bytes.length], [10, 11, 12, 13, null, null]);
      expect(c.pendingAccessCount, greaterThan(0), reason: 'hits still mark the LRU order');

      // Reads in separate turns still work, one transaction each.
      expect((await c.get(k(12, 1, 7)))?.bytes.length, 11);
      expect(await c.get(k(12, 9, 9)), isNull);
      expect(c.readBatches, 3);
    });

    test('S29: a failed batch read answers null for every tile (network then), no throw', () async {
      final failing = _FailingReads();
      final c = WebTileCache(openStore: () async => failing, flushDelay: const Duration(hours: 1));
      c.acquire();
      final got = await Future.wait([c.get(k(1, 0, 0)), c.get(k(1, 1, 0))]);
      expect(got, [null, null]);
      expect(c.pendingAccessCount, 0);
    });

    test('the store is opened once; an open failure means no cache (no throw)', () async {
      final c = make();
      c.acquire();
      await c.get(k(1, 0, 0));
      await c.staleAt(k(1, 0, 0));
      await c.stats();
      expect(c.openCount, 1);

      final broken = WebTileCache(openStore: () async => throw StateError('no IndexedDB'));
      broken.acquire();
      broken.put(k(1, 0, 0), staleAtMs: 1, bytes: blob(1));
      await broken.idle();
      expect(await broken.get(k(1, 0, 0)), isNull);
      expect((await broken.fallback(k(1, 0, 0), 4)).isEmpty, isTrue);
      expect(await broken.stats(), isNull);
      final none = WebTileCache(openStore: () async => null);
      none.acquire();
      expect(await none.get(k(1, 0, 0)), isNull);
    });

    test('quota: the cache stays below half of the free storage, whatever the cap', () async {
      // 1 MB quota, 400 kB used by other data: free 600 kB → limit 300 kB.
      var est = (quota: 1000000, usage: 400000);
      final c = make(estimate: () async => est);
      c.acquire();
      for (var i = 0; i < 40; i++) {
        c.put(k(12, i, 0), staleAtMs: 1, bytes: blob(10000));
        now++;
      }
      await c.idle();
      expect(c.effectiveCapBytes, lessThanOrEqualTo(300000));
      expect(store.debugScanBytes, lessThanOrEqualTo(300000));
      final s = (await c.stats())!;
      expect(s.capBytes, TileCacheTuning.defaultCapBytes, reason: 'the chosen cap is unchanged');
      expect(s.quotaLimitBytes, isNotNull);
      expect(s.totalBytes, store.debugScanBytes);

      // Plenty of space again: no limit shown.
      est = (quota: 10000000000, usage: 400000);
      expect((await c.stats())!.quotaLimitBytes, isNull);
    });

    test('quota re-read only every webQuotaRecheckBytes written (not per tile)', () async {
      var calls = 0;
      final c = make(estimate: () async {
        calls++;
        return (quota: 100000000000, usage: 0);
      });
      c.acquire();
      const n = 50;
      for (var i = 0; i < n; i++) {
        c.put(k(12, i, 0), staleAtMs: 1, bytes: blob(TileCacheTuning.webQuotaRecheckBytes ~/ 10));
      }
      await c.idle();
      expect(calls, 1 + n ~/ 10, reason: 'on open, then once per recheck volume');
    });

    test('a refused write (QuotaExceededError) shrinks the cache instead of failing', () async {
      final c = make();
      c.acquire();
      for (var i = 0; i < 10; i++) {
        c.put(k(12, i, 0), staleAtMs: 1, bytes: blob(1000));
        now++;
      }
      await c.idle();
      expect(store.debugScanBytes, 10000);
      store.failNextPut = true;
      c.put(k(12, 99, 0), staleAtMs: 1, bytes: blob(1000));
      await c.idle();
      expect(store.has('tile.openstreetmap.org/12/99/0'), isFalse);
      expect(store.debugScanBytes, lessThanOrEqualTo(8100), reason: 'trimmed below 90 % of what it held');
      expect(c.effectiveCapBytes, lessThanOrEqualTo(9000));
    });

    test('audit C: missing-tile fallbacks asked for together are read in ONE transaction, same answers', () async {
      final c = make();
      c.acquire();
      // Cached: a z10 ancestor, a z11 ancestor of some tiles, z13 children.
      c.put(k(10, 100, 200), staleAtMs: 1, bytes: blob(10));
      c.put(k(11, 201, 400), staleAtMs: 2, bytes: blob(11));
      for (final (x, y) in [(808, 1604), (810, 1605), (812, 1606)]) {
        c.put(k(13, x, y), staleAtMs: 3, bytes: blob(13));
      }
      await c.idle();
      // A zoom step offline: an 8 × 6 block of z12 tiles goes missing.
      final keys = [for (var x = 400; x < 408; x++) for (var y = 800; y < 806; y++) k(12, x, y)];

      // Reference: the old per-tile answer, straight from the store.
      Future<TileFallback> oracle(TileKey key, int levels) async {
        var dz = 0;
        StoredTile? a;
        for (var d = 1; d <= levels && key.z - d >= 0; d++) {
          final t = await store.get(tileRecordId((source: key.source, z: key.z - d, x: key.x >> d, y: key.y >> d)));
          if (t != null) {
            dz = d;
            a = t;
            break;
          }
        }
        final kids = <(int, int), StoredTile>{};
        for (final q in [(0, 0), (1, 0), (0, 1), (1, 1)]) {
          final t = await store.get(tileRecordId((source: key.source, z: key.z + 1, x: key.x * 2 + q.$1, y: key.y * 2 + q.$2)));
          if (t != null) kids[q] = t;
        }
        return TileFallback(dz: dz, ancestor: a, children: kids);
      }

      final before = store.transactions;
      final got = await Future.wait([for (final key in keys) c.fallback(key, TileCacheTuning.ancestorLevels)]);
      expect(store.transactions - before, 2,
          reason: '${keys.length} fallbacks: one getMany for the near levels, one for the far ones of the tiles '
              'that found nothing near');
      expect(c.fallbackBatches, 2);
      var withAncestor = 0, withKids = 0;
      for (var i = 0; i < keys.length; i++) {
        final want = await oracle(keys[i], TileCacheTuning.ancestorLevels);
        final have = got[i];
        expect(have.dz, want.dz, reason: '${keys[i]}');
        expect(have.ancestor?.staleAtMs, want.ancestor?.staleAtMs, reason: '${keys[i]}');
        expect(have.children.keys.toSet(), want.children.keys.toSet(), reason: '${keys[i]}');
        if (have.ancestor != null) withAncestor++;
        if (have.children.isNotEmpty) withKids++;
      }
      expect(withAncestor, greaterThan(0));
      expect(withKids, 3, reason: 'the three tiles with cached children');
      expect(got[keys.indexOf(k(12, 402, 801))].dz, 1, reason: 'nearest ancestor (z11) wins over z10');

      // Fallbacks in separate windows: one transaction each; levels respected.
      expect((await c.fallback(k(12, 400, 800), 1)).ancestor, isNull, reason: 'z10 is 2 levels up');
      expect((await c.fallback(k(1, 0, 0), 4)).isEmpty, isTrue);
      expect(c.fallbackBatches, 4);
    });

    test('fallback: the highest cached zoom wins, down to z0; stale past the limit skipped', () async {
      final c = make();
      c.acquire();
      // z15 tile (x 17000, y 11000) missing; its z12 and z9 ancestors cached.
      const z15 = (source: 'tile.openstreetmap.org', z: 15, x: 17000, y: 11000);
      TileKey up(int d) => (source: z15.source, z: 15 - d, x: z15.x >> d, y: z15.y >> d);
      final fresh = now + const Duration(days: 7).inMilliseconds;
      c.put(up(3), staleAtMs: fresh, bytes: blob(12));
      c.put(up(6), staleAtMs: fresh, bytes: blob(9));
      await c.idle();
      var fb = await c.fallback(z15, TileCacheTuning.ancestorLevels);
      expect(fb.dz, 3, reason: 'z12, not z9');
      expect(fb.ancestor!.bytes.length, 12);

      // Only z9 (beyond the near levels: the second read finds it).
      store = FakeTileRecordStore();
      final c2 = make();
      c2.acquire();
      c2.put(up(6), staleAtMs: fresh, bytes: blob(9));
      c2.put(up(15), staleAtMs: fresh, bytes: blob(1)); // z0
      await c2.idle();
      fb = await c2.fallback(z15, TileCacheTuning.ancestorLevels);
      expect(fb.dz, 6);
      fb = await c2.fallback((source: z15.source, z: 15, x: 1, y: 1), TileCacheTuning.ancestorLevels);
      expect(fb.dz, 15, reason: 'z0 is still searched');

      // z12 stale for more than OSM's display limit: skipped, z9 used.
      store = FakeTileRecordStore();
      final c3 = make();
      c3.acquire();
      final limit = TileCacheTuning.staleDisplayLimit['tile.openstreetmap.org']!.inMilliseconds;
      c3.put(up(3), staleAtMs: now - limit - 1, bytes: blob(12));
      c3.put(up(6), staleAtMs: fresh, bytes: blob(9));
      await c3.idle();
      fb = await c3.fallback(z15, TileCacheTuning.ancestorLevels);
      expect(fb.dz, 6);
    });

    test('audit C: a failed fallback read answers empty for every tile (no throw)', () async {
      final c = WebTileCache(openStore: () async => _FailingReads(), fallbackWindow: Duration.zero);
      c.acquire();
      final got = await Future.wait([c.fallback(k(5, 1, 1), 4), c.fallback(k(5, 2, 1), 4)]);
      expect(got.every((f) => f.isEmpty), isTrue);
    });

    test('audit C: a transient write failure skips the tile only — no shrink, the cache stays on', () async {
      final c = make();
      c.acquire();
      for (var i = 0; i < 10; i++) {
        c.put(k(12, i, 0), staleAtMs: 1, bytes: blob(1000));
        now++;
      }
      await c.idle();
      final cap = c.effectiveCapBytes;
      // A transaction aborted while the tab closes.
      store.failNextPutWith = const TileStoreException('AbortError', 'transaction aborted');
      c.put(k(12, 99, 0), staleAtMs: 1, bytes: blob(1000));
      await c.idle();
      expect(store.has('tile.openstreetmap.org/12/99/0'), isFalse);
      expect(store.debugScanBytes, 10000, reason: 'nothing evicted');
      expect(c.effectiveCapBytes, cap, reason: 'limit unchanged');
      c.put(k(12, 100, 0), staleAtMs: 1, bytes: blob(1000));
      await c.idle();
      expect(store.has('tile.openstreetmap.org/12/100/0'), isTrue, reason: 'later writes go on');
      expect(c.reopens, 0, reason: 'the database was not closed');
    });

    test('audit C: a quota error on an EMPTY cache does not turn it off for the session', () async {
      final c = make();
      c.acquire();
      store.failNextPut = true;
      c.put(k(12, 0, 0), staleAtMs: 1, bytes: blob(1000));
      await c.idle();
      expect(c.effectiveCapBytes, greaterThan(0));
      c.put(k(12, 1, 0), staleAtMs: 1, bytes: blob(1000));
      await c.idle();
      expect(store.has('tile.openstreetmap.org/12/1/0'), isTrue);
    });

    test('audit C: the error name survives as TileStoreException; quota is told apart by it', () {
      expect(isQuotaError(const TileStoreException('QuotaExceededError', 'x')), isTrue);
      expect(isQuotaError(const TileStoreException('AbortError', 'x')), isFalse);
      expect(isQuotaError(const TileStoreException('InvalidStateError', 'x')), isFalse);
      expect(isQuotaError(StateError('QuotaExceededError: from a request')), isTrue);
      expect(isQuotaError(StateError('UnknownError')), isFalse);
    });

    test('audit C: a database closed under the cache (another tab upgrades) is opened again', () async {
      var opens = 0;
      final stores = [FakeTileRecordStore(), FakeTileRecordStore()];
      final c = WebTileCache(openStore: () async => stores[opens++], flushDelay: const Duration(hours: 1));
      c.acquire();
      c.put(k(12, 0, 0), staleAtMs: 1, bytes: blob(100));
      await c.idle();
      stores[0].closed = true;
      stores[0].failNextPutWith = const TileStoreException('InvalidStateError', 'The database connection is closing.');
      c.put(k(12, 1, 0), staleAtMs: 1, bytes: blob(100));
      await c.idle();
      expect(c.reopens, 1);
      expect(c.effectiveCapBytes, TileCacheTuning.defaultCapBytes, reason: 'no shrink');
      c.put(k(12, 2, 0), staleAtMs: 1, bytes: blob(100));
      await c.idle();
      expect(c.openCount, 2, reason: 'opened again on the next use');
      expect(stores[1].has('tile.openstreetmap.org/12/2/0'), isTrue);
    });

    test('eviction runs in chunks of trimChunk tiles and the counters stay exact', () async {
      final c = make();
      c.acquire();
      const n = TileCacheTuning.trimChunk * 2 + 10;
      for (var i = 0; i < n; i++) {
        c.put(k(14, i, 0), staleAtMs: 1, bytes: blob(100));
        now++;
      }
      await c.idle();
      final before = store.transactions;
      final s = (await c.setCap(100 * 10))!; // keep ~9 tiles
      expect(s.totalBytes, lessThanOrEqualTo(900));
      expect(s.totalBytes, store.debugScanBytes);
      expect(store.transactions - before, greaterThanOrEqualTo(3), reason: 'several eviction transactions');
      expect(store.has('tile.openstreetmap.org/14/${n - 1}/0'), isTrue, reason: 'newest kept');
      expect(store.has('tile.openstreetmap.org/14/0/0'), isFalse);
    });

    test('two tabs share one store: counters stay exact (kept by the store, not the page)', () async {
      final tab1 = make(), tab2 = make();
      tab1.acquire();
      tab2.acquire();
      tab1.put(k(5, 0, 0), staleAtMs: 1, bytes: blob(100));
      tab2.put(k(5, 0, 0), staleAtMs: 1, bytes: blob(40)); // same tile, replaced
      tab2.put(k(5, 1, 0), staleAtMs: 1, bytes: blob(10));
      await tab1.idle();
      await tab2.idle();
      expect((await tab1.stats())!.totalBytes, 50);
      expect((await tab2.stats())!.sources['tile.openstreetmap.org'], const SourceUsage(50, 2));
    });
  });

  group('through CachedTileProvider (offline):', () {
    Future<Uint8List> solidPng(ui.Color color) async {
      final rec = ui.PictureRecorder();
      ui.Canvas(rec).drawRect(const ui.Rect.fromLTWH(0, 0, 256, 256), ui.Paint()..color = color);
      final img = await rec.endRecording().toImage(256, 256);
      return (await img.toByteData(format: ui.ImageByteFormat.png))!.buffer.asUint8List();
    }

    Future<ImageInfo> load(CachedTileProvider p, TileCoordinates c, String template) {
      final ip = p.getImageWithCancelLoadingSupport(c, TileLayer(urlTemplate: template), Completer<void>().future);
      final done = Completer<ImageInfo>();
      ip.resolve(ImageConfiguration.empty).addListener(ImageStreamListener((info, _) => done.complete(info),
          onError: (e, _) => done.isCompleted ? null : done.completeError(e)));
      return done.future;
    }

    const osm = 'https://tile.openstreetmap.org/{z}/{x}/{y}.png';
    const headers = {'cache-control': 'max-age=60'};

    testWidgets('viewed online, then offline: the tile and a zoomed-in view of it come from the cache',
        (tester) async {
      await tester.runAsync(() async {
        store = FakeTileRecordStore();
        final cache = WebTileCache(openStore: () async => store, flushDelay: const Duration(hours: 1));
        final tile = await solidPng(const ui.Color(0xFF00FF00));
        var online = true;
        final requests = <String>[];
        final client = MockClient((req) async {
          requests.add(req.url.path);
          if (!online) throw ClientException('Failed to fetch');
          expect(req.headers.containsKey('If-None-Match'), isFalse);
          return Response.bytes(tile, 200, headers: headers);
        });
        var p = CachedTileProvider(backend: cache, httpClient: client);
        await load(p, const TileCoordinates(70, 40, 7), osm);
        await cache.idle();
        expect(store.has('tile.openstreetmap.org/7/70/40'), isTrue);
        await p.dispose();
        PaintingBinding.instance.imageCache.clear();

        online = false; // a reload with the network gone
        p = CachedTileProvider(backend: cache, httpClient: client);
        final same = await load(p, const TileCoordinates(70, 40, 7), osm);
        expect(same.image.width, 256);
        final zoomed = await load(p, const TileCoordinates(141, 81, 8), osm); // never viewed: from its parent
        expect(zoomed.debugLabel, endsWith('(fallback)'));
        expect(requests.where((r) => r.startsWith('/8/')).length, 1, reason: 'tried the network once');
        await p.dispose();
        PaintingBinding.instance.imageCache.clear();
        expect(cache.refs, 0);
      });
    });

    testWidgets('a host the cache does not take loads from the network only (nothing read or stored)',
        (tester) async {
      await tester.runAsync(() async {
        store = FakeTileRecordStore();
        final cache = WebTileCache(openStore: () async => store);
        final tile = await solidPng(const ui.Color(0xFFFF0000));
        final p = CachedTileProvider(
            backend: cache, httpClient: MockClient((_) async => Response.bytes(tile, 200, headers: headers)));
        final info = await load(p, const TileCoordinates(1, 1, 3), 'https://tiles.example.com/{z}/{x}/{y}.png');
        expect(info.image.width, 256);
        await cache.idle();
        expect(store.transactions, 0, reason: 'store never touched');
        await p.dispose();
        PaintingBinding.instance.imageCache.clear();
      });
    });
  });

  testWidgets('dialog (browser wording): usage, quota note, Clear', (tester) async {
    store = FakeTileRecordStore();
    final cache = WebTileCache(
        openStore: () async => store, estimate: () async => (quota: 1000000, usage: 0), flushDelay: const Duration(hours: 1));
    await tester.runAsync(() async {
      cache.acquire();
      cache.put((source: 'tile.openstreetmap.org', z: 3, x: 0, y: 0), staleAtMs: 1, bytes: Uint8List(200000));
      await cache.idle();
      cache.release();
    });
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: Builder(
          builder: (ctx) => TextButton(
              onPressed: () => showTileCacheDialog(ctx, dayMode: true, cache: cache, inBrowser: true),
              child: const Text('open')),
        ),
      ),
    ));
    await tester.tap(find.text('open'));
    for (var i = 0; i < 5; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
      await tester.pump();
    }
    expect(find.textContaining('in this browser'), findsOneWidget);
    expect(find.text('OpenStreetMap: 0.2 MB · 1 tiles'), findsOneWidget);
    expect(find.byKey(const ValueKey('tileCacheQuota')), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('tileCacheClear')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Clear'));
    for (var i = 0; i < 5; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
      await tester.pump();
    }
    expect(find.text('Used: 0 MB'), findsOneWidget);
    expect(store.debugScanBytes, 0);
  });
}

/// A store whose batch reads fail (e.g. the database was closed by another tab).
class _FailingReads extends FakeTileRecordStore {
  @override
  Future<List<StoredTile?>> getMany(List<String> ids) => Future.error(StateError('InvalidStateError: fake'));
}
