/// What a written position covers: a Maidenhead (IARU) locator, an MGRS
/// reference or geographic coordinates, parsed to the area its notation
/// stands for — the precision the text suggests. Pure Dart (web-safe).
///
/// * Maidenhead (2–10 characters) and MGRS (0–10 digits) name a cell: the
///   area is that cell ("JO90" is 2° × 1°, "JO90xb" 5′ × 2.5′; "34U DA 1 2"
///   is a 10 km square, "34U DA 12345 67890" a 1 m one).
/// * Coordinates name a value rounded to their last written digit, so the
///   area is ± half of that digit around it, per axis: "50 N" ±0.5°,
///   "50.00 N" ±0.005°, "50 12 N" (50° 12′) ±0.5′, "50 12.140 N" ±0.0005′,
///   "50 12 30 N" ±0.5″. Degree / minute / second symbols are optional and
///   only separate the parts.
library;

import 'dart:math' as math;

import 'coordinate_utils.dart' show maidenhead, parseCoordValue;
import 'mgrs_utils.dart' show latLonFromUtm, utmFromLatLon, utmZoneFor;

enum AreaNotation { coordinates, locator, mgrs }

typedef LatLonPoint = ({double lat, double lon});

class GeoArea {
  final AreaNotation notation;

  /// The input as written, normalised ("JO90xb", "34U DA 12345 67890").
  final String label;

  /// The point the notation names (a cell's centre, or the written value).
  final double lat, lon;

  /// The area's outline (4 corners, counter-clockwise from south-west). For
  /// MGRS a grid square, which is slightly turned against north.
  final List<LatLonPoint> corners;

  /// The precision in the notation's own units ("2° × 1°", "±0.5′ / ±0.5′",
  /// "10 km square").
  final String precision;

  const GeoArea({
    required this.notation,
    required this.label,
    required this.lat,
    required this.lon,
    required this.corners,
    required this.precision,
  });

  double get south => corners.map((c) => c.lat).reduce(math.min);
  double get north => corners.map((c) => c.lat).reduce(math.max);
  double get west => corners.map((c) => c.lon).reduce(math.min);
  double get east => corners.map((c) => c.lon).reduce(math.max);

  /// Size on the ground, metres (east–west at the centre, north–south).
  double get widthM => (east - west) * _mPerDegLat * math.cos(lat * math.pi / 180);
  double get heightM => (north - south) * _mPerDegLat;

  /// "≈ 4.6 × 4.6 km", "≈ 31 × 31 m", "≈ 0.3 × 0.3 m".
  String get sizeText {
    final w = widthM, h = heightM;
    String km(double x) => x >= 10000 ? '${(x / 1000).round()}' : (x / 1000).toStringAsFixed(x >= 1000 ? 1 : 2);
    String m(double x) => x >= 1 ? '${x.round()}' : x.toStringAsFixed(1);
    return math.max(w, h) >= 1000 ? '≈ ${km(w)} × ${km(h)} km' : '≈ ${m(w)} × ${m(h)} m';
  }

  /// True when the area is small enough to be a point on the map (≤ [m]
  /// metres both ways).
  bool isPointLike([double m = 15]) => widthM <= m && heightM <= m;

  @override
  String toString() => 'GeoArea($notation $label, $lat, $lon, $precision)';
}

const double _mPerDegLat = 111320;

/// The area of [input] as a locator, MGRS reference or coordinates; null if
/// it is none of them.
GeoArea? parseGeoArea(String input) => locatorArea(input) ?? mgrsArea(input) ?? coordinateArea(input);

// ── Maidenhead ──────────────────────────────────────────────────────────────

final _locatorRe = RegExp(r'^[A-Ra-r]{2}([0-9]{2}([A-Xa-x]{2}([0-9]{2}([A-Xa-x]{2})?)?)?)?$');

/// A 2/4/6/8/10-character Maidenhead locator ("JO", "JO90", "JO90xb",
/// "JO90xb29", "JO90xb29ab"), or null. A two-letter field only matches in
/// upper case (so a name search for "ab" is not a field).
GeoArea? locatorArea(String input) {
  final s = input.trim().replaceAll(' ', '');
  if (!_locatorRe.hasMatch(s)) return null;
  if (s.length == 2 && s != s.toUpperCase()) return null;
  final u = s.toUpperCase();
  var lon = (u.codeUnitAt(0) - 65) * 20.0 - 180;
  var lat = (u.codeUnitAt(1) - 65) * 10.0 - 90;
  var w = 20.0, h = 10.0;
  for (var i = 2; i < u.length; i += 2) {
    final digits = i % 4 == 2; // pairs 2 and 4 are digits, 3 and 5 letters
    final n = digits ? 10 : 24;
    w /= n;
    h /= n;
    lon += (u.codeUnitAt(i) - (digits ? 48 : 65)) * w;
    lat += (u.codeUnitAt(i + 1) - (digits ? 48 : 65)) * h;
  }
  return GeoArea(
    notation: AreaNotation.locator,
    label: normaliseLocator(u),
    lat: lat + h / 2,
    lon: lon + w / 2,
    corners: _rect(lat, lon, lat + h, lon + w),
    precision: '${_angle(w)} × ${_angle(h)}',
  );
}

/// "JO90XB29AB" → "JO90xb29ab" (the usual writing).
String normaliseLocator(String u) {
  final b = StringBuffer();
  for (var i = 0; i < u.length; i++) {
    final pair = i ~/ 2;
    b.write(pair == 2 || pair == 4 ? u[i].toLowerCase() : u[i].toUpperCase());
  }
  return b.toString();
}

/// The 10-character locator of a point ("JO90xb29ab"), ~25 × 18 m.
String maidenhead10(double lat, double lon) {
  lon = wrapLon(lon);
  final m8 = maidenhead(lat, lon); // wraps / clamps the same way
  final a = locatorArea(m8);
  if (a == null) return m8; // cannot happen for a finite point
  final w = (a.east - a.west) / 24, h = (a.north - a.south) / 24;
  final i = ((lon - a.west) / w).floor().clamp(0, 23);
  final j = ((lat - a.south) / h).floor().clamp(0, 23);
  return '$m8${String.fromCharCode(97 + i)}${String.fromCharCode(97 + j)}';
}

/// [lon] in [−180, 180).
double wrapLon(double lon) => ((lon + 180) % 360 + 360) % 360 - 180;

// ── MGRS ────────────────────────────────────────────────────────────────────

final _mgrsRe = RegExp(r'^(\d{1,2})([C-HJ-NP-X])\s*([A-HJ-NP-Z])([A-HJ-NP-V])\s*(\d*)\s*(\d*)$', caseSensitive: false);

/// An MGRS reference ("34U DA 12345 67890", "34UDA1234567890", "34U DA 1 2",
/// "34U DA"), or null. Its digits are truncated, so the area is the square
/// they name (100 km for none, 1 m for 5 + 5).
GeoArea? mgrsArea(String input) {
  final m = _mgrsRe.firstMatch(input.trim());
  if (m == null) return null;
  final zone = int.parse(m[1]!);
  if (zone < 1 || zone > 60) return null;
  final band = m[2]!.toUpperCase();
  final col = m[3]!.toUpperCase(), row = m[4]!.toUpperCase();
  var e = m[5]!, n = m[6]!;
  if (n.isEmpty && e.length.isEven) {
    // Digits without a space: the first half easting, the second northing.
    n = e.substring(e.length ~/ 2);
    e = e.substring(0, e.length ~/ 2);
  }
  if (e.length != n.length || e.length > 5) return null;
  final digits = e.length;
  final cell = math.pow(10, 5 - digits).toDouble(); // metres
  const cols = ['ABCDEFGH', 'JKLMNPQR', 'STUVWXYZ'];
  final ci = cols[(zone - 1) % 3].indexOf(col);
  if (ci < 0) return null;
  const rows = 'ABCDEFGHJKLMNPQRSTUV';
  var ri = rows.indexOf(row) - (zone.isEven ? 5 : 0);
  ri %= 20;
  if (ri < 0) ri += 20;
  final east0 = (ci + 1) * 100000.0 + (digits == 0 ? 0 : int.parse(e) * cell);
  var north0 = ri * 100000.0 + (digits == 0 ? 0 : int.parse(n) * cell);

  // The row letters repeat every 2000 km: the band says which repeat.
  const bands = 'CDEFGHJKLMNPQRSTUVWX';
  final bi = bands.indexOf(band);
  if (bi < 0) return null;
  final northern = bi >= 10;
  final bandSouth = -80.0 + bi * 8;
  final central = (zone - 1) * 6.0 - 180 + 3;
  final minNorth = utmNorthingAt(northern ? bandSouth : math.max(bandSouth, -80.0), central, zone);
  // The band's southern edge lies at about the central meridian's northing
  // (south of the equator up to ~4 km lower towards the zone's edges: the
  // tolerance; the 2000 km cycle is far larger).
  while (north0 + 100000 < minNorth - 5000) {
    north0 += 2000000;
  }
  LatLonPoint at(double de, double dn) => latLonFromUtm(zone, northern, east0 + de, north0 + dn);
  final c = at(cell / 2, cell / 2);
  final b = utmZoneFor(c.lat, c.lon);
  if (b.band != band && (c.lat - bandSouth).abs() > 9) return null; // not this band at all
  final grid = digits == 0 ? '' : ' $e $n';
  return GeoArea(
    notation: AreaNotation.mgrs,
    label: '${zone.toString().padLeft(2, '0')}$band $col$row$grid',
    lat: c.lat,
    lon: wrapLon(c.lon), // a square across the antimeridian (corners stay continuous)
    corners: [at(0, 0), at(cell, 0), at(cell, cell), at(0, cell)],
    precision: '${_metres(cell)} square',
  );
}

/// UTM northing (with the southern false northing) of [lat] on [lon] in [zone].
double utmNorthingAt(double lat, double lon, int zone) => utmFromLatLon(lat, lon, zone).northing;

// ── Coordinates ─────────────────────────────────────────────────────────────

final _dirLetter = RegExp(r'[NSEWnsew]');
final _coordChars = RegExp('^[0-9NSEWnsew°\'"′″., ;+-]+\$');

/// "lat, lon" in decimal degrees, DDM or DMS, with N/S/E/W as prefix or
/// suffix or a leading minus, as [parseLatLonParts] splits it; the area is ±
/// half the last written digit of each value.
GeoArea? coordinateArea(String input) {
  final parts = parseLatLonParts(input);
  if (parts == null) return null;
  final (a, b, swapped) = parts;
  var lat = _coord(a), lon = _coord(b);
  var uLat = _unit(a), uLon = _unit(b);
  if (lat == null || lon == null || uLat == null || uLon == null) return null;
  if (swapped) {
    (lat, lon) = (lon, lat);
    (uLat, uLon) = (uLon, uLat);
  }
  if (lat.abs() > 90 || lon.abs() > 180) return null;
  final s = math.max(-90.0, lat - uLat.$1 / 2), n = math.min(90.0, lat + uLat.$1 / 2);
  return GeoArea(
    notation: AreaNotation.coordinates,
    label: input.trim(),
    lat: lat,
    lon: lon,
    corners: _rect(s, lon - uLon.$1 / 2, n, lon + uLon.$1 / 2),
    precision: uLat.$2 == uLon.$2 ? '±${uLat.$2}' : '±${uLat.$2} / ±${uLon.$2}',
  );
}

/// Splits "lat, lon" text into its two values (as written) and whether they
/// come lon first ("E19 N50"); null if it is not two coordinates.
(String, String, bool)? parseLatLonParts(String input) {
  final s = input.trim();
  if (s.isEmpty || !_coordChars.hasMatch(s) || !RegExp(r'\d').hasMatch(s)) return null;
  String a, b;
  if (s.contains(',') && s.indexOf(',') == s.lastIndexOf(',')) {
    // One comma = separator ("50.1, 19.9"); decimal commas aren't supported.
    final i = s.indexOf(',');
    a = s.substring(0, i);
    b = s.substring(i + 1);
  } else if (s.contains(';')) {
    final i = s.indexOf(';');
    a = s.substring(0, i);
    b = s.substring(i + 1);
  } else if (_dirLetter.hasMatch(s)) {
    // Split at the hemisphere letters: prefix form "N50 03 E19 56" or suffix
    // form "50 03 N 19 56 E".
    final m = _dirLetter.allMatches(s).toList();
    if (m.length != 2) return null;
    if (m[0].start == 0) {
      a = s.substring(0, m[1].start);
      b = s.substring(m[1].start);
    } else {
      a = s.substring(0, m[0].end);
      b = s.substring(m[0].end);
    }
  } else {
    final parts = s.split(RegExp(r'\s+'));
    if (parts.length != 2) return null;
    a = parts[0];
    b = parts[1];
  }
  final la = a.toUpperCase(), lb = b.toUpperCase();
  final swapped = (la.contains('E') || la.contains('W')) && (lb.contains('N') || lb.contains('S'));
  return (a, b, swapped);
}

double? _coord(String raw) {
  var s = raw.trim().replaceAll('′', "'").replaceAll('″', '"');
  if (s.isEmpty) return null;
  // parseCoordValue understands suffix S/W and a leading minus; move a prefix
  // letter to the end.
  final first = s[0].toUpperCase();
  if ('NSEW'.contains(first)) s = '${s.substring(1).trim()} $first';
  if (s.startsWith('+')) s = s.substring(1);
  if (!RegExp(r'\d').hasMatch(s)) return null;
  return parseCoordValue(s);
}

/// One unit of [raw]'s last written digit, in degrees, and as text ("0.5′"
/// is half of it: the text is already halved).
(double, String)? _unit(String raw) {
  final parts = raw
      .replaceAll(RegExp(r'[NnSsEeWw+°\x27"′″-]'), ' ')
      .trim()
      .split(RegExp(r'\s+'))
      .where((p) => p.isNotEmpty)
      .toList();
  if (parts.isEmpty || parts.length > 3) return null;
  final last = parts.last;
  final dot = last.indexOf('.');
  final decimals = dot < 0 ? 0 : last.length - dot - 1;
  final step = math.pow(10, -decimals).toDouble();
  const sym = ['°', '′', '″'];
  final perDeg = [1.0, 60.0, 3600.0][parts.length - 1];
  final half = step / 2;
  final text = '${_trimNum(half, decimals + 1)}${sym[parts.length - 1]}';
  return (step / perDeg, text);
}

String _trimNum(double v, int decimals) {
  var t = v.toStringAsFixed(decimals);
  if (t.contains('.')) t = t.replaceFirst(RegExp(r'0+$'), '').replaceFirst(RegExp(r'\.$'), '');
  return t;
}

// ── Helpers ─────────────────────────────────────────────────────────────────

List<LatLonPoint> _rect(double s, double w, double n, double e) =>
    [(lat: s, lon: w), (lat: s, lon: e), (lat: n, lon: e), (lat: n, lon: w)];

/// An angle in degrees as the largest whole unit: "20°", "2°", "5′", "2.5′",
/// "30″", "1.25″".
String _angle(double deg) {
  if (deg >= 1 && (deg - deg.roundToDouble()).abs() < 1e-9) return '${deg.round()}°';
  final min = deg * 60;
  if (min >= 1) return '${_trimNum(min, 3)}′';
  return '${_trimNum(deg * 3600, 3)}″';
}

String _metres(double m) => m >= 1000 ? '${(m / 1000).round()} km' : '${m.round()} m';
