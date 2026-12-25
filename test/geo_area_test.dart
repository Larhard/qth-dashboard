// What a written position covers (map search): Maidenhead / MGRS cells and
// coordinates rounded to their last written digit.
import 'dart:math' as math;

import 'package:flutter_test/flutter_test.dart';
import 'package:qth_dashboard/utils/coordinate_utils.dart';
import 'package:qth_dashboard/utils/geo_area.dart';
import 'package:qth_dashboard/utils/mgrs_utils.dart';

const _eps = 1e-9;

bool _contains(GeoArea a, double lat, double lon, {double tol = 0}) =>
    lat >= a.south - tol && lat <= a.north + tol && lon >= a.west - tol && lon <= a.east + tol;

void main() {
  group('Maidenhead', () {
    test('each length is its cell: field, square, subsquare, extended, 10 characters', () {
      final f = locatorArea('JO')!;
      expect([f.west, f.south, f.east, f.north], [0, 50, 20, 60]);
      final sq = locatorArea('JO90')!;
      expect([sq.west, sq.south, sq.east, sq.north], [18, 50, 20, 51]);
      expect(sq.precision, '2° × 1°');
      final sub = locatorArea('jo90XB')!;
      expect(sub.label, 'JO90xb');
      expect(sub.west, closeTo(18 + 23 * 5 / 60, _eps));
      expect(sub.south, closeTo(50 + 1 * 2.5 / 60, _eps));
      expect(sub.east - sub.west, closeTo(5 / 60, _eps));
      expect(sub.precision, '5′ × 2.5′');
      final ext = locatorArea('JO90xb29')!;
      expect(ext.precision, '30″ × 15″');
      final ten = locatorArea('JO90xb29AB')!;
      expect(ten.label, 'JO90xb29ab');
      expect(ten.east - ten.west, closeTo(30 / 3600 / 24, 1e-12));
      expect(ten.precision, '1.25″ × 0.625″');
      expect(_contains(ext, ten.lat, ten.lon), isTrue);
    });

    test('maidenhead10 of a point: its cell holds the point (round trip)', () {
      final rnd = math.Random(7);
      for (var i = 0; i < 500; i++) {
        final lat = -89.9 + rnd.nextDouble() * 179.8, lon = -179.9 + rnd.nextDouble() * 359.8;
        final code = maidenhead10(lat, lon);
        expect(code.substring(0, 8), maidenhead(lat, lon));
        final a = locatorArea(code)!;
        expect(_contains(a, lat, lon, tol: 1e-9), isTrue, reason: '$code ($lat, $lon)');
      }
    });

    test('not locators: lower-case 2 letters, odd lengths, letters out of range', () {
      for (final s in ['jo', 'JO9', 'JO90x', 'SA00', 'JO90yz', 'JO90xb2', 'Turbacz', '']) {
        expect(locatorArea(s), isNull, reason: s);
      }
    });
  });

  group('coordinates: the precision the notation suggests', () {
    // The user's examples: 50° N vs 50° 12′ N vs 50° 12.140′ N vs 50.00 N vs
    // 50.0000 N — each is ± half its last written digit.
    final cases = <(String, double, double, String)>[
      ('50 N, 20 E', 50, 0.5, '±0.5°'),
      ("50° N 20° E", 50, 0.5, '±0.5°'),
      ("50' N 20' E", 50, 0.5, '±0.5°'), // a symbol only separates the parts
      ('50 12 N 20 00 E', 50.2, 0.5 / 60, '±0.5′'),
      ("50° 12' N 20° 00' E", 50.2, 0.5 / 60, '±0.5′'),
      ("50' 12\" N 20' 00\" E", 50.2, 0.5 / 60, '±0.5′'),
      ("50° 12.140' N 20° 00.000' E", 50 + 12.14 / 60, 0.0005 / 60, '±0.0005′'),
      ("50' 12.140\" N 20' 00.000\" E", 50 + 12.14 / 60, 0.0005 / 60, '±0.0005′'),
      ('50 12 30 N 20 00 00 E', 50 + 12 / 60 + 30 / 3600, 0.5 / 3600, '±0.5″'),
      ('50°12′30.5″N 20°00′00.0″E', 50 + 12 / 60 + 30.5 / 3600, 0.05 / 3600, '±0.05″'),
      ('50.00 N 20.00 E', 50, 0.005, '±0.005°'),
      ('50.0000 N, 20.0000 E', 50, 0.00005, '±0.00005°'),
      ('50.0000, 20.0000', 50, 0.00005, '±0.00005°'),
      ('N50 12.140 E020 00.000', 50 + 12.14 / 60, 0.0005 / 60, '±0.0005′'),
    ];
    for (final (text, lat, halfLat, precision) in cases) {
      test(text, () {
        final a = coordinateArea(text)!;
        expect(a.lat, closeTo(lat, 1e-9));
        expect(a.lon, closeTo(20, 1e-9));
        expect(a.north - a.lat, closeTo(halfLat, 1e-12));
        expect(a.lat - a.south, closeTo(halfLat, 1e-12));
        expect(a.precision, precision);
        expect(a.notation, AreaNotation.coordinates);
      });
    }

    test('each axis keeps its own precision; lon first, southern / western', () {
      final a = coordinateArea('50.1 N 19 56.4 E')!;
      expect(a.north - a.south, closeTo(0.1, 1e-12));
      expect(a.east - a.west, closeTo(0.1 / 60, 1e-12));
      expect(a.precision, '±0.05° / ±0.05′');
      final b = coordinateArea('E019 56.4 N50 03.6')!;
      expect(b.lat, closeTo(50.06, 1e-9));
      expect(b.lon, closeTo(19.94, 1e-9));
      expect(b.north - b.south, closeTo(0.1 / 60, 1e-12));
      final c = coordinateArea('-33.86, -70.65')!;
      expect(c.lat, closeTo(-33.86, 1e-9));
      expect(c.lon, closeTo(-70.65, 1e-9));
      expect(c.north - c.south, closeTo(0.01, 1e-12));
    });

    test('clipped at the poles; not coordinates', () {
      final p = coordinateArea('90 N 0 E')!;
      expect(p.north, 90);
      for (final s in ['JO90', 'Turbacz', '91 N 20 E', '50 N', '1 2 3 4', '']) {
        expect(coordinateArea(s), isNull, reason: s);
      }
    });
  });

  group('MGRS', () {
    test('a point\'s 1 m reference holds the point (round trip, both hemispheres, every zone)', () {
      final rnd = math.Random(11);
      for (var i = 0; i < 2000; i++) {
        final lat = -79.9 + rnd.nextDouble() * 163.8, lon = -179.9 + rnd.nextDouble() * 359.8;
        final ref = mgrs(lat, lon);
        final a = mgrsArea(ref);
        expect(a, isNotNull, reason: ref);
        expect(a!.label, ref);
        // The 1 m square, slightly turned: within its corners' box (+1 cm).
        expect(_contains(a, lat, lon, tol: 1e-7), isTrue, reason: '$ref ($lat, $lon)');
        expect(a.widthM, lessThan(1.6));
        expect(a.heightM, lessThan(1.6));
        expect(a.precision, '1 m square');
      }
    });

    test('fewer digits: the larger square they name (truncated)', () {
      const lat = 50.06, lon = 19.94; // Kraków
      final full = mgrs(lat, lon); // "34U DA xxxxx yyyyy"
      final parts = full.split(' ');
      for (var d = 0; d <= 5; d++) {
        final text = d == 0 ? '${parts[0]} ${parts[1]}' : '${parts[0]} ${parts[1]} ${parts[2].substring(0, d)} ${parts[3].substring(0, d)}';
        final a = mgrsArea(text)!;
        final cell = math.pow(10, 5 - d).toDouble();
        expect(_contains(a, lat, lon, tol: 1e-7), isTrue, reason: text);
        expect(a.heightM, closeTo(cell, cell * 0.02 + 0.5), reason: text);
      }
      expect(mgrsArea(full.replaceAll(' ', '')), isNotNull, reason: 'no spaces');
      expect(mgrsArea(full.toLowerCase()), isNotNull, reason: 'lower case');
      expect(mgrsArea('34U DA 1 2')!.precision, '10 km square');
      expect(mgrsArea('34U DA')!.precision, '100 km square');
    });

    test('southern hemisphere and the Norway exception', () {
      for (final (lat, lon) in [(-33.86, 151.21), (-54.8, -68.3), (60.39, 5.32), (78.22, 15.65)]) {
        final a = mgrsArea(mgrs(lat, lon))!;
        expect(_contains(a, lat, lon, tol: 1e-7), isTrue, reason: '($lat, $lon) ${mgrs(lat, lon)}');
      }
    });

    test('not MGRS', () {
      for (final s in ['34U DA 123 45', '34I DA 1 2', '61U DA', '34U DI', 'JO90', 'Turbacz', '34U DA 123456 123456']) {
        expect(mgrsArea(s), isNull, reason: s);
      }
    });
  });

  test('parseGeoArea: locator, MGRS or coordinates', () {
    expect(parseGeoArea('JO90')!.notation, AreaNotation.locator);
    expect(parseGeoArea('34U DA 12345 67890')!.notation, AreaNotation.mgrs);
    expect(parseGeoArea('50.06, 19.94')!.notation, AreaNotation.coordinates);
    expect(parseGeoArea('Turbacz'), isNull);
  });

  test('size text', () {
    expect(locatorArea('JO90')!.sizeText, matches(RegExp(r'^≈ 14\d × 111 km$')));
    expect(locatorArea('JO90xb')!.sizeText, matches(RegExp(r'^≈ 6\.0 × 4\.6 km$')));
    expect(mgrsArea(mgrs(50.06, 19.94))!.sizeText, '≈ 1 × 1 m');
  });
}
