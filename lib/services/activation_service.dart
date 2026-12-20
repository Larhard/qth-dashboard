import 'package:flutter/foundation.dart';
import 'package:get_storage/get_storage.dart';

import '../models/activation_log.dart';
import '../models/poi_category.dart';
import '../models/poi_user_data.dart';

/// The user's per-device POI data: which POIs they activated and when,
/// ratings (favourite / avoid), notes — and which POIs lists / maps show
/// (activation "Show" filter, rating filter All / Default / Favourites).
///
/// Web-safe (GetStorage only: app storage on the phone, localStorage per
/// browser on the web planner — no database). POIs are identified by their
/// normalised id ([poiRefId] for references — letter case does not matter —,
/// [poiPlaceId] for cities / ports / other places). The logic lives in the
/// pure [ActivationLog] / [ActivationFilter] / [PoiUserData]; this class only
/// persists it. Lookups are O(1); every change is one write, no timers.
/// [revision] bumps on any change (dates, favourites, notes or filters) so
/// maps and lists redo work only then.
///
/// Storage keys (one family): [activationsKey], [filterKey],
/// [favouritesKey], [avoidKey], [notesKey], [ratingFilterKey] (replaces the
/// older bool [favouritesOnlyKey], read once), [showRestrictedKey].
class ActivationService {
  ActivationService._();
  static final instance = ActivationService._();

  static final _store = GetStorage();

  /// Map "<categoryId>|<ref>" → list of "yyyy-mm-dd".
  static const activationsKey = 'activations';
  static const filterKey = 'activation_filter';

  /// List of "<categoryId>|<id>".
  static const favouritesKey = 'poi_favourites';

  /// List of "<categoryId>|<id>" rated "avoid".
  static const avoidKey = 'poi_avoid';

  /// Map "<categoryId>|<id>" → note text.
  static const notesKey = 'poi_notes';

  /// [PoiRatingFilter.id].
  static const ratingFilterKey = 'poi_rating_filter';

  /// Legacy bool ("★ Favourites only"); migrated to [ratingFilterKey] once
  /// (true → Favourites, else Default) and removed.
  static const favouritesOnlyKey = 'poi_favourites_only';

  /// bool: show playgrounds with restricted access (private, customers…).
  static const showRestrictedKey = 'poi_show_restricted_playgrounds';

  ActivationLog _log = ActivationLog();
  ActivationFilter _filter = ActivationFilter.all;
  PoiUserData _user = PoiUserData();
  PoiRatingFilter _ratingFilter = PoiRatingFilter.normal;
  bool _showRestricted = false;

  /// Bumps on any change (activation dates, ratings, notes or a filter).
  final ValueNotifier<int> revision = ValueNotifier<int>(0);

  /// Data-only change counters (no notifier; read alongside [revision]):
  /// [logRevision] bumps only when activation dates change,
  /// [favouritesRevision] only when ratings (favourites or avoided) change.
  /// Maps key their table
  /// scans on these, so a filter or chip tap (which bumps [revision] only)
  /// never rescans a table (P2-4).
  int get logRevision => _logRev;
  int get favouritesRevision => _favRev;
  int _logRev = 0, _favRev = 0;

  /// Reads the persisted state. Call once at startup after `GetStorage.init()`.
  /// Keys stored before ref normalisation (other letter case) are merged and
  /// written back once.
  void init() {
    final raw = _store.read<Map>(activationsKey);
    _log = ActivationLog.fromStorage(raw);
    if (_log.needsRewrite(raw)) _store.write(activationsKey, _log.toStorage());
    _filter = ActivationFilter.byId(_store.read<String>(filterKey));
    final rawFav = _store.read<List>(favouritesKey);
    final rawNotes = _store.read<Map>(notesKey);
    final rawAvoid = _store.read<List>(avoidKey);
    _user = PoiUserData.fromStorage(rawFav, rawNotes, rawAvoid);
    if (rawFav != null && !_sameList(rawFav, _user.favouritesToStorage())) {
      _store.write(favouritesKey, _user.favouritesToStorage());
    }
    if (rawAvoid != null && !_sameList(rawAvoid, _user.avoidedToStorage())) {
      _store.write(avoidKey, _user.avoidedToStorage());
    }
    if (rawNotes != null && !_sameKeys(rawNotes, _user.notesToStorage())) {
      _store.write(notesKey, _user.notesToStorage());
    }
    final storedMode = _store.read<String>(ratingFilterKey);
    if (storedMode != null) {
      _ratingFilter = PoiRatingFilter.byId(storedMode);
    } else {
      // One-time migration of the older "Favourites only" bool.
      final legacy = _store.read<bool>(favouritesOnlyKey);
      _ratingFilter = legacy == true ? PoiRatingFilter.favourites : PoiRatingFilter.normal;
      if (legacy != null) {
        _store.write(ratingFilterKey, _ratingFilter.id);
        _store.remove(favouritesOnlyKey);
      }
    }
    _showRestricted = _store.read<bool>(showRestrictedKey) ?? false;
    _logRev++;
    _favRev++;
    revision.value++;
  }

  static bool _sameList(List a, List<String> b) {
    if (a.length != b.length) return false;
    final s = b.toSet();
    return a.every((e) => s.contains('$e'));
  }

  static bool _sameKeys(Map a, Map<String, String> b) =>
      a.length == b.length && a.keys.every((k) => b.containsKey('$k'));

  /// The live log (read-only use: maps / lists pass it on; mutate via this service).
  ActivationLog get log => _log;

  bool isActivated(PoiCategory c, String ref) => _log.isActivated(c, ref);
  List<DateTime> datesFor(PoiCategory c, String ref) => _log.datesFor(c, ref);
  DateTime? lastActivation(PoiCategory c, String ref) => _log.lastActivation(c, ref);
  Set<String> refsFor(PoiCategory c) => _log.refsFor(c);

  /// Style for a list row / map dot (recent / old / none) as of [today] (default now).
  ActivationMark markFor(PoiCategory c, String ref, {DateTime? today}) =>
      ActivationMark.of(_log.lastActivation(c, ref), today ?? DateTime.now());

  /// Refs of [c] the current [filter] hides as of [today] (default now).
  Set<String> hiddenRefs(PoiCategory c, {DateTime? today}) =>
      _log.hiddenRefs(c, _filter, today ?? DateTime.now());

  Future<void> addActivation(PoiCategory c, String ref, DateTime date) async {
    if (_log.add(c, ref, date)) await _changed();
  }

  Future<void> removeActivation(PoiCategory c, String ref, DateTime date) async {
    if (_log.remove(c, ref, date)) await _changed();
  }

  Future<void> clearActivations(PoiCategory c, String ref) async {
    if (_log.clear(c, ref)) await _changed();
  }

  /// Adds every activation of [other] (import); returns how many days were new.
  Future<int> merge(ActivationLog other) async {
    final n = _log.merge(other);
    if (n > 0) await _changed();
    return n;
  }

  /// Adds [other]'s ratings and notes (import; never deletes, stored ratings
  /// win a conflict — see [PoiUserData.merge]).
  Future<PoiUserMergeStats> mergeUserData(PoiUserData other) async {
    final st = _user.merge(other);
    if (st.favouritesAdded + st.avoidedAdded > 0) await _userChanged(favourites: true);
    if (st.notesAdded + st.notesChanged > 0) await _userChanged(notes: true);
    return st;
  }

  /// Forgets every activation of every reference (Settings → Clear all).
  Future<void> clearAll() async {
    if (_log.clearAll()) await _changed();
  }

  Future<void> _changed() async {
    _logRev++;
    revision.value++;
    await _store.write(activationsKey, _log.toStorage());
  }

  // ── Favourites and notes ─────────────────────────────────────────────────

  /// Live favourites / notes (read-only use; mutate via this service).
  PoiUserData get user => _user;

  /// [id]: [poiRefId] / the reference code, or [poiPlaceId] (`PoiHit.userId`).
  bool isFavourite(PoiCategory c, String id) => _user.isFavourite(c, id);
  bool isAvoided(PoiCategory c, String id) => _user.isAvoided(c, id);
  PoiRating ratingFor(PoiCategory c, String id) => _user.rating(c, id);

  /// Sets the rating (favourite and avoid exclude each other).
  Future<void> setRating(PoiCategory c, String id, PoiRating r) async {
    if (_user.setRating(c, id, r)) await _userChanged(favourites: true);
  }

  Future<void> setFavourite(PoiCategory c, String id, bool on) async {
    if (_user.setFavourite(c, id, on)) await _userChanged(favourites: true);
  }

  Future<void> setAvoided(PoiCategory c, String id, bool on) async {
    if (_user.setAvoided(c, id, on)) await _userChanged(favourites: true);
  }

  /// Ids of [c] the rating filter hides from the nearest-POI lookups
  /// (dashboard, Nearby list): the avoided ones unless [ratingFilter] is
  /// [PoiRatingFilter.all]. Empty set otherwise (no allocation).
  Set<String> ratingHiddenIds(PoiCategory c) =>
      _ratingFilter.hidesAvoided ? _user.avoidedFor(c) : const <String>{};

  /// Favourite ids of [c] when [ratingFilter] is [PoiRatingFilter.favourites]
  /// (only those are shown), else null (no restriction).
  Set<String>? ratingOnlyIds(PoiCategory c) =>
      _ratingFilter == PoiRatingFilter.favourites ? _user.favouritesFor(c) : null;

  String? noteFor(PoiCategory c, String id) => _user.note(c, id);

  /// Sets the note (trimmed, max [PoiUserData.noteLimitFor] the current note); empty deletes it.
  Future<void> setNote(PoiCategory c, String id, String text) async {
    if (_user.setNote(c, id, text)) await _userChanged(notes: true);
  }

  Future<void> _userChanged({bool favourites = false, bool notes = false}) async {
    if (favourites) _favRev++;
    revision.value++;
    if (favourites) {
      await _store.write(favouritesKey, _user.favouritesToStorage());
      await _store.write(avoidKey, _user.avoidedToStorage());
    }
    if (notes) await _store.write(notesKey, _user.notesToStorage());
  }

  /// Rating filter: All (avoided POIs shown, marked) / Default (avoided
  /// hidden) / Favourites (only favourites); combined with [filter]. Shared
  /// by the map, the Nearby list, the dashboard and the planner. Persisted.
  PoiRatingFilter get ratingFilter => _ratingFilter;

  /// Only favourites are shown ([PoiRatingFilter.favourites]).
  bool get favouritesOnly => _ratingFilter == PoiRatingFilter.favourites;

  Future<void> setRatingFilter(PoiRatingFilter f) async {
    if (f == _ratingFilter) return;
    _ratingFilter = f;
    revision.value++;
    await _store.write(ratingFilterKey, f.id);
  }

  /// Show playgrounds with restricted access (`access=private`, customers
  /// only, residents…). Hidden by default; persisted; shared by the map,
  /// the Nearby list and the planner (per device / browser).
  bool get showRestricted => _showRestricted;

  Future<void> setShowRestricted(bool on) async {
    if (on == _showRestricted) return;
    _showRestricted = on;
    revision.value++;
    await _store.write(showRestrictedKey, on);
  }

  /// The JSON backup (format 3): activations, ratings and notes.
  String encodeBackup() => _log.encode(user: _user);

  /// Which POIs lists and maps show.
  ActivationFilter get filter => _filter;

  Future<void> setFilter(ActivationFilter f) async {
    if (f == _filter) return;
    _filter = f;
    revision.value++;
    await _store.write(filterKey, f.id);
  }
}
