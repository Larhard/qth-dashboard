/// The user's own data about POIs besides activations: favourites (no date)
/// and free-text notes. Pure Dart (no Flutter) — shared by the app service,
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

String _coord(double v) {
  final s = v.toStringAsFixed(4);
  return s == '-0.0000' ? '0.0000' : s;
}

/// What merging an imported [PoiUserData] changes (preview and result).
class PoiUserMergeStats {
  /// Favourites not stored yet.
  final int favouritesAdded;

  /// Notes for POIs that had none.
  final int notesAdded;

  /// Existing notes that change (the imported text is appended or replaces
  /// a shorter version of itself — see [PoiUserData.mergeNoteText]).
  final int notesChanged;

  const PoiUserMergeStats(this.favouritesAdded, this.notesAdded, this.notesChanged);

  bool get isEmpty => favouritesAdded == 0 && notesAdded == 0 && notesChanged == 0;

  @override
  String toString() => 'PoiUserMergeStats(+$favouritesAdded fav, +$notesAdded notes, ~$notesChanged notes)';
}

/// Favourites and notes per category, keyed by normalised POI id.
class PoiUserData {
  final Map<PoiCategory, Set<String>> _fav = {};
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

  bool get isEmpty => _fav.isEmpty && _notes.isEmpty;

  int get favouriteCount => _fav.values.fold(0, (n, s) => n + s.length);
  int get noteCount => _notes.values.fold(0, (n, m) => n + m.length);

  // ── Favourites ────────────────────────────────────────────────────────────

  bool isFavourite(PoiCategory c, String id) => _fav[poiUserCategory(c)]?.contains(normalizePoiId(id)) ?? false;

  /// Favourite ids of [c] (normalised; unmodifiable; empty when none).
  Set<String> favouritesFor(PoiCategory c) {
    final s = _fav[poiUserCategory(c)];
    return s == null ? const <String>{} : Set.unmodifiable(s);
  }

  int favouriteCountFor(PoiCategory c) => _fav[poiUserCategory(c)]?.length ?? 0;

  /// Sets / clears a favourite; false if nothing changed.
  bool setFavourite(PoiCategory c, String id, bool on) {
    c = poiUserCategory(c);
    final k = normalizePoiId(id);
    if (k.isEmpty) return false;
    if (on) return (_fav[c] ??= <String>{}).add(k);
    final s = _fav[c];
    if (s == null || !s.remove(k)) return false;
    if (s.isEmpty) _fav.remove(c);
    return true;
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

  /// Adds [other]'s favourites (union) and notes ([mergeNoteText] on a
  /// conflict). Never deletes.
  PoiUserMergeStats merge(PoiUserData other) => _merge(other, apply: true);

  PoiUserMergeStats _merge(PoiUserData other, {required bool apply}) {
    var fav = 0, added = 0, changed = 0;
    other._fav.forEach((c, ids) {
      for (final k in ids) {
        if (_fav[c]?.contains(k) ?? false) continue;
        fav++;
        if (apply) (_fav[c] ??= <String>{}).add(k);
      }
    });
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
    return PoiUserMergeStats(fav, added, changed);
  }

  // ── Storage ───────────────────────────────────────────────────────────────

  /// Favourites as `["<categoryId>|<id>", …]`.
  List<String> favouritesToStorage() => [
        for (final c in PoiCategory.values)
          for (final k in (_fav[c] ?? const <String>{})) '${poiUserCategoryId(c)}|$k',
      ];

  /// Notes as `{"<categoryId>|<id>": "text"}`.
  Map<String, String> notesToStorage() => {
        for (final c in PoiCategory.values)
          for (final e in (_notes[c] ?? const <String, String>{}).entries) '${poiUserCategoryId(c)}|${e.key}': e.value,
      };

  /// Tolerant reader (bad entries skipped; ids re-normalised, so older keys
  /// in another letter case are migrated).
  factory PoiUserData.fromStorage(List? favourites, Map? notes) {
    final d = PoiUserData();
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

  // ── Backup JSON (part of the activation backup, format 2) ─────────────────

  /// `[{"category":"sota","id":"SP/BZ-005"}, …]`
  List<Map<String, String>> favouritesToJson() => [
        for (final c in PoiCategory.values)
          for (final k in (_fav[c] ?? const <String>{})) {'category': poiUserCategoryId(c), 'id': k},
      ];

  /// `[{"category":"port","id":"GDANSK@54.3520,18.6466","text":"…"}, …]`
  List<Map<String, String>> notesToJson() => [
        for (final c in PoiCategory.values)
          for (final e in (_notes[c] ?? const <String, String>{}).entries)
            {'category': poiUserCategoryId(c), 'id': e.key, 'text': e.value},
      ];

  /// Reads the `favourites` / `notes` arrays of a backup. Unknown categories
  /// and malformed entries are skipped; imported notes are capped at
  /// [maxNoteLength].
  factory PoiUserData.fromJson(Object? favourites, Object? notes) {
    final d = PoiUserData();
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
