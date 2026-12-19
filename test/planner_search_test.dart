import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:qth_dashboard/models/city.dart';
import 'package:qth_dashboard/models/poi_category.dart';
import 'package:qth_dashboard/planner/planner_search.dart';
import 'package:qth_dashboard/refdata/ref_table.dart';

RefTable fakeTableFor(List<(String, String, double, double)> rows) => _table(rows);

RefTable _table(List<(String, String, double, double)> rows) => RefTable.fromColumns(
      [for (final r in rows) '${r.$1}\t${r.$2}\t${r.$3}\t${r.$4}\t1000\t4\t0\t'],
      Float64List.fromList([for (final r in rows) r.$3]),
      Float64List.fromList([for (final r in rows) r.$4]),
    );

void main() {
  group('parseLatLon', () {
    test('decimal pair with comma or space', () {
      expect(parseLatLon('50.06, 19.94'), (lat: 50.06, lon: 19.94));
      expect(parseLatLon('50.06 19.94'), (lat: 50.06, lon: 19.94));
      expect(parseLatLon('-33.9;18.4'), (lat: -33.9, lon: 18.4));
    });

    test('hemisphere letters as prefix or suffix, DDM / DMS', () {
      final a = parseLatLon('N50 03.600 E019 56.400')!;
      expect(a.lat, closeTo(50.06, 1e-9));
      expect(a.lon, closeTo(19.94, 1e-9));
      final b = parseLatLon("50°03.6'N 19°56.4'W")!;
      expect(b.lat, closeTo(50.06, 1e-9));
      expect(b.lon, closeTo(-19.94, 1e-9));
      final c = parseLatLon('S33 54 00 E18 25 00')!;
      expect(c.lat, closeTo(-33.9, 1e-9));
      expect(c.lon, closeTo(18.41667, 1e-4));
    });

    test('lon-first with letters is swapped', () {
      final r = parseLatLon('E19.94 N50.06')!;
      expect(r.lat, closeTo(50.06, 1e-9));
      expect(r.lon, closeTo(19.94, 1e-9));
    });

    test('rejects names, refs, out-of-range values', () {
      expect(parseLatLon('Turbacz'), isNull);
      expect(parseLatLon('SP/BZ-005'), isNull);
      expect(parseLatLon('news'), isNull);
      expect(parseLatLon('95, 10'), isNull);
      expect(parseLatLon('10, 190'), isNull);
      expect(parseLatLon('12'), isNull);
    });
  });

  group('locatorCenter', () {
    test('4, 6 and 8 characters, case-insensitive', () {
      final jo90 = locatorCenter('JO90')!;
      expect(jo90.lon, closeTo(19, 1e-9));
      expect(jo90.lat, closeTo(50.5, 1e-9));
      final kn09 = locatorCenter('kn09bn')!;
      expect(kn09.lon, closeTo(20 + 1 * 2 / 24 + 1 / 24, 1e-9));
      expect(kn09.lat, closeTo(49 + 13 / 24 + 1 / 48, 1e-9));
      final e8 = locatorCenter('JO90xa55')!;
      expect(e8.lat, greaterThan(50));
      expect(e8.lat, lessThan(50.05));
    });

    test('non-locators', () {
      expect(locatorCenter('JZ90'), isNull);
      expect(locatorCenter('JO9'), isNull);
      expect(locatorCenter('ab'), isNull); // lower-case 2 letters = a name search
      expect(locatorCenter('AB'), isNotNull);
    });
  });

  test('foldText strips diacritics', () {
    expect(foldText('Kępa Śląska'), 'kepa slaska');
    expect(foldText('Großglockner'), 'grossglockner');
    expect(foldText('ASCII'), 'ascii');
  });

  group('plannerSearch', () {
    final sota = _table([
      ('SP/BZ-005', 'Turbacz', 49.54278, 20.11139),
      ('SP/BZ-001', 'Babia Góra', 49.57306, 19.52944),
      ('OE/TI-001', 'Großglockner', 47.07444, 12.69444),
    ]);
    final gia = _table([('SOI/PK-001', 'Kępa', 54.1, 18.7)]);
    final cities = [
      const City(name: 'Kraków', country: 'PL', lat: 50.06, lon: 19.94),
      const City(name: 'Turku', country: 'FI', lat: 60.45, lon: 22.27),
    ];
    List<SearchResult> run(String q) => plannerSearch(q,
        tables: {PoiCategory.sota: sota, PoiCategory.gia: gia}, cities: {PoiCategory.cityLarge: cities});

    test('exact reference first, case-insensitive', () {
      final r = run('sp/bz-005');
      expect(r.first.hit!.ref!.ref, 'SP/BZ-005');
      expect(r.first.hit!.category, PoiCategory.sota);
      expect(r.first.lat, closeTo(49.54278, 1e-9));
    });

    test('reference prefix lists every match', () {
      final refs = run('SP/BZ').map((e) => e.hit!.ref!.ref).toList();
      expect(refs, containsAll(['SP/BZ-005', 'SP/BZ-001']));
      expect(refs, hasLength(2));
    });

    test('name prefix before substring, across tables and cities, accent-insensitive', () {
      final r = run('tur');
      expect(r.map((e) => e.hit!.name), ['Turbacz', 'Turku']);
      expect(run('kepa').single.hit!.ref!.ref, 'SOI/PK-001');
      expect(run('krakow').single.hit!.city!.name, 'Kraków');
      expect(run('gora').single.hit!.name, 'Babia Góra'); // substring
    });

    test('coordinates and locators come first', () {
      expect(run('49.5, 20.1').first.kind, SearchKind.coordinates);
      final loc = run('JO90');
      expect(loc.first.kind, SearchKind.locator);
      expect(loc.first.zoom, 8);
    });

    test('respects the limit; empty query → nothing', () {
      expect(plannerSearch('a', tables: {PoiCategory.sota: sota}), isEmpty);
      expect(plannerSearch('  '), isEmpty);
      expect(plannerSearch('SP', tables: {PoiCategory.sota: sota}, limit: 1), hasLength(1));
    });
  });

  test('prepareSearchKeys builds the same keys in chunks, once', () async {
    final rows = [for (var i = 0; i < 25; i++) ('X/${i.toString().padLeft(3, '0')}', 'Ńame $i', 1.0 * i, 2.0)];
    final t = fakeTableFor(rows);
    final f1 = prepareSearchKeys(t, chunk: 4);
    final f2 = prepareSearchKeys(t, chunk: 4);
    expect(identical(f1, f2), isTrue);
    await f1;
    expect(searchKeys(t), hasLength(25));
    expect(searchKeys(t)[3], 'x/003\tname 3');
    expect(plannerSearch('x/024', tables: {PoiCategory.sota: t}).single.hit!.ref!.ref, 'X/024');
  });
}
