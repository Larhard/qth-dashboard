/// Search for the web planner: POIs by reference code or name in the tables
/// that are loaded, plus coordinates and Maidenhead locators. No Flutter.
///
/// Runs on demand (Enter in the search box), never per keystroke. The first
/// search over a table builds its key list ([searchKeys]); later ones are
/// plain string scans.
library;

import '../config/tuning.dart';
import '../models/city.dart';
import '../models/poi_category.dart';
import '../models/poi_hit.dart';
import '../refdata/ref_table.dart';
import '../utils/coordinate_utils.dart' show parseCoordValue, maidenhead;

enum SearchKind { coordinates, locator, poi }

class SearchResult {
  final SearchKind kind;
  final String title;
  final String subtitle;
  final double lat;
  final double lon;

  /// The POI (for [SearchKind.poi]); distance fields are relative to itself.
  final PoiHit? hit;

  /// Zoom to fly to (locators: depends on precision).
  final double zoom;

  const SearchResult({
    required this.kind,
    required this.title,
    required this.subtitle,
    required this.lat,
    required this.lon,
    this.hit,
    this.zoom = PlannerTuning.flyToZoom,
  });

  @override
  String toString() => 'SearchResult($kind, $title, $lat, $lon)';
}

typedef LatLon = ({double lat, double lon});

/// Searches [query] in coordinates, locators, and the given POI data.
/// Ranking: coordinates / locator first, then exact reference matches, then
/// reference prefix, then name prefix, then name substring (accent-insensitive).
List<SearchResult> plannerSearch(
  String query, {
  Map<PoiCategory, RefTable> tables = const {},
  Map<PoiCategory, List<City>> cities = const {},
  int limit = PlannerTuning.searchMaxResults,
}) {
  final q = query.trim();
  if (q.isEmpty) return const [];
  final out = <SearchResult>[];

  final ll = parseLatLon(q);
  if (ll != null) {
    out.add(SearchResult(
      kind: SearchKind.coordinates,
      title: '${ll.lat.toStringAsFixed(5)}, ${ll.lon.toStringAsFixed(5)}',
      subtitle: 'Coordinates · ${maidenhead(ll.lat, ll.lon).substring(0, 6)}',
      lat: ll.lat,
      lon: ll.lon,
    ));
  }
  final loc = locatorCenter(q);
  if (loc != null) {
    final len = q.replaceAll(' ', '').length;
    out.add(SearchResult(
      kind: SearchKind.locator,
      title: q.toUpperCase().replaceAll(' ', ''),
      subtitle: 'Locator · ${loc.lat.toStringAsFixed(4)}, ${loc.lon.toStringAsFixed(4)}',
      lat: loc.lat,
      lon: loc.lon,
      zoom: switch (len) { 2 => 4, 4 => 8, 6 => 12, _ => 15 },
    ));
  }
  if (q.length < 2) return out;

  final needle = foldText(q);
  final exact = <SearchResult>[], refPrefix = <SearchResult>[];
  final namePrefix = <SearchResult>[], nameSub = <SearchResult>[];
  final cap = limit; // per bucket; merged and trimmed at the end
  bool full() => exact.length >= cap;

  SearchResult poi(PoiHit h) => SearchResult(
        kind: SearchKind.poi,
        title: h.label,
        subtitle: '${h.category.tag} · ${h.coordsText}',
        lat: h.lat,
        lon: h.lon,
        hit: h,
      );

  for (final e in tables.entries) {
    final t = e.value;
    final keys = searchKeys(t);
    for (var i = 0; i < keys.length && !full(); i++) {
      final k = keys[i];
      final tab = k.indexOf('\t');
      final List<SearchResult> bucket;
      if (_eqAt(k, 0, tab, needle)) {
        bucket = exact;
      } else if (k.startsWith(needle) && needle.length <= tab) {
        bucket = refPrefix;
      } else if (k.startsWith(needle, tab + 1)) {
        bucket = namePrefix;
      } else if (k.indexOf(needle, tab + 1) >= 0) {
        bucket = nameSub;
      } else {
        continue;
      }
      if (bucket.length < cap) {
        final r = t.row(i);
        bucket.add(poi(PoiHit.ref(e.key, r, r.lat, r.lon)));
      }
    }
  }
  for (final e in cities.entries) {
    final names = _cityKeys[e.value] ??= [for (final c in e.value) foldText(c.name)];
    for (var i = 0; i < names.length && !full(); i++) {
      final name = names[i];
      final List<SearchResult> bucket;
      if (name == needle) {
        bucket = exact;
      } else if (name.startsWith(needle)) {
        bucket = namePrefix;
      } else if (name.contains(needle)) {
        bucket = nameSub;
      } else {
        continue;
      }
      final c = e.value[i];
      if (bucket.length < cap) bucket.add(poi(PoiHit.city(e.key, c, c.lat, c.lon)));
    }
  }
  out
    ..addAll(exact)
    ..addAll(refPrefix)
    ..addAll(namePrefix)
    ..addAll(nameSub);
  return out.length > limit ? out.sublist(0, limit) : out;
}

bool _eqAt(String k, int from, int to, String needle) =>
    to - from == needle.length && k.startsWith(needle, from);

final _tableKeys = Expando<List<String>>('plannerSearchKeys');
final _cityKeys = Expando<List<String>>('plannerCityKeys');

/// Per-row search keys "ref<TAB>folded name" (lower case), built once per
/// table on its first search (decodes every row once — SOTA ≈ 1 s in a
/// browser) and cached, so later searches only scan strings.
List<String> searchKeys(RefTable t) => _tableKeys[t] ??= [
      for (var i = 0; i < t.length; i++) _key(t, i),
    ];

final _preparing = Expando<Future<void>>('plannerSearchKeysPrep');

/// Builds [searchKeys] for [t] in chunks of [chunk] rows, yielding to the
/// event loop between chunks — on web this keeps the page responsive (the
/// first search over SOTA would otherwise block it for seconds).
Future<void> prepareSearchKeys(RefTable t, {int chunk = 10000}) {
  if (_tableKeys[t] != null) return Future.value();
  return _preparing[t] ??= () async {
    final keys = <String>[];
    for (var i = 0; i < t.length; i++) {
      keys.add(_key(t, i));
      if (i % chunk == chunk - 1) await Future<void>.delayed(Duration.zero);
    }
    _tableKeys[t] = keys;
  }();
}

String _key(RefTable t, int i) {
  final r = t.row(i);
  return '${r.ref.toLowerCase()}\t${foldText(r.name)}';
}

/// Lower-case and strip common Latin diacritics ("Kępa" → "kepa").
String foldText(String s) {
  final lower = s.toLowerCase();
  // Fast path: plain ASCII needs no folding.
  var ascii = true;
  for (var i = 0; i < lower.length; i++) {
    if (lower.codeUnitAt(i) > 127) {
      ascii = false;
      break;
    }
  }
  if (ascii) return lower;
  final b = StringBuffer();
  for (final r in lower.runes) {
    final ch = String.fromCharCode(r);
    b.write(_fold[ch] ?? ch);
  }
  return b.toString();
}

const _foldPairs = <String, String>{
  'a': 'àáâãäåāăąǎ',
  'c': 'çćĉċč',
  'd': 'ďđ',
  'e': 'èéêëēĕėęě',
  'g': 'ĝğġģ',
  'h': 'ĥħ',
  'i': 'ìíîïĩīĭįı',
  'j': 'ĵ',
  'k': 'ķ',
  'l': 'ĺļľŀł',
  'n': 'ñńņňŉ',
  'o': 'òóôõöøōŏő',
  'r': 'ŕŗř',
  's': 'śŝşšș',
  't': 'ţťŧț',
  'u': 'ùúûüũūŭůűų',
  'w': 'ŵ',
  'y': 'ýÿŷ',
  'z': 'źżž',
  'ss': 'ß',
  'ae': 'æ',
  'oe': 'œ',
};

final Map<String, String> _fold = {
  for (final e in _foldPairs.entries)
    for (final r in e.value.runes) String.fromCharCode(r): e.key,
};

final _dirLetter = RegExp(r'[NSEWnsew]');
final _coordChars = RegExp('^[0-9NSEWnsew°\'"., ;+-]+\$');

/// Parses "lat, lon" in decimal degrees, DDM or DMS, with N/S/E/W as prefix
/// or suffix or a leading minus: "50.06, 19.94", "50.06 19.94",
/// "N50 03.600 E019 56.400", "50°03.6'N 19°56.4'E". Null if not coordinates.
LatLon? parseLatLon(String input) {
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
  var lat = _coord(a), lon = _coord(b);
  if (lat == null || lon == null) return null;
  // "E19 N50" — swap if the letters say so.
  final la = a.toUpperCase(), lb = b.toUpperCase();
  if ((la.contains('E') || la.contains('W')) && (lb.contains('N') || lb.contains('S'))) {
    final t = lat;
    lat = lon;
    lon = t;
  }
  if (lat.abs() > 90 || lon.abs() > 180) return null;
  return (lat: lat, lon: lon);
}

double? _coord(String raw) {
  var s = raw.trim();
  if (s.isEmpty) return null;
  // parseCoordValue understands suffix S/W and a leading minus; move a prefix
  // letter to the end.
  final first = s[0].toUpperCase();
  if ('NSEW'.contains(first)) s = '${s.substring(1).trim()} $first';
  if (s.startsWith('+')) s = s.substring(1);
  if (!RegExp(r'\d').hasMatch(s)) return null;
  return parseCoordValue(s);
}

final _locatorRe = RegExp(r'^[A-Ra-r]{2}([0-9]{2}([A-Xa-x]{2}([0-9]{2})?)?)?$');

/// Centre of a 2/4/6/8-character Maidenhead locator ("JO90", "KO00aa", …),
/// or null. Two-letter fields only match when the input is exactly 2 letters
/// in upper case (so a name search for "ab" isn't mistaken for a field).
LatLon? locatorCenter(String input) {
  final s = input.trim().replaceAll(' ', '');
  if (!_locatorRe.hasMatch(s)) return null;
  if (s.length == 2 && s != s.toUpperCase()) return null;
  final u = s.toUpperCase();
  var lon = (u.codeUnitAt(0) - 65) * 20.0 - 180;
  var lat = (u.codeUnitAt(1) - 65) * 10.0 - 90;
  var w = 20.0, h = 10.0;
  if (u.length >= 4) {
    w = 2;
    h = 1;
    lon += (u.codeUnitAt(2) - 48) * w;
    lat += (u.codeUnitAt(3) - 48) * h;
  }
  if (u.length >= 6) {
    w = 2 / 24;
    h = 1 / 24;
    lon += (u.codeUnitAt(4) - 65) * w;
    lat += (u.codeUnitAt(5) - 65) * h;
  }
  if (u.length >= 8) {
    w = w / 10;
    h = h / 10;
    lon += (u.codeUnitAt(6) - 48) * w;
    lat += (u.codeUnitAt(7) - 48) * h;
  }
  return (lat: lat + h / 2, lon: lon + w / 2);
}
