import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:qth_dashboard/config/tuning.dart';
import 'package:qth_dashboard/map/activation_zone.dart';
import 'package:qth_dashboard/map/zone_geometry.dart';
import 'package:qth_dashboard/models/ham_ref.dart';
import 'package:qth_dashboard/models/pinned_zone.dart';
import 'package:qth_dashboard/models/poi_category.dart';
import 'package:qth_dashboard/models/poi_hit.dart';
import 'package:qth_dashboard/refdata/ref_table.dart';
import 'package:qth_dashboard/refdata/summit_zones.dart';
import 'package:qth_dashboard/services/activation_zone_service.dart';
import 'package:qth_dashboard/services/pinned_zones_service.dart';
import 'package:qth_dashboard/services/zone_overlap_finder.dart';
import 'package:qth_dashboard/theme/palette.dart';
import 'package:qth_dashboard/utils/formatting.dart' show SpeedUnit;
import 'package:qth_dashboard/widgets/pinned_zones_ui.dart';

import 'zone_fixtures.dart';

PoiHit _hit(PoiCategory c, String ref, double lat, double lon, [String name = 'X']) =>
    PoiHit.ref(c, HamRef(ref: ref, name: name, lat: lat, lon: lon), lat, lon);

RefTable _table(List<(String, double, double)> rows) => RefTable.fromColumns(
      [for (final r in rows) '${r.$1}\tName ${r.$1}\t${r.$2}\t${r.$3}\t0\t0\t0\t'],
      Float64List.fromList([for (final r in rows) r.$2]),
      Float64List.fromList([for (final r in rows) r.$3]),
    );

Future<void> _settle() async {
  for (var i = 0; i < 8; i++) {
    await Future<void>.delayed(Duration.zero);
  }
}

Future<CommonArea> _syncRunner(List<GeoRegion> z, int _) async => commonArea(z);
Future<List<bool>> _syncOverlap(GeoRegion b, List<GeoRegion> o, int _) async => [for (final r in o) zonesOverlap(b, r)];

/// Counts requests; answers with [body].
class _Net {
  int requests = 0;
  final String body;
  _Net(this.body);
  http.Client client() => MockClient((_) async {
        requests++;
        return http.Response(body, 200);
      });
}

void main() {
  final summitFiles = summitFixtureFiles();
  final summit = _hit(PoiCategory.sota, 'SP/TA-001', 49.2, 19.9);
  final bunker = _hit(PoiCategory.bota, 'B/SP-0001', 49.2, 19.9);
  final tower = _hit(PoiCategory.tota, 'T/SP-001', 49.2005, 19.9005);
  final farBunker = _hit(PoiCategory.bota, 'B/SP-0009', 49.3, 19.9);
  final park = _hit(PoiCategory.pota, 'PL-0001', 50.05, 20.05, 'Big Forest National Park');

  PinnedZones pins({MemoryPinStore? store, ParkBoundaryOnline? parks, bool parkCacheOnly = true}) => PinnedZones(
        store: store ?? MemoryPinStore(),
        service: ActivationZoneService(
            summits: SummitZones((n) async => summitFiles[n]),
            parks: parks ?? ParkBoundaryOnline(isOnline: () async => false, cache: MemoryParkCache())),
        parkCacheOnly: parkCacheOnly,
        runner: _syncRunner,
      );

  group('PinnedZoneRef', () {
    test('json round trip, key ignores letter case, malformed / duplicates / over the cap dropped', () {
      final p = PinnedZoneRef.ofHit(summit);
      final back = PinnedZoneRef.fromJson(p.toJson())!;
      expect(back.key, 'sota:SP/TA-001');
      expect(back.lat, 49.2);
      expect(back.label, 'SP/TA-001 X');
      expect(PinnedZoneRef.keyOf(PoiCategory.sota, 'sp/ta-001'), back.key);
      final list = PinnedZoneRef.decodeList([
        p.toJson(),
        p.toJson(), // duplicate
        {'c': 'city_large', 'r': 'x', 'la': 1, 'lo': 2}, // not a reference
        {'c': 'sota', 'r': '', 'la': 1, 'lo': 2},
        {'c': 'sota', 'r': 'A', 'la': 100, 'lo': 2},
        'junk',
        for (var i = 0; i < 20; i++) PinnedZoneRef.ofHit(_hit(PoiCategory.bota, 'B/$i', 50, 20)).toJson(),
      ], ZoneTuning.maxPinned);
      expect(list.length, ZoneTuning.maxPinned);
      expect(list.first.key, p.key);
      expect(PinnedZoneRef.decodeList('nope', 12), isEmpty);
    });
  });

  group('PinnedZones', () {
    test('pin a circle and a summit → common area; unpin → none; persisted', () async {
      final store = MemoryPinStore();
      final z = pins(store: store);
      expect(z.pin(bunker), PinResult.pinned);
      expect(z.shapes.single.source, ZoneSource.circle);
      expect(z.common.status, CommonStatus.none, reason: 'one zone: no common area');
      expect(z.pin(bunker), PinResult.alreadyPinned);
      expect(z.pin(summit), PinResult.pinned);
      expect(z.stateOf(PinnedZoneRef.keyOfHit(summit)).status, ZoneStatus.loading);
      await _settle();
      expect(z.shapes.length, 2);
      expect(z.common.status, CommonStatus.ready);
      expect(z.common.estimated, isTrue);
      // The summit fixture's square (~ 220 × 145 m) minus its hole lies inside the 1 km circle.
      final summitArea = regionAreaM2(regionOfShape(z.shapes[1]));
      expect(z.common.area.areaM2, closeTo(summitArea, summitArea * 0.02));
      expect(z.common.polygons, isNotEmpty);
      expect((store.values[PinnedZones.storageKey] as List).length, 2);

      z.unpin(PinnedZoneRef.keyOfHit(bunker));
      expect(z.common.status, CommonStatus.none);
      expect((store.values[PinnedZones.storageKey] as List).length, 1);
      z.clear();
      expect(z.isEmpty, isTrue);
      expect(store.values[PinnedZones.storageKey], isEmpty);
    });

    test('common area is recomputed only when the shown set changes', () async {
      final z = pins();
      z.pin(bunker);
      z.pin(tower);
      await _settle();
      final runs = z.commonRuns;
      expect(runs, 1);
      z.setVisible(false);
      z.setVisible(true);
      z.ensureLoaded(); // all loaded: nothing to do
      expect(z.commonRuns, runs);
      expect(z.common.area.isEmpty, isFalse);
      expect(z.common.estimated, isFalse, reason: 'two circles: exact');
    });

    test('a late answer for an unpinned zone is dropped', () async {
      final gate = Completer<Uint8List?>();
      final z = PinnedZones(
        store: MemoryPinStore(),
        service: ActivationZoneService(
            summits: SummitZones((n) async {
          if (n != 'index.json') await gate.future;
          return summitFiles[n];
        })),
        runner: _syncRunner,
      );
      z.pin(summit);
      z.unpin(PinnedZoneRef.keyOfHit(summit));
      gate.complete(null);
      await _settle();
      expect(z.isEmpty, isTrue);
      expect(z.stateOf(PinnedZoneRef.keyOfHit(summit)).status, ZoneStatus.none);
    });

    test('cap: the 13th pin is refused; no-zone programs are refused', () {
      final z = pins();
      for (var i = 0; i < ZoneTuning.maxPinned; i++) {
        expect(z.pin(_hit(PoiCategory.bota, 'B/SP-$i', 50 + i * 0.001, 20)), PinResult.pinned);
      }
      expect(z.isFull, isTrue);
      expect(z.pin(_hit(PoiCategory.bota, 'B/SP-99', 51, 20)), PinResult.full);
      expect(z.pin(_hit(PoiCategory.iota, 'EU-001', 50, 0)), PinResult.noZone);
      expect(pinnedCountText(12), '12 of 12 (max)');
    });

    test('reload: circles and summits from storage, visibility persisted', () async {
      final store = MemoryPinStore();
      final a = pins(store: store)
        ..pin(bunker)
        ..pin(summit)
        ..setVisible(false);
      await _settle();
      expect(store.values[PinnedZones.visibleKey], false);
      final b = pins(store: store);
      expect(b.pins.map((p) => p.key), a.pins.map((p) => p.key));
      expect(b.visible, isFalse);
      expect(b.shapes, isEmpty, reason: 'nothing loaded before ensureLoaded');
      b.ensureLoaded();
      expect(b.common.status, CommonStatus.computing, reason: 'waits for the summit');
      await _settle();
      expect(b.shapes.length, 2);
      expect(b.common.status, CommonStatus.ready);
      expect(b.commonRuns, 1, reason: 'one computation once every zone has arrived');
    });

    test('reload offline on the phone: a park with no saved boundary → unavailable, no request', () async {
      final net = _Net(parkFixtureJson());
      final cache = MemoryParkCache();
      final inPark = _hit(PoiCategory.bota, 'B/SP-0100', 50.05, 20.05);
      final store = MemoryPinStore()
        ..values[PinnedZones.storageKey] = [PinnedZoneRef.ofHit(park).toJson(), PinnedZoneRef.ofHit(inPark).toJson()];
      final z = pins(
          store: store,
          parks: ParkBoundaryOnline(client: net.client, isOnline: () async => true, cache: cache));
      z.ensureLoaded();
      await _settle();
      expect(net.requests, 0, reason: 'reload never goes online by itself on the phone');
      final s = z.stateOf(PinnedZoneRef.keyOfHit(park));
      expect(s.status, ZoneStatus.unavailable);
      expect(s.reason, ZoneUnavailable.notSaved);
      expect(z.unavailableCount, 1);
      expect(pinStatusText(s), 'Boundary unavailable — not saved on this device');
      expect(z.shapes.length, 1);

      // "Retry" is a tap: the lookup may go online.
      z.retry(PinnedZoneRef.keyOfHit(park));
      await _settle();
      expect(net.requests, 1);
      expect(z.stateOf(PinnedZoneRef.keyOfHit(park)).status, ZoneStatus.shown);
      expect(z.common.status, CommonStatus.ready);
      expect(z.common.area.isEmpty, isFalse, reason: 'the bunker lies inside the park');
    });

    test('Retry after "not found" asks again (past the saved answer), even in the same session', () async {
      final cache = MemoryParkCache();
      var n = 0;
      var body = '{"elements":[]}';
      final parks = ParkBoundaryOnline(
          client: () => MockClient((_) async {
                n++;
                return http.Response(body, 200);
              }),
          isOnline: () async => true,
          cache: cache);
      await parks.lookup(park); // not found, saved
      expect(n, 1);
      final store = MemoryPinStore()..values[PinnedZones.storageKey] = [PinnedZoneRef.ofHit(park).toJson()];
      final z = pins(store: store, parks: parks);
      z.ensureLoaded();
      await _settle();
      expect(n, 1, reason: 'reload: the saved answer');
      expect(z.stateOf(PinnedZoneRef.keyOfHit(park)).reason, ZoneUnavailable.notFound);
      body = parkFixtureJson();
      z.retry(PinnedZoneRef.keyOfHit(park));
      await _settle();
      expect(n, 2, reason: 'Retry forces a lookup');
      expect(z.stateOf(PinnedZoneRef.keyOfHit(park)).status, ZoneStatus.shown);
    });

    test('reload with a saved park boundary: drawn offline', () async {
      final cache = MemoryParkCache();
      final net = _Net(parkFixtureJson());
      await ParkBoundaryOnline(client: net.client, isOnline: () async => true, cache: cache)
          .lookup(park, refKey: osmRefKeys[PoiCategory.pota]);
      expect(cache.entries, isNotEmpty);
      final store = MemoryPinStore()..values[PinnedZones.storageKey] = [PinnedZoneRef.ofHit(park).toJson()];
      final offline = _Net('');
      final z = pins(
          store: store, parks: ParkBoundaryOnline(client: offline.client, isOnline: () async => false, cache: cache));
      z.ensureLoaded();
      await _settle();
      expect(offline.requests, 0);
      final s = z.stateOf(PinnedZoneRef.keyOfHit(park));
      expect(s.status, ZoneStatus.shown);
      expect(s.fromCache, isTrue);
    });

    test('pinning reuses the open sheet\'s zone (no second load)', () async {
      var loads = 0;
      final z = PinnedZones(
        store: MemoryPinStore(),
        service: ActivationZoneService(summits: SummitZones((n) async {
          loads++;
          return summitFiles[n];
        })),
        runner: _syncRunner,
      );
      final sel = ZoneSelection(service: ActivationZoneService(summits: SummitZones((n) async => summitFiles[n])));
      sel.select(summit);
      await _settle();
      expect(sel.value.status, ZoneStatus.shown);
      z.pin(summit, current: sel.value);
      expect(z.shapes.single, same(sel.value.shape));
      expect(loads, 0);
      sel.dispose();
    });
  });

  group('texts', () {
    test('area, reasons, bar and common-area lines', () {
      expect(formatAreaM2(850), '850 m²');
      expect(formatAreaM2(420000), '0.42 km²');
      expect(formatAreaM2(12.34e6), '12.3 km²');
      expect(pinUnavailableReason(PoiCategory.sota, 'x'), isNull);
      expect(pinUnavailableReason(PoiCategory.llota, 'x'), contains("water's edge"));
      expect(pinUnavailableReason(PoiCategory.iota, 'EU-001'), contains('island'));
      expect(pinUnavailableReason(PoiCategory.wlota, 'x'), isNotNull);

      const ready = CommonAreaState(CommonStatus.ready, CommonArea([], 0, gapM: 120), zones: 2);
      expect(commonAreaText(ready), "These zones don't overlap · gap ≈ 120 m");
      final some = CommonAreaState(
          CommonStatus.ready,
          CommonArea([
            [Float64List(6)]
          ], 420000),
          zones: 2,
          estimated: true);
      expect(commonAreaText(some, distanceM: 1200), 'Common area ≈ 0.42 km² (estimated) · 1.2 km from you');
      expect(commonAreaText(some, distanceM: 0), contains('you are inside'));
      expect(commonAreaText(some, distanceM: 1852, unit: SpeedUnit.nautical), contains('1.00 nm from you'));
      expect(commonAreaText(some), 'Common area ≈ 0.42 km² (estimated)');
      expect(commonAreaText(const CommonAreaState(CommonStatus.computing, CommonArea.empty)), contains('Computing'));
      expect(commonAreaText(CommonAreaState.none), isNull);
    });

    test('bar text per state', () async {
      final z = pins();
      z.pin(bunker);
      expect(zonesBarText(z), contains('1 zone pinned'));
      z.pin(farBunker);
      await _settle();
      expect(zonesBarText(z), startsWith("These zones don't overlap · gap ≈ "));
      z.pin(tower);
      await _settle();
      expect(zonesBarText(z), startsWith("These zones don't overlap"));
      z.unpin(PinnedZoneRef.keyOfHit(farBunker));
      await _settle();
      expect(zonesBarText(z), startsWith('Common area ≈ '));
      z.setVisible(false);
      expect(zonesBarText(z), 'Zones hidden');
    });
  });

  group('ZoneOverlapFinder', () {
    final tables = {
      PoiCategory.bota: _table([('B/SP-0001', 49.2, 19.9), ('B/SP-0002', 49.215, 19.9), ('B/SP-0003', 49.6, 19.9)]),
      PoiCategory.tota: _table([('T/SP-001', 49.2005, 19.9005)]),
      PoiCategory.pota: _table([('PL-0001', 49.2, 19.91)]),
      PoiCategory.llota: _table([('LL-1', 49.2, 19.9)]),
      PoiCategory.sota: _table([('SP/TA-001', 49.2, 19.9), ('SP/TA-002', 49.3, 19.8)]),
    };

    test('offline: circles + bundled summits checked, parks unknown, no network', () async {
      final net = _Net(parkFixtureJson());
      var asked = 0;
      final service = ActivationZoneService(
          summits: SummitZones((n) async => summitFiles[n]),
          parks: ParkBoundaryOnline(client: net.client, isOnline: () async => false, cache: MemoryParkCache()));
      final finder = ZoneOverlapFinder(
          service: service,
          isOnline: () async {
            asked++;
            return false;
          },
          runner: _syncOverlap);
      final base = (await service.load(summit, zonePlanFor(PoiCategory.sota, 'x')!)).shape!;
      final r = await finder.find(summit, base, tables);
      expect(net.requests, 0);
      expect(asked, 1);
      expect(r.offline, isTrue);
      expect(r.overlapping.map((o) => o.hit.ref!.ref), ['B/SP-0001', 'T/SP-001']);
      expect(r.overlapping.every((o) => o.estimated), isTrue, reason: 'a summit zone is an estimate');
      expect(r.unknown.single.hit.ref!.ref, 'PL-0001');
      expect(r.unknown.single.reason, ZoneUnavailable.notSaved);
      // Candidates: B/SP-0001, -0002, T/SP-001, PL-0001 (the summit itself, the far ones and LLOTA excluded).
      expect(r.checked, 4);
      expect(r.categories, containsAll([PoiCategory.bota, PoiCategory.sota]));
    });

    test('circle base: exact circle overlaps; online parks looked up (one request), result pinnable', () async {
      final net = _Net(parkFixtureJson());
      final service = ActivationZoneService(
          summits: SummitZones((n) async => summitFiles[n]),
          parks: ParkBoundaryOnline(client: net.client, isOnline: () async => true, cache: MemoryParkCache()));
      final finder = ZoneOverlapFinder(service: service, isOnline: () async => true, runner: _syncOverlap);
      final b = _hit(PoiCategory.bota, 'B/SP-0100', 50.05, 20.05);
      final t = {
        PoiCategory.bota: _table([('B/SP-0100', 50.05, 20.05), ('B/SP-0101', 50.06, 20.05)]),
        PoiCategory.pota: _table([('PL-0001', 50.05, 20.06)]),
      };
      final base = ActivationZoneService.immediate(b, zonePlanFor(PoiCategory.bota, 'x'))!.shape!;
      final r = await finder.find(b, base, t);
      expect(net.requests, 1);
      expect(r.offline, isFalse);
      final byRef = {for (final o in r.overlapping) o.hit.ref!.ref: o};
      expect(byRef.keys, containsAll(['B/SP-0101', 'PL-0001']));
      expect(byRef['B/SP-0101']!.estimated, isFalse, reason: 'two circles');
      expect(byRef['PL-0001']!.estimated, isTrue);

      final z = pins();
      expect(z.pin(byRef['PL-0001']!.hit, current: byRef['PL-0001']!.zone), PinResult.pinned);
      expect(z.shapes.single.source, ZoneSource.park, reason: 'the found boundary is reused');
    });

    test('candidates come from the grid around the zone, nearest first, capped', () {
      final many = _table([for (var i = 0; i < 200; i++) ('B/$i', 49.2 + (i % 20) * 0.001, 19.9 + (i ~/ 20) * 0.001)]);
      final base = ActivationZoneService.immediate(bunker, zonePlanFor(PoiCategory.bota, 'x'))!.shape!;
      final c = ZoneOverlapFinder.candidates(bunker, base, {PoiCategory.bota: many});
      expect(c.length, ZoneTuning.overlapMaxCandidates);
      for (var i = 1; i < c.length; i++) {
        expect(c[i].distKm, greaterThanOrEqualTo(c[i - 1].distKm));
      }
    });
  });

  group('widgets', () {
    Widget host(Widget child, {bool day = true}) => MaterialApp(
          home: Scaffold(body: Builder(builder: (ctx) => Center(child: child))),
        );

    testWidgets('ZonePinActions: pin / unpin; disabled with the reason for a program without zone', (tester) async {
      final z = pins();
      final sel = ValueNotifier(ActivationZoneService.immediate(bunker, zonePlanFor(PoiCategory.bota, 'x'))!);
      final found = <ActivationZoneShape>[];
      await tester.pumpWidget(host(ZonePinActions(
          hit: bunker, dayMode: true, pins: z, zone: sel, onFindOverlapping: found.add)));
      expect(find.text('Pin zone'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('zonePinButton')));
      await tester.pump();
      expect(z.isPinned(bunker), isTrue);
      expect(find.text('Unpin zone'), findsOneWidget);
      expect(find.textContaining('stays on the map'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('zoneFindOverlapping')));
      expect(found.single.source, ZoneSource.circle);
      await tester.tap(find.byKey(const ValueKey('zonePinButton')));
      await tester.pump();
      expect(z.isPinned(bunker), isFalse);

      await tester.pumpWidget(host(ZonePinActions(hit: _hit(PoiCategory.llota, 'LL-1', 50, 20), dayMode: true, pins: z)));
      expect(find.byKey(const ValueKey('zonePinUnavailable')), findsOneWidget);
      expect(find.textContaining("water's edge"), findsOneWidget);
      sel.dispose();
    });

    testWidgets('ZonePinActions: cap reached → disabled with a note', (tester) async {
      final z = pins();
      for (var i = 0; i < ZoneTuning.maxPinned; i++) {
        z.pin(_hit(PoiCategory.bota, 'B/SP-$i', 50 + i * 0.001, 20));
      }
      await tester.pumpWidget(host(ZonePinActions(hit: tower, dayMode: false, pins: z)));
      final b = tester.widget<ButtonStyleButton>(find.byKey(const ValueKey('zonePinButton')));
      expect(b.onPressed, isNull);
      expect(find.textContaining('the maximum'), findsOneWidget);
    });

    testWidgets('ZonesBar: count, text, hide/show; list: clear all asks first; night is pure red', (tester) async {
      final z = pins();
      z.pin(bunker);
      z.pin(tower);
      await tester.runAsync(_settle);
      var opened = 0;
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: ListenableBuilder(
            listenable: z,
            builder: (ctx, _) => Column(children: [
              ZonesBar(
                  pins: z,
                  dayMode: false,
                  onOpen: () {
                    opened++;
                    showPinnedZonesSheet(ctx, pins: z, dayMode: false, onShow: (_) {});
                  },
                  distanceM: 300),
            ]),
          ),
        ),
      ));
      expect(find.text('2'), findsOneWidget);
      expect(find.textContaining('Common area ≈'), findsOneWidget);
      expect(find.textContaining('300 m from you'), findsOneWidget);
      // Night: every text and icon colour in the bar is pure red.
      for (final t in tester.widgetList<Text>(find.descendant(of: find.byKey(const ValueKey('zonesBar')), matching: find.byType(Text)))) {
        final c = t.style!.color!;
        expect(c.g + c.b, 0, reason: t.data);
      }
      for (final i in tester.widgetList<Icon>(find.descendant(of: find.byKey(const ValueKey('zonesBar')), matching: find.byType(Icon)))) {
        expect(i.color!.g + i.color!.b, 0);
      }
      final cc = PinnedZonesLayer.commonColors(false);
      expect(cc.fill.g + cc.fill.b + cc.border.g + cc.border.b, 0);
      expect(Palette.of(false).mapZonePin.g, 0);

      await tester.tap(find.byKey(const ValueKey('zonesBarVisibility')));
      await tester.pump();
      expect(z.visible, isFalse);
      expect(find.text('Zones hidden'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('zonesBarVisibility')));
      await tester.pump();

      await tester.tap(find.byKey(const ValueKey('zonesBarOpen')));
      await tester.pumpAndSettle();
      expect(opened, 1);
      expect(find.text('Pinned zones (2 of ${ZoneTuning.maxPinned})'), findsOneWidget);
      expect(find.byKey(const ValueKey('zonesCommonText')), findsOneWidget);
      expect(find.byKey(const ValueKey('zonesNavigateCommon')), findsNothing, reason: 'no navigate callback');

      // Clear all: cancelled → nothing removed; confirmed → all removed.
      await tester.tap(find.byKey(const ValueKey('zonesClearAll')));
      await tester.pumpAndSettle();
      expect(find.text('Clear all pinned zones?'), findsOneWidget);
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      expect(z.pins.length, 2);
      await tester.tap(find.byKey(const ValueKey('zonesClearAll')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('zonesClearConfirm')));
      await tester.pumpAndSettle();
      expect(z.isEmpty, isTrue);
      expect(find.text('Pinned zones (0 of ${ZoneTuning.maxPinned})'), findsNothing, reason: 'sheet closed');
    });

    testWidgets('pinned list: unpin one row; Navigate to the common area', (tester) async {
      final z = pins();
      z.pin(bunker);
      z.pin(tower);
      await tester.runAsync(_settle);
      ({double lat, double lon})? nav;
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (ctx) => TextButton(
              onPressed: () => showPinnedZonesSheet(ctx,
                  pins: z, dayMode: true, onShow: (_) {}, onNavigate: (lat, lon) => nav = (lat: lat, lon: lon)),
              child: const Text('open'),
            ),
          ),
        ),
      ));
      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('zonesNavigateCommon')));
      await tester.pumpAndSettle();
      expect(nav, isNotNull);
      expect(distanceToRegionM(nav!.lat, nav!.lon, z.common.area.polygons), 0);

      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(ValueKey('zonesUnpin:${PinnedZoneRef.keyOfHit(tower)}')));
      await tester.pumpAndSettle();
      expect(z.pins.single.key, PinnedZoneRef.keyOfHit(bunker));
      expect(find.byKey(const ValueKey('zonesCommonText')), findsNothing);
    });
  });
}
