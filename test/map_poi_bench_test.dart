// POI layer frame-cost benchmark (UI thread: build + layout + paint recording).
//
// Skipped by default. Run with:
//   QTH_BENCH=1 flutter test test/map_poi_bench_test.dart
// It pans a map over a dense synthetic table (Poland, 5k points) and prints
// µs per frame. No timing assertions (machine dependent).
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:latlong2/latlong.dart';
import 'package:qth_dashboard/map/poi_source.dart';
import 'package:qth_dashboard/map/qth_map.dart';
import 'package:qth_dashboard/models/poi_category.dart';
import 'package:qth_dashboard/refdata/ref_table.dart';

RefTable _table(int n) {
  final r = math.Random(7);
  final lats = Float64List(n), lons = Float64List(n);
  final lines = <String>[];
  for (var i = 0; i < n; i++) {
    lats[i] = 49 + r.nextDouble() * 5.8;
    lons[i] = 14.2 + r.nextDouble() * 9.8;
    lines.add('SP/XX-${i.toString().padLeft(5, '0')}\tName $i\t${lats[i]}\t${lons[i]}\t100\t1');
  }
  return RefTable.fromColumns(lines, lats, lons);
}

void main() {
  final skip = Platform.environment['QTH_BENCH'] == null; // set QTH_BENCH=1 to run

  for (final (zoom, label) in [(7.0, 'z7 bubbles'), (9.0, 'z9 dots'), (11.3, 'z11.3 dots+labels')]) {
    testWidgets('pan frames at $label', (tester) async {
      final src = RefPoiSource(PoiCategory.sota, _table(5000));
      await clusterIndexFor(src, background: false);
      tester.view.physicalSize = const Size(1080, 2200);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final c = MapController();
      const centre = LatLng(52, 19);
      await tester.pumpWidget(MaterialApp(
          home: QthMap(
              dayMode: true,
              controller: c,
              initialCenter: centre,
              initialZoom: zoom,
              showBasemap: false,
              poiSources: [src])));
      await tester.pump();
      const frames = 60;
      // warm-up
      for (var i = 0; i < 20; i++) {
        c.move(LatLng(centre.latitude, centre.longitude + i * 1e-4), zoom);
        await tester.pump();
      }
      final sw = Stopwatch()..start();
      for (var i = 0; i < frames; i++) {
        // Small pans (a few px per frame) + a slow pinch drift.
        final f = i / frames;
        c.move(LatLng(centre.latitude + f * 0.02, centre.longitude + f * 0.03), zoom + f * 0.3);
        await tester.pump();
      }
      sw.stop();
      // ignore: avoid_print
      print('POI bench $label: ${(sw.elapsedMicroseconds / frames).toStringAsFixed(0)} µs/frame');
    }, skip: skip);
  }
}
