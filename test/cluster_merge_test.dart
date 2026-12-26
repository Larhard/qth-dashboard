import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:qth_dashboard/map/map_projection.dart';
import 'package:qth_dashboard/map/poi_layer.dart';
import 'package:qth_dashboard/refdata/poi_cluster.dart';

/// Overlapping cluster bubbles are merged (user report 2026-12-26: "a dot
/// gets several numeric values at once", playgrounds near Cheboksary).
void main() {
  double r(int c) => PoiScene.radiusPx(c);

  test('real index query: no two drawn bubbles overlap (one of them numbered), counts kept', () {
    final rnd = math.Random(3);
    // Dense town-like blobs (playgrounds) around a few centres.
    final lats = <double>[], lons = <double>[];
    for (var c = 0; c < 12; c++) {
      final la = 56.1 + rnd.nextDouble() * 0.1, lo = 47.2 + rnd.nextDouble() * 0.3;
      for (var i = 0; i < 40 + rnd.nextInt(200); i++) {
        lats.add(la + (rnd.nextDouble() - 0.5) * 0.02);
        lons.add(lo + (rnd.nextDouble() - 0.5) * 0.03);
      }
    }
    final ix = ClusterIndex(_f(lats), _f(lons));
    for (final zoom in [9.0, 10.0, 11.0, 12.0, 13.0, 14.5]) {
      final raw = ix.query(south: 55.9, west: 47.0, north: 56.4, east: 47.7, zoom: zoom, cellPx: 36);
      final worldPx = 256 * math.pow(2, zoom).toDouble();
      final out = mergeOverlapping(raw, worldPx: worldPx, radiusPx: r);
      expect(out.fold<int>(0, (s, c) => s + c.count), raw.fold<int>(0, (s, c) => s + c.count), reason: 'z$zoom');
      for (var a = 0; a < out.length; a++) {
        for (var b = a + 1; b < out.length; b++) {
          final ca = out[a], cb = out[b];
          if (ca.count == 1 && cb.count == 1) continue;
          final dx = (unitX(ca.lon) - unitX(cb.lon)) * worldPx, dy = (unitY(ca.lat) - unitY(cb.lat)) * worldPx;
          final d = math.sqrt(dx * dx + dy * dy);
          // Drawn sizes are those of the merged counts; none overlap.
          expect(d, greaterThanOrEqualTo(r(ca.count) + r(cb.count) + 1 - 1e-9), reason: 'z$zoom: $ca vs $cb');
        }
      }
      for (var k = 1; k < out.length; k++) {
        expect(out[k].count, greaterThanOrEqualTo(out[k - 1].count), reason: 'biggest drawn last');
      }
    }
  });

  test('two touching bubbles become one (weighted position); far ones and two dots stay', () {
    const w = 256.0 * 1024; // zoom 10
    final px = 1 / w * 360; // one screen px in degrees of longitude
    final a = PointCluster(0, 0, 47, 1), b = PointCluster(0, 8 * px, 12, 2);
    final m = mergeOverlapping([a, b], worldPx: w, radiusPx: r);
    expect(m, hasLength(1));
    expect(m.single.count, 59);
    expect(m.single.index, 1, reason: 'the bigger one represents it');
    expect(m.single.lon, closeTo(8 * px * 12 / 59, 1e-12));
    expect(PoiScene.radiusPx(m.single.count), PoiScene.radiusPx(59), reason: 'sized by its total, like any 59');
    final far = PointCluster(0, 200 * px, 3, 3);
    expect(mergeOverlapping([a, far], worldPx: w, radiusPx: r), hasLength(2));
    final d1 = PointCluster(0, 0, 1, 4), d2 = PointCluster(0, 2 * px, 1, 5);
    expect(mergeOverlapping([d1, d2], worldPx: w, radiusPx: r), hasLength(2), reason: 'dots are never merged');
    expect(mergeOverlapping([a, d1], worldPx: w, radiusPx: r).single.count, 48, reason: 'a dot under a bubble joins it');
    final same = [a, far];
    expect(identical(mergeOverlapping(same, worldPx: w, radiusPx: r), same), isTrue, reason: 'nothing to merge: as is');
  });
}

Float64List _f(List<double> v) => Float64List.fromList(v);
