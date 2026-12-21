// S20: first search over the real bundled tables on the phone map — the key
// build is sliced (prepareSearchKeys), so the UI thread gets a turn every
// ~8 ms; afterwards a search is a plain string scan.
//
// Tagged 'bench' (wall clock, real data): excluded from the default run.
//   flutter test --run-skipped -t bench test/map_search_bench_test.dart
@Tags(['bench'])
library;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:qth_dashboard/models/poi_category.dart';
import 'package:qth_dashboard/refdata/poi_search.dart';
import 'package:qth_dashboard/refdata/ref_table.dart';

void main() {
  Future<({int totalMs, int maxSliceMs, int slices, int keys})> build(RefTable t, bool namedOnly) async {
    var done = false, slices = 0, maxUs = 0;
    final sw = Stopwatch()..start();
    final gap = Stopwatch()..start();
    final f = prepareSearchKeys(t, namedOnly: namedOnly).then((_) => done = true);
    while (!done) {
      await Future<void>.delayed(Duration.zero);
      if (gap.elapsedMicroseconds > maxUs) maxUs = gap.elapsedMicroseconds;
      gap.reset();
      slices++;
    }
    await f;
    return (
      totalMs: sw.elapsedMilliseconds,
      maxSliceMs: maxUs ~/ 1000,
      slices: slices,
      keys: searchKeys(t, namedOnly: namedOnly).length,
    );
  }

  Future<({int totalMs, int maxSliceMs, int slices})> gaps(Future<Object?> Function() work) async {
    var done = false, slices = 0, maxUs = 0;
    final sw = Stopwatch()..start();
    final gap = Stopwatch()..start();
    final f = work().then((_) => done = true);
    while (!done) {
      await Future<void>.delayed(Duration.zero);
      if (gap.elapsedMicroseconds > maxUs) maxUs = gap.elapsedMicroseconds;
      gap.reset();
      slices++;
    }
    await f;
    return (totalMs: sw.elapsedMilliseconds, maxSliceMs: maxUs ~/ 1000, slices: slices);
  }

  test('all three together, cold (phone: first search with PLAY + SOTA + POTA shown)', () async {
    final tables = {
      PoiCategory.playground: RefTable.fromBytes(File('assets/refs/playground.tsv').readAsBytesSync()),
      PoiCategory.sota: RefTable.fromBytes(File('assets/refs/sota.tsv').readAsBytesSync()),
      PoiCategory.pota: RefTable.fromBytes(File('assets/refs/pota.tsv').readAsBytesSync()),
    };
    List<Object?> r = const [];
    final cold = await gaps(() async => r = await poiSearchSliced('babia', tables: tables));
    final warm = await gaps(() async => r = await poiSearchSliced('park', tables: tables));
    // ignore: avoid_print
    print('PLAY+SOTA+POTA: cold "babia" ${cold.totalMs} ms in ${cold.slices} slices (longest ${cold.maxSliceMs} ms); '
        'warm "park" ${warm.totalMs} ms in ${warm.slices} slices (longest ${warm.maxSliceMs} ms), ${r.length} hits');
    expect(cold.maxSliceMs, lessThan(60), reason: 'generous bound for a debug-mode test VM (target 8 ms)');
    expect(warm.maxSliceMs, lessThan(60));
  }, skip: File('assets/refs/playground.tsv').existsSync() ? false : 'real tables not generated');

  for (final (cat, file) in [
    (PoiCategory.playground, 'assets/refs/playground.tsv'),
    (PoiCategory.sota, 'assets/refs/sota.tsv'),
    (PoiCategory.pota, 'assets/refs/pota.tsv'),
  ]) {
    final f = File(file);
    test('${cat.tag}: sliced key build, then search', () async {
      final t = RefTable.fromBytes(f.readAsBytesSync());
      final r = await build(t, searchNamedOnly(cat));
      poiSearch('warm', tables: {cat: t});
      final sw = Stopwatch()..start();
      final hits = poiSearch('park', tables: {cat: t});
      final searchMs = sw.elapsedMilliseconds;
      // ignore: avoid_print
      print('${cat.tag}: rows ${t.length}, keys ${r.keys}, build ${r.totalMs} ms in ${r.slices} slices '
          '(longest ${r.maxSliceMs} ms), search "park" ${hits.length} hits in $searchMs ms');
      expect(r.slices, greaterThan(1));
      // The phone path: a sliced scan after the keys exist.
      final g = await gaps(() => poiSearchSliced('park', tables: {cat: t}));
      // ignore: avoid_print
      print('${cat.tag}: sliced search "park" ${g.totalMs} ms in ${g.slices} slices (longest ${g.maxSliceMs} ms)');
      expect(r.maxSliceMs, lessThan(60), reason: 'generous bound for a debug-mode test VM (target 8 ms)');
    }, skip: f.existsSync() ? false : '$file not generated');
  }
}
