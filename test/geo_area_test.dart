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

  group('MGRS against independent values', () {
    test('UTM zones: Norway, Svalbard only 0–42° E (not Greenland), antimeridian', () {
      expect(utmZoneFor(75, -40), (zone: 24, band: 'X'), reason: 'Greenland (was zone 31)');
      expect(utmZoneFor(76.53, -68.7).zone, 19, reason: 'Thule');
      expect(utmZoneFor(72.5, -0.5).zone, 30);
      expect(utmZoneFor(72.5, 8.99).zone, 31);
      expect(utmZoneFor(72.5, 9.0).zone, 33);
      expect(utmZoneFor(72.5, 20.99).zone, 33);
      expect(utmZoneFor(72.5, 21.0).zone, 35);
      expect(utmZoneFor(72.5, 33.0).zone, 37);
      expect(utmZoneFor(72.5, 41.99).zone, 37);
      expect(utmZoneFor(72.5, 42.0).zone, 38);
      expect(utmZoneFor(60.39, 5.32).zone, 32, reason: 'Bergen (32V)');
      expect(utmZoneFor(60, 2.99).zone, 31);
      expect(utmZoneFor(55.9, 5).zone, 31, reason: 'band U: no Norway exception');
      expect(utmZoneFor(0, 180).zone, 60);
      expect(utmZoneFor(0, -180).zone, 1);
      expect(mgrs(78.22, 15.65), startsWith('33X'));
    });

    test('grid lettering from the MGRS rules (worked by hand, not from this code)', () {
      // On the equator at a central meridian: easting 500 000 (column 5 of
      // the zone's set), northing 0 (row A; even zones start at F).
      expect(mgrs(0, 3), '31N EA 00000 00000'); // set 1 ABCDEFGH → E
      expect(mgrs(0, 9), '32N NF 00000 00000'); // set 2 JKLMNPQR → N; row offset 5 → F
      expect(mgrs(0, 15), '33N WA 00000 00000'); // set 3 STUVWXYZ → W
      // Just south of the equator: false northing 10 000 000 − ε → row V, band M.
      expect(mgrs(-0.000001, 3), '31M EV 00000 99999');
    });

    test('UTM series agree with an independent Krüger (6th-order) projection to < 1 mm', () {
      final rnd = math.Random(5);
      for (var i = 0; i < 300; i++) {
        final zone = 1 + rnd.nextInt(60);
        final lat = -79 + rnd.nextDouble() * 162;
        final lon = (zone - 1) * 6.0 - 180 + rnd.nextDouble() * 6;
        final a = utmFromLatLon(lat, lon, zone);
        final b = _kruger(lat, lon, zone);
        expect(a.easting, closeTo(b.easting, 0.001), reason: '($lat, $lon) z$zone');
        expect(a.northing, closeTo(b.northing, 0.001), reason: '($lat, $lon) z$zone');
        final back = latLonFromUtm(zone, lat >= 0, a.easting, a.northing);
        expect(back.lat, closeTo(lat, 1e-8));
        expect(back.lon, closeTo(lon, 1e-8));
      }
    });

    test('digits are truncated: the square the point is in, no carry into the next one', () {
      var p = latLonFromUtm(34, true, 400000.9, 5500000.9);
      expect(mgrs(p.lat, p.lon), endsWith('00000 00000'));
      p = latLonFromUtm(34, true, 499999.7, 5599999.7);
      final m = mgrs(p.lat, p.lon);
      expect(m, endsWith('99999 99999'));
      expect(m.substring(0, 6), mgrs(latLonFromUtm(34, true, 450000, 5550000).lat,
          latLonFromUtm(34, true, 450000, 5550000).lon).substring(0, 6), reason: 'same 100 km square');
      p = latLonFromUtm(56, false, 334000.6, 6252000.6);
      expect(mgrs(p.lat, p.lon), endsWith('34000 52000'));
    });

    test('antimeridian and poles: no crash, sensible values', () {
      for (final q in ['0, 180', '90, 0', '-90, 0', '0, -180']) {
        final a = coordinateArea(q)!;
        expect(maidenhead10(a.lat, a.lon), matches(RegExp(r'^[A-R]{2}\d\d[a-x]{2}\d\d[a-x]{2}$')), reason: q);
      }
      expect(maidenhead(0, 180).substring(0, 2), 'AJ', reason: '180° E is 180° W');
      expect(maidenhead(90, 0).substring(0, 2), 'JR', reason: 'the pole: the last field');
      for (final ref in [mgrs(0.5, 179.99).substring(0, 6), mgrs(0.5, -179.99).substring(0, 6)]) {
        final a = mgrsArea(ref)!;
        expect(a.lon, inInclusiveRange(-180, 180), reason: ref);
        expect(maidenhead10(a.lat, a.lon), hasLength(10));
      }
    });

    test('southern band edges near zone edges (100 km references) parse', () {
      for (final (lat, lon) in [(-63.9999, -180.0), (-63.9999, -174.01), (-71.9999, 3.0), (-7.9999, 2.99)]) {
        final ref = mgrs(lat, lon).substring(0, 6);
        final a = mgrsArea(ref);
        expect(a, isNotNull, reason: '$ref ($lat, $lon)');
        expect(_contains(a!, lat, lon, tol: 1e-6), isTrue, reason: ref);
      }
    });
  });

  test('area or pin: the 15 m edge', () {
    expect(coordinateArea('49.5000, 20.1000')!.isPointLike(), isTrue, reason: '~11 × 7 m');
    expect(coordinateArea('49.500, 20.100')!.isPointLike(), isFalse, reason: '~111 m');
    expect(mgrsArea('34U DA 1234 5678')!.isPointLike(), isTrue, reason: '10 m');
    expect(mgrsArea('34U DA 123 567')!.isPointLike(), isFalse, reason: '100 m');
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

/// Transverse Mercator by Krüger's series (Karney 2011, n-expansion to 6th
/// order) — an independent check of mgrs_utils' Snyder series.
({double easting, double northing}) _kruger(double lat, double lon, int zone) {
  const a = 6378137.0, f = 1 / 298.257223563, k0 = 0.9996;
  const n = f / (2 - f);
  final n2 = n * n, n3 = n2 * n, n4 = n3 * n, n5 = n4 * n, n6 = n5 * n;
  final aa = a / (1 + n) * (1 + n2 / 4 + n4 / 64 + n6 / 256);
  final alpha = [
    0.0,
    n / 2 - 2 * n2 / 3 + 5 * n3 / 16 + 41 * n4 / 180 - 127 * n5 / 288 + 7891 * n6 / 37800,
    13 * n2 / 48 - 3 * n3 / 5 + 557 * n4 / 1440 + 281 * n5 / 630 - 1983433 * n6 / 1935360,
    61 * n3 / 240 - 103 * n4 / 140 + 15061 * n5 / 26880 + 167603 * n6 / 181440,
    49561 * n4 / 161280 - 179 * n5 / 168 + 6601661 * n6 / 7257600,
    34729 * n5 / 80640 - 3418889 * n6 / 1995840,
    212378941 * n6 / 319334400,
  ];
  final e = math.sqrt(f * (2 - f));
  final phi = lat * math.pi / 180;
  final lam = (lon - ((zone - 1) * 6 - 180 + 3)) * math.pi / 180;
  double atanh(double x) => 0.5 * math.log((1 + x) / (1 - x));
  double asinh(double x) => math.log(x + math.sqrt(x * x + 1));
  final t = _sinh(asinh(math.tan(phi)) - e * atanh(e * math.sin(phi)));
  final xi = math.atan2(t, math.cos(lam));
  final eta = atanh(math.sin(lam) / math.sqrt(1 + t * t));
  var x = eta, y = xi;
  for (var j = 1; j <= 6; j++) {
    y += alpha[j] * math.sin(2 * j * xi) * _cosh(2 * j * eta);
    x += alpha[j] * math.cos(2 * j * xi) * _sinh(2 * j * eta);
  }
  final northing = k0 * aa * y + (lat < 0 ? 10000000 : 0);
  return (easting: 500000 + k0 * aa * x, northing: northing);
}

double _sinh(double x) => (math.exp(x) - math.exp(-x)) / 2;
double _cosh(double x) => (math.exp(x) + math.exp(-x)) / 2;
