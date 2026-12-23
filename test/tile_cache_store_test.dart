import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:qth_dashboard/config/tuning.dart';
import 'package:qth_dashboard/map/tile_cache/tile_cache_store.dart';

TileKey k(int z, int x, int y, [String s = 'a.example']) => (source: s, z: z, x: x, y: y);
Uint8List blob(int n, [int fill = 1]) => Uint8List(n)..fillRange(0, n, fill);

void main() {
  late int now;
  int clock() => now;
  setUp(() => now = 1000);

  test('put / get round trip with metadata; missing → null', () {
    final s = TileCacheStore.inMemory(clock: clock);
    s.put(k(3, 1, 2), staleAtMs: 5000, lastModifiedMs: 400, etag: '"e1"', bytes: blob(10, 7));
    final t = s.get(k(3, 1, 2))!;
    expect(t.bytes, blob(10, 7));
    expect(t.staleAtMs, 5000);
    expect(t.lastModifiedMs, 400);
    expect(t.etag, '"e1"');
    expect(s.get(k(3, 1, 3)), isNull);
    expect(s.totalBytes, 10);
    expect(s.usage(), {'a.example': const SourceUsage(10, 1)});
    s.close();
  });

  test('304: put without bytes refreshes metadata, keeps bytes / etag when absent; ignores missing tiles', () {
    final s = TileCacheStore.inMemory(clock: clock);
    s.put(k(1, 0, 0), staleAtMs: 10, etag: '"x"', lastModifiedMs: 5, bytes: blob(4));
    now = 2000;
    s.put(k(1, 0, 0), staleAtMs: 99999);
    final t = s.get(k(1, 0, 0))!;
    expect(t.staleAtMs, 99999);
    expect(t.etag, '"x"');
    expect(t.lastModifiedMs, 5);
    expect(t.bytes, blob(4));
    s.put(k(1, 1, 1), staleAtMs: 1); // not cached: nothing stored
    expect(s.get(k(1, 1, 1)), isNull);
    expect(s.totalBytes, 4);
    s.close();
  });

  test('replacing a tile keeps the counters exact', () {
    final s = TileCacheStore.inMemory(clock: clock);
    s.put(k(1, 0, 0), staleAtMs: 1, bytes: blob(100));
    s.put(k(1, 0, 0), staleAtMs: 2, bytes: blob(30));
    expect(s.totalBytes, 30);
    expect(s.debugScanBytes(), 30);
    expect(s.usage()['a.example'], const SourceUsage(30, 1));
    s.close();
  });

  test('reads are batched: no write until flushAccess; ancestors marked with the child', () {
    final s = TileCacheStore.inMemory(clock: clock, ancestorLevels: 2);
    s.put(k(5, 8, 8), staleAtMs: 1, bytes: blob(1));
    s.put(k(4, 4, 4), staleAtMs: 1, bytes: blob(1));
    s.put(k(3, 2, 2), staleAtMs: 1, bytes: blob(1));
    s.put(k(2, 1, 1), staleAtMs: 1, bytes: blob(1)); // 3 levels up: not marked
    s.flushAccess(); // the ancestor marks of the puts
    now = 5000;
    s.get(k(5, 8, 8));
    expect(s.pendingAccessCount, 3);
    expect(s.debugLastAccess(k(5, 8, 8)), 1000, reason: 'not written yet');
    s.flushAccess();
    expect(s.pendingAccessCount, 0);
    expect(s.debugLastAccess(k(5, 8, 8)), 5000);
    expect(s.debugLastAccess(k(4, 4, 4)), 5001, reason: 'an ancestor counts as used just after the child');
    expect(s.debugLastAccess(k(3, 2, 2)), 5002);
    expect(s.debugLastAccess(k(2, 1, 1)), 1000);
    s.close();
  });

  test('LRU: an old tile that was read survives; a newer unread one is evicted; trims to 90 %', () {
    final s = TileCacheStore.inMemory(clock: clock, ancestorLevels: 0);
    s.setCap(1000);
    now = 1;
    s.put(k(10, 0, 0), staleAtMs: 1, bytes: blob(300)); // oldest, but read later
    now = 2;
    s.put(k(10, 1, 0), staleAtMs: 1, bytes: blob(300));
    now = 3;
    s.put(k(10, 2, 0), staleAtMs: 1, bytes: blob(300));
    now = 4;
    s.get(k(10, 0, 0)); // pending only — eviction must flush it first
    now = 5;
    s.put(k(10, 3, 0), staleAtMs: 1, bytes: blob(300)); // 1200 > 1000 → trim to ≤ 900
    expect(s.get(k(10, 0, 0)), isNotNull, reason: 'read most recently among the old ones');
    expect(s.get(k(10, 1, 0)), isNull, reason: 'least recently used');
    expect(s.get(k(10, 2, 0)), isNotNull);
    expect(s.get(k(10, 3, 0)), isNotNull);
    expect(s.totalBytes, 900);
    expect(s.totalBytes, lessThanOrEqualTo((1000 * TileCacheTuning.trimToFraction).floor()));
    expect(s.debugScanBytes(), s.totalBytes);
    s.close();
  });

  test('eviction keeps ancestors of tiles in use', () {
    final s = TileCacheStore.inMemory(clock: clock, ancestorLevels: 1);
    s.setCap(1000);
    now = 1;
    s.put(k(4, 2, 2), staleAtMs: 1, bytes: blob(300)); // parent, never read itself
    now = 2;
    s.put(k(5, 4, 4), staleAtMs: 1, bytes: blob(300));
    now = 3;
    s.put(k(9, 0, 0), staleAtMs: 1, bytes: blob(300));
    now = 4;
    s.get(k(5, 4, 4)); // marks its parent too
    now = 5;
    s.put(k(9, 1, 0), staleAtMs: 1, bytes: blob(300));
    expect(s.get(k(4, 2, 2)), isNotNull);
    expect(s.get(k(9, 0, 0)), isNull);
    s.close();
  });

  test('size tracking stays exact across restarts (file reopened)', () {
    final dir = Directory.systemTemp.createTempSync('tilecache');
    addTearDown(() => dir.deleteSync(recursive: true));
    final path = '${dir.path}/t.sqlite';
    var s = TileCacheStore.open(path, clock: clock);
    s.setCap(5000);
    for (var i = 0; i < 30; i++) {
      now++;
      s.put(k(12, i, 0, i.isEven ? 'a' : 'b'), staleAtMs: 1, bytes: blob(100 + i));
    }
    final total = s.totalBytes;
    final usage = s.usage();
    final readAt = ++now;
    s.get(k(12, 28, 0, 'a'));
    s.close(); // flushes the pending read
    s = TileCacheStore.open(path, clock: clock);
    expect(s.capBytes, 5000, reason: 'cap persisted');
    expect(s.totalBytes, total);
    expect(s.debugScanBytes(), total);
    expect(s.usage(), usage);
    expect(s.debugLastAccess(k(12, 28, 0, 'a')), readAt, reason: 'read time written on close');
    expect(s.totalBytes, lessThanOrEqualTo(5000));
    s.close();
  });

  test('setCap trims at once; 0 = off (cleared, nothing stored); clear empties', () {
    final s = TileCacheStore.inMemory(clock: clock);
    s.setCap(10000);
    for (var i = 0; i < 10; i++) {
      now++;
      s.put(k(8, i, 0), staleAtMs: 1, bytes: blob(1000));
    }
    expect(s.totalBytes, 10000);
    s.setCap(5000);
    expect(s.totalBytes, 4000); // ≤ 90 % of 5000
    expect(s.get(k(8, 9, 0)), isNotNull, reason: 'newest kept');
    expect(s.get(k(8, 0, 0)), isNull, reason: 'oldest gone');
    s.clear();
    expect(s.totalBytes, 0);
    expect(s.usage(), isEmpty);
    s.put(k(8, 0, 0), staleAtMs: 1, bytes: blob(10));
    s.setCap(0);
    expect(s.totalBytes, 0);
    s.put(k(8, 1, 0), staleAtMs: 1, bytes: blob(10));
    expect(s.get(k(8, 1, 0)), isNull, reason: 'off: not stored');
    s.close();
  });

  test('fallback: nearest ancestor within the levels, and children at z+1', () {
    final s = TileCacheStore.inMemory(clock: clock);
    s.put(k(10, 100, 200), staleAtMs: 1, bytes: blob(1, 1)); // 2 up from z12 (400,800)
    s.put(k(9, 50, 100), staleAtMs: 1, bytes: blob(1, 2)); // 3 up
    s.put(k(13, 801, 1600), staleAtMs: 1, bytes: blob(1, 3)); // child dx=1, dy=0
    final fb = s.fallback(k(12, 400, 800), 4);
    expect(fb.dz, 2);
    expect(fb.ancestor!.bytes, blob(1, 1));
    expect(fb.children.keys, [(1, 0)]);
    expect(s.fallback(k(12, 400, 800), 1).ancestor, isNull);
    expect(s.fallback(k(12, 0, 0), 4).isEmpty, isTrue);
    expect(s.pendingAccessCount, 0, reason: 'fallback lookups are not reads');
    s.close();
  });

  test('cost on a full-size cache (100 MB of 20 kB tiles) — timings printed', () {
    final dir = Directory.systemTemp.createTempSync('tilecachebench');
    addTearDown(() => dir.deleteSync(recursive: true));
    final s = TileCacheStore.open('${dir.path}/b.sqlite', clock: clock);
    s.setCap(100 * 1000 * 1000);
    const n = 5000;
    final data = blob(20000, 3);
    final sw = Stopwatch()..start();
    for (var i = 0; i < n; i++) {
      now++;
      s.put(k(16, i % 100, i ~/ 100), staleAtMs: 1, bytes: data);
    }
    final putUs = sw.elapsedMicroseconds / n;
    sw.reset();
    for (var i = 0; i < 1000; i++) {
      s.get(k(16, (i * 7) % 100, (i * 13) % 50));
    }
    final getUs = sw.elapsedMicroseconds / 1000;
    sw.reset();
    final pending = s.pendingAccessCount;
    s.flushAccess();
    final flushMs = sw.elapsedMilliseconds;
    sw.reset();
    final removed = s.trimTo(50 * 1000 * 1000);
    final trimMs = sw.elapsedMilliseconds;
    // ignore: avoid_print
    print('tile cache: put ${putUs.toStringAsFixed(0)} µs/tile, get ${getUs.toStringAsFixed(0)} µs/tile, '
        'flush of $pending reads $flushMs ms, trim of $removed tiles (50 MB) $trimMs ms');
    expect(s.totalBytes, 50 * 1000 * 1000);
    expect(s.debugScanBytes(), s.totalBytes);
    s.close();
  });
}
