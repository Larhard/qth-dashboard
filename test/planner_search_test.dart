import 'dart:math' as math;
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:qth_dashboard/models/city.dart';
import 'package:qth_dashboard/models/poi_category.dart';
import 'package:qth_dashboard/models/poi_user_data.dart';
import 'package:qth_dashboard/planner/planner_search.dart';
import 'package:qth_dashboard/refdata/playgrounds.dart';
import 'package:qth_dashboard/refdata/ref_table.dart';

RefTable fakeTableFor(List<(String, String, double, double)> rows) => _table(rows);

RefTable _table(List<(String, String, double, double)> rows) => RefTable.fromColumns(
      [for (final r in rows) '${r.$1}\t${r.$2}\t${r.$3}\t${r.$4}\t1000\t4\t0\t'],
      Float64List.fromList([for (final r in rows) r.$3]),
      Float64List.fromList([for (final r in rows) r.$4]),
    );

void main() {
  group('one-string search (2026-12-26)', () {
    final rnd = math.Random(11);
    const alphabet = 'abk/-0\t ąĉ中文é';
    String rndStr(int n) => String.fromCharCodes([for (var i = 0; i < n; i++) alphabet.codeUnitAt(rnd.nextInt(alphabet.length))]);

    test('Horspool finder = indexOf (incl. characters sharing a table slot)', () {
      // 'Ā' (0x100) and 'ā'... share the low byte with control / Latin-1 chars.
      final hay = '${rndStr(4000)}\u0100x\u0200y${rndStr(4000)}';
      for (var t = 0; t < 400; t++) {
        final needle = t % 50 == 0 ? '\u0100x' : rndStr(1 + rnd.nextInt(4));
        final f = KeyFinder(needle, horspool: true), g = KeyFinder(needle, horspool: false);
        for (final from in [0, 1, rnd.nextInt(hay.length), hay.length - 1, hay.length]) {
          expect(f.find(hay, from), hay.indexOf(needle, from), reason: '"$needle" from $from');
          expect(g.find(hay, from), hay.indexOf(needle, from));
        }
      }
    });

    test('same results as a key-by-key scan (buckets, order, caps)', () {
      // Codes and names that hold the needle in every position: code only
      // (not as a prefix), name only, both, exact.
      final rows = <(String, String, double, double)>[
        for (var i = 0; i < 1500; i++)
          ('${['SP', 'XKA', 'KA', 'OK'][i % 4]}/${['KA', 'BZ', 'AK'][i % 3]}-${i.toString().padLeft(3, '0')}',
              ['Kapusta', 'Babka', 'Rak', 'Góra ka', 'Kraków', ''][i % 6], 49.0 + i * 1e-3, 19.0 + i * 1e-3),
        ('KA', 'Exact', 50, 20),
      ];
      final t = _table(rows);
      final keys = searchKeys(t);
      List<String> expected(String needle, int cap) {
        final ex = <int>[], rp = <int>[], np = <int>[], ns = <int>[];
        for (var j = 0; j < keys.length; j++) {
          final k = keys[j], tab = k.indexOf('\t');
          if (ex.length >= cap) break;
          final List<int> b;
          if (tab == needle.length && k.startsWith(needle)) {
            b = ex;
          } else if (k.startsWith(needle) && needle.length <= tab) {
            b = rp;
          } else if (k.startsWith(needle, tab + 1)) {
            b = np;
          } else if (k.indexOf(needle, tab + 1) >= 0) {
            b = ns;
          } else {
            continue;
          }
          if (b.length < cap) b.add(j);
        }
        return [for (final j in [...ex, ...rp, ...np, ...ns].take(cap)) t.row(j).ref];
      }

      for (final q in ['ka', 'KA', 'ak', 'bz', 'rak', 'góra', 'zz', '-1', 'kapusta', 'sp/ka']) {
        for (final cap in [5, 30, 4000]) {
          final all = poiSearch(q, tables: {PoiCategory.sota: t}, limit: cap);
          // Locator / coordinate readings of the text come first and take slots.
          final other = all.where((r) => r.hit == null).length;
          final got = [for (final r in all) if (r.hit case final h?) h.ref!.ref];
          expect(got, expected(q.toLowerCase().replaceAll('ó', 'o'), cap).take(cap - other).toList(),
              reason: '"$q" cap $cap');
        }
      }
    });
  });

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

    test('notes are searchable (accent-insensitive); results show a snippet; no duplicates', () {
      final notes = PoiUserData()
        ..setNote(PoiCategory.sota, 'sp/bz-001', 'Parking przy schronisku na Markowych Szczawinach, '
            'then the yellow trail up')
        ..setNote(PoiCategory.cityRegional, poiPlaceId('Kraków', 50.06, 19.94), 'Meet Ania at the Rynek')
        ..setNote(PoiCategory.sota, 'SP/BZ-005', 'Turbacz hut — great soup')
        ..setNote(PoiCategory.pota, 'PL-0001', 'parking (table not loaded)');
      List<SearchResult> go(String q) => plannerSearch(q,
          tables: {PoiCategory.sota: sota, PoiCategory.gia: gia},
          cities: {PoiCategory.cityLarge: cities},
          notes: notes);
      final p = go('parking');
      expect(p.single.hit!.ref!.ref, 'SP/BZ-001');
      expect(p.single.subtitle, startsWith('SOTA · Note: Parking przy'));
      expect(p.single.subtitle, endsWith('…'));
      expect(go('szczawinach').single.subtitle, contains('…'));
      expect(go('rynek').single.hit!.city!.name, 'Kraków', reason: 'city notes are shared by all tiers');
      // Found by name already → not listed again for its note.
      expect(go('turbacz').where((r) => r.hit?.ref?.ref == 'SP/BZ-005'), hasLength(1));
      expect(go('soup').single.hit!.ref!.ref, 'SP/BZ-005');
      expect(plannerSearch('parking', tables: {PoiCategory.sota: sota}), isEmpty, reason: 'no notes passed');
    });

    test('note snippet', () {
      expect(noteSnippet('Short note', 'note'), 'Short note');
      expect(noteSnippet('a\nb  c', 'b'), 'a b c');
      final long = '${'x' * 40} needle ${'y' * 80}';
      final s = noteSnippet(long, 'needle');
      expect(s, startsWith('…'));
      expect(s, endsWith('…'));
      expect(s, contains('needle'));
    });

    test('coordinates and locators come first', () {
      expect(run('49.5, 20.1').first.kind, SearchKind.coordinates);
      final loc = run('JO90');
      expect(loc.first.kind, SearchKind.locator);
      expect(loc.first.zoom, 8);
      expect(loc.first.area!.precision, '2° × 1°');
      expect(loc.where((r) => r.kind == SearchKind.mgrs), isEmpty);
    });

    test('MGRS references are a result with the square they name', () {
      final r = run('34U DA 1 2').single;
      expect(r.kind, SearchKind.mgrs);
      expect(r.area!.precision, '10 km square');
      expect(r.subtitle, startsWith('MGRS 10 km square'));
      expect(run('34UDA').single.kind, SearchKind.mgrs);
      expect(run('49.5, 20.1').first.area!.precision, '±0.05°');
    });

    test('respects the limit; empty query → nothing', () {
      expect(plannerSearch('a', tables: {PoiCategory.sota: sota}), isEmpty);
      expect(plannerSearch('  '), isEmpty);
      expect(plannerSearch('SP', tables: {PoiCategory.sota: sota}, limit: 1), hasLength(1));
    });
  });

  test('prepareSearchKeys builds the same keys in time slices, once', () async {
    final rows = [for (var i = 0; i < 300; i++) ('X/${i.toString().padLeft(3, '0')}', 'Ńame $i', 1.0 * i, 2.0)];
    final t = fakeTableFor(rows);
    // sliceMs 0: yields at every check (every 64 rows) — several slices.
    final f1 = prepareSearchKeys(t, sliceMs: 0);
    final f2 = prepareSearchKeys(t, sliceMs: 0);
    expect(identical(f1, f2), isTrue);
    await f1;
    expect(searchKeys(t), hasLength(300));
    expect(searchKeys(t)[3], 'x/003\tname 3');
    expect(plannerSearch('x/024', tables: {PoiCategory.sota: t}).single.hit!.ref!.ref, 'X/024');
  });

  test('keys from raw bytes match the HamRef-based definition (ASCII and accented rows)', () {
    final rows = [
      ('SP/BZ-005', 'Turbacz', 49.5, 20.1),
      ('ll-0001', 'Lacul Herăstrău', 44.4, 26.0),
      ('OK/JC-001', 'Kępa Śląska Großglockner', 50.0, 15.0),
      ('ÄÖ/1', 'ÆØÅ œ', 60.0, 10.0),
      ('X-1', '', 1.0, 2.0),
      ('Y-2', 'MiXeD CaSe 123 !@#', 3.0, 4.0),
    ];
    final t = fakeTableFor(rows);
    final expected = [
      for (var i = 0; i < t.length; i++) '${t.row(i).ref.toLowerCase()}\t${foldText(t.row(i).name)}',
    ];
    expect(searchKeys(t), expected);
    expect(plannerSearch('herastrau', tables: {PoiCategory.sota: t}).single.hit!.ref!.ref, 'll-0001');
    expect(plannerSearch('LL-0001', tables: {PoiCategory.sota: t}).single.hit!.ref!.ref, 'll-0001');
  });

  test('sliced and one-shot key builds agree on a real table', () async {
    final f = File('assets/refs/sota.tsv');
    if (!f.existsSync()) return markTestSkipped('no bundled reference data');
    final bytes = f.readAsBytesSync();
    final a = RefTable.fromBytes(bytes), b = RefTable.fromBytes(bytes);
    await prepareSearchKeys(a, sliceMs: 1);
    final ka = searchKeys(a), kb = searchKeys(b);
    expect(ka.length, a.length);
    expect(ka, kb);
    // Spot-check against the HamRef-based definition.
    for (var i = 0; i < a.length; i += 997) {
      expect(ka[i], '${a.row(i).ref.toLowerCase()}\t${foldText(a.row(i).name)}');
    }
  });

  group('playgrounds (P2-8 / C2-8)', () {
    RefTable playgrounds() => RefTable.fromTsv(encodePlaygroundFile(DateTime.utc(2026, 12, 20), const [
          Playground(type: OsmType.node, osmId: 1, lat: 50, lon: 20), // unnamed
          Playground(type: OsmType.node, osmId: 2, name: 'Plac Zabaw Słoneczko', lat: 50.1, lon: 20),
          Playground(
              type: OsmType.way,
              osmId: 3,
              name: 'Słoneczko (osiedle)',
              lat: 50.2,
              lon: 20,
              flags: PlaygroundFlags(restricted: true)),
          Playground(type: OsmType.way, osmId: 4, lat: 50.3, lon: 20), // unnamed
        ]));

    test('unnamed playgrounds make no search keys; named ones map back to their rows', () {
      final t = playgrounds();
      final ix = searchKeyIndex(t, namedOnly: searchNamedOnly(PoiCategory.playground));
      expect(ix.keys, ['n2\tplac zabaw sloneczko', 'w3\tsloneczko (osiedle)']);
      expect([for (var j = 0; j < ix.keys.length; j++) ix.rowOf(j)], [1, 2]);
      expect(searchNamedOnly(PoiCategory.sota), isFalse);
      expect(searchKeys(t), hasLength(4), reason: 'the full key list is a separate cache');
    });

    test('the "Private" toggle: restricted playgrounds found only when shown', () async {
      final t = playgrounds();
      await prepareSearchKeys(t, namedOnly: true, sliceMs: 0);
      final shown = plannerSearch('sloneczko', tables: {PoiCategory.playground: t});
      expect([for (final r in shown) r.hit!.ref!.ref], ['w3', 'n2'], reason: 'name prefix before substring');
      final hidden = plannerSearch('sloneczko', tables: {PoiCategory.playground: t}, showRestricted: false);
      expect([for (final r in hidden) r.hit!.ref!.ref], ['n2']);
      expect(plannerSearch('n1', tables: {PoiCategory.playground: t}), isEmpty, reason: 'unnamed: not searchable');
    });

    test('a note on a restricted playground is found only when shown', () {
      final t = playgrounds();
      final notes = PoiUserData()
        ..setNote(PoiCategory.playground, 'W3', 'gate code 1234')
        ..setNote(PoiCategory.playground, 'N1', 'gate is broken');
      final shown = plannerSearch('gate', tables: {PoiCategory.playground: t}, notes: notes);
      expect({for (final r in shown) r.hit!.ref!.ref}, {'w3', 'n1'});
      final hidden = plannerSearch('gate', tables: {PoiCategory.playground: t}, notes: notes, showRestricted: false);
      expect([for (final r in hidden) r.hit!.ref!.ref], ['n1']);
    });
  });
  group('sliced search (audit E1): same results, progress, cancel, warm-up, key cache', () {
    final cities = [
      const City(name: 'Kraków', country: 'PL', lat: 50.06, lon: 19.94),
      const City(name: 'Turku', country: 'FI', lat: 60.45, lon: 22.27),
      const City(name: 'Montreal', country: 'CA', lat: 45.5, lon: -73.6),
      for (var i = 0; i < 700; i++) City(name: 'Mount Town $i', country: 'XX', lat: 10.0 + i / 100, lon: 20),
    ];
    // Big enough that sliceMs 0 yields many times (every 64 rows / 256 cities).
    Map<PoiCategory, RefTable> tables() => {
          PoiCategory.sota: _table([
            for (var i = 0; i < 900; i++) ('SP/BZ-${i.toString().padLeft(3, '0')}', 'Mount Peak $i', 49.0 + i / 1000, 20),
            ('SP/BZ-999', 'Turbacz', 49.54278, 20.11139),
          ]),
          PoiCategory.pota: _table([
            for (var i = 0; i < 500; i++) ('PL-${i.toString().padLeft(4, '0')}', 'Park Mountain $i', 50, 19 + i / 1000),
          ]),
          PoiCategory.gia: _table([('SOI/PK-001', 'Kępa', 54.1, 18.7)]),
        };
    final notes = PoiUserData()
      ..setNote(PoiCategory.sota, 'SP/BZ-010', 'mount parking here')
      ..setNote(PoiCategory.cityLarge, poiPlaceId('Turku', 60.45, 22.27), 'ferry to mount');
    const queries = ['Turbacz', 'SP/BZ-010', 'sp/bz', 'mount', 'park', 'kepa', 'turku', 'zzqqxx', '49.5, 20.1', 'JO90'];

    List<String> sig(List<SearchResult> r) => [for (final x in r) '${x.kind}|${x.title}|${x.subtitle}|${x.lat}|${x.lon}'];

    test('identical to the one-shot search, cold and warm, at any slice size', () async {
      for (final q in queries) {
        final expected = sig(poiSearch(q, tables: tables(), cities: {PoiCategory.cityLarge: [...cities]}, notes: notes));
        for (final sliceMs in [0, 1, 1000]) {
          // Fresh tables / city list: the key build runs inside the search.
          final t = tables();
          final c = {PoiCategory.cityLarge: [...cities]};
          final cold = await poiSearchSliced(q, tables: t, cities: c, notes: notes, sliceMs: sliceMs);
          expect(sig(cold), expected, reason: '"$q" cold, sliceMs $sliceMs');
          final warm = await poiSearchSliced(q, tables: t, cities: c, notes: notes, sliceMs: sliceMs);
          expect(sig(warm), expected, reason: '"$q" warm, sliceMs $sliceMs');
        }
      }
    });

    test('progress: one report per program, in order; the last one ranks what was found', () async {
      final reports = <(int, int, int)>[];
      List<SearchResult>? last;
      final r = await poiSearchSliced('mount',
          tables: tables(),
          cities: {PoiCategory.cityLarge: [...cities]},
          sliceMs: 0,
          onProgress: (p) {
            reports.add((p.done, p.total, p.results().length));
            last = p.results();
          });
      expect([for (final x in reports) x.$1], [1, 2, 3, 4]);
      expect(reports.every((x) => x.$2 == 4), isTrue);
      expect([for (final x in reports) x.$3], orderedEquals([...reports.map((x) => x.$3)]..sort()),
          reason: 'results only grow');
      expect(sig(last!), sig(r), reason: 'no notes passed: the last preview is the result');
      // A one-letter query scans nothing: no progress.
      var calls = 0;
      await poiSearchSliced('J', tables: tables(), onProgress: (_) => calls++);
      expect(calls, 0);
    });

    test('cancelled: an empty answer, stops between slices', () async {
      var asked = 0;
      final r = await poiSearchSliced('mount',
          tables: tables(), cities: {PoiCategory.cityLarge: [...cities]}, sliceMs: 0, cancelled: () => ++asked > 3);
      expect(r, isEmpty);
      expect(asked, 4);
    });

    test('warm-up builds every key list; a search meanwhile shares the build and agrees', () async {
      final t = tables();
      final c = {PoiCategory.cityLarge: [...cities]};
      final warm = warmSearchKeys(tables: t, cities: c, sliceMs: 0);
      final during = await poiSearchSliced('mount', tables: t, cities: c, sliceMs: 0);
      await warm;
      expect(sig(during), sig(poiSearch('mount', tables: tables(), cities: {PoiCategory.cityLarge: [...cities]})));
      final cityList = c[PoiCategory.cityLarge]!;
      expect(identical(cityKeys(cityList), cityKeys(cityList)), isTrue, reason: 'cached');
      expect(cityKeys(cityList).length, cityList.length);
      for (final e in t.entries) {
        final k1 = searchKeyIndex(e.value, namedOnly: searchNamedOnly(e.key));
        expect(k1.keys, hasLength(e.value.length));
        expect(identical(k1, searchKeyIndex(e.value, namedOnly: searchNamedOnly(e.key))), isTrue);
      }
    });

    test('a cancelled warm-up leaves no half keys; the next search builds them', () async {
      final t = tables();
      var n = 0;
      await warmSearchKeys(tables: t, sliceMs: 0, cancelled: () => ++n > 2);
      final r = await poiSearchSliced('turbacz', tables: t, sliceMs: 0);
      expect(r.single.hit!.ref!.ref, 'SP/BZ-999');
      expect(searchKeys(t[PoiCategory.sota]!), hasLength(901));
    });

    test('keys are per table / city list object: a replaced one is searched afresh', () async {
      final a = _table([('AA-1', 'Alpha', 1, 1)]);
      expect((await poiSearchSliced('alpha', tables: {PoiCategory.sota: a})).single.hit!.ref!.ref, 'AA-1');
      final b = _table([('BB-1', 'Beta', 1, 1)]);
      expect(await poiSearchSliced('alpha', tables: {PoiCategory.sota: b}), isEmpty);
      expect((await poiSearchSliced('beta', tables: {PoiCategory.sota: b})).single.hit!.ref!.ref, 'BB-1');
      final l1 = [const City(name: 'Gdańsk', country: 'PL', lat: 54.35, lon: 18.65)];
      final l2 = [const City(name: 'Gdynia', country: 'PL', lat: 54.5, lon: 18.53)];
      expect((await poiSearchSliced('gdansk', cities: {PoiCategory.cityLarge: l1})), hasLength(1));
      expect(await poiSearchSliced('gdansk', cities: {PoiCategory.cityLarge: l2}), isEmpty);
      expect(cityKeys(l2), ['gdynia']);
    });

    test('real tables: sliced (cold) = one-shot, several programs', () async {
      final names = {PoiCategory.sota: 'sota', PoiCategory.pota: 'pota', PoiCategory.wwff: 'wwff', PoiCategory.gma: 'gma'};
      final files = {for (final e in names.entries) e.key: File('assets/refs/${e.value}.tsv')};
      if (files.values.any((f) => !f.existsSync())) return markTestSkipped('no bundled reference data');
      final bytes = {for (final e in files.entries) e.key: e.value.readAsBytesSync()};
      Map<PoiCategory, RefTable> fresh() => {for (final e in bytes.entries) e.key: RefTable.fromBytes(e.value)};
      final oneShot = fresh();
      final sliced = fresh();
      for (final q in ['Turbacz', 'SP/TA-010', 'Mount', 'zzqqxx', 'park', 'SP-0']) {
        final a = sig(poiSearch(q, tables: oneShot));
        final b = sig(await poiSearchSliced(q, tables: sliced, sliceMs: 4));
        expect(b, a, reason: q);
        if (q != 'zzqqxx') expect(a, isNotEmpty, reason: q);
      }
    });
  });
}
