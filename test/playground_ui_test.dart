// S12b: playgrounds in the UI — phone map (chip, private toggle persisted,
// public-only source, detail sheet, night pure red), the detail sheet itself,
// "Playgrounds within X m" on a program POI, and the web planner (lazy load
// of the big table, private toggle, legend).
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:geolocator/geolocator.dart';
import 'package:get_storage/get_storage.dart';
import 'package:qth_dashboard/map/basemap_layer.dart';
import 'package:qth_dashboard/map/poi_source.dart';
import 'package:qth_dashboard/map/qth_map.dart';
import 'package:qth_dashboard/models/poi_category.dart';
import 'package:qth_dashboard/models/poi_hit.dart';
import 'package:qth_dashboard/planner/planner_app.dart';
import 'package:qth_dashboard/planner/planner_controller.dart';
import 'package:qth_dashboard/refdata/basemap.dart';
import 'package:qth_dashboard/refdata/playgrounds.dart';
import 'package:qth_dashboard/refdata/ref_table.dart';
import 'package:qth_dashboard/screens/map_screen.dart';
import 'package:qth_dashboard/services/activation_service.dart';
import 'package:qth_dashboard/services/waypoint_service.dart';
import 'package:qth_dashboard/settings/display_settings.dart';
import 'package:qth_dashboard/utils/formatting.dart';
import 'package:qth_dashboard/widgets/playground_widgets.dart';
import 'package:qth_dashboard/widgets/ref_detail_sheet.dart';

import 'planner_test_support.dart';

class _Bundle extends CachingAssetBundle {
  final Map<String, Uint8List> files;
  _Bundle(this.files);
  @override
  Future<ByteData> load(String key) async => ByteData.sublistView(files[key]!);
}

BasemapStore _basemap() => BasemapStore(
      bundle: _Bundle({
        'bm/manifest.json': utf8.encode(jsonEncode({
          'files': [
            {'file': 'w.bin', 'minZoom': 0, 'maxZoom': 255}
          ]
        })),
        'bm/w.bin': encodeBasemap([
          BasemapSourceLayer(kind: BasemapKind.land, minZoom: 0, maxZoom: 255, scale: 10000, features: [
            BasemapSourceFeature([
              [10, 45, 25, 45, 25, 55, 10, 55]
            ]),
          ]),
        ]),
      }),
      assetDir: 'bm/',
      decodeInBackground: false,
    );

/// n1 public at (50, 20); n2 restricted 111 m north; w3 named 333 m north;
/// r4 restricted with ages 1.1 km north.
RefTable _playgrounds() => RefTable.fromTsv(encodePlaygroundFile(DateTime.utc(2026, 12, 20), const [
      Playground(type: OsmType.node, osmId: 1, lat: 50, lon: 20),
      Playground(type: OsmType.node, osmId: 2, lat: 50.001, lon: 20, flags: PlaygroundFlags(restricted: true)),
      Playground(type: OsmType.way, osmId: 3, name: 'Park playground', lat: 50.003, lon: 20),
      Playground(
          type: OsmType.relation,
          osmId: 4,
          lat: 50.01,
          lon: 20,
          flags: PlaygroundFlags(restricted: true, minAge: 3, maxAge: 12, fee: true, wheelchair: 'limited')),
    ]));

Position _pos(double lat, double lon) => Position(
    latitude: lat,
    longitude: lon,
    timestamp: DateTime(2026),
    accuracy: 5,
    altitude: 0,
    altitudeAccuracy: 0,
    heading: 0,
    headingAccuracy: 0,
    speed: 0,
    speedAccuracy: 0);

class _Data implements MapPoiData {
  final RefPoiSource play;
  _Data(this.play);
  @override
  List<PoiCategory> get available => const [PoiCategory.playground];
  @override
  Set<PoiCategory> get initialSelection => {PoiCategory.playground};
  @override
  void saveSelection(Set<PoiCategory> selected) {}
  @override
  PoiSource? sourceNow(PoiCategory c) => c == PoiCategory.playground ? play : null;
  @override
  Future<PoiSource?> load(PoiCategory c) async => sourceNow(c);
  @override
  void unload(PoiCategory c) {}
  @override
  void release() {}
}

void _expectPureRed(Color? c, String what) {
  if (c == null) return;
  expect(((c.g * 255).round(), (c.b * 255).round()), (0, 0), reason: '$what must be pure red at night');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final tmp = Directory.systemTemp.createTempSync('qth_playground_ui');
  TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      .setMockMethodCallHandler(const MethodChannel('plugins.flutter.io/path_provider'), (_) async => tmp.path);

  final table = _playgrounds();
  final play = RefPoiSource(PoiCategory.playground, table);
  final act = ActivationService.instance;

  setUpAll(() async {
    await GetStorage.init();
    await GetStorage().erase();
    WaypointService.instance.load();
    act.init();
    // A background isolate never reports back in fake async: build inline.
    clusterIndexInBackground = false;
    await clusterIndexFor(play);
    await clusterIndexFor(publicPlaygrounds(play));
  });

  tearDownAll(() => clusterIndexInBackground = true);

  tearDown(() async {
    await act.setShowRestricted(false);
    await act.setFavourite(PoiCategory.playground, 'N1', false);
  });

  Future<void> openMap(WidgetTester tester, {bool dayMode = true, Position? position}) async {
    tester.view.physicalSize = const Size(400, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await GetStorage().remove('map_source');
    await tester.pumpWidget(MaterialApp(
      home: MapScreen(
        position: position,
        dayMode: dayMode,
        speedUnit: SpeedUnit.metric,
        coordFormat: CoordFormat.degDec,
        locatorType: LocatorType.maidenhead,
        positionUpdates: ValueNotifier(null),
        poiData: _Data(play),
        basemapStore: _basemap(),
        loadTiles: () async => null,
      ),
    ));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
  }

  QthMap map(WidgetTester tester) => tester.widget<QthMap>(find.byType(QthMap));

  group('phone map', () {
    testWidgets('PLAY chip; private hidden by default; the toggle is persisted and shows them', (tester) async {
      await openMap(tester);
      expect(find.text('PLAY'), findsOneWidget);
      expect(find.byKey(const ValueKey('restrictedPlaygroundsChip')), findsOneWidget);
      final pub = map(tester).poiSources.single;
      expect(pub.length, 2, reason: 'restricted playgrounds hidden by default');
      expect(identical(pub, publicPlaygrounds(play)), isTrue);

      expect(readyClusterIndex(pub), isNotNull);
      expect(readyClusterIndex(play), isNull, reason: 'P2-7: the whole table\'s index is dropped while unused');

      await tester.tap(find.byKey(const ValueKey('restrictedPlaygroundsChip')));
      await tester.pump();
      expect(act.showRestricted, isTrue);
      expect(GetStorage().read<bool>(ActivationService.showRestrictedKey), isTrue);
      expect(map(tester).poiSources.single, same(play));
      expect(readyClusterIndex(pub), isNull, reason: 'P2-7: the public view and its index are dropped');
      expect(readyClusterIndex(play), isNotNull, reason: 'rebuilt for the whole table');

      await tester.tap(find.byKey(const ValueKey('restrictedPlaygroundsChip')));
      await tester.pump();
      expect(GetStorage().read<bool>(ActivationService.showRestrictedKey), isFalse);
      final pub2 = map(tester).poiSources.single;
      expect(pub2.length, 2);
      expect(pub2, same(publicPlaygrounds(play)), reason: 'cached again: stable across rebuilds');
      await tester.pump();
      expect(map(tester).poiSources.single, same(pub2));
      expect(readyClusterIndex(pub2), isNotNull);
    });

    testWidgets('persisted choice is read back on start (ActivationService.init)', (tester) async {
      await GetStorage().write(ActivationService.showRestrictedKey, true);
      act.init();
      expect(act.showRestricted, isTrue);
      await openMap(tester);
      expect(map(tester).poiSources.single, same(play));
    });

    testWidgets('tap a playground → its sheet with Navigate here', (tester) async {
      await openMap(tester, position: _pos(50, 20));
      await tester.tapAt(tester.getCenter(find.byType(QthMap)));
      await tester.pump(const Duration(milliseconds: 600));
      await tester.pumpAndSettle();
      expect(find.byType(PlaygroundDetailSheet), findsOneWidget);
      expect(find.byKey(const ValueKey('playgroundTitle')), findsOneWidget);
      expect(find.text('Playground'), findsOneWidget);
      expect(find.byKey(const ValueKey('mapNavigateHere')), findsOneWidget);
    });

    testWidgets('night: the PLAY and Private chips are pure red', (tester) async {
      await openMap(tester, dayMode: false);
      final bar = find.ancestor(of: find.text('PLAY'), matching: find.byType(ListView));
      for (final t in tester.widgetList<Text>(find.descendant(of: bar, matching: find.byType(Text)))) {
        _expectPureRed(t.style?.color, 'chip text "${t.data}"');
      }
      for (final i in tester.widgetList<Icon>(find.descendant(of: bar, matching: find.byType(Icon)))) {
        _expectPureRed(i.color, 'chip icon ${i.icon}');
      }
      for (final c in tester.widgetList<FilterChip>(find.descendant(of: bar, matching: find.byType(FilterChip)))) {
        _expectPureRed(c.selectedColor, 'chip fill');
        _expectPureRed(c.backgroundColor, 'chip background');
        _expectPureRed(c.side?.color, 'chip border');
      }
    });
  });

  group('playground detail sheet', () {
    PoiHit hit(int row) => PoiHit.ref(PoiCategory.playground, table.row(row), 50, 20);

    Future<List<Uri>> pumpSheet(WidgetTester tester, PoiHit h, {bool dayMode = true}) async {
      tester.view.physicalSize = const Size(400, 1400);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final opened = <Uri>[];
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: PlaygroundDetailSheet(
            hit: h,
            dayMode: dayMode,
            position: _pos(50, 20),
            speedUnit: SpeedUnit.metric,
            coordFormat: CoordFormat.degDec,
            locatorType: LocatorType.maidenhead,
            openLink: (u) async {
              opened.add(u);
              return true;
            },
          ),
        ),
      ));
      await tester.pumpAndSettle();
      return opened;
    }

    testWidgets('tags, restricted notice, coordinates, OSM link, star', (tester) async {
      final opened = await pumpSheet(tester, hit(3));
      expect(find.text('Playground'), findsOneWidget);
      expect(find.byKey(const ValueKey('playgroundRestricted')), findsOneWidget);
      expect(find.text('3–12 years'), findsOneWidget);
      expect(find.text('Yes'), findsOneWidget); // fee
      expect(find.text('limited'), findsOneWidget);
      expect(find.text('Restricted'), findsOneWidget);
      expect(find.text('Latitude'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('playgroundOsmLink')));
      expect(opened.single.toString(), 'https://www.openstreetmap.org/relation/4');

      await tester.tap(find.byIcon(Icons.star_border));
      await tester.pumpAndSettle();
      expect(act.isFavourite(PoiCategory.playground, 'R4'), isTrue);
      await act.setFavourite(PoiCategory.playground, 'R4', false);
    });

    testWidgets('named playground; RefDetailSheet delegates to it', (tester) async {
      tester.view.physicalSize = const Size(400, 1400);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: RefDetailSheet(
            hit: hit(2),
            dayMode: true,
            position: null,
            speedUnit: SpeedUnit.metric,
            coordFormat: CoordFormat.degDec,
            locatorType: LocatorType.maidenhead,
          ),
        ),
      ));
      await tester.pumpAndSettle();
      expect(find.byType(PlaygroundDetailSheet), findsOneWidget);
      expect(find.text('Park playground'), findsOneWidget);
      expect(find.text('Public (not tagged otherwise)'), findsOneWidget);
    });

    testWidgets('night: every text and icon is pure red', (tester) async {
      await pumpSheet(tester, hit(3), dayMode: false);
      final sheet = find.byType(PlaygroundDetailSheet);
      for (final t in tester.widgetList<Text>(find.descendant(of: sheet, matching: find.byType(Text)))) {
        _expectPureRed(t.style?.color, 'text "${t.data}"');
      }
      for (final i in tester.widgetList<Icon>(find.descendant(of: sheet, matching: find.byType(Icon)))) {
        _expectPureRed(i.color, 'icon ${i.icon}');
      }
    });
  });

  group('"Playgrounds within X m" on a program POI', () {
    Future<List<PoiHit>> pumpLine(WidgetTester tester, {bool dayMode = true}) async {
      final tapped = <PoiHit>[];
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: PlaygroundsNearLine(
            lat: 50,
            lon: 20,
            radiusM: 500,
            dayMode: dayMode,
            speedUnit: SpeedUnit.metric,
            query: (lat, lon, r) async => playgroundHitsNear(table, lat, lon, r),
            onTap: tapped.addAll,
          ),
        ),
      ));
      await tester.pumpAndSettle();
      return tapped;
    }

    testWidgets('counts public ones; the private toggle counts the rest; tap hands them over', (tester) async {
      final tapped = await pumpLine(tester);
      expect(find.text('Playgrounds within 500 m: 2 (nearest 0 m)'), findsOneWidget);
      await act.setShowRestricted(true);
      await tester.pump();
      expect(find.text('Playgrounds within 500 m: 3 (nearest 0 m)'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('playgroundsNear')));
      expect([for (final h in tapped) h.ref!.ref], ['n1', 'n2', 'w3']);
      expect(tapped.last.distKm * 1000, closeTo(333.6, 2), reason: 'distances from the POI');
    });

    testWidgets('no playground data → no line', (tester) async {
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: PlaygroundsNearLine(
              lat: 50,
              lon: 20,
              radiusM: 500,
              dayMode: true,
              speedUnit: SpeedUnit.metric,
              query: (_, __, ___) async => null),
        ),
      ));
      await tester.pumpAndSettle();
      expect(find.textContaining('Playgrounds within'), findsNothing);
    });

    testWidgets('night: the line is pure red', (tester) async {
      await pumpLine(tester, dayMode: false);
      for (final t in tester.widgetList<Text>(find.byType(Text))) {
        _expectPureRed(t.style?.color, 'text "${t.data}"');
      }
      for (final i in tester.widgetList<Icon>(find.byType(Icon))) {
        _expectPureRed(i.color, 'icon ${i.icon}');
      }
    });

    testWidgets('list sheet: rows nearest first with facts; tap copies, long-press / ⓘ open the details', (tester) async {
      tester.view.physicalSize = const Size(400, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final hits = [
        for (final r in [0, 3]) PoiHit.ref(PoiCategory.playground, table.row(r), 50, 20),
      ];
      final navigated = <PoiHit>[];
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
         body: Builder(
          builder: (ctx) => TextButton(
            onPressed: () => showPlaygroundList(ctx,
                title: 'T',
                subtitle: 'S',
                hits: hits,
                dayMode: true,
                position: null,
                speedUnit: SpeedUnit.metric,
                coordFormat: CoordFormat.degDec,
                locatorType: LocatorType.maidenhead,
                onNavigate: navigated.add),
            child: const Text('go'),
          ),
         ),
        ),
      ));
      String? copied;
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method == 'Clipboard.setData') copied = (call.arguments as Map)['text'] as String?;
        return null;
      });
      addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, null));
      await tester.tap(find.text('go'));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('playgroundRow_n1')), findsOneWidget);
      expect(find.text('ages 3–12 · fee · wheelchair: limited · restricted access'), findsOneWidget);
      // U2-3: the same gestures as the Nearby list — tap copies…
      await tester.tap(find.byKey(const ValueKey('playgroundRow_r4')));
      await tester.pump();
      expect(copied, hits[1].coordsText);
      expect(find.byType(PlaygroundDetailSheet), findsNothing);
      await tester.pumpAndSettle(const Duration(seconds: 2));
      // …long-press opens the details…
      await tester.longPress(find.byKey(const ValueKey('playgroundRow_r4')));
      await tester.pumpAndSettle();
      expect(find.byType(PlaygroundDetailSheet), findsOneWidget);
      Navigator.of(tester.element(find.byType(PlaygroundDetailSheet))).pop();
      await tester.pumpAndSettle();
      // …and so does the ⓘ button.
      await tester.tap(find.byKey(const ValueKey('playgroundInfo_n1')));
      await tester.pumpAndSettle();
      expect(find.byType(PlaygroundDetailSheet), findsOneWidget);
      Navigator.of(tester.element(find.byType(PlaygroundDetailSheet))).pop();
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('Navigate here (set as waypoint)').first);
      await tester.pumpAndSettle();
      expect(navigated.single.ref!.ref, 'n1');
      expect(find.byType(PlaygroundList), findsNothing, reason: 'list closed before navigating');
    });
  });

  group('web planner', () {
    late PlannerController controller;
    late FakePlannerData data;

    Future<void> pumpPlanner(WidgetTester tester) async {
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      clearWaypoints();
      await GetStorage().write(PlannerController.tilesKey, PlannerTiles.basemap.name);
      await GetStorage().remove(PlannerController.enabledKey);
      await GetStorage().write(PlannerController.dayModeKey, true);
      await GetStorage().write(PlannerController.viewKey, {'lat': 50.0, 'lon': 20.0, 'zoom': 13.0});
      data = FakePlannerData(tables: {
        PoiCategory.sota: fakeTable([('SP/BZ-005', 'Turbacz', 49.54278, 20.11139)]),
        PoiCategory.playground: table,
      });
      controller = PlannerController(data: data);
      await tester.pumpWidget(PlannerApp(controller: controller, basemapStore: _basemap()));
      for (var i = 0; i < 6; i++) {
        await tester.pump(const Duration(milliseconds: 20));
      }
    }

    testWidgets('the playground table is NOT loaded at start — only when its chip is enabled', (tester) async {
      await pumpPlanner(tester);
      expect(find.byKey(const ValueKey('chip_playground')), findsOneWidget);
      expect(data.loads, isNot(contains(PoiCategory.playground)), reason: 'keeps the startup fetch small');
      expect(find.byKey(const ValueKey('planner_show_restricted')), findsNothing);
      expect(PlannerController.defaultCategories, isNot(contains(PoiCategory.playground)));

      await tester.tap(find.byKey(const ValueKey('chip_playground')));
      for (var i = 0; i < 6; i++) {
        await tester.pump(const Duration(milliseconds: 20));
      }
      expect(data.loads, contains(PoiCategory.playground));
      final shown = tester.widget<QthMap>(find.byType(QthMap)).poiSources.firstWhere((s) => s.category == PoiCategory.playground);
      expect(shown.length, 2, reason: 'private hidden by default');
      expect(find.text('2 (2 hidden)'), findsOneWidget, reason: 'legend counts the hidden private ones');

      await tester.tap(find.byKey(const ValueKey('planner_show_restricted')));
      await tester.pumpAndSettle();
      expect(act.showRestricted, isTrue);
      final all = tester.widget<QthMap>(find.byType(QthMap)).poiSources.firstWhere((s) => s.category == PoiCategory.playground);
      expect(all.length, 4);
      expect(find.text('4'), findsOneWidget);

      // Disabled again → freed, toggle gone.
      await tester.tap(find.byKey(const ValueKey('chip_playground')));
      await tester.pumpAndSettle();
      expect(data.unloads, contains(PoiCategory.playground));
      expect(find.byKey(const ValueKey('planner_show_restricted')), findsNothing);
    });
  });
}
