import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:qth_dashboard/models/ham_ref.dart';
import 'package:qth_dashboard/models/poi_category.dart';
import 'package:qth_dashboard/refdata/activation_rules.dart' as rules;
import 'package:qth_dashboard/refdata/playground_packs.dart';
import 'package:qth_dashboard/refdata/playgrounds.dart';
import 'package:qth_dashboard/refdata/ref_links.dart';
import 'package:qth_dashboard/refdata/ref_table.dart';
import 'package:qth_dashboard/theme/palette.dart';

void main() {
  group('restricted access', () {
    test('private-like values are restricted, public ones are not', () {
      for (final v in ['private', 'no', 'customers', 'Residents', 'members', 'private;customers']) {
        expect(isRestrictedAccess(v), isTrue, reason: v);
      }
      for (final v in [null, '', 'yes', 'permissive', 'public', 'destination', 'yes;customers']) {
        expect(isRestrictedAccess(v), isFalse, reason: '$v');
      }
    });

    test('flag survives the row round trip and is exposed as isRestricted', () {
      final p = Playground(
          type: OsmType.way,
          osmId: 42,
          lat: 50.1,
          lon: 19.9,
          flags: PlaygroundFlags.fromTags(access: 'customers'));
      expect(p.isRestricted, isTrue);
      final back = Playground.fromHamRef(HamRef.fromTsv(p.toRow())!)!;
      expect(back.isRestricted, isTrue);
      expect(back, p);
    });
  });

  group('flags', () {
    test('from tags', () {
      final f = PlaygroundFlags.fromTags(
          access: 'yes', minAge: '3 years', maxAge: '12', fee: 'yes', wheelchair: 'designated');
      expect(f, const PlaygroundFlags(minAge: 3, maxAge: 12, fee: true, wheelchair: 'yes'));
      expect(f.encode(), 'a3-12,F,W');
      expect(f.agesLabel, '3–12 y');
    });

    test('absurd or missing ages are dropped; one-sided ranges kept', () {
      expect(PlaygroundFlags.fromTags(minAge: '99').minAge, isNull);
      expect(PlaygroundFlags.fromTags(minAge: 'small').minAge, isNull);
      final f = PlaygroundFlags.fromTags(maxAge: '14+');
      expect(f.encode(), 'a-14');
      expect(PlaygroundFlags.decode('a-14'), f);
      expect(PlaygroundFlags.decode('a6-'), const PlaygroundFlags(minAge: 6));
      expect(const PlaygroundFlags(minAge: 6).agesLabel, 'from 6 y');
    });

    test('every flag round-trips', () {
      for (final f in const [
        PlaygroundFlags.none,
        PlaygroundFlags(restricted: true),
        PlaygroundFlags(restricted: true, minAge: 1, maxAge: 6, fee: true, wheelchair: 'limited'),
        PlaygroundFlags(wheelchair: 'no'),
      ]) {
        expect(PlaygroundFlags.decode(f.encode()), f, reason: f.encode());
      }
      expect(PlaygroundFlags.none.isEmpty, isTrue);
      expect(PlaygroundFlags.fromTags(fee: 'no').fee, isFalse);
      expect(PlaygroundFlags.fromTags(wheelchair: 'bad').wheelchair, isNull);
    });
  });

  group('file format', () {
    final rows = [
      Playground(type: OsmType.way, osmId: 20, name: 'Plac\tzabaw', lat: 52.2, lon: 21.0),
      const Playground(type: OsmType.node, osmId: 7, lat: -33.86785, lon: 151.20732),
      Playground(
          type: OsmType.relation, osmId: 3, lat: 50.06143, lon: 19.93658, flags: PlaygroundFlags.fromTags(access: 'private')),
      const Playground(type: OsmType.node, osmId: 7, lat: -33.86785, lon: 151.20732), // duplicate
      const Playground(type: OsmType.node, osmId: 8, lat: 0, lon: 0), // "unknown" position
    ];

    test('compact rows: no trailing columns without flags, 5 decimals trimmed', () {
      expect(rows[0].toRow(), 'w20\tPlac zabaw\t52.2\t21');
      expect(rows[1].toRow(), 'n7\t\t-33.86785\t151.20732');
      expect(rows[2].toRow(), 'r3\t\t50.06143\t19.93658\t\t\t\tR');
      expect(formatCoord(-0.000001), '0');
      expect(formatCoord(12.345678), '12.34568');
    });

    test('encode: header, de-duplicated, sorted node/way/relation, invalid dropped', () {
      final text = encodePlaygroundFile(DateTime.utc(2026, 12, 20), rows);
      final lines = const LineSplitter().convert(text);
      expect(lines.first, '#qthrefs\t1\tplayground\t2026-12-20\t3');
      expect(lines.skip(1).map((l) => l.split('\t').first), ['n7', 'w20', 'r3']);
      expect(decodePlaygroundFile(text).map((p) => p.ref), ['n7', 'w20', 'r3']);
    });

    test('RefTable loads the compact file and finds the nearest', () {
      final t = RefTable.fromTsv(encodePlaygroundFile(DateTime.utc(2026, 12, 20), rows));
      expect(t.length, 3);
      expect(t.header!.categoryId, 'playground');
      final h = t.nearest(50.06, 19.94)!;
      final p = Playground.fromHamRef(t.row(h.index))!;
      expect(p.ref, 'r3');
      expect(p.isRestricted, isTrue);
      expect(t.row(t.nearest(52.2, 21.0)!.index).name, 'Plac zabaw');
    });

    test('parseRef', () {
      expect(Playground.parseRef('w456'), (type: OsmType.way, id: 456));
      expect(Playground.parseRef('x1'), isNull);
      expect(Playground.parseRef('n'), isNull);
      expect(Playground.parseRef('n-5'), isNull);
    });
  });

  group('Overpass', () {
    test('CSV (out center) parse', () {
      const body = 'node\t1\t50.1234567\t19.1\t\t\t\t\t\t\n'
          'way\t2\t50.2\t19.2\tPark Jordana\tcustomers\t3\t10\tno\tyes\n'
          'relation\t3\tbad\t19\t\t\t\t\t\t\n'
          'area\t4\t1\t1\n';
      final p = parseOverpassCsv(body);
      expect(p.map((e) => e.ref), ['n1', 'w2']);
      expect(p[0].lat, 50.12346);
      expect(p[1].name, 'Park Jordana');
      expect(p[1].flags, const PlaygroundFlags(restricted: true, minAge: 3, maxAge: 10, wheelchair: 'yes'));
    });

    test('JSON (out center tags) parse', () {
      final body = jsonEncode({
        'version': 0.6,
        'elements': [
          {'type': 'node', 'id': 1, 'lat': 50.0, 'lon': 19.0, 'tags': {'leisure': 'playground', 'name': 'A'}},
          {
            'type': 'way',
            'id': 2,
            'center': {'lat': 50.1, 'lon': 19.1},
            'tags': {'leisure': 'playground', 'access': 'private', 'min_age': '2'}
          },
          {'type': 'way', 'id': 3, 'tags': {'leisure': 'playground'}}, // no position
          {'type': 'node', 'id': 4, 'lat': 1, 'lon': 1, 'tags': {'leisure': 'park'}},
        ],
      });
      final p = parseOverpassJson(body);
      expect(p.map((e) => e.ref), ['n1', 'w2']);
      expect(p[1].isRestricted, isTrue);
      expect(p[1].flags.minAge, 2);
      expect(() => parseOverpassJson('<html>busy</html>'), throwsFormatException);
      expect(() => parseOverpassJson('{"elements":[],"remark":"runtime error: Query timed out"}'),
          throwsFormatException);
    });

    test('error answers are recognised even with HTTP 200', () {
      expect(isOverpassErrorBody('<?xml version="1.0"?><html>runtime error: open64</html>'), isTrue);
      expect(isOverpassErrorBody('# 502 Gateway Timeout\n\nThis Overpass API server is at capacity'), isTrue);
      expect(isOverpassErrorBody('node\t1\t50\t19\n'), isFalse);
      expect(isOverpassErrorBody('{"version":0.6,"elements":[]}'), isFalse);
    });

    test('queries', () {
      expect(overpassAreaCsvQuery('PL'), contains('area["ISO3166-1"="PL"]'));
      expect(overpassAreaCsvQuery('US-CA'), contains('area["ISO3166-2"="US-CA"]'));
      expect(overpassAreaCsvQuery('PL'), contains('out center'));
      final q = overpassBboxJsonQuery(50, 19.9, 50.1, 20, timeoutS: 25);
      expect(q, '[out:json][timeout:25];nwr[leisure=playground](50,19.9,50.1,20);out center tags qt;');
    });
  });

  test('osmium GeoJSON features: bbox centre, non-playgrounds skipped', () {
    final way = jsonEncode({
      'type': 'Feature',
      'geometry': {
        'type': 'Polygon',
        'coordinates': [
          [[19.0, 50.0], [19.002, 50.0], [19.002, 50.001], [19.0, 50.001], [19.0, 50.0]]
        ]
      },
      'properties': {'@type': 'way', '@id': 99, 'leisure': 'playground', 'access': 'no'},
    });
    final p = playgroundFromGeoJsonFeature('\u001e$way')!;
    expect(p.ref, 'w99');
    expect(p.lat, 50.0005);
    expect(p.lon, 19.001);
    expect(p.isRestricted, isTrue);
    final gate = jsonEncode({
      'type': 'Feature',
      'geometry': {'type': 'Point', 'coordinates': [6.1, 49.6]},
      'properties': {'@type': 'node', '@id': 1, 'barrier': 'gate'},
    });
    expect(playgroundFromGeoJsonFeature(gate), isNull);
    expect(playgroundFromGeoJsonFeature('not json'), isNull);
  });

  group('category', () {
    test('registered as an amenity with tag, label and a table', () {
      const c = PoiCategory.playground;
      expect(PoiCategory.byId('playground'), c);
      expect(c.label, 'Playgrounds');
      expect(c.tag, 'PLAY');
      expect(c.isReference, isFalse);
      expect(c.hasRefTable, isTrue);
      expect(c.supportsPacks, isTrue);
      expect(PoiCategory.references, isNot(contains(c)));
      expect(PoiCategory.tableBacked, contains(c));
      expect(PoiCategory.tableBacked, containsAll(PoiCategory.references));
    });

    test('no activation rules (not a program)', () {
      expect(rules.ruleFor(PoiCategory.playground), isNull);
      expect(rules.activationRules.containsKey(PoiCategory.playground), isFalse);
    });

    test('palette: own day colour, pure red at night', () {
      expect(const Palette(true).poi(PoiCategory.playground), kDPlay);
      final n = const Palette(false).poi(PoiCategory.playground);
      expect(n.toARGB32() & 0xFFFF, 0, reason: "night must be pure red");
    });

    test('reference page is the OpenStreetMap object', () {
      String? u(String r) => refPageUrlFor(PoiCategory.playground, r)?.toString();
      expect(u('n279000510'), 'https://www.openstreetmap.org/node/279000510');
      expect(u('w8599193'), 'https://www.openstreetmap.org/way/8599193');
      expect(u('r12'), 'https://www.openstreetmap.org/relation/12');
      expect(u('SP/BI-001'), isNull);
    });
  });

  group('packs', () {
    test('every country is in exactly one regional pack; the bundled world pack is their union', () {
      final seen = <String, String>{};
      for (final p in playgroundPacks) {
        for (final c in p.countries) {
          expect(RegExp(r'^[A-Z]{2}$').hasMatch(c), isTrue, reason: c);
          expect(seen[c], isNull, reason: '$c is in ${seen[c]} and ${p.id}');
          seen[c] = p.id;
        }
      }
      // The bundled pack is the world: every regional country, once, in order.
      expect(bundledPlaygroundPack, 'world');
      final world = playgroundPack(bundledPlaygroundPack)!;
      expect(identical(world, worldPlaygroundPack), isTrue);
      expect(world.bundled, isTrue);
      expect(world.countries, [for (final p in playgroundPacks) ...p.countries]);
      expect(world.countries.toSet(), seen.keys.toSet());
      expect(world.estimatedRows, playgroundPacks.fold(0, (s, p) => s + p.estimatedRows));
      // Regional packs are all downloadable (none bundled any more).
      expect(playgroundPacks.where((p) => p.bundled), isEmpty);
      expect(playgroundPack('europe')!.bundled, isFalse);
      expect(seen['PL'], 'europe');
      expect(seen['RU'], isNot('europe'));
      expect(playgroundPackFileName('world'), 'playground-world.tsv.gz');
      expect(playgroundPackFileName('europe'), 'playground-europe.tsv.gz');
      expect(bundledPlaygroundAsset, 'playground.tsv');
      expect(playgroundPackFileName('africa'), 'playground-africa.tsv.gz');
    });
  });

  test('bundled asset, when generated, is a valid playground table in the manifest', () {
    final f = File('assets/refs/playground.tsv');
    if (!f.existsSync()) return; // generated at release time
    final head = f.openSync().readSync(200);
    final h = RefFileHeader.parse(utf8.decode(head, allowMalformed: true).split('\n').first)!;
    expect(h.categoryId, 'playground');
    final m = jsonDecode(File('assets/refs/manifest.json').readAsStringSync()) as Map;
    expect((m['categories'] as Map)['playground']['count'], h.count);
  });
}
