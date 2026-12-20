import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:qth_dashboard/map/basemap_layer.dart';
import 'package:qth_dashboard/map/map_projection.dart';
import 'package:qth_dashboard/refdata/basemap.dart';

BasemapSourceLayer _layer(BasemapKind kind, List<BasemapSourceFeature> f,
        {int minZoom = 0, int maxZoom = BasemapLayer.unbounded}) =>
    BasemapSourceLayer(kind: kind, minZoom: minZoom, maxZoom: maxZoom, scale: 10000, features: f);

BasemapSourceFeature _square(double lon, double lat, double size, {double minZoom = 0}) =>
    BasemapSourceFeature([
      [lon, lat, lon + size, lat, lon + size, lat + size, lon, lat + size]
    ], minZoom: minZoom);

/// Viewport around (lon, lat) spanning [spanDeg] of longitude, at [zoom].
MapViewport _view(double lon, double lat, double spanDeg, double zoom) {
  final ww = 256 * (1 << zoom.floor()).toDouble();
  final cx = unitX(lon), cy = unitY(lat), half = spanDeg / 720;
  return MapViewport(cx - half, cy - half, cx + half, cy + half, ww);
}

/// Serves an in-memory manifest + files.
class _FakeBundle extends CachingAssetBundle {
  final Map<String, Uint8List> files;
  final loads = <String>[];
  _FakeBundle(this.files);

  @override
  Future<ByteData> load(String key) async {
    loads.add(key);
    final b = files[key];
    if (b == null) throw StateError('missing $key');
    return ByteData.sublistView(b);
  }
}

void main() {
  const manifest = [
    (file: 'a.bin', minZoom: 0, maxZoom: 4, bytes: 1),
    (file: 'b.bin', minZoom: 4, maxZoom: 7, bytes: 1),
    (file: 'c.bin', minZoom: 7, maxZoom: 255, bytes: 1),
  ];

  group('lazy level-of-detail loading', () {
    test('only the file covering the zoom is requested', () {
      expect(basemapFilesToLoad(manifest, 2, {}).map((f) => f.file), ['a.bin']);
      expect(basemapFilesToLoad(manifest, 4, {}).map((f) => f.file), ['b.bin']);
      expect(basemapFilesToLoad(manifest, 6.99, {}).map((f) => f.file), ['b.bin']);
      expect(basemapFilesToLoad(manifest, 7, {}).map((f) => f.file), ['c.bin']);
      expect(basemapFilesToLoad(manifest, 18, {}).map((f) => f.file), ['c.bin'], reason: '255 = unbounded');
      expect(basemapFilesToLoad(manifest, 8, {'c.bin'}), isEmpty);
    });

    test('BasemapStore loads world_10m-like file only on first zoom ≥ 7', () async {
      Uint8List enc(int minZ, int maxZ) => encodeBasemap([
            _layer(BasemapKind.land, [_square(10, 50, 1)], minZoom: minZ, maxZoom: maxZ),
          ]);
      final bundle = _FakeBundle({
        'bm/manifest.json': utf8.encode(jsonEncode({
          'files': [
            for (final f in manifest) {'file': f.file, 'minZoom': f.minZoom, 'maxZoom': f.maxZoom}
          ]
        })),
        'bm/a.bin': enc(0, 4),
        'bm/b.bin': enc(4, 7),
        'bm/c.bin': enc(7, 255),
      });
      final store = BasemapStore(bundle: bundle, assetDir: 'bm/', decodeInBackground: false);
      var notified = 0;
      store.addListener(() => notified++);

      store.ensureZoom(3);
      await pumpEventQueue();
      expect(store.requestedFiles, {'a.bin'});
      expect(store.basemap!.layers.length, 1);
      expect(notified, 1);

      store.ensureZoom(5);
      store.ensureZoom(6.5);
      await pumpEventQueue();
      expect(store.requestedFiles, {'a.bin', 'b.bin'});
      expect(bundle.loads.where((k) => k == 'bm/c.bin'), isEmpty);

      store.ensureZoom(7.2);
      await pumpEventQueue();
      expect(store.requestedFiles, contains('c.bin'));
      expect(store.basemap!.layers.length, 3);
      store.ensureZoom(9);
      await pumpEventQueue();
      expect(bundle.loads.where((k) => k == 'bm/c.bin').length, 1, reason: 'loaded once');
    });

      // trim(): detailed files are freed (the zoom-0 file stays) and reload on demand.
      store.trim();
      expect(store.requestedFiles, {'a.bin'});
      expect(store.basemap!.layers.length, 1);
      store.ensureZoom(8);
      await pumpEventQueue();
      expect(bundle.loads.where((k) => k == 'bm/c.bin').length, 2, reason: 'reloaded after trim');
      expect(store.basemap!.layers.length, 2);

      // A load still in flight when trimmed is dropped.
      store.ensureZoom(5);
      store.trim();
      await pumpEventQueue();
      expect(store.requestedFiles, {'a.bin'});
      expect(store.basemap!.layers.length, 1);
    });
  });

  group('layer selection and culling', () {
    final map = Basemap.merge([
      Basemap.decode(encodeBasemap([
        _layer(BasemapKind.land, [_square(-170, -10, 20)], minZoom: 0, maxZoom: 4),
        _layer(BasemapKind.coastline, [
          BasemapSourceFeature([
            [-170, -10, -150, -10]
          ])
        ], minZoom: 0, maxZoom: 4),
      ])),
      Basemap.decode(encodeBasemap([
        _layer(BasemapKind.land, [
          _square(10, 50, 1),
          _square(20, 50, 1),
          _square(10.5, 50.2, 0.1, minZoom: 6), // small island, only from z6
          _square(179.5, 0, 0.4), // just west of the antimeridian
        ], minZoom: 4, maxZoom: 7),
      ])),
    ]);

    test('picks the LOD for the zoom and falls back while a finer one is missing', () {
      expect(basemapLayersFor(map, 2).map((l) => (l.kind, l.minZoom)),
          [(BasemapKind.land, 0), (BasemapKind.coastline, 0)]);
      // z5: land from the 4–7 file; coastline only exists at 0–4 → falls back.
      expect(basemapLayersFor(map, 5).map((l) => (l.kind, l.minZoom)),
          [(BasemapKind.land, 4), (BasemapKind.coastline, 0)]);
      // z8: nothing covers it (10m not loaded yet) → most detailed below.
      expect(basemapLayersFor(map, 8).map((l) => (l.kind, l.minZoom)),
          [(BasemapKind.land, 4), (BasemapKind.coastline, 0)]);
    });

    test('viewport culling and feature min zoom', () {
      final s5 = BasemapSelection.select(map, _view(10.5, 50.5, 4, 5), 5);
      expect(s5.features[BasemapKind.land]!.length, 1, reason: 'only the square at 10°E');
      final s6 = BasemapSelection.select(map, _view(10.5, 50.5, 4, 6), 6);
      expect(s6.features[BasemapKind.land]!.length, 2, reason: 'island appears at z6');
      final wide = BasemapSelection.select(map, _view(15, 50, 30, 5), 5);
      expect(wide.features[BasemapKind.land]!.length, 2);
    });

    test('a view across the antimeridian (unwrapped lon) finds features on both sides', () {
      // centre at 180°: x1 > 1 (unwrapped east)
      final s = BasemapSelection.select(map, _view(180, 0, 4, 5), 5);
      expect(s.features[BasemapKind.land]!.length, 1);
      final scene = BasemapScene.build(map, _view(180, 0, 4, 5), 5);
      // The square at 179.5..179.9 is drawn near the view centre (unwrapped).
      final b = scene.paths[BasemapKind.land]!.getBounds();
      final view = _view(180, 0, 4, 5).padded(0.5);
      expect(scene.originX + b.left / scene.scale, greaterThan(view.x0));
      expect(scene.originX + b.right / scene.scale, lessThan(view.x1));
    });

    test('scene is reused for small pans and rebuilt when leaving the padded area', () {
      final v = _view(10.5, 50.5, 4, 5);
      final scene = BasemapScene.build(map, v, 5);
      final nudged = MapViewport(v.x0 + v.width * 0.2, v.y0, v.x1 + v.width * 0.2, v.y1, v.worldWidth);
      expect(scene.serves(nudged, 5.2), isTrue);
      final far = MapViewport(v.x0 + v.width * 2, v.y0, v.x1 + v.width * 2, v.y1, v.worldWidth);
      expect(scene.serves(far, 5), isFalse);
      expect(scene.serves(v, 5.6), isFalse, reason: 'feature min-zoom bucket changed');
      final zoomedIn = MapViewport(v.x0 + v.width * 0.4, v.y0 + v.height * 0.4, v.x1 - v.width * 0.4,
          v.y1 - v.height * 0.4, v.worldWidth);
      expect(scene.serves(zoomedIn, 5.2), isFalse, reason: 're-cull after zooming in a lot');
    });

    test('long polylines are cut to the area', () {
      final line = <double>[for (var lon = -60.0; lon <= 60; lon += 1) ...[lon, 0.0]];
      final m = Basemap.decode(encodeBasemap([
        _layer(BasemapKind.river, [BasemapSourceFeature([line])]),
      ]));
      final scene = BasemapScene.build(m, _view(0, 0, 4, 7), 7);
      // view ±2° padded by 50% → ±4°: ~9 inner points + 1 neighbour each side.
      expect(scene.pointCount, inInclusiveRange(9, 13));
    });
  });

  // Not a pass/fail benchmark: prints the cost of scene builds on the real
  // bundled data (host CPU; a mid-range phone is ~3–5× slower).
  test('measure: scene build on the bundled basemap', () {
    Basemap load(String f) => Basemap.decode(File('assets/basemap/$f').readAsBytesSync());
    final low = Basemap.merge([load('world_110m.bin'), load('world_50m.bin')]);
    final all = Basemap.merge([low, load('world_10m.bin')]);
    final cases = <String, (Basemap, MapViewport, double)>{
      'world z1.5': (low, const MapViewport(-0.3, 0, 1.3, 1, 724), 1.5),
      'Europe z4.5': (low, _view(15, 50, 40, 4.5), 4.5),
      'Baltic z6.5': (low, _view(19, 56, 10, 6.5), 6.5),
      'Gdansk z9 (10m)': (all, _view(18.6, 54.4, 1.4, 9), 9),
      'Norway fjords z8 (10m)': (all, _view(6, 61, 3, 8), 8),
    };
    for (final e in cases.entries) {
      final (map, view, zoom) = e.value;
      BasemapScene.build(map, view, zoom); // warm-up (grid index)
      final sw = Stopwatch()..start();
      const runs = 5;
      late BasemapScene s;
      for (var i = 0; i < runs; i++) {
        s = BasemapScene.build(map, view, zoom);
      }
      // ignore: avoid_print
      print('${e.key}: ${s.selection.featureCount} features, ${s.pointCount} points, '
          '${(sw.elapsedMicroseconds / runs / 1000).toStringAsFixed(1)} ms per build');
      expect(s.pointCount, greaterThan(0));
    }
  });
}
