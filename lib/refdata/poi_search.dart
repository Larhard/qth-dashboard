/// POI search shared by the web planner and the phone map: POIs by reference
/// code or name in the tables that are loaded, the user's notes, plus
/// coordinates and Maidenhead locators. Pure Dart (no Flutter, web-safe).
///
/// Runs on demand (Enter / the keyboard's Search action), never per
/// keystroke. The first search over a table builds its key list
/// ([searchKeys]; [prepareSearchKeys] does it in slices so the UI stays
/// live), cached per table / city list until that object is replaced; later
/// searches are plain string scans. [warmSearchKeys] builds them ahead (the
/// planner: when the search box gets focus).
library;

import 'dart:collection' show ListBase;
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
import '../utils/coordinate_utils.dart' show maidenhead;
import '../utils/geo_area.dart';

export '../utils/geo_area.dart' show GeoArea, AreaNotation;

enum SearchKind { coordinates, locator, mgrs, poi }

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

  /// What coordinates / a locator / an MGRS reference cover (the precision
  /// the notation suggests); the maps draw it and fit it in view.
  final GeoArea? area;

  const SearchResult({
    required this.kind,
    required this.title,
    required this.subtitle,
    required this.lat,
    required this.lon,
    this.hit,
    this.zoom = PlannerTuning.flyToZoom,
    this.area,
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

/// Progress of [poiSearchSliced]: [done] of [total] programs (tables, then
/// city lists) scanned; [results] ranks what was found so far (without the
/// note matches, which come last).
class SearchProgress {
  final int done;
  final int total;
  final _Search _s;
  const SearchProgress._(this.done, this.total, this._s);

  /// The ranked results so far (computed on each call).
  List<SearchResult> results() => _s.preview();
}

/// [poiSearch] in slices of about [sliceMs], yielding to the event loop
/// between them (a zero-delay timer, not a frame) so the UI keeps drawing
/// frames — the phone map: a scan over ~100–170 k keys per big table is tens
/// of ms. One time budget covers both the missing table / city keys
/// ([prepareSearchKeys]) and the scan, program by program, so [onProgress]
/// reports each program as it finishes. Same results as [poiSearch]. Returns
/// an empty list as soon as [cancelled] says so.
Future<List<SearchResult>> poiSearchSliced(
  String query, {
  Map<PoiCategory, RefTable> tables = const {},
  Map<PoiCategory, List<City>> cities = const {},
  PoiUserData? notes,
  bool showRestricted = true,
  int limit = PlannerTuning.searchMaxResults,
  int sliceMs = PlannerTuning.webWorkSliceMs,
  bool Function()? cancelled,
  void Function(SearchProgress progress)? onProgress,
}) async {
  bool stop() => cancelled?.call() ?? false;
  final s = _Search(query, tables, cities, notes, showRestricted, limit);
  if (s.scans) {
    final b = _Budget(sliceMs);
    final nt = s.tables.length, total = nt + s.cities.length;
    for (var p = 0; p < total; p++) {
      // Nothing more can be added once the exact bucket is full: later
      // programs need neither keys nor a scan.
      if (!s.full()) {
        if (p < nt) {
          final e = s.tables[p], named = searchNamedOnly(e.key);
          // A shared build a warm-up gave up on leaves no keys: build them.
          do {
            await _prepareKeys(e.value, named, b);
            if (stop()) return const [];
          } while (_keysFor(named)[e.value] == null);
        } else {
          await _prepareCityKeys(s.cities[p - nt].value, b);
          if (stop()) return const [];
        }
        while (!s.run(b.timeUp, end: p + 1)) {
          await b.pause();
          if (stop()) return const [];
        }
      }
      onProgress?.call(SearchProgress._(p + 1, total, s));
    }
  }
  return s.results();
}

/// Builds the search keys of [tables] and [cities] ahead of a search, one
/// after another in slices of about [sliceMs] (shared with a search that
/// starts meanwhile). Stops early when [cancelled] says so; a table half
/// built then is finished by the next search.
Future<void> warmSearchKeys({
  Map<PoiCategory, RefTable> tables = const {},
  Map<PoiCategory, List<City>> cities = const {},
  int sliceMs = PlannerTuning.webWorkSliceMs,
  bool Function()? cancelled,
}) async {
  final b = _Budget(sliceMs);
  for (final e in tables.entries) {
    if (cancelled?.call() ?? false) return;
    await _prepareKeys(e.value, searchNamedOnly(e.key), b, cancelled: cancelled);
  }
  for (final list in cities.values) {
    if (cancelled?.call() ?? false) return;
    await _prepareCityKeys(list, b);
  }
}

/// A time budget for sliced work: [timeUp] once about `sliceMs` passed since
/// the last [pause]; [pause] yields to the event loop with a zero-delay
/// timer (a browser task, not a wait for the next frame).
class _Budget {
  _Budget(int sliceMs) : _us = sliceMs * 1000 {
    _sw.start();
  }
  final int _us;
  final _sw = Stopwatch();

  bool timeUp() => _sw.elapsedMicroseconds >= _us;

  Future<void> pause() async {
    await Future<void>.delayed(Duration.zero);
    _sw.reset();
  }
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
    final ll = coordinateArea(q);
    if (ll != null) {
      out.add(SearchResult(
        kind: SearchKind.coordinates,
        title: '${ll.lat.toStringAsFixed(5)}, ${ll.lon.toStringAsFixed(5)}',
        subtitle: 'Coordinates ${ll.precision} · ${maidenhead(ll.lat, ll.lon).substring(0, 6)}',
        lat: ll.lat,
        lon: ll.lon,
        area: ll,
      ));
    }
    final loc = locatorArea(q);
    if (loc != null) {
      final len = q.replaceAll(' ', '').length;
      out.add(SearchResult(
        kind: SearchKind.locator,
        title: loc.label,
        subtitle: 'Locator ${loc.precision} · ${loc.lat.toStringAsFixed(4)}, ${loc.lon.toStringAsFixed(4)}',
        lat: loc.lat,
        lon: loc.lon,
        zoom: switch (len) { 2 => 4, 4 => 8, 6 => 12, 8 => 15, _ => 17 },
        area: loc,
      ));
    }
    final grid = mgrsArea(q);
    if (grid != null) {
      out.add(SearchResult(
        kind: SearchKind.mgrs,
        title: grid.label,
        subtitle: 'MGRS ${grid.precision} · ${grid.lat.toStringAsFixed(5)}, ${grid.lon.toStringAsFixed(5)}',
        lat: grid.lat,
        lon: grid.lon,
        area: grid,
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

  // Resume position of [run]: program, offset in its key blob.
  var _ti = 0, _j = 0, _ci = 0, _cj = 0;

  /// A hit already found beyond the key being classified (-1: none) — the
  /// next search starts from it instead of scanning that stretch again.
  var _ahead = -1;
  late final _finder = KeyFinder(needle);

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

  /// Scans programs (tables, then city lists) up to [end] (exclusive;
  /// default all) until done (true) or [timeUp] — asked every 1024 keys —
  /// says stop. Builds missing keys at once.
  bool run(bool Function()? timeUp, {int? end}) {
    if (!scans) return true;
    final stopAt = end ?? tables.length + cities.length;
    final nd = needle, len = nd.length;
    if (nd.contains('\n')) return true; // no key holds one (it would span keys)
    var n = 0;
    // Each program's keys are one string ([KeyBlob]): indexOf jumps to the
    // next key holding the needle anywhere; that key is then classified
    // exactly as a key-by-key scan would (same buckets, same row order).
    for (; _ti < tables.length && _ti < stopAt; _ti++, _j = 0, _ahead = -1) {
      final e = tables[_ti];
      final t = e.value;
      final sk = searchKeyIndex(t, namedOnly: searchNamedOnly(e.key));
      final kb = sk.keys, blob = kb.blob, starts = kb.starts;
      while (!full()) {
        if (timeUp != null && (++n & 63) == 0 && timeUp()) return false;
        final hit = _ahead >= _j ? _ahead : _finder.find(blob, _j);
        _ahead = -1;
        if (hit < 0) {
          _j = blob.length;
          break;
        }
        final j = kb.keyAt(hit);
        final s = starts[j], end = starts[j + 1] - 1; // key = blob[s, end)
        _j = end + 1; // next key
        final tab = blob.indexOf('\t', s);
        final List<SearchResult> bucket;
        if (tab - s == len && blob.startsWith(nd, s)) {
          bucket = exact;
        } else if (len <= tab - s && blob.startsWith(nd, s)) {
          bucket = refPrefix;
        } else if (blob.startsWith(nd, tab + 1)) {
          bucket = namePrefix;
        } else if (hit > tab) {
          bucket = nameSub; // the first hit in this key is in its name
        } else {
          // Only inside the code so far: the name may hold it too.
          final h = _finder.find(blob, tab + 1);
          if (h < 0 || h + len > end) {
            _ahead = h; // beyond this key: where the next search would land
            if (h < 0) _j = blob.length;
            continue;
          }
          bucket = nameSub;
        }
        if (bucket.length < cap) {
          final r = t.row(sk.rowOf(j));
          if (hidden(e.key, r)) continue;
          bucket.add(poi(PoiHit.ref(e.key, r, r.lat, r.lon)));
        }
      }
    }
    if (_ti < tables.length) return true; // stopped at [end]
    for (; _ci < cities.length && tables.length + _ci < stopAt; _ci++, _cj = 0) {
      final e = cities[_ci];
      final list = e.value;
      final kb = cityKeys(list), blob = kb.blob, starts = kb.starts;
      while (!full()) {
        if (timeUp != null && (++n & 63) == 0 && timeUp()) return false;
        final hit = _finder.find(blob, _cj);
        if (hit < 0) {
          _cj = blob.length;
          break;
        }
        final j = kb.keyAt(hit);
        final s = starts[j], end = starts[j + 1] - 1;
        _cj = end + 1;
        final List<SearchResult> bucket;
        if (end - s == len && hit == s) {
          bucket = exact;
        } else if (blob.startsWith(nd, s)) {
          bucket = namePrefix;
        } else {
          bucket = nameSub;
        }
        final c = list[j];
        if (bucket.length < cap) bucket.add(poi(PoiHit.city(e.key, c, c.lat, c.lon)));
      }
    }
    return true;
  }

  /// The ranked results found so far, without notes (for progress).
  List<SearchResult> preview() {
    final r = [...out, ...exact, ...refPrefix, ...namePrefix, ...nameSub];
    return r.length > limit ? r.sublist(0, limit) : r;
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
    // Only the noted places' rows (no id map over the whole list).
    final list = e.value;
    final byId = {
      for (final i in rowsWithPlaceIds(m.keys.toSet(), list.length, (i) => list[i].lat, (i) => list[i].lon,
          (i) => list[i].name))
        poiPlaceId(list[i].name, list[i].lat, list[i].lon): i,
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

/// Whether [c]'s table is searched by name only (amenities: a playground's
/// "reference" is an OSM id and ~97 % have no name — 560 k useless keys
/// would cost 25–40 MB of browser memory, P2-8).
bool searchNamedOnly(PoiCategory c) => c.kind == PoiKind.amenity;

/// The search keys of a table and, when only some rows have keys
/// ([searchNamedOnly]), which row each key belongs to.
class SearchKeyIndex {
  final KeyBlob keys;

  /// Row of key j; null = key j is row j.
  final Int32List? rows;
  const SearchKeyIndex(this.keys, this.rows);

  int rowOf(int j) => rows == null ? j : rows![j];
}

final _tableKeys = Expando<SearchKeyIndex>('plannerSearchKeys');
final _namedKeys = Expando<SearchKeyIndex>('plannerSearchKeysNamed');
final _cityKeys = Expando<KeyBlob>('plannerCityKeys');

/// Folded names of a city list ([foldText]), built once per list object and
/// cached (a new list — e.g. reloaded — gets new keys).
KeyBlob cityKeys(List<City> list) {
  final cached = _cityKeys[list];
  if (cached != null) return cached;
  final b = KeyBlobBuilder(list.length);
  for (var i = 0; i < list.length; i++) {
    b.add(foldText(list[i].name));
  }
  return _cityKeys[list] = b.build();
}

/// [cityKeys] built in slices of [b]'s budget.
Future<void> _prepareCityKeys(List<City> list, _Budget b) async {
  if (_cityKeys[list] != null) return;
  final kb = KeyBlobBuilder(list.length);
  for (var i = 0; i < list.length; i++) {
    if ((i & 255) == 255 && b.timeUp()) {
      await b.pause();
      if (_cityKeys[list] != null) return; // built meanwhile (a sync search)
    }
    kb.add(foldText(list[i].name));
  }
  _cityKeys[list] ??= kb.build();
}

/// The search keys of one list as ONE string, each key followed by `\n`
/// (keys never contain one): key j is `blob[starts[j] .. starts[j+1] - 1)`.
/// A search is a native `indexOf` hopping from one hit to the next — the
/// cost follows the matches, not the number of keys — and there is no
/// String object per key (≈ 16–24 B each × ~1 M keys). 2026-12-26.
/// Read as a `List<String>` (a key's substring) for tests / tools.
class KeyBlob extends ListBase<String> {
  final String blob;

  /// Start of each key, plus the end sentinel (`length + 1` entries).
  final Int32List starts;
  KeyBlob(this.blob, this.starts);

  @override
  int get length => starts.length - 1;
  @override
  set length(int _) => throw UnsupportedError('read-only');
  @override
  String operator [](int j) => blob.substring(starts[j], starts[j + 1] - 1);
  @override
  void operator []=(int j, String v) => throw UnsupportedError('read-only');

  /// The key holding offset [p] of [blob] (binary search).
  int keyAt(int p) {
    var lo = 0, hi = starts.length - 2;
    while (lo < hi) {
      final mid = (lo + hi + 1) >> 1;
      if (starts[mid] <= p) {
        lo = mid;
      } else {
        hi = mid - 1;
      }
    }
    return lo;
  }
}

/// Finds a needle in a [KeyBlob]'s string. Measured on the real keys (466 k
/// keys, 14 M chars, 2026-12-26): in the browser the native `indexOf` is
/// 5–20× faster than a key-by-key scan; in the Dart VM (the phone) `indexOf`
/// is a plain loop — there a Boyer-Moore-Horspool search (skips up to the
/// needle's length per step) is 2–4× faster than the key scan.
class KeyFinder {
  /// [horspool]: force the VM path (tests); default: native `indexOf` on the web.
  KeyFinder(this.needle, {bool? horspool}) : _shift = (horspool ?? !_isWeb) ? _table(needle) : null;

  static const _isWeb = bool.fromEnvironment('dart.library.js_interop');
  final String needle;
  final Int32List? _shift;

  /// Horspool's bad-character shifts; characters share a slot by their low
  /// byte (the smallest shift wins, so no match is ever skipped).
  static Int32List _table(String nd) {
    final m = nd.length;
    final t = Int32List(256)..fillRange(0, 256, m);
    for (var i = 0; i < m - 1; i++) {
      t[nd.codeUnitAt(i) & 0xFF] = m - 1 - i;
    }
    return t;
  }

  /// First index of [needle] in [s] at or after [from], or -1.
  int find(String s, int from) {
    final shift = _shift;
    if (shift == null) return s.indexOf(needle, from);
    final nd = needle, m = nd.length, n = s.length;
    if (m == 0) return from <= n ? from : -1;
    final last = nd.codeUnitAt(m - 1);
    var i = from + m - 1;
    while (i < n) {
      final c = s.codeUnitAt(i);
      if (c == last) {
        var k = 1;
        while (k < m && s.codeUnitAt(i - k) == nd.codeUnitAt(m - 1 - k)) {
          k++;
        }
        if (k == m) return i - m + 1;
      }
      i += shift[c & 0xFF];
    }
    return -1;
  }
}

/// Appends keys one by one into a [KeyBlob].
class KeyBlobBuilder {
  KeyBlobBuilder([int expected = 1024]) : _starts = Int32List(expected + 1);
  final _sb = StringBuffer();
  Int32List _starts;
  int _n = 0, _off = 0;

  int get length => _n;

  void add(String key) {
    if (_n + 1 >= _starts.length) _starts = Int32List(_starts.length * 2 + 1024)..setAll(0, _starts);
    _starts[_n++] = _off;
    _sb
      ..write(key)
      ..writeCharCode(0x0A);
    _off += key.length + 1;
  }

  KeyBlob build() {
    _starts[_n] = _off;
    return KeyBlob(_sb.toString(), Int32List.fromList(Int32List.sublistView(_starts, 0, _n + 1)));
  }
}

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
Future<void> prepareSearchKeys(RefTable t, {bool namedOnly = false, int sliceMs = PlannerTuning.webWorkSliceMs}) =>
    _prepareKeys(t, namedOnly, _Budget(sliceMs));

/// [prepareSearchKeys] on budget [b]. A build already running for [t] is
/// shared (whoever started it drives it). [cancelled]: give up between
/// slices (nothing cached; a later call starts over).
Future<void> _prepareKeys(RefTable t, bool namedOnly, _Budget b, {bool Function()? cancelled}) {
  final cache = _keysFor(namedOnly);
  if (cache[t] != null) return Future.value();
  final preparing = namedOnly ? _preparingNamed : _preparing;
  return preparing[t] ??= () async {
    try {
      final kb = _KeyBuilder(t, namedOnly);
      while (!kb.run(b.timeUp)) {
        await b.pause();
        if (cache[t] != null) return; // built meanwhile (a synchronous search)
        if (cancelled?.call() ?? false) return;
      }
      cache[t] ??= kb.index();
    } finally {
      preparing[t] = null;
    }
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
  late final keys = KeyBlobBuilder(namedOnly ? 1024 : t.length);
  var _rows = Int32List(0);
  var _next = 0; // next row to look at
  var _buf = Uint8List(256);

  SearchKeyIndex index() => SearchKeyIndex(
      keys.build(), namedOnly ? Int32List.fromList(Int32List.sublistView(_rows, 0, keys.length)) : null);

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

/// Parses "lat, lon" in decimal degrees, DDM or DMS, with N/S/E/W as prefix
/// or suffix or a leading minus: "50.06, 19.94", "50.06 19.94",
/// "N50 03.600 E019 56.400", "50°03.6'N 19°56.4'E". Null if not coordinates.
/// ([coordinateArea] also gives the precision the notation suggests.)
LatLon? parseLatLon(String input) {
  final a = coordinateArea(input);
  return a == null ? null : (lat: a.lat, lon: a.lon);
}

/// Centre of a 2/4/6/8/10-character Maidenhead locator ("JO90", "KO00aa", …),
/// or null. Two-letter fields only match when the input is exactly 2 letters
/// in upper case (so a name search for "ab" isn't mistaken for a field).
LatLon? locatorCenter(String input) {
  final a = locatorArea(input);
  return a == null ? null : (lat: a.lat, lon: a.lon);
}
