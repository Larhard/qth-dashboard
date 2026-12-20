// S12b: cost of the private-playground filter on the real bundled Europe
// table (skipped when assets/refs/playground.tsv was not generated).
//
// Tagged 'bench' (wall clock + data-dependent numbers): excluded from the
// default run by dart_test.yaml. Run with:
//   flutter test --run-skipped -t bench test/playground_bench_test.dart
@Tags(['bench'])
library;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:qth_dashboard/map/poi_activation.dart';
import 'package:qth_dashboard/map/poi_source.dart';
import 'package:qth_dashboard/models/activation_log.dart';
import 'package:qth_dashboard/models/poi_category.dart';
import 'package:qth_dashboard/models/poi_user_data.dart';
import 'package:qth_dashboard/refdata/playgrounds.dart';
import 'package:qth_dashboard/refdata/ref_table.dart';

void main() {
  final f = File('assets/refs/playground.tsv');
  test('Europe: restricted scan + public source + near query stay cheap', () {
    final t = RefTable.fromBytes(f.readAsBytesSync());
    final sw = Stopwatch()..start();
    final rows = restrictedPlaygroundRows(t);
    final scanMs = sw.elapsedMilliseconds;
    final pub = publicPlaygrounds(RefPoiSource(PoiCategory.playground, t));
    final pubMs = sw.elapsedMilliseconds;
    final near = playgroundsNear(t, 52.2297, 21.0122, 500); // Warsaw centre
    final near2k = playgroundsNear(t, 52.2297, 21.0122, 2000, includeRestricted: true);
    expect(near2k.length, greaterThan(20));
    final nearUs = sw.elapsedMicroseconds - pubMs * 1000;
    // ignore: avoid_print
    print('rows ${t.length}, restricted ${rows.length} (${(100 * rows.length / t.length).toStringAsFixed(1)} %), '
        'scan ${scanMs}ms, public source ${pubMs}ms, near(500 m) ${near.length} in ${nearUs}us');
    expect(rows.length, greaterThan(t.length * 0.05));
    expect(rows.length, lessThan(t.length * 0.25));
    expect(pub.length, t.length - rows.length);
    expect(pubMs, lessThan(3000), reason: 'generous bound for a debug-mode test VM');
  }, skip: f.existsSync() ? false : 'assets/refs/playground.tsv not generated');

  test('S15: avoided playgrounds — Default view (scan + filtered copy), mode switches rescan nothing', () {
    final t = RefTable.fromBytes(f.readAsBytesSync());
    final src = publicPlaygrounds(RefPoiSource(PoiCategory.playground, t));
    final user = PoiUserData();
    for (var i = 0; i < 50; i++) {
      user.setAvoided(PoiCategory.playground, src.userId(i * 997), true);
    }
    final res = PoiActivationResolver();
    var rev = 0;
    PoiActivation at(PoiRatingFilter rf) => PoiActivation(
        log: ActivationLog(), filter: ActivationFilter.all, user: user, ratingFilter: rf, revision: ++rev);
    final sw = Stopwatch()..start();
    final d = res.resolve([src], at(PoiRatingFilter.normal)).single;
    final firstMs = sw.elapsedMilliseconds;
    sw.reset();
    res.resolve([src], at(PoiRatingFilter.all));
    res.resolve([src], at(PoiRatingFilter.normal));
    final switchMs = sw.elapsedMilliseconds;
    // ignore: avoid_print
    print('rows ${t.length}, public ${src.length}, Default view ${d.effective.length}: first resolve ${firstMs}ms '
        '(${res.rowScanCount} table scan), All↔Default ${switchMs}ms; filtered copy '
        '≈ ${(d.effective.length * 20 / 1e6).toStringAsFixed(1)} MB (+ its index ≈ '
        '${(d.effective.length * 28 / 1e6).toStringAsFixed(1)} MB; the parent\'s index is released)');
    expect(d.effective.length, src.length - 50);
    expect(res.rowScanCount, 1, reason: 'one avoided-row scan; mode switches reuse it');
  }, skip: f.existsSync() ? false : 'assets/refs/playground.tsv not generated');
}
