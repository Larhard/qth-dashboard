// Data-loading benchmarks on the real bundled data (audit batch A):
//  * "playgrounds within X m" for a program POI's sheet (playground table
//    not in memory);
//  * city / port list parsing at start-up (UI-isolate blocking);
//  * RefTable.nearestK on the world playground table (Ruhr, Moscow).
//
// Tagged 'bench' (wall clock, real data): excluded from the default run.
//   flutter test --run-skipped -t bench test/data_loading_bench_test.dart
@Tags(['bench'])
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart' show compute;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:qth_dashboard/models/poi_category.dart';
import 'package:qth_dashboard/refdata/playgrounds.dart';
import 'package:qth_dashboard/refdata/ref_table.dart';
import 'package:qth_dashboard/services/city_service.dart';
import 'package:qth_dashboard/services/poi_service.dart';
import 'package:qth_dashboard/services/ref_storage_io.dart';

import 'planner_test_support.dart';

// ignore_for_file: avoid_print

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() async {
    await initPlannerStorage();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMessageHandler('flutter/assets',
        (msg) async {
      final key = Uri.decodeFull(utf8.decode(msg!.buffer.asUint8List(msg.offsetInBytes, msg.lengthInBytes)));
      final f = File(key);
      if (!f.existsSync()) return null;
      return ByteData.sublistView(Uint8List.fromList(f.readAsBytesSync()));
    });
  });

  // First (singletons): nothing parsed yet, like a fresh launch.
  test('phone start-up: city / port lists parsed before the dashboard settles (shown category only)', () async {
    final cs = CityService.instance;
    final rss0 = ProcessInfo.currentRss;
    final parses0 = CityService.parseCount;
    final sw = Stopwatch()..start();
    final gap = await maxEventLoopGapMs(() async {
      final large = cs.load(); // main(): not awaited
      PoiService.instance.init(); // preloads the shown category only
      await large;
      final m = PoiService.cityModeOf(PoiService.instance.current);
      if (m != null) await cs.ensureMode(m);
      await Future<void>.delayed(const Duration(milliseconds: 200)); // anything queued behind
    });
    print('start-up (shown: ${PoiService.instance.current.id}): ${CityService.parseCount - parses0} list(s) parsed, '
        '${sw.elapsedMilliseconds - 200} ms wall, longest UI-isolate block $gap ms, '
        'RSS +${((ProcessInfo.currentRss - rss0) / 1e6).toStringAsFixed(0)} MB');
  });

  test('city / port lists: load time, UI-isolate blocking, memory', () async {
    final cs = CityService.instance;
    for (final m in CityMode.values) {
      final rss0 = ProcessInfo.currentRss;
      final sw = Stopwatch()..start();
      late bool ok;
      final gap = await maxEventLoopGapMs(() async => ok = await cs.loadMode(m));
      final n = cs.allForMode(m).length;
      print('${m.name}: ok=$ok $n rows, ${sw.elapsedMilliseconds} ms wall, '
          'longest UI-isolate block $gap ms, RSS +${((ProcessInfo.currentRss - rss0) / 1e6).toStringAsFixed(0)} MB');
    }
  });

  final pg = File('assets/refs/playground.tsv');
  final skipPg = pg.existsSync() ? false : 'assets/refs/playground.tsv not generated';

  test('playgrounds near a point: full streaming scan of the file', () {
    final bytes = pg.readAsBytesSync();
    final sw = Stopwatch()..start();
    final hits = scanPlaygroundsNear([bytes], 51.45, 7.01, 500);
    print('full scan (${(bytes.length / 1e6).toStringAsFixed(1)} MB): ${hits.length} hits in '
        '${sw.elapsedMilliseconds} ms');
  }, skip: skipPg);

  test('playgrounds near a point: via the cell-sorted copy (RefStorage)', () async {
    final tmp = Directory.systemTemp.createTempSync('qth_bench_cells');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
        const MethodChannel('plugins.flutter.io/path_provider'), (_) async => tmp.path);
    final storage = (await RefStorage.open())!;
    final bytes = pg.readAsBytesSync();
    var reads = 0;
    final BundledAsset asset = (
      id: 'playground',
      stamp: 'bench',
      bytes: () async {
        reads++;
        return bytes;
      }
    );
    var sw = Stopwatch()..start();
    final first = await storage.scanPlaygroundsNear(asset, const [], 51.45, 7.01, 500);
    print('first query (builds + writes the copy, once per data version): ${sw.elapsedMilliseconds} ms, '
        'copy ${(File('${tmp.path}/refs/bundled/playground.qcel').lengthSync() / 1e6).toStringAsFixed(1)} MB');
    for (final (name, lat, lon, r) in [
      ('Ruhr 500 m', 51.45, 7.01, 500.0),
      ('Moscow 500 m', 55.7558, 37.6173, 500.0),
      ('Moscow 2 km', 55.7558, 37.6173, 2000.0),
      ('cell corner 500 m', 51.0, 7.0, 500.0),
    ]) {
      sw = Stopwatch()..start();
      late List<PlaygroundNearHit> hits;
      final gap = await maxEventLoopGapMs(() async => hits = await storage.scanPlaygroundsNear(asset, const [], lat, lon, r));
      final ms = sw.elapsedMilliseconds;
      expect(hits.length, scanPlaygroundsNear([bytes], lat, lon, r).length);
      print('$name via copy: ${hits.length} hits in $ms ms (incl. isolate spawn), longest UI-isolate block $gap ms');
    }
    sw = Stopwatch()..start();
    var gap = await maxEventLoopGapMs(() => storage.loadMerged(asset, const [], playground: true));
    print('table load from the copy: ${sw.elapsedMilliseconds} ms, longest UI-isolate block $gap ms; '
        'asset reads $reads');
    // The previous path: asset bytes on the UI isolate, copied into compute().
    sw = Stopwatch()..start();
    gap = await maxEventLoopGapMs(() async {
      final bd = await rootBundle.load('assets/refs/playground.tsv');
      await compute(playgroundTableFromBytes, Uint8List.sublistView(bd));
    });
    print('previous path (asset → compute): ${sw.elapsedMilliseconds} ms, longest UI-isolate block $gap ms '
        '(+ inflating the 14 MB deflated asset on the UI thread on a phone)');
    expect(first, isNotEmpty);
    expect(reads, 1);
    tmp.deleteSync(recursive: true);
  }, skip: skipPg, timeout: const Timeout(Duration(minutes: 5)));

  test('nearestK on the world playground table', () {
    final t = RefTable.fromBytes(pg.readAsBytesSync());
    final restricted = restrictedPlaygroundRows(t);
    for (final (name, lat, lon) in [('Ruhr corner', 51.0, 7.0), ('Ruhr mid-cell', 51.45, 7.51), ('Moscow', 55.7558, 37.6173), ('Atlantic', 40.0, -40.0)]) {
      for (final k in [1, 5, 20]) {
        const n = 200;
        final sw = Stopwatch()..start();
        for (var i = 0; i < n; i++) {
          t.nearestK(lat + i * 1e-4, lon + i * 1e-4, k);
        }
        final us = sw.elapsedMicroseconds / n;
        print('$name nearestK k=$k: ${us.toStringAsFixed(0)} us');
      }
      const n = 50;
      final sw = Stopwatch()..start();
      for (var i = 0; i < n; i++) {
        PoiService.nearestRefs(PoiCategory.playground, t, lat + i * 1e-4, lon + i * 1e-4, 5,
            skip: (r) => isRestrictedExtra(r.extra));
      }
      print('$name nearestRefs public k=5 (restricted ${restricted.length}): '
          '${(sw.elapsedMicroseconds / n).toStringAsFixed(0)} us');
      sw.reset();
      for (var i = 0; i < n; i++) {
        PoiService.nearestRefs(PoiCategory.playground, t, lat + i * 1e-4, lon + i * 1e-4, 5, skipRows: restricted);
      }
      print('$name nearestRefs public k=5 via skipRows: ${(sw.elapsedMicroseconds / n).toStringAsFixed(0)} us');
    }
  }, skip: skipPg);
}

/// Longest gap (ms) between 1 ms ticks of a timer while [work] runs: how
/// long the calling isolate's event loop was blocked.
Future<int> maxEventLoopGapMs(Future<void> Function() work) async {
  var last = DateTime.now().microsecondsSinceEpoch, worst = 0;
  final tick = Timer.periodic(const Duration(milliseconds: 1), (_) {
    final now = DateTime.now().microsecondsSinceEpoch;
    if (now - last > worst) worst = now - last;
    last = now;
  });
  await work();
  final now = DateTime.now().microsecondsSinceEpoch;
  if (now - last > worst) worst = now - last;
  tick.cancel();
  return worst ~/ 1000;
}
