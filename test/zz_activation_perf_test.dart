import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:qth_dashboard/map/poi_activation.dart';
import 'package:qth_dashboard/map/poi_source.dart';
import 'package:qth_dashboard/models/activation_log.dart';
import 'package:qth_dashboard/models/poi_category.dart';
import 'package:qth_dashboard/refdata/poi_cluster.dart';
import 'package:qth_dashboard/refdata/ref_table.dart';

void main() {
  test('perf', () {
    final t = RefTable.fromBytes(File('assets/refs/sota.tsv').readAsBytesSync());
    final src = RefPoiSource(PoiCategory.sota, t);
    final log = ActivationLog();
    for (var i = 0; i < t.length; i += t.length ~/ 500) {
      log.add(PoiCategory.sota, t.row(i).ref, DateTime(2026, 1, 1));
    }
    for (var rep = 0; rep < 4; rep++) {
      final sw = Stopwatch()..start();
      final rows = t.rowsWithRefs(log.refsFor(PoiCategory.sota));
      final a = sw.elapsedMicroseconds;
      final r = PoiActivationResolver().resolve([src], PoiActivation(log: log, filter: ActivationFilter.never, revision: rep));
      final b = sw.elapsedMicroseconds;
      ClusterIndex(r.single.effective.lats, r.single.effective.lons);
      final c = sw.elapsedMicroseconds;
      final r2 = PoiActivationResolver().resolve([src], PoiActivation(log: log, filter: ActivationFilter.all, revision: rep));
      final d = sw.elapsedMicroseconds;
      print('rows=${t.length} activated=${rows.length} scan=${a}us resolveHide=${b - a}us clusterIndex=${c - b}us resolveAll=${d - c}us marks=${r2.single.marks!.length} kept=${r.single.effective.length}');
    }
  });
}
