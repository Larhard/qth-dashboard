import 'package:flutter_test/flutter_test.dart';
import 'package:get_storage/get_storage.dart';
import 'package:qth_dashboard/config/tuning.dart';
import 'package:qth_dashboard/models/city.dart';
import 'package:qth_dashboard/models/poi_category.dart';
import 'package:qth_dashboard/models/poi_hit.dart';
import 'package:qth_dashboard/planner/planner_controller.dart';
import 'package:qth_dashboard/planner/planner_gpx.dart';
import 'package:qth_dashboard/services/gugik_tiles.dart';
import 'package:qth_dashboard/utils/gpx_utils.dart';

import 'planner_test_support.dart';

void main() {
  setUpAll(initPlannerStorage);
  setUp(() async {
    clearWaypoints();
    await GetStorage().remove(PlannerController.enabledKey);
    await GetStorage().remove(PlannerController.tilesKey);
    await GetStorage().remove(PlannerController.viewKey);
    await GetStorage().remove(PlannerController.barKey);
  });

  final sota = fakeTable([('SP/BZ-005', 'Turbacz', 49.54278, 20.11139)]);
  final pota = fakeTable([('PL-0001', 'Park', 50.0, 20.0), ('PL-0002', 'Park 2', 51.0, 21.0)]);
  final gma = fakeTable([('GMA/1', 'Hill', 48.0, 18.0)]);
  final cities = [const City(name: 'Kraków', country: 'PL', lat: 50.06, lon: 19.94)];

  FakePlannerData data() => FakePlannerData(
        tables: {PoiCategory.sota: sota, PoiCategory.pota: pota, PoiCategory.gma: gma},
        cities: {PoiCategory.cityLarge: cities},
      );

  group('categories (multi-select)', () {
    test('default planning set is enabled and loaded in the background, one by one', () async {
      final d = data();
      final c = PlannerController(data: d);
      // WWFF is in the default set but has no data in this build → skipped.
      expect(c.isEnabled(PoiCategory.sota), isTrue);
      expect(c.isEnabled(PoiCategory.pota), isTrue);
      expect(c.isEnabled(PoiCategory.cityLarge), isTrue);
      expect(c.isEnabled(PoiCategory.gma), isFalse);
      expect(c.anyLoading, isTrue);
      await c.idle;
      expect(c.anyLoading, isFalse);
      expect(d.loads, [PoiCategory.cityLarge, PoiCategory.sota, PoiCategory.pota]);
      expect(c.pointCount(PoiCategory.pota), 2);
      // Several categories visible at once; places drawn under programs.
      expect(c.sources.map((s) => s.category), [PoiCategory.cityLarge, PoiCategory.sota, PoiCategory.pota]);
    });

    test('the cheapest pending category loads first (reference lists before TOWN and playgrounds)', () async {
      await GetStorage().write(PlannerController.enabledKey,
          [PoiCategory.cityLocal.id, PoiCategory.cityLarge.id, PoiCategory.sota.id, PoiCategory.playground.id, PoiCategory.pota.id]);
      final d = FakePlannerData(tables: {
        PoiCategory.sota: sota,
        PoiCategory.pota: pota,
        PoiCategory.playground: gma,
      }, cities: {
        PoiCategory.cityLarge: cities,
        PoiCategory.cityLocal: cities,
      });
      final c = PlannerController(data: d);
      await c.idle;
      expect(d.loads, [PoiCategory.cityLarge, PoiCategory.sota, PoiCategory.pota, PoiCategory.cityLocal, PoiCategory.playground]);
      expect(d.prefetches.toSet(), d.loads.toSet(), reason: 'every load had its reads started first');
      for (final c in d.loads) {
        expect(d.prefetches.indexOf(c), lessThan(d.prefetches.length), reason: '$c prefetched');
      }
      // Reads run ahead of the queue, but only a few at once (each holds its
      // file until its turn — memory on phone browsers).
      expect(d.maxHeldAhead, PlannerController.prefetchAhead + 1, reason: 'the one loading + those ahead');
      expect(d.prefetches.take(PlannerController.prefetchAhead), isNot(contains(PoiCategory.playground)),
          reason: 'the biggest one is read last, not up front');
    });

    test('selection persists; disabling frees the data', () async {
      final c = PlannerController(data: data());
      await c.idle;
      c.setEnabled(PoiCategory.gma, true);
      c.setEnabled(PoiCategory.sota, false);
      await c.idle;
      expect(c.sources.map((s) => s.category), [PoiCategory.cityLarge, PoiCategory.gma, PoiCategory.pota]);

      final d2 = data();
      final again = PlannerController(data: d2);
      expect(again.isEnabled(PoiCategory.gma), isTrue);
      expect(again.isEnabled(PoiCategory.sota), isFalse);
      await again.idle;
      expect(d2.loads, isNot(contains(PoiCategory.sota)));
    });

    test('a chip switched off while queued is not kept', () async {
      final d = data();
      final c = PlannerController(data: d);
      c.setEnabled(PoiCategory.pota, false); // still queued
      await c.idle;
      expect(c.pointCount(PoiCategory.pota), 0);
      expect(c.isLoading(PoiCategory.pota), isFalse);
      expect(d.loads, isNot(contains(PoiCategory.pota)));
    });

    test('S14: the world playground table is fetched only when its chip is switched on, as one source', () async {
      final world = fakeTable([
        ('n1', '', 52.2, 21.0), // Europe
        ('n2', '', 40.7, -74.0), // North America
        ('n3', '', -33.9, 151.2), // Oceania
        ('n4', '', -1.3, 36.8), // Africa
      ]);
      final d = FakePlannerData(tables: {PoiCategory.sota: sota, PoiCategory.playground: world});
      final c = PlannerController(data: d);
      await c.idle;
      expect(d.loads, isNot(contains(PoiCategory.playground)), reason: 'nothing new at start-up');
      c.setEnabled(PoiCategory.playground, true);
      await c.idle;
      expect(d.loads.where((x) => x == PoiCategory.playground), hasLength(1));
      expect(c.pointCount(PoiCategory.playground), 4);
      expect(c.sources.where((s) => s.category == PoiCategory.playground), hasLength(1));
    });

    test('a category without rows is marked empty', () async {
      final d = FakePlannerData(tables: {PoiCategory.sota: fakeTable([])});
      final c = PlannerController(data: d);
      await c.idle;
      expect(c.isEmpty(PoiCategory.sota), isTrue);
      expect(c.sources, isEmpty);
    });

    test('tiles choice persists; online tiles hide the basemap', () {
      final c = PlannerController(data: data());
      expect(c.tiles, PlannerTiles.osm);
      expect(c.tiles.showBasemap, isFalse);
      c.setTiles(PlannerTiles.basemap);
      expect(PlannerController(data: data()).tiles, PlannerTiles.basemap);
      expect(PlannerTiles.basemap.showBasemap, isTrue);
      expect(PlannerTiles.topo.tiles.attribution, contains('OpenTopoMap'));
    });

    test('GUGiK aerial photo: persisted, attributed, basemap kept underneath', () {
      final c = PlannerController(data: data());
      c.setTiles(PlannerTiles.ortho);
      expect(GetStorage().read<String>(PlannerController.tilesKey), 'ortho');
      final again = PlannerController(data: data());
      expect(again.tiles, PlannerTiles.ortho);
      expect(again.tiles.tiles, GugikOrtho.tiles);
      expect(again.tiles.tiles.attribution, GugikOrtho.attribution);
      // Outside Poland the server sends no image → the basemap shows through.
      expect(PlannerTiles.ortho.showBasemap, isTrue);
      expect(PlannerTiles.ortho.label, 'Poland – aerial photo (GUGiK)');
      expect(PlannerTiles.ortho.shortLabel.length, lessThan(PlannerTiles.ortho.label.length));
      expect(PlannerTiles.osm.shortLabel, PlannerTiles.osm.label);
    });
  });

  group('waypoints', () {
    test('add, add POI (deduplicated), rename, move, reorder, target, delete', () {
      final c = PlannerController(data: data());
      final a = c.addWaypoint(50, 20);
      expect(a.name, startsWith('WPT'));
      expect(c.selectedWaypointId, a.id);

      final hit = PoiHit.ref(PoiCategory.sota, sota.row(0), 0, 0);
      final b = c.addPoi(hit);
      expect(b.name, 'SP/BZ-005 Turbacz');
      expect(c.addPoi(hit).id, b.id);
      expect(c.waypoints, hasLength(2));

      c.rename(a.id, 'Camp');
      c.moveWaypoint(a.id, 51.5, 21.5);
      final moved = c.waypoints.firstWhere((w) => w.id == a.id);
      expect((moved.name, moved.lat, moved.lon), ('Camp', 51.5, 21.5));

      expect(c.waypoints.first.id, b.id); // newest first
      c.reorder(0, 1);
      expect(c.waypoints.first.id, a.id);

      c.toggleActive(b.id);
      expect(c.activeId, b.id);
      c.toggleActive(b.id);
      expect(c.activeId, isNull);

      c.remove(a.id);
      expect(c.waypoints.map((w) => w.id), [b.id]);
      expect(c.selectedWaypointId, isNot(a.id));
    });

    test('GPX save → open round-trip uses the phone format and duplicate rules', () {
      final c = PlannerController(data: data());
      c.addWaypoint(49.54278, 20.11139, name: 'SP/BZ-005 Turbacz');
      c.addWaypoint(50.061430, 19.936580, name: 'Kraków & <Wawel>');
      final gpx = c.exportGpx();
      expect(gpx, contains('creator="QTH Dashboard"'));
      expect(GpxUtils.parse(gpx).map((w) => w.name), ['Kraków & <Wawel>', 'SP/BZ-005 Turbacz']);

      // Re-opening the same file adds nothing (exact duplicates)…
      expect(c.importGpx(gpx), (added: 0, skipped: 2, renamed: 0));

      // …into an empty planner it restores every point.
      clearWaypoints();
      final r = c.importGpx(gpx);
      expect(r.added, 2);
      final names = {for (final w in c.waypoints) w.name: w};
      expect(names['Kraków & <Wawel>']!.lat, closeTo(50.06143, 1e-6));
      expect(names['SP/BZ-005 Turbacz']!.lon, closeTo(20.11139, 1e-6));
    });

    test('bad GPX throws (the screen shows a message)', () {
      final c = PlannerController(data: data());
      expect(() => c.importGpx('<gpx'), throwsA(anything));
    });

    test('GPX file name', () {
      expect(gpxFileName(DateTime(2026, 3, 7)), 'qth_plan_20260307.gpx');
    });
  });

  group('map view (restored on reopen)', () {
    test('decode validates and wraps', () {
      expect(decodePlannerView({'lat': 49.5, 'lon': 20.1, 'zoom': 11}), (lat: 49.5, lon: 20.1, zoom: 11.0));
      expect(decodePlannerView({'lat': 10, 'lon': 190, 'zoom': 5})!.lon, closeTo(-170, 1e-9));
      expect(decodePlannerView(null), isNull);
      expect(decodePlannerView('x'), isNull);
      expect(decodePlannerView({'lat': 95, 'lon': 0, 'zoom': 5}), isNull);
      expect(decodePlannerView({'lat': 0, 'lon': 0, 'zoom': 40}), isNull);
      expect(decodePlannerView({'lat': double.nan, 'lon': 0, 'zoom': 5}), isNull);
      expect(decodePlannerView({'lat': '1', 'lon': 0, 'zoom': 5}), isNull);
    });

    test('nothing saved → default view', () {
      expect(PlannerController(data: data()).initialView, defaultPlannerView);
    });

    // testWidgets runs in a fake-async zone: tester.pump advances a fake
    // clock, so the debounce timer is exercised exactly, without real waits.
    testWidgets('camera changes are saved once, after the camera settles (no write during the pan)',
        (tester) async {
      final store = _CountingStore();
      final c = PlannerController(data: data(), store: store);
      for (var i = 0; i < 10; i++) {
        c.viewChanged(49 + i / 100, 20, 9); // a pan: one call per frame
        await tester.pump(const Duration(milliseconds: 16));
      }
      expect(store.viewWrites, 0); // still moving
      // The last move was 16 ms ago; the write is due cameraSaveDelayMs after it.
      await tester.pump(const Duration(milliseconds: PlannerTuning.cameraSaveDelayMs - 16 - 1));
      expect(store.viewWrites, 0);
      await tester.pump(const Duration(milliseconds: 1));
      expect(store.viewWrites, 1);
      await tester.pump(const Duration(seconds: 10));
      expect(store.viewWrites, 1); // exactly one, no repeats
      expect(PlannerController(data: data(), store: store).initialView, (lat: 49.09, lon: 20.0, zoom: 9.0));
      c.dispose(); // nothing pending → no extra write
      expect(store.viewWrites, 1);
      await tester.pump(const Duration(seconds: 1)); // let queued category loads finish
    });

    test('dispose flushes a pending view; invalid views are not saved', () {
      final c = PlannerController(data: data());
      c.viewChanged(54.4, 18.6, 12);
      c.dispose();
      expect(PlannerController(data: data()).initialView, (lat: 54.4, lon: 18.6, zoom: 12.0));
      final d = PlannerController(data: data());
      d.viewChanged(0, 0, 99);
      d.flushView();
      expect(PlannerController(data: data()).initialView.zoom, 12.0);
    });
  });

  group('bar programs', () {
    test('default: every program pinned in program order (nothing changes until customised)', () {
      final c = PlannerController(data: data());
      expect(c.barCustomised, isFalse);
      expect(c.barCategories, c.categories);
      expect(c.pinnedCategories, c.categories);
    });

    test('pin / unpin / reorder; on-but-unpinned programs emerge after the pinned ones (program order); persisted',
        () async {
      final c = PlannerController(data: data());
      c.setEnabledSet({});
      for (final cat in [...c.categories]) {
        c.setPinned(cat, false);
      }
      expect(c.barCategories, isEmpty);
      c.setPinned(PoiCategory.pota, true);
      c.setPinned(PoiCategory.sota, true);
      expect(c.barCategories, [PoiCategory.sota, PoiCategory.pota], reason: 'a new pin takes its program-order place');
      c.movePinned(PoiCategory.sota, 1);
      expect(c.barCategories, [PoiCategory.pota, PoiCategory.sota]);
      c.movePinned(PoiCategory.sota, -5);
      expect(c.barCategories, [PoiCategory.sota, PoiCategory.pota], reason: 'clamped');
      // On by another route: emerges after the pinned ones; off: gone.
      c.setEnabled(PoiCategory.gma, true);
      c.setEnabled(PoiCategory.cityLarge, true);
      expect(c.pinnedCategories, [PoiCategory.sota, PoiCategory.pota], reason: 'going on never touches the pins');
      expect(c.emergedCategories, [PoiCategory.cityLarge, PoiCategory.gma], reason: 'emerged in program order');
      expect(c.barCategories, [PoiCategory.sota, PoiCategory.pota, PoiCategory.cityLarge, PoiCategory.gma]);
      c.setEnabled(PoiCategory.cityLarge, false);
      expect(c.emergedCategories, [PoiCategory.gma]);
      // Pinning an emerged one: its program-order place among the pins
      // (GMA comes before POTA), permanent (stays when off).
      c.setPinned(PoiCategory.gma, true);
      expect(c.pinnedCategories, [PoiCategory.sota, PoiCategory.gma, PoiCategory.pota]);
      c.setEnabled(PoiCategory.gma, false);
      expect(c.barCategories, [PoiCategory.sota, PoiCategory.gma, PoiCategory.pota]);
      c.setPinned(PoiCategory.cityLarge, true);
      expect(c.pinnedCategories.first, PoiCategory.cityLarge, reason: 'first in program order: goes first');
      c.setPinned(PoiCategory.cityLarge, false);
      // A reload reads the bar back.
      final again = PlannerController(data: data());
      expect(again.pinnedCategories, [PoiCategory.sota, PoiCategory.gma, PoiCategory.pota]);
      again.resetBar();
      expect(again.barCategories, again.categories);
      expect(GetStorage().read(PlannerController.barKey), isNull);
    });
  });
}

/// In-memory GetStorage that records writes.
class _CountingStore implements GetStorage {
  final _m = <String, dynamic>{};
  final writes = <String>[];
  int get viewWrites => writes.where((k) => k == PlannerController.viewKey).length;

  @override
  T? read<T>(String key) => _m[key] as T?;

  @override
  Future<void> write(String key, dynamic value) async {
    writes.add(key);
    _m[key] = value;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
