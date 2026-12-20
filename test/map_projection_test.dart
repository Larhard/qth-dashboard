import 'dart:ui' show Color, Size;

import 'package:flutter_map/flutter_map.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:latlong2/latlong.dart';
import 'package:qth_dashboard/map/map_projection.dart';
import 'package:qth_dashboard/config/tuning.dart';
import 'package:qth_dashboard/map/map_tiles.dart';
import 'package:qth_dashboard/services/gugik_tiles.dart';

void main() {
  group('unit Web-Mercator matches flutter_map EPSG:3857', () {
    final camera = MapCamera(
      crs: const Epsg3857(),
      center: const LatLng(0, 0),
      zoom: 5.3,
      rotation: 0,
      nonRotatedSize: const Size(400, 800),
    );
    final ww = camera.getWorldWidthAtZoom();
    for (final p in const [
      LatLng(0, 0),
      LatLng(52.2297, 21.0122),
      LatLng(-33.86, 151.21),
      LatLng(64.1, -21.9),
      LatLng(-89, 179.9), // clamped to the Mercator limit
    ]) {
      test('$p', () {
        final o = camera.projectAtZoom(p);
        expect(unitX(p.longitude) * ww, closeTo(o.dx, 1e-6));
        expect(unitY(p.latitude) * ww, closeTo(o.dy, 1e-6));
      });
    }

    test('inverse functions round-trip', () {
      expect(lonOfUnitX(unitX(123.456)), closeTo(123.456, 1e-9));
      expect(latOfUnitY(unitY(-45.678)), closeTo(-45.678, 1e-9));
    });
  });

  group('MapViewport', () {
    test('fromPixels and geographic bounds', () {
      final v = MapViewport.fromPixels(128, 128, 256, 256, 512); // centre quarter
      expect(v.x0, 0.25);
      expect(v.x1, 0.75);
      expect(v.west, closeTo(-90, 1e-9));
      expect(v.east, closeTo(90, 1e-9));
      expect(v.north, greaterThan(0));
      expect(v.south, closeTo(-v.north, 1e-9));
    });

    test('padded grows each side and clamps y to the world', () {
      const v = MapViewport(0.4, 0.1, 0.6, 0.3, 1024);
      final p = v.padded(0.5);
      expect(p.x0, closeTo(0.3, 1e-12));
      expect(p.x1, closeTo(0.7, 1e-12));
      expect(p.y0, closeTo(0, 1e-12));
      expect(p.y1, closeTo(0.4, 1e-12));
      expect(p.contains(v), isTrue);
      expect(v.contains(p), isFalse);
    });

    test('a view taller than the world is served by its clamped padded area (C10)', () {
      // Zoom 1 on a 2200 px tall screen: the world (512 px) is shorter than the view.
      const v = MapViewport(-0.5, -1.6, 1.6, 2.7, 512);
      final p = v.padded(0.25);
      expect(p.y0, 0);
      expect(p.y1, 1);
      expect(p.contains(v), isTrue, reason: 'else the scene is rebuilt every frame');
      const panned = MapViewport(-0.45, -1.55, 1.65, 2.75, 512);
      expect(p.contains(panned), isTrue);
    });

    test('world copies across the antimeridian', () {
      const v = MapViewport(0.9, 0.4, 1.1, 0.6, 4096); // straddles 180°
      expect(v.copiesFor(0.05, 0.05), (1, 1)); // a point just east of 180° → next copy
      expect(v.copiesFor(0.95, 0.95), (0, 0));
      expect(v.copiesFor(0.5, 0.5).$1 > v.copiesFor(0.5, 0.5).$2, isTrue, reason: 'not visible');
      const low = MapViewport(-0.6, 0, 1.6, 1, 256); // zoomed out: 2.2 world widths
      final (k0, k1) = low.copiesFor(0.5, 0.5);
      expect(k1 - k0 + 1, 3); // x = -0.5, 0.5, 1.5
    });

    test('wrapDeltaX takes the short way round', () {
      expect(wrapDeltaX(0.99, 0.01), closeTo(0.02, 1e-12));
      expect(wrapDeltaX(0.01, 0.99), closeTo(-0.02, 1e-12));
      expect(wrapDeltaX(1.25, 0.25), closeTo(0, 1e-12));
    });

    test('pixelsPerMetre: one equatorial circumference spans the world', () {
      expect(pixelsPerMetre(0, 256) * kEarthCircumferenceM, closeTo(256, 1e-9));
      expect(pixelsPerMetre(60, 256), closeTo(2 * pixelsPerMetre(0, 256), 1e-9));
    });
  });

  group('night tile filter', () {
    test('every colour maps to pure red (g = b = 0), alpha kept', () {
      final m = nightTileMatrix();
      for (var r = 0; r <= 255; r += 51) {
        for (var g = 0; g <= 255; g += 51) {
          for (var b = 0; b <= 255; b += 51) {
            final out = applyColorMatrix(m, Color.fromARGB(200, r, g, b)).toARGB32();
            expect((out >> 8) & 0xFF, 0, reason: 'green leak for ($r,$g,$b)');
            expect(out & 0xFF, 0, reason: 'blue leak for ($r,$g,$b)');
            expect((out >> 24) & 0xFF, 200);
          }
        }
      }
    });

    test('inverted luminance: white paper is dark, black ink is bright', () {
      final m = nightTileMatrix(0.6);
      int red(Color c) => (applyColorMatrix(m, c).toARGB32() >> 16) & 0xFF;
      expect(red(const Color.fromARGB(255, 255, 255, 255)), 0);
      expect(red(const Color.fromARGB(255, 0, 0, 0)), 153); // 0.6 · 255
      expect(red(const Color.fromARGB(255, 128, 128, 128)), lessThan(153));
    });

    test('aerial photos: pure red, NOT inverted, low gain', () {
      final m = nightPhotoMatrix();
      for (var r = 0; r <= 255; r += 51) {
        for (var g = 0; g <= 255; g += 51) {
          for (var b = 0; b <= 255; b += 51) {
            final out = applyColorMatrix(m, Color.fromARGB(200, r, g, b)).toARGB32();
            expect((out >> 8) & 0xFF, 0, reason: 'green leak for ($r,$g,$b)');
            expect(out & 0xFF, 0, reason: 'blue leak for ($r,$g,$b)');
            expect((out >> 24) & 0xFF, 200);
          }
        }
      }
      int red(Color c) => (applyColorMatrix(m, c).toARGB32() >> 16) & 0xFF;
      expect(red(const Color.fromARGB(255, 0, 0, 0)), 0, reason: 'dark ground stays dark');
      expect(red(const Color.fromARGB(255, 255, 255, 255)), (255 * MapTuning.nightPhotoBrightness).round());
      expect(red(const Color.fromARGB(255, 128, 128, 128)), lessThan(red(const Color(0xFFFFFFFF))));
      expect(MapTuning.nightPhotoBrightness, lessThan(MapTuning.nightTileBrightness));
    });

    test('MapTiles: photo flag and bounds; GUGiK online layer is a bounded photo layer', () {
      expect(const NoTiles().photo, isFalse);
      expect(OnlineTiles.osm.photo, isFalse);
      expect(OnlineTiles.osm.bounds, isNull);
      expect(GugikOrtho.tiles.photo, isTrue);
      expect(GugikOrtho.tiles.bounds, same(GugikOrtho.coverage));
      expect(GugikOrtho.isOrthoAttribution(GugikOrtho.attribution), isTrue);
      expect(GugikOrtho.isOrthoAttribution('© OpenStreetMap contributors'), isFalse);
      // Same server → same provider even if the attribution text changes.
      const a = OnlineTiles(urlTemplate: 'https://x/{z}/{x}/{y}.png', attribution: 'a');
      const b = OnlineTiles(urlTemplate: 'https://x/{z}/{x}/{y}.png', attribution: 'b', photo: true);
      expect(a.sameSource(b), isTrue);
      expect(a == b, isFalse);
      expect(a.sameSource(OnlineTiles.osm), isFalse);
    });
  });
}
