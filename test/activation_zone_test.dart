import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart' show PolygonLayer;
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:latlong2/latlong.dart' show LatLng;
import 'package:qth_dashboard/config/tuning.dart';
import 'package:qth_dashboard/map/activation_zone.dart';
import 'package:qth_dashboard/map/map_tiles.dart';
import 'package:qth_dashboard/map/park_boundary.dart';
import 'package:qth_dashboard/map/qth_map.dart';
import 'package:qth_dashboard/models/ham_ref.dart';
import 'package:qth_dashboard/models/poi_category.dart';
import 'package:qth_dashboard/models/poi_hit.dart';
import 'package:qth_dashboard/refdata/summit_zones.dart';
import 'package:qth_dashboard/services/activation_zone_service.dart';
import 'package:qth_dashboard/theme/palette.dart';
import 'package:qth_dashboard/utils/geo_utils.dart';
import 'package:qth_dashboard/widgets/ref_detail_sheet.dart';

import 'zone_fixtures.dart';

PoiHit _hit(PoiCategory c, String ref, double lat, double lon, [String name = 'X']) =>
    PoiHit.ref(c, HamRef(ref: ref, name: name, lat: lat, lon: lon), lat, lon);

void main() {
  group('zonePlanFor', () {
    test('per ZoneKind, including ZLOTA sub-types', () {
      expect(zonePlanFor(PoiCategory.sota, 'SP/BZ-001')!.source, ZoneSource.summit);
      expect(zonePlanFor(PoiCategory.sota, 'SP/BZ-001')!.programId, 'sota');
      expect(zonePlanFor(PoiCategory.gma, 'DA/BW-001')!.programId, 'gma');
      expect(zonePlanFor(PoiCategory.hema, 'G/HSP-001')!.source, ZoneSource.summit);

      final pota = zonePlanFor(PoiCategory.pota, 'PL-0001')!;
      expect(pota.source, ZoneSource.park);
      expect(pota.osmRefKey, 'communication:amateur_radio:pota');
      expect(zonePlanFor(PoiCategory.wwff, 'SPFF-0001')!.osmRefKey, 'communication:amateur_radio:wwff');

      final bota = zonePlanFor(PoiCategory.bota, 'B/SP-0001')!;
      expect(bota.source, ZoneSource.circle);
      expect(bota.radiusM, 1000);
      expect(zonePlanFor(PoiCategory.tota, 'x')!.radiusM, 200);

      // ZLOTA: hut → 100 m circle, park → boundary (no OSM ref tag), lake
      // (from the water's edge), island, volcano → nothing.
      expect(zonePlanFor(PoiCategory.zlota, 'ZLH/AK-001')!.radiusM, 100);
      final zlp = zonePlanFor(PoiCategory.zlota, 'ZLP/AK-001')!;
      expect(zlp.source, ZoneSource.park);
      expect(zlp.osmRefKey, isNull);
      expect(zonePlanFor(PoiCategory.zlota, 'ZLL/AK-001'), isNull);
      expect(zonePlanFor(PoiCategory.zlota, 'ZLI/AK-001'), isNull);
      expect(zonePlanFor(PoiCategory.zlota, 'ZLV/AK-001'), isNull);

      expect(zonePlanFor(PoiCategory.llota, 'x'), isNull, reason: "measured from the water's edge");
      expect(zonePlanFor(PoiCategory.iota, 'EU-001'), isNull);
      expect(zonePlanFor(PoiCategory.wlota, 'x'), isNull);
      expect(zonePlanFor(PoiCategory.sbw, 'x'), isNull);
      expect(zonePlanFor(PoiCategory.playground, 'x'), isNull);
    });
  });

  group('circleRing', () {
    for (final lat in [0.0, 49.5, 60.0, -70.0]) {
      test('every point is r from the centre at lat $lat', () {
        final ring = circleRing(lat, 19, 1000);
        expect(ring.length, 72);
        for (final p in ring) {
          expect(haversineKm(lat, 19, p.latitude, p.longitude) * 1000, closeTo(1000, 2));
        }
      });
    }
    test('metres → degrees: the longitude span grows with 1/cos(lat)', () {
      final ring = circleRing(60, 10, 1000, 4); // N, E, S, W
      final dLat = ring[0].latitude - 60;
      final dLon = ring[1].longitude - 10;
      expect(dLat, closeTo(1000 / 111195, 1e-5));
      expect(dLon / dLat, closeTo(2, 0.01)); // cos 60° = 0.5
    });
    test('near the antimeridian and the poles the points stay in range', () {
      for (final p in [...circleRing(10, 179.999, 1000), ...circleRing(-10, -179.999, 1000), ...circleRing(89.999, 0, 1000)]) {
        expect(p.longitude, inInclusiveRange(-180, 180));
        expect(p.latitude, inInclusiveRange(-90, 90));
      }
      final e = circleRing(10, 179.999, 1000);
      expect(e.every((p) => p.longitude > 179), isTrue, reason: 'clamped on the same side, not wrapped');
    });
  });

  group('summit zones through the service', () {
    test('fixture chunk → shape with holes and flags; load count', () async {
      final files = summitFixtureFiles();
      final summits = SummitZones((n) async => files[n]);
      final svc = ActivationZoneService(summits: summits);
      final hit = _hit(PoiCategory.sota, 'sp/ta-001', 49.2, 19.9);
      final s = await svc.load(hit, zonePlanFor(hit.category, hit.ref!.ref)!);
      expect(s.status, ZoneStatus.shown);
      expect(s.shape!.source, ZoneSource.summit);
      expect(s.shape!.polygons.single.outer.length, 4);
      expect(s.shape!.polygons.single.holes.single.length, 3);
      expect(s.shape!.polygons.single.outer.first.latitude, closeTo(49.199, 1e-9));
      expect(s.shape!.capped, isTrue);
      expect(s.shape!.uncertainSummit, isFalse);

      final s2 = await svc.load(_hit(PoiCategory.sota, 'SP/TA-002', 49.3, 19.8), zonePlanFor(PoiCategory.sota, 'x')!);
      expect(s2.status, ZoneStatus.shown);
      expect(s2.shape!.uncertainSummit, isTrue);
      expect(summits.chunkLoads, 1, reason: 'one chunk, parsed once');
    });

    test('missing data, unknown reference or other program → nothing drawn', () async {
      final none = ActivationZoneService(summits: SummitZones((_) async => null));
      final hit = _hit(PoiCategory.sota, 'SP/TA-001', 49.2, 19.9);
      final s = await none.load(hit, zonePlanFor(hit.category, 'x')!);
      expect(s.status, ZoneStatus.unavailable);
      expect(s.shape, isNull);

      final files = summitFixtureFiles();
      final svc = ActivationZoneService(summits: SummitZones((n) async => files[n]));
      expect((await svc.load(_hit(PoiCategory.sota, 'SP/TA-999', 49, 19), zonePlanFor(PoiCategory.sota, 'x')!)).shape,
          isNull);
      expect((await svc.load(_hit(PoiCategory.gma, 'SP/TA-001', 49, 19), zonePlanFor(PoiCategory.gma, 'x')!)).shape,
          isNull);
      // A broken chunk is "no data", not an exception.
      final bad = ActivationZoneService(
          summits: SummitZones((n) async => n == 'index.json' ? files[n] : Uint8List.fromList([1, 2, 3])));
      expect((await bad.load(hit, zonePlanFor(hit.category, 'x')!)).status, ZoneStatus.unavailable);
    });

    test('the real bundle loader returns null for a missing asset', () async {
      TestWidgetsFlutterBinding.ensureInitialized();
      expect(await bundleZoneBytes('no-such-file.bin'), isNull);
    });
  });

  test('real bundled zones (when present): the largest chunk loads, timing', () async {
    final dir = Directory('assets/zones');
    if (!File('${dir.path}/index.json').existsSync()) {
      markTestSkipped('no bundled zones');
      return;
    }
    final files = dir.listSync().whereType<File>().where((f) => f.path.endsWith('.bin')).toList()
      ..sort((a, b) => b.lengthSync().compareTo(a.lengthSync()));
    final biggest = files.first;
    final name = biggest.uri.pathSegments.last;
    final program = name.substring(0, name.indexOf('-'));
    final chunk = SummitZoneChunk.parse(biggest.readAsBytesSync());
    final ref = chunk.refs.last;
    final svc = ActivationZoneService(
        summits: SummitZones((n) async {
      final f = File('${dir.path}/$n');
      return f.existsSync() ? f.readAsBytesSync() : null;
    }));
    final cat = PoiCategory.values.firstWhere((c) => c.id == program);
    final sw = Stopwatch()..start();
    final s = await svc.load(_hit(cat, ref, 0, 0), zonePlanFor(cat, ref)!);
    sw.stop();
    expect(s.status, ZoneStatus.shown, reason: '$program $ref');
    // ignore: avoid_print
    print('largest chunk $name: ${biggest.lengthSync()} B, ${chunk.length} refs; '
        'first lookup (index + chunk parse + decode) ${sw.elapsedMilliseconds} ms, '
        '${s.shape!.pointCount} points');
  });

  test('sheet text per state', () {
    final summit = _hit(PoiCategory.sota, 'SP/TA-001', 49.2, 19.9);
    final sPlan = zonePlanFor(PoiCategory.sota, 'x');
    final park = _hit(PoiCategory.pota, 'PL-0001', 50, 20);
    final pPlan = zonePlanFor(PoiCategory.pota, 'x');
    ZonePolygon tri() => ActivationZoneShape.polygonFromFlat([0, 0, 0, 1, 1, 1]);
    expect(RefDetailSheet.zoneMapText(ZoneState(summit, sPlan, ZoneStatus.loading)), isNull);
    expect(RefDetailSheet.zoneMapText(ZoneState(summit, sPlan, ZoneStatus.unavailable)), isNull,
        reason: 'no summit zone: the text rule stays alone');
    expect(
        RefDetailSheet.zoneMapText(ZoneState(summit, sPlan, ZoneStatus.shown,
            shape: ActivationZoneShape(
                category: PoiCategory.sota,
                source: ZoneSource.summit,
                polygons: [tri()],
                capped: true,
                uncertainSummit: true))),
        'Estimated activation zone — from elevation data, approximate (±30 m). '
        'The zone extends beyond the drawn area. The listed position may be off');
    expect(RefDetailSheet.zoneMapText(ZoneState(park, pPlan, ZoneStatus.loading)), 'Looking up the park boundary…');
    expect(RefDetailSheet.zoneMapText(ZoneState(park, pPlan, ZoneStatus.unavailable, reason: ZoneUnavailable.offline)),
        'Boundary unavailable — offline');
    expect(RefDetailSheet.zoneMapText(ZoneState(park, pPlan, ZoneStatus.unavailable, reason: ZoneUnavailable.notFound)),
        contains('not found'));
    expect(
        RefDetailSheet.zoneMapText(ZoneState(park, pPlan, ZoneStatus.shown,
            fromCache: true,
            shape: ActivationZoneShape(category: PoiCategory.pota, source: ZoneSource.park, polygons: [tri()]))),
        'Estimated activation zone — OSM boundary (saved)');
    final b = _hit(PoiCategory.bota, 'B/SP-0001', 52, 21);
    expect(RefDetailSheet.zoneMapText(ActivationZoneService.immediate(b, zonePlanFor(PoiCategory.bota, 'x'))!),
        'Estimated activation zone — 1000 m around the point (size not official)',
        reason: 'BOTA: 1 km is a convention, not an official zone size');
    final tower = _hit(PoiCategory.tota, 'OKR-1001', 50, 15);
    expect(RefDetailSheet.zoneMapText(ActivationZoneService.immediate(tower, zonePlanFor(PoiCategory.tota, 'x'))!),
        'Estimated activation zone — 200 m around the point');
    expect(RefDetailSheet.zoneMapText(ZoneState.idle), isNull);
  });

  group('park boundary parser', () {
    test('relation: outer from two open ways + inner way, assembled with a hole', () {
      final els = parseParkElements(parkFixtureJson());
      final rel = els.firstWhere((e) => e.id == 100);
      expect(rel.type, 'relation');
      expect(rel.polygons.length, 1);
      final p = rel.polygons.single;
      expect(p.outer.length ~/ 2, 4);
      expect(p.holes.length, 1);
      expect(polygonContains(p, 50.05, 20.05), isTrue);
      expect(polygonContains(p, 50.5, 20.5), isFalse, reason: 'in the hole');
      // The unclosed way (id 3) and the node are not polygons.
      expect(els.any((e) => e.id == 3), isFalse);
    });

    test('joinRings: reversed pieces, unclosable pieces dropped', () {
      final rings = joinRings([
        [0, 0, 0, 1],
        [1, 1, 0, 1], // reversed
        [1, 1, 1, 0, 0, 0],
        [5, 5, 6, 6], // dangling
      ]);
      expect(rings.length, 1);
      expect(rings.single.length, 8);
    });

    test('tag match wins (case-insensitive, ;-lists), all tagged elements drawn', () {
      final els = parseParkElements(parkFixtureJson());
      final m = chooseParkBoundary(els,
          lat: 50.05, lon: 20.05, ref: 'pl-0001', name: 'Something else', refKey: 'communication:amateur_radio:pota')!;
      expect(m.how, 'tag');
      expect(m.osmIds, ['relation/100', 'way/200']);
      expect(m.polygons.length, 2);
    });

    test('name match: containing element, else nearest within the limit; ambiguous/nothing → null', () {
      final els = parseParkElements(parkFixtureJson());
      // Inside the relation (named via name:en).
      final m = chooseParkBoundary(els, lat: 50.05, lon: 20.05, ref: 'SPFF-0001', name: 'Big Forest National Park')!;
      expect(m.how, 'name');
      expect(m.osmIds, ['relation/100']);
      // Just outside the small way (named "Small Meadow"), ~ 500 m east.
      final near = chooseParkBoundary(els, lat: 50.2005, lon: 21.017, ref: 'X', name: 'small meadow!')!;
      expect(near.osmIds, ['way/200']);
      // Too far.
      expect(chooseParkBoundary(els, lat: 50.2005, lon: 21.1, ref: 'X', name: 'Small Meadow'), isNull);
      // No name match.
      expect(chooseParkBoundary(els, lat: 50.05, lon: 20.05, ref: 'X', name: 'Elsewhere Park'), isNull);
      // "Park" alone never matches by containment.
      expect(parkNamesMatch('Park', 'Big Park'), isFalse);
      expect(parkNamesMatch('Kampinos National Park', 'kampinos national park'), isTrue);
      // Live regression (PL-0910 / PL-1110): POTA's English name vs OSM's Polish one.
      expect(parkNamesMatch('Tatrzański National Park', 'Tatrzański Park Narodowy'), isTrue);
      expect(parkNamesMatch('Babiogórski National Park', 'Babiogórski Park Narodowy'), isTrue);
      expect(parkNamesMatch('Acadia National Park', 'Parc national Acadia'), isTrue);
      // Generic words alone, or only short distinctive words, never match.
      expect(parkNamesMatch('National Park', 'Park Narodowy'), isFalse);
      expect(parkNamesMatch('Gór National Park', 'Gór Park Narodowy'), isFalse);
      // Different distinctive words never match.
      expect(parkNamesMatch('Tatrzański National Park', 'Bieszczadzki Park Narodowy'), isFalse);
      // Any name:<lang> variant is compared.
      final pl = [
        ParkElement('relation', 7, const {'name': 'Tatra-Nationalpark', 'name:pl': 'Tatrzański Park Narodowy', 'boundary': 'national_park'},
            els.firstWhere((e) => e.id == 100).polygons),
      ];
      expect(chooseParkBoundary(pl, lat: 50.05, lon: 20.05, ref: 'PL-0910', name: 'Tatrzański National Park')?.osmIds,
          ['relation/7']);
      // Two equally named, equally ranked elements of different shapes both containing the point → ambiguous.
      final dup = [
        ...els,
        const ParkElement('relation', 999, {'name': 'Big Forest National Park', 'boundary': 'protected_area'}, [
          ParkPolygon([49.9, 19.9, 49.9, 20.3, 50.3, 20.3, 50.3, 19.9])
        ]),
      ];
      expect(chooseParkBoundary(dup, lat: 50.05, lon: 20.05, ref: 'X', name: 'Big Forest National Park'), isNull);
      // The same outline mapped twice (a way and the relation) is one park: the relation.
      final twice = [
        ...els,
        ParkElement('way', 998, const {'name': 'Big Forest National Park', 'boundary': 'national_park'},
            els.firstWhere((e) => e.id == 100).polygons),
      ];
      expect(chooseParkBoundary(twice, lat: 50.05, lon: 20.05, ref: 'X', name: 'Big Forest National Park')?.osmIds,
          ['relation/100']);
      // Protection tags count too (S18c): a Natura 2000 reference never takes
      // an element tagged as a protected landscape, whatever its name says.
      final poly = els.firstWhere((e) => e.id == 100).polygons;
      final lp = [
        ParkElement('relation', 50, const {'name': 'Uroczyska Solskie', 'boundary': 'protected_area', 'protect_class': '5'},
            poly),
      ];
      expect(chooseParkBoundary(lp, lat: 50.05, lon: 20.05, ref: 'X', name: 'Uroczyska Solskie Natura 2000'), isNull);
      expect(chooseParkBoundary(lp, lat: 50.05, lon: 20.05, ref: 'X', name: 'Uroczyska Solskie')?.osmIds,
          ['relation/50']);
      final n2k = [
        ParkElement('relation', 51,
            const {'name': 'Uroczyska Solskie', 'boundary': 'protected_area', 'protection_title': 'Obszar Natura 2000'},
            poly),
      ];
      expect(chooseParkBoundary(n2k, lat: 50.05, lon: 20.05, ref: 'X', name: 'Uroczyska Solskie Natura 2000')?.osmIds,
          ['relation/51']);
      // Nothing at all.
      expect(chooseParkBoundary(const [], lat: 0, lon: 0, ref: 'X', name: 'Y', refKey: 'k'), isNull);
      expect(parseParkElements('{"elements":[]}'), isEmpty);
      expect(() => parseParkElements('<html>'), throwsFormatException);
    });

    test('query: point, tag regex and park types; quotes escaped', () {
      final q = parkBoundaryQuery(50.123456, 20.5, refKey: 'communication:amateur_radio:pota', ref: 'PL-0001');
      expect(q, contains('is_in(50.123456,20.500000)'));
      expect(q, contains('rel["communication:amateur_radio:pota"~"(^|;) *PL-0001 *(;|\$)",i](around:30000,'));
      expect(q, contains('protected_area|national_park|nature_reserve|park'));
      expect(q, endsWith('out geom;'));
      expect(parkBoundaryQuery(0, 0), isNot(contains('communication')));
      expect(parkBoundaryQuery(0, 0, refKey: 'k', ref: 'a"b'), contains(r'a\"b'));
    });

    test('simplify: fewer points, a triangle survives, point cap honoured', () {
      // A 1 km square with 400 nearly collinear points on each side.
      final ring = <double>[];
      for (var i = 0; i < 400; i++) {
        ring.addAll([50, 20 + i * 0.014 / 400]);
      }
      for (var i = 0; i < 400; i++) {
        ring.addAll([50 + i * 0.009 / 400, 20.014]);
      }
      for (var i = 0; i < 400; i++) {
        ring.addAll([50.009, 20.014 - i * 0.014 / 400]);
      }
      for (var i = 0; i < 400; i++) {
        ring.addAll([50.009 - i * 0.009 / 400, 20]);
      }
      final s = simplifyParkPolygons([ParkPolygon(ring)]);
      expect(s.single.pointCount, lessThanOrEqualTo(8));
      expect(s.single.pointCount, greaterThanOrEqualTo(4));
      expect(simplifyRing([0, 0, 0, 1, 1, 1], 50), isNotNull);
      expect(simplifyRing([0, 0, 0, 1], 50), isNull);
      final zig = <double>[for (var i = 0; i < 5000; i++) ...[50 + (i.isEven ? 0 : 0.01), 20 + i * 0.001]];
      expect(simplifyParkPolygons([ParkPolygon(zig)], maxPoints: 100).fold<int>(0, (n, p) => n + p.pointCount),
          lessThanOrEqualTo(100));
    });
  });

  group('ParkBoundaryOnline', () {
    final hit = _hit(PoiCategory.pota, 'PL-0001', 50.05, 20.05, 'Big Forest National Park');

    test('offline → no request, offline failure', () async {
      var made = 0;
      final p = ParkBoundaryOnline(
          client: () {
            made++;
            return MockClient((_) async => http.Response('{}', 200));
          },
          isOnline: () async => false,
          cache: MemoryParkCache());
      final r = await p.lookup(hit, refKey: osmRefKeys[PoiCategory.pota]);
      expect(r.match, isNull);
      expect(r.failure, ZoneUnavailable.offline);
      expect(made, 0);
      expect(p.requests, 0);
    });

    test('found: one request, cached in memory and persistently; offline later from the cache', () async {
      final cache = MemoryParkCache();
      String? sent;
      final p = ParkBoundaryOnline(
          client: () => MockClient((req) async {
                sent = req.body;
                return http.Response.bytes(utf8.encode(parkFixtureJson()), 200);
              }),
          isOnline: () async => true,
          cache: cache,
          endpoints: const ['https://overpass.example/api/interpreter']);
      final r = await p.lookup(hit, refKey: osmRefKeys[PoiCategory.pota]);
      expect(r.match, isNotNull);
      expect(r.match!.how, 'tag');
      expect(Uri.decodeQueryComponent(sent!.substring(5)), contains('PL-0001'));
      expect(p.requests, 1);
      await p.lookup(hit, refKey: osmRefKeys[PoiCategory.pota]);
      expect(p.requests, 1, reason: 'memory cache');
      expect(cache.entries.keys, ['pota:PL-0001']);

      final later = ParkBoundaryOnline(
          client: () => throw StateError('no request expected'), isOnline: () async => false, cache: cache);
      final c = await later.lookup(hit, refKey: osmRefKeys[PoiCategory.pota]);
      expect(c.fromCache, isTrue);
      expect(c.match!.polygons.length, 2);
      expect(c.match!.polygons.first.outer.first, closeTo(50, 1e-5));
    });

    test('busy: second endpoint tried once, failure not cached; not found is cached for the session', () async {
      var calls = 0;
      final busy = ParkBoundaryOnline(
          client: () => MockClient((_) async {
                calls++;
                return http.Response('rate_limited', 429);
              }),
          isOnline: () async => null, // unknown → try
          cache: MemoryParkCache(),
          endpoints: const ['https://a.example/', 'https://b.example/']);
      expect((await busy.lookup(hit)).failure, ZoneUnavailable.busy);
      expect(calls, 2);
      await busy.lookup(hit);
      expect(calls, 4, reason: 'a failure is retried on the next selection only');

      var n = 0;
      final none = ParkBoundaryOnline(
          client: () => MockClient((_) async {
                n++;
                return http.Response('{"elements":[]}', 200);
              }),
          isOnline: () async => true,
          cache: MemoryParkCache(),
          endpoints: const ['https://a.example/']);
      expect((await none.lookup(hit)).failure, ZoneUnavailable.notFound);
      expect((await none.lookup(hit)).failure, ZoneUnavailable.notFound);
      expect(n, 1);
    });

    test('not found is saved for parkNotFoundMaxAge: no request in a later session; then asked again; '
        'Retry (force) always asks', () async {
      final cache = MemoryParkCache();
      var t = DateTime(2026, 1, 1);
      var n = 0;
      var answer = '{"elements":[]}';
      ParkBoundaryOnline session() => ParkBoundaryOnline(
          client: () => MockClient((_) async {
                n++;
                return http.Response(answer, 200);
              }),
          isOnline: () async => true,
          cache: cache,
          now: () => t,
          endpoints: const ['https://a.example/']);
      expect((await session().lookup(hit)).failure, ZoneUnavailable.notFound);
      expect(n, 1);
      expect((cache.entries['pota:PL-0001'] as Map)['nf'], 1, reason: 'persisted');

      // Next launch (new instance, empty memory), within the TTL: no request.
      t = t.add(ZoneTuning.parkNotFoundMaxAge - const Duration(days: 1));
      final r = await session().lookup(hit);
      expect(r.failure, ZoneUnavailable.notFound);
      expect(r.fromCache, isTrue);
      expect(n, 1);
      // Pinned zones reloaded cache-only: the saved answer, not "not saved".
      expect((await session().lookup(hit, cacheOnly: true)).failure, ZoneUnavailable.notFound);

      // Retry forces a lookup, past this session's and the saved answer.
      final s2 = session();
      await s2.lookup(hit);
      expect(n, 1);
      answer = parkFixtureJson(); // mapped meanwhile
      final forced = await s2.lookup(hit, refKey: osmRefKeys[PoiCategory.pota], force: true);
      expect(n, 2);
      expect(forced.match, isNotNull);
      expect((cache.entries['pota:PL-0001'] as Map).containsKey('nf'), isFalse, reason: 'replaced by the boundary');

      // Past the TTL a saved "not found" is asked again.
      answer = '{"elements":[]}';
      cache.entries = {};
      await session().lookup(hit);
      expect(n, 3);
      t = t.add(ZoneTuning.parkNotFoundMaxAge + const Duration(days: 1));
      await session().lookup(hit);
      expect(n, 4);
    });

    test('saved "not found" answers never push out boundaries; their own cap and TTL', () async {
      final cache = MemoryParkCache();
      var t = DateTime(2026, 1, 1);
      var found = true;
      final p = ParkBoundaryOnline(
          client: () => MockClient((_) async => http.Response(found ? parkFixtureJson() : '{"elements":[]}', 200)),
          isOnline: () async => true,
          cache: cache,
          now: () => t = t.add(const Duration(minutes: 1)));
      for (var i = 0; i < 30; i++) {
        await p.lookup(_hit(PoiCategory.pota, 'PL-${1000 + i}', 50.05, 20.05, 'Big Forest National Park'));
      }
      found = false;
      for (var i = 0; i < ZoneTuning.parkNotFoundMaxEntries + 5; i++) {
        await p.lookup(_hit(PoiCategory.pota, 'PL-${5000 + i}', 50.05, 20.05, 'Nowhere'));
      }
      final nf = cache.entries.values.where((v) => (v as Map)['nf'] == 1).length;
      expect(nf, ZoneTuning.parkNotFoundMaxEntries);
      expect(cache.entries.length - nf, 30, reason: 'every boundary kept');
      expect(cache.entries.containsKey('pota:PL-5000'), isFalse, reason: 'the oldest "not found" dropped');
    });

    test('persistent cache keeps the newest entries only', () async {
      final cache = MemoryParkCache();
      var t = DateTime(2026, 1, 1);
      final p = ParkBoundaryOnline(
          client: () => MockClient((_) async => http.Response(parkFixtureJson(), 200)),
          isOnline: () async => true,
          cache: cache,
          now: () => t = t.add(const Duration(minutes: 1)));
      for (var i = 0; i < 35; i++) {
        await p.lookup(_hit(PoiCategory.pota, 'PL-${1000 + i}', 50.05, 20.05, 'Big Forest National Park'));
      }
      expect(cache.entries.length, 30);
      expect(cache.entries.keys.first, 'pota:PL-1034');
      expect(cache.entries.containsKey('pota:PL-1000'), isFalse);
    });
  });

  group('ZoneSelection', () {
    test('circle at once; summit loading → shown; cleared; a late answer for an old selection is dropped', () async {
      final files = summitFixtureFiles();
      final sel = ZoneSelection(service: ActivationZoneService(summits: SummitZones((n) async => files[n])));
      final bunker = _hit(PoiCategory.bota, 'B/SP-0001', 52, 21);
      sel.select(bunker);
      expect(sel.value.status, ZoneStatus.shown);
      expect(sel.value.shape!.source, ZoneSource.circle);

      final summit = _hit(PoiCategory.sota, 'SP/TA-001', 49.2, 19.9);
      sel.select(summit);
      expect(sel.value.status, ZoneStatus.loading);
      sel.select(bunker); // before the summit answers
      await Future<void>.delayed(Duration.zero);
      await Future<void>.delayed(Duration.zero);
      expect(sel.value.shape!.source, ZoneSource.circle);

      sel.select(summit);
      for (var i = 0; i < 5; i++) {
        await Future<void>.delayed(Duration.zero);
      }
      expect(sel.value.shape!.source, ZoneSource.summit);

      sel.select(null);
      expect(sel.value.shape, isNull);
      sel.select(_hit(PoiCategory.iota, 'EU-001', 50, 0));
      expect(sel.value.status, ZoneStatus.none);
      sel.dispose();
    });
  });

  group('drawing', () {
    test('colours: category colour + alpha; night is pure red', () {
      for (final c in [PoiCategory.sota, PoiCategory.pota, PoiCategory.bota]) {
        final n = ActivationZoneLayer.colors(c, false);
        for (final col in [n.fill, n.border]) {
          expect(col.g, 0, reason: 'night: pure red');
          expect(col.b, 0, reason: 'night: pure red');
        }
        expect(n.fill.a, closeTo(0.16, 0.01));
        final d = ActivationZoneLayer.colors(c, true);
        expect(d.border, Palette.of(true).poi(c));
      }
    });

    Widget mapWith(ActivationZoneShape? zone, {bool day = true}) => MaterialApp(
          home: SizedBox(
            width: 400,
            height: 400,
            child: QthMap(
              dayMode: day,
              showBasemap: false,
              tiles: const NoTiles(),
              initialCenter: const LatLng(52, 21),
              initialZoom: 13,
              zone: zone,
            ),
          ),
        );

    testWidgets('a zone is drawn above the tiles and removed when cleared', (tester) async {
      final shape = ActivationZoneShape.circle(PoiCategory.bota, 52, 21, 1000);
      await tester.pumpWidget(mapWith(shape));
      expect(find.byType(ActivationZoneLayer), findsOneWidget);
      final layer = tester.widget<PolygonLayer>(find.byType(PolygonLayer));
      expect(layer.polygons.single.points.length, 72);
      expect(layer.polygons.single.borderColor, Palette.of(true).poi(PoiCategory.bota));

      await tester.pumpWidget(mapWith(shape, day: false));
      final night = tester.widget<PolygonLayer>(find.byType(PolygonLayer)).polygons.single;
      expect(night.color!.g, 0);
      expect(night.color!.b, 0);
      expect(night.borderColor.g, 0);

      await tester.pumpWidget(mapWith(null));
      expect(find.byType(ActivationZoneLayer), findsNothing);
      expect(find.byType(PolygonLayer), findsNothing);
    });

    testWidgets('park boundary adds the OSM attribution', (tester) async {
      final park = ActivationZoneShape(category: PoiCategory.pota, source: ZoneSource.park, polygons: [
        ActivationZoneShape.polygonFromFlat([52, 21, 52.01, 21, 52.01, 21.01]),
      ]);
      await tester.pumpWidget(mapWith(park));
      expect(find.textContaining('OpenStreetMap'), findsOneWidget);
    });
  });
}
