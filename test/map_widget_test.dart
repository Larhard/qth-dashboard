import 'dart:convert';
import 'dart:typed_data';
import 'dart:ui' as ui;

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
import 'package:qth_dashboard/map/poi_layer.dart';
import 'package:qth_dashboard/map/poi_source.dart';
import 'package:qth_dashboard/map/qth_map.dart';
import 'package:qth_dashboard/map/tile_cache/cached_tile_provider.dart';
import 'package:qth_dashboard/map/tile_cache/tile_cache_io.dart';
import 'package:qth_dashboard/models/activation_log.dart';
import 'package:qth_dashboard/models/poi_category.dart';
import 'package:qth_dashboard/models/poi_hit.dart';
import 'package:qth_dashboard/models/poi_user_data.dart';
import 'package:qth_dashboard/models/waypoint.dart';
import 'package:qth_dashboard/refdata/basemap.dart';
import 'package:qth_dashboard/refdata/ref_table.dart';
import 'package:qth_dashboard/theme/palette.dart';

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

  testWidgets('favourites: star drawn day + night; favourites only hides the rest', (tester) async {
    final user = PoiUserData()..setFavourite(PoiCategory.sota, 'sp/ta-002', true);
    PoiHit? hit;
    Widget map(bool only, bool day) => QthMap(
          dayMode: day,
          initialCenter: center,
          initialZoom: 17,
          showBasemap: false,
          poiSources: [sota],
          activation: PoiActivation(
              log: ActivationLog()..add(PoiCategory.sota, 'SP/TA-002', DateTime(2026, 5, 1)),
              filter: ActivationFilter.all,
              user: user,
              ratingFilter: only ? PoiRatingFilter.favourites : PoiRatingFilter.all,
              revision: 1,
              today: DateTime(2026, 6, 1)),
          onTapPoi: (h) => hit = h,
        );
    for (final day in [true, false]) {
      await pumpMap(tester, map(false, day)); // star + ring painter
      expect(tester.takeException(), isNull);
    }
    await tapCentre(tester);
    expect(hit?.ref?.ref, 'SP/TA-001', reason: 'non-favourites shown without the flag');

    hit = null;
    await pumpMap(tester, map(true, true));
    for (var i = 0; i < 10; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 200)));
      await tester.pump();
    }
    expect(tester.takeException(), isNull);
    await tapCentre(tester);
    expect(hit?.ref?.ref, isNull, reason: 'SP/TA-001 is not a favourite → hidden');
  });

  testWidgets('avoid: Default hides it from the map, All draws it dimmed + struck (day + night) and taps it',
      (tester) async {
    final user = PoiUserData()..setAvoided(PoiCategory.sota, 'sp/ta-001', true);
    PoiHit? hit;
    Widget map(PoiRatingFilter rf, bool day) => QthMap(
          dayMode: day,
          initialCenter: center,
          initialZoom: 17,
          showBasemap: false,
          poiSources: [sota],
          activation: PoiActivation(
              log: ActivationLog(), filter: ActivationFilter.all, user: user, ratingFilter: rf, revision: 1),
          onTapPoi: (h) => hit = h,
        );
    for (final day in [true, false]) {
      await pumpMap(tester, map(PoiRatingFilter.all, day)); // dimmed dot + strike painter
      expect(tester.takeException(), isNull);
    }
    await tapCentre(tester);
    expect(hit?.ref?.ref, 'SP/TA-001', reason: 'All: the avoided POI is shown and tappable');

    hit = null;
    await pumpMap(tester, map(PoiRatingFilter.normal, true));
    for (var i = 0; i < 10; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 200)));
      await tester.pump();
    }
    expect(tester.takeException(), isNull);
    await tapCentre(tester);
    expect(hit?.ref?.ref, isNull, reason: 'Default: SP/TA-001 is avoided → hidden');
  });

  testWidgets('avoided dot pixels: dimmed category colour + strike; pure red (or black) at night', (tester) async {
    for (final day in [true, false]) {
      final pal = Palette(day);
      final colour = pal.poi(PoiCategory.sota);
      final rec = ui.PictureRecorder();
      final canvas = Canvas(rec);
      canvas.drawColor(pal.mapWater, BlendMode.src);
      canvas.drawCircle(const Offset(16, 16), MapTuning.poiDotRadiusPx, Paint()..color = avoidedPoiColor(colour));
      drawAvoidedStrike(
          canvas,
          const Offset(16, 16),
          MapTuning.poiDotRadiusPx,
          Paint()
            ..style = PaintingStyle.stroke
            ..strokeWidth = MapTuning.avoidedStrikeStrokePx
            ..color = colour);
      final pic = rec.endRecording();
      final bytes = await tester.runAsync(() async {
        final img = await pic.toImage(32, 32);
        final b = await img.toByteData(format: ui.ImageByteFormat.rawRgba);
        img.dispose();
        return b!;
      });
      pic.dispose();
      // Off the strike inside the dot: dimmed; on the strike (centre): brighter.
      int at(int x, int y) => (y * 32 + x) * 4;
      final wantR = (colour.toARGB32() >> 16) & 0xFF;
      final dimR = bytes!.getUint8(at(13, 13)); // upper-left quadrant, away from the ↗ strike
      final strikeR = bytes.getUint8(at(16, 16));
      expect(dimR, lessThan(wantR), reason: 'dimmed (day=$day)');
      expect(strikeR, greaterThan(dimR), reason: 'strike drawn over the dim dot (day=$day)');
      if (!day) {
        for (var i = 0; i < bytes.lengthInBytes; i += 4) {
          expect((bytes.getUint8(i + 1), bytes.getUint8(i + 2)), (0, 0), reason: 'night: pure red only');
        }
      }
    }
  });

  testWidgets('favourite star pixels: category colour by day, pure red (or black) at night', (tester) async {
    for (final day in [true, false]) {
      final pal = Palette(day);
      final colour = pal.poi(PoiCategory.sota);
      final rec = ui.PictureRecorder();
      final canvas = Canvas(rec);
      canvas.drawColor(pal.mapWater, BlendMode.src);
      drawFavouriteStar(canvas, const Offset(16, 16), Paint()..color = colour,
          Paint()
            ..style = PaintingStyle.stroke
            ..strokeWidth = 1
            ..color = pal.mapWater);
      final pic = rec.endRecording();
      final bytes = await tester.runAsync(() async {
        final img = await pic.toImage(32, 32);
        final b = await img.toByteData(format: ui.ImageByteFormat.rawRgba);
        img.dispose();
        return b!;
      });
      pic.dispose();
      final centre = favouriteStarCentre(const Offset(16, 16));
      final o = ((centre.dy.round()) * 32 + centre.dx.round()) * 4;
      final px = (bytes!.getUint8(o), bytes.getUint8(o + 1), bytes.getUint8(o + 2));
      final want = colour.toARGB32();
      expect(px, (((want >> 16) & 0xFF), ((want >> 8) & 0xFF), (want & 0xFF)), reason: 'star centre (day=$day)');
      if (!day) {
        for (var i = 0; i < bytes.lengthInBytes; i += 4) {
          expect((bytes.getUint8(i + 1), bytes.getUint8(i + 2)), (0, 0), reason: 'night: pure red only');
        }
      }
    }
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

  testWidgets('online layer: one provider per source across rebuilds; bounds; photo night filter (O6/O3/U2)',
      (tester) async {
    // Bounds far from the view → no tile is requested (no network in tests).
    const far = MapBounds(-60, -50, -59, -49);
    const a = OnlineTiles(urlTemplate: 'https://a.example/{z}/{x}/{y}.png', attribution: 'A', bounds: far);
    const b = OnlineTiles(
        urlTemplate: 'https://b.example/{z}/{x}/{y}.png', attribution: 'B', bounds: far, photo: true);
    Widget map(OnlineTiles t, bool day, {List<Waypoint> wps = const []}) => QthMap(
          dayMode: day,
          initialCenter: center,
          initialZoom: 10,
          showBasemap: false,
          tiles: t,
          nav: NavOverlay(waypoints: wps),
        );
    TileLayer layer() => tester.widget<TileLayer>(find.byType(TileLayer));

    await pumpMap(tester, map(a, true));
    final p1 = layer().tileProvider;
    // Native (incl. tests): the persistent LRU tile cache; web: NetworkTileProvider.
    expect(p1, isA<CachedTileProvider>());
    expect(layer().tileBounds, LatLngBounds(const LatLng(-50, -60), const LatLng(-49, -59)));

    // GPS-like rebuilds and a night toggle keep the same provider (no new HTTP client).
    for (var i = 0; i < 3; i++) {
      await pumpMap(tester, map(a, true, wps: [
        Waypoint(id: '$i', name: 'w', lat: 49 + i * 0.01, lon: 20, timestamp: DateTime(2026)),
      ]));
      expect(identical(layer().tileProvider, p1), isTrue);
    }
    await pumpMap(tester, map(a, false));
    expect(identical(layer().tileProvider, p1), isTrue);
    expect(tester.widget<ColorFiltered>(find.byType(ColorFiltered)).colorFilter, nightTileFilter(),
        reason: 'map paper: inverted luminance');

    // Another source → a new provider; the photo layer gets the photo filter.
    await pumpMap(tester, map(b, false));
    expect(identical(layer().tileProvider, p1), isFalse);
    expect(tester.widget<ColorFiltered>(find.byType(ColorFiltered)).colorFilter, nightTileFilter(photo: true));
    expect(tester.takeException(), isNull);
    // Each provider holds the tile cache while its layer lives; none is left open.
    expect(TileCache.instance.refs, 1);
    await tester.pumpWidget(const SizedBox());
    expect(TileCache.instance.refs, 0);
    expect(TileCache.instance.spawnCount, 0, reason: 'no tile requested → no worker');
  });

  testWidgets('attribution: above the system bar inset; tappable only with onAttributionTap (O4/U4)',
      (tester) async {
    tester.view.padding = const FakeViewPadding(bottom: 48);
    addTearDown(tester.view.resetPadding);
    final provider = _FakeTiles();
    var taps = 0;
    Widget map(VoidCallback? onTap) => QthMap(
          key: ValueKey(onTap == null),
          dayMode: true,
          initialCenter: center,
          initialZoom: 10,
          showBasemap: false,
          tiles: ProviderTiles(provider: provider, attribution: '© test tiles'),
          onAttributionTap: onTap,
        );
    await pumpMap(tester, map(null));
    final r = tester.getRect(find.text('© test tiles'));
    expect(r.bottom, lessThanOrEqualTo(800 - 48), reason: 'clear of the navigation bar');
    expect(find.descendant(of: find.byType(MapAttribution), matching: find.byType(GestureDetector)), findsNothing);

    await pumpMap(tester, map(() => taps++));
    await tester.tap(find.text('© test tiles'));
    await tester.pump(const Duration(milliseconds: 600));
    expect(taps, 1);
  });

  testWidgets('no POI categories → the old scene no longer answers taps (C4)', (tester) async {
    PoiHit? hit;
    Widget map(List<PoiSource> s) => QthMap(
          dayMode: true,
          initialCenter: center,
          initialZoom: 17,
          showBasemap: false,
          poiSources: s,
          onTapPoi: (h) => hit = h,
        );
    await pumpMap(tester, map([sota]));
    await tapCentre(tester);
    expect(hit, isNotNull);
    hit = null;
    await pumpMap(tester, map(const []));
    await tapCentre(tester);
    expect(hit, isNull);
  });

  testWidgets('POI picture: reused while panning, re-recorded on zoom bucket / night (P2)', (tester) async {
    final c = MapController();
    Widget map(bool day) => QthMap(
          dayMode: day,
          controller: c,
          initialCenter: center,
          initialZoom: 9,
          showBasemap: false,
          poiSources: [sota],
        );
    await pumpMap(tester, map(true));
    final r0 = PoiScenePicture.debugDotRecords;
    for (var i = 1; i <= 5; i++) {
      c.move(LatLng(center.latitude, center.longitude + i * 0.002), 9.02);
      await tester.pump();
    }
    expect(PoiScenePicture.debugDotRecords, r0, reason: 'small pans only translate the picture');
    c.move(center, 9.6);
    await tester.pump();
    expect(PoiScenePicture.debugDotRecords, greaterThan(r0));
    final r1 = PoiScenePicture.debugDotRecords;
    await pumpMap(tester, map(false));
    expect(PoiScenePicture.debugDotRecords, greaterThan(r1), reason: 'night colours');
    expect(tester.takeException(), isNull);
  });
}
