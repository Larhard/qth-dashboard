/// POI search shared by the web planner and the phone map: POIs by reference
/// code or name in the tables that are loaded, the user's notes, plus
/// coordinates and Maidenhead locators. Pure Dart (no Flutter, web-safe).
///
/// Runs on demand (Enter / the keyboard's Search action), never per
/// keystroke. The first search over a table builds its key list
/// ([searchKeys]; [prepareSearchKeys] does it in slices so the UI stays
/// live); later ones are plain string scans.
library;

import 'dart:convert';
import 'dart:typed_data';

import '../config/tuning.dart';
import '../models/city.dart';
import '../models/ham_ref.dart';
import '../models/poi_category.dart';
import '../models/poi_hit.dart';
import '../models/poi_user_data.dart';
import 'playgrounds.dart' show isRestrictedExtra;
import 'ref_table.dart';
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

/// Searches [query] in coordinates, locators, the given POI data and the
/// user's [notes] (of POIs in [tables] / [cities]; the result's subtitle shows
/// a snippet). Ranking: coordinates / locator first, then exact reference
/// matches, then reference prefix, then name prefix, then note text, then
/// name substring (accent-insensitive).
///
/// Amenity tables (playgrounds) are searched by name only — their rows
/// without a name are not keys at all ([searchNamedOnly]); restricted
/// playgrounds are left out unless [showRestricted] (the "Private" toggle).
///
/// Synchronous: builds missing table keys at once. [poiSearchSliced] gives
/// the same answer in slices that yield to the event loop.
List<SearchResult> poiSearch(
  String query, {
  Map<PoiCategory, RefTable> tables = const {},
  Map<PoiCategory, List<City>> cities = const {},
  PoiUserData? notes,
  bool showRestricted = true,
  int limit = PlannerTuning.searchMaxResults,
}) {
  final s = _Search(query, tables, cities, notes, showRestricted, limit);
  s.run(null);
  return s.results();
}

/// [poiSearch] in slices of about [sliceMs]: first the missing table keys
/// ([prepareSearchKeys]), then the key scan, yielding to the event loop
/// between slices so the UI keeps drawing frames (the phone map: a scan over
/// ~100–170 k keys per big table is tens of ms). Same results as
/// [poiSearch]. Returns an empty list as soon as [cancelled] says so.
Future<List<SearchResult>> poiSearchSliced(
  String query, {
  Map<PoiCategory, RefTable> tables = const {},
  Map<PoiCategory, List<City>> cities = const {},
  PoiUserData? notes,
  bool showRestricted = true,
  int limit = PlannerTuning.searchMaxResults,
  int sliceMs = PlannerTuning.webWorkSliceMs,
  bool Function()? cancelled,
}) async {
  bool stop() => cancelled?.call() ?? false;
  final s = _Search(query, tables, cities, notes, showRestricted, limit);
  if (s.scans) {
    for (final e in tables.entries) {
      await prepareSearchKeys(e.value, namedOnly: searchNamedOnly(e.key), sliceMs: sliceMs);
      if (stop()) return const [];
    }
  }
  final sw = Stopwatch()..start();
  final budgetUs = sliceMs * 1000;
  bool timeUp() => sw.elapsedMicroseconds >= budgetUs;
  while (!s.run(timeUp)) {
    await Future<void>.delayed(Duration.zero);
    if (stop()) return const [];
    sw.reset();
  }
  return s.results();
}

/// One search: coordinates / locator at once, then a resumable scan over the
/// table keys and city names ([run]), then notes and the merge ([results]).
class _Search {
  _Search(String query, Map<PoiCategory, RefTable> tables, Map<PoiCategory, List<City>> cities, this.notes,
      this.showRestricted, this.limit)
      : tables = tables.entries.toList(),
        cities = cities.entries.toList(),
        q = query.trim() {
    if (q.isEmpty) return;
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
    scans = q.length >= 2;
    needle = scans ? foldText(q) : '';
  }

  final String q;
  final List<MapEntry<PoiCategory, RefTable>> tables;
  final List<MapEntry<PoiCategory, List<City>>> cities;
  final PoiUserData? notes;
  final bool showRestricted;
  final int limit;

  /// Whether POI data is searched at all (queries of 2+ characters).
  bool scans = false;
  String needle = '';
  final out = <SearchResult>[];
  final exact = <SearchResult>[], refPrefix = <SearchResult>[];
  final namePrefix = <SearchResult>[], nameSub = <SearchResult>[];

  // Resume position of [run].
  var _ti = 0, _j = 0, _ci = 0, _cj = 0;
  List<String>? _building; // city keys folded during this scan (not cached yet)

  int get cap => limit; // per bucket; merged and trimmed at the end
  bool full() => exact.length >= cap;

  static SearchResult poi(PoiHit h) => SearchResult(
        kind: SearchKind.poi,
        title: h.label,
        subtitle: '${h.category.tag} · ${h.coordsText}',
        lat: h.lat,
        lon: h.lon,
        hit: h,
      );

  bool hidden(PoiCategory c, HamRef row) =>
      !showRestricted && c == PoiCategory.playground && isRestrictedExtra(row.extra);

  /// Scans until done (true) or [timeUp] — asked every 1024 keys — says stop.
  bool run(bool Function()? timeUp) {
    if (!scans) return true;
    var n = 0;
    for (; _ti < tables.length; _ti++, _j = 0) {
      final e = tables[_ti];
      final t = e.value;
      final sk = searchKeyIndex(t, namedOnly: searchNamedOnly(e.key));
      final keys = sk.keys;
      for (; _j < keys.length && !full(); _j++) {
        if (timeUp != null && (++n & 1023) == 0 && timeUp()) return false;
        final k = keys[_j];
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
          final r = t.row(sk.rowOf(_j));
          if (hidden(e.key, r)) continue;
          bucket.add(poi(PoiHit.ref(e.key, r, r.lat, r.lon)));
        }
      }
    }
    for (; _ci < cities.length; _ci++, _cj = 0) {
      final e = cities[_ci];
      final list = e.value;
      final cached = _cityKeys[list];
      final building = cached == null ? (_building ??= []) : null;
      for (; _cj < list.length && !full(); _cj++) {
        if (timeUp != null && (++n & 1023) == 0 && timeUp()) return false;
        final String name;
        if (cached != null) {
          name = cached[_cj];
        } else {
          if (building!.length == _cj) building.add(foldText(list[_cj].name));
          name = building[_cj];
        }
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
        final c = list[_cj];
        if (bucket.length < cap) bucket.add(poi(PoiHit.city(e.key, c, c.lat, c.lon)));
      }
      if (building != null && building.length == list.length) _cityKeys[list] = building;
      _building = null;
    }
    return true;
  }

  /// Notes and the ranked merge; call after [run] returned true.
  List<SearchResult> results() {
    if (!scans) return out;
    final n = notes;
    final noteHits = n == null || n.noteCount == 0
        ? const <SearchResult>[]
        : _searchNotes(needle, n, {for (final e in tables) e.key: e.value}, {for (final e in cities) e.key: e.value},
            cap, {for (final r in [...exact, ...refPrefix, ...namePrefix, ...nameSub]) _hitKey(r.hit!)}, hidden);
    out
      ..addAll(exact)
      ..addAll(refPrefix)
      ..addAll(namePrefix)
      ..addAll(noteHits)
      ..addAll(nameSub);
    return out.length > limit ? out.sublist(0, limit) : out;
  }
}

String _hitKey(PoiHit h) => '${poiUserCategoryId(h.category)}|${h.userId}';

/// POIs whose note contains [needle] (folded), at most [cap], skipping POIs
/// already found ([seen]). One table scan per category with matching notes.
List<SearchResult> _searchNotes(String needle, PoiUserData notes, Map<PoiCategory, RefTable> tables,
    Map<PoiCategory, List<City>> cities, int cap, Set<String> seen, bool Function(PoiCategory, HamRef) hidden) {
  final out = <SearchResult>[];
  SearchResult result(PoiHit h, String note) => SearchResult(
        kind: SearchKind.poi,
        title: h.label,
        subtitle: '${h.category.tag} · Note: ${noteSnippet(note, needle)}',
        lat: h.lat,
        lon: h.lon,
        hit: h,
      );
  Map<String, String> matching(PoiCategory c) => {
        for (final e in notes.notesFor(c).entries)
          if (foldText(e.value).contains(needle)) e.key: e.value,
      };
  for (final e in tables.entries) {
    if (out.length >= cap) break;
    final m = matching(e.key);
    if (m.isEmpty) continue;
    final t = e.value;
    for (final r in t.rowsWithRefsIgnoreCase(m.keys.toSet())) {
      final row = t.row(r);
      if (hidden(e.key, row)) continue;
      final h = PoiHit.ref(e.key, row, row.lat, row.lon);
      final note = m[poiRefId(row.ref)];
      if (note == null || !seen.add(_hitKey(h))) continue;
      out.add(result(h, note));
      if (out.length >= cap) break;
    }
  }
  for (final e in cities.entries) {
    if (out.length >= cap) break;
    final m = matching(e.key);
    if (m.isEmpty) continue;
    final byId = _cityIds[e.value] ??= {
      for (var i = e.value.length - 1; i >= 0; i--) poiPlaceId(e.value[i].name, e.value[i].lat, e.value[i].lon): i,
    };
    for (final n in m.entries) {
      final i = byId[n.key];
      if (i == null) continue;
      final c = e.value[i];
      final h = PoiHit.city(e.key, c, c.lat, c.lon);
      if (!seen.add(_hitKey(h))) continue;
      out.add(result(h, n.value));
      if (out.length >= cap) break;
    }
  }
  return out;
}

final _cityIds = Expando<Map<String, int>>('plannerCityIds');

/// One-line excerpt of [note] around the first match of [needle] (folded),
/// with "…" where it is cut.
String noteSnippet(String note, String needle, {int before = 20, int after = 50}) {
  final flat = note.replaceAll(RegExp(r'\s+'), ' ').trim();
  var at = foldText(flat).indexOf(needle);
  if (at < 0 || at > flat.length) at = 0; // folding may change the length (rare)
  final from = at > before ? at - before : 0;
  final to = at + needle.length + after < flat.length ? at + needle.length + after : flat.length;
  return '${from > 0 ? '…' : ''}${flat.substring(from, to)}${to < flat.length ? '…' : ''}';
}

bool _eqAt(String k, int from, int to, String needle) =>
    to - from == needle.length && k.startsWith(needle, from);

/// Whether [c]'s table is searched by name only (amenities: a playground's
/// "reference" is an OSM id and ~97 % have no name — 560 k useless keys
/// would cost 25–40 MB of browser memory, P2-8).
bool searchNamedOnly(PoiCategory c) => c.kind == PoiKind.amenity;

/// The search keys of a table and, when only some rows have keys
/// ([searchNamedOnly]), which row each key belongs to.
class SearchKeyIndex {
  final List<String> keys;

  /// Row of key j; null = key j is row j.
  final Int32List? rows;
  const SearchKeyIndex(this.keys, this.rows);

  int rowOf(int j) => rows == null ? j : rows![j];
}

final _tableKeys = Expando<SearchKeyIndex>('plannerSearchKeys');
final _namedKeys = Expando<SearchKeyIndex>('plannerSearchKeysNamed');
final _cityKeys = Expando<List<String>>('plannerCityKeys');

Expando<SearchKeyIndex> _keysFor(bool namedOnly) => namedOnly ? _namedKeys : _tableKeys;

/// Per-row search keys "ref<TAB>folded name" (lower case), built once per
/// table on its first search and cached, so later searches only scan strings.
/// On web prefer [prepareSearchKeys] first: it builds the same list without
/// blocking the page.
List<String> searchKeys(RefTable t, {bool namedOnly = false}) => searchKeyIndex(t, namedOnly: namedOnly).keys;

/// [searchKeys] with the row of each key.
SearchKeyIndex searchKeyIndex(RefTable t, {bool namedOnly = false}) {
  final cache = _keysFor(namedOnly);
  final cached = cache[t];
  if (cached != null) return cached;
  final b = _KeyBuilder(t, namedOnly)..run(null);
  return cache[t] = b.index();
}

final _preparing = Expando<Future<void>>('plannerSearchKeysPrep');
final _preparingNamed = Expando<Future<void>>('plannerSearchKeysPrepNamed');

/// Builds [searchKeys] for [t] in slices of about [sliceMs], yielding to the
/// event loop between them — keeps the web page / the phone's UI thread
/// responsive (SOTA's
/// 170k keys are several hundred ms of work in a browser). Concurrent calls
/// share one build.
Future<void> prepareSearchKeys(RefTable t, {bool namedOnly = false, int sliceMs = PlannerTuning.webWorkSliceMs}) {
  final cache = _keysFor(namedOnly);
  if (cache[t] != null) return Future.value();
  final preparing = namedOnly ? _preparingNamed : _preparing;
  return preparing[t] ??= () async {
    final b = _KeyBuilder(t, namedOnly);
    final sw = Stopwatch()..start();
    final budgetUs = sliceMs * 1000;
    bool timeUp() => sw.elapsedMicroseconds >= budgetUs;
    while (!b.run(timeUp)) {
      await Future<void>.delayed(Duration.zero);
      sw.reset();
    }
    cache[t] ??= b.index();
  }();
}

/// Builds the keys straight from the table's raw row bytes (ref and name
/// columns) — no [HamRef] per row. ASCII rows (almost all) are lower-cased
/// byte-wise into a reused buffer; others are decoded and go through
/// [foldText], the same semantics as before (ref lower-cased, name folded).
class _KeyBuilder {
  _KeyBuilder(this.t, this.namedOnly);
  final RefTable t;
  final bool namedOnly;
  final keys = <String>[];
  var _rows = Int32List(0);
  var _next = 0; // next row to look at
  var _buf = Uint8List(256);

  SearchKeyIndex index() =>
      SearchKeyIndex(keys, namedOnly ? Int32List.fromList(Int32List.sublistView(_rows, 0, keys.length)) : null);

  /// Builds until done (true) or [timeUp] — asked every 64 rows — says stop.
  bool run(bool Function()? timeUp) {
    final data = t.rawBytes;
    var done = 0;
    for (; _next < t.length; _next++) {
      final i = _next;
      if (timeUp != null && (++done & 63) == 0 && timeUp()) return false;
      final s = t.rowStart(i), e = t.rowEnd(i);
      var t1 = s;
      while (t1 < e && data[t1] != 0x09) {
        t1++;
      }
      var t2 = t1 < e ? t1 + 1 : e;
      while (t2 < e && data[t2] != 0x09) {
        t2++;
      }
      final nameFrom = t1 < e ? t1 + 1 : e;
      if (namedOnly) {
        if (t2 <= nameFrom) continue; // unnamed: not searchable
        if (keys.length == _rows.length) _rows = Int32List(_rows.length * 2 + 1024)..setAll(0, _rows);
        _rows[keys.length] = i;
      }
      // ASCII fast path: lower-case "ref<TAB>name" byte-wise into the buffer.
      final n = t2 - s;
      var ascii = true;
      for (var k = s; k < t2; k++) {
        if (data[k] >= 0x80) {
          ascii = false;
          break;
        }
      }
      if (ascii) {
        if (_buf.length < n + 1) _buf = Uint8List(n * 2 + 1);
        var o = 0;
        for (var k = s; k < t1; k++) {
          _buf[o++] = _lower(data[k]);
        }
        _buf[o++] = 0x09;
        for (var k = nameFrom; k < t2; k++) {
          _buf[o++] = _lower(data[k]);
        }
        keys.add(String.fromCharCodes(_buf, 0, o));
      } else {
        final ref = utf8.decode(Uint8List.sublistView(data, s, t1), allowMalformed: true);
        final name = utf8.decode(Uint8List.sublistView(data, nameFrom, t2), allowMalformed: true);
        keys.add('${ref.toLowerCase()}\t${foldText(name)}');
      }
    }
    return true;
  }

  static int _lower(int c) => c >= 0x41 && c <= 0x5A ? c + 0x20 : c;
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
