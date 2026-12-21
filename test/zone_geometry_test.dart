import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:qth_dashboard/map/activation_zone.dart' show circleRing;
import 'package:qth_dashboard/map/zone_geometry.dart';
import 'package:qth_dashboard/utils/geo_utils.dart';

const _lat0 = 50.0, _lon0 = 20.0;
const _mLat = 1 / 111195.08; // degrees per metre (latitude)
final _mLon = _mLat / math.cos(_lat0 * math.pi / 180);

/// A ring of (x, y) metre offsets from (_lat0, _lon0) → interleaved lat/lon.
Float64List ring(List<(double, double)> xy, {double lat0 = _lat0, double lon0 = _lon0}) {
  final mLon = _mLat / math.cos(lat0 * math.pi / 180);
  return Float64List.fromList([for (final (x, y) in xy) ...[lat0 + y * _mLat, lon0 + x * mLon]]);
}

List<(double, double)> rect(double x0, double y0, double x1, double y1) => [(x0, y0), (x1, y0), (x1, y1), (x0, y1)];

GeoRegion square(double x0, double y0, double x1, double y1, {List<List<(double, double)>> holes = const []}) => [
      [ring(rect(x0, y0, x1, y1)), for (final h in holes) ring(h)],
    ];

GeoRegion circle(double x, double y, double r, {int segments = 72}) {
  final c = circleRing(_lat0 + y * _mLat, _lon0 + x * _mLon, r, segments);
  return [
    [Float64List.fromList([for (final p in c) ...[p.latitude, p.longitude]])],
  ];
}

/// A park-like polygon of [n] points: radius r with smooth bays and capes
/// (± 30 %) plus 2 % jitter, like a simplified OSM boundary.
GeoRegion park(double x, double y, double r, int n, {int seed = 1}) {
  final rnd = math.Random(seed);
  final ph = [for (var k = 0; k < 4; k++) rnd.nextDouble() * 2 * math.pi];
  return [
    [
      ring([
        for (var i = 0; i < n; i++)
          () {
            final a = 2 * math.pi * i / n;
            final rr = r *
                (1 +
                    0.15 * math.sin(3 * a + ph[0]) +
                    0.1 * math.sin(7 * a + ph[1]) +
                    0.05 * math.sin(17 * a + ph[2]) +
                    0.02 * (rnd.nextDouble() - 0.5));
            return (x + rr * math.cos(a), y + rr * math.sin(a));
          }(),
      ]),
    ],
  ];
}

/// The worst case: every vertex at a random radius r ± 30 % (zig-zag star).
GeoRegion spiky(double x, double y, double r, int n, {int seed = 1}) {
  final rnd = math.Random(seed);
  return [
    [
      ring([
        for (var i = 0; i < n; i++)
          () {
            final a = 2 * math.pi * i / n;
            final rr = r * (0.85 + 0.3 * rnd.nextDouble());
            return (x + rr * math.cos(a), y + rr * math.sin(a));
          }(),
      ]),
    ],
  ];
}

void main() {
  group('commonArea', () {
    test('two overlapping squares → the overlap rectangle', () {
      final r = commonArea([square(0, 0, 100, 100), square(50, 50, 150, 150)]);
      expect(r.isEmpty, isFalse);
      expect(r.areaM2, closeTo(2500, 5));
      expect(r.polygons.length, 1);
      expect(r.gapM, isNull);
      final p = r.inside!;
      expect(distanceToRegionM(p.lat, p.lon, square(50, 50, 100, 100)), 0);
    });

    test('disjoint → empty, with the gap between the two', () {
      final r = commonArea([square(0, 0, 100, 100), square(130, 0, 200, 100)]);
      expect(r.isEmpty, isTrue);
      expect(r.areaM2, 0);
      expect(r.gapM, closeTo(30, 0.5));
    });

    test('disjoint bounding boxes → empty without noding, gap still measured', () {
      final r = commonArea([square(0, 0, 100, 100), square(0, 1100, 100, 1200)]);
      expect(r.isEmpty, isTrue);
      expect(r.gapM, closeTo(1000, 2));
    });

    test('contained → the inner zone', () {
      final r = commonArea([square(0, 0, 1000, 1000), square(200, 200, 300, 400)]);
      expect(r.areaM2, closeTo(20000, 20));
    });

    test('touching along an edge or at a corner → no common area', () {
      expect(commonArea([square(0, 0, 100, 100), square(100, 0, 200, 100)]).isEmpty, isTrue);
      expect(commonArea([square(0, 0, 100, 100), square(100, 100, 200, 200)]).isEmpty, isTrue);
      expect(commonArea([square(0, 0, 100, 100), square(100, 0, 200, 100)]).gapM, closeTo(0, 0.01));
    });

    test('identical polygons → the polygon itself', () {
      final r = commonArea([square(0, 0, 100, 100), square(0, 0, 100, 100)]);
      expect(r.areaM2, closeTo(10000, 10));
      expect(r.polygons.single.length, 1);
      final c = commonArea([circle(0, 0, 500), circle(0, 0, 500), circle(0, 0, 500)]);
      expect(c.areaM2, closeTo(regionAreaM2(circle(0, 0, 500)), 50));
    });

    test('collinear partial overlap of edges', () {
      final r = commonArea([square(0, 0, 100, 100), square(30, 0, 160, 50)]);
      expect(r.areaM2, closeTo(70 * 50, 5));
    });

    test('holes: the overlap keeps the hole, a zone inside a hole shares nothing', () {
      final donut = square(0, 0, 300, 300, holes: [rect(100, 100, 200, 200)]);
      expect(regionAreaM2(donut), closeTo(80000, 50));
      final r = commonArea([donut, square(50, 50, 250, 250)]);
      expect(r.areaM2, closeTo(40000 - 10000, 50));
      expect(r.polygons.single.length, 2, reason: 'outer + hole');
      final inHole = commonArea([donut, square(120, 120, 180, 180)]);
      expect(inHole.isEmpty, isTrue);
      expect(inHole.gapM, closeTo(20, 0.5));
      // The point inside is not in the hole.
      final p = r.inside!;
      expect(distanceToRegionM(p.lat, p.lon, donut), 0);
    });

    test('multipart zone: overlap with two parts → two polygons', () {
      final multi = <GeoPolygon>[
        [ring(rect(0, 0, 100, 100))],
        [ring(rect(200, 0, 300, 100))],
      ];
      final r = commonArea([multi, square(50, 25, 250, 75)]);
      expect(r.polygons.length, 2);
      expect(r.areaM2, closeTo(2 * 50 * 50, 10));
    });

    test('overlapping parts of one zone count once', () {
      final multi = <GeoPolygon>[
        [ring(rect(0, 0, 100, 100))],
        [ring(rect(50, 0, 150, 100))],
      ];
      final r = commonArea([multi, square(0, 0, 150, 100)]);
      expect(r.areaM2, closeTo(15000, 15));
    });

    test('ring orientation does not matter', () {
      final cw = <GeoPolygon>[
        [ring(rect(0, 0, 100, 100).reversed.toList())],
      ];
      expect(commonArea([cw, square(50, 0, 150, 100)]).areaM2, closeTo(5000, 5));
    });

    test('circle vs summit polygon with a hole (lens + hole)', () {
      final summit = square(-300, -300, 300, 300, holes: [rect(-50, -50, 50, 50)]);
      final r = commonArea([summit, circle(300, 0, 200)]);
      // Half the circle is inside the square (x ≤ 300); the hole is outside the circle.
      expect(r.areaM2, closeTo(math.pi * 200 * 200 / 2, 400));
    });

    test('two circles: lens area matches the formula', () {
      const rad = 1000.0, d = 1000.0;
      final r = commonArea([circle(0, 0, rad, segments: 720), circle(d, 0, rad, segments: 720)]);
      final lens = 2 * rad * rad * math.acos(d / (2 * rad)) - d / 2 * math.sqrt(4 * rad * rad - d * d);
      expect(r.areaM2 / lens, closeTo(1, 0.005));
    });

    test('three zones: only the area common to all', () {
      final r = commonArea([square(0, 0, 100, 100), square(50, 0, 150, 100), square(0, 50, 150, 150)]);
      expect(r.areaM2, closeTo(2500, 5));
      expect(commonArea([square(0, 0, 100, 100), square(50, 0, 150, 100), square(200, 0, 300, 100)]).isEmpty,
          isTrue);
    });

    test('tiny sliver overlap is dropped (under 1 m²)', () {
      final r = commonArea([square(0, 0, 100, 100), square(99.995, 0, 200, 100)]);
      expect(r.isEmpty, isTrue);
    });

    test('a narrow but real overlap is kept', () {
      final r = commonArea([square(0, 0, 100, 100), square(99, 0, 200, 100)]);
      expect(r.areaM2, closeTo(100, 1));
    });

    test('non-convex result: the inside point is inside', () {
      // U shape ∩ a wide box → two legs; and an L ∩ box whose centroid is outside.
      final l = <GeoPolygon>[
        [ring([(0, 0), (300, 0), (300, 50), (50, 50), (50, 300), (0, 300)])],
      ];
      final r = commonArea([l, square(0, 0, 300, 300)]);
      expect(r.areaM2, closeTo(300 * 50 + 50 * 250, 20));
      final p = r.inside!;
      expect(distanceToRegionM(p.lat, p.lon, l), 0);
    });

    test('antimeridian: zones across ±180° intersect', () {
      GeoRegion box(double w, double e) => [
            [Float64List.fromList([-17, w, -17, e, -16.99, e, -16.99, w])],
          ];
      // 179.995 … -179.995 (crossing) vs 179.999 … -179.99.
      final r = commonArea([box(179.995, -179.995), box(179.999, -179.99)]);
      expect(r.isEmpty, isFalse);
      final widthM = 0.006 * 111320 * math.cos(17 * math.pi / 180);
      expect(r.areaM2, closeTo(widthM * 0.01 * 111195, widthM * 0.01 * 111195 * 0.02));
      for (final ring in r.polygons.single) {
        for (var i = 1; i < ring.length; i += 2) {
          expect(ring[i].abs(), lessThanOrEqualTo(180));
        }
      }
    });

    test('empty input / an empty zone → empty', () {
      expect(commonArea([]).isEmpty, isTrue);
      expect(commonArea([square(0, 0, 1, 1), []]).isEmpty, isTrue);
    });

    test('one zone: itself (overlapping parts merged)', () {
      expect(commonArea([square(0, 0, 100, 100)]).areaM2, closeTo(10000, 10));
    });
  });

  group('distances and area', () {
    test('distanceToRegionM: 0 inside, metres outside', () {
      final sq = square(0, 0, 100, 100);
      expect(distanceToRegionM(_lat0 + 50 * _mLat, _lon0 + 50 * _mLon, sq), 0);
      expect(distanceToRegionM(_lat0 + 50 * _mLat, _lon0 + 250 * _mLon, sq), closeTo(150, 0.5));
      final donut = square(0, 0, 300, 300, holes: [rect(100, 100, 200, 200)]);
      expect(distanceToRegionM(_lat0 + 150 * _mLat, _lon0 + 150 * _mLon, donut), closeTo(50, 0.5));
    });

    test('regionAreaM2 of a circle ≈ πr²', () {
      expect(regionAreaM2(circle(0, 0, 1000, segments: 720)) / (math.pi * 1e6), closeTo(1, 0.002));
    });

    test('inside point and bounds of the result', () {
      final r = commonArea([square(0, 0, 100, 100), square(50, 50, 150, 150)]);
      final b = r.bounds!;
      expect(haversineKm(b.south, b.west, b.north, b.west) * 1000, closeTo(50, 0.5));
      expect(r.inside!.lat, inInclusiveRange(b.south, b.north));
    });
  });

  group('performance', () {
    test('3000-point park with circles / summit / another park', () {
      final big = park(0, 0, 3000, 3000);
      final big2 = park(1500, 500, 3000, 3000, seed: 7);
      final summit = park(800, 200, 600, 400, seed: 3);
      final c1 = circle(500, 0, 1000), c2 = circle(900, 300, 1000);
      // Generous bounds: the suite runs test files in parallel on a busy PC.
      void time(String label, List<GeoRegion> zones, {double maxMs = 250}) {
        commonArea(zones); // warm-up (JIT)
        final sw = Stopwatch()..start();
        const runs = 5;
        late CommonArea r;
        for (var i = 0; i < runs; i++) {
          r = commonArea(zones);
        }
        final ms = sw.elapsedMicroseconds / runs / 1000;
        // ignore: avoid_print
        print('commonArea $label: ${ms.toStringAsFixed(2)} ms, area ${r.areaM2.round()} m²');
        expect(r.isEmpty, isFalse);
        expect(ms, lessThan(maxMs));
      }

      time('park3000 + circle', [big, c1]);
      time('park3000 + circle + circle', [big, c1, c2]);
      time('park3000 + summit + 2 circles', [big, summit, c1, c2]);
      time('park3000 + park3000', [big, big2]);
      time('park3000 + park3000 + summit + circle', [big, big2, summit, c1]);
      time('spiky3000 + spiky3000 (worst case)', [spiky(0, 0, 3000, 3000), spiky(1500, 500, 3000, 3000, seed: 7)],
          maxMs: 3000);
    });
  });
}
