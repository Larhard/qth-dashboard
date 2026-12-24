// Start-up loading of the city / port lists (audit: every launch parsed all
// enabled lists, ~1 s CPU and +106 MB RSS for lists never shown). Only the
// dashboard's category loads at start; the others on demand (cycling, the
// map, Nearby). Real bundled lists, served through a counting asset handler.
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

  // One sequence: CityService / PoiService are process-wide singletons.
  test('start-up loads only the shown category (not even the large list); others on demand; no coarser fallback',
      () async {
    // Every category enabled (the default); the dashboard shows ports.
    await GetStorage().write('poi_current', PoiCategory.port.id);
    final cs = CityService.instance;
    final parses0 = CityService.parseCount;

    // main(): PoiService.init() right after.
    cs.startLazy();
    PoiService.instance.init();
    await cs.ensureMode(CityMode.port);
    await Future<void>.delayed(const Duration(milliseconds: 50)); // nothing else is queued behind
    expect(requested, ['assets/ports.tsv'], reason: 'no other list is parsed at start-up');
    expect(CityService.parseCount - parses0, 1);
    expect(PoiService.instance.hasData(PoiCategory.cityLarge), isTrue, reason: 'bundled: still cyclable');
    expect(PoiService.instance.isEnabled(PoiCategory.cityLocal), isTrue, reason: 'enabled, yet not preloaded');
    expect(PoiService.instance.hasData(PoiCategory.cityLocal), isTrue, reason: 'bundled: still cyclable');

    // The shown category answers once its list is in.
    final port = PoiService.instance.nearest(54.35, 18.65); // Gdańsk
    expect(port, isNotNull);
    expect(port!.category, PoiCategory.port);

    // Cycling (long-press) to a category starts loading its list at once.
    expect(PoiService.instance.cycle(), PoiCategory.cityLarge); // wraps; ref tables have no data here
    expect(PoiService.instance.cycle(), PoiCategory.cityRegional);
    for (var i = 0; i < 400 && !cs.availableModes.contains(CityMode.precise); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    expect(cs.availableModes, contains(CityMode.precise), reason: 'loaded without any lookup');
    expect(requested.where((k) => k == 'assets/cities_precise.tsv'), hasLength(1));

    // A category whose list is not loaded yet: nothing (never a large city
    // labelled as a local town, §5.4); the lookup starts its load.
    final rev = cs.revision.value;
    expect(PoiService.instance.nearestIn(PoiCategory.cityLocal, 52.23, 21.01), isNull);
    // Nearby (and the map, which awaits the same ensureMode) waits for it.
    final hits = await PoiService.instance.nearby(52.23, 21.01, [PoiCategory.cityLocal], perCategory: 3, maxItems: 3);
    expect(hits, hasLength(3));
    expect(hits.every((h) => h.category == PoiCategory.cityLocal), isTrue);
    expect(cs.revision.value, greaterThan(rev), reason: 'the dashboard re-queries on revision');
    expect(requested.where((k) => k == 'assets/cities_detailed.tsv'), hasLength(1), reason: 'one shared load');
    final town = PoiService.instance.nearestIn(PoiCategory.cityLocal, 52.23, 21.01);
    expect(town?.category, PoiCategory.cityLocal);
    expect(cs.allForMode(CityMode.detailed).contains(town!.city), isTrue, reason: 'from the local list itself');
  }, skip: skip, timeout: const Timeout(Duration(minutes: 2)));
}
