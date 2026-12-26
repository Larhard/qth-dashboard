import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/painting.dart' show Offset, PaintingStyle;
import 'package:flutter_test/flutter_test.dart';
import 'package:qth_dashboard/widgets/compass_painters.dart' show MarkerShape, markerExtent;
import 'package:qth_dashboard/config/tuning.dart';
import 'package:qth_dashboard/map/map_projection.dart';
import 'package:qth_dashboard/map/nav_layers.dart';
import 'package:qth_dashboard/map/poi_layer.dart';
import 'package:qth_dashboard/map/poi_source.dart';
import 'package:qth_dashboard/models/city.dart';
import 'package:qth_dashboard/models/poi_category.dart';
import 'package:qth_dashboard/models/waypoint.dart';
import 'package:qth_dashboard/refdata/poi_cluster.dart';
import 'package:qth_dashboard/refdata/ref_table.dart';
import 'package:qth_dashboard/theme/palette.dart';

RefTable _table(List<(String, double, double)> rows) => RefTable.fromColumns(
      [for (final r in rows) '${r.$1}\tName ${r.$1}\t${r.$2}\t${r.$3}\t1000\t4'],
      Float64List.fromList([for (final r in rows) r.$2]),
      Float64List.fromList([for (final r in rows) r.$3]),
    );

/// Viewport of [spanDeg] longitude around (lat, lon) at an integer [zoom].
MapViewport _view(double lat, double lon, double spanDeg, int zoom) {
  final ww = 256.0 * (1 << zoom);
  final cx = unitX(lon), cy = unitY(lat), half = spanDeg / 720;
  return MapViewport(cx - half, cy - half, cx + half, cy + half, ww);
}

void main() {
  // Two summits 50 m apart near Zakopane, one far away in the Alps.
  final sota = RefPoiSource(
      PoiCategory.sota,
      _table([
        ('SP/TA-001', 49.2320, 19.9817),
        ('SP/TA-002', 49.2324, 19.9821),
        ('HB/VS-001', 45.9369, 7.8668),
      ]));
  final ports = CityPoiSource(PoiCategory.port, const [
    City(name: 'Gdynia', country: 'PL', lat: 54.53, lon: 18.55),
    City(name: 'Suva', country: 'FJ', lat: -18.14, lon: 178.42),
  ]);

  Future<List<(PoiSource, ClusterIndex)>> data() async => [
        (sota, await clusterIndexFor(sota, background: false)),
        (ports, await clusterIndexFor(ports, background: false)),
      ];

  group('PoiSource', () {
    test('ref and city sources expose coordinates, labels and hits', () {
      expect(sota.length, 3);
      expect(sota.label(0), 'SP/TA-001');
      final h = sota.hit(2, 46.0, 7.9);
      expect(h.category, PoiCategory.sota);
      expect(h.ref!.ref, 'HB/VS-001');
      expect(h.distKm, closeTo(8.3, 1.0));
      expect(ports.lats, Float64List.fromList([54.53, -18.14]));
      expect(ports.label(1), 'Suva');
      expect(ports.hit(0, 54.53, 18.55).city!.name, 'Gdynia');
    });

    test('sources over the same data are equal and share one cluster index', () async {
      final again = RefPoiSource(PoiCategory.sota, sota.table);
      expect(again, sota);
      expect(again.hashCode, sota.hashCode);
      final a = await clusterIndexFor(sota, background: false);
      final b = await clusterIndexFor(again, background: false);
      expect(identical(a, b), isTrue);
      expect(identical(readyClusterIndex(again), a), isTrue);
      expect(readyClusterIndex(RefPoiSource(PoiCategory.sota, _table([('X', 1, 1)]))), isNull);
    });
  });

  group('PoiScene', () {
    test('low zoom clusters close points; high zoom splits them', () async {
      final d = await data();
      final low = PoiScene.build(d, _view(49.23, 19.98, 2, 9), 9);
      final tatra = [for (var i = 0; i < low.length; i++) if (low.sourceIx[i] == 0) low.count[i]];
      expect(tatra, [2], reason: 'two summits 50 m apart → one bubble at z9; the Alps are off-view');
      final high = PoiScene.build(d, _view(49.2322, 19.9819, 0.005, 18), 18);
      expect([for (var i = 0; i < high.length; i++) high.count[i]], [1, 1]);
    });

    test('hit test returns the drawn item: cluster vs single, nearest wins', () async {
      final d = await data();
      final v = _view(49.23, 19.98, 2, 9);
      final s = PoiScene.build(d, v, 9);
      final i = List.generate(s.length, (k) => k).firstWhere((k) => s.count[k] == 2);
      final hit = s.hitTest(s.x[i] + 3 / v.worldWidth, s.y[i], v.worldWidth)!;
      expect(hit.isCluster, isTrue);
      expect(hit.count, 2);
      expect(hit.source, sota);
      // Far outside radius + slop → nothing.
      expect(s.hitTest(s.x[i] + 80 / v.worldWidth, s.y[i], v.worldWidth), isNull);

      final hv = _view(49.2322, 19.9819, 0.005, 18);
      final hs = PoiScene.build(d, hv, 18);
      final one = hs.hitTest(unitX(19.9821), unitY(49.2324), hv.worldWidth)!;
      expect(one.isCluster, isFalse);
      expect(sota.label(one.index), 'SP/TA-002');
    });

    test('items across the antimeridian are hit from the other world copy', () async {
      final d = await data();
      final v = _view(-18.14, 180, 6, 8); // centred on 180°, Suva at 178.42°E
      final s = PoiScene.build(d, v, 8);
      expect(s.length, 1);
      // Tap expressed as an unwrapped / other-copy unit x (x + 1).
      final hit = s.hitTest(unitX(178.42) + 1, unitY(-18.14), v.worldWidth);
      expect(hit?.source, ports);
    });

    test('scene serves small pans at the same level, not a level change', () async {
      final d = await data();
      final v = _view(49.23, 19.98, 2, 9);
      final s = PoiScene.build(d, v, 9);
      final pan = MapViewport(v.x0 + v.width * .2, v.y0, v.x1 + v.width * .2, v.y1, v.worldWidth);
      expect(s.serves(pan, 9.05), isTrue); // same grid level (level changes at z≈9.085)
      expect(s.serves(v, 10), isFalse);
      final far = MapViewport(v.x0 + v.width * 3, v.y0, v.x1 + v.width * 3, v.y1, v.worldWidth);
      expect(s.serves(far, 9), isFalse);
    });

    test('cluster cell size: coarser grid at the same zoom; scenes are per cell size', () async {
      final d = await data();
      expect(PoiScene.levelFor(9, cellPx: PlannerTuning.clusterCellPx), lessThan(PoiScene.levelFor(9)));
      // z17: the two Tatra summits (~50 m ≈ 40 px apart) are separate dots on
      // the phone grid, one bubble on a 400 px grid.
      final v = _view(49.2322, 19.9819, 0.01, 17);
      final fine = PoiScene.build(d, v, 17);
      final coarse = PoiScene.build(d, v, 17, cellPx: 400);
      expect([for (var i = 0; i < fine.length; i++) fine.count[i]], [1, 1]);
      expect([for (var i = 0; i < coarse.length; i++) coarse.count[i]], [2]);
      expect(fine.cellPx, MapTuning.clusterCellPx);
      expect(coarse.cellPx, 400);
      expect(coarse.serves(v, 17, cellPx: 400), isTrue);
      expect(coarse.serves(v, 17), isFalse, reason: 'a scene of another cell size is rebuilt');
    });

    test('labels: light text on a dark halo by day; pure red on black at night', () {
      for (final day in [true, false]) {
        final p = Palette(day);
        final st = poiLabelStyles(p);
        final halo = st.halo.foreground!;
        expect(halo.style, PaintingStyle.stroke);
        expect(halo.strokeWidth, MapTuning.poiLabelHaloPx);
        expect(halo.color, p.mapLabelHalo);
        expect(st.fill.color, p.mapLabel);
        expect(st.halo.fontSize, st.fill.fontSize, reason: 'same layout under and over');
        // Contrast: the halo is darker than the text (by day: much darker).
        expect(halo.color.computeLuminance() + (day ? 0.3 : 0.01), lessThan(st.fill.color!.computeLuminance()));
        if (!day) {
          for (final c in [halo.color, st.fill.color!]) {
            final argb = c.toARGB32();
            expect((argb >> 8) & 0xFF, 0, reason: 'night label green channel');
            expect(argb & 0xFF, 0, reason: 'night label blue channel');
          }
        }
      }
    });

    test('bubble radius grows with count; labels are compact', () {
      expect(PoiScene.radiusPx(1), lessThan(PoiScene.radiusPx(2)));
      expect(PoiScene.radiusPx(10), lessThan(PoiScene.radiusPx(1000)));
      expect(clusterCountLabel(7), '7');
      expect(clusterCountLabel(999), '999');
      expect(clusterCountLabel(1000), '1k');
      expect(clusterCountLabel(1234), '1.2k');
      expect(clusterCountLabel(12345), '12k');
      expect(clusterCountLabel(171234), '171k');
    });

    test('S13: bigger dots (5 px); hit radius, bubbles and star follow the tuning', () async {
      expect(MapTuning.poiDotRadiusPx, greaterThanOrEqualTo(5), reason: 'dots were too small at 3.5 px');
      expect(PoiScene.radiusPx(1), MapTuning.poiDotRadiusPx);
      expect(PoiScene.radiusPx(2), MapTuning.clusterMinRadiusPx);
      expect(PoiScene.radiusPx(2), greaterThan(PoiScene.radiusPx(1) * 1.5), reason: 'bubbles stay distinct from dots');
      // Neighbouring bubbles on the cluster grid overlap at most a little.
      expect(PoiScene.radiusPx(20) * 2, lessThanOrEqualTo(MapTuning.clusterCellPx * 1.4));
      // The star sits beside the dot (touching its rim), not on top of it.
      final c = favouriteStarCentre(Offset.zero);
      expect(c.distance, greaterThan(MapTuning.poiDotRadiusPx));
      expect(c.distance, lessThan(MapTuning.poiDotRadiusPx + MapTuning.favouriteStarRadiusPx + 2));

      // Tap target = drawn radius + slop, measured on a lone single point.
      final d = await data();
      final hv = _view(45.9369, 7.8668, 0.005, 18);
      final hs = PoiScene.build(d, hv, 18);
      final i = [for (var k = 0; k < hs.length; k++) k].firstWhere((k) => hs.count[k] == 1);
      const edge = MapTuning.poiDotRadiusPx + MapTuning.tapSlopPx;
      expect(hs.hitTest(hs.x[i] + (edge - 0.5) / hv.worldWidth, hs.y[i], hv.worldWidth), isNotNull);
      expect(hs.hitTest(hs.x[i] + (edge + 0.5) / hv.worldWidth, hs.y[i], hv.worldWidth), isNull);
    });
  });

  group('dots picture (audit C)', () {
    // A 6 × 6 grid of summits ~145 px apart at z12, plus tight groups of 5
    // that cluster, and ports offset from them: nothing overlaps.
    final rows = <(String, double, double)>[];
    for (var i = 0; i < 6; i++) {
      for (var j = 0; j < 6; j++) {
        final lat = 49.0 + i * 0.033, lon = 19.0 + j * 0.05;
        rows.add(('S/$i-$j', lat, lon));
        if ((i + j) % 3 == 0) {
          for (var k = 0; k < 4; k++) {
            rows.add(('S/$i-$j-$k', lat, lon)); // same spot: always one bubble
          }
        }
      }
    }
    final grid = RefPoiSource(PoiCategory.pota, _table(rows));
    final harbours = CityPoiSource(PoiCategory.port, [
      for (var i = 0; i < 6; i++) City(name: 'P$i', country: 'PL', lat: 49.0 + i * 0.033 + 0.016, lon: 19.025),
    ]);
    const w = 900, h = 700;
    final ww = 256.0 * (1 << 12);
    final origin = (unitX(18.97) * ww, unitY(49.2) * ww);
    final view = MapViewport.fromPixels(origin.$1, origin.$2, w.toDouble(), h.toDouble(), ww);

    Future<Uint8List> render(PoiScenePicture pic) async {
      final rec = ui.PictureRecorder();
      pic.paint(ui.Canvas(rec), view);
      final img = await rec.endRecording().toImage(w, h);
      return (await img.toByteData(format: ui.ImageByteFormat.rawRgba))!.buffer.asUint8List();
    }

    testWidgets('batched (web) draws the same dots as per item (phone), marked ones included', (tester) async {
      await tester.runAsync(() async {
        final d = [
          (grid, await clusterIndexFor(grid, background: false)),
          (harbours, await clusterIndexFor(harbours, background: false)),
        ];
        final scene = PoiScene.build(d, view, 12, favourites: [{0}, null], avoided: [{1}, null]);
        final clusters = [for (var k = 0; k < scene.length; k++) if (scene.count[k] > 1) k];
        expect(clusters, isNotEmpty, reason: 'the test needs bubbles with counts');
        expect(scene.length - clusters.length, greaterThan(20));
        for (final day in [true, false]) {
          final pal = Palette.of(day);
          final one = PoiScenePicture.recordForTest(scene, 12, ww, pal, batched: false);
          final batch = PoiScenePicture.recordForTest(scene, 12, ww, pal, batched: true);
          final a = await render(one), b = await render(batch);
          var ink = 0, differ = 0;
          for (var p = 0; p < a.length; p += 4) {
            final inkA = a[p + 3] > 0, inkB = b[p + 3] > 0;
            if (inkA || inkB) ink++;
            var m = 0;
            for (var ch = 0; ch < 4; ch++) {
              m = math.max(m, (a[p + ch] - b[p + ch]).abs());
            }
            if (m > 96) differ++;
          }
          expect(ink, greaterThan(5000), reason: 'dots drawn (day $day)');
          // Only antialiased rim edges and ½-px bubble rounding differ.
          expect(differ / ink, lessThan(0.02), reason: 'day $day: $differ of $ink pixels differ');
          one.dispose();
          batch.dispose();
        }
      });
    });
  });

  group('nav overlay', () {
    final t0 = DateTime(2026);
    final a = Waypoint(id: 'a', name: 'Marina', lat: 54.40, lon: 18.70, timestamp: t0);
    final mob = Waypoint(id: 'm', name: 'MOB', lat: 54.401, lon: 18.701, timestamp: t0, isEmergency: true);

    test('target is drawn once even when not in the list', () {
      final t = Waypoint(id: 't', name: 'T', lat: 1, lon: 1, timestamp: t0);
      expect(NavOverlay(waypoints: [a], target: t).allWaypoints.map((w) => w.id), ['a', 't']);
      expect(NavOverlay(waypoints: [a], target: a).allWaypoints.map((w) => w.id), ['a']);
      expect(const NavOverlay().isEmpty, isTrue);
    });

    test('hitWaypointIndex picks the closest marker within radius + slop', () {
      const ww = 256.0 * (1 << 16);
      final wps = [a, mob];
      expect(hitWaypointIndex(wps, unitX(18.70), unitY(54.40), ww), 0);
      expect(hitWaypointIndex(wps, unitX(18.701), unitY(54.401), ww), 1);
      expect(hitWaypointIndex(wps, unitX(18.80), unitY(54.40), ww), isNull);
    });

    test('every map waypoint is the red MOB triangle (one structure, not a POI-like disc)', () {
      expect(waypointShape(a), MarkerShape.triangle);
      expect(waypointShape(mob), MarkerShape.triangle);
      for (final day in [true, false]) {
        expect(Palette.of(day).mapWaypoint, Palette.of(day).emergency);
      }
      expect(waypointRadiusPx(a), markerExtent(MarkerShape.triangle, waypointShapeR));
      expect(waypointRadiusPx(mob), markerExtent(MarkerShape.triangle, waypointShapeR));
      expect(waypointRadiusPx(a), greaterThan(PoiScene.radiusPx(1)), reason: 'bigger than a POI dot');
    });
  });
}
