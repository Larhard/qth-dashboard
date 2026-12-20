/// The user's POI data on the map (activations, favourites), as data handed
/// in by the caller.
///
/// `lib/map/` never imports services: the phone and web slices pass a
/// [PoiActivation] built from `ActivationService` (its log, filter, user
/// data, "favourites only" flag and revision).
///
/// * POIs the [ActivationFilter] hides — and, with [PoiActivation.favouritesOnly],
///   every POI that is not a favourite — are removed **before clustering**:
///   counts and bubbles cover only the rest. Each affected source becomes a
///   [FilteredPoiSource] with its own cluster index.
/// * Shown activated single points are marked ([ActivationMark]): a strong
///   hollow ring if activated within 12 months, a faint one if older.
///   Favourites get a small star (both can apply).
///
/// [PoiActivationResolver] redoes the per-source work only when the revision,
/// filters or calendar day change (or a new source appears), never per frame;
/// the costly part — finding a source's activated / favourite rows (a table
/// scan) — only when the activation log ([PoiActivation.logRevision]) or the
/// favourites ([PoiActivation.favouritesRevision]) of that category changed,
/// not on a filter or chip change.
library;

import 'dart:typed_data';

import '../models/activation_log.dart';
import '../models/poi_user_data.dart';
import 'poi_source.dart';

class PoiActivation {
  /// Activation dates per category / ref (refs are matched ignoring letter case).
  final ActivationLog log;

  /// Which POIs are shown by activation date.
  final ActivationFilter filter;

  /// Favourites (and notes) per category.
  final PoiUserData user;

  /// Show only favourites (combined with [filter]).
  final bool favouritesOnly;

  /// Change counter: bump it whenever [log], [user] or a filter changes. The
  /// resolved sources are recomputed only when this, a filter or [today]'s
  /// calendar day differs from the last value.
  final int revision;

  /// Bumps only when [log] changes (activation dates): activated-row scans
  /// are redone only then. Defaults to [revision] (always rescan on a change).
  final int logRevision;

  /// Bumps only when the favourites in [user] change: favourite-row scans are
  /// redone only then. Defaults to [revision].
  final int favouritesRevision;

  /// "Now" for the date windows (only its calendar day matters).
  final DateTime today;

  PoiActivation({
    required this.log,
    required this.filter,
    required this.revision,
    int? logRevision,
    int? favouritesRevision,
    PoiUserData? user,
    this.favouritesOnly = false,
    DateTime? today,
  })  : user = user ?? _noUser,
        logRevision = logRevision ?? revision,
        favouritesRevision = favouritesRevision ?? revision,
        today = dayOf(today ?? DateTime.now());

  static final _noUser = PoiUserData();

  /// Nothing activated, no favourites.
  static final none = PoiActivation(log: ActivationLog(), filter: ActivationFilter.all, revision: 0);

  @override
  bool operator ==(Object other) =>
      other is PoiActivation &&
      other.revision == revision &&
      other.logRevision == logRevision &&
      other.favouritesRevision == favouritesRevision &&
      other.filter == filter &&
      other.favouritesOnly == favouritesOnly &&
      other.today == today &&
      identical(other.log, log) &&
      identical(other.user, user);

  @override
  int get hashCode =>
      Object.hash(revision, logRevision, favouritesRevision, filter, favouritesOnly, today, identityHashCode(log),
          identityHashCode(user));
}

/// One source after applying a [PoiActivation].
class ResolvedPoiSource {
  /// The source as passed to the map.
  final PoiSource base;

  /// What to cluster: [base], or [base] without its hidden rows.
  final PoiSource effective;

  /// Shown activated rows → mark, in [effective]'s row numbering; null if none.
  final Map<int, ActivationMark>? marks;

  /// Shown favourite rows, in [effective]'s row numbering; null if none.
  final Set<int>? favourites;

  const ResolvedPoiSource(this.base, this.effective, this.marks, [this.favourites]);
}

/// Caches [ResolvedPoiSource]s per source until the user data changes.
///
/// Further caches make a filter change cheap (P5, P2-4): the activated rows
/// and the favourite rows of a source (table scans) are kept per data object
/// and rescanned only when [PoiActivation.logRevision] /
/// [PoiActivation.favouritesRevision] moved AND the category's refs / ids
/// actually differ (toggling a SOTA favourite does not rescan playgrounds);
/// and the filtered source of the last kept / hidden row set is reused when
/// the same rows are filtered again (its cluster index too).
class PoiActivationResolver {
  final _cache = <PoiSource, ResolvedPoiSource>{};
  PoiActivation? _last;
  final _rows = <PoiSource, _RowsMemo>{};
  final _favRows = <PoiSource, _RowsMemo>{};
  final _filtered = <PoiSource, (bool, Int32List, PoiSource)>{};

  /// How many sources were (re)computed — for tests.
  int computeCount = 0;

  /// How many times activated / favourite rows were looked up in a table — for tests.
  int rowScanCount = 0;

  static final _noRows = Int32List(0);

  List<ResolvedPoiSource> resolve(List<PoiSource> sources, PoiActivation activation) {
    if (activation != _last) {
      _cache.clear();
      _last = activation;
    }
    final out = [for (final s in sources) _cache[s] ??= _compute(s, activation)];
    if (_cache.length > sources.length) _cache.removeWhere((s, _) => !sources.contains(s));
    if (_rows.length > sources.length) _rows.removeWhere((s, _) => !sources.contains(s));
    if (_favRows.length > sources.length) _favRows.removeWhere((s, _) => !sources.contains(s));
    if (_filtered.length > sources.length) _filtered.removeWhere((s, _) => !sources.contains(s));
    return out;
  }

  Int32List _activatedRows(PoiSource s, PoiActivation a) => _memo(_rows, s, a.log, a.logRevision,
      () => a.log.refsFor(s.category), s.activatedRows);

  Int32List _favouriteRows(PoiSource s, PoiActivation a) => _memo(_favRows, s, a.user, a.favouritesRevision,
      () => a.user.favouritesFor(s.category), s.rowsWithUserIds);

  /// Rows of [s] for the ids [ids] gives, cached per (owner, revision); on a
  /// new revision the ids are compared first and the scan reused when equal.
  Int32List _memo(Map<PoiSource, _RowsMemo> cache, PoiSource s, Object owner, int rev, Set<String> Function() ids,
      Int32List Function(Set<String>) scan) {
    final hit = cache[s];
    if (hit != null && identical(hit.owner, owner)) {
      if (hit.rev == rev) return hit.rows;
      final now = ids();
      if (now.length == hit.ids.length && hit.ids.containsAll(now)) {
        cache[s] = _RowsMemo(owner, rev, hit.ids, hit.rows);
        return hit.rows;
      }
      return _scan(cache, s, owner, rev, now, scan);
    }
    return _scan(cache, s, owner, rev, ids(), scan);
  }

  Int32List _scan(Map<PoiSource, _RowsMemo> cache, PoiSource s, Object owner, int rev, Set<String> ids,
      Int32List Function(Set<String>) scan) {
    rowScanCount++;
    final rows = scan(ids);
    cache[s] = _RowsMemo(owner, rev, Set.of(ids), rows);
    return rows;
  }

  /// [s] without [rows] ([only] = false) or with only [rows] ([only] = true).
  PoiSource _filter(PoiSource s, Int32List rows, {required bool only}) {
    final hit = _filtered[s];
    if (hit != null && hit.$1 == only && _sameRows(hit.$2, rows)) return hit.$3;
    final eff = only ? onlyRows(s, rows) : withoutRows(s, rows);
    _filtered[s] = (only, rows, eff);
    return eff;
  }

  static bool _sameRows(Int32List a, Int32List b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  ResolvedPoiSource _compute(PoiSource s, PoiActivation a) {
    computeCount++;
    final c = s.category;
    final actRows = a.log.countFor(c) == 0 ? _noRows : _activatedRows(s, a);
    final favRows = a.user.favouriteCountFor(c) == 0 ? _noRows : _favouriteRows(s, a);
    if (!a.favouritesOnly && actRows.isEmpty && favRows.isEmpty) return ResolvedPoiSource(s, s, null);
    // Activated rows are few: decode their refs once to read the dates.
    final judge = ActivationJudge(a.filter, a.today);
    final hidden = <int>[]; // ascending (actRows is)
    final shown = <int, ActivationMark>{};
    for (final r in actRows) {
      final ref = s.activationKey(r);
      final last = ref == null ? null : a.log.lastActivation(c, ref);
      if (last == null) continue;
      if (judge.passes(last)) {
        shown[r] = judge.mark(last);
      } else {
        hidden.add(r);
      }
    }
    final PoiSource eff;
    if (a.favouritesOnly) {
      final hiddenSet = hidden.toSet();
      eff = _filter(s, Int32List.fromList([for (final r in favRows) if (!hiddenSet.contains(r)) r]), only: true);
    } else {
      eff = hidden.isEmpty ? s : _filter(s, Int32List.fromList(hidden), only: false);
    }
    if (identical(eff, s)) {
      return ResolvedPoiSource(s, s, shown.isEmpty ? null : shown, favRows.isEmpty ? null : favRows.toSet());
    }
    // Re-number marks into the filtered source's rows.
    final keepMarks = <int, ActivationMark>{};
    shown.forEach((row, m) {
      final i = eff.indexOfRoot(row);
      if (i != null) keepMarks[i] = m;
    });
    final keepFavs = <int>{};
    for (final row in favRows) {
      final i = eff.indexOfRoot(row);
      if (i != null) keepFavs.add(i);
    }
    return ResolvedPoiSource(
        s, eff, keepMarks.isEmpty ? null : keepMarks, keepFavs.isEmpty ? null : keepFavs);
  }
}

/// A cached row lookup: whose data ([owner]: the log / user data), at which
/// data revision, for which ids, and the rows found.
class _RowsMemo {
  final Object owner;
  final int rev;
  final Set<String> ids;
  final Int32List rows;
  const _RowsMemo(this.owner, this.rev, this.ids, this.rows);
}
