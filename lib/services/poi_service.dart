import 'dart:typed_data';

import 'package:get_storage/get_storage.dart';

import '../models/poi_category.dart';
import '../models/city.dart';
import '../models/poi_hit.dart';
import '../models/ham_ref.dart';
import '../models/poi_user_data.dart';
import '../refdata/playgrounds.dart' show restrictedPlaygroundRows;
import '../refdata/ref_table.dart';
import 'activation_service.dart';
import 'city_service.dart';
import 'reference_service.dart';

/// Which nearby-POI categories exist, which the user enabled, which one the
/// dashboard shows, and nearest / k-nearest lookups across all of them.
///
/// Cities and ports keep living in [CityService]; amateur-radio references in
/// [ReferenceService]. This is the single facade the UI talks to.
class PoiService {
  PoiService._();
  static final instance = PoiService._();

  static final _store = GetStorage();
  // Stores the DISABLED set, so categories added in a later version start enabled.
  static const _disabledKey = 'poi_disabled';
  static const _currentKey = 'poi_current';
  static const _listKey = 'poi_list_selection';
  static const _secondOnKey = 'poi_second_on';
  static const _secondKey = 'poi_second';

  static CityMode? cityModeOf(PoiCategory c) => switch (c) {
        PoiCategory.cityLarge => CityMode.large,
        PoiCategory.cityRegional => CityMode.precise,
        PoiCategory.cityLocal => CityMode.detailed,
        PoiCategory.port => CityMode.port,
        _ => null,
      };

  late Set<PoiCategory> _enabled;
  late PoiCategory _current;
  bool _secondOn = false;
  PoiCategory? _second;

  void init() {
    final disabled = {...?_store.read<List>(_disabledKey)?.map((e) => '$e')};
    // Default: everything (that has data) is on.
    _enabled = {for (final c in PoiCategory.values) if (!disabled.contains(c.id)) c};

    final cur = PoiCategory.byId(_store.read<String>(_currentKey) ?? '');
    _current = cur ??
        // First run after the upgrade: carry over the old city-tier choice.
        switch (CityService.instance.mode) {
          CityMode.large => PoiCategory.cityLarge,
          CityMode.precise => PoiCategory.cityRegional,
          CityMode.detailed => PoiCategory.cityLocal,
          CityMode.port => PoiCategory.port,
        };
    _secondOn = _store.read<bool>(_secondOnKey) ?? false;
    _second = PoiCategory.byId(_store.read<String>(_secondKey) ?? '');
    // Warm up the shown categories so the dashboard isn't empty on start.
    if (_current.hasRefTable) ReferenceService.instance.load(_current);
    if (secondOrNull case final s? when s.hasRefTable) ReferenceService.instance.load(s);
    // Phone: only the shown category's city / port list loads now (in the
    // background); a finished list refreshes the dashboard and lists like a
    // finished reference table does. The other lists load on demand — the
    // map / Nearby await [CityService.ensureMode], cycling starts the load —
    // so start-up does not parse (~1 s CPU, ~100 MB) lists nobody looks at.
    final cs = CityService.instance;
    cs.revision.removeListener(_cityListLoaded);
    cs.revision.addListener(_cityListLoaded);
    if (cityModeOf(_current) case final m?) cs.preload([m]);
    if (secondOrNull case final s?) {
      if (cityModeOf(s) case final m?) cs.preload([m]);
    }
  }

  static void _cityListLoaded() => ReferenceService.instance.revision.value++;

  // ── Availability ───────────────────────────────────────────────────────────

  /// True when the category has data in this build (or was downloaded).
  bool hasData(PoiCategory c) {
    final mode = cityModeOf(c);
    if (mode != null) return CityService.instance.hasModeData(mode);
    return ReferenceService.instance.hasData(c);
  }

  bool isEnabled(PoiCategory c) => _enabled.contains(c);

  Future<void> setEnabled(PoiCategory c, bool on) async {
    on ? _enabled.add(c) : _enabled.remove(c);
    await _store.write(_disabledKey, [for (final e in PoiCategory.values) if (!_enabled.contains(e)) e.id]);
    if (!on && c.hasRefTable && !dashboardCategories.contains(c)) ReferenceService.instance.unload(c);
    if (!on && c == _current) _current = current; // re-snap via getter
    ReferenceService.instance.revision.value++; // let listeners refresh
  }

  /// Enabled categories that have data, in a stable order. These are what the
  /// dashboard cycles through.
  List<PoiCategory> get active =>
      [for (final c in PoiCategory.values) if (_enabled.contains(c) && hasData(c)) c];

  /// The category the dashboard shows; snaps to the first active one if the
  /// saved choice was disabled or has no data. Null if nothing is active.
  PoiCategory? get currentOrNull {
    final a = active;
    if (a.isEmpty) return null;
    if (!a.contains(_current)) _current = a.first;
    return _current;
  }

  PoiCategory get current => currentOrNull ?? PoiCategory.cityLarge;

  /// Long-press on the POI section: next active category.
  PoiCategory? cycle() {
    final next = nextActive(active, _current);
    if (next == null) return null;
    _current = next;
    _store.write(_currentKey, next.id);
    _shown(next);
    return next;
  }

  /// [c] became shown on the dashboard: free the tables cycled away from (the
  /// dashboard's categories stay), start loading [c] (background).
  void _shown(PoiCategory c) {
    ReferenceService.instance.retainOnly(dashboardCategories);
    if (c.hasRefTable) ReferenceService.instance.load(c);
    // A city / port list not loaded yet starts loading now (background).
    if (cityModeOf(c) case final m?) CityService.instance.preload([m]);
  }

  // ── Second dashboard row ───────────────────────────────────────────────────
  // An optional second POI row (Settings → Dashboard, default off): e.g. the
  // nearest town for "where am I" plus the nearest POTA park for a detour.
  // It shows another category than the first row; long-press cycles it
  // through ALL active categories on its own — independent of the first row
  // (both may show the same category).

  bool get secondEnabled => _secondOn;

  Future<void> setSecondEnabled(bool on) async {
    _secondOn = on;
    await _store.write(_secondOnKey, on);
    if (on) {
      if (secondOrNull case final s?) _shown(s);
    } else {
      ReferenceService.instance.retainOnly(dashboardCategories);
    }
    ReferenceService.instance.revision.value++; // let the dashboard refresh
  }

  /// The second row's category ([secondOf]): null when the row is off or
  /// nothing is active.
  PoiCategory? get secondOrNull => _secondOn ? secondOf(active, currentOrNull, _second) : null;

  /// Pure rule of [secondOrNull] (unit-tested). The rows are independent
  /// (user decision 2026-12-26): [saved] whenever it is active — even when the
  /// first row shows it too. Not chosen yet / no longer active: the first
  /// active category other than [current] (else [current]); null when
  /// nothing is active.
  static PoiCategory? secondOf(List<PoiCategory> active, PoiCategory? current, PoiCategory? saved) {
    if (active.isEmpty) return null;
    if (saved != null && active.contains(saved)) return saved;
    return active.firstWhere((c) => c != current, orElse: () => active.first);
  }

  /// Long-press on the second row: its next active category (the first row's
  /// included). Null when the row is off or fewer than two are active.
  PoiCategory? cycleSecond() {
    if (!_secondOn) return null;
    // Every active category, the first row's included (independent rows).
    final a = active;
    final from = secondOrNull;
    if (a.length < 2 || from == null) return null;
    final next = nextActive(a, from)!;
    _second = next;
    _store.write(_secondKey, next.id);
    _shown(next);
    return next;
  }

  /// The categories the dashboard shows (their tables stay loaded).
  Set<PoiCategory> get dashboardCategories => {current, if (secondOrNull case final s?) s};

  /// Pure cycling rule (unit-tested): the entry after [current] in [active],
  /// wrapping; the first entry if [current] isn't active.
  static PoiCategory? nextActive(List<PoiCategory> active, PoiCategory current) {
    if (active.isEmpty) return null;
    final i = active.indexOf(current);
    return active[(i + 1) % active.length]; // i == -1 → first
  }

  // ── Lookups ──────────────────────────────────────────────────────────────

  /// Nearest POI of the current category. Null while a reference table is still
  /// loading (the load is started here; [ReferenceService.revision] fires when
  /// it's ready) or when nothing is active.
  PoiHit? nearest(double lat, double lon) {
    final c = currentOrNull;
    if (c == null) return null;
    return nearestIn(c, lat, lon);
  }

  /// Nearest POI of the second row's category ([secondOrNull]); null when the
  /// row is off, nothing else is active, or its table is still loading.
  PoiHit? nearestSecond(double lat, double lon) {
    final c = secondOrNull;
    return c == null ? null : nearestIn(c, lat, lon);
  }

  /// Nearest POI of [c] the rating filter shows ([ActivationService.ratingFilter]:
  /// avoided POIs are skipped unless "All"; with "Favourites" only the
  /// nearest favourite, however far, or null when there is none).
  PoiHit? nearestIn(PoiCategory c, double lat, double lon) {
    final act = ActivationService.instance;
    final hide = act.ratingHiddenIds(c);
    final only = act.ratingOnlyIds(c);
    final mode = cityModeOf(c);
    if (mode != null) {
      // Phone: the list is not loaded yet → nothing (like a reference table
      // still loading), never a coarser list's place shown as this category
      // (§5.4). The load starts here; CityService.revision fires when done.
      final cs = CityService.instance;
      if (!cs.availableModes.contains(mode)) {
        cs.preload([mode]);
        return null;
      }
      if (only != null) {
        final r = nearestOfIds(c, CityService.instance.allForMode(mode), only, lat, lon, 1);
        return r.isEmpty ? null : r.first;
      }
      if (hide.isNotEmpty) {
        final r = nearestCities(c, mode, lat, lon, 1, exclude: hide);
        return r.isEmpty ? null : r.first;
      }
      final nc = CityService.instance.nearestForMode(lat, lon, mode);
      return nc == null ? null : PoiHit.city(c, nc.city, lat, lon, distKm: nc.distKm);
    }
    final t = ReferenceService.instance.table(c);
    if (t == null) {
      ReferenceService.instance.load(c);
      return null;
    }
    final skipRestricted = c == PoiCategory.playground && !act.showRestricted;
    if (skipRestricted || only != null || hide.isNotEmpty) {
      // Restricted (private) playgrounds stay hidden here too.
      final r = nearestRefs(c, t, lat, lon, 1,
          exclude: hide, only: only, skipRows: skipRestricted ? restrictedPlaygroundRows(t) : null);
      return r.isEmpty ? null : r.first;
    }
    final h = t.nearest(lat, lon);
    return h == null ? null : PoiHit.ref(c, t.row(h.index), lat, lon, distKm: h.distKm);
  }

  /// Merged list of the nearest POIs across [cats], nearest first. Loads any
  /// reference tables that aren't in memory yet. [excludeRefs] (e.g.
  /// `ActivationService.instance.hiddenRefs`; normalised ids, see
  /// [poiRefId]) gives refs to skip per category; they are skipped BEFORE
  /// taking the [perCategory] nearest, so each category still contributes up
  /// to [perCategory] items. [excludeIds] (the rating filter's avoided POIs,
  /// `ActivationService.ratingHiddenIds`; normalised POI ids of any kind,
  /// places too) are skipped the same way. [onlyIds] ("Favourites only":
  /// normalised POI ids per category) keeps only those POIs, however far
  /// away. Playgrounds with restricted access are skipped unless
  /// [showRestricted].
  Future<List<PoiHit>> nearby(double lat, double lon, Iterable<PoiCategory> cats,
      {required int perCategory,
      required int maxItems,
      Set<String> Function(PoiCategory c)? excludeRefs,
      Set<String> Function(PoiCategory c)? excludeIds,
      Set<String> Function(PoiCategory c)? onlyIds,
      bool showRestricted = false}) async {
    final out = <PoiHit>[];
    for (final c in cats) {
      final only = onlyIds?.call(c);
      if (only != null && only.isEmpty) continue;
      final skipIds = excludeIds?.call(c) ?? const <String>{};
      final mode = cityModeOf(c);
      if (mode != null) {
        await CityService.instance.ensureMode(mode); // phone: a list not loaded yet
        if (only != null) {
          out.addAll(nearestOfIds(c, CityService.instance.allForMode(mode), only.difference(skipIds), lat, lon,
              perCategory));
          continue;
        }
        out.addAll(nearestCities(c, mode, lat, lon, perCategory, exclude: skipIds));
        continue;
      }
      final t = await ReferenceService.instance.load(c);
      if (t == null) continue;
      final byDate = excludeRefs?.call(c) ?? const <String>{};
      out.addAll(nearestRefs(c, t, lat, lon, perCategory,
          exclude: skipIds.isEmpty ? byDate : (byDate.isEmpty ? skipIds : byDate.union(skipIds)),
          only: only,
          skipRows: c == PoiCategory.playground && !showRestricted ? restrictedPlaygroundRows(t) : null));
    }
    out.sort((a, b) => a.distKm.compareTo(b.distKm));
    return out.length > maxItems ? out.sublist(0, maxItems) : out;
  }

  /// The [k] references of [t] nearest to ([lat], [lon]) whose code is not in
  /// [exclude] (normalised ids — letter case does not matter), nearest first
  /// (over-fetches by `exclude.length`, so exactly [k] are returned whenever
  /// the table has that many others). With [only] (normalised ids), just
  /// those references are considered.
  /// [skipRows] (row indices, ascending — the restricted playgrounds of
  /// `restrictedPlaygroundRows`) are left out inside the grid search itself,
  /// so nothing is decoded or searched twice. [skip] drops rows by content
  /// instead (decodes every candidate; the search widens until [k] are found
  /// or the table is exhausted) — for callers without precomputed rows.
  static List<PoiHit> nearestRefs(PoiCategory c, RefTable t, double lat, double lon, int k,
      {Set<String> exclude = const {}, Set<String>? only, bool Function(HamRef row)? skip, Int32List? skipRows}) {
    final out = <PoiHit>[];
    if (only != null) {
      for (final r in t.rowsWithRefsIgnoreCase(only)) {
        if (skipRows != null && _sortedHas(skipRows, r)) continue;
        final row = t.row(r);
        if (skip != null && skip(row)) continue;
        if (!exclude.contains(poiRefId(row.ref))) out.add(PoiHit.ref(c, row, lat, lon));
      }
      out.sort((a, b) => a.distKm.compareTo(b.distKm));
      return out.length > k ? out.sublist(0, k) : out;
    }
    var want = k + exclude.length;
    while (true) {
      out.clear();
      final near = t.nearestK(lat, lon, want, skipRows: skipRows);
      for (final h in near) {
        final row = t.row(h.index);
        if (exclude.contains(poiRefId(row.ref))) continue;
        if (skip != null && skip(row)) continue;
        out.add(PoiHit.ref(c, row, lat, lon, distKm: h.distKm));
        if (out.length == k) break;
      }
      // Enough found, or the whole table looked at.
      if (out.length >= k || near.length < want || skip == null) return out;
      want *= 2;
    }
  }

  /// Binary search in ascending [rows].
  static bool _sortedHas(Int32List rows, int v) {
    var lo = 0, hi = rows.length - 1;
    while (lo <= hi) {
      final m = (lo + hi) >> 1;
      if (rows[m] == v) return true;
      rows[m] < v ? lo = m + 1 : hi = m - 1;
    }
    return false;
  }

  /// The [k] places of [mode] nearest to ([lat], [lon]) whose [poiPlaceId]
  /// is not in [exclude] (over-fetches by `exclude.length`; the ids of the
  /// few fetched places only are computed).
  static List<PoiHit> nearestCities(PoiCategory c, CityMode mode, double lat, double lon, int k,
      {Set<String> exclude = const {}}) {
    final out = <PoiHit>[];
    for (final nc in CityService.instance.nearestKForMode(lat, lon, mode, k + exclude.length)) {
      if (exclude.isNotEmpty && exclude.contains(poiPlaceId(nc.city.name, nc.city.lat, nc.city.lon))) continue;
      out.add(PoiHit.city(c, nc.city, lat, lon, distKm: nc.distKm));
      if (out.length == k) break;
    }
    return out;
  }

  static final _placeIds = Expando<Map<String, City>>('poiPlaceIds');

  /// The [k] places of [all] whose [poiPlaceId] is in [ids], nearest first.
  /// The id map is built once per list (only when favourites are filtered).
  static List<PoiHit> nearestOfIds(
      PoiCategory c, List<City> all, Set<String> ids, double lat, double lon, int k) {
    final byId = _placeIds[all] ??= {for (final x in all) poiPlaceId(x.name, x.lat, x.lon): x};
    final out = [
      for (final id in ids)
        if (byId[id] case final city?) PoiHit.city(c, city, lat, lon),
    ]..sort((a, b) => a.distKm.compareTo(b.distKm));
    return out.length > k ? out.sublist(0, k) : out;
  }

  // ── List-view filter (persisted separately from the dashboard selection) ──

  Set<PoiCategory> get listSelection {
    final saved = _store.read<List>(_listKey);
    if (saved == null) return defaultListSelection;
    return saved.map((e) => PoiCategory.byId('$e')).whereType<PoiCategory>().toSet();
  }

  /// Map / Nearby selection before the user picks one: every active
  /// category but the playgrounds (> 1 M rows, ~110 MB with their map index
  /// — a 2 GB phone ran out of memory on the first map open, 2026-12-26);
  /// they load only when chosen. All active when that leaves nothing.
  Set<PoiCategory> get defaultListSelection {
    final d = {...active}..remove(PoiCategory.playground);
    return d.isEmpty ? active.toSet() : d;
  }

  Future<void> setListSelection(Set<PoiCategory> s) =>
      _store.write(_listKey, [for (final c in PoiCategory.values) if (s.contains(c)) c.id]);
}
