// Audit batch A, item 3: RefTable.nearestK (tight box bound, latitude
// pre-filter, skipRows) returns exactly what a brute-force search returns —
// the k smallest (haversine, row) pairs — everywhere: dense clusters, sparse
// oceans, near the poles, across the ±180° meridian, with duplicate
// coordinates (ties) and with rows to skip.
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:qth_dashboard/refdata/ref_table.dart';
import 'package:qth_dashboard/utils/geo_utils.dart';

RefTable _table(List<(double, double)> pts) => RefTable.fromColumns(
      [for (var i = 0; i < pts.length; i++) 'R$i\tn\t${pts[i].$1}\t${pts[i].$2}'],
      Float64List.fromList([for (final p in pts) p.$1]),
      Float64List.fromList([for (final p in pts) p.$2]),
    );

/// Brute force: every row's haversine, sorted by (distance, row).
List<RefHit> _brute(List<(double, double)> pts, double lat, double lon, int k, {Set<int> skip = const {}}) {
  final all = <RefHit>[
    for (var i = 0; i < pts.length; i++)
      if (!skip.contains(i)) (index: i, distKm: haversineKm(lat, lon, pts[i].$1, pts[i].$2)),
  ]..sort((a, b) {
      final c = a.distKm.compareTo(b.distKm);
      return c != 0 ? c : a.index.compareTo(b.index);
    });
  return all.take(k).toList();
}

void main() {
  final rnd = Random(20261223);
  double lat(double from, double to) => from + rnd.nextDouble() * (to - from);

  final pts = <(double, double)>[
    // Dense cluster (Central Europe) with duplicates → ties.
    for (var i = 0; i < 3000; i++) (lat(49, 53), lat(5, 10)),
    for (var i = 0; i < 200; i++) (51.0, 7.0),
    for (var i = 0; i < 50; i++) (51.5, 7.25),
    // Polar caps, including the poles themselves and lat bin edges.
    for (var i = 0; i < 300; i++) (lat(80, 90), lat(-180, 180)),
    for (var i = 0; i < 300; i++) (lat(-90, -80), lat(-180, 180)),
    (90.0, 0.0), (90.0, 123.0), (-90.0, -45.0), (89.0, 179.999), (-89.0, -180.0),
    // Around the antimeridian.
    for (var i = 0; i < 400; i++) (lat(-30, 70), 179 + rnd.nextDouble() * 2 - (rnd.nextBool() ? 0 : 360)),
    (-17.0, 180.0), (-17.0, -180.0), (65.0, 179.99999), (65.0, -179.99999),
    // A sparse world.
    for (var i = 0; i < 500; i++) (lat(-80, 80), lat(-180, 180)),
  ];
  final t = _table(pts);

  List<(double, double)> queries() => [
        for (var i = 0; i < 150; i++) (lat(-90, 90), lat(-180, 180)),
        for (var i = 0; i < 80; i++) (lat(49, 53), lat(5, 10)),
        for (var i = 0; i < 60; i++) (lat(84, 90), lat(-180, 180)),
        for (var i = 0; i < 60; i++) (lat(-90, -84), lat(-180, 180)),
        for (var i = 0; i < 80; i++) (lat(-60, 75), 179.5 + rnd.nextDouble() - (rnd.nextBool() ? 0 : 360)),
        (51.0, 7.0), (51.0, 7.0000001), (90.0, 0.0), (-90.0, 0.0), (0.0, 180.0), (0.0, -180.0),
        (89.999, 179.999), (-89.5, 0.5), (51.0, 367.0), (51.0, -353.0),
      ];

  test('equals brute force (indices AND distances), k = 1 … 400', () {
    for (final (qa, qo) in queries()) {
      for (final k in const [1, 2, 5, 37, 400]) {
        expect(t.nearestK(qa, qo, k), _brute(pts, qa, qo, k), reason: 'k=$k at ($qa, $qo)');
      }
    }
  });

  test('ties (200 rows on one spot) come back ordered by row, like brute force', () {
    final got = t.nearestK(51.0, 7.0, 150);
    expect(got, _brute(pts, 51.0, 7.0, 150));
    expect(got.every((h) => h.distKm == 0), isTrue);
    expect(got.first.index, 3000);
  });

  test('skipRows: never returned, still exactly k of the others', () {
    // Skip every third row plus the whole duplicate block.
    final skip = <int>{for (var i = 0; i < pts.length; i += 3) i, for (var i = 3000; i < 3200; i++) i};
    final rows = Int32List.fromList(skip.toList()..sort());
    for (final (qa, qo) in queries().take(200)) {
      for (final k in const [1, 5, 60]) {
        expect(t.nearestK(qa, qo, k, skipRows: rows), _brute(pts, qa, qo, k, skip: skip),
            reason: 'k=$k at ($qa, $qo)');
      }
    }
    // Fewer than k left: all of them.
    final tiny = _table(const [(1.0, 1.0), (2.0, 2.0), (3.0, 3.0)]);
    expect(tiny.nearestK(0, 0, 3, skipRows: Int32List.fromList([1])).map((h) => h.index), [0, 2]);
    expect(tiny.nearestK(0, 0, 3, skipRows: Int32List.fromList([0, 1, 2])), isEmpty);
  });

  test('a table of only far-away rows (brute-force fallback) is exact', () {
    final far = _table(const [(-80.0, 170.0), (75.0, -100.0), (0.0, 0.0)]);
    expect(far.nearestK(10, 100, 2), _brute(const [(-80.0, 170.0), (75.0, -100.0), (0.0, 0.0)], 10, 100, 2));
  });
}
