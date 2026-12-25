import 'dart:math';

/// Converts WGS84 lat/lon to an MGRS string with 1 m precision.
/// Format: "32U NB 12345 67890". The digits are truncated (the MGRS rule:
/// the reference names the 1 m square the point lies in).
/// Returns 'POLAR' for latitudes outside the standard UTM range (±80° / +84°).
String mgrs(double lat, double lon) {
  if (lat > 84.0 || lat < -80.0) return 'POLAR';
  final (:zone, :band) = utmZoneFor(lat, lon);
  final (:easting, :northing) = utmFromLatLon(lat, lon, zone);

  // ── MGRS letter coding ────────────────────────────────────────────────────
  final col = _colLetter(zone, easting);
  final row = _rowLetter(zone, northing);

  final eg = (easting % 100000.0).floor().clamp(0, 99999).toString().padLeft(5, '0');
  final ng = (northing % 100000.0).floor().clamp(0, 99999).toString().padLeft(5, '0');

  return '${zone.toString().padLeft(2, '0')}$band $col$row $eg $ng';
}

/// The UTM zone and MGRS latitude band of a point (Norway / Svalbard
/// exceptions included).
({int zone, String band}) utmZoneFor(double lat, double lon) {
  var zoneNum = ((lon + 180.0) / 6.0).floor() + 1;
  if (lon >= 180.0) zoneNum = 60;
  if (zoneNum < 1) zoneNum = 1;

  // Special zones: Norway (V/32) and Svalbard (X zones).
  final band = _latBand(lat);
  if (band == 'V' && zoneNum == 31 && lon >= 3.0) zoneNum = 32;
  // Svalbard: band X between 0° and 42° E only (a pre-2026-12 version put
  // all of band X west of 9° E, Greenland and Canada too, in zone 31).
  if (band == 'X' && lon >= 0.0 && lon < 42.0) {
    if (lon < 9.0) {
      zoneNum = 31;
    } else if (lon < 21.0) {
      zoneNum = 33;
    } else if (lon < 33.0) {
      zoneNum = 35;
    } else if (lon < 42.0) {
      zoneNum = 37;
    }
  }
  return (zone: zoneNum, band: band);
}

// ── Transverse Mercator (WGS84) ─────────────────────────────────────────────
const _a = 6378137.0;
const _f = 1.0 / 298.257223563;
const _e2 = 2 * _f - _f * _f;
const _ep2 = _e2 / (1.0 - _e2);
const _k0 = 0.9996;

double _centralMeridian(int zone) => ((zone - 1) * 6.0 - 180.0 + 3.0) * pi / 180.0;

/// UTM easting / northing of a point in [zone] (northing with the 10 000 km
/// false northing south of the equator).
({double easting, double northing}) utmFromLatLon(double lat, double lon, int zone) {
  final phi = lat * pi / 180.0;
  final lam = lon * pi / 180.0;

  final sp = sin(phi);
  final cp = cos(phi);
  final tp = tan(phi);

  final N = _a / sqrt(1.0 - _e2 * sp * sp);
  final T = tp * tp;
  final C = _ep2 * cp * cp;
  final A = cp * (lam - _centralMeridian(zone));

  final M = _a * (
      (1.0 - _e2 / 4.0 - 3.0 * _e2 * _e2 / 64.0 - 5.0 * _e2 * _e2 * _e2 / 256.0) * phi
    - (3.0 * _e2 / 8.0 + 3.0 * _e2 * _e2 / 32.0 + 45.0 * _e2 * _e2 * _e2 / 1024.0) * sin(2.0 * phi)
    + (15.0 * _e2 * _e2 / 256.0 + 45.0 * _e2 * _e2 * _e2 / 1024.0) * sin(4.0 * phi)
    - (35.0 * _e2 * _e2 * _e2 / 3072.0) * sin(6.0 * phi));

  final easting = _k0 * N * (A + (1.0 - T + C) * A * A * A / 6.0
      + (5.0 - 18.0 * T + T * T + 72.0 * C - 58.0 * _ep2) * A * A * A * A * A / 120.0)
      + 500000.0;

  var northing = _k0 * (M + N * tp * (A * A / 2.0
      + (5.0 - T + 9.0 * C + 4.0 * C * C) * A * A * A * A / 24.0
      + (61.0 - 58.0 * T + T * T + 600.0 * C - 330.0 * _ep2) * A * A * A * A * A * A / 720.0));
  if (lat < 0.0) northing += 10000000.0;
  return (easting: easting, northing: northing);
}

/// The point at UTM [easting] / [northing] in [zone] ([northern]: the
/// northing has no false northing). Inverse of [utmFromLatLon] (Snyder's
/// series; ~1 mm within a zone).
({double lat, double lon}) latLonFromUtm(int zone, bool northern, double easting, double northing) {
  final x = easting - 500000.0;
  final y = northern ? northing : northing - 10000000.0;
  final m = y / _k0;
  final mu = m / (_a * (1 - _e2 / 4 - 3 * _e2 * _e2 / 64 - 5 * _e2 * _e2 * _e2 / 256));
  final e1 = (1 - sqrt(1 - _e2)) / (1 + sqrt(1 - _e2));
  final phi1 = mu
      + (3 * e1 / 2 - 27 * e1 * e1 * e1 / 32) * sin(2 * mu)
      + (21 * e1 * e1 / 16 - 55 * e1 * e1 * e1 * e1 / 32) * sin(4 * mu)
      + (151 * e1 * e1 * e1 / 96) * sin(6 * mu)
      + (1097 * e1 * e1 * e1 * e1 / 512) * sin(8 * mu);
  final s1 = sin(phi1), c1 = cos(phi1), t1 = tan(phi1);
  final n1 = _a / sqrt(1 - _e2 * s1 * s1);
  final tt = t1 * t1;
  final cc = _ep2 * c1 * c1;
  final r1 = _a * (1 - _e2) / pow(1 - _e2 * s1 * s1, 1.5);
  final d = x / (n1 * _k0);
  final lat = phi1 - (n1 * t1 / r1) * (d * d / 2
      - (5 + 3 * tt + 10 * cc - 4 * cc * cc - 9 * _ep2) * d * d * d * d / 24
      + (61 + 90 * tt + 298 * cc + 45 * tt * tt - 252 * _ep2 - 3 * cc * cc) * d * d * d * d * d * d / 720);
  final lon = _centralMeridian(zone) + (d
      - (1 + 2 * tt + cc) * d * d * d / 6
      + (5 - 2 * cc + 28 * tt - 3 * cc * cc + 8 * _ep2 + 24 * tt * tt) * d * d * d * d * d / 120) / c1;
  return (lat: lat * 180 / pi, lon: lon * 180 / pi);
}

String _latBand(double lat) {
  const bands = 'CDEFGHJKLMNPQRSTUVWX';
  return bands[((lat + 80.0) / 8.0).floor().clamp(0, 19)];
}

// Column letters cycle every 3 zones: ABCDEFGH / JKLMNPQR / STUVWXYZ.
String _colLetter(int zone, double easting) {
  const sets = ['ABCDEFGH', 'JKLMNPQR', 'STUVWXYZ'];
  return sets[(zone - 1) % 3][((easting / 100000.0).floor() - 1).clamp(0, 7)];
}

// Row letters cycle through 20 letters (no I/O). Even zones are offset by 5.
// The southern false northing (10 000 km) is a multiple of the 2000 km cycle.
String _rowLetter(int zone, double northing) {
  const rows = 'ABCDEFGHJKLMNPQRSTUV';
  final offset = zone.isEven ? 5 : 0;
  final idx = ((northing / 100000.0).floor() + offset) % 20;
  return rows[idx < 0 ? idx + 20 : idx];
}
