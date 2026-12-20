import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:latlong2/latlong.dart';
import 'package:qth_dashboard/config/tuning.dart';
import 'package:qth_dashboard/map/basemap_layer.dart';
import 'package:qth_dashboard/map/map_tiles.dart';
import 'package:qth_dashboard/map/nav_layers.dart';
import 'package:qth_dashboard/map/poi_activation.dart';
import 'package:qth_dashboard/map/poi_source.dart';
import 'package:qth_dashboard/map/qth_map.dart';
import 'package:qth_dashboard/models/activation_log.dart';
import 'package:qth_dashboard/models/poi_category.dart';
import 'package:qth_dashboard/models/poi_hit.dart';
import 'package:qth_dashboard/models/waypoint.dart';
import 'package:qth_dashboard/refdata/basemap.dart';
import 'package:qth_dashboard/refdata/ref_table.dart';

/// 1×1 transparent PNG.
final _png = base64Decode(
    'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA60e6kgAAAABJRU5ErkJggg==');

class _FakeTiles extends TileProvider {
  int disposed = 0;
  int requests = 0;
  @override
  ImageProvider getImage(TileCoordinates coordinates, TileLayer options) {
    requests++;
    return MemoryImage(_png);
  }

  @override
  void dispose() {
    disposed++;
    super.dispose();
  }
}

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
    BasemapSourceLayer(kind: BasemapKind.coastline, minZoom: 0, maxZoom: 255, scale: 10000, features: [
      BasemapSourceFeature([
        [18, 49, 21, 49]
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
    decodeInBackground: false,
  );
}

RefTable _table(List<(String, double, double)> rows) => RefTable.fromColumns(
      [for (final r in rows) '${r.$1}\tName ${r.$1}\t${r.$2}\t${r.$3}\t1000\t4'],
      Float64List.fromList([for (final r in rows) r.$2]),
      Float64List.fromList([for (final r in rows) r.$3]),
    );

void main() {
  const center = LatLng(49.2320, 19.9817);
  final sota = RefPoiSource(
      PoiCategory.sota,
      _table([
        ('SP/TA-001', 49.2320, 19.9817),
        ('SP/TA-002', 49.2324, 19.9821), // ~50 m away → clustered at low zoom
      ]));

  setUp(() async {
    // Built synchronously up front: widget tests run in fake async, where a
    // background isolate would never report back.
    await clusterIndexFor(sota, background: false);
  });

  Future<void> pumpMap(WidgetTester tester, Widget map) async {
    tester.view.physicalSize = const Size(400, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(MaterialApp(home: Scaffold(body: map)));
    await tester.pump(); // basemap manifest + file load (microtasks)
    await tester.pump();
  }

  Future<void> tapCentre(WidgetTester tester) async {
    await tester.tapAt(const Offset(200, 400));
    await tester.pump(const Duration(milliseconds: 600)); // past double-tap window
  }

  testWidgets('renders offline (no tiles) in day and night with all layers', (tester) async {
    final store = _store();
    for (final day in [true, false]) {
      await pumpMap(
        tester,
        QthMap(
          dayMode: day,
          initialCenter: center,
          initialZoom: 8,
          basemapStore: store,
          poiSources: [sota],
          nav: NavOverlay(
            position: center,
            headingDeg: 45,
            accuracyM: 30,
            waypoints: [
              Waypoint(id: 'w', name: 'Hut', lat: 49.25, lon: 20.0, timestamp: DateTime(2026)),
              Waypoint(
                  id: 'm', name: 'MOB', lat: 49.24, lon: 19.99, timestamp: DateTime(2026), isEmergency: true),
            ],
            target: Waypoint(id: 'w', name: 'Hut', lat: 49.25, lon: 20.0, timestamp: DateTime(2026)),
            anchor: const AnchorCircle(center, 50),
          ),
        ),
      );
      expect(tester.takeException(), isNull);
      expect(find.byType(FlutterMap), findsOneWidget);
      expect(find.byType(BasemapVectorLayer), findsOneWidget);
      expect(store.basemap, isNotNull, reason: 'basemap file loaded');
      expect(find.byType(TileLayer), findsNothing, reason: 'no tiles → no network layer');
      expect(find.byType(PlaceholderGridLayer), findsNothing,
          reason: "flutter_map's default grey grid would break night pure-red");
    }
  });

  testWidgets('tap on a single POI reports a PoiHit with distance from position', (tester) async {
    PoiHit? hit;
    await pumpMap(
      tester,
      QthMap(
        dayMode: true,
        initialCenter: center,
        initialZoom: 17,
        showBasemap: false,
        poiSources: [sota],
        nav: const NavOverlay(position: LatLng(49.2, 19.9)),
        onTapPoi: (h) => hit = h,
      ),
    );
    await tapCentre(tester);
    expect(hit, isNotNull);
    expect(hit!.ref!.ref, 'SP/TA-001');
    expect(hit!.distKm, closeTo(6.9, 0.5));
  });

  testWidgets('activation: All draws + taps activated POIs; Never-activated hides them', (tester) async {
    final log = ActivationLog()..add(PoiCategory.sota, 'SP/TA-001', DateTime(2026, 5, 1));
    PoiHit? hit;
    Widget map(ActivationFilter f, bool day) => QthMap(
          dayMode: day,
          initialCenter: center,
          initialZoom: 17,
          showBasemap: false,
          poiSources: [sota],
          activation: PoiActivation(log: log, filter: f, revision: 1, today: DateTime(2026, 6, 1)),
          onTapPoi: (h) => hit = h,
        );
    for (final day in [true, false]) {
      await pumpMap(tester, map(ActivationFilter.all, day)); // ring painter, day + night
      expect(tester.takeException(), isNull);
    }
    await tapCentre(tester);
    expect(hit?.ref?.ref, 'SP/TA-001', reason: 'activated POIs stay tappable');

    hit = null;
    await pumpMap(tester, map(ActivationFilter.never, true));
    // The filtered view's cluster index builds in an isolate: let it finish.
    for (var i = 0; i < 10; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 200)));
      await tester.pump();
    }
    expect(tester.takeException(), isNull);
    await tapCentre(tester);
    expect(hit?.ref?.ref, isNull, reason: 'SP/TA-001 is hidden; SP/TA-002 is ~40 px away');
  });

  testWidgets('clusterCellPx is passed to the POI layer (coarser grid clusters more)', (tester) async {
    PoiHit? hit;
    PoiClusterTap? tap;
    Widget map(double cell, LatLng at) => QthMap(
          key: ValueKey(cell),
          dayMode: false, // labels drawn with halo at night too
          initialCenter: at,
          initialZoom: 17,
          showBasemap: false,
          poiSources: [sota],
          clusterCellPx: cell,
          onTapPoi: (h) => hit = h,
          onTapCluster: (t) => tap = t,
        );
    await pumpMap(tester, map(MapTuning.clusterCellPx, center));
    expect(tester.takeException(), isNull);
    await tapCentre(tester);
    expect(hit?.ref?.ref, 'SP/TA-001');
    expect(tap, isNull);

    hit = null;
    // Centred between the two summits: where their bubble's centroid is.
    await pumpMap(tester, map(400, const LatLng(49.2322, 19.9819)));
    await tapCentre(tester);
    expect(hit, isNull);
    expect(tap?.count, 2, reason: '~40 px apart → one bubble on a 400 px grid');
  });

  testWidgets('tap on a cluster zooms in by default, or calls onTapCluster', (tester) async {
    final controller = MapController();
    await pumpMap(
      tester,
      QthMap(
        dayMode: true,
        controller: controller,
        initialCenter: center,
        initialZoom: 9,
        showBasemap: false,
        poiSources: [sota],
      ),
    );
    await tapCentre(tester);
    expect(controller.camera.zoom, closeTo(11, 1e-9));

    PoiClusterTap? tap;
    await pumpMap(
      tester,
      QthMap(
        key: const ValueKey('b'),
        dayMode: true,
        initialCenter: center,
        initialZoom: 9,
        showBasemap: false,
        poiSources: [sota],
        onTapCluster: (t) => tap = t,
      ),
    );
    await tapCentre(tester);
    expect(tap?.count, 2);
    expect(tap?.category, PoiCategory.sota);
  });

  testWidgets('waypoint tap wins over POIs; long press reports the point', (tester) async {
    Waypoint? tapped;
    LatLng? pressed;
    final wp = Waypoint(id: 'w', name: 'Here', lat: center.latitude, lon: center.longitude, timestamp: DateTime(2026));
    await pumpMap(
      tester,
      QthMap(
        dayMode: false,
        initialCenter: center,
        initialZoom: 17,
        showBasemap: false,
        poiSources: [sota],
        nav: NavOverlay(waypoints: [wp]),
        onTapWaypoint: (w) => tapped = w,
        onTapPoi: (_) => fail('POI must not win over a waypoint'),
        onLongPress: (p) => pressed = p,
      ),
    );
    await tapCentre(tester);
    expect(tapped?.id, 'w');

    await tester.longPressAt(const Offset(200, 400));
    await tester.pump(const Duration(milliseconds: 600));
    expect(pressed, isNotNull);
    expect(pressed!.latitude, closeTo(center.latitude, 1e-3));
    expect(pressed!.longitude, closeTo(center.longitude, 1e-3));
  });

  testWidgets('injected tile provider: attribution shown, survives night toggle, disposed with map',
      (tester) async {
    final provider = _FakeTiles();
    Widget map(bool day) => QthMap(
          dayMode: day,
          initialCenter: center,
          initialZoom: 10,
          showBasemap: false,
          tiles: ProviderTiles(provider: provider, attribution: '© test tiles', maxNativeZoom: 14),
        );
    await pumpMap(tester, map(true));
    expect(find.text('© test tiles'), findsOneWidget);
    expect(find.byType(ColorFiltered), findsNothing);
    expect(provider.requests, greaterThan(0));

    await pumpMap(tester, map(false));
    expect(find.byType(ColorFiltered), findsOneWidget, reason: 'night tiles recoloured');
    expect(provider.disposed, 0, reason: 'toggling night must not dispose the provider');

    await tester.pumpWidget(const SizedBox());
    expect(provider.disposed, 1);
  });
}
