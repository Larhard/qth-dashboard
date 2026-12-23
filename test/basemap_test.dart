import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:qth_dashboard/refdata/basemap.dart';

BasemapSourceLayer _layer(BasemapKind kind, List<BasemapSourceFeature> f,
        {int minZoom = 0, int maxZoom = BasemapLayer.unbounded, int scale = 10000}) =>
    BasemapSourceLayer(kind: kind, minZoom: minZoom, maxZoom: maxZoom, scale: scale, features: f);

void main() {
  group('codec', () {
    test('round-trip within quantization error, holes kept, rings stored open', () {
      final outer = [10.123456, 50.0, 11.98765, 50.00001, 11.5, 51.25, 10.123456, 50.0]; // closed
      final hole = [10.6, 50.3, 10.9, 50.3, 10.75, 50.6];
      final line = [-70.55555, -33.33333, -70.4, -33.2, -70.1, -33.0];
      final bytes = encodeBasemap([
        _layer(BasemapKind.land, [BasemapSourceFeature([outer, hole], minZoom: 1.7)]),
        _layer(BasemapKind.river, [BasemapSourceFeature([line], minZoom: 5)], minZoom: 4, maxZoom: 7),
      ]);
      final m = Basemap.decode(bytes);
      expect(m.layers.length, 2);

      final land = m.layers[0];
      expect(land.kind, BasemapKind.land);
      expect(land.maxZoom, BasemapLayer.unbounded);
      final f = land.features.single;
      expect(f.partCount, 2);
      expect(f.part(0).length, 6, reason: 'closing point dropped');
      expect(f.minZoom, closeTo(1.7, 1e-9));
      const err = 0.5 / 10000 + 1e-5; // half a unit + float32 rounding
      for (var k = 0; k < 6; k++) {
        expect(f.part(0)[k], closeTo(outer[k], err));
        expect(f.part(1)[k], closeTo(hole[k], err));
      }
      expect(f.west, closeTo(10.123456, err));
      expect(f.east, closeTo(11.98765, err));
      expect(f.south, closeTo(50.0, err));
      expect(f.north, closeTo(51.25, err));

      final river = m.layers[1];
      expect((river.minZoom, river.maxZoom), (4, 7));
      for (var k = 0; k < line.length; k++) {
        expect(river.features.single.coords[k], closeTo(line[k], err));
      }
    });

    test('degenerate parts are dropped; polygon without outer ring is dropped', () {
      final m = Basemap.decode(encodeBasemap([
        _layer(BasemapKind.lake, [
          BasemapSourceFeature([
            [0, 0, 0.00001, 0, 0, 0.00001], // collapses at scale 1e4
            [5, 5, 6, 5, 5, 6],
          ]),
          BasemapSourceFeature([
            [0, 0, 1, 0, 0, 1],
            [0.1, 0.1, 0.10001, 0.1, 0.1, 0.10001], // degenerate hole
          ]),
        ]),
        _layer(BasemapKind.border, [
          BasemapSourceFeature([
            [3, 3, 3.00001, 3.00001]
          ])
        ]),
      ]));
      expect(m.layers[0].features.single.partCount, 1);
      expect(m.layers[1].features, isEmpty);
    });

    test('rejects garbage', () {
      expect(() => Basemap.decode(utf8.encode('nope')), throwsFormatException);
      final good = encodeBasemap([
        _layer(BasemapKind.land, [
          BasemapSourceFeature([
            [0, 0, 1, 0, 0, 1]
          ])
        ])
      ]);
      expect(() => Basemap.decode(good.sublist(0, good.length - 2)), throwsFormatException);
    });
  });

  group('culling and LOD', () {
    final map = Basemap.merge([
      Basemap.decode(encodeBasemap([
        _layer(BasemapKind.land, [
          BasemapSourceFeature([
            [0, 0, 10, 0, 10, 10]
          ])
        ], minZoom: 0, maxZoom: 4, scale: 1000),
      ])),
      Basemap.decode(encodeBasemap([
        _layer(BasemapKind.land, [
          BasemapSourceFeature([
            [0, 0, 5, 0, 5, 5]
          ]),
          BasemapSourceFeature([
            [20, 20, 25, 20, 25, 25]
          ]),
        ], minZoom: 4, maxZoom: BasemapLayer.unbounded),
        _layer(BasemapKind.lake, [
          BasemapSourceFeature([
            [1, 1, 2, 1, 2, 2]
          ], minZoom: 0),
          BasemapSourceFeature([
            [3, 3, 3.1, 3, 3.1, 3.1]
          ], minZoom: 9), // small lake: only from zoom 9
        ], minZoom: 4, maxZoom: BasemapLayer.unbounded),
      ])),
    ]);

    test('layersFor picks the level of detail by zoom, in draw order', () {
      expect(map.layersFor(2).map((l) => (l.kind, l.minZoom)), [(BasemapKind.land, 0)]);
      expect(map.layersFor(3.999).single.minZoom, 0);
      expect(map.layersFor(4).map((l) => (l.kind, l.minZoom)),
          [(BasemapKind.land, 4), (BasemapKind.lake, 4)]);
      expect(map.layersFor(18).length, 2);
    });

    test('bbox culling', () {
      const view = BasemapBounds(-1, -1, 6, 6);
      expect(map.featuresIn(view, 5, BasemapKind.land).length, 1);
      expect(map.featuresIn(const BasemapBounds(19, 19, 30, 30), 5, BasemapKind.land).single.west, 20);
      expect(map.featuresIn(const BasemapBounds(40, 40, 50, 50), 5, BasemapKind.land), isEmpty);
      expect(map.featuresIn(BasemapBounds.world, 5, BasemapKind.land).length, 2);
      // Touching edges count as overlap.
      expect(map.featuresIn(const BasemapBounds(5, 5, 6, 6), 5, BasemapKind.land).length, 1);
    });

    test('per-feature min zoom hides small features until zoomed in', () {
      expect(map.featuresIn(BasemapBounds.world, 6, BasemapKind.lake).length, 1);
      expect(map.featuresIn(BasemapBounds.world, 9, BasemapKind.lake).length, 2);
    });
  });

  group('antimeridian', () {
    // Natural Earth splits geometry at ±180, so Chukotka and Alaska's Aleutians
    // arrive as pieces touching the line from both sides.
    final map = Basemap.decode(encodeBasemap([
      _layer(BasemapKind.land, [
        BasemapSourceFeature([
          [178, 64, 180, 64, 180, 68, 178, 68]
        ]),
        BasemapSourceFeature([
          [-180, 64, -175, 64, -175, 68, -180, 68]
        ]),
        BasemapSourceFeature([
          [0, 0, 1, 0, 1, 1]
        ]),
      ]),
    ]));

    test('180° is stored exactly', () {
      final f = map.layers.single.features.first;
      expect(f.east, 180);
      expect(map.layers.single.features[1].west, -180);
    });

    test('viewport crossing the antimeridian (west > east) finds both sides', () {
      final hits = map.featuresIn(const BasemapBounds(170, 60, -170, 70), 8, BasemapKind.land).toList();
      expect(hits.length, 2);
    });

    test('viewport expressed past ±180 is normalised', () {
      expect(map.featuresIn(const BasemapBounds(170, 60, 190, 70), 8, BasemapKind.land).length, 2);
      expect(map.featuresIn(const BasemapBounds(-190, 60, -170, 70), 8, BasemapKind.land).length, 2);
      expect(map.featuresIn(const BasemapBounds(181, 60, 185, 70), 8, BasemapKind.land).length, 1,
          reason: '181..185 is -179..-175');
      expect(map.featuresIn(const BasemapBounds(-400, -90, 400, 90), 8, BasemapKind.land).length, 3);
    });

    test('lonRanges', () {
      expect(BasemapLayer.lonRanges(-10, 10), [-10, 10]);
      expect(BasemapLayer.lonRanges(170, -170), [170, 180, -180, -170]);
      expect(BasemapLayer.lonRanges(170, 190), [170, 180, -180, -170]);
      expect(BasemapLayer.lonRanges(-500, 500), [-180, 180]);
    });
  });

  group('geometry helpers', () {
    test('Douglas–Peucker keeps endpoints and drops near-collinear points', () {
      final s = simplifyLine([0, 0, 1, 0.0001, 2, 0, 3, 1], 0.01);
      expect(s, [0, 0, 2, 0, 3, 1]);
      expect(simplifyLine([0, 0, 1, 0.5, 2, 0], 0.01).length, 6);
    });

    test('Douglas–Peucker on a closed ring never collapses it to a segment', () {
      final square = [0.0, 0.0, 1.0, 0.0, 1.0, 1.0, 0.0, 1.0, 0.0, 0.0];
      final s = simplifyLine(square, 0.01);
      expect(s.length, square.length);
    });

    test('clipRing and grid clipping preserve area', () {
      final sq = [0.0, 0.0, 10.0, 0.0, 10.0, 10.0, 0.0, 10.0];
      expect(ringArea(clipRing(sq, 5, 5, 20, 20)), closeTo(25, 1e-9));
      expect(clipRing(sq, 20, 20, 30, 30), isEmpty);

      final hole = [2.0, 2.0, 8.0, 2.0, 8.0, 8.0, 2.0, 8.0];
      final pieces = clipPolygonToGrid([sq, hole], 5);
      expect(pieces.length, 4);
      var area = 0.0;
      for (final p in pieces) {
        area += ringArea(p.first) - p.skip(1).fold(0.0, (a, h) => a + ringArea(h));
      }
      expect(area, closeTo(100 - 36, 1e-9));
      // Fits in one cell → unchanged.
      expect(clipPolygonToGrid([
        [1.0, 1.0, 2.0, 1.0, 2.0, 2.0]
      ], 5).single.single, [1.0, 1.0, 2.0, 1.0, 2.0, 2.0]);
    });

    test('chunkLine shares joining points', () {
      final line = [for (var i = 0; i < 10; i++) ...[i.toDouble(), 0.0]];
      final chunks = chunkLine(line, 4);
      expect(chunks.map((c) => c.length ~/ 2), [4, 4, 4]);
      expect(chunks[1].first, 3);
      expect(chunks.last.sublist(chunks.last.length - 2), [9, 0]);
    });
  });

  group('bundled assets', () {
    final dir = Directory('assets/basemap');
    final present = File('${dir.path}/manifest.json').existsSync();

    test('manifest lists LOD files covering every zoom, within the 5 MB budget', () {
      final files = parseBasemapManifest(File('${dir.path}/manifest.json').readAsStringSync());
      expect(files, isNotEmpty);
      files.sort((a, b) => a.minZoom.compareTo(b.minZoom));
      expect(files.first.minZoom, 0);
      for (var i = 1; i < files.length; i++) {
        expect(files[i].minZoom, files[i - 1].maxZoom, reason: 'LOD ranges are contiguous');
      }
      expect(files.last.maxZoom, BasemapLayer.unbounded);
      final total = dir.listSync().whereType<File>().fold<int>(0, (n, f) => n + f.lengthSync());
      expect(total, lessThanOrEqualTo(5 * 1024 * 1024));
    }, skip: present ? false : 'assets/basemap not generated');

    test('every file decodes; Europe has land, lakes, borders, rivers at each LOD', () {
      final files = parseBasemapManifest(File('${dir.path}/manifest.json').readAsStringSync());
      final sw = Stopwatch()..start();
      final maps = [for (final f in files) Basemap.decode(File('${dir.path}/${f.file}').readAsBytesSync())];
      sw.stop();
      final all = Basemap.merge(maps);
      // ignore: avoid_print
      print('decoded ${files.length} basemap files (${all.featureCount} features, '
          '${all.pointCount} points) in ${sw.elapsedMilliseconds} ms');

      const europe = BasemapBounds(14, 49, 24, 55); // Poland-ish
      for (final z in [2.0, 5.0, 9.0]) {
        for (final k in [BasemapKind.land, BasemapKind.coastline, BasemapKind.border]) {
          expect(all.featuresIn(europe, z, k), isNotEmpty, reason: '$k at zoom $z');
        }
      }
      expect(all.featuresIn(europe, 9, BasemapKind.lake), isNotEmpty);
      expect(all.featuresIn(europe, 9, BasemapKind.river), isNotEmpty);
      // Big polygons are cut at high zoom, so a city-sized view touches few points.
      final krakow = all.featuresIn(const BasemapBounds(19.8, 50.0, 20.1, 50.1), 10, BasemapKind.land);
      final pts = krakow.fold<int>(0, (n, f) => n + f.pointCount);
      expect(pts, lessThan(20000));
      // Grid index agrees with a brute-force scan for assorted viewports.
      final views = [
        const BasemapBounds(-180, -90, 180, 90),
        const BasemapBounds(170, 50, -160, 72),
        const BasemapBounds(-4.7, 35.9, 3.4, 43.9),
        const BasemapBounds(139.5, 35.5, 139.9, 35.8),
        const BasemapBounds(-60, -89, 60, -60),
      ];
      for (final l in all.layers) {
        for (final v in views) {
          final ranges = BasemapLayer.lonRanges(v.west, v.east);
          final brute = [
            for (final f in l.features)
              if (f.minZoom <= 12 &&
                  f.south <= v.north &&
                  f.north >= v.south &&
                  [for (var i = 0; i < ranges.length; i += 2) f.west <= ranges[i + 1] && f.east >= ranges[i]]
                      .any((x) => x))
                f
          ];
          expect(l.featuresIn(v, 12), brute, reason: '${l.kind} z${l.minZoom} $v');
        }
      }
      // Coordinates are sane everywhere.
      for (final l in all.layers) {
        for (final f in l.features) {
          expect(f.west >= -180 && f.east <= 180 && f.south >= -90 && f.north <= 90, isTrue);
        }
      }
    }, skip: present ? false : 'assets/basemap not generated');
  });
  group('decodeAsync (web: time-sliced)', () {
    void expectSame(Basemap a, Basemap b) {
      expect(a.layers.length, b.layers.length);
      for (var li = 0; li < a.layers.length; li++) {
        final la = a.layers[li], lb = b.layers[li];
        expect((la.kind, la.minZoom, la.maxZoom, la.clipped, la.scale, la.features.length),
            (lb.kind, lb.minZoom, lb.maxZoom, lb.clipped, lb.scale, lb.features.length));
        for (var fi = 0; fi < la.features.length; fi++) {
          final fa = la.features[fi], fb = lb.features[fi];
          expect((fa.west, fa.south, fa.east, fa.north, fa.minZoom), (fb.west, fb.south, fb.east, fb.north, fb.minZoom));
          expect(fa.partStarts, fb.partStarts);
          expect(fa.coords, fb.coords);
        }
      }
    }

    test('equals the sync decode, also when it yields after every feature', () async {
      final bytes = encodeBasemap([
        for (final kind in [BasemapKind.land, BasemapKind.river, BasemapKind.lake])
          _layer(kind, [
            for (var i = 0; i < 40; i++)
              BasemapSourceFeature([
                [i * 1.0, 10.0, i + 0.5, 10.0, i + 0.5, 10.7, i * 1.0, 10.5],
                if (i.isEven) [i + 0.1, 10.1, i + 0.3, 10.1, i + 0.2, 10.3],
              ], minZoom: i / 10),
          ], minZoom: kind.code, maxZoom: kind.code + 5),
        _layer(BasemapKind.border, const []), // empty layer
      ]);
      final sync = Basemap.decode(bytes);
      expectSame(await Basemap.decodeAsync(bytes), sync);
      expectSame(await Basemap.decodeAsync(bytes, sliceMs: 0, checkEvery: 1), sync);
      expect(sync.featureCount, 120);
    });

    test('format errors are thrown as by the sync decode', () async {
      final good = encodeBasemap([
        _layer(BasemapKind.land, [
          BasemapSourceFeature([
            [0.0, 0.0, 1.0, 0.0, 1.0, 1.0]
          ])
        ])
      ]);
      await expectLater(Basemap.decodeAsync(Uint8List.fromList(utf8.encode('nope'))), throwsFormatException);
      await expectLater(
          Basemap.decodeAsync(good.sublist(0, good.length - 2), sliceMs: 0, checkEvery: 1), throwsFormatException);
    });

    final f10 = File('assets/basemap/world_10m.bin');
    test('world_10m.bin: identical to the sync decode, in many slices', () async {
      final bytes = f10.readAsBytesSync();
      final sync = Basemap.decode(bytes);
      var yields = 0;
      final done = Basemap.decodeAsync(bytes, sliceMs: 1, checkEvery: 16);
      var finished = false;
      done.whenComplete(() => finished = true);
      while (!finished) {
        await Future<void>.delayed(Duration.zero);
        yields++;
      }
      expectSame(await done, sync);
      expect(yields, greaterThan(5), reason: 'decoded in several slices');
    }, skip: f10.existsSync() ? false : 'assets/basemap not generated');
  });
}
