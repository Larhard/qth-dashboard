import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart' show PolygonLayer;
import 'package:flutter_test/flutter_test.dart';
import 'package:geolocator/geolocator.dart' show Position;
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:latlong2/latlong.dart' show LatLng;
import 'package:qth_dashboard/config/tuning.dart';
import 'package:qth_dashboard/controllers/build_memo.dart';
import 'package:qth_dashboard/controllers/sensor_lifecycle.dart';
import 'package:qth_dashboard/map/activation_zone.dart';
import 'package:qth_dashboard/map/in_zone.dart';
import 'package:qth_dashboard/map/in_zone_layer.dart';
import 'package:qth_dashboard/map/map_tiles.dart';
import 'package:qth_dashboard/map/qth_map.dart';
import 'package:qth_dashboard/map/zone_geometry.dart';
import 'package:qth_dashboard/models/ham_ref.dart';
import 'package:qth_dashboard/models/poi_category.dart';
import 'package:qth_dashboard/models/poi_hit.dart';
import 'package:qth_dashboard/refdata/summit_zones.dart';
import 'package:qth_dashboard/services/activation_zone_service.dart';
import 'package:qth_dashboard/services/in_zone_service.dart';
import 'package:qth_dashboard/services/pinned_zones_service.dart';
import 'package:qth_dashboard/settings/display_settings.dart';
import 'package:qth_dashboard/theme/palette.dart';
import 'package:qth_dashboard/utils/formatting.dart' show SpeedUnit;
import 'package:qth_dashboard/widgets/city_section.dart' show CityVariant;
import 'package:qth_dashboard/widgets/dashboard_vm.dart';
import 'package:qth_dashboard/widgets/in_zone_badge.dart';
import 'package:qth_dashboard/widgets/reference_section.dart';
import 'package:qth_dashboard/widgets/rel_bearing_arrow.dart';

import 'zone_fixtures.dart';

const _degM = 111319.49079327357;

/// A square ring of [halfM] metres around ([lat], [lon]), interleaved.
Float64List _square(double lat, double lon, double halfM) {
  final dLat = halfM / _degM, dLon = halfM / (_degM * math.cos(lat * math.pi / 180));
  return Float64List.fromList([
    lat - dLat, lon - dLon, //
    lat - dLat, lon + dLon,
    lat + dLat, lon + dLon,
    lat + dLat, lon - dLon,
  ]);
}

/// A point [m] metres north of [lat] (polygons: the zone geometry's
/// equatorial metres per degree).
double _north(double lat, double m) => lat + m / _degM;

/// The same for circles (great-circle distance, mean Earth radius).
double _northR(double lat, double m) => lat + m / (6371008.8 * math.pi / 180);

PoiHit _hit(PoiCategory c, String ref, double lat, double lon) =>
    PoiHit.ref(c, HamRef(ref: ref, name: 'N $ref', lat: lat, lon: lon), lat, lon);

bool _pureRed(Color c) => c.g == 0 && c.b == 0;

Future<void> _settle() async {
  for (var i = 0; i < 8; i++) {
    await Future<void>.delayed(Duration.zero);
  }
}

Future<CommonArea> _syncRunner(List<GeoRegion> z, int _) async => commonArea(z);

void main() {
  group('InZoneTarget / evaluator geometry', () {
    test('square: inside with distance to the boundary, outside, bounding-box shortcut', () {
      final t = InZoneTarget.region('a', [
        [_square(50, 20, 500)]
      ]);
      expect(t.signedDistanceM(50, 20), closeTo(500, 2));
      expect(t.signedDistanceM(_north(50, 400), 20), closeTo(100, 2));
      expect(t.signedDistanceM(_north(50, 530), 20), closeTo(-30, 2));
      // Far away: only a lower bound, still negative.
      final far = t.signedDistanceM(_north(50, 5000), 20, farM: 100);
      expect(far, lessThan(-100));
    });

    test('holes are outside; multipolygon: inside any part', () {
      final region = <GeoPolygon>[
        [_square(50, 20, 500), _square(50, 20, 100)], // ring with a hole
        [_square(50, 20.1, 200)], // second part ~7 km east
      ];
      final t = InZoneTarget.region('p', region);
      expect(t.signedDistanceM(50, 20), closeTo(-100, 2), reason: 'centre of the hole');
      expect(t.signedDistanceM(_north(50, 300), 20), closeTo(200, 2));
      expect(t.signedDistanceM(50, 20.1), closeTo(200, 2));
      expect(t.signedDistanceM(50, 20.05), lessThan(-1000));
    });

    test('ring orientation does not matter (even-odd)', () {
      final sq = _square(50, 20, 300);
      final rev = Float64List(sq.length);
      for (var i = 0; i < sq.length ~/ 2; i++) {
        rev[2 * i] = sq[sq.length - 2 - 2 * i];
        rev[2 * i + 1] = sq[sq.length - 1 - 2 * i];
      }
      final a = InZoneTarget.region('a', [
        [sq]
      ]);
      final b = InZoneTarget.region('b', [
        [rev]
      ]);
      expect(a.signedDistanceM(50, 20), closeTo(b.signedDistanceM(50, 20), 1e-6));
    });

    test('circle: exact', () {
      final t = InZoneTarget.circle('c', 49.2, 19.9, 1000);
      expect(t.signedDistanceM(49.2, 19.9), closeTo(1000, 0.01));
      expect(t.signedDistanceM(_northR(49.2, 990), 19.9), closeTo(10, 0.01));
      expect(t.signedDistanceM(_northR(49.2, 1100), 19.9), closeTo(-100, 0.01));
    });

    test('antimeridian: a zone across ±180° works from both sides', () {
      final ring = Float64List.fromList([-17.01, 179.99, -17.01, -179.99, -16.99, -179.99, -16.99, 179.99]);
      final t = InZoneTarget.region('fiji', [
        [ring]
      ]);
      expect(t.signedDistanceM(-17, 179.999), greaterThan(0));
      expect(t.signedDistanceM(-17, -179.999), greaterThan(0));
      expect(t.signedDistanceM(-17, 179.98), lessThan(0));
      expect(t.signedDistanceM(-17, -179.98), lessThan(0));
      final c = InZoneTarget.circle('c', -17, 179.9995, 200);
      expect(c.signedDistanceM(-17, -179.9995), greaterThan(0));
    });

    test('empty region never matches', () {
      final t = InZoneTarget.region('e', const []);
      expect(t.isEmpty, isTrue);
      final ev = InZoneEvaluator()..setTargets([t]);
      expect(ev.evaluate(50, 20, 5).readings, isEmpty);
    });
  });

  group('hysteresis', () {
    test('inside / edge / outside with the edge band max(accuracy, 25 m)', () {
      final ev = InZoneEvaluator()
        ..setTargets([
          InZoneTarget.region('a', [
            [_square(50, 20, 500)]
          ])
        ]);
      expect(ev.evaluate(50, 20, 5).readings['a']!.status, InZoneStatus.inside);
      final ev2 = InZoneEvaluator()..setTargets(ev.targets);
      expect(ev2.evaluate(_north(50, 480), 20, 5).readings['a']!.status, InZoneStatus.edge, reason: '20 m inside');
      final ev3 = InZoneEvaluator()..setTargets(ev.targets);
      expect(ev3.evaluate(_north(50, 460), 20, 50).readings['a']!.status, InZoneStatus.edge,
          reason: '40 m inside, accuracy 50 m');
      final ev4 = InZoneEvaluator()..setTargets(ev.targets);
      expect(ev4.evaluate(_north(50, 560), 20, 5).readings['a']!.status, InZoneStatus.outside);
    });

    test('enter once inside by ≥ accuracy, leave once outside by ≥ accuracy + 10 m; jitter does not flap', () {
      final ev = InZoneEvaluator()
        ..setTargets([
          InZoneTarget.region('a', [
            [_square(50, 20, 500)]
          ])
        ]);
      // Distances inside the zone (positive) along a walk, accuracy 8 m.
      InZoneUpdate at(double insideM) => ev.evaluate(_north(50, 500 - insideM), 20, 8);
      expect(at(-100).readings['a']!.entered, isFalse); // first reading: no event
      expect(at(-3).entered, isEmpty);
      expect(at(5).entered, isEmpty, reason: '5 m < accuracy 8 m');
      final e = at(9);
      expect(e.entered, ['a']);
      expect(e.readings['a']!.status, InZoneStatus.edge);
      // Jitter around the boundary: stays entered, no new event.
      for (final d in [2.0, -5.0, 4.0, -12.0, 6.0, -17.0]) {
        final u = at(d);
        expect(u.entered, isEmpty, reason: 'jitter $d');
        expect(u.readings['a']!.entered, isTrue, reason: 'jitter $d');
      }
      expect(at(-19).readings['a']!.entered, isFalse, reason: '19 m ≥ 8 + 10 m outside');
      expect(at(7).entered, isEmpty);
      expect(at(9).entered, ['a'], reason: 'entered again');
    });

    test('shown status changes back only after the display hysteresis', () {
      final ev = InZoneEvaluator()
        ..setTargets([
          InZoneTarget.region('a', [
            [_square(50, 20, 500)]
          ])
        ]);
      InZoneStatus at(double insideM) => ev.evaluate(_north(50, 500 - insideM), 20, 5).readings['a']!.status;
      expect(at(30), InZoneStatus.inside);
      expect(at(22), InZoneStatus.inside, reason: 'within 5 m of the 25 m band');
      expect(at(19), InZoneStatus.edge);
      expect(at(24), InZoneStatus.edge);
      expect(at(25), InZoneStatus.inside);
      expect(at(-30), InZoneStatus.outside);
      expect(at(-21), InZoneStatus.outside);
      expect(at(-19), InZoneStatus.edge);
    });

    test('zone set changes keep the state of the zones that stay', () {
      final a = InZoneTarget.circle('a', 50, 20, 100);
      final b = InZoneTarget.circle('b', 50, 20, 100);
      final ev = InZoneEvaluator()..setTargets([a]);
      ev.evaluate(50, 20, 5);
      ev.setTargets([a, b]);
      final u = ev.evaluate(50, 20, 5);
      expect(u.entered, isEmpty, reason: 'b is new, a was already in');
      expect(u.readings.keys, ['a', 'b']);
    });

    test('cost: 12 zones incl. a 1000-vertex park, < 1 ms per fix', () {
      // 1000-vertex star-shaped "park" around 50,20 (~5 km).
      final park = Float64List(2000);
      for (var i = 0; i < 1000; i++) {
        final a = 2 * math.pi * i / 1000;
        final r = 5000 + 400 * math.sin(7 * a);
        park[2 * i] = 50 + r * math.sin(a) / _degM;
        park[2 * i + 1] = 20 + r * math.cos(a) / (_degM * math.cos(50 * math.pi / 180));
      }
      final targets = <InZoneTarget>[
        InZoneTarget.region('park', [
          [park]
        ]),
        for (var i = 0; i < 6; i++) InZoneTarget.circle('c$i', 50 + i * 0.001, 20, 1000),
        for (var i = 0; i < 5; i++)
          InZoneTarget.region('s$i', [
            [_square(50.01 + i * 0.002, 20.01, 150)]
          ]),
      ];
      expect(targets.fold<int>(0, (n, t) => n + t.vertexCount), greaterThanOrEqualTo(1000));
      final ev = InZoneEvaluator()..setTargets(targets);
      for (var i = 0; i < 200; i++) {
        ev.evaluate(50 + i * 1e-5, 20, 6); // warm-up (JIT)
      }
      const n = 2000;
      final sw = Stopwatch()..start();
      for (var i = 0; i < n; i++) {
        ev.evaluate(50.001 + (i % 50) * 1e-4, 20.0005, 6);
      }
      sw.stop();
      final perFixUs = sw.elapsedMicroseconds / n;
      // ignore: avoid_print
      print('in-zone evaluation: ${perFixUs.toStringAsFixed(1)} µs per fix (12 zones, 1000-vertex park)');
      expect(perFixUs, lessThan(1000));
    });
  });

  group('InZoneService', () {
    final summitFiles = summitFixtureFiles();
    // SP/TA-001: a ~220 × 145 m box around 49.2, 19.9 with a small hole.
    final summit = _hit(PoiCategory.sota, 'SP/TA-001', 49.2, 19.9);
    final bunker = _hit(PoiCategory.bota, 'B/SP-0001', 49.2, 19.905); // 1 km circle
    final park = _hit(PoiCategory.pota, 'PL-0001', 49.2, 19.9);

    late int requests;
    late MemoryPinStore store;
    late ValueNotifier<InZoneHighlight> highlight;

    ActivationZoneService zones({bool online = true}) => ActivationZoneService(
        summits: SummitZones((n) async => summitFiles[n]),
        parks: ParkBoundaryOnline(
            client: () => MockClient((_) async {
                  requests++;
                  return http.Response(parkFixtureJson(), 200);
                }),
            isOnline: () async => online,
            cache: MemoryParkCache()));

    ({InZoneService svc, PinnedZones pins}) make() {
      final z = zones();
      final pins = PinnedZones(store: store, service: z, parkCacheOnly: true, runner: _syncRunner);
      final svc = InZoneService(pins: pins, zones: z, store: store, highlight: highlight)..attach();
      return (svc: svc, pins: pins);
    }

    setUp(() {
      requests = 0;
      store = MemoryPinStore();
      highlight = ValueNotifier(InZoneHighlight.none);
    });

    test('current POI circle: IN ZONE / EDGE / nothing, notified only on a change', () async {
      final m = make();
      var notes = 0;
      m.svc.addListener(() => notes++);
      m.svc.setCurrent(bunker);
      m.svc.onFix(49.2, 19.905, 5);
      expect(m.svc.summary.current, InZoneStatus.inside);
      expect(notes, 1);
      m.svc.onFix(49.20001, 19.905, 5);
      m.svc.onFix(49.20002, 19.905, 5);
      expect(notes, 1, reason: 'same status → no rebuild');
      m.svc.onFix(_northR(49.2, 990), 19.905, 5);
      expect(m.svc.summary.current, InZoneStatus.edge);
      m.svc.onFix(_northR(49.2, 1200), 19.905, 5);
      expect(m.svc.summary.isEmpty, isTrue);
      expect(highlight.value.isEmpty, isTrue);
      expect(requests, 0);
    });

    test('summit (bundled polygon) as the current POI; a hole is outside', () async {
      final m = make();
      m.svc.setCurrent(summit);
      expect(m.svc.currentLoads, 1);
      await _settle();
      m.svc.onFix(49.1992, 19.9008, 5); // inside the box, near a corner, ~22 m from the edge
      expect(m.svc.summary.current, isNotNull);
      m.svc.onFix(49.2008, 19.9, 1); // ~22 m inside the top edge
      expect(m.svc.summary.current, InZoneStatus.edge);
      // Moving to another POI with the same key does not reload.
      m.svc.setCurrent(_hit(PoiCategory.sota, 'sp/ta-001', 49.2, 19.9));
      expect(m.svc.currentLoads, 1);
    });

    test('a park without a saved boundary: no indicator and NO request, even online (cacheOnly)', () async {
      final m = make();
      m.svc.setCurrent(park);
      await _settle();
      m.svc.onFix(49.2, 19.9, 5);
      expect(m.svc.summary.isEmpty, isTrue);
      expect(requests, 0);
    });

    test('pinned zones of other references: listed inside first; current excluded; map highlight', () async {
      final m = make();
      m.pins.pin(bunker);
      m.pins.pin(summit);
      await _settle();
      m.svc.setCurrent(_hit(PoiCategory.bota, 'B/SP-0001', 49.2, 19.905)); // current = a pinned one
      m.svc.onFix(49.2, 19.9005, 5); // inside the summit box and the bunker circle
      final s = m.svc.summary;
      expect(s.current, InZoneStatus.inside);
      expect(s.pinned.map((e) => e.code), ['SP/TA-001']);
      expect(s.pinned.single.status, isNot(InZoneStatus.outside));
      expect(InZoneBadge.textOf(s), 'IN ZONE +1');
      // Pinned current: drawn with the pins (no separate current shape).
      expect(highlight.value.current, isNull);
      expect(highlight.value.pinned.length, 2);
      expect(highlight.value.pinned.every((h) => m.pins.shapes.any((p) => identical(p, h))), isTrue);
      // No current POI: the pinned zones alone.
      m.svc.setCurrent(null);
      expect(InZoneBadge.textOf(m.svc.summary), anyOf('B/SP-0001 +1', 'SP/TA-001 +1'));
      expect(m.svc.summary.pinned.first.status, InZoneStatus.inside);
      // Unpinning drops it.
      m.pins.unpin(m.pins.pins.first.key);
      m.pins.unpin(m.pins.pins.first.key);
      expect(m.svc.summary.isEmpty, isTrue);
      expect(requests, 0);
    });

    test('a current POI that is not pinned is highlighted on its own', () async {
      final m = make();
      m.svc.setCurrent(bunker);
      m.svc.onFix(49.2, 19.905, 5);
      expect(highlight.value.current, isNotNull);
      expect(highlight.value.drawable(const []), [highlight.value.current]);
    });

    test('entry alert: off by default; on → one alert per entry, none for jitter or already inside', () async {
      final m = make();
      final alerts = <String>[];
      m.svc.onEntered = (e) => alerts.add(e.code);
      expect(m.svc.alertEnabled, isFalse);
      m.svc.setCurrent(bunker);
      m.svc.onFix(_northR(49.2, 1100), 19.905, 5);
      m.svc.onFix(49.2, 19.905, 5);
      expect(alerts, isEmpty, reason: 'setting off');
      m.svc.alertEnabled = true;
      expect(store.values[InZoneService.alertKey], true);
      m.svc.onFix(_northR(49.2, 1100), 19.905, 5); // leave
      m.svc.onFix(_northR(49.2, 990), 19.905, 5); // 10 m inside
      expect(alerts, ['B/SP-0001']);
      m.svc.onFix(_northR(49.2, 1005), 19.905, 5); // 5 m outside: jitter
      m.svc.onFix(_northR(49.2, 992), 19.905, 5);
      expect(alerts, ['B/SP-0001']);
      // A zone you are already in when it appears (pin it now) is not "entered".
      m.svc.onFix(49.2, 19.9005, 5); // in the summit box (not pinned yet), still in the bunker circle
      m.pins.pin(summit);
      await _settle();
      m.svc.onFix(49.2, 19.9005, 5);
      m.svc.onFix(49.20001, 19.9005, 5);
      expect(m.svc.summary.pinned.single.code, 'SP/TA-001');
      expect(alerts, ['B/SP-0001']);
      // Setting persisted for a new service.
      expect(InZoneService(store: store, pins: m.pins).alertEnabled, isTrue);
    });
  });

  group('dashboard badge', () {
    final bunker = _hit(PoiCategory.bota, 'B/SP-0001', 49.2, 19.905);
    InZoneEntry entry(String code, InZoneStatus s) =>
        InZoneEntry('sota:$code', code, s, true, _hit(PoiCategory.sota, code, 49.2, 19.9));

    test('texts', () {
      expect(InZoneBadge.textOf(InZoneSummary.none), isNull);
      expect(InZoneBadge.textOf(const InZoneSummary(current: InZoneStatus.inside)), 'IN ZONE');
      expect(InZoneBadge.textOf(const InZoneSummary(current: InZoneStatus.edge)), 'EDGE');
      expect(InZoneBadge.textOf(InZoneSummary(pinned: [entry('SP/BZ-001', InZoneStatus.inside)])), 'SP/BZ-001');
      expect(
          InZoneBadge.textOf(InZoneSummary(
              pinned: [entry('SP/BZ-001', InZoneStatus.inside), entry('SP/BZ-002', InZoneStatus.edge)])),
          'SP/BZ-001 +1');
      expect(InZoneBadge.textOf(InZoneSummary(pinned: [entry('SP/BZ-001', InZoneStatus.edge)])), 'SP/BZ-001 edge');
    });

    DashboardVm vm(bool day) => DashboardVm(
          dayMode: day,
          timeUtc: false,
          speedUnit: SpeedUnit.values.first,
          locatorType: LocatorType.maidenhead,
          coordFormat: CoordFormat.degMinDec,
          gpsOnLock: false,
          pocketLockEnabled: false,
          holdTarget: null,
          clearProgress: 0,
          position: Position(
              latitude: 49.2,
              longitude: 19.905,
              timestamp: DateTime(2026),
              accuracy: 5,
              altitude: 900,
              altitudeAccuracy: 3,
              heading: 0,
              headingAccuracy: 0,
              speed: 0,
              speedAccuracy: 0),
          heading: 0,
          headingColor: Palette.of(day).gps,
          secondaryHeadingColor: Palette.of(day).gps,
          sourceLabel: 'MAG',
          headingValid: true,
          windRose: false,
          sourceAuto: true,
          trackBearing: null,
          lastValidGpsHeading: null,
          compassNotifier: ValueNotifier(0),
          markers: const [],
          nearestPoi: bunker,
          poiColor: Palette.of(day).poi(PoiCategory.bota),
          poiSubColor: Palette.of(day).poiSub(PoiCategory.bota),
          latStr: '',
          lonStr: '',
          locStr: '',
          altMeters: 900,
          accuracyMeters: 5,
          gpsClockOffset: Duration.zero,
          gpsStaleSeconds: 0,
        );

    final opened = <String>[];
    final actions = DashboardActions(
      toggleHeadingArrowMode: () {},
      toggleHeadingSource: () {},
      toggleCoordFormat: () {},
      toggleLocatorType: () {},
      toggleTimeZone: () {},
      cycleSpeedUnit: () {},
      cyclePoi: () {},
      toggleGpsLock: () {},
      togglePocketLock: () {},
      openWaypoints: () {},
      addMob: () {},
      copy: (_) {},
      showPoiDetails: (h) => opened.add(h.ref!.ref),
      startClear: (_) {},
      cancelClear: () {},
    );

    final worst = InZoneSummary(current: InZoneStatus.inside, pinned: [
      entry('SP/BZ-001', InZoneStatus.inside),
      entry('SP/BZ-002', InZoneStatus.inside),
    ]);
    final pinnedOnly = InZoneSummary(pinned: [
      entry('SP/BZ-0011-VERYLONGCODE', InZoneStatus.inside),
      entry('SP/BZ-002', InZoneStatus.inside),
    ]);

    for (final (w, h, variant, label) in [
      (360.0, 800.0, CityVariant.portrait, 'portrait 360×800'),
      (800.0, 360.0, CityVariant.landscape, 'landscape 800×360'),
      (360.0, 800.0, CityVariant.compact, 'compact (anchoring)'),
    ]) {
      testWidgets('no overflow at $label with the widest badges', (tester) async {
        tester.view.physicalSize = Size(w, h);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);
        // Section width as on the dashboard: portrait padding 20 + 20; landscape
        // right column ≈ 60 % minus padding / divider.
        final sectionW = variant == CityVariant.landscape ? (w - 32 - 12) * 0.6 - 15 : w - 40;
        for (final s in [worst, pinnedOnly, const InZoneSummary(current: InZoneStatus.edge)]) {
          for (final day in [true, false]) {
            await tester.pumpWidget(MaterialApp(
              home: Scaffold(
                body: Align(
                  alignment: Alignment.topLeft,
                  child: SizedBox(
                    width: sectionW,
                    child: ReferenceSection(
                        hit: bunker, vm: vm(day), actions: actions, variant: variant, inZone: s,
                        onTapPinnedZone: (e) => opened.add('pin:${e.code}')),
                  ),
                ),
              ),
            ));
            expect(tester.takeException(), isNull, reason: '$label $s day=$day');
            expect(find.byType(InZoneBadge), findsOneWidget);
          }
        }
      });
    }

    testWidgets('tap: the POI details (current) or the pinned reference', (tester) async {
      opened.clear();
      Future<void> pump(InZoneSummary s) => tester.pumpWidget(MaterialApp(
            home: Scaffold(
              body: SizedBox(
                width: 320,
                child: ReferenceSection(
                    hit: bunker, vm: vm(true), actions: actions, variant: CityVariant.portrait, inZone: s,
                    onTapPinnedZone: (e) => opened.add('pin:${e.code}')),
              ),
            ),
          ));
      await pump(const InZoneSummary(current: InZoneStatus.inside));
      await tester.tap(find.byKey(const ValueKey('inZoneBadge')));
      await pump(InZoneSummary(pinned: [entry('SP/BZ-001', InZoneStatus.inside)]));
      await tester.tap(find.byKey(const ValueKey('inZoneBadge')));
      expect(opened, ['B/SP-0001', 'pin:SP/BZ-001']);
      await pump(InZoneSummary.none);
      expect(find.byType(InZoneBadge), findsNothing);
    });

    testWidgets('night: badge colours are pure red / black', (tester) async {
      for (final s in [const InZoneSummary(current: InZoneStatus.inside), const InZoneSummary(current: InZoneStatus.edge)]) {
        await tester.pumpWidget(MaterialApp(
          home: Scaffold(
            body: SizedBox(
              width: 320,
              child: ReferenceSection(hit: bunker, vm: vm(false), actions: actions, variant: CityVariant.portrait, inZone: s),
            ),
          ),
        ));
        final badge = find.byType(InZoneBadge);
        for (final t in tester.widgetList<Text>(find.descendant(of: badge, matching: find.byType(Text)))) {
          expect(_pureRed(t.style!.color!), isTrue);
        }
        for (final c in tester.widgetList<Container>(find.descendant(of: badge, matching: find.byType(Container)))) {
          final d = c.decoration as BoxDecoration;
          if (d.color != null) expect(_pureRed(d.color!), isTrue);
          expect(_pureRed((d.border as Border).top.color), isTrue);
        }
      }
      expect(_pureRed(Palette.of(false).mapZoneInside), isTrue);
      expect(_pureRed(Palette.of(false).inZoneOnBadge), isTrue);
      expect(_pureRed(InZoneHighlight.colors(false).fill), isTrue);
      expect(_pureRed(InZoneHighlight.colors(false).border), isTrue);
    });

    testWidgets('settings switch: off by default, toggles the stored setting', (tester) async {
      final st = MemoryPinStore();
      final svc = InZoneService(store: st, pins: PinnedZones(store: MemoryPinStore()));
      await tester.pumpWidget(MaterialApp(home: Scaffold(body: InZoneAlertSwitchTile(dayMode: false, service: svc))));
      expect(tester.widget<SwitchListTile>(find.byType(SwitchListTile)).value, isFalse);
      await tester.tap(find.byType(SwitchListTile));
      await tester.pump();
      expect(svc.alertEnabled, isTrue);
      expect(st.values[InZoneService.alertKey], true);
    });

    testWidgets('rebuild containment: a heading change rebuilds the arrow, not the memoised section', (tester) async {
      final heading = ValueNotifier<double>(0);
      final memo = MemoWidget();
      late StateSetter set;
      var h = 0.0;
      final v = vm(true);
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: StatefulBuilder(builder: (context, s) {
            set = s;
            heading.value = h; // as the dashboard does in build
            return SizedBox(
              width: 320,
              child: memo.get(
                  [bunker, CityVariant.portrait, v.dayMode, v.position],
                  () => ReferenceSection(
                      hit: bunker, vm: v, actions: actions, variant: CityVariant.portrait, headingListenable: heading)),
            );
          }),
        ),
      ));
      final section = tester.widget(find.byType(ReferenceSection));
      for (var i = 1; i <= 10; i++) {
        set(() => h = i * 10.0); // compass tick
        await tester.pump();
        expect(tester.takeException(), isNull);
      }
      expect(memo.builds, 1, reason: 'the section was built once for 11 parent builds');
      expect(identical(tester.widget(find.byType(ReferenceSection)), section), isTrue);
      expect(tester.widget<RelBearingArrow>(find.byType(RelBearingArrow)).heading, 100);
      heading.dispose();
    });
  });

  group('map highlight', () {
    final shape = ActivationZoneShape.circle(PoiCategory.bota, 52, 21, 1000);
    final pinnedShape = ActivationZoneShape.circle(PoiCategory.sota, 52, 21.001, 300);

    test('drawable: pinned only while the map draws them; current always', () {
      final h = InZoneHighlight(pinned: [pinnedShape], current: shape);
      expect(h.drawable(const []), [shape]);
      expect(h.drawable([pinnedShape]), [pinnedShape, shape]);
    });

    Widget map(ValueNotifier<InZoneHighlight> n, {List<ActivationZoneShape> pinned = const [], bool day = true}) =>
        MaterialApp(
          home: SizedBox(
            width: 400,
            height: 400,
            child: QthMap(
              dayMode: day,
              showBasemap: false,
              tiles: const NoTiles(),
              initialCenter: const LatLng(52, 21),
              initialZoom: 13,
              pinnedZones: pinned,
            ),
          ),
        );

    testWidgets('the zone you are in is drawn thicker in mapZoneInside; nothing when none', (tester) async {
      final n = InZoneHighlight.notifier;
      addTearDown(() => n.value = InZoneHighlight.none);
      n.value = InZoneHighlight.none;
      await tester.pumpWidget(map(n));
      expect(find.byType(PolygonLayer), findsNothing);
      n.value = InZoneHighlight(current: shape);
      await tester.pump();
      final poly = tester.widget<PolygonLayer>(find.byType(PolygonLayer)).polygons.single;
      expect(poly.borderStrokeWidth, InZoneTuning.mapStrokeWidth);
      expect(poly.borderColor, Palette.of(true).mapZoneInside);
      await tester.pumpWidget(map(n, day: false));
      final night = tester.widget<PolygonLayer>(find.byType(PolygonLayer)).polygons.single;
      expect(_pureRed(night.borderColor), isTrue);
      expect(_pureRed(night.color!), isTrue);
      // A pinned zone you are in: highlighted on top of the pinned layer.
      n.value = InZoneHighlight(pinned: [pinnedShape]);
      await tester.pumpWidget(map(n, pinned: [pinnedShape]));
      final layers = tester.widgetList<PolygonLayer>(find.byType(PolygonLayer)).toList();
      expect(layers.length, 2);
      expect(layers.last.polygons.single.borderStrokeWidth, InZoneTuning.mapStrokeWidth);
      // Pins hidden → not highlighted.
      await tester.pumpWidget(map(n));
      expect(find.byType(PolygonLayer), findsNothing);
    });
  });

  group('battery fixes', () {
    test('MSL altitude only for the screen-on stream', () {
      expect(SensorLifecycle.useMslAltitude(background: false), isTrue);
      expect(SensorLifecycle.useMslAltitude(background: true), isFalse);
    });

    test('LazyValue computes once until invalidated (dashboard fallback category colour)', () {
      final lazy = LazyValue<PoiCategory>();
      var lookups = 0;
      PoiCategory lookup() {
        lookups++;
        return PoiCategory.sota;
      }

      for (var i = 0; i < 50; i++) {
        expect(lazy.get(lookup), PoiCategory.sota);
      }
      expect(lookups, 1);
      lazy.invalidate();
      lazy.get(lookup);
      expect(lookups, 2);
      expect(lazy.computes, 2);
    });

    test('MemoWidget rebuilds only when a key changes', () {
      final m = MemoWidget();
      final a = m.get([1, 'x'], () => const SizedBox());
      expect(identical(m.get([1, 'x'], () => const SizedBox(width: 1)), a), isTrue);
      m.get([2, 'x'], () => const SizedBox(width: 2));
      expect(m.builds, 2);
    });
  });
}
