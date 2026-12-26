// The dashboard's optional second POI row (Settings → Dashboard, default
// off): e.g. the nearest town for "where am I" plus the nearest POTA park for
// a detour. Real bundled city / port lists through a counting asset handler
// (reference tables have no data in tests, so the rows cycle through places).
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_storage/get_storage.dart';
import 'package:qth_dashboard/models/poi_category.dart';
import 'package:qth_dashboard/services/city_service.dart';
import 'package:qth_dashboard/services/poi_service.dart';

import 'planner_test_support.dart';

final requested = <String>[];

Future<void> waitFor(bool Function() ok) async {
  for (var i = 0; i < 400 && !ok(); i++) {
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() async {
    await initPlannerStorage();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMessageHandler('flutter/assets',
        (msg) async {
      final key = Uri.decodeFull(utf8.decode(msg!.buffer.asUint8List(msg.offsetInBytes, msg.lengthInBytes)));
      requested.add(key);
      final f = File(key);
      if (!f.existsSync()) return null;
      return ByteData.sublistView(Uint8List.fromList(f.readAsBytesSync()));
    });
  });

  final lists = ['assets/cities.tsv', 'assets/cities_precise.tsv', 'assets/cities_detailed.tsv', 'assets/ports.tsv'];
  final skip = lists.every((p) => File(p).existsSync()) ? false : 'city / port lists not generated';

  group('pure rules (no data needed)', () {
    const l = PoiCategory.cityLocal, r = PoiCategory.cityRegional, p = PoiCategory.pota, x = PoiCategory.sota;
    test('secondOf: independent rows — the saved one while active, even the first row\'s', () {
      expect(PoiService.secondOf([l, r, p], l, p), p);
      expect(PoiService.secondOf([l, r, p], p, p), p, reason: 'the same as the first row is allowed');
      expect(PoiService.secondOf([l, r, p], l, null), r, reason: 'not chosen yet: another one than the first');
      expect(PoiService.secondOf([l, r, p], l, x), r, reason: 'saved one disabled / no data');
      expect(PoiService.secondOf([l], l, r), l, reason: 'only one active: that one');
      expect(PoiService.secondOf([], null, r), isNull);
    });
  });

  test('map / Nearby default selection: every active category but the playgrounds (memory)', () async {
    final poi = PoiService.instance;
    poi.init();
    await GetStorage().remove('poi_list_selection');
    final def = poi.defaultListSelection;
    expect(def, isNot(contains(PoiCategory.playground)));
    expect(def, {...poi.active}..remove(PoiCategory.playground));
    expect(poi.listSelection, def, reason: 'nothing saved yet');
    await poi.setListSelection({PoiCategory.playground});
    expect(poi.listSelection, {PoiCategory.playground}, reason: 'chosen: kept');
    await GetStorage().remove('poi_list_selection');
  });

  // One sequence: CityService / PoiService are process-wide singletons.
  test('second row: off by default; independent of the first; cycles, snaps, persists, preloads', () async {
    final store = GetStorage();
    await store.write('poi_current', PoiCategory.cityLocal.id);
    final cs = CityService.instance;
    final poi = PoiService.instance;
    cs.startLazy();
    poi.init();
    await cs.ensureMode(CityMode.detailed);
    await Future<void>.delayed(const Duration(milliseconds: 50));

    // Off by default: nothing extra shown or loaded.
    expect(poi.secondEnabled, isFalse);
    expect(poi.secondOrNull, isNull);
    expect(poi.nearestSecond(52.23, 21.01), isNull);
    expect(poi.cycleSecond(), isNull);
    expect(poi.dashboardCategories, {PoiCategory.cityLocal});
    expect(requested, ['assets/cities_detailed.tsv'], reason: 'no second list at start while off');

    // On: the first active category other than the first row's, loading at once.
    await poi.setSecondEnabled(true);
    expect(poi.secondOrNull, PoiCategory.cityLarge);
    expect(poi.dashboardCategories, {PoiCategory.cityLocal, PoiCategory.cityLarge});
    await waitFor(() => cs.availableModes.contains(CityMode.large));
    expect(cs.availableModes, contains(CityMode.large), reason: 'switching on starts the load');
    final town = poi.nearest(52.23, 21.01)!;
    final city = poi.nearestSecond(52.23, 21.01)!;
    expect(town.category, PoiCategory.cityLocal);
    expect(city.category, PoiCategory.cityLarge);

    // Long-press on the second row: every active category, the first row's
    // TOWN included (independent rows).
    final seen = <PoiCategory>[];
    for (var i = 0; i < 4; i++) {
      seen.add(poi.cycleSecond()!);
    }
    expect(seen, [PoiCategory.cityRegional, PoiCategory.cityLocal, PoiCategory.port, PoiCategory.cityLarge]);
    expect(poi.current, PoiCategory.cityLocal, reason: 'the first row is untouched');

    // Both rows on the same category: allowed, both keep it.
    expect(poi.cycleSecond(), PoiCategory.cityRegional);
    expect(poi.cycleSecond(), PoiCategory.cityLocal);
    expect(poi.secondOrNull, PoiCategory.cityLocal);
    expect(poi.dashboardCategories, {PoiCategory.cityLocal});
    expect(poi.nearestSecond(52.23, 21.01)!.label, poi.nearest(52.23, 21.01)!.label);
    // The first row cycling never moves the second.
    for (var i = 0; i < 4; i++) {
      poi.cycle();
      expect(poi.secondOrNull, PoiCategory.cityLocal);
    }
    expect(poi.current, PoiCategory.cityLocal);
    expect(poi.cycleSecond(), PoiCategory.port);
    expect(poi.cycleSecond(), PoiCategory.cityLarge);
    expect(poi.cycleSecond(), PoiCategory.cityRegional);

    // A disabled category is never shown in the second row.
    await poi.setEnabled(PoiCategory.cityRegional, false);
    expect(poi.secondOrNull, PoiCategory.cityLarge);
    await poi.setEnabled(PoiCategory.cityRegional, true);
    expect(poi.secondOrNull, PoiCategory.cityRegional);

    // Only one category active: both rows show it; nothing to cycle to.
    for (final c in PoiCategory.values) {
      if (c != PoiCategory.cityLocal) await poi.setEnabled(c, false);
    }
    expect(poi.secondOrNull, PoiCategory.cityLocal);
    expect(poi.cycleSecond(), isNull);
    for (final c in PoiCategory.values) {
      await poi.setEnabled(c, true);
    }

    // Persisted: a restart shows the same rows and preloads the second's list.
    expect(store.read<bool>('poi_second_on'), isTrue);
    expect(store.read<String>('poi_second'), PoiCategory.cityRegional.id);
    poi.init();
    expect(poi.secondEnabled, isTrue);
    expect(poi.secondOrNull, PoiCategory.cityRegional);
    // init() reads the store (not just keeps what is in memory).
    await store.write('poi_second', PoiCategory.port.id);
    poi.init();
    expect(poi.secondOrNull, PoiCategory.port);
    await store.write('poi_second_on', false);
    poi.init();
    expect(poi.secondEnabled, isFalse);
    expect(poi.secondOrNull, isNull);
    await store.write('poi_second_on', true);
    await store.write('poi_second', PoiCategory.cityRegional.id);
    poi.init();
    expect(poi.secondOrNull, PoiCategory.cityRegional);

    // Off again: the second row and its extra category go.
    await poi.setSecondEnabled(false);
    expect(poi.secondOrNull, isNull);
    expect(poi.dashboardCategories, {PoiCategory.cityLocal});
    expect(store.read<bool>('poi_second_on'), isFalse);
  }, skip: skip);
}
