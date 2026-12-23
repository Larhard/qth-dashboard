// POI tags (labels): deterministic, overlap-free and stable under pans,
// fractional zooms, zoom in/out and source order (they used to "blink":
// all-or-nothing on a count of singles on screen).
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:latlong2/latlong.dart';
import 'package:qth_dashboard/config/tuning.dart';
import 'package:qth_dashboard/map/map_projection.dart';
import 'package:qth_dashboard/map/poi_label_placement.dart';
import 'package:qth_dashboard/map/poi_layer.dart';
import 'package:qth_dashboard/map/poi_source.dart';
import 'package:qth_dashboard/map/qth_map.dart';
import 'package:qth_dashboard/models/poi_category.dart';
import 'package:qth_dashboard/refdata/poi_cluster.dart';
import 'package:qth_dashboard/refdata/ref_table.dart';
import 'package:qth_dashboard/theme/palette.dart';

RefTable _table(String prefix, int n, int seed,
    {double lat0 = 49, double lat1 = 50, double lon0 = 19, double lon1 = 20.5}) {
  final r = math.Random(seed);
  final lats = Float64List(n), lons = Float64List(n);
  final lines = <String>[];
  for (var i = 0; i < n; i++) {
    lats[i] = lat0 + r.nextDouble() * (lat1 - lat0);
    lons[i] = lon0 + r.nextDouble() * (lon1 - lon0);
    lines.add('$prefix-${i.toString().padLeft(5, '0')}\tName $i\t${lats[i]}\t${lons[i]}\t100\t1');
  }
  return RefTable.fromColumns(lines, lats, lons);
}

/// The PoiLayer flow without widgets: the scene is rebuilt only when it no
/// longer serves the view, the labeler decides the tags.
class _Sim {
  final List<(PoiSource, ClusterIndex)> data;
  final double cell, w, h;
  final styles = poiLabelStyles(Palette.of(true));
  final labeler = PoiLabeler();
  PoiScene? scene;
  int scenes = 0;
  _Sim(this.data, {this.cell = MapTuning.clusterCellPx, this.w = 412, this.h = 915});

  /// Tags for a view centred on unit (cx, cy) at [zoom].
  PoiLabelPicture at(double cx, double cy, double zoom) {
    final ww = 256.0 * math.pow(2, zoom);
    final view = MapViewport.fromPixels(cx * ww - w / 2, cy * ww - h / 2, w, h, ww);
    final s = scene;
    if (s == null || !s.serves(view, zoom, cellPx: cell)) {
      scene = PoiScene.build(data, view, zoom, cellPx: cell);
      scenes++;
    }
    return labeler.update(scene!, zoom, ww, styles, halo: true);
  }
}

Set<int> _keys(PoiLabelPicture p) => p.shownKeys.toSet();

/// No two shown tags overlap and no tag covers a dot other than its own.
void _expectNoOverlap(PoiLabelPicture p) {
  final b = p.boxes, n = p.shownKeys.length;
  for (var i = 0; i < n; i++) {
    for (var j = i + 1; j < n; j++) {
      final overlap = b[4 * i] < b[4 * j + 2] - 0.01 &&
          b[4 * i + 2] > b[4 * j] + 0.01 &&
          b[4 * i + 1] < b[4 * j + 3] - 0.01 &&
          b[4 * i + 3] > b[4 * j + 1] + 0.01;
      expect(overlap, isFalse, reason: 'tags $i and $j overlap');
    }
  }
  final s = p.scene, cx = (s.area.x0 + s.area.x1) / 2;
  final own = <int, int>{};
  for (var k = 0; k < s.length; k++) {
    if (s.count[k] != 1) continue;
    final src = s.sources[s.sourceIx[k]];
    own[k] = poiLabelKey(src.category.index, src.rootIndex(s.index[k]));
  }
  for (var k = 0; k < s.length; k++) {
    final x = (s.x[k] + (cx - s.x[k]).roundToDouble() - p.ox) * p.scale, y = (s.y[k] - p.oy) * p.scale;
    final r = PoiScene.radiusPx(s.count[k]);
    for (var i = 0; i < n; i++) {
      if (own[k] == p.shownKeys[i]) continue;
      final hit = x + r > b[4 * i] + 0.01 &&
          x - r < b[4 * i + 2] - 0.01 &&
          y + r > b[4 * i + 1] + 0.01 &&
          y - r < b[4 * i + 3] - 0.01;
      expect(hit, isFalse, reason: 'tag $i covers dot $k');
    }
  }
}

void main() {
  group('placePoiLabels (pure)', () {
    PoiLabelProblem problem(int n, int seed, {List<int>? order}) {
      final r = math.Random(seed);
      final xs = [for (var i = 0; i < n; i++) r.nextDouble() * 600];
      final ys = [for (var i = 0; i < n; i++) r.nextDouble() * 600];
      final ws = [for (var i = 0; i < n; i++) 30 + r.nextDouble() * 40];
      final o = order ?? List.generate(n, (i) => i);
      return PoiLabelProblem(
        x: Float64List.fromList([for (final i in o) xs[i]]),
        y: Float64List.fromList([for (final i in o) ys[i]]),
        r: Float64List.fromList([for (final _ in o) 5.5]),
        candidates: Int32List.fromList(List.generate(n, (i) => i)),
        width: Float64List.fromList([for (final i in o) ws[i]]),
        keys: [for (final i in o) poiLabelKey(3, i)],
        favourite: Uint8List(n),
        height: 11,
        offsetX: 8,
        minX: 0,
        minY: 0,
        maxX: 600,
        maxY: 600,
      );
    }

    Set<int> shownKeys(PoiLabelProblem p, PoiLabelPlacement pl) => {for (final c in pl.shown) p.keys[c]};

    test('deterministic and independent of the input order', () {
      final a = problem(400, 1);
      final first = placePoiLabels(a), again = placePoiLabels(problem(400, 1));
      expect(again.shown, first.shown);
      final rev = problem(400, 1, order: List.generate(400, (i) => 399 - i));
      expect(shownKeys(rev, placePoiLabels(rev)), shownKeys(a, first));
      expect(first.shown.length, inInclusiveRange(20, 399), reason: 'dense: some fit, some do not');
    });

    /// Candidates hidden in a fresh placement only for lack of room next to
    /// other tags (they fit when placed first).
    List<int> blockedByTags(PoiLabelProblem p, PoiLabelPlacement fresh) => [
          for (var c = 0; c < p.candidates.length; c++)
            if (!fresh.shown.contains(c) && placePoiLabels(p, previous: {p.keys[c]: 0}).shown.first == c) c
        ];

    test('tags shown before keep priority (oldest first); new ones fill the gaps', () {
      final p = problem(400, 2);
      final fresh = placePoiLabels(p);
      final blocked = blockedByTags(p, fresh);
      expect(blocked, isNotEmpty);
      final k = p.keys[blocked.first];
      // Shown before (generation 0): it wins now and keeps its age.
      final next = placePoiLabels(p, previous: {k: 0}, generation: 1);
      expect(shownKeys(p, next), contains(k));
      expect(next.since[k], 0);
      expect(next.since.length, next.shown.length, reason: 'memory = shown tags only');
      expect(next.since.values.where((g) => g == 1).length, next.shown.length - 1, reason: 'the rest are new');
      // Re-placing with its own memory changes nothing.
      expect(shownKeys(p, placePoiLabels(p, previous: next.since, generation: 2)), shownKeys(p, next));
      // Two remembered tags that collide: the older one wins.
      final rival = fresh.shown.firstWhere((c) {
        final q = placePoiLabels(p, previous: {k: 0});
        return !q.shown.contains(c);
      });
      final kr = p.keys[rival];
      expect(shownKeys(p, placePoiLabels(p, previous: {k: 0, kr: 1})), contains(k));
      expect(shownKeys(p, placePoiLabels(p, previous: {k: 1, kr: 0})), contains(kr));
    });

    test('favourites go first among new tags', () {
      final p = problem(400, 3);
      final c = blockedByTags(p, placePoiLabels(p)).first;
      p.favourite[c] = 1;
      expect(placePoiLabels(p).shown.first, c);
    });

    test('a tag must lie inside the area and the cap bounds the count', () {
      final p = problem(400, 4);
      for (final c in placePoiLabels(p).shown) {
        expect(p.x[c] + 8 + p.width[c] + 1.5, lessThanOrEqualTo(600));
      }
      expect(placePoiLabels(p, maxLabels: 7).shown.length, 7);
    });

    test('zoom step hysteresis', () {
      expect(poiLabelZoomStep(11.1, null), 44);
      expect(poiLabelZoomStep(11.2, 44), 45, reason: '0.2 > 0.125 + hysteresis');
      expect(poiLabelZoomStep(11.1, 45), 45, reason: 'back by 0.1: kept');
      expect(poiLabelZoomStep(11.18, 44), 44, reason: 'within the band');
      expect(poiLabelZoomStep(11.0, 45), 44);
    });

    test('keys and ranks stay exact on the web (< 2^53, no 32-bit shifts)', () {
      final k = poiLabelKey(PoiCategory.values.length, 2000000);
      expect(k, lessThan(1 << 53));
      expect(k ~/ 0x100000000, PoiCategory.values.length);
      final ranks = {for (var i = 0; i < 1000; i++) poiLabelRank(poiLabelKey(2, i))};
      expect(ranks.length, greaterThan(990), reason: 'well spread');
      expect(ranks.every((r) => r >= 0 && r < 0x100000000), isTrue);
    });
  });

  group('PoiLabeler over real scenes', () {
    final sota = RefPoiSource(PoiCategory.sota, _table('SP/XX', 4000, 1));
    final pota = RefPoiSource(PoiCategory.pota, _table('SP-K', 2000, 2));
    Future<List<(PoiSource, ClusterIndex)>> data([bool reversed = false]) async {
      final d = [
        (sota as PoiSource, await clusterIndexFor(sota, background: false)),
        (pota as PoiSource, await clusterIndexFor(pota, background: false)),
      ];
      return reversed ? d.reversed.toList() : d;
    }

    final cx = unitX(19.75), cy = unitY(49.5);

    testWidgets('same view → same tags (fresh state, source order, rebuilt scene); no overlaps', (tester) async {
      await tester.runAsync(() async {
        final d = await data();
        final a = _Sim(d).at(cx, cy, 11.4);
        expect(a.shownKeys.length, greaterThan(30), reason: 'test needs tags');
        expect(PoiLabeler.debugLastCandidates, greaterThan(a.shownKeys.length), reason: 'and some without room');
        expect(_Sim(d).at(cx, cy, 11.4).shownKeys, a.shownKeys);
        expect(_keys(_Sim(await data(true)).at(cx, cy, 11.4)), _keys(a));
        // A new scene object with the same content (e.g. a source arriving
        // again after a sliced web build) changes nothing.
        final sim = _Sim(d);
        final s1 = sim.at(cx, cy, 11.4);
        sim.scene = null;
        expect(sim.at(cx, cy, 11.4).shownKeys, s1.shownKeys);
        _expectNoOverlap(a);
        for (final z in [10.0, 12.6, 14.0]) {
          _expectNoOverlap(_Sim(d).at(cx, cy, z));
        }
        _expectNoOverlap(_Sim(d, cell: PlannerTuning.clusterCellPx, w: 1600, h: 1000).at(cx, cy, 10.5));
      });
    });

    testWidgets('pans of 1–50 px change nothing; long pans keep interior tags', (tester) async {
      await tester.runAsync(() async {
        final sim = _Sim(await data());
        const z = 11.4;
        final ww = 256.0 * math.pow(2, z);
        final base = sim.at(cx, cy, z);
        final placements = PoiLabeler.debugPlacements;
        for (final px in [1, 2, 5, 13, 29, 50]) {
          expect(identical(sim.at(cx + px / ww, cy, z), base), isTrue, reason: '$px px right');
          expect(identical(sim.at(cx, cy - px / ww, z), base), isTrue, reason: '$px px up');
        }
        expect(PoiLabeler.debugPlacements, placements, reason: 'no re-placement while panning in the scene');

        // 2500 px in 50 px steps: scenes are rebuilt on the way; tags of
        // points well inside two consecutive views never flip.
        final tables = {PoiCategory.sota.index: sota, PoiCategory.pota.index: pota};
        bool inside(int key, double vx, double vy) {
          final src = tables[key ~/ 0x100000000]!, row = key % 0x100000000;
          final dx = (unitX(src.lons[row]) - vx) * ww, dy = (unitY(src.lats[row]) - vy) * ww;
          return dx.abs() < sim.w / 2 - 150 && dy.abs() < sim.h / 2 - 150;
        }

        Set<int> candidates(PoiLabelPicture p) => {
              for (var k = 0; k < p.scene.length; k++)
                if (p.scene.count[k] == 1)
                  poiLabelKey(p.scene.sources[p.scene.sourceIx[k]].category.index, p.scene.index[k])
            };
        var prev = base, px0 = cx, py0 = cy, flips = 0, checked = 0;
        final scenes0 = sim.scenes;
        for (var i = 1; i <= 50; i++) {
          final vx = cx + i * 50 / ww, vy = cy + i * 20 / ww;
          final cur = sim.at(vx, vy, z);
          final was = _keys(prev), now = _keys(cur);
          for (final k in candidates(cur)) {
            if (!inside(k, vx, vy) || !inside(k, px0, py0)) continue;
            checked++;
            if (was.contains(k) != now.contains(k)) flips++;
          }
          _expectNoOverlap(cur);
          prev = cur;
          px0 = vx;
          py0 = vy;
        }
        expect(sim.scenes - scenes0, greaterThan(3), reason: 'the pan must cross scene rebuilds');
        expect(checked, greaterThan(500));
        expect(flips, 0, reason: 'interior tags flipped $flips times of $checked');
      });
    });

    testWidgets('fractional zoom within a step changes nothing; in then out restores the set', (tester) async {
      await tester.runAsync(() async {
        final sim = _Sim(await data());
        final base = sim.at(cx, cy, 11.0);
        for (final z in [11.05, 11.1, 11.18, 10.95, 10.9, 10.83]) {
          expect(identical(sim.at(cx, cy, z), base), isTrue, reason: 'zoom $z');
        }
        final s = _keys(sim.at(cx, cy, 11.1));
        final zin = sim.at(cx, cy, 11.2);
        expect(identical(zin, base), isFalse, reason: 'a step further: re-placed');
        expect(_keys(zin), containsAll(s), reason: 'zooming in only adds room: nothing shown disappears');
        expect(identical(sim.at(cx, cy, 11.1), zin), isTrue, reason: 'back by 0.1: no flip (hysteresis)');
        expect(_keys(sim.at(cx, cy, 11.0)), s, reason: 'back on the first step: the same set');
        // A pinch wobbling across a step boundary doesn't strobe.
        final p = PoiLabeler.debugPlacements;
        for (var i = 0; i < 20; i++) {
          sim.at(cx, cy, i.isEven ? 11.11 : 11.14);
        }
        expect(PoiLabeler.debugPlacements - p, lessThanOrEqualTo(1));
      });
    });

    testWidgets('zooming in step by step never hides a shown tag (while the clusters stay)', (tester) async {
      await tester.runAsync(() async {
        final d = await data();
        var checked = 0;
        for (var c = 0; c < 6; c++) {
          final sim = _Sim(d);
          final vx = cx + (c - 3) * 0.0004, vy = cy + (c % 2) * 0.0003;
          var prev = sim.at(vx, vy, 10.0);
          for (var z = 10.25; z <= 13.5; z += 0.25) {
            final level = PoiScene.levelFor(z), prevLevel = prev.scene.level;
            final cur = sim.at(vx, vy, z);
            // Points in the interior of the smaller (zoomed-in) view.
            final ww = 256.0 * math.pow(2, z);
            final inner = <int>{
              for (var k = 0; k < cur.scene.length; k++)
                if (cur.scene.count[k] == 1 &&
                    ((cur.scene.x[k] - vx) * ww).abs() < sim.w / 2 - 120 &&
                    ((cur.scene.y[k] - vy) * ww).abs() < sim.h / 2 - 120)
                  poiLabelKey(cur.scene.sources[cur.scene.sourceIx[k]].category.index, cur.scene.index[k])
            };
            if (level == prevLevel) {
              final lost = _keys(prev).intersection(inner).difference(_keys(cur));
              expect(lost, isEmpty, reason: 'centre $c, zoom $z');
              checked += inner.length;
            }
            prev = cur;
          }
        }
        expect(checked, greaterThan(300));
      });
    });

    testWidgets('tags draw on top of batched (web) and per-item (phone) dots alike', (tester) async {
      await tester.runAsync(() async {
        final sim = _Sim(await data(), w: 600, h: 500);
        const z = 11.4;
        final ww = 256.0 * math.pow(2, z);
        final labels = sim.at(cx, cy, z);
        final view = MapViewport.fromPixels(cx * ww - 300, cy * ww - 250, 600, 500, ww);
        final pal = Palette.of(true);
        Future<Uint8List> render(PoiScenePicture dots, {required bool tags}) async {
          final rec = ui.PictureRecorder();
          final c = ui.Canvas(rec);
          dots.paint(c, view);
          if (tags) labels.paint(c, view);
          final img = await rec.endRecording().toImage(600, 500);
          return (await img.toByteData(format: ui.ImageByteFormat.rawRgba))!.buffer.asUint8List();
        }

        for (final batched in [true, false]) {
          final dots = PoiScenePicture.recordForTest(sim.scene!, z, ww, pal, batched: batched);
          final a = await render(dots, tags: false), b = await render(dots, tags: true);
          var differ = 0;
          for (var i = 0; i < a.length; i++) {
            if (a[i] != b[i]) differ++;
          }
          expect(differ, greaterThan(2000), reason: 'tags drawn (batched $batched)');
          dots.dispose();
        }
      });
    });
  });

  testWidgets('QthMap: small pans neither re-place nor change the tags', (tester) async {
    final src = RefPoiSource(PoiCategory.sota, _table('SP/YY', 5000, 9));
    await tester.runAsync(() => clusterIndexFor(src, background: false));
    tester.view.physicalSize = const Size(412, 915);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final c = MapController();
    const centre = LatLng(49.5, 19.75), zoom = 11.4;
    await tester.pumpWidget(MaterialApp(
        home: QthMap(
            dayMode: true, controller: c, initialCenter: centre, initialZoom: zoom, showBasemap: false, poiSources: [src])));
    await tester.pump();
    final first = PoiLabeler.debugLastPicture!;
    expect(first.shownKeys, isNotEmpty);
    final placements = PoiLabeler.debugPlacements;
    for (var i = 1; i <= 20; i++) {
      c.move(LatLng(centre.latitude + i * 2e-5, centre.longitude + i * 3e-5), zoom + (i.isEven ? 0.04 : 0));
      await tester.pump();
      expect(identical(PoiLabeler.debugLastPicture, first), isTrue, reason: 'frame $i');
    }
    expect(PoiLabeler.debugPlacements, placements);
  });

  // Placement cost on big inputs. Skipped by default; run with
  //   QTH_BENCH=1 flutter test test/map_poi_labels_test.dart
  testWidgets('bench: placement cost', (tester) async {
    await tester.runAsync(() async {
      for (final (n, name, cell, w, h, zooms) in [
        (300000, 'phone 412x915', MapTuning.clusterCellPx, 412.0, 915.0, [10.0, 11.0, 12.0, 13.0]),
        (300000, 'desktop 1920x1080', PlannerTuning.clusterCellPx, 1920.0, 1080.0, [10.0, 11.0, 12.0]),
        (1000000, 'phone, 1M points', MapTuning.clusterCellPx, 412.0, 915.0, [10.0, 11.0, 12.0]),
        (1000000, 'desktop, 1M points', PlannerTuning.clusterCellPx, 1920.0, 1080.0, [10.0, 11.0]),
      ]) {
        final src = RefPoiSource(PoiCategory.playground,
            _table('PG', n, 5, lat0: 47, lat1: 55, lon0: 5, lon1: 15)); // ≈ Germany-sized
        final ix = await clusterIndexFor(src, background: false);
        for (final z in zooms) {
          final sim = _Sim([(src, ix)], cell: cell, w: w, h: h);
          PoiLabeler.debugPlaceMicros = 0;
          PoiLabeler.debugPlaceMaxMicros = 0;
          final p0 = PoiLabeler.debugPlacements;
          final ww = 256.0 * math.pow(2, z);
          var shown = 0, cands = 0;
          for (var i = 0; i < 20; i++) {
            final p = sim.at(unitX(10) + i * 0.3 * w / ww, unitY(51), z); // re-scene every ~2 steps
            shown = math.max(shown, p.shownKeys.length);
            cands = math.max(cands, PoiLabeler.debugLastCandidates);
          }
          final k = PoiLabeler.debugPlacements - p0;
          // ignore: avoid_print
          print('$name n=$n z=$z: $k placements, avg ${PoiLabeler.debugPlaceMicros ~/ k} µs, '
              'max ${PoiLabeler.debugPlaceMaxMicros} µs, ≤$cands candidates, ≤$shown tags');
        }
        releaseClusterIndex(src);
      }
    });
  }, skip: Platform.environment['QTH_BENCH'] == null, timeout: const Timeout(Duration(minutes: 10)));
}
