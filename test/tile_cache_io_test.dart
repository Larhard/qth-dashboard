import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:qth_dashboard/map/tile_cache/tile_cache_io.dart';
import 'package:qth_dashboard/map/tile_cache/tile_cache_store.dart';

import 'tile_cache_contract_support.dart';

const k1 = (source: 'a.example', z: 5, x: 1, y: 2);
const k2 = (source: 'b.example', z: 6, x: 2, y: 4);

void main() {
  late Directory dir;
  setUp(() => dir = Directory.systemTemp.createTempSync('tilecacheio'));
  tearDown(() async {
    // The worker may still be closing the file.
    for (var i = 0; i < 20; i++) {
      try {
        dir.deleteSync(recursive: true);
        return;
      } catch (_) {
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
    }
  });

  String db() => '${dir.path}/tile_cache.sqlite';

  // The behaviour shared with the web planner's cache (S27).
  final opened = <TileCache>[];
  tileCacheContract('io (SQLite worker)', fresh: () async {}, open: () async {
    final c = TileCache.forPaths(dbPath: db(), flushDelay: const Duration(hours: 1));
    if (opened.isNotEmpty) await Future<void>.delayed(const Duration(milliseconds: 100)); // previous worker closing
    opened.add(c);
    // A round trip to the worker after fire-and-forget puts: they are done.
    return CacheUnderTest(c, c, () async {
      if (c.refs > 0) await c.flush();
    });
  });

  test('worker: put / get / fallback; deletes the old flutter_map cache dir; survives a restart', () async {
    final legacy = Directory('${dir.path}/$legacyCacheDirName')..createSync();
    File('${legacy.path}/tile.bin').writeAsBytesSync([1, 2, 3]);

    var c = TileCache.forPaths(dbPath: db(), legacyDir: legacy.path);
    expect(await c.get(k1), isNull, reason: 'no user: nothing opened');
    expect(c.spawnCount, 0);

    c.acquire();
    c.put(k1, staleAtMs: 123, etag: '"e"', bytes: Uint8List.fromList([9, 9, 9]));
    c.put(k2, staleAtMs: 1, bytes: Uint8List(10));
    final t = await c.get(k1);
    expect(t!.bytes, [9, 9, 9]);
    expect(t.etag, '"e"');
    expect(await c.staleAt(k2), 1);
    expect(await c.meta(k1), (staleAtMs: 123, lastModifiedMs: null, etag: '"e"'), reason: 'validators via the worker');
    expect((await c.fallback((source: 'a.example', z: 6, x: 2, y: 4), 4)).ancestor, isNotNull);
    expect(legacy.existsSync(), isFalse, reason: 'old cache directory removed');
    expect(c.spawnCount, 1);
    final s = (await c.stats())!;
    expect(s.totalBytes, 13);
    expect(s.sources, {'b.example': const SourceUsage(10, 1), 'a.example': const SourceUsage(3, 1)});
    c.release(); // closes the worker
    expect(c.refs, 0);

    // A new app run (new instance, same file).
    c = TileCache.forPaths(dbPath: db());
    c.acquire();
    expect((await c.get(k1))!.bytes, [9, 9, 9]);
    expect((await c.stats())!.totalBytes, 13);
    c.release();
  });

  test('settings: setCap trims, 0 = off, clear; stats hold the cache open only for the call', () async {
    final c = TileCache.forPaths(dbPath: db());
    c.acquire();
    for (var i = 0; i < 10; i++) {
      c.put((source: 'a', z: 10, x: i, y: 0), staleAtMs: 1, bytes: Uint8List(1000));
    }
    expect((await c.stats())!.totalBytes, 10000);
    c.release();
    expect(c.refs, 0);

    var s = (await c.setCap(5000))!;
    expect(c.refs, 0, reason: 'released after the call');
    expect(s.capBytes, 5000);
    expect(s.totalBytes, lessThanOrEqualTo(4500));
    s = (await c.clear())!;
    expect(s.totalBytes, 0);
    s = (await c.setCap(0))!;
    expect(s.capBytes, 0);
    c.acquire();
    c.put(k1, staleAtMs: 1, bytes: Uint8List(5));
    expect(await c.get(k1), isNull, reason: 'off: nothing stored');
    c.release();
  });

  test('reads are written in one batch after the flush delay (one-shot), and on close', () async {
    final c = TileCache.forPaths(dbPath: db(), flushDelay: const Duration(milliseconds: 100));
    c.acquire();
    c.put(k1, staleAtMs: 1, bytes: Uint8List(1));
    await c.get(k1);
    c.release(); // close writes the pending read
    await Future<void>.delayed(const Duration(milliseconds: 200));
    final store = TileCacheStore.open(db());
    final t0 = store.debugLastAccess(k1)!;
    store.close();

    c.acquire();
    await Future<void>.delayed(const Duration(milliseconds: 5));
    await c.get(k1);
    await Future<void>.delayed(const Duration(milliseconds: 300)); // timer fired
    final peek = TileCacheStore.open(db());
    expect(peek.debugLastAccess(k1)!, greaterThan(t0), reason: 'flushed by the one-shot timer while open');
    peek.close();
    c.release();
  });

  test('unavailable paths: runs without a cache (no throw)', () async {
    final c = TileCache.forPaths(dbPath: '${dir.path}/missing/dir/x.sqlite');
    c.acquire();
    expect(await c.get(k1), isNull);
    c.release();
  });
}
