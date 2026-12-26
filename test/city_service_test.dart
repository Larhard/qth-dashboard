import 'dart:math' as math;
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:qth_dashboard/models/city.dart';
import 'package:qth_dashboard/models/poi_category.dart';
import 'package:qth_dashboard/refdata/city_binary.dart';
import 'package:qth_dashboard/utils/geo_utils.dart';
import 'package:qth_dashboard/planner/planner_data.dart';
import 'package:qth_dashboard/services/city_service.dart';

import 'planner_test_support.dart';

/// Asset requests seen by the bundle; [failing] assets answer "not found".
final requested = <String>[];
final failing = <String>{};

void main() {
  group('grid lookup: exact at any latitude and across ±180° (2026-12-26)', () {
    // Towns placed so that the old 55 km/° stop or the unwrapped columns
    // gave a wrong (farther) town: high north, and both sides of 180°.
    final rnd = math.Random(5);
    final towns = <City>[
      for (var i = 0; i < 600; i++)
        City(name: 't$i', country: 'XX', lat: -75 + rnd.nextDouble() * 155, lon: -180 + rnd.nextDouble() * 360,
            population: 1000, timezone: 'UTC'),
      const City(name: 'east', country: 'FJ', lat: -17.0, lon: 179.9, population: 1, timezone: 'UTC'),
      const City(name: 'west', country: 'FJ', lat: -17.0, lon: -179.95, population: 1, timezone: 'UTC'),
      const City(name: 'at180', country: 'FJ', lat: -16.5, lon: 180.0, population: 1, timezone: 'UTC'),
      const City(name: 'north1', country: 'NO', lat: 78.2, lon: 15.6, population: 1, timezone: 'UTC'),
      const City(name: 'north2', country: 'NO', lat: 78.9, lon: 11.9, population: 1, timezone: 'UTC'),
      const City(name: 'north3', country: 'RU', lat: 77.0, lon: 25.0, population: 1, timezone: 'UTC'),
    ];
    final grid = CityService.buildGrid(towns);
    List<String> brute(double lat, double lon, int k) =>
        ([...towns]..sort((a, b) => haversineKm(lat, lon, a.lat, a.lon).compareTo(haversineKm(lat, lon, b.lat, b.lon))))
            .take(k)
            .map((c) => c.name)
            .toList();

    test('nearest and nearestK = brute force', () {
      final queries = [
        (-17.0, -179.99), (-17.0, 179.99), (-16.6, -179.9), (78.5, 14.0), (77.5, 20.0), (72.0, -60.0),
        for (var q = 0; q < 200; q++) (-70 + rnd.nextDouble() * 145, -180 + rnd.nextDouble() * 360),
      ];
      for (final (lat, lon) in queries) {
        final want = brute(lat, lon, 4);
        final one = CityService.nearestInGrid(grid, lat, lon);
        expect(one!.city.name, want.first, reason: '($lat, $lon)');
        final k = CityService.nearestKInGrid(grid, lat, lon, 4).map((h) => h.city.name).toList();
        expect(k, want, reason: 'k ($lat, $lon)');
      }
      expect(CityService.nearestInGrid(grid, -17.0, -179.99)!.city.name, 'west');
      expect(CityService.nearestInGrid(grid, -16.5, -179.99)!.city.name, 'at180', reason: 'stored at 180° is found');
    });

    test('the box bound never exceeds the real distance to points outside the box', () {
      for (var q = 0; q < 300; q++) {
        final lat = -85 + rnd.nextDouble() * 170, lon = -180 + rnd.nextDouble() * 360;
        for (final ring in [0, 1, 3]) {
          final b = CityService.boxBoundKm(lat, lon, ring);
          final latBin = (lat / 3).floor(), lonBin = (lon / 3).floor();
          for (var t = 0; t < 40; t++) {
            final pLat = -89 + rnd.nextDouble() * 178, pLon = -180 + rnd.nextDouble() * 360;
            final dLatBin = (pLat / 3).floor() - latBin;
            var dLonBin = ((pLon / 3).floor() - lonBin) % 120;
            if (dLonBin > 60) dLonBin -= 120;
            if (dLatBin.abs() <= ring && dLonBin.abs() <= ring) continue; // inside
            expect(haversineKm(lat, lon, pLat, pLon), greaterThanOrEqualTo(b), reason: '($lat,$lon) r$ring → ($pLat,$pLon)');
          }
        }
      }
    });
  });

  group('lean towns (memory)', () {
    final pool = <String, String>{};
    String intern(String x) => pool[x] ??= x;
    test('a town row is a plain City; a port row a PortCity with every field', () {
      final town = cityFromTsvLine('Kraków\tPL\t50.06\t19.94\t800000\tEurope/Warsaw', intern)!;
      expect(town.runtimeType, City);
      expect((town.name, town.population, town.timezone, town.portType, town.tidalRangeM), ('Kraków', 800000, 'Europe/Warsaw', '', 0.0));
      final port = cityFromTsvLine(
          ['Hel', 'PL', '54.6', '18.8', 'HBR', 'S', '12;16', '+48 1', 'HEL', '123', 'FUEL', 'Coastal', 'Public', 'G', '0.1', '5', '60', 'PL-1', 'I', 'Pilot', 'http://x', 'Advisable', 'Ice', 'Y'].join('\t'),
          intern)!;
      expect(port, isA<PortCity>());
      expect([port.portType, port.harbourSize, port.vhf, port.phone, port.callSign, port.wpiIndex, port.facilities, port.harborType, port.harborUse, port.shelter, port.chart, port.navarea, port.publication, port.publicationLink, port.pilotage, port.entryRestrictions, port.firstPortEntry],
          ['HBR', 'S', '12;16', '+48 1', 'HEL', '123', 'FUEL', 'Coastal', 'Public', 'G', 'PL-1', 'I', 'Pilot', 'http://x', 'Advisable', 'Ice', 'Y']);
      expect((port.tidalRangeM, port.channelDepthM, port.maxVesselLengthM), (0.1, 5.0, 60.0));
      expect(port.hasPortComms && port.hasNavDetails, isTrue);

      // The binary copy (web cache) rebuilds the same kinds and values.
      final parts = encodeCityList([town, port])!;
      final bin = Uint8List.fromList([for (final p in parts) ...p]);
      final back = <City>[];
      final d = CityBinaryDecoder(bin, onCity: back.add);
      expect(d.ok, isTrue);
      d.run();
      expect(back[0].runtimeType, City);
      expect(back[1], isA<PortCity>());
      expect((back[1].vhf, back[1].firstPortEntry, back[1].channelDepthM), ('12;16', 'Y', 5.0));
      expect((back[0].name, back[0].lat, back[0].population), ('Kraków', 50.06, 800000));
    });
  });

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

  test('phone (startLazy): nothing read at start-up; lists lazily, in the background; missing ones drop out',
      () async {
    final cs = CityService.instance;
    requested.clear();
    cs.startLazy();
    expect(requested, isEmpty, reason: 'nothing is read at start-up');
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
