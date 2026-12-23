import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_map/flutter_map.dart' show Epsg3857, MapCamera, TileCoordinates, TileLayer, TileProvider;
import 'package:flutter_test/flutter_test.dart';
import 'package:geolocator/geolocator.dart';
import 'package:get_storage/get_storage.dart';
import 'package:latlong2/latlong.dart';
import 'package:qth_dashboard/config/tuning.dart';
import 'package:qth_dashboard/map/activation_zone.dart';
import 'package:qth_dashboard/map/basemap_layer.dart';
import 'package:qth_dashboard/map/map_tiles.dart';
import 'package:qth_dashboard/map/poi_source.dart';
import 'package:qth_dashboard/map/qth_map.dart';
import 'package:qth_dashboard/map/zone_geometry.dart' show commonArea;
import 'package:qth_dashboard/models/ham_ref.dart';
import 'package:qth_dashboard/models/poi_hit.dart';
import 'package:qth_dashboard/models/activation_log.dart';
import 'package:qth_dashboard/models/poi_category.dart';
import 'package:qth_dashboard/models/poi_user_data.dart';
import 'package:qth_dashboard/refdata/basemap.dart';
import 'package:qth_dashboard/refdata/ref_table.dart';
import 'package:qth_dashboard/refdata/summit_zones.dart';
import 'package:qth_dashboard/screens/map_screen.dart';
import 'package:qth_dashboard/services/activation_service.dart';
import 'package:qth_dashboard/services/activation_zone_service.dart';
import 'package:qth_dashboard/services/pinned_zones_service.dart';
import 'package:qth_dashboard/services/waypoint_service.dart';
import 'package:qth_dashboard/settings/display_settings.dart';
import 'package:qth_dashboard/theme/material_theme.dart';
import 'package:qth_dashboard/theme/palette.dart';
import 'package:qth_dashboard/utils/formatting.dart';
import 'package:qth_dashboard/widgets/pinned_zones_ui.dart';
import 'package:qth_dashboard/widgets/ref_detail_sheet.dart';

import 'night_pixel_support.dart';
import 'zone_fixtures.dart';

class _Bundle extends CachingAssetBundle {
  final Map<String, Uint8List> files;
  _Bundle(this.files);
  @override
  Future<ByteData> load(String key) async => ByteData.sublistView(files[key]!);
}

BasemapStore _store() => BasemapStore(bundle: _bundle(), assetDir: 'bm/', decodeInBackground: false);

_Bundle _bundle() {
  final bin = encodeBasemap([
    BasemapSourceLayer(kind: BasemapKind.land, minZoom: 0, maxZoom: 255, scale: 10000, features: [
      BasemapSourceFeature([
        [18, 49, 21, 49, 21, 50, 18, 50]
      ]),
    ]),
  ]);
  return _Bundle({
    'bm/manifest.json': utf8.encode(jsonEncode({
      'files': [
        {'file': 'w.bin', 'minZoom': 0, 'maxZoom': 255}
      ]
    })),
    'bm/w.bin': bin,
  });
}

/// 1×1 transparent PNG.
final _png = base64Decode(
    'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA60e6kgAAAABJRU5ErkJggg==');

class _FakeTiles extends TileProvider {
  int disposed = 0;
  @override
  ImageProvider getImage(TileCoordinates coordinates, TileLayer options) => MemoryImage(_png);
  @override
  void dispose() {
    disposed++;
    super.dispose();
  }
}

/// Serves the same PNG for every tile.
class _PngTiles extends TileProvider {
  final Uint8List png;
  _PngTiles(this.png);
  @override
  ImageProvider getImage(TileCoordinates coordinates, TileLayer options) => MemoryImage(png);
}

RefTable _table(List<(String, double, double)> rows) => RefTable.fromColumns(
      [for (final r in rows) '${r.$1}\tName ${r.$1}\t${r.$2}\t${r.$3}\t1000\t4'],
      Float64List.fromList([for (final r in rows) r.$2]),
      Float64List.fromList([for (final r in rows) r.$3]),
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

/// SOTA is in memory at once; POTA arrives when the test completes [potaLoad].
class _FakeData implements MapPoiData {
  final RefPoiSource sota;
  final RefPoiSource pota;
  Completer<PoiSource?> potaLoad = Completer();
  Set<PoiCategory>? saved;
  int released = 0;
  final loadCalls = <PoiCategory>[];
  _FakeData(this.sota, this.pota);

  @override
  List<PoiCategory> get available => const [PoiCategory.sota, PoiCategory.pota];
  @override
  Set<PoiCategory> get initialSelection => {PoiCategory.sota, PoiCategory.pota};
  @override
  void saveSelection(Set<PoiCategory> selected) => saved = {...selected};
  @override
  PoiSource? sourceNow(PoiCategory c) => c == PoiCategory.sota ? sota : null;
  @override
  Future<PoiSource?> load(PoiCategory c) {
    loadCalls.add(c);
    return c == PoiCategory.pota ? potaLoad.future : Future.value(sourceNow(c));
  }

  final unloaded = <PoiCategory>[];
  @override
  void unload(PoiCategory c) => unloaded.add(c);

  @override
  void release() => released++;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final tmp = Directory.systemTemp.createTempSync('qth_map_screen_test');
  TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('plugins.flutter.io/path_provider'), (_) async => tmp.path);

  const summit = LatLng(49.2320, 19.9817);
  final sota = RefPoiSource(PoiCategory.sota, _table([('SP/TA-001', summit.latitude, summit.longitude)]));
  final pota = RefPoiSource(PoiCategory.pota, _table([('SP-0001', 52.0, 21.0)]));

  setUpAll(() async {
    await GetStorage.init();
    WaypointService.instance.load();
    ActivationService.instance.init();
    // Built up front: a background isolate never reports back in fake async.
    await clusterIndexFor(sota, background: false);
    await clusterIndexFor(pota, background: false);
  });

  setUp(() async {
    final ws = WaypointService.instance;
    for (final w in ws.waypoints) {
      ws.remove(w.id);
    }
    await GetStorage().remove('map_source');
    await GetStorage().remove('map_camera');
  });

  /// Pushes the map from a host page; returns a getter for the popped result.
  Future<bool? Function()> open(WidgetTester tester, _FakeData data,
      {Position? position,
      ValueNotifier<Position?>? live,
      Future<MapTiles?> Function()? loadTiles,
      BasemapStore? store,
      Future<bool> Function(Uri url)? openLink,
      ActivationZoneService? zoneService,
      PinnedZones? pinnedZones,
      bool dayMode = true,
      bool appTheme = false}) async {
    tester.view.physicalSize = const Size(400, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    bool? result;
    await tester.pumpWidget(MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: appTheme ? paletteTheme(Palette.of(dayMode)) : null, // as in main.dart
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
                              positionUpdates: live ?? ValueNotifier(null),
                              poiData: data,
                              basemapStore: store ?? _store(),
                              loadTiles: loadTiles ?? () async => null,
                              openLink: openLink,
                              zoneService: zoneService,
                              pinnedZones: pinnedZones ?? PinnedZones(store: MemoryPinStore()),
                            )));
              },
              child: const Text('open'),
            ),
          ),
        ),
      ),
    ));
    await tester.tap(find.text('open'));
    // Not pumpAndSettle: the loading bar animates while a table loads.
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500)); // route transition
    await tester.pump();
    return () => result;
  }

  QthMap map(WidgetTester tester) => tester.widget<QthMap>(find.byType(QthMap));
  Offset mapCentre(WidgetTester tester) => tester.getCenter(find.byType(QthMap));

  Future<void> tapMapCentre(WidgetTester tester) async {
    await tester.tapAt(mapCentre(tester));
    await tester.pump(const Duration(milliseconds: 600)); // past the double-tap window
    await tester.pumpAndSettle();
  }

  group('resolveMapSource', () {
    test('default: the imported file if installed, else the offline basemap', () {
      expect(resolveMapSource(null, fileAvailable: true), MapSource.file);
      expect(resolveMapSource(null, fileAvailable: false), MapSource.basemap);
    });
    test('saved choice wins; a removed file falls back to the basemap', () {
      expect(resolveMapSource('osm', fileAvailable: true), MapSource.osm);
      expect(resolveMapSource('topo', fileAvailable: false), MapSource.openTopo);
      expect(resolveMapSource('file', fileAvailable: false), MapSource.basemap);
      expect(resolveMapSource('bogus', fileAvailable: false), MapSource.basemap);
    });
  });

  group('initialMapView', () {
    test('current position wins over a saved camera, at the local zoom', () {
      final v = initialMapView(position: const LatLng(49, 20), savedCamera: [10, 10, 5], focus: const LatLng(1, 1));
      expect(v.center, const LatLng(49, 20));
      expect(v.zoom, PhoneMapTuning.initialZoom);
    });
    test('no position: saved camera, then target, then default', () {
      expect(initialMapView(savedCamera: [54.5, 18.5, 9.5]).center, const LatLng(54.5, 18.5));
      expect(initialMapView(savedCamera: [54.5, 18.5, 9.5]).zoom, 9.5);
      expect(initialMapView(savedCamera: ['x', 1, 2], focus: const LatLng(1, 2)).center, const LatLng(1, 2));
      expect(initialMapView(savedCamera: [99, 0, 5]).zoom, PhoneMapTuning.noFixZoom, reason: 'invalid camera ignored');
      expect(initialMapView().center, const LatLng(PhoneMapTuning.noFixLat, PhoneMapTuning.noFixLon));
    });
  });

  testWidgets('opens on the current position at the local zoom, even with a saved camera', (tester) async {
    await GetStorage().write('map_camera', [10.0, 10.0, 6.0]);
    final data = _FakeData(sota, pota)..potaLoad.complete(null);
    await open(tester, data, position: _pos(49.5, 20.1));
    final cam = map(tester).controller!.camera;
    expect(cam.center.latitude, closeTo(49.5, 1e-6));
    expect(cam.zoom, PhoneMapTuning.initialZoom);
  });

  testWidgets('no fix: uses the dashboard\'s last fix; else last camera, then centres on the first fix', (tester) async {
    final data = _FakeData(sota, pota)..potaLoad.complete(null);
    // The dashboard already published a fix → that is the current position.
    await open(tester, data, live: ValueNotifier(_pos(51, 17)));
    expect(map(tester).controller!.camera.center.latitude, closeTo(51, 1e-6));
    await tester.pageBack();
    await tester.pumpAndSettle();
    expect(GetStorage().read<List>('map_camera')?.first, closeTo(51, 1e-6), reason: 'view saved on close');

    // Nothing at all → last viewed camera; the first fix then centres + zooms in.
    await GetStorage().write('map_camera', [54.0, 18.0, 7.0]);
    final live = ValueNotifier<Position?>(null);
    await open(tester, data, live: live);
    LatLng centre() => map(tester).controller!.camera.center;
    expect(centre().latitude, closeTo(54, 1e-6));
    expect(map(tester).controller!.camera.zoom, 7);
    live.value = _pos(54.4, 18.6);
    await tester.pump();
    expect(centre().latitude, closeTo(54.4, 1e-6));
    expect(map(tester).controller!.camera.zoom, PhoneMapTuning.initialZoom);
  });

  testWidgets('shows all selected categories at once; POTA added when its table arrives', (tester) async {
    final data = _FakeData(sota, pota);
    await open(tester, data);

    expect(find.text('SOTA'), findsOneWidget);
    expect(find.text('POTA'), findsOneWidget);
    expect(map(tester).poiSources, [sota]);
    expect(find.byType(LinearProgressIndicator), findsOneWidget);
    expect(data.loadCalls, [PoiCategory.pota]);

    data.potaLoad.complete(pota);
    await tester.pump();
    expect(map(tester).poiSources, [sota, pota], reason: 'several programs visible together for planning');
    expect(find.byType(LinearProgressIndicator), findsNothing);

    // Hiding a category removes it and persists the selection.
    await tester.tap(find.text('SOTA'));
    await tester.pump();
    expect(map(tester).poiSources, [pota]);
    expect(data.saved, {PoiCategory.pota});
    expect(data.unloaded, [PoiCategory.sota], reason: 'switching off frees the table (P10)');

    // Back on: available again (from memory or reloaded).
    await tester.tap(find.text('SOTA'));
    await tester.pump();
    await tester.pump();
    expect(map(tester).poiSources, [sota, pota]);

    await tester.pageBack();
    await tester.pumpAndSettle();
    expect(data.released, 1, reason: 'tables loaded for the map are freed on close');
  });

  testWidgets('tap POI → Navigate here sets the active waypoint and pops true', (tester) async {
    final data = _FakeData(sota, pota)..potaLoad.complete(null);
    final result = await open(tester, data, position: _pos(summit.latitude, summit.longitude));

    await tapMapCentre(tester);
    expect(find.text('Navigate here'), findsOneWidget);
    await tester.tap(find.text('Navigate here'));
    await tester.pumpAndSettle();

    final active = WaypointService.instance.active;
    expect(active, isNotNull);
    expect(active!.name, 'SP/TA-001 Name SP/TA-001');
    expect(active.lat, closeTo(summit.latitude, 1e-9));
    expect(result(), isTrue);
    expect(find.byType(MapScreen), findsNothing);
  });

  testWidgets('selecting a summit draws its zone (night: pure red); closing the sheet removes it', (tester) async {
    final files = summitFixtureFiles();
    final data = _FakeData(sota, pota)..potaLoad.complete(null);
    await open(tester, data,
        position: _pos(summit.latitude, summit.longitude),
        dayMode: false,
        zoneService: ActivationZoneService(summits: SummitZones((n) async => files[n])));
    expect(map(tester).zone, isNull);

    await tapMapCentre(tester);
    expect(find.text('Navigate here'), findsOneWidget);
    final zone = map(tester).zone;
    expect(zone, isNotNull);
    expect(zone!.source, ZoneSource.summit);
    expect(zone.capped, isTrue);
    expect(find.byType(ActivationZoneLayer), findsOneWidget);
    final c = ActivationZoneLayer.colors(PoiCategory.sota, false);
    expect(c.border.g + c.border.b + c.fill.g + c.fill.b, 0);
    final sheetList = find.descendant(of: find.byType(RefDetailSheet), matching: find.byType(Scrollable)).first;
    await tester.scrollUntilVisible(find.byKey(const ValueKey('zoneMapText')), 150, scrollable: sheetList);
    expect(find.byKey(const ValueKey('zoneMapText')), findsOneWidget);
    expect(find.textContaining('from elevation data'), findsOneWidget);
    expect(find.textContaining('extends beyond the drawn area'), findsOneWidget);

    await tester.tapAt(const Offset(200, 40)); // the sheet's barrier
    await tester.pumpAndSettle();
    expect(find.text('Navigate here'), findsNothing);
    expect(map(tester).zone, isNull);
    expect(find.byType(ActivationZoneLayer), findsNothing);
  });

  testWidgets('pinned zone stays after the sheet closes; 2 pins → common area drawn (night: pure red)',
      (tester) async {
    final files = summitFixtureFiles();
    final service = ActivationZoneService(summits: SummitZones((n) async => files[n]));
    final store = MemoryPinStore();
    final pins = PinnedZones(store: store, service: service, runner: (z, _) async => commonArea(z));
    final data = _FakeData(sota, pota)..potaLoad.complete(null);
    await open(tester, data,
        position: _pos(summit.latitude, summit.longitude), dayMode: false, zoneService: service, pinnedZones: pins);
    expect(find.byType(ZonesBar), findsNothing, reason: 'no bar without pins');

    await tapMapCentre(tester);
    expect(find.text('Navigate here'), findsOneWidget);
    final sheetList = find.descendant(of: find.byType(RefDetailSheet), matching: find.byType(Scrollable)).first;
    await tester.scrollUntilVisible(find.byKey(const ValueKey('zonePinButton')), 150, scrollable: sheetList);
    // Built is not on screen (lazy list cache extent): bring it fully into view.
    await tester.ensureVisible(find.byKey(const ValueKey('zonePinButton')));
    await tester.pumpAndSettle();
    expect(map(tester).zone, isNotNull);
    await tester.tap(find.byKey(const ValueKey('zonePinButton')));
    await tester.pump();
    expect(find.text('Unpin zone'), findsOneWidget);
    expect(map(tester).zone, isNull, reason: 'the pinned zone is not drawn twice');
    expect(map(tester).pinnedZones.single.source, ZoneSource.summit);

    await tester.tapAt(const Offset(200, 40)); // close the sheet
    await tester.pumpAndSettle();
    expect(find.text('Navigate here'), findsNothing);
    expect(map(tester).zone, isNull);
    expect(map(tester).pinnedZones.single.source, ZoneSource.summit, reason: 'still drawn after closing');
    expect(map(tester).pinnedPoints.single.latitude, closeTo(summit.latitude, 1e-9));
    expect(find.byType(PinnedZonesLayer), findsOneWidget);
    expect(find.byType(PinnedMarkersLayer), findsOneWidget);
    expect(find.byType(ZonesBar), findsOneWidget);
    expect(find.textContaining('1 zone pinned'), findsOneWidget);
    expect((store.values[PinnedZones.storageKey] as List).single['r'], 'SP/TA-001');

    // A second pin overlapping the summit zone → the common area on top.
    pins.pin(PoiHit.ref(PoiCategory.bota, const HamRef(ref: 'B/SP-0001', name: 'B', lat: 49.2, lon: 19.9), 49.2, 19.9));
    await tester.pumpAndSettle();
    expect(map(tester).pinnedZones.length, 2);
    expect(map(tester).commonArea, isNotEmpty);
    expect(find.byType(PinnedZonesLayer), findsNWidgets(2), reason: 'zones + common area on top');
    expect(find.textContaining('Common area ≈'), findsOneWidget);
    expect(find.textContaining('from you'), findsOneWidget, reason: 'distance from the GPS position');
    final c = PinnedZonesLayer.commonColors(false);
    expect(c.fill.g + c.fill.b + c.border.g + c.border.b, 0);

    // Hide all → nothing drawn, the bar stays.
    await tester.tap(find.byKey(const ValueKey('zonesBarVisibility')));
    await tester.pump();
    expect(map(tester).pinnedZones, isEmpty);
    expect(map(tester).commonArea, isEmpty);
    expect(find.text('Zones hidden'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('zonesBarVisibility')));
    await tester.pump();

    // List → Navigate to the common area → the target is inside it.
    await tester.tap(find.byKey(const ValueKey('zonesBarOpen')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('zonesNavigateCommon')));
    await tester.pumpAndSettle();
    final active = WaypointService.instance.active!;
    expect(active.name, startsWith('Common area'));
    expect(active.lat, closeTo(49.2, 0.002));
  });

  testWidgets('a summit without bundled zone draws nothing extra', (tester) async {
    final data = _FakeData(sota, pota)..potaLoad.complete(null);
    await open(tester, data,
        position: _pos(summit.latitude, summit.longitude),
        zoneService: ActivationZoneService(summits: SummitZones((_) async => null)));
    await tapMapCentre(tester);
    expect(find.text('Navigate here'), findsOneWidget);
    expect(map(tester).zone, isNull);
    final sheetList = find.descendant(of: find.byType(RefDetailSheet), matching: find.byType(Scrollable)).first;
    await tester.scrollUntilVisible(find.text('Within 25 m vertically of the summit'), 150, scrollable: sheetList);
    expect(find.text('Within 25 m vertically of the summit'), findsOneWidget, reason: 'the text rule stays');
    expect(find.byKey(const ValueKey('zoneMapText')), findsNothing);
  });

  testWidgets('long press adds a waypoint only after confirming', (tester) async {
    final data = _FakeData(sota, pota)..potaLoad.complete(null);
    await open(tester, data, position: _pos(50, 15));
    final ws = WaypointService.instance;

    await tester.longPressAt(mapCentre(tester));
    await tester.pumpAndSettle();
    expect(find.text('Add waypoint here?'), findsOneWidget);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(ws.waypoints, isEmpty);

    await tester.longPressAt(mapCentre(tester));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), 'Camp');
    await tester.tap(find.text('Add'));
    await tester.pumpAndSettle();
    expect(ws.waypoints.single.name, 'Camp');
    expect(ws.waypoints.single.lat, closeTo(50, 0.01));
    expect(ws.activeId, isNull, reason: 'adding a waypoint does not start navigation');
  });

  testWidgets('tap waypoint: Navigate sets it active; when active, Stop navigating clears it', (tester) async {
    final ws = WaypointService.instance;
    final w = ws.addManual('Hut', 50, 15);
    final data = _FakeData(sota, pota)..potaLoad.complete(null);
    var result = await open(tester, data, position: _pos(50, 15));

    await tapMapCentre(tester);
    expect(find.text('Hut'), findsWidgets);
    await tester.tap(find.text('Navigate'));
    await tester.pumpAndSettle();
    expect(ws.activeId, w.id);
    expect(result(), isTrue);

    result = await open(tester, data, position: _pos(50, 15));
    await tapMapCentre(tester);
    await tester.tap(find.text('Stop navigating'));
    await tester.pumpAndSettle();
    expect(ws.activeId, isNull);
    expect(find.byType(MapScreen), findsOneWidget, reason: 'stopping keeps the map open');
  });

  // Pixel level (night_pixel_support.dart): the map screen on the night theme
  // with colourful raster tiles (white paper, green and blue areas), POI dots,
  // a route, a nav waypoint and a MOB — every pixel pure red (the tile filter
  // must remove all colour), no large kN0-level area; then the offline basemap.
  testWidgets('night pixels: raster tiles, POIs, route, MOB — pure red, no glare', (tester) async {
    await loadNightTestFonts();
    final png = (await tester.runAsync(() async {
      final rec = ui.PictureRecorder();
      final c = ui.Canvas(rec);
      c.drawRect(const Rect.fromLTWH(0, 0, 256, 256), Paint()..color = const Color(0xFFFFFFFF));
      c.drawRect(const Rect.fromLTWH(0, 0, 128, 128), Paint()..color = const Color(0xFF2E7D32));
      c.drawRect(const Rect.fromLTWH(128, 128, 128, 128), Paint()..color = const Color(0xFF1565C0));
      c.drawLine(const Offset(0, 200), const Offset(256, 60), Paint()..color = const Color(0xFFFFC107)..strokeWidth = 6);
      final img = await rec.endRecording().toImage(256, 256);
      final b = await img.toByteData(format: ui.ImageByteFormat.png);
      return b!.buffer.asUint8List();
    }))!;
    final ws = WaypointService.instance;
    ws.navigateTo('Hut', 50.02, 15.03);
    ws.addEmergency(49.99, 14.98);
    final data = _FakeData(sota, pota)..potaLoad.complete(null);
    await open(tester, data,
        position: _pos(50, 15), dayMode: false, appTheme: true, loadTiles: () async => ProviderTiles(provider: _PngTiles(png), attribution: 'Test map'));
    // Let the tile images decode (real async), then paint them.
    for (var i = 0; i < 3; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 100)));
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect(map(tester).tiles, isA<ProviderTiles>());
    await expectNightSafe(tester, 'map: raster tiles + POIs + route + MOB');

    await tester.tap(find.byTooltip('Map layer'));
    await tester.pumpAndSettle();
    await expectNightSafe(tester, 'map: layer menu');
    await tester.tap(find.text('Offline basemap').last);
    await tester.pumpAndSettle();
    await expectNightSafe(tester, 'map: offline basemap');
    ws.clearEmergency();
    ws.deactivate();
  });

  testWidgets('MOB marker: Delete asks first; Cancel keeps it, Delete removes it and stops navigating', (tester) async {
    final ws = WaypointService.instance;
    final mob = ws.addEmergency(50, 15);
    ws.setActive(mob.id);
    final data = _FakeData(sota, pota)..potaLoad.complete(null);
    await open(tester, data, position: _pos(50, 15), dayMode: false);

    await tapMapCentre(tester);
    expect(find.byKey(const ValueKey('mapMobDelete')), findsOneWidget);
    // Night mode: the destructive button is pure red.
    final label = tester.widget<Text>(find.descendant(of: find.byKey(const ValueKey('mapMobDelete')), matching: find.text('Delete')));
    final c = label.style!.color!;
    expect(((c.g * 255).round(), (c.b * 255).round()), (0, 0));

    await tester.tap(find.byKey(const ValueKey('mapMobDelete')));
    await tester.pumpAndSettle();
    expect(find.text('Delete ${mob.name}?'), findsOneWidget);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(ws.waypoints.any((w) => w.id == mob.id), isTrue, reason: 'Cancel keeps the MOB');
    expect(ws.emergencyId, mob.id);

    await tapMapCentre(tester);
    await tester.tap(find.byKey(const ValueKey('mapMobDelete')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('mapMobDeleteConfirm')));
    await tester.pumpAndSettle();
    expect(ws.waypoints.any((w) => w.id == mob.id), isFalse);
    expect(ws.emergencyId, isNull);
    expect(ws.activeId, isNull, reason: 'navigation to a deleted MOB stops');
    expect(find.byType(MapScreen), findsOneWidget, reason: 'deleting keeps the map open');
  });

  testWidgets('ordinary waypoints have no Delete in the map sheet', (tester) async {
    WaypointService.instance.addManual('Hut', 50, 15);
    final data = _FakeData(sota, pota)..potaLoad.complete(null);
    await open(tester, data, position: _pos(50, 15));
    await tapMapCentre(tester);
    expect(find.text('Hut'), findsWidgets);
    expect(find.byKey(const ValueKey('mapMobDelete')), findsNothing);
  });

  testWidgets('follows live fixes until the user pans the map', (tester) async {
    final live = ValueNotifier<Position?>(null);
    final data = _FakeData(sota, pota)..potaLoad.complete(null);
    await open(tester, data, position: _pos(50, 15), live: live);
    LatLng centre() => map(tester).controller!.camera.center;

    live.value = _pos(50.01, 15.01);
    await tester.pump();
    expect(centre().latitude, closeTo(50.01, 1e-6));
    // One position button: filled while following, outline when not.
    expect(find.byIcon(Icons.my_location), findsOneWidget);
    expect(find.byTooltip('Following my position'), findsOneWidget);

    await tester.drag(find.byType(QthMap), const Offset(80, 60));
    await tester.pumpAndSettle();
    expect(find.byIcon(Icons.location_searching), findsOneWidget, reason: 'a pan turns follow-me off');
    expect(find.byIcon(Icons.my_location), findsNothing);
    final panned = centre();

    live.value = _pos(50.02, 15.02);
    await tester.pump();
    expect(centre(), panned, reason: 'no auto-move while follow is off');
    expect(map(tester).nav.position, const LatLng(50.02, 15.02));

    // A tap re-centres on the latest fix and turns follow on again.
    await tester.tap(find.byKey(const ValueKey('mapFollow')));
    await tester.pump();
    expect(centre().latitude, closeTo(50.02, 1e-6));
    expect(find.byIcon(Icons.my_location), findsOneWidget);
    live.value = _pos(50.03, 15.03);
    await tester.pump();
    expect(centre().latitude, closeTo(50.03, 1e-6), reason: 'following again');
    // Tapping while following keeps following (and re-centres).
    await tester.tap(find.byKey(const ValueKey('mapFollow')));
    await tester.pump();
    expect(find.byIcon(Icons.my_location), findsOneWidget);
    final btn = tester.getSize(find.descendant(of: find.byKey(const ValueKey('mapFollow')), matching: find.byType(IconButton)));
    expect(btn.width, greaterThanOrEqualTo(48));
    expect(btn.height, greaterThanOrEqualTo(48));
  });

  testWidgets('map source: file by default when installed; switching rebuilds a fresh provider', (tester) async {
    final built = <_FakeTiles>[];
    Future<MapTiles?> load() async {
      final p = _FakeTiles();
      built.add(p);
      return ProviderTiles(provider: p, attribution: 'Test map');
    }

    final data = _FakeData(sota, pota)..potaLoad.complete(null);
    await open(tester, data, position: _pos(50, 15), loadTiles: load);
    expect(map(tester).tiles, isA<ProviderTiles>());
    expect(map(tester).showBasemap, isTrue);
    expect(find.text('Test map'), findsOneWidget, reason: 'attribution visible');

    Future<void> pick(String label) async {
      await tester.tap(find.byTooltip('Map layer'));
      await tester.pumpAndSettle();
      await tester.tap(find.text(label).last);
      await tester.pumpAndSettle();
    }

    await pick('OpenStreetMap (online)');
    expect(map(tester).tiles, OnlineTiles.osm);
    expect(map(tester).showBasemap, isTrue, reason: 'basemap stays under online tiles (no signal)');
    expect(built.single.disposed, 1, reason: 'flutter_map disposed the file provider');
    expect(GetStorage().read<String>('map_source'), 'osm');

    await pick('Offline map file');
    expect(built.length, 2);
    expect((map(tester).tiles as ProviderTiles).provider, same(built.last));

    await pick('Offline basemap');
    expect(map(tester).tiles, isA<NoTiles>());
  });

  testWidgets('attribution: OSM-based sources open the OSM copyright page; others are not links', (tester) async {
    final opened = <Uri>[];
    final data = _FakeData(sota, pota)..potaLoad.complete(null);
    await open(tester, data,
        position: _pos(50, 15),
        loadTiles: () async => ProviderTiles(provider: _FakeTiles(), attribution: 'Test map'),
        openLink: (u) async {
          opened.add(u);
          return true;
        });
    expect(map(tester).onAttributionTap, isNull, reason: 'a non-OSM file has no licence link');

    await tester.tap(find.byTooltip('Map layer'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('OpenStreetMap (online)').last);
    await tester.pumpAndSettle();
    expect(map(tester).onAttributionTap, isNotNull);
    await tester.tap(find.text(OnlineTiles.osm.attribution));
    await tester.pump();
    expect(opened, [Uri.parse('https://www.openstreetmap.org/copyright')]);

    expect(attributionLinkFor('© OpenStreetMap contributors, SRTM | style © OpenTopoMap (CC-BY-SA)'),
        osmCopyrightUrl);
    expect(attributionLinkFor('Map data (c) openstreetmap.org'), osmCopyrightUrl, reason: 'offline file metadata');
    expect(attributionLinkFor('GUGiK'), isNull);
  });

  testWidgets('closing the map trims the basemap store (P11)', (tester) async {
    final store = _TrimCountingStore();
    final data = _FakeData(sota, pota)..potaLoad.complete(null);
    await open(tester, data, position: _pos(50, 15), store: store);
    expect(store.trims, 0);
    tester.state<NavigatorState>(find.byType(Navigator)).pop();
    await tester.pumpAndSettle();
    expect(find.byType(MapScreen), findsNothing);
    expect(store.trims, 1);
  });

  testWidgets('rating chip: Favourites mode and ratings passed to the map, persisted', (tester) async {
    final act = ActivationService.instance;
    await act.setFavourite(PoiCategory.sota, 'sp/ta-001', true);
    addTearDown(() async {
      await act.setRatingFilter(PoiRatingFilter.normal);
      await act.setFavourite(PoiCategory.sota, 'SP/TA-001', false);
    });
    final data = _FakeData(sota, pota)..potaLoad.complete(null);
    await open(tester, data, position: _pos(summit.latitude, summit.longitude));
    var a = map(tester).activation!;
    expect(a.ratingFilter, PoiRatingFilter.normal, reason: 'Default: avoided hidden');
    expect(identical(a.user, act.user), isTrue);
    expect(a.user.isFavourite(PoiCategory.sota, 'SP/TA-001'), isTrue);

    await tester.tap(find.byKey(const ValueKey('ratingFilterChip')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('ratingFilter_favourites')));
    await tester.pumpAndSettle();
    a = map(tester).activation!;
    expect(a.ratingFilter, PoiRatingFilter.favourites);
    expect(a.filter, ActivationFilter.all, reason: 'combines with the Show filter');
    expect(GetStorage().read<String>(ActivationService.ratingFilterKey), 'favourites');
    expect(find.text('Show: All'), findsOneWidget, reason: 'the Show chip stays');
  });

  testWidgets('saved online choice is restored; an unused probe provider is disposed', (tester) async {
    await GetStorage().write('map_source', 'topo');
    final probe = _FakeTiles();
    final data = _FakeData(sota, pota)..potaLoad.complete(null);
    await open(tester, data, loadTiles: () async => ProviderTiles(provider: probe));
    expect(map(tester).tiles, OnlineTiles.openTopoMap);
    expect(probe.disposed, 1);
  });

  testWidgets('Show chip: filter persisted and passed to the map with the activation log', (tester) async {
    final act = ActivationService.instance;
    await act.addActivation(PoiCategory.sota, 'SP/TA-001', DateTime.now());
    addTearDown(() async {
      await act.setFilter(ActivationFilter.all);
      await act.clearAll();
    });
    final data = _FakeData(sota, pota)..potaLoad.complete(null);
    await open(tester, data, position: _pos(summit.latitude, summit.longitude));

    var a = map(tester).activation!;
    expect(a.filter, ActivationFilter.all);
    expect(identical(a.log, act.log), isTrue);
    expect(a.log.isActivated(PoiCategory.sota, 'SP/TA-001'), isTrue);
    final rev = a.revision;

    await tester.tap(find.text('Show: All'));
    await tester.pumpAndSettle();
    await tester.tap(find.text(ActivationFilter.never.label).last);
    await tester.pumpAndSettle();

    a = map(tester).activation!;
    expect(a.filter, ActivationFilter.never);
    expect(a.revision, greaterThan(rev));
    expect(GetStorage().read<String>(ActivationService.filterKey), ActivationFilter.never.id);
    expect(find.text('Show: ${ActivationFilter.never.label}'), findsOneWidget,
        reason: 'chip always reads "Show: <filter>"');

    // The menu marks the current filter with a check.
    await tester.tap(find.text('Show: ${ActivationFilter.never.label}'));
    await tester.pumpAndSettle();
    final check = find.byIcon(Icons.check);
    expect(check, findsOneWidget);
    expect((tester.getCenter(check).dy - tester.getCenter(find.text(ActivationFilter.never.label).last).dy).abs(),
        lessThan(2), reason: 'check mark on the current row');
    await tester.tapAt(const Offset(5, 5)); // close the menu
    await tester.pumpAndSettle();

    // A change elsewhere (e.g. the detail sheet) reaches the map too.
    await act.clearAll();
    await tester.pump();
    expect(map(tester).activation!.log.isEmpty, isTrue);
    expect(map(tester).activation!.revision, greaterThan(a.revision));
  });

  testWidgets('category switched off while loading is freed when it lands, not shown', (tester) async {
    final data = _FakeData(sota, pota);
    await open(tester, data);
    expect(data.loadCalls, [PoiCategory.pota]);
    await tester.tap(find.text('POTA'));
    await tester.pump();
    expect(data.unloaded, isEmpty, reason: 'nothing loaded yet');
    data.potaLoad.complete(pota);
    await tester.pump();
    await tester.pump();
    expect(map(tester).poiSources, [sota]);
    expect(data.unloaded, [PoiCategory.pota]);
  });

  test('followMoveNeeded: skips sub-2-px jitter, moves on real motion or zoom-in', () {
    final cam = MapCamera(
      crs: const Epsg3857(),
      center: const LatLng(50, 15),
      zoom: 13,
      rotation: 0,
      nonRotatedSize: const Size(400, 800),
    );
    // At z13 one pixel is ~12 m at 50°N.
    expect(followMoveNeeded(cam, const LatLng(50.00001, 15)), isFalse, reason: '~1 m');
    expect(followMoveNeeded(cam, const LatLng(50.001, 15)), isTrue, reason: '~110 m');
    expect(followMoveNeeded(cam, const LatLng(50.00001, 15), minZoom: 14), isTrue, reason: 'zoom-in requested');
    expect(followMoveNeeded(cam, const LatLng(50.00001, 15), minZoom: 10), isFalse);
  });

  testWidgets('follow-me ignores GPS jitter (no camera move)', (tester) async {
    final data = _FakeData(sota, pota)..potaLoad.complete(null);
    final live = ValueNotifier<Position?>(_pos(50, 15));
    await open(tester, data, live: live);
    final before = map(tester).controller!.camera.center;
    live.value = _pos(50.000001, 15.000001);
    await tester.pump();
    expect(map(tester).controller!.camera.center, before);
    live.value = _pos(50.01, 15);
    await tester.pump();
    expect(map(tester).controller!.camera.center.latitude, closeTo(50.01, 1e-6));
  });

  testWidgets('edge-to-edge: map buttons and Navigate here stay above the nav bar; sheet ends with room',
      (tester) async {
    final data = _FakeData(sota, pota)..potaLoad.complete(null);
    await open(tester, data, position: _pos(summit.latitude, summit.longitude));
    tester.view.padding = const FakeViewPadding(bottom: 48);
    addTearDown(tester.view.resetPadding);
    await tester.pumpAndSettle();

    final recentre = tester.getRect(find.byKey(const ValueKey('mapFollow')));
    expect(recentre.bottom, lessThanOrEqualTo(800 - 48));

    await tapMapCentre(tester);
    final sheet = tester.widget<RefDetailSheet>(find.byType(RefDetailSheet));
    expect(sheet.bottomInset, RefDetailSheet.floatingActionInset);
    final go = tester.getRect(find.byKey(const ValueKey('mapNavigateHere')));
    expect(go.bottom, lessThanOrEqualTo(800 - 48 - 16 + 0.5));

    // Scrolled to the end, the sheet's last button sits above the floating one.
    await tester.drag(find.byType(ListView).last, const Offset(0, -2000));
    await tester.pumpAndSettle();
    // The drag may only expand the sheet (the sheet grew with the zone
    // actions): make sure the list really is at its end.
    final pos = tester
        .state<ScrollableState>(
            find.descendant(of: find.byType(RefDetailSheet), matching: find.byType(Scrollable)).first)
        .position;
    // A lazy list: the extent grows as its end is built.
    for (var i = 0; i < 5 && pos.pixels < pos.maxScrollExtent; i++) {
      pos.jumpTo(pos.maxScrollExtent);
      await tester.pumpAndSettle();
    }
    final lastButton = tester.getRect(find.byType(OutlinedButton).last);
    expect(lastButton.bottom, lessThanOrEqualTo(go.top), reason: 'floating action covers no content');
  });

  testWidgets('landscape: waypoint sheet and add dialog scroll instead of overflowing', (tester) async {
    final ws = WaypointService.instance;
    ws.addManual('A very long waypoint name that wraps over several lines on a phone held sideways', 50, 15);
    final data = _FakeData(sota, pota)..potaLoad.complete(null);
    await open(tester, data, position: _pos(50, 15));
    tester.view.physicalSize = const Size(800, 260);
    await tester.pumpAndSettle();

    await tapMapCentre(tester);
    expect(tester.takeException(), isNull);
    expect(find.byType(SingleChildScrollView), findsWidgets);
    await tester.ensureVisible(find.text('Close'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Close'));
    await tester.pumpAndSettle();
    expect(find.text('Close'), findsNothing);

    await tester.longPressAt(mapCentre(tester));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(tester.widget<AlertDialog>(find.byType(AlertDialog)).scrollable, isTrue);
  });

  testWidgets('map buttons never cover the (multi-line) attribution: 360 dp, text scale 1.0 and 1.3',
      (tester) async {
    // A long offline-file credit wraps to 4+ lines on a 360 dp phone.
    const credit = 'Map data © OpenStreetMap contributors (ODbL) | Elevation: Copernicus DEM GLO-30 '
        '© DLR e.V. 2010-2014 and © Airbus Defence and Space GmbH 2014-2018 provided under COPERNICUS '
        'by the European Union and ESA; all rights reserved | Hillshade and contours rendered locally';
    final data = _FakeData(sota, pota)..potaLoad.complete(null);
    await open(tester, data,
        position: _pos(50, 15),
        loadTiles: () async => ProviderTiles(provider: _FakeTiles(), attribution: credit));
    tester.view.padding = const FakeViewPadding(bottom: 48);
    addTearDown(tester.view.resetPadding);
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    for (final scale in [1.0, 1.3]) {
      tester.platformDispatcher.textScaleFactorTestValue = scale;
      tester.view.physicalSize = const Size(360, 800);
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      final text = find.textContaining('Copernicus DEM');
      expect(text, findsOneWidget);
      final attr = tester.getRect(find.ancestor(of: text, matching: find.byType(Container)).first);
      expect(attr.height, greaterThan(4 * 10 * scale), reason: 'the credit really wraps to 4+ lines');
      final button = tester.getRect(find.byKey(const ValueKey('mapFollow')));
      expect(button.overlaps(attr), isFalse, reason: 'scale $scale: button $button, attribution $attr');
      expect(button.bottom, lessThanOrEqualTo(attr.top), reason: 'button sits above the attribution');
      expect(attr.bottom, lessThanOrEqualTo(800 - 48 + 0.5), reason: 'attribution above the nav bar');
      expect(attr.left, greaterThanOrEqualTo(0));
    }
  });
}

class _TrimCountingStore extends BasemapStore {
  _TrimCountingStore() : super(bundle: _bundle(), assetDir: 'bm/', decodeInBackground: false);
  int trims = 0;
  @override
  void trim() {
    trims++;
    super.trim();
  }
}
