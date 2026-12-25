// S20: search on the phone map — the shared pure-Dart search (also the web
// planner's) behind a search button in the map's app bar.
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_map/flutter_map.dart' show MarkerLayer;
import 'package:flutter_test/flutter_test.dart';
import 'package:geolocator/geolocator.dart';
import 'package:get_storage/get_storage.dart';
import 'package:latlong2/latlong.dart';
import 'package:qth_dashboard/widgets/bandplan_screen.dart';
import 'package:qth_dashboard/config/tuning.dart';
import 'package:qth_dashboard/map/basemap_layer.dart';
import 'package:qth_dashboard/map/poi_source.dart';
import 'package:qth_dashboard/map/qth_map.dart';
import 'package:qth_dashboard/models/city.dart';
import 'package:qth_dashboard/models/poi_category.dart';
import 'package:qth_dashboard/models/poi_user_data.dart';
import 'package:qth_dashboard/planner/planner_search.dart' as planner;
import 'package:qth_dashboard/refdata/basemap.dart';
import 'package:qth_dashboard/refdata/playgrounds.dart';
import 'package:qth_dashboard/refdata/poi_search.dart';
import 'package:qth_dashboard/refdata/ref_table.dart';
import 'package:qth_dashboard/map/search_area_layer.dart';
import 'package:qth_dashboard/utils/geo_area.dart' show locatorArea;
import 'package:qth_dashboard/screens/map_screen.dart';
import 'package:qth_dashboard/services/activation_service.dart';
import 'package:qth_dashboard/services/pinned_zones_service.dart';
import 'package:qth_dashboard/services/waypoint_service.dart';
import 'package:qth_dashboard/settings/display_settings.dart';
import 'package:qth_dashboard/utils/formatting.dart';
import 'package:qth_dashboard/widgets/map_search_panel.dart';
import 'package:qth_dashboard/widgets/ref_detail_sheet.dart';

class _Bundle extends CachingAssetBundle {
  final Map<String, Uint8List> files;
  _Bundle(this.files);
  @override
  Future<ByteData> load(String key) async => ByteData.sublistView(files[key]!);
}

BasemapStore _store() {
  final bin = encodeBasemap([
    BasemapSourceLayer(kind: BasemapKind.land, minZoom: 0, maxZoom: 255, scale: 10000, features: [
      BasemapSourceFeature([
        [18, 49, 21, 49, 21, 50, 18, 50]
      ]),
    ]),
  ]);
  return BasemapStore(
      bundle: _Bundle({
        'bm/manifest.json': utf8.encode(jsonEncode({
          'files': [
            {'file': 'w.bin', 'minZoom': 0, 'maxZoom': 255}
          ]
        })),
        'bm/w.bin': bin,
      }),
      assetDir: 'bm/',
      decodeInBackground: false);
}

RefTable _table(List<(String, String, double, double)> rows) => RefTable.fromColumns(
      [for (final r in rows) '${r.$1}\t${r.$2}\t${r.$3}\t${r.$4}\t1000\t4'],
      Float64List.fromList([for (final r in rows) r.$3]),
      Float64List.fromList([for (final r in rows) r.$4]),
    );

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
      speedAccuracy: 0,
    );

class _Data implements MapPoiData {
  final Map<PoiCategory, PoiSource> sources;
  _Data(this.sources);
  @override
  List<PoiCategory> get available => sources.keys.toList();
  @override
  Set<PoiCategory> get initialSelection => sources.keys.toSet();
  @override
  void saveSelection(Set<PoiCategory> selected) {}
  @override
  PoiSource? sourceNow(PoiCategory c) => sources[c];
  @override
  Future<PoiSource?> load(PoiCategory c) async => sources[c];
  @override
  void unload(PoiCategory c) {}
  @override
  void release() {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final tmp = Directory.systemTemp.createTempSync('qth_map_search_test');
  TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('plugins.flutter.io/path_provider'), (_) async => tmp.path);

  const summit = LatLng(49.2320, 19.9817);
  const other = LatLng(49.5, 20.5);
  final sota = RefPoiSource(
      PoiCategory.sota,
      _table([
        ('SP/TA-001', 'Babia Góra', summit.latitude, summit.longitude),
        ('SP/TA-002', 'Babia Mała', other.latitude, other.longitude),
        ('SP/BZ-005', 'Turbacz', 49.54, 20.11),
      ]));
  final pota = RefPoiSource(PoiCategory.pota, _table([('SP-0001', 'Babiogórski PN', 49.6, 19.5)]));

  setUpAll(() async {
    await GetStorage.init();
    WaypointService.instance.load();
    ActivationService.instance.init();
    await clusterIndexFor(sota, background: false);
    await clusterIndexFor(pota, background: false);
  });

  setUp(() async {
    final ws = WaypointService.instance;
    for (final w in ws.waypoints) {
      ws.remove(w.id);
    }
    await GetStorage().remove('map_camera');
  });

  Future<bool? Function()> open(WidgetTester tester, {Position? position, bool dayMode = true}) async {
    tester.view.physicalSize = const Size(360, 640); // smallest supported phone
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    bool? result;
    await tester.pumpWidget(MaterialApp(
      home: Builder(
        builder: (ctx) => Scaffold(
          body: Center(
            child: TextButton(
              onPressed: () async {
                result = await Navigator.push<bool>(
                    ctx,
                    MaterialPageRoute(
                        builder: (_) => MapScreen(
                              position: position,
                              dayMode: dayMode,
                              speedUnit: SpeedUnit.metric,
                              coordFormat: CoordFormat.degDec,
                              locatorType: LocatorType.maidenhead,
                              positionUpdates: ValueNotifier(null),
                              poiData: _Data({PoiCategory.sota: sota, PoiCategory.pota: pota}),
                              basemapStore: _store(),
                              loadTiles: () async => null,
                              pinnedZones: PinnedZones(store: MemoryPinStore()),
                            )));
              },
              child: const Text('open'),
            ),
          ),
        ),
      ),
    ));
    await tester.tap(find.text('open'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    await tester.pump();
    return () => result;
  }

  QthMap map(WidgetTester tester) => tester.widget<QthMap>(find.byType(QthMap));
  final field = find.byKey(const ValueKey('mapSearchField'));
  final results = find.byKey(const ValueKey('mapSearchResults'));

  Future<void> search(WidgetTester tester, String q) async {
    await tester.tap(find.byKey(const ValueKey('mapSearchButton')));
    await tester.pump();
    await tester.enterText(field, q);
    await tester.pump();
    await tester.testTextInput.receiveAction(TextInputAction.search);
    for (var i = 0; i < 5; i++) {
      await tester.pump();
    }
    await tester.pumpAndSettle();
  }

  testWidgets('app bar: Bandplan button opens the reference (smallest phone, no overflow)', (tester) async {
    await open(tester, position: null);
    await tester.tap(find.byKey(const ValueKey('mapBandplanButton')));
    await tester.pumpAndSettle();
    expect(find.byType(BandplanScreen), findsOneWidget);
    expect(find.textContaining('Region'), findsWidgets);
  });

  test('the planner keeps its search: plannerSearch is the shared poiSearch', () {
    expect(identical(planner.plannerSearch, poiSearch), isTrue);
    final t = {PoiCategory.sota: sota.table};
    expect(planner.plannerSearch('sp/ta-001', tables: t).single.title, 'SP/TA-001 Babia Góra');
  });

  group('poiSearchSliced (phone: key build + scan in slices)', () {
    final pg = RefTable.fromTsv(encodePlaygroundFile(DateTime.utc(2026, 12, 20), const [
      Playground(type: OsmType.node, osmId: 2, name: 'Plac Babia', lat: 50.1, lon: 20),
      Playground(
          type: OsmType.way, osmId: 3, name: 'Babia (osiedle)', lat: 50.2, lon: 20,
          flags: PlaygroundFlags(restricted: true)),
    ]));
    final cities = {
      PoiCategory.cityRegional: const [
        City(name: 'Babia Wieś', country: 'PL', lat: 50.0, lon: 19.0),
        City(name: 'Kraków', country: 'PL', lat: 50.06, lon: 19.94),
      ]
    };
    final notes = PoiUserData()..setNote(PoiCategory.sota, 'SP/BZ-005', 'babia view from the hut');
    List<String> titles(List<SearchResult> r) => [for (final x in r) '${x.kind.name}:${x.title}:${x.subtitle}'];

    test('same answers as poiSearch, with slices of 0 ms (yield after every 1024 keys)', () async {
      // A table big enough for several slices.
      final big = RefTable.fromColumns(
        [for (var i = 0; i < 5000; i++) 'X/$i	Hill ${i % 7 == 0 ? 'babia' : 'other'} $i	50	20	1000	4'],
        Float64List(5000)..fillRange(0, 5000, 50),
        Float64List(5000)..fillRange(0, 5000, 20),
      );
      final tables = {PoiCategory.sota: sota.table, PoiCategory.wwff: big, PoiCategory.playground: pg};
      for (final q in ['babia', 'babi', 'sp/ta-001', 'krakow', '49.5 20.1', 'KN09', 'x', 'hill', 'zzz']) {
        for (final restricted in [true, false]) {
          final a = poiSearch(q, tables: tables, cities: cities, notes: notes, showRestricted: restricted);
          final b = await poiSearchSliced(q,
              tables: tables, cities: cities, notes: notes, showRestricted: restricted, sliceMs: 0);
          expect(titles(b), titles(a), reason: '"$q" restricted=$restricted');
        }
      }
      final r = await poiSearchSliced('babia',
          tables: {PoiCategory.sota: sota.table, PoiCategory.playground: pg}, cities: cities, notes: notes, showRestricted: false);
      expect(titles(r), contains('poi:Plac Babia:PLAY · 50.10000, 20.00000'));
      expect(r.where((x) => x.title == 'Babia (osiedle)'), isEmpty, reason: 'Private off hides restricted ones');
      expect(r.where((x) => x.subtitle.contains('Note:')), hasLength(1), reason: 'notes searched');
      expect(r.where((x) => x.title == 'Babia Wieś'), hasLength(1), reason: 'cities searched');
    });

    test('cancelled → stops early with no results', () async {
      var asks = 0;
      final r = await poiSearchSliced('babia', tables: {PoiCategory.sota: sota.table}, sliceMs: 0, cancelled: () {
        asks++;
        return true;
      });
      expect(r, isEmpty);
      expect(asks, greaterThan(0));
    });
  });

  testWidgets('search button opens a focused field; typing alone runs no search', (tester) async {
    await open(tester);
    expect(field, findsNothing);
    await tester.tap(find.byKey(const ValueKey('mapSearchButton')));
    await tester.pump();
    await tester.pump();
    expect(field, findsOneWidget);
    expect(tester.widget<TextField>(field).focusNode!.hasFocus, isTrue, reason: 'keyboard up at once');
    expect(tester.testTextInput.isVisible, isTrue);
    expect(tester.widget<TextField>(field).textInputAction, TextInputAction.search);

    await tester.enterText(field, 'babia');
    await tester.pump(const Duration(seconds: 1));
    expect(find.byType(MapSearchPanel), findsNothing, reason: 'never per keystroke');
    expect(find.text('Searching…'), findsNothing);
  });

  testWidgets('by reference code: single hit → map moved to it, POI sheet opened, search closed', (tester) async {
    await open(tester, position: _pos(50, 19));
    await search(tester, 'sp/ta-001');
    expect(field, findsNothing);
    final cam = map(tester).controller!.camera;
    expect(cam.center.latitude, closeTo(summit.latitude, 1e-6));
    expect(cam.center.longitude, closeTo(summit.longitude, 1e-6));
    expect(cam.zoom, PlannerTuning.flyToZoom);
    expect(find.byType(RefDetailSheet), findsOneWidget);
    final sheet = tester.widget<RefDetailSheet>(find.byType(RefDetailSheet));
    expect(sheet.hit.ref!.ref, 'SP/TA-001');
    expect(sheet.hit.distKm, greaterThan(50), reason: 'distance from the GPS position, not from itself');
    expect(map(tester).zone, isNotNull, reason: 'same sheet as a marker tap: zone selected');
    expect(find.text('Navigate here'), findsOneWidget);
  });

  testWidgets('by name (accent-insensitive): list with distances in shared ranking; pick → sheet', (tester) async {
    await open(tester, position: _pos(summit.latitude, summit.longitude));
    await search(tester, 'babi');
    expect(results, findsOneWidget);
    final panel = tester.widget<MapSearchPanel>(find.byType(MapSearchPanel));
    expect(panel.results!.map((r) => r.title), ['SP/TA-001 Babia Góra', 'SP/TA-002 Babia Mała', 'SP-0001 Babiogórski PN']);
    expect(find.text('0 m'), findsOneWidget, reason: 'distance from the current position');
    await tester.tap(find.text('SP/TA-002 Babia Mała'));
    await tester.pumpAndSettle();
    expect(find.byType(MapSearchPanel), findsNothing);
    expect(map(tester).controller!.camera.center.latitude, closeTo(other.latitude, 1e-6));
    expect(tester.widget<RefDetailSheet>(find.byType(RefDetailSheet)).hit.ref!.ref, 'SP/TA-002');
  });

  testWidgets('no match: message in the panel', (tester) async {
    await open(tester);
    await search(tester, 'zzzz');
    expect(find.text('Nothing found in the categories shown on the map'), findsOneWidget);
  });

  testWidgets('locator → its square drawn and fitted above the sheet, every format; Navigate here', (tester) async {
    final result = await open(tester);
    await search(tester, 'KN09');
    final c = locatorCenter('KN09')!;
    final a = locatorArea('KN09')!;
    final cam = map(tester).controller!.camera;
    final vb = cam.visibleBounds;
    expect(vb.south <= a.south && vb.north >= a.north && vb.west <= a.west && vb.east >= a.east, isTrue,
        reason: 'the whole square in view');
    expect(cam.zoom, greaterThan(6), reason: 'fitted, not the world');
    final layer = tester.widget<SearchAreaLayer>(find.byType(SearchAreaLayer));
    expect(layer.area.label, 'KN09');
    expect(find.byKey(const ValueKey('mapSearchMarker')), findsNothing, reason: 'the area, not a pin');
    expect(find.byKey(const ValueKey('mapSearchAddWaypoint')), findsOneWidget);
    // The sheet: what it covers, and the point in every notation.
    expect(find.textContaining('2° × 1°'), findsWidgets);
    expect(find.byKey(const ValueKey('positionRow_MGRS')), findsOneWidget);
    expect(find.byKey(const ValueKey('positionRow_Lat, lon')), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('mapSearchNavigate')));
    await tester.pumpAndSettle();
    final active = WaypointService.instance.active!;
    expect(active.name, 'KN09');
    expect(active.lat, closeTo(c.lat, 1e-9));
    expect(result(), isTrue);
  });

  testWidgets('coarse coordinates → the area they stand for (± half the last digit)', (tester) async {
    await open(tester);
    await search(tester, '49.5, 20.1');
    final layer = tester.widget<SearchAreaLayer>(find.byType(SearchAreaLayer));
    expect(layer.area.north - layer.area.south, closeTo(0.1, 1e-9));
    expect(find.byKey(const ValueKey('mapSearchMarker')), findsNothing);
    expect(find.textContaining('±0.05°'), findsWidgets);
    // Reopening the search clears it.
    await tester.tap(find.text('Close'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('mapSearchButton')));
    await tester.pump();
    expect(find.byType(SearchAreaLayer), findsNothing);
  });

  testWidgets('precise coordinates → marker; Add waypoint goes through the name dialog', (tester) async {
    await open(tester);
    await search(tester, '49.50000, 20.10000');
    expect(map(tester).controller!.camera.center.latitude, closeTo(49.5, 1e-6));
    expect(map(tester).controller!.camera.zoom, PlannerTuning.flyToZoom);
    expect(find.byKey(const ValueKey('mapSearchMarker')), findsOneWidget);
    expect(tester.widget<MarkerLayer>(find.byType(MarkerLayer)).markers.single.point, const LatLng(49.5, 20.1));
    await tester.tap(find.byKey(const ValueKey('mapSearchAddWaypoint')));
    await tester.pumpAndSettle();
    expect(find.text('Add waypoint here?'), findsOneWidget);
    await tester.tap(find.text('Add'));
    await tester.pumpAndSettle();
    expect(WaypointService.instance.waypoints.where((w) => (w.lat - 49.5).abs() < 1e-9), hasLength(1));
    // Reopening the search clears the marker.
    await tester.tap(find.byKey(const ValueKey('mapSearchButton')));
    await tester.pump();
    expect(find.byKey(const ValueKey('mapSearchMarker')), findsNothing);
  });

  testWidgets('back closes the search first, then leaves the map', (tester) async {
    await open(tester);
    await search(tester, 'babia');
    expect(results, findsOneWidget);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(field, findsNothing);
    expect(find.byType(MapSearchPanel), findsNothing);
    expect(find.byType(MapScreen), findsOneWidget);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.byType(MapScreen), findsNothing);
  });

  testWidgets('night: search field, results and marker are pure red', (tester) async {
    await open(tester, position: _pos(summit.latitude, summit.longitude), dayMode: false);
    await search(tester, 'babia');
    bool red(Color? c) => c == null || (c.g == 0 && c.b == 0);
    final texts = tester.widgetList<Text>(find.descendant(of: find.byType(MapSearchPanel), matching: find.byType(Text)));
    expect(texts, isNotEmpty);
    for (final t in texts) {
      expect(red(t.style?.color), isTrue, reason: '"${t.data}" ${t.style?.color}');
    }
    for (final i in tester.widgetList<Icon>(find.descendant(of: find.byType(MapSearchPanel), matching: find.byType(Icon)))) {
      expect(red(i.color), isTrue);
    }
    final m = tester.widget<Material>(
        find.descendant(of: find.byType(MapSearchPanel), matching: find.byType(Material)).first);
    expect(red(m.color), isTrue);
    expect(red(tester.widget<TextField>(field).style?.color), isTrue);
    expect(red(tester.widget<TextField>(field).cursorColor), isTrue);

    await tester.binding.handlePopRoute(); // close
    await tester.pumpAndSettle();
    await search(tester, '49.50000 20.10000');
    final icon = tester.widget<Icon>(find.byKey(const ValueKey('mapSearchMarker')));
    expect(red(icon.color), isTrue);
  });

  test('first search over a big table: keys built in slices that yield (UI stays live)', () async {
    // 300k rows (~ a third of the playground table) — the build must yield
    // to the event loop many times rather than run in one go.
    const n = 300000;
    final t = RefTable.fromColumns(
      [for (var i = 0; i < n; i++) 'R$i\tPlace $i\t50\t20\t1000\t4'],
      Float64List(n)..fillRange(0, n, 50),
      Float64List(n)..fillRange(0, n, 20),
    );
    var done = false, turns = 0;
    final build = prepareSearchKeys(t).then((_) => done = true);
    while (!done) {
      await Future<void>.delayed(Duration.zero);
      turns++;
    }
    await build;
    expect(turns, greaterThan(3), reason: 'yielded between slices');
    expect(searchKeys(t).length, n);
  });
}
