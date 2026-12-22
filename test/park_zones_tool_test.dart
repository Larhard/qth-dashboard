import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import '../lib/map/park_boundary.dart' show ParkPolygon, polygonContains;
import '../lib/refdata/park_match.dart';
import '../lib/refdata/park_zones.dart';

import '../tool/park_zones/build_park_zones.dart' show forEachLine;
import '../tool/park_zones/park_zones_lib.dart';

// ── Fixtures ─────────────────────────────────────────────────────────────────

/// Square ring [[lon, lat], …] (closed) around (lat, lon), half-size d degrees.
List<List<double>> _sq(double lat, double lon, double d, {bool cw = false}) {
  final r = [
    [lon - d, lat - d],
    [lon + d, lat - d],
    [lon + d, lat + d],
    [lon - d, lat + d],
  ];
  final o = cw ? r.reversed.toList() : r;
  return [...o, o.first];
}

String _feature(String type, int id, Map<String, String> tags, List<List<List<List<double>>>> polys) => jsonEncode({
      'type': 'Feature',
      'geometry': {'type': 'MultiPolygon', 'coordinates': polys},
      'properties': {'@type': type, '@id': id, ...tags},
    });

RefPoint _ref(String program, String ref, String name, double lat, double lon,
    {ZoneRefKind kind = ZoneRefKind.park, int zoneM = 0, String country = 'PL'}) {
  return RefPoint(program, ref, name, lat, lon, '')
    ..kind = kind
    ..zoneM = zoneM
    ..country = country;
}

Future<List<RefResult>> _run(List<RefPoint> refs, List<String> lines, {ZoneBuffer? buffer}) async {
  final s = ParkScanner(refs);
  lines.forEach(s.addLine);
  return finishMatches([for (final r in refs) matchRef(r)], buffer ?? (jobs) async => [for (final j in jobs) j.polys]);
}

const _tatra = (lat: 49.25, lon: 19.95);

void main() {
  group('references', () {
    test('park and lake refs come from the rule table', () {
      final refs = zoneRefsFromTables({
        'pota': '#qthrefs\t1\tpota\nPL-0910\tTatrzański National Park\t49.2543\t19.9491\t0\t0\t0\tPL-MA\n',
        'llota': '#h\nLLPL-0001\tJezioro Wigry\t54.0\t23.1\t0\t0\t0\tx\n',
        'zlota': '#h\nZLP/WK-0118\tPark\t-36.7\t175.7\t0\t0\t0\tpark\n'
            'ZLL/1068\tTe Awatuiau Lagoon\t-46.7\t168.4\t0\t0\t0\tlake\n'
            'ZLH/HB-072\tTarn Bivvy\t-39.8\t176.1\t0\t0\t0\thut\n',
        'sota': '#h\nSP/BZ-001\tSummit\t49.0\t20.0\t0\t0\t0\t\n',
        'bota': '#h\nB/SP-0001\tBunker\t52.0\t21.0\t0\t0\t0\t\n',
      });
      expect([for (final r in refs) '${r.program}:${r.ref}:${r.kind.name}:${r.zoneM}'], [
        'llota:LLPL-0001:lake:200',
        'pota:PL-0910:park:0',
        'zlota:ZLL/1068:lake:500',
        'zlota:ZLP/WK-0118:park:0',
      ]);
    });

    test('countries: POTA location, else the nearest POTA reference', () {
      final pota = parseRefsTsv('pota', '#h\nPL-0001\ta\t50.0\t20.0\t0\t0\t0\tPL-MA\nDE-0001\tb\t50.0\t10.0\t0\t0\t0\tDE-BY,DE-BW\n');
      final w = _ref('wwff', 'SPFF-0001', 'x', 50.2, 19.5, country: '');
      final far = _ref('wwff', 'XFF-0001', 'x', -40, 100, country: '');
      assignCountries([w, far, ...pota], pota);
      expect(pota.map((p) => p.country), ['PL', 'DE']);
      expect(w.country, 'PL');
      expect(far.country, '');
      expect(countryOfPotaLocation('US-DC,US-MD'), 'US');
    });
  });

  group('matching', () {
    test('tag: exact ref in a ";" list (any case); all tagged elements; beyond 30 km ignored', () async {
      final r = _ref('pota', 'PL-0910', 'Something Else', _tatra.lat, _tatra.lon);
      final s = ParkScanner([r]);
      s.addLine(_feature('relation', 2226518, {'boundary': 'national_park', 'name': 'TPN', 'communication:amateur_radio:pota': 'pl-0001; pl-0910'}, [
        [_sq(_tatra.lat, _tatra.lon, 0.05)]
      ]));
      s.addLine(_feature('way', 7, {'communication:amateur_radio:pota': 'PL-0910'}, [
        [_sq(_tatra.lat + 0.1, _tatra.lon, 0.01)]
      ]));
      s.addLine(_feature('way', 8, {'communication:amateur_radio:pota': 'PL-0910'}, [
        [_sq(_tatra.lat + 1, _tatra.lon, 0.01)]
      ]));
      s.addLine(_feature('way', 9, {'communication:amateur_radio:pota': 'PL-09100'}, [
        [_sq(_tatra.lat, _tatra.lon, 0.01)]
      ]));
      expect(s.tagFar, 1);
      final m = matchRef(r);
      expect(m.match, ParkZoneMatch.tag);
      expect(m.osmIds.map((e) => '$e'), ['relation/2226518', 'way/7']);
      final res = buildResult(m, m.polygons);
      expect(res.entry.flags & ParkZone.flagSeveralElements, isNot(0));
      expect(res.entry.flags & ParkZone.flagMultipart, isNot(0));
    });

    test('tag wins over a name match that contains the point', () async {
      final r = _ref('pota', 'PL-0910', 'Tatrzański National Park', _tatra.lat, _tatra.lon);
      final res = await _run([r], [
        _feature('relation', 1, {'boundary': 'national_park', 'name': 'Tatrzański Park Narodowy'}, [
          [_sq(_tatra.lat, _tatra.lon, 0.05)]
        ]),
        _feature('way', 2, {'leisure': 'park', 'name': 'TPN core', 'communication:amateur_radio:pota': 'PL-0910'}, [
          [_sq(_tatra.lat + 0.02, _tatra.lon, 0.01)]
        ]),
      ]);
      expect(res.single.match, ParkZoneMatch.tag);
      expect(res.single.entry.osmIds.map((e) => '$e'), ['way/2']);
      expect(res.single.entry.osmName, 'TPN core');
    });

    test('name across languages, diacritics folded', () async {
      final r = _ref('wwff', 'SPFF-2179', 'Natura 2000 Mlosino-Lubnia', 53.9, 17.5);
      final res = await _run([r], [
        _feature('way', 1, {'boundary': 'protected_area', 'name': 'Obszar', 'name:pl': 'Młosino-Lubnia'}, [
          [_sq(53.9, 17.5, 0.02)]
        ]),
        _feature('way', 2, {'leisure': 'park', 'name': 'Other Thing'}, [
          [_sq(53.9, 17.5, 0.03)]
        ]),
      ]);
      expect(res.single.match, ParkZoneMatch.name);
      expect(res.single.entry.osmIds.single.id, 1);
      expect(parkNamesMatch('Tatrzański National Park', 'Tatrzański Park Narodowy'), isTrue);
      expect(parkNamesMatch('Park', 'Park Narodowy'), isFalse);
    });

    test('ambiguous: two equally named, equally ranked parks contain the point; none: no candidate / too far',
        () async {
      final a = _ref('pota', 'PL-0001', 'Kampinoski National Park', 52.3, 20.6);
      final b = _ref('pota', 'PL-0002', 'Biebrzański National Park', 53.5, 22.8);
      final c = _ref('pota', 'PL-0003', 'Wigierski National Park', 54.0, 23.0);
      final res = await _run([a, b, c], [
        _feature('way', 1, {'boundary': 'national_park', 'name': 'Kampinoski Park Narodowy'}, [
          [_sq(52.3, 20.6, 0.1)]
        ]),
        _feature('way', 2, {'boundary': 'protected_area', 'name': 'Kampinoski Park Narodowy'}, [
          [_sq(52.3, 20.6, 0.05)]
        ]),
        // 5 km away from c: beyond 1 km
        _feature('way', 3, {'boundary': 'national_park', 'name': 'Wigierski Park Narodowy'}, [
          [_sq(54.06, 23.0, 0.01)]
        ]),
      ]);
      expect(res[0].match, ParkZoneMatch.ambiguous);
      expect(res[0].reason, 'several contain the point');
      expect(res[1].match, ParkZoneMatch.none);
      expect(res[1].reason, 'no candidate');
      expect(res[2].match, ParkZoneMatch.none);
      expect(res[2].entry.parts, isEmpty);
    });

    test('best name wins; designations must agree; one area mapped twice is one park', () async {
      // Proof-run cases (Poland): Puszcza Solska landscape park vs the Natura 2000 site inside it.
      final n2k = _ref('pota', 'PL-0121', 'Uroczyska Puszczy Solskiej Natura 2000', 50.38, 23.05);
      final lp = _ref('pota', 'PL-0123', 'Puszczy Solskiej Landscape Park', 50.38, 23.05);
      final pla = _ref('pota', 'PL-0047', 'Poleski Protected Landscape Area', 51.43, 23.30);
      final np = _ref('pota', 'PL-0194', 'Biebrzański National Park', 53.48, 22.63);
      final res = await _run([n2k, lp, pla, np], [
        _feature('way', 1, {'boundary': 'protected_area', 'name': 'Park Krajobrazowy Puszczy Solskiej'}, [
          [_sq(50.38, 23.05, 0.2)]
        ]),
        _feature('relation', 2, {'boundary': 'protected_area', 'name': 'Uroczyska Puszczy Solskiej'}, [
          [_sq(50.38, 23.05, 0.05)]
        ]),
        _feature('relation', 3, {'boundary': 'national_park', 'name': 'Poleski Park Narodowy'}, [
          [_sq(51.43, 23.30, 0.1)]
        ]),
        // The same national park as a way and as a relation (outline within a few metres).
        _feature('way', 4, {'boundary': 'national_park', 'name': 'Biebrzański Park Narodowy'}, [
          [_sq(53.48, 22.63, 0.2)]
        ]),
        _feature('relation', 5, {'boundary': 'national_park', 'name': 'Biebrzański Park Narodowy'}, [
          [_sq(53.48, 22.63, 0.20002)]
        ]),
      ]);
      expect(res[0].entry.osmIds.single.id, 2); // same distinctive words beats a subset
      expect(res[1].entry.osmIds.single.id, 1); // landscape park, not the Natura 2000 site
      expect(res[2].match, ParkZoneMatch.none); // a protected landscape area is not the national park
      expect(res[3].match, ParkZoneMatch.name);
      expect(res[3].entry.osmIds.map((e) => '$e'), ['relation/5']); // the relation is preferred
    });

    test('a reserve named as such wins; one name mapped twice: the better ranked element', () async {
      final nr = _ref('pota', 'PL-0028', 'Jezioro Orchowe Nature Reserve', 51.49, 23.57);
      final np = _ref('pota', 'PL-0194', 'Biebrzański National Park', 53.48, 22.63);
      final res = await _run([nr, np], [
        _feature('relation', 1, {'boundary': 'protected_area', 'name': 'Jezioro Orchowe'}, [
          [_sq(51.49, 23.57, 0.004)]
        ]),
        _feature('way', 2, {'leisure': 'nature_reserve', 'name': 'Rezerwat Jezioro Orchowe'}, [
          [_sq(51.49, 23.57, 0.006)]
        ]),
        // An older, larger outline as a way and the relation (4 % apart).
        _feature('way', 3, {'boundary': 'national_park', 'name': 'Biebrzański Park Narodowy'}, [
          [_sq(53.48, 22.63, 0.204)]
        ]),
        _feature('relation', 4, {'boundary': 'national_park', 'name': 'Biebrzański Park Narodowy'}, [
          [_sq(53.48, 22.63, 0.2)]
        ]),
      ]);
      expect(res[0].entry.osmIds.single.id, 2);
      expect(res[1].entry.osmIds.map((e) => '$e'), ['relation/4']);
    });

    test('name scores', () {
      expect(parkNameScore('Kampinoski', 'kampinoski'), 8);
      expect(parkNameScore('Puszczy Solskiej Landscape Park', 'Park Krajobrazowy Puszczy Solskiej'), 7);
      expect(parkNameScore('Jezioro Gopło', 'Jezioro Gopło Natura 2000'), 6);
      expect(parkNameScore('Uroczyska Puszczy Solskiej Natura 2000', 'Puszczy Solskiej'), 4); // whole words
      expect(parkNameScore('Uroczyska Solskie Natura 2000', 'Solskie'), 2); // distinctive subset
      expect(parkNameScore('Poleski Protected Landscape Area', 'Poleski Park Narodowy'), 0);
      expect(parkNameScore('Uroczyska Puszczy Solskiej Natura 2000', 'Park Krajobrazowy Puszczy Solskiej'), 0);
      // The same designation lifts a match and lets short names match.
      expect(parkNameScore('Jezioro Orchowe Nature Reserve', 'Rezerwat Jezioro Orchowe'), 7);
      expect(parkNameScore('Jezioro Orchowe Nature Reserve', 'Jezioro Orchowe'), 6);
      expect(parkNameScore('Jezioro Ilgi Nature Reserve', 'Rezerwat Jezioro Iłgi'), 7);
      expect(parkNameScore('Jezioro Ilgi', 'Jezioro Iłgi'), 8);
      expect(parkNameScore('Gór National Park', 'Gór Park Narodowy'), 0); // 3 letters
      expect(parkNameScore('Iłgi Lake', 'Jezioro Iłgi'), 0); // no designation: 5+ letters needed
      expect(parkElementRank('relation', {'boundary': 'protected_area'}) > parkElementRank('way', {'leisure': 'park'}),
          isTrue);
    });

    test('nearest named park within 1 km', () async {
      final r = _ref('pota', 'PL-0004', 'Wigierski National Park', 54.0, 23.0);
      final res = await _run([r], [
        _feature('way', 3, {'boundary': 'national_park', 'name': 'Wigierski Park Narodowy'}, [
          [_sq(54.0055, 23.0, 0.005)] // edge ~55 m north of the point
        ]),
      ]);
      expect(res.single.match, ParkZoneMatch.name);
    });

    test('lakes: containing water (any name), rivers only by name, band from the buffer step', () async {
      final lake = _ref('llota', 'LLPL-0001', 'Jezioro Wigry', 54.0, 23.0, kind: ZoneRefKind.lake, zoneM: 200);
      final river = _ref('llota', 'LLPL-0002', 'Some Lake', 52.0, 21.0, kind: ZoneRefKind.lake, zoneM: 200);
      final calls = <List<int>>[];
      final res = await _run([lake, river], [
        _feature('relation', 10, {'natural': 'water', 'water': 'lake'}, [
          [_sq(54.0, 23.0, 0.02), _sq(54.0, 23.01, 0.002, cw: true)]
        ]),
        _feature('way', 11, {'natural': 'water', 'water': 'river', 'name': 'Wisła'}, [
          [_sq(52.0, 21.0, 0.01)]
        ]),
        _feature('way', 12, {'leisure': 'park', 'name': 'Jezioro Wigry'}, [
          [_sq(54.0, 23.0, 0.03)]
        ]),
      ], buffer: (jobs) async {
        calls.add([for (final j in jobs) j.meters]);
        return [for (final j in jobs) j.polys];
      });
      expect(calls, [
        [200]
      ]);
      expect(res[0].match, ParkZoneMatch.contains);
      expect(res[0].entry.osmIds.single.id, 10);
      expect(res[0].entry.zoneMeters, 200);
      expect(res[0].entry.flags & ParkZone.flagLakeBand, isNot(0));
      expect(res[0].entry.flags & ParkZone.flagHoles, isNot(0));
      expect(res[1].match, ParkZoneMatch.none);
    });

    test('bays and lagoons count as lakes: by name, by containment, with the band; rivers still excluded', () async {
      // Proof-run misses (Poland): Zalew Wiślany and Zatoka Pucka are natural=bay.
      final wislany = _ref('llota', 'LLPL-0002', 'Zalew Wiślany', 54.4, 19.6, kind: ZoneRefKind.lake, zoneM: 200);
      final unnamed = _ref('llota', 'LLPL-0900', 'Somewhere Bay', 54.7, 18.5, kind: ZoneRefKind.lake, zoneM: 200);
      final harbour = _ref('llota', 'LLPL-0901', 'Port Basin', 54.8, 18.4, kind: ZoneRefKind.lake, zoneM: 200);
      final lagoon = _ref('zlota', 'ZLL/1068', 'Te Awatuiau Lagoon', -46.7, 168.4, kind: ZoneRefKind.lake, zoneM: 500);
      final river = _ref('llota', 'LLPL-0902', 'Odra', 55.2, 18.2, kind: ZoneRefKind.lake, zoneM: 200);
      final calls = <List<int>>[];
      final res = await _run([wislany, unnamed, harbour, lagoon, river], [
        _feature('relation', 20, {'natural': 'bay', 'name': 'Zalew Wiślany', 'name:ru': 'Калининградский залив'}, [
          [_sq(54.41, 19.6, 0.05)]
        ]),
        // An unnamed bay holding two points; a harbour basin (water) inside it holds one of them.
        _feature('way', 21, {'natural': 'bay'}, [
          [_sq(54.75, 18.45, 0.15)]
        ]),
        _feature('way', 22, {'natural': 'water', 'water': 'basin'}, [
          [_sq(54.8, 18.4, 0.01)]
        ]),
        _feature('way', 23, {'natural': 'water', 'water': 'lagoon', 'name': 'Te Awatuiau Lagoon'}, [
          [_sq(-46.7, 168.4, 0.02)]
        ]),
        _feature('way', 24, {'natural': 'water', 'water': 'river'}, [
          [_sq(55.2, 18.2, 0.01)]
        ]),
      ], buffer: (jobs) async {
        calls.add([for (final j in jobs) j.meters]);
        return [for (final j in jobs) j.polys];
      });
      expect(res[0].match, ParkZoneMatch.name);
      expect(res[0].entry.osmIds.map((e) => '$e'), ['relation/20']);
      expect(res[0].entry.zoneMeters, 200);
      expect(res[0].entry.flags & ParkZone.flagLakeBand, isNot(0));
      expect(res[1].match, ParkZoneMatch.contains);
      expect(res[1].entry.osmIds.map((e) => '$e'), ['way/21']);
      expect(res[2].match, ParkZoneMatch.contains); // the basin, not "several contain the point"
      expect(res[2].entry.osmIds.map((e) => '$e'), ['way/22']);
      expect(res[3].match, ParkZoneMatch.name);
      expect(res[3].entry.zoneMeters, 500);
      expect(res[4].match, ParkZoneMatch.none); // a river never by containment
      expect(calls.single..sort(), [200, 200, 200, 500]);
      expect(isWaterElement({'natural': 'bay'}), isTrue);
      expect(isContainableWater({'natural': 'bay'}), isTrue);
      expect(isContainableWater({'natural': 'water', 'water': 'lagoon'}), isTrue);
      expect(isContainableWater({'waterway': 'riverbank'}), isFalse);
      expect(isBroadWater({'natural': 'bay'}), isTrue);
      expect(isBroadWater({'natural': 'water'}), isFalse);
    });

    test('protection tags: designation conflicts, agreement, Natura 2000 by tags; the scan keeps the keys', () async {
      // The reference states Natura 2000; the element's name does not, its tags say nature reserve.
      final n2k = _ref('pota', 'PL-0532', 'Źródliska Wisłoki Natura 2000', 49.5, 21.2);
      // Two elements "Jezioro Orchowe" contain the point: the one tagged as a reserve wins.
      final nr = _ref('pota', 'PL-0028', 'Jezioro Orchowe Nature Reserve', 51.49, 23.57);
      // Natura 2000 by tags: a short distinctive word, site-kind words ignored.
      final gaja = _ref('wwff', 'SPFF-9999', 'Natura 2000 Gaja specjalny obszar ochrony', 52.0, 17.0);
      final gajaUntagged = _ref('wwff', 'SPFF-9998', 'Natura 2000 Gaja specjalny obszar ochrony', 53.0, 17.0);
      // Proof-run regressions of a first version (Poland): the class of a
      // landscape park must not override its name ...
      final poleski = _ref('wwff', 'SPFF-0014', 'Poleski National Park', 51.43, 23.30);
      final kielecki = _ref('pota', 'PL-0791', 'Kielecki Protected Landscape Area', 50.85, 20.55);
      // ... and the habitat site ("Ostoja") is not the bird site ("Puszcza") of the same area.
      final ostoja = _ref('pota', 'PL-0829', 'Ostoja Napiwodzko-Ramucka Natura 2000', 53.55, 20.95);
      final res = await _run([n2k, nr, gaja, gajaUntagged, poleski, kielecki, ostoja], [
        _feature('relation', 1, {'boundary': 'protected_area', 'protect_class': '4', 'protection_title': 'Rezerwat przyrody',
          'name': 'Źródliska Wisłoki'}, [
          [_sq(49.5, 21.2, 0.01)]
        ]),
        _feature('relation', 2, {'boundary': 'protected_area', 'protect_class': '19', 'name': 'Jezioro Orchowe'}, [
          [_sq(51.49, 23.57, 0.004)]
        ]),
        _feature('relation', 3, {'boundary': 'protected_area', 'protect_class': '4', 'name': 'Jezioro Orchowe'}, [
          [_sq(51.49, 23.57, 0.006)]
        ]),
        _feature('relation', 4,
            {'boundary': 'protected_area', 'protect_class': '97', 'protection_title': 'Obszar Natura 2000', 'name': 'Gaja'}, [
          [_sq(52.0, 17.0, 0.02)]
        ]),
        _feature('relation', 5, {'boundary': 'protected_area', 'name': 'Gaja'}, [
          [_sq(53.0, 17.0, 0.02)]
        ]),
        _feature('relation', 6, {'boundary': 'national_park', 'protect_class': '2', 'protection_title': 'National Park',
          'name': 'Poleski Park Narodowy'}, [
          [_sq(51.43, 23.30, 0.05)]
        ]),
        _feature('relation', 7, {'boundary': 'protected_area', 'leisure': 'nature_reserve', 'protect_class': '5',
          'name': 'Poleski Park Krajobrazowy'}, [
          [_sq(51.43, 23.30, 0.2)]
        ]),
        _feature('relation', 8, {'boundary': 'protected_area', 'protect_class': '5',
          'name': 'Chęcińsko-Kielecki Park Krajobrazowy'}, [
          [_sq(50.85, 20.55, 0.1)]
        ]),
        _feature('relation', 9, {'boundary': 'protected_area', 'protect_class': '97', 'protection_title': 'Natura 2000',
          'name': 'Puszcza Napiwodzko-Ramucka'}, [
          [_sq(53.55, 20.95, 0.1)]
        ]),
      ]);
      expect(res[0].match, ParkZoneMatch.none);
      expect(res[1].entry.osmIds.map((e) => '$e'), ['relation/3']);
      expect(res[2].match, ParkZoneMatch.name);
      expect(res[2].entry.osmIds.map((e) => '$e'), ['relation/4']);
      expect(res[3].match, ParkZoneMatch.none);
      expect(res[4].entry.osmIds.map((e) => '$e'), ['relation/6']);
      expect(res[5].match, ParkZoneMatch.none);
      expect(res[6].match, ParkZoneMatch.none);
      // The scan keeps the protection keys for the matcher.
      expect(nr.cands.first.tags['protect_class'], isNotNull);
      expect(gaja.cands.single.tags['protection_title'], 'Obszar Natura 2000');
    });

    test('designations from protection tags', () {
      String d(Map<String, String> t) => '${parkTagDesignations(t)}';
      expect(d({'boundary': 'protected_area', 'protect_class': '97', 'protection_title': 'Obszar Natura 2000'}),
          'stated {n2k}, by class {n2k}');
      expect(parkTagDesignations({'protection_title': 'Special Area of Conservation'}).stated, {'n2k'});
      expect(parkTagDesignations({'protection_title': 'obszar specjalnej ochrony ptaków'}).stated, {'n2k'});
      expect(parkTagDesignations({'site': 'natura2000'}).stated, {'n2k'});
      expect(parkTagDesignations({'ref:natura2000': 'PLH020041'}).stated, {'n2k'});
      expect(parkTagDesignations({'protection_title': 'Nature Reserve & Natura 2000'}).stated, {'nr', 'n2k'});
      expect(parkTagDesignations({'designation': 'landscape_park'}).stated, {'lp'});
      expect(d({'protection_title': 'Rezerwat przyrody', 'protect_class': '5'}), 'stated {nr}, by class {lp, pla, nlc, np}');
      expect(parkTagDesignations({'protection_title': 'Rezerwat przyrody', 'protect_class': '5'}).withName({}), {'nr'});
      expect(parkTagDesignations({'protect_class': '5'}).withName({}), {'lp', 'pla', 'nlc', 'np'});
      expect(parkTagDesignations({'protect_class': '5'}).withName({'lp'}), {'lp'}); // the name wins over the class
      expect(parkTagDesignations({'boundary': 'national_park'}).byClass, {'np'});
      expect(parkTagDesignations({'protect_class': '2'}).byClass, {'np'});
      expect(parkTagDesignations({'protect_class': '1a'}).byClass, {'nr'});
      // Polish ecological sites: leisure=nature_reserve, class 19 — no designation.
      expect(d({'leisure': 'nature_reserve', 'protect_class': '19', 'protection_title': 'Environmental use'}),
          '${TagDesignations.none}');
      expect(parkTagDesignations({'leisure': 'nature_reserve'}), same(TagDesignations.none));
      // Scores with tags.
      const n2k = TagDesignations({'n2k'}, {});
      expect(parkNameScore('Uroczyska Puszczy Solskiej', 'Uroczyska Puszczy Solskiej Natura 2000'), 6);
      expect(
          parkNameScore('Uroczyska Puszczy Solskiej', 'Uroczyska Puszczy Solskiej Natura 2000',
              tagDesignations: parkTagDesignations({'protect_class': '5'})),
          0);
      expect(parkNameScore('Uroczyska Puszczy Solskiej', 'Uroczyska Puszczy Solskiej Natura 2000', tagDesignations: n2k), 7);
      expect(
          parkNameScore('Jezioro Orchowe', 'Jezioro Orchowe Nature Reserve',
              tagDesignations: parkTagDesignations({'protect_class': '4'})),
          7);
      expect(parkNameScore('Gaja', 'Natura 2000 Gaja specjalny obszar ochrony'), 0);
      expect(parkNameScore('Gaja', 'Natura 2000 Gaja specjalny obszar ochrony', tagDesignations: n2k), 7);
      expect(
          parkNameScore('Puszcza Napiwodzko-Ramucka', 'Ostoja Napiwodzko-Ramucka Natura 2000', tagDesignations: n2k), 0);
      expect(
          parkNameScore('Poleski Park Krajobrazowy', 'Poleski National Park',
              tagDesignations: parkTagDesignations({'protect_class': '5'})),
          0);
      expect(parkNameScore('Dolina Baryczy', 'Dolina Baryczy PLH020041'), greaterThan(0)); // code = Natura 2000
      expect(parkNameScore('Dolina Baryczy Landscape Park', 'Dolina Baryczy PLH020041'), 0);
      // UK national parks are protect_class 5: no conflict.
      expect(
          parkNameScore('Peak District', 'Peak District National Park',
              tagDesignations: parkTagDesignations({'boundary': 'national_park', 'protect_class': '5'})),
          greaterThan(0));
      // Bays are water words.
      expect(parkNameScore('Zatoka Pucka', 'Pucka Bay'), 6);
    });
  });

  group('lake band (GEOS in the qth-offline-maps:1 image)', () {
    final docker = _dockerImage('qth-offline-maps:1');
    test('water grown by the band: area, far island stays a hole, near island filled', () async {
      // 2 km square lake at 50° N, an 800 m island in the middle (stays a
      // 400 m hole after a 200 m band) and a 100 m island near a corner (filled).
      const lat0 = 50.0, lon0 = 20.0;
      const ky = 110574.0;
      final kx = 111320 * math.cos(lat0 * math.pi / 180);
      Float64List sq(double cxM, double cyM, double halfM, {bool cw = false}) {
        final pts = [
          [cxM - halfM, cyM - halfM],
          [cxM + halfM, cyM - halfM],
          [cxM + halfM, cyM + halfM],
          [cxM - halfM, cyM + halfM],
        ];
        final o = cw ? pts.reversed.toList() : pts;
        return Float64List.fromList([for (final p in o) ...[lat0 + p[1] / ky, lon0 + p[0] / kx]]);
      }

      final lake = ParkPolygon(sq(0, 0, 1000), [sq(0, 0, 400, cw: true), sq(800, 800, 50, cw: true)]);
      final work = Directory.systemTemp.createTempSync('pz_buf');
      addTearDown(() => work.deleteSync(recursive: true));
      final script = File('tool/park_zones/buffer_zones.py').absolute.parent.path;
      final out = await bufferViaScript([(polys: [lake], meters: 200)], work, (i, o) async {
        final r = await Process.run('docker', [
          'run', '--rm', '-v', '${work.path}:/w', '-v', '$script:/t', 'qth-offline-maps:1', //
          'python3', '/t/buffer_zones.py', '/w/$i', '/w/$o',
        ]);
        if (r.exitCode != 0) throw StateError('buffer failed: ${r.stderr}');
      });
      final polys = out.single;
      expect(polys.length, 1);
      expect(polys.single.holes.length, 1); // the near island is gone
      double areaKm2(List<double> r) {
        var a = 0.0;
        final n = r.length ~/ 2;
        for (var i = 0; i < n; i++) {
          final j = (i + 1) % n;
          a += (r[2 * i + 1] - lon0) * kx * (r[2 * j] - lat0) * ky - (r[2 * j + 1] - lon0) * kx * (r[2 * i] - lat0) * ky;
        }
        return a.abs() / 2 / 1e6;
      }

      // 2 km square + 200 m band with round corners: 4 + 4·2·0.2 + π·0.04.
      expect(areaKm2(polys.single.outer), closeTo(4 + 1.6 + math.pi * 0.04, 0.02));
      expect(areaKm2(polys.single.holes.single), closeTo(0.16, 0.01)); // 400 m square
      bool inZone(double xM, double yM) => _containsAny(polys, lat0 + yM / ky, lon0 + xM / kx);
      expect(inZone(1150, 0), isTrue); // on land 150 m from the shore
      expect(inZone(1250, 0), isFalse); // 250 m from the shore
      expect(inZone(0, 0), isFalse); // island centre, 400 m from the water
      expect(inZone(800, 800), isTrue); // the small island
      // Through the geometry step: a lake-band entry with a hole.
      final r = _ref('llota', 'LLPL-0100', 'Test', lat0, lon0, kind: ZoneRefKind.lake, zoneM: 200);
      final res = buildResult(RefMatch(r, ParkZoneMatch.contains, '', [lake], [const ParkOsmId('way', 1)], ''), polys);
      expect(res.entry.flags & ParkZone.flagLakeBand, isNot(0));
      expect(res.entry.flags & ParkZone.flagHoles, isNot(0));
      expect(res.entry.zoneMeters, 200);
    }, skip: docker ? false : 'docker / qth-offline-maps:1 not available');
  });

  group('geometry', () {
    test('orientation: outer counter-clockwise, holes clockwise; tiny holes dropped', () {
      final polys = polygonsFromGeoJson({
        'type': 'Polygon',
        'coordinates': [
          _sq(50, 20, 0.05, cw: true),
          _sq(50, 20, 0.01), // big hole (wrong orientation on input)
          _sq(50.03, 20.03, 0.0001), // ~200 m² hole: dropped
        ],
      });
      final g = buildZoneGeometry(polys);
      expect(g.parts.single.length, 2);
      expect(_signedArea(g.parts.single[0]) > 0, isTrue);
      expect(_signedArea(g.parts.single[1]) < 0, isTrue);
      expect(g.flags & ParkZone.flagPartsDropped, isNot(0));
      // starts at the smallest (lat, lon)
      final o = g.parts.single[0];
      for (var i = 2; i < o.length; i += 2) {
        expect(o[i] > o[0] || (o[i] == o[0] && o[i + 1] >= o[1]), isTrue);
      }
    });

    test('simplification stays within the tolerance and under the point cap', () {
      // A 5 km circle with 20000 vertices.
      const n = 20000, lat0 = 50.0, lon0 = 20.0, rM = 5000.0;
      final ring = Float64List(n * 2);
      for (var i = 0; i < n; i++) {
        final a = 2 * math.pi * i / n;
        ring[2 * i] = lat0 + rM * math.sin(a) / 110574;
        ring[2 * i + 1] = lon0 + rM * math.cos(a) / (111320 * math.cos(lat0 * math.pi / 180));
      }
      const p = ParkZoneParams(maxPoints: 60);
      final g = buildZoneGeometry([ParkPolygon(ring)], params: p);
      final out = g.parts.single.single;
      expect(out.length ~/ 2, lessThanOrEqualTo(60));
      expect(g.tolM, greaterThan(15));
      expect(g.flags & ParkZone.flagCoarse, isNot(0));
      for (var i = 0; i < out.length; i += 2) {
        final dy = (out[i] / 1e5 - lat0) * 110574;
        final dx = (out[i + 1] / 1e5 - lon0) * 111320 * math.cos(lat0 * math.pi / 180);
        expect((math.sqrt(dx * dx + dy * dy) - rM).abs(), lessThan(2)); // vertices stay on the circle
      }
      final fine = buildZoneGeometry([ParkPolygon(ring)]);
      expect(fine.tolM, 15); // 14 km extent × 0.05 % < 15 m base
      expect(fine.flags & ParkZone.flagCoarse, 0);
    });

    test('deterministic: same input, same bytes and hash', () async {
      Future<BuiltSet> build() async {
        final r = _ref('pota', 'PL-0910', 'Tatrzański National Park', _tatra.lat, _tatra.lon);
        final res = await _run([r], [
          _feature('relation', 1, {'boundary': 'national_park', 'name': 'Tatrzański Park Narodowy'}, [
            [_sq(_tatra.lat, _tatra.lon, 0.05)],
            [_sq(_tatra.lat + 0.2, _tatra.lon, 0.01)],
          ]),
        ]);
        return buildChunks(res);
      }

      final a = await build(), b = await build();
      expect(a.contentSha256, b.contentSha256);
      expect(a.chunks.single.bytes, b.chunks.single.bytes);
    });
  });

  group('chunks, regions, publishing', () {
    List<RefResult> results() {
      final out = <RefResult>[];
      for (var i = 1; i <= 5; i++) {
        final r = _ref('pota', 'PL-000$i', 'x', 50, 20);
        out.add(buildResult(
            RefMatch(r, ParkZoneMatch.name, '', [ParkPolygon(Float64List.fromList([50, 20, 50, 20.01, 50.01, 20.01]))],
                [ParkOsmId('way', i)], 'x'),
            [ParkPolygon(Float64List.fromList([50, 20, 50, 20.01, 50.01, 20.01]))]));
      }
      final z = _ref('zlota', 'ZLP/WK-0118', 'p', -36.7, 175.7, country: 'NZ');
      out.add(buildResult(RefMatch(z, ParkZoneMatch.none, 'no candidate', const [], const [], ''), const []));
      return out;
    }

    test('split by ref count, escaped names, ranges, regions', () {
      final set = buildChunks(results(), params: const ParkZoneParams(chunkMaxRefs: 2));
      expect(set.chunks.map((c) => c.file), ['pota-PL-1.bin', 'pota-PL-2.bin', 'pota-PL-3.bin', 'zlota-ZLP_2FWK.bin']);
      expect(set.chunks.map((c) => c.from), ['PL-0001', 'PL-0003', 'PL-0005', 'ZLP/WK-0118']);
      final progs = set.index['programs'] as Map;
      expect((progs['pota'] as Map)['matched'], 5);
      expect((progs['zlota'] as Map)['none'], 1);
      final regions = set.index['regions'] as Map;
      expect((regions['PL'] as Map)['group'], 'europe');
      expect((regions['PL'] as Map)['files'], ['pota-PL-1.bin', 'pota-PL-2.bin', 'pota-PL-3.bin']);
      expect((regions['NZ'] as Map)['name'], 'New Zealand');
      expect((regions['europe'] as Map)['kind'], 'group');
      expect((regions['oceania'] as Map)['files'], ['zlota-ZLP_2FWK.bin']);
      final bytes = set.chunks.where((c) => c.country == 'PL').fold<int>(0, (n, c) => n + c.bytes.length);
      expect((regions['PL'] as Map)['bytes'], bytes);
      validateChunks(set);
    });

    test('publish: version bumps iff content changes; stale chunks removed; shrink guard', () async {
      final dir = Directory.systemTemp.createTempSync('pz_pub');
      addTearDown(() => dir.deleteSync(recursive: true));
      final small = buildChunks(results(), params: const ParkZoneParams(chunkMaxRefs: 2), extra: {'scope': 'world'});
      var p = publishParkZones(dir, small, generated: '2026-12-21');
      expect((p.changed, p.version), (true, 1));
      p = publishParkZones(dir, small, generated: '2026-12-22');
      expect((p.changed, p.version), (false, 1));
      final big = buildChunks(results(), extra: {'scope': 'world'});
      p = publishParkZones(dir, big);
      expect((p.changed, p.version), (true, 2));
      expect(p.removed, ['pota-PL-1.bin', 'pota-PL-2.bin', 'pota-PL-3.bin']);
      expect(File('${dir.path}/pota-PL.bin').existsSync(), isTrue);
      // The reader finds every ref in what was published.
      final zones = ParkZones((n) async {
        final f = File('${dir.path}/$n');
        return f.existsSync() ? f.readAsBytesSync() : null;
      });
      expect((await zones.polygonFor('pota', 'PL-0004'))!.osmIds.single.id, 4);
      expect((await zones.lookup('zlota', 'ZLP/WK-0118'))!.match, ParkZoneMatch.none);
      // Unchanged content: nothing is rewritten (index and chunks keep their bytes and times).
      final idxFile = File('${dir.path}/index.json');
      final before = idxFile.lastModifiedSync(), chunkBefore = File('${dir.path}/pota-PL.bin').lastModifiedSync();
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(publishParkZones(dir, buildChunks(results(), extra: {'scope': 'world'}), generated: '2027-01-01').changed, isFalse);
      expect(idxFile.lastModifiedSync(), before);
      expect(File('${dir.path}/pota-PL.bin').lastModifiedSync(), chunkBefore);
      expect(dir.listSync().where((f) => f.path.endsWith('.tmp')), isEmpty);
      // Index format: what the app reader expects.
      final j = jsonDecode(idxFile.readAsStringSync()) as Map;
      expect(j['format'], parkZonesFormat);
      expect(j['version'], 2);
      expect(j['contentSha256'], big.contentSha256);
      expect(j['scope'], 'world');
      expect(j['algo'], parkZonesAlgo);
      expect(j['licence'], 'ODbL-1.0');
      expect(j['attribution'], contains('OpenStreetMap contributors'));
      final idx = ParkZonesIndex.parse(idxFile.readAsBytesSync())!;
      expect(idx.supported, isTrue);
      expect(idx.version, 2);
      expect(idx.chunkFileFor('pota', 'PL-0003'), 'pota-PL.bin');
      expect(idx.regions['PL']!.files, ['pota-PL.bin']);
      expect(idx.regions['europe']!.kind, 'group');
      // Losing most matches is refused.
      final fewer = buildChunks(results().take(2).toList(), extra: {'scope': 'world'});
      expect(() => publishParkZones(dir, fewer), throwsStateError);
      expect(publishParkZones(dir, fewer, allowShrink: true).version, 3);
    });
  });

  group('scanner input', () {
    test('fast bounding box: exponents, record separator, member ways skipped', () {
      final r = _ref('pota', 'PL-0001', 'Kampinoski National Park', 52.3, 20.6);
      final s = ParkScanner([r]);
      s.addLine('\u001e{"type":"Feature","geometry":{"type":"Polygon","coordinates":[[[20.5,52.2],[2.07e1,52.2],'
          '[20.7,5.24e1],[20.5,52.4],[20.5,52.2]]]},"properties":{"@type":"way","@id":5,'
          '"boundary":"national_park","name":"Kampinoski Park Narodowy"}}');
      s.addLine(_feature('way', 6, {'highway': 'path'}, [
        [_sq(52.3, 20.6, 0.1)]
      ]));
      expect(s.relevant, 1);
      expect(s.kept, 1);
      expect(matchRef(r).match, ParkZoneMatch.name);
    });

    test('forEachLine: every line, with and without a final newline', () {
      final dir = Directory.systemTemp.createTempSync('pz_lines');
      addTearDown(() => dir.deleteSync(recursive: true));
      final f = File('${dir.path}/a.txt')..writeAsStringSync('one\ntwo\n\nthree');
      final got = <String>[];
      forEachLine(f, (l, _) => got.add(utf8.decode(l)));
      expect(got, ['one', 'two', 'three']);
    });
  });
}

bool _dockerImage(String image) {
  try {
    return Process.runSync('docker', ['image', 'inspect', image]).exitCode == 0;
  } catch (_) {
    return false;
  }
}

bool _containsAny(List<ParkPolygon> polys, double lat, double lon) =>
    polys.any((p) => polygonContains(p, lat, lon));

double _signedArea(List<int> r) {
  var a = 0.0;
  final n = r.length ~/ 2;
  for (var i = 0; i < n; i++) {
    final j = (i + 1) % n;
    a += (r[2 * i + 1] - r[1]) * (r[2 * j] - r[0]) - (r[2 * j + 1] - r[1]) * (r[2 * i] - r[0]);
  }
  return a;
}
