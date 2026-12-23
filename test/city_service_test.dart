import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:qth_dashboard/models/poi_category.dart';
import 'package:qth_dashboard/planner/planner_data.dart';
import 'package:qth_dashboard/services/city_service.dart';

import 'planner_test_support.dart';

/// Asset requests seen by the bundle; [failing] assets answer "not found".
final requested = <String>[];
final failing = <String>{};

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() async {
    await initPlannerStorage();
    // Serve assets from the project folder so requests can be counted and
    // individual files made to fail.
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMessageHandler('flutter/assets',
        (msg) async {
      final key = Uri.decodeFull(utf8.decode(msg!.buffer.asUint8List(msg.offsetInBytes, msg.lengthInBytes)));
      requested.add(key);
      final f = File(key);
      if (failing.contains(key) || !f.existsSync()) return null;
      return ByteData.sublistView(Uint8List.fromList(f.readAsBytesSync()));
    });
  });

  // One sequence (the service is a process-wide singleton).
  test('loadMode loads only that mode; a failed load is retried; concurrent calls share one load', () async {
    final cs = CityService.instance;
    // Planner default chip: large cities only — the 16 MB of other lists stay untouched.
    final p = await ServicePlannerData().load(PoiCategory.cityLarge);
    expect(p, isNotNull);
    expect(p!.length, greaterThan(1000));
    expect(requested, ['assets/cities.tsv']);
    expect(cs.availableModes, [CityMode.large]);
    expect(cs.allForMode(CityMode.port), isEmpty);

    // Already loaded → no second request.
    expect(await cs.loadMode(CityMode.large), isTrue);
    expect(requested, ['assets/cities.tsv']);

    // A failure is reported and not remembered.
    if (!File('assets/ports.tsv').existsSync()) return markTestSkipped('ports.tsv not generated');
    failing.add('assets/ports.tsv');
    expect(await ServicePlannerData().load(PoiCategory.port), isNull);
    expect(cs.availableModes, [CityMode.large]);
    failing.clear();
    requested.clear();
    final both = await Future.wait([cs.loadMode(CityMode.port), cs.loadMode(CityMode.port)]);
    expect(both, [isTrue, isTrue]);
    expect(requested, ['assets/ports.tsv']); // one fetch for both callers
    expect(cs.availableModes, [CityMode.large, CityMode.port]);
    expect(cs.allForMode(CityMode.port), isNotEmpty);
    expect(requested.where((k) => k.contains('cities_')), isEmpty);
  });

  test('phone (load): only the large list at start-up; others lazily, in the background; missing ones drop out',
      () async {
    final cs = CityService.instance;
    requested.clear();
    await cs.load();
    expect(requested.where((k) => k.contains('cities_')), isEmpty, reason: 'nothing but large at start-up');
    // Not loaded yet, but bundled: counts as having data on the phone.
    expect(cs.hasModeData(CityMode.detailed), isTrue);
    expect(cs.availableModes, isNot(contains(CityMode.detailed)), reason: 'availableModes stays "loaded"');
    // A lookup starts the load; revision fires when it lands.
    final rev = cs.revision.value;
    expect(cs.allForMode(CityMode.precise), isEmpty);
    await cs.ensureMode(CityMode.precise);
    expect(cs.revision.value, greaterThan(rev));
    expect(cs.allForMode(CityMode.precise), isNotEmpty);
    expect(cs.nearestKForMode(52.23, 21.01, CityMode.precise, 3), hasLength(3));
    // A list that fails to load stops counting as available.
    failing.add('assets/cities_detailed.tsv');
    await cs.preload([CityMode.detailed]);
    expect(cs.hasModeData(CityMode.detailed), isFalse);
    failing.clear();
    expect(await cs.loadMode(CityMode.detailed), isTrue, reason: 'an explicit load retries');
    expect(cs.hasModeData(CityMode.detailed), isTrue);
  });

  test('parseCityTsv: city and port rows, repeated strings interned', () {
    const raw = 'name\tcountry\tlat\tlon\tpopulation\ttimezone\n'
        'A\tPL\t52.0\t21.0\t100\tEurope/Warsaw\n'
        'B\tPL\t50.0\t19.0\t200\tEurope/Warsaw\n'
        'bad\tPL\tx\t1\n'
        'P\tGR\t68.7\t-52.8\tPRT\tSMALL\t\t\t\t760.0\tFUEL|WATER\tCoastal\tCargo\tG\t2.6\n';
    final c = parseCityTsv(raw);
    expect([for (final x in c) x.name], ['A', 'B', 'P']);
    expect(c[0].population, 100);
    expect(identical(c[0].country, c[1].country), isTrue);
    expect(identical(c[0].timezone, c[1].timezone), isTrue);
    expect(c[2].portType, 'PRT');
    expect(c[2].tidalRangeM, 2.6);
    expect(c[2].timezone, '');
    final grid = parseCityBytes(Uint8List.fromList(utf8.encode(raw)));
    expect(grid.values.expand((l) => l).map((x) => x.name).toSet(), {'A', 'B', 'P'});
  });
}
