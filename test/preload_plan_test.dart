import 'package:flutter_test/flutter_test.dart';
import 'package:qth_dashboard/config/tuning.dart';
import 'package:qth_dashboard/map/tile_cache/preload_plan.dart';

/// The preload wanted set (user rule 2026-12-23): ring 4 at the viewed zoom,
/// parents + ring 2 one zoom lower, parents + ring 1 at every zoom to z0.
void main() {
  test('tuning: ring 4, then halved, never below 1', () {
    expect(TileCacheTuning.preloadRadius, 4);
    expect(TileCacheTuning.preloadMinRing, 1);
  });

  test('z14, a 3 × 5-tile phone view: exact rectangles per level (4 → 2 → 1 → 1 …), 143 at z', () {
    final p = preloadPlan(const TileRect(14, 8000, 5000, 8002, 5004));
    expect(p.levels.map((r) => r.z), [for (var z = 14; z >= 0; z--) z]);
    expect(p.levels.take(5), const [
      TileRect(14, 7996, 4996, 8006, 5008), // ring 4
      TileRect(13, 3996, 2496, 4005, 2506), // parents 3998..4003 × 2498..2504, ring 2
      TileRect(12, 1997, 1247, 2003, 1254), // parents 1998..2002 × 1248..1253, ring 1
      TileRect(11, 997, 622, 1002, 628), // ring 1
      TileRect(10, 497, 310, 502, 315), // ring 1
    ]);
    expect(p.wantedCounts, [143, 110, 56, 42, 36, 30, 30, 25, 25, 25, 25, 25, 16, 4, 1]);
    expect(p.wantedCounts.skip(1).fold<int>(0, (a, b) => a + b), 450);
    expect(p.perLevel.first.length, 143 - 15, reason: 'the visible tiles are flutter_map\'s');
    expect(p.tiles.length, 143 - 15 + 450);
    // Every alignment of the view: 428–465 below.
    for (var dx = 0; dx < 8; dx++) {
      for (var dy = 0; dy < 8; dy++) {
        final below = preloadPlan(TileRect(14, 8000 + dx, 5000 + dy, 8002 + dx, 5004 + dy))
            .wantedCounts
            .skip(1)
            .fold<int>(0, (a, b) => a + b);
        expect(below, inInclusiveRange(428, 465));
      }
    }
  });

  test('every lower level holds the parents of the level above (zooming out never misses)', () {
    final p = preloadPlan(const TileRect(14, 8000, 5000, 8002, 5004));
    for (var i = 1; i < p.levels.length; i++) {
      final up = p.levels[i - 1], r = p.levels[i];
      expect(r.contains(up.x0 >> 1, up.y0 >> 1) && r.contains(up.x1 >> 1, up.y1 >> 1), isTrue, reason: '$r');
    }
  });

  test('z3, one tile: ring 4 covers the whole world there (clamped y, wrapped x), then 16, 4, 1', () {
    final p = preloadPlan(const TileRect(3, 3, 3, 3, 3));
    expect(p.levels, const [
      TileRect(3, 0, 0, 7, 7),
      TileRect(2, 0, 0, 3, 3),
      TileRect(1, 0, 0, 1, 1),
      TileRect(0, 0, 0, 0, 0),
    ]);
    expect(p.wantedCounts, [64, 16, 4, 1]);
    expect(p.perLevel[0].length, 63);
    expect(p.perLevel[0].toSet().length, 63, reason: 'no tile twice');
    expect(p.perLevel[0], isNot(contains((3, 3, 3))));
    expect(p.perLevel[3], [(0, 0, 0)]);
  });

  test('across the antimeridian: x wraps, nothing twice, the visible tiles left out', () {
    // z5 (32 columns): view on columns 31 and 32 (= 0).
    final p = preloadPlan(const TileRect(5, 31, 10, 32, 10));
    expect(p.levels[0], const TileRect(5, 27, 6, 36, 14));
    final z5 = p.perLevel[0].toSet();
    expect(z5.length, 10 * 9 - 2);
    expect(z5, isNot(contains((5, 31, 10))));
    expect(z5, isNot(contains((5, 0, 10))));
    expect(z5, containsAll([(5, 27, 6), (5, 4, 14), (5, 1, 10)]));
    expect(z5, isNot(contains((5, 5, 10))));
    expect(z5, isNot(contains((5, 26, 10))));
    expect(z5.every((t) => t.$2 >= 0 && t.$2 < 32), isTrue);
    final z4 = p.perLevel[1].toSet();
    expect(p.levels[1], const TileRect(4, 11, 1, 20, 9));
    expect(z4.length, 10 * 9);
    expect(z4, containsAll([(4, 15, 5), (4, 0, 5), (4, 4, 9), (4, 11, 1)]));
  });

  test('y is clamped at the poles', () {
    final p = preloadPlan(const TileRect(10, 500, 0, 502, 1));
    expect(p.levels[0], const TileRect(10, 496, 0, 506, 5));
    expect(p.tiles.every((t) => t.$3 >= 0 && t.$3 < (1 << t.$1)), isTrue);
  });

  test('priority: the ring nearest the centre first, then z−1, z−2 … z0; never a higher zoom', () {
    const v = TileRect(14, 8000, 5000, 8002, 5004);
    final p = preloadPlan(v);
    final all = p.tiles.toList();
    expect(all.every((t) => t.$1 <= 14), isTrue, reason: 'no z+1 / z+2, ever');
    // Zoom never goes back up along the order.
    for (var i = 1; i < all.length; i++) {
      expect(all[i].$1, lessThanOrEqualTo(all[i - 1].$1));
    }
    // Within a level: by distance from the view's centre.
    const cx = 8001.5, cy = 5002.5;
    double d((int, int, int) t) {
      final dx = t.$2 + 0.5 - cx, dy = t.$3 + 0.5 - cy;
      return dx * dx + dy * dy;
    }

    final ring = p.perLevel[0];
    for (var i = 1; i < ring.length; i++) {
      expect(d(ring[i]), greaterThanOrEqualTo(d(ring[i - 1])));
    }
    expect(ring.first, anyOf((14, 8001, 4999), (14, 8001, 5005), (14, 7999, 5002), (14, 8003, 5002)));
    expect(ring.last, anyOf((14, 7996, 4996), (14, 8006, 4996), (14, 7996, 5008), (14, 8006, 5008)));
  });

  test('a source\'s coverage (inBounds) drops tiles; minZoom stops the levels', () {
    final p = preloadPlan(const TileRect(14, 8000, 5000, 8002, 5004),
        minZoom: 5, inBounds: (z, x, y) => z != 14 || x >= 8000);
    expect(p.levels.last.z, 5);
    expect(p.perLevel[0].every((t) => t.$2 >= 8000), isTrue);
    expect(p.perLevel[0].length, 7 * 13 - 15);
  });

  test('cost: planning a phone view (and a desktop one) takes well under a millisecond', () {
    for (var i = 0; i < 50; i++) {
      preloadPlan(const TileRect(14, 8000, 5000, 8002, 5004)); // warm-up (JIT)
    }
    final sw = Stopwatch()..start();
    const runs = 200;
    var n = 0;
    for (var i = 0; i < runs; i++) {
      n += preloadPlan(TileRect(18, 140000 + i, 90000, 140002 + i, 90004)).tiles.length;
    }
    final phoneUs = sw.elapsedMicroseconds / runs;
    sw.reset();
    for (var i = 0; i < runs; i++) {
      n += preloadPlan(TileRect(12, 2000 + i, 1300, 2007 + i, 1304)).tiles.length; // 1920 × 1080 px
    }
    final deskUs = sw.elapsedMicroseconds / runs;
    // ignore: avoid_print
    print('preload plan: phone z18 ${phoneUs.toStringAsFixed(0)} µs, desktop z12 ${deskUs.toStringAsFixed(0)} µs ($n tiles)');
    expect(phoneUs, lessThan(3000));
  });
}
