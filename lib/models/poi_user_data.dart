/// The user's own data about POIs besides activations: a rating (no date) —
/// default, **favourite** or **avoid** (verified not attractive / not
/// accessible; hidden by the default filter) — and free-text notes. Pure Dart (no Flutter) — shared by the app service,
/// the map, the web planner and the JSON backup.
///
/// ## POI ids
///
/// Every POI of any category has a stable id ([poiRefId] / [poiPlaceId]),
/// stored as `"<categoryId>|<id>"`:
///
/// * program references: the reference code (`SP/BZ-005`, `llro-0156`);
/// * places without a code (cities, ports, playgrounds, …):
///   `"<name>@<lat>,<lon>"` with the coordinates rounded to 4 decimals
///   (about 11 m), e.g. `GDANSK@54.3520,18.6466` — survives a data update
///   that keeps the name and nudges the point by a few metres.
///
/// All city tiers (large / regional / local) share one category for this
/// data, stored as `city` ([poiUserCategoryId]): a note on a town shows
/// whichever city list it is seen in.
///
/// Ids are normalised with [normalizePoiId]: trimmed, ASCII letters upper
/// case (the same fold as `RefTable.rowsWithRefsIgnoreCase`), so a table's
/// lower-case `llro-0156` and an imported `LLRO-0156` are one POI. Non-ASCII
/// letters are kept as they are.
library;

import 'poi_category.dart';

/// Trimmed, ASCII letters upper-cased (other characters unchanged).
String normalizePoiId(String id) {
  final s = id.trim();
  for (var i = 0; i < s.length; i++) {
    final c = s.codeUnitAt(i);
    if (c >= 0x61 && c <= 0x7A) {
      return String.fromCharCodes(s.codeUnits.map((c) => c >= 0x61 && c <= 0x7A ? c - 0x20 : c));
    }
  }
  return s;
}

/// The category user data of [c] is kept under: one for all city tiers.
PoiCategory poiUserCategory(PoiCategory c) => c.kind == PoiKind.city ? PoiCategory.cityLarge : c;

/// Stored / exported category id: `city` for every city tier, else [PoiCategory.id].
String poiUserCategoryId(PoiCategory c) => c.kind == PoiKind.city ? 'city' : c.id;

/// Inverse of [poiUserCategoryId]; null when unknown.
PoiCategory? poiUserCategoryById(String id) => id == 'city' ? PoiCategory.cityLarge : PoiCategory.byId(id);

/// Id of a program reference (its code, normalised).
String poiRefId(String ref) => normalizePoiId(ref);

/// Id of a place without a code: `NAME@lat,lon` (4 decimals, normalised).
String poiPlaceId(String name, double lat, double lon) =>
    normalizePoiId('${name.trim()}@${_coord(lat)},${_coord(lon)}');

/// Rows (ascending; the first one per id) of a list of [n] places whose
/// [poiPlaceId] is in [ids]
/// — without an id per row: the latitude in each id picks the candidate rows
/// in one pass over [lat] (an int key per row), and only those few get their
/// real [poiPlaceId] compared, so the answer equals a full id → row map's.
/// ~2–5 ms for 169 k towns instead of 0.3–0.6 s and 10–15 MB for the map
/// (2026-12-26). The last answer per [memoOwner] is reused while [ids] has
/// the same contents (the dashboard asks again on every fix).
List<int> rowsWithPlaceIds(Set<String> ids, int n, double Function(int row) lat, double Function(int row) lon,
    String Function(int row) name, {Object? memoOwner}) {
  if (ids.isEmpty || n == 0) return const [];
  if (memoOwner != null) {
    final m = _placeMemo[memoOwner];
    if (m != null && m.$1.length == ids.length && m.$1.containsAll(ids)) return m.$2;
  }
  // Latitude key of each asked id (4 decimals → integer); ids that aren't
  // place ids can't match anything.
  final keys = <int>{};
  for (final id in ids) {
    final at = id.lastIndexOf('@');
    if (at < 0) continue;
    final comma = id.indexOf(',', at);
    final v = comma < 0 ? null : double.tryParse(id.substring(at + 1, comma));
    if (v != null) keys.add((v * 1e4).round());
  }
  final out = <int>[];
  final found = <String>{};
  if (keys.isNotEmpty) {
    for (var i = 0; i < n; i++) {
      final k = (lat(i) * 1e4).round();
      // ±1: toStringAsFixed and round may differ on a half.
      if (!keys.contains(k) && !keys.contains(k - 1) && !keys.contains(k + 1)) continue;
      final id = poiPlaceId(name(i), lat(i), lon(i));
      // The first row of an id only (two identical rows: as an id map did).
      if (ids.contains(id) && found.add(id)) out.add(i);
    }
  }
  if (memoOwner != null) _placeMemo[memoOwner] = (Set.of(ids), out);
  return out;
}

final _placeMemo = Expando<(Set<String>, List<int>)>('placeIdRows');

String _coord(double v) {
  final s = v.toStringAsFixed(4);
  return s == '-0.0000' ? '0.0000' : s;
}

/// A POI's rating. Exclusive: setting one level clears the other.
enum PoiRating {
  /// Not rated (most POIs).
  none,

  /// Marked as a favourite (star).
  favourite,

  /// Verified not attractive / not accessible: hidden by
  /// [PoiRatingFilter.normal] (the default), dimmed and struck through in
  /// [PoiRatingFilter.all].
  avoid,
}

/// Which POIs lists and maps show by rating (persisted per device / browser).
enum PoiRatingFilter {
  /// Every POI; avoided ones are shown but marked.
  all('all', 'All', 'All POIs (avoided ones dimmed)'),

  /// Every POI except avoided ones — the default.
  normal('default', 'Default', 'Default (hide avoided)'),

  /// Only favourites.
  favourites('favourites', 'Favourites', 'Favourites only');

  const PoiRatingFilter(this.id, this.label, this.menuLabel);

  /// Stored id.
  final String id;

  /// Short label (chip / tooltip).
  final String label;

  /// Longer label (menu entry).
  final String menuLabel;

  /// Avoided POIs are removed (they are never favourites, so true for
  /// [favourites] too).
  bool get hidesAvoided => this != all;

  /// [id] → filter; [normal] when unknown or null.
  static PoiRatingFilter byId(String? id) {
    for (final f in values) {
      if (f.id == id) return f;
    }
    return normal;
  }
}

/// What merging an imported [PoiUserData] changes (preview and result).
///
/// Ratings conflict when the import rates a POI differently from the stored
/// rating (favourite here, avoid there or the other way round): the stored
/// rating is kept ([ratingConflicts] counts them). Unrated POIs take the
/// imported rating.
class PoiUserMergeStats {
  /// Favourites not stored yet.
  final int favouritesAdded;

  /// "Avoid" ratings not stored yet.
  final int avoidedAdded;

  /// Imported ratings ignored because the POI is rated the other way here.
  final int ratingConflicts;

  /// Notes for POIs that had none.
  final int notesAdded;

  /// Existing notes that change (the imported text is appended or replaces
  /// a shorter version of itself — see [PoiUserData.mergeNoteText]).
  final int notesChanged;

  const PoiUserMergeStats(this.favouritesAdded, this.notesAdded, this.notesChanged,
      {this.avoidedAdded = 0, this.ratingConflicts = 0});

  /// Nothing would change (conflicts change nothing either).
  bool get isEmpty => favouritesAdded == 0 && avoidedAdded == 0 && notesAdded == 0 && notesChanged == 0;

  @override
  String toString() => 'PoiUserMergeStats(+$favouritesAdded fav, +$avoidedAdded avoid, '
      '+$notesAdded notes, ~$notesChanged notes, $ratingConflicts conflicts)';
}

/// Ratings (favourites, avoided) and notes per category, keyed by normalised
/// POI id. A POI is in at most one of the two rating sets.
class PoiUserData {
  final Map<PoiCategory, Set<String>> _fav = {};
  final Map<PoiCategory, Set<String>> _avoid = {};
  final Map<PoiCategory, Map<String, String>> _notes = {};

  /// Longest note the user can type (characters). A note can be longer when
  /// an import merged two texts ([mergeNoteText]); such a note is never cut —
  /// see [noteLimitFor].
  static const maxNoteLength = 2000;

  /// How long a note may be when the user edits one whose current text is
  /// [current]: [maxNoteLength], or the current length if that is longer
  /// (merged imports) — editing never silently drops existing text; only new
  /// typing beyond the limit is cut.
  static int noteLimitFor(String? current) {
    final n = current?.trim().length ?? 0;
    return n > maxNoteLength ? n : maxNoteLength;
  }

  PoiUserData();

  bool get isEmpty => _fav.isEmpty && _avoid.isEmpty && _notes.isEmpty;

  int get favouriteCount => _fav.values.fold(0, (n, s) => n + s.length);
  int get avoidedCount => _avoid.values.fold(0, (n, s) => n + s.length);
  int get noteCount => _notes.values.fold(0, (n, m) => n + m.length);

  // ── Ratings (favourite / avoid) ───────────────────────────────────────────

  bool isFavourite(PoiCategory c, String id) => _fav[poiUserCategory(c)]?.contains(normalizePoiId(id)) ?? false;
  bool isAvoided(PoiCategory c, String id) => _avoid[poiUserCategory(c)]?.contains(normalizePoiId(id)) ?? false;

  PoiRating rating(PoiCategory c, String id) {
    final cc = poiUserCategory(c);
    final k = normalizePoiId(id);
    if (_fav[cc]?.contains(k) ?? false) return PoiRating.favourite;
    if (_avoid[cc]?.contains(k) ?? false) return PoiRating.avoid;
    return PoiRating.none;
  }

  /// Sets the rating (clearing the other level); false if nothing changed.
  bool setRating(PoiCategory c, String id, PoiRating r) {
    c = poiUserCategory(c);
    final k = normalizePoiId(id);
    if (k.isEmpty) return false;
    final a = r == PoiRating.favourite ? _add(_fav, c, k) : _remove(_fav, c, k);
    final b = r == PoiRating.avoid ? _add(_avoid, c, k) : _remove(_avoid, c, k);
    return a || b;
  }

  static bool _add(Map<PoiCategory, Set<String>> m, PoiCategory c, String k) => (m[c] ??= <String>{}).add(k);

  static bool _remove(Map<PoiCategory, Set<String>> m, PoiCategory c, String k) {
    final s = m[c];
    if (s == null || !s.remove(k)) return false;
    if (s.isEmpty) m.remove(c);
    return true;
  }

  /// Avoided ids of [c] (normalised; unmodifiable; empty when none).
  Set<String> avoidedFor(PoiCategory c) {
    final s = _avoid[poiUserCategory(c)];
    return s == null ? const <String>{} : Set.unmodifiable(s);
  }

  int avoidedCountFor(PoiCategory c) => _avoid[poiUserCategory(c)]?.length ?? 0;

  /// Favourite ids of [c] (normalised; unmodifiable; empty when none).
  Set<String> favouritesFor(PoiCategory c) {
    final s = _fav[poiUserCategory(c)];
    return s == null ? const <String>{} : Set.unmodifiable(s);
  }

  int favouriteCountFor(PoiCategory c) => _fav[poiUserCategory(c)]?.length ?? 0;

  /// Sets a favourite (clearing "avoid") / clears it; false if nothing changed.
  bool setFavourite(PoiCategory c, String id, bool on) {
    if (on) return setRating(c, id, PoiRating.favourite);
    return isFavourite(c, id) && setRating(c, id, PoiRating.none);
  }

  /// Sets "avoid" (clearing a favourite) / clears it; false if nothing changed.
  bool setAvoided(PoiCategory c, String id, bool on) {
    if (on) return setRating(c, id, PoiRating.avoid);
    return isAvoided(c, id) && setRating(c, id, PoiRating.none);
  }

  // ── Notes ─────────────────────────────────────────────────────────────────

  String? note(PoiCategory c, String id) => _notes[poiUserCategory(c)]?[normalizePoiId(id)];

  /// Notes of [c]: normalised id → text (unmodifiable; empty when none).
  Map<String, String> notesFor(PoiCategory c) {
    final m = _notes[poiUserCategory(c)];
    return m == null ? const <String, String>{} : Map.unmodifiable(m);
  }

  /// Sets the note (trimmed, cut to [noteLimitFor] the current note — so a
  /// longer merged note is kept whole); empty text deletes it. False if
  /// nothing changed.
  bool setNote(PoiCategory c, String id, String text) {
    c = poiUserCategory(c);
    final k = normalizePoiId(id);
    if (k.isEmpty) return false;
    var t = text.trim();
    final limit = noteLimitFor(_notes[c]?[k]);
    if (t.length > limit) t = t.substring(0, limit).trimRight();
    return _putNote(c, k, t);
  }

  bool _putNote(PoiCategory c, String k, String t) {
    if (t.isEmpty) {
      final m = _notes[c];
      if (m == null || m.remove(k) == null) return false;
      if (m.isEmpty) _notes.remove(c);
      return true;
    }
    final m = _notes[c] ??= <String, String>{};
    if (m[k] == t) return false;
    m[k] = t;
    return true;
  }

  // ── Merge (import) ────────────────────────────────────────────────────────

  /// The note after importing [incoming] over [existing] — never loses text:
  /// equal or already contained → [existing]; [incoming] contains
  /// [existing] (an edited longer version) → [incoming]; otherwise both,
  /// [existing] first, separated by a `---` line.
  static String mergeNoteText(String existing, String incoming) {
    if (existing == incoming || existing.contains(incoming)) return existing;
    if (incoming.contains(existing)) return incoming;
    return '$existing\n---\n$incoming';
  }

  /// What [merge] of [other] would change (nothing is modified).
  PoiUserMergeStats previewMerge(PoiUserData other) => _merge(other, apply: false);

  /// Adds [other]'s ratings and notes ([mergeNoteText] on a note conflict).
  /// Never deletes. A POI rated here keeps its rating when [other] rates it
  /// the other way (local wins — [PoiUserMergeStats.ratingConflicts]).
  PoiUserMergeStats merge(PoiUserData other) => _merge(other, apply: true);

  PoiUserMergeStats _merge(PoiUserData other, {required bool apply}) {
    var fav = 0, avoid = 0, conflicts = 0, added = 0, changed = 0;
    int mergeSet(Map<PoiCategory, Set<String>> mine, Map<PoiCategory, Set<String>> theirs,
        Map<PoiCategory, Set<String>> opposite) {
      var n = 0;
      theirs.forEach((c, ids) {
        for (final k in ids) {
          if (mine[c]?.contains(k) ?? false) continue;
          if (opposite[c]?.contains(k) ?? false) {
            conflicts++;
            continue;
          }
          n++;
          if (apply) _add(mine, c, k);
        }
      });
      return n;
    }

    fav = mergeSet(_fav, other._fav, _avoid);
    avoid = mergeSet(_avoid, other._avoid, _fav);
    other._notes.forEach((c, m) => m.forEach((k, t) {
          final cur = _notes[c]?[k];
          if (cur == null) {
            added++;
            if (apply) _putNote(c, k, t);
            return;
          }
          final merged = mergeNoteText(cur, t);
          if (merged == cur) return;
          changed++;
          if (apply) _putNote(c, k, merged);
        }));
    return PoiUserMergeStats(fav, added, changed, avoidedAdded: avoid, ratingConflicts: conflicts);
  }

  // ── Storage ───────────────────────────────────────────────────────────────

  /// Favourites as `["<categoryId>|<id>", …]`.
  List<String> favouritesToStorage() => [
        for (final c in PoiCategory.values)
          for (final k in (_fav[c] ?? const <String>{})) '${poiUserCategoryId(c)}|$k',
      ];

  /// Avoided POIs as `["<categoryId>|<id>", …]`.
  List<String> avoidedToStorage() => [
        for (final c in PoiCategory.values)
          for (final k in (_avoid[c] ?? const <String>{})) '${poiUserCategoryId(c)}|$k',
      ];

  /// Notes as `{"<categoryId>|<id>": "text"}`.
  Map<String, String> notesToStorage() => {
        for (final c in PoiCategory.values)
          for (final e in (_notes[c] ?? const <String, String>{}).entries) '${poiUserCategoryId(c)}|${e.key}': e.value,
      };

  /// Tolerant reader (bad entries skipped; ids re-normalised, so older keys
  /// in another letter case are migrated). A POI in both [favourites] and
  /// [avoided] (never written so) stays a favourite.
  factory PoiUserData.fromStorage(List? favourites, Map? notes, [List? avoided]) {
    final d = PoiUserData();
    for (final e in avoided ?? const []) {
      final k = splitPoiKey('$e');
      if (k != null) d.setAvoided(k.$1, k.$2, true);
    }
    for (final e in favourites ?? const []) {
      final k = splitPoiKey('$e');
      if (k != null) d.setFavourite(k.$1, k.$2, true);
    }
    notes?.forEach((key, v) {
      final k = splitPoiKey('$key');
      if (k == null || v is! String) return;
      final cur = d.note(k.$1, k.$2);
      // Two keys that differ only in case: keep both texts.
      d._putNote(poiUserCategory(k.$1), normalizePoiId(k.$2), cur == null ? v.trim() : mergeNoteText(cur, v.trim()));
    });
    return d;
  }

  // ── Backup JSON (part of the activation backup, format 2 / 3) ─────────────

  /// `[{"category":"sota","id":"SP/BZ-005"}, …]`
  List<Map<String, String>> favouritesToJson() => [
        for (final c in PoiCategory.values)
          for (final k in (_fav[c] ?? const <String>{})) {'category': poiUserCategoryId(c), 'id': k},
      ];

  /// `[{"category":"playground","id":"N123"}, …]` (backup format 3).
  List<Map<String, String>> avoidedToJson() => [
        for (final c in PoiCategory.values)
          for (final k in (_avoid[c] ?? const <String>{})) {'category': poiUserCategoryId(c), 'id': k},
      ];

  /// `[{"category":"port","id":"GDANSK@54.3520,18.6466","text":"…"}, …]`
  List<Map<String, String>> notesToJson() => [
        for (final c in PoiCategory.values)
          for (final e in (_notes[c] ?? const <String, String>{}).entries)
            {'category': poiUserCategoryId(c), 'id': e.key, 'text': e.value},
      ];

  /// Reads the `favourites` / `notes` (format 2) and `avoid` (format 3)
  /// arrays of a backup. Unknown categories and malformed entries are
  /// skipped; imported notes are capped at [maxNoteLength]. A POI listed in
  /// both rating arrays stays a favourite.
  factory PoiUserData.fromJson(Object? favourites, Object? notes, [Object? avoided]) {
    final d = PoiUserData();
    if (avoided is List) {
      for (final f in avoided) {
        if (f is! Map) continue;
        final c = poiUserCategoryById('${f['category']}');
        final id = f['id'];
        if (c != null && id is String) d.setAvoided(c, id, true);
      }
    }
    if (favourites is List) {
      for (final f in favourites) {
        if (f is! Map) continue;
        final c = poiUserCategoryById('${f['category']}');
        final id = f['id'];
        if (c != null && id is String) d.setFavourite(c, id, true);
      }
    }
    if (notes is List) {
      for (final n in notes) {
        if (n is! Map) continue;
        final c = poiUserCategoryById('${n['category']}');
        final id = n['id'], text = n['text'];
        if (c == null || id is! String || text is! String) continue;
        final cur = d.note(c, id);
        if (cur == null) {
          d.setNote(c, id, text);
        } else {
          d._putNote(poiUserCategory(c), normalizePoiId(id), mergeNoteText(cur, text.trim()));
        }
      }
    }
    return d;
  }
}

/// `"<categoryId>|<id>"` → (category, raw id); null when malformed or the
/// category is unknown.
(PoiCategory, String)? splitPoiKey(String key) {
  final bar = key.indexOf('|');
  if (bar <= 0 || bar == key.length - 1) return null;
  final c = poiUserCategoryById(key.substring(0, bar));
  return c == null ? null : (c, key.substring(bar + 1));
}
