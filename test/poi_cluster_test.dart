import 'dart:math';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:qth_dashboard/refdata/poi_cluster.dart';
import 'package:qth_dashboard/refdata/ref_table.dart';

RefTable _table(List<(double, double)> pts) => RefTable.fromColumns(
      [for (var i = 0; i < pts.length; i++) 'R$i\tn$i\t${pts[i].$1}\t${pts[i].$2}\t0\t0\t0\t'],
      Float64List.fromList([for (final p in pts) p.$1]),
      Float64List.fromList([for (final p in pts) p.$2]),
    );

bool _inBox((double, double) p, double s, double w, double n, double e) {
  if (p.$1 < s || p.$1 > n) return false;
  var span = e - w;
  if (span < 0) span += 360;
  if (span >= 360) return true;
  final ww = ((w + 180) % 360 + 360) % 360 - 180;
  return ((p.$2 - ww) % 360 + 360) % 360 <= span;
}

List<int> _brute(List<(double, double)> pts, double s, double w, double n, double e) =>
    [for (var i = 0; i < pts.length; i++) if (_inBox(pts[i], s, w, n, e)) i];

int _sum(List<PointCluster> cs) => cs.fold(0, (a, c) => a + c.count);

void main() {
  final rnd = Random(7);
  // Dense European cluster, sparse world, dateline points and exact duplicates.
  final pts = <(double, double)>[
    for (var i = 0; i < 6000; i++) (45 + rnd.nextDouble() * 10, 5 + rnd.nextDouble() * 20),
    for (var i = 0; i < 800; i++) (-89 + rnd.nextDouble() * 178, -180 + rnd.nextDouble() * 360),
    (-17.0, 179.8), (-17.1, -179.9), (65.0, 179.5), (65.1, -179.6), (0, 180), (0, -180),
    (50.0, 20.0), (50.0, 20.0), (50.0, 20.0),
  ];
  final lats = Float64List.fromList([for (final p in pts) p.$1]);
  final lons = Float64List.fromList([for (final p in pts) p.$2]);
  final table = _table(pts);
  final ix = ClusterIndex(lats, lons);

  group('RefTable.indicesInBounds', () {
    test('matches brute force on random boxes', () {
      for (var q = 0; q < 200; q++) {
        final s = -90 + rnd.nextDouble() * 170, n = s + rnd.nextDouble() * 30;
        final w = -180 + rnd.nextDouble() * 360, e = w + rnd.nextDouble() * 60;
        final east = e > 180 ? e - 360 : e; // sometimes crosses the antimeridian
        final got = table.indicesInBounds(s, w, n, east, limit: 1 << 30)..sort();
        expect(got, _brute(pts, s, w, n, east), reason: 'box $s,$w,$n,$east');
      }
    });

    test('antimeridian box and unwrapped longitudes', () {
      final got = table.indicesInBounds(-20, 170, 70, -170)..sort();
      expect(got, _brute(pts, -20, 170, 70, -170));
      expect(got, containsAll([6800, 6801, 6802, 6803]));
      // Same box expressed with unwrapped longitudes.
      expect((table.indicesInBounds(-20, 170, 70, 190)..sort()), got);
      // Full-world span.
      expect(table.indicesInBounds(-90, -400, 90, 400, limit: 1 << 30).length, pts.length);
    });

    test('limit stops early', () {
      expect(table.indicesInBounds(40, 0, 60, 30, limit: 10).length, 10);
      expect(_table(const []).indicesInBounds(-90, -180, 90, 180), isEmpty);
    });
  });

  group('ClusterIndex', () {
    test('empty input', () {
      final e = ClusterIndex(Float64List(0), Float64List(0));
      expect(e.isEmpty, isTrue);
      expect(e.query(south: -90, west: -180, north: 90, east: 180, zoom: 3), isEmpty);
    });

    test('world view: counts sum to all points, bounded size', () {
      for (final z in [0.0, 1.0, 2.5, 4.0]) {
        final cs = ix.query(south: -90, west: -180, north: 90, east: 180, zoom: z);
        expect(_sum(cs), pts.length, reason: 'zoom $z');
        final cells = 1 << ClusterIndex.levelFor(z);
        expect(cs.length, lessThanOrEqualTo(cells * cells));
      }
    });

    test('partial view: counts cover the box, no more than one cell beyond', () {
      for (var q = 0; q < 150; q++) {
        final z = 2 + rnd.nextDouble() * 14;
        final s = 40 + rnd.nextDouble() * 15, n = s + 5 / pow(2, z / 2);
        final w = rnd.nextDouble() * 30, e = w + 8 / pow(2, z / 2);
        final cs = ix.query(south: s, west: w, north: n, east: e, zoom: z);
        final inside = _brute(pts, s, w, n, e).length;
        // Slack: one level cell in degrees (generous at these latitudes).
        final cellDeg = 360 / (1 << ClusterIndex.levelFor(z)) * 1.6;
        final outer = _brute(pts, s - cellDeg, w - cellDeg, n + cellDeg, e + cellDeg).length;
        final sum = _sum(cs);
        expect(sum, greaterThanOrEqualTo(inside));
        expect(sum, lessThanOrEqualTo(outer));
      }
    });

    test('exactly one cluster per non-empty overlapping cell (vs brute force)', () {
      const maxLat = ClusterIndex.maxLat;
      int cell(double v, int size) => (v * size).floor().clamp(0, size - 1);
      double mx(double lon) => (((lon + 180) % 360 + 360) % 360) / 360;
      double my(double lat) {
        final s = sin(lat.clamp(-maxLat, maxLat) * pi / 180);
        return 0.5 - log((1 + s) / (1 - s)) / (4 * pi);
      }
      for (var q = 0; q < 120; q++) {
        final z = rnd.nextDouble() * 18;
        final s = -60 + rnd.nextDouble() * 110, n = s + 0.01 + rnd.nextDouble() * 40 / pow(2, z / 3);
        final w = -180 + rnd.nextDouble() * 360, e = w + 0.01 + rnd.nextDouble() * 60 / pow(2, z / 3);
        final size = 1 << ClusterIndex.levelFor(z);
        final x0 = cell(mx(w), size), x1 = cell(mx(e), size); // e may exceed 180 → wraps
        final y0 = cell(my(n), size), y1 = cell(my(s), size);
        bool inX(int x) => x0 <= x1 ? (x >= x0 && x <= x1) : (x >= x0 || x <= x1);
        final expected = <int, int>{};
        for (var i = 0; i < pts.length; i++) {
          final cx = cell(mx(pts[i].$2), size), cy = cell(my(pts[i].$1), size);
          if (inX(cx) && cy >= y0 && cy <= y1) expected.update(cy * size + cx, (v) => v + 1, ifAbsent: () => 1);
        }
        final got = <int, int>{};
        for (final c in ix.query(south: s, west: w, north: n, east: e, zoom: z)) {
          final p = pts[c.index];
          final k = cell(my(p.$1), size) * size + cell(mx(p.$2), size);
          expect(got.containsKey(k), isFalse, reason: 'two clusters in one cell');
          got[k] = c.count;
        }
        expect(got, expected, reason: 'zoom $z box $s,$w,$n,$e');
      }
    });

    test('high zoom returns single points with the right index', () {
      final i = 123;
      final (la, lo) = pts[i];
      final cs = ix.query(south: la - 0.0005, west: lo - 0.0005, north: la + 0.0005, east: lo + 0.0005, zoom: 18);
      final hit = cs.where((c) => c.index == i).toList();
      expect(hit, hasLength(1));
      expect(hit.single.count, 1);
      expect(hit.single.lat, la);
      expect(hit.single.lon, lo);
    });

    test('identical points stay one cluster at max zoom', () {
      final cs = ix.query(south: 49.9999, west: 19.9999, north: 50.0001, east: 20.0001, zoom: 22);
      final dup = cs.where((c) => c.lat == 50.0 && c.lon == 20.0).single;
      expect(dup.count, 3);
      expect([6806, 6807, 6808], contains(dup.index));
    });

    test('antimeridian view: both sides, bounded by brute force, unwrapped form identical', () {
      final cs = ix.query(south: -30, west: 175, north: 70, east: -175, zoom: 9);
      final idx = cs.where((c) => c.isSingle).map((c) => c.index).toSet();
      expect(idx, containsAll([6800, 6801, 6802, 6803]));
      // (0,180) and (0,-180) are the same Mercator cell → one cluster of 2.
      expect(cs.where((c) => c.count == 2 && c.lat == 0).length, 1);
      expect(_sum(cs), greaterThanOrEqualTo(_brute(pts, -30, 175, 70, -175).length));
      expect(_sum(cs), lessThanOrEqualTo(_brute(pts, -31, 174, 71, -174).length));
      // Unwrapped form gives the identical result.
      final u = ix.query(south: -30, west: 175, north: 70, east: 185, zoom: 9);
      expect(u.map((c) => c.index).toList(), cs.map((c) => c.index).toList());
    });

    test('latitudes beyond Mercator limit are clamped, not dropped', () {
      final polar = ClusterIndex(Float64List.fromList([89.9, -89.9, 0]), Float64List.fromList([0, 0, 0]));
      expect(_sum(polar.query(south: -90, west: -180, north: 90, east: 180, zoom: 5)), 3);
    });

    test('deterministic, disjoint and complete at every zoom', () {
      final again = ClusterIndex(lats, lons);
      for (final z in [1.0, 6.0, 11.0, 17.0]) {
        final a = ix.query(south: 30, west: -10, north: 60, east: 40, zoom: z);
        final b = again.query(south: 30, west: -10, north: 60, east: 40, zoom: z);
        expect(a.map((c) => '${c.index}/${c.count}/${c.lat}/${c.lon}').toList(),
            b.map((c) => '${c.index}/${c.count}/${c.lat}/${c.lon}').toList());
      }
      // Every zoom: clusters are disjoint and cover all points for the world.
      for (var z = 0; z <= 22; z++) {
        final cs = ix.query(south: -90, west: -180, north: 90, east: 180, zoom: z.toDouble());
        expect(_sum(cs), pts.length, reason: 'zoom $z');
        expect(cs.map((c) => c.index).toSet().length, cs.length);
      }
    });
  });

  group('shared coordinates and derived subsets', () {
    String sig(List<PointCluster> cs) => cs.map((c) => '${c.index}/${c.count}/${c.lat}/${c.lon}').join(',');

    test('withoutCoords + withCoords answers like the original and shares the arrays', () {
      final copyLats = Float64List.fromList(lats), copyLons = Float64List.fromList(lons);
      final moved = ix.withoutCoords().withCoords(copyLats, copyLons);
      for (final z in [2.0, 9.0, 16.0]) {
        expect(sig(moved.query(south: 40, west: 0, north: 60, east: 30, zoom: z)),
            sig(ix.query(south: 40, west: 0, north: 60, east: 30, zoom: z)));
      }
      // Singles read the attached arrays (no private copy).
      final (la, lo) = pts[0];
      copyLats[0] = la + 0.5; // the index still files it under its old cell
      final one = moved
          .query(south: la - 1e-4, west: lo - 1e-4, north: la + 1e-4, east: lo + 1e-4, zoom: 22)
          .where((c) => c.index == 0);
      expect(one.single.lat, la + 0.5);
    });

    test('subset gives exactly the clusters of a fresh index over the kept points', () {
      final r = Random(3);
      for (final dropShare in [0.0, 0.01, 0.5, 0.99]) {
        final keep = <int>[for (var i = 0; i < pts.length; i++) if (r.nextDouble() >= dropShare) i];
        final kl = Float64List.fromList([for (final i in keep) lats[i]]);
        final ko = Float64List.fromList([for (final i in keep) lons[i]]);
        final derived = ix.subset(Int32List.fromList(keep), kl, ko);
        final fresh = ClusterIndex(kl, ko);
        expect(derived.length, fresh.length);
        for (final z in [1.0, 5.0, 9.0, 14.0, 20.0]) {
          for (final (s, w, n, e) in [(-90.0, -180.0, 90.0, 180.0), (45.0, 5.0, 55.0, 25.0), (-30.0, 170.0, 70.0, -170.0)]) {
            expect(sig(derived.query(south: s, west: w, north: n, east: e, zoom: z)),
                sig(fresh.query(south: s, west: w, north: n, east: e, zoom: z)),
                reason: 'drop $dropShare zoom $z box ($s,$w,$n,$e)');
          }
        }
      }
    });

    test('subset of nothing is empty', () {
      final e = ix.subset(Int32List(0), Float64List(0), Float64List(0));
      expect(e.isEmpty, isTrue);
      expect(e.query(south: -90, west: -180, north: 90, east: 180, zoom: 3), isEmpty);
    });
  });
}
