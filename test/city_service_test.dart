import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:qth_dashboard/models/city.dart';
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

  group('sliced parse (web) equals the one-shot parse', () {
    test('CityTsvParser == parseCityTsv on edge cases (CRLF, blanks, no final newline, UTF-8, short rows), any block size', () {
      for (final raw in [
        '',
        'name\tcountry\tlat\tlon',
        'name\tcountry\tlat\tlon\n',
        'h\r\nKraków\tPL\t50.06\t19.94\t800000\tEurope/Warsaw\r\n\r\n  \nŁódź\tPL\t51.77\t19.46\n',
        'h\nZürich\tCH\t47.37\t8.54\t400000\tEurope/Zurich', // no final newline
        'h\nbad\tPL\tx\t1\nshort\tPL\n\nP\tGR\t68.7\t-52.8\tPRT\tSMALL\t\t\t\t760.0\tFUEL|WATER\tCoastal\tCargo\tG\t2.6\t\t\n',
        'h\n\u{1F600}\tXX\t1\t2\n\xff\tYY\t3\t4\n',
      ]) {
        final bytes = Uint8List.fromList(utf8.encode(raw));
        final want = parseCityTsv(utf8.decode(bytes, allowMalformed: true));
        for (final block in [1, 5, 40, 32 * 1024]) {
          final p = CityTsvParser(bytes, blockBytes: block)..run();
          expect(p.cities.map(_fields).toList(), want.map(_fields).toList(), reason: '$block: $raw');
          expect(_gridFields(p.grid), _gridFields(CityService.buildGrid(want)), reason: '$block: $raw');
        }
      }
    });

    test('invalid UTF-8 bytes: same replacement characters as decoding the whole file', () {
      final bytes = Uint8List.fromList([
        ...utf8.encode('h\nA'), 0xC3, // truncated 2-byte sequence right before the tab
        ...utf8.encode('\tPL\t1\t2\nB\tPL\t3\t4'), 0xE2, 0x82, // truncated at the end of the file
      ]);
      final want = parseCityTsv(utf8.decode(bytes, allowMalformed: true));
      for (final block in [1, 3, 32 * 1024]) {
        expect((CityTsvParser(bytes, blockBytes: block)..run()).cities.map(_fields).toList(),
            want.map(_fields).toList());
      }
    });

    test('resumable: stopping after every check gives the same rows, grid and interned strings', () {
      final raw = StringBuffer('name\tcountry\tlat\tlon\tpopulation\ttimezone\n');
      for (var i = 0; i < 3000; i++) {
        raw.write('C$i\t${i.isEven ? 'PL' : 'DE'}\t${(i % 170) - 85}.5\t${(i % 350) - 175}.25\t$i\tEurope/Z${i % 7}\n');
      }
      final bytes = Uint8List.fromList(utf8.encode(raw.toString()));
      final once = CityTsvParser(bytes)..run();
      final stepped = CityTsvParser(bytes);
      var calls = 1;
      while (!stepped.run(() => true)) {
        calls++;
      }
      expect(calls, greaterThan(10), reason: 'yields every 256 lines');
      expect(stepped.cities.map(_fields).toList(), once.cities.map(_fields).toList());
      expect(_gridFields(stepped.grid), _gridFields(once.grid));
      expect(stepped.run(() => true), isTrue, reason: 'done stays done');
      expect(identical(stepped.cities[0].country, stepped.cities[2].country), isTrue);
      expect(identical(stepped.cities[0].timezone, stepped.cities[7].timezone), isTrue);
    });

    for (final asset in ['assets/cities.tsv', 'assets/cities_precise.tsv', 'assets/cities_detailed.tsv', 'assets/ports.tsv']) {
      test('$asset: sliced == one-shot == the old whole-text parse (every field, grid order, flat list)', () async {
        final f = File(asset);
        if (!f.existsSync()) return markTestSkipped('$asset not generated');
        final bytes = f.readAsBytesSync();
        final old = CityService.buildGrid(parseCityTsv(utf8.decode(bytes, allowMalformed: true)));
        final once = parseCityBytes(bytes);
        final sliced = await parseCityBytesSliced(bytes, sliceMs: 1);
        final want = _gridFields(old);
        expect(want, isNotEmpty);
        expect(_gridFields(once), want);
        expect(_gridFields(sliced), want);
        final flat = CityService.flattenGrid(old);
        final flatSliced = await CityService.flattenGridSliced(sliced, sliceMs: 0);
        expect(flatSliced.map(_fields).toList(), flat.map(_fields).toList());
        expect(() => flatSliced.add(flat.first), throwsUnsupportedError);
      });
    }

    test('sliced parse yields to the event loop (a timer fires before it finishes)', () async {
      final f = File('assets/cities_precise.tsv');
      if (!f.existsSync()) return markTestSkipped('cities_precise.tsv not generated');
      var ticks = 0;
      var done = false;
      void tick() {
        if (done) return;
        ticks++;
        Timer.run(tick);
      }
      Timer.run(tick);
      await parseCityBytesSliced(f.readAsBytesSync(), sliceMs: 1);
      done = true;
      expect(ticks, greaterThan(3));
    });
  });
}

/// Every field of [c], for equality checks.
List<Object> _fields(City c) => [
      c.name, c.country, c.lat, c.lon, c.population, c.timezone, c.portType, c.harbourSize, c.vhf, c.phone,
      c.callSign, c.wpiIndex, c.facilities, c.harborType, c.harborUse, c.shelter, c.tidalRangeM, c.channelDepthM,
      c.maxVesselLengthM, c.chart, c.navarea, c.publication, c.publicationLink, c.pilotage, c.entryRestrictions,
      c.firstPortEntry,
    ];

/// [grid] as (cell key, rows) in iteration order.
List<Object> _gridFields(Map<int, List<City>> grid) => [
      for (final e in grid.entries) [e.key, for (final c in e.value) _fields(c)],
    ];
