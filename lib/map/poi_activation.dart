/// Activated POIs on the map, as data handed in by the caller.
///
/// `lib/map/` never imports services: the phone and web slices pass a
/// [PoiActivation] built from `ActivationService` (its log, filter, revision).
///
/// * POIs the [ActivationFilter] hides are removed **before clustering** —
///   counts and bubbles cover only the rest. Each affected source becomes a
///   [FilteredPoiSource] with its own cluster index.
/// * Shown activated single points are marked ([ActivationMark]): a strong
///   hollow ring if activated within 12 months, a faint one if older.
///
/// [PoiActivationResolver] does this work only when the revision, filter or
/// calendar day changes (or a new source appears), never per frame.
library;

import 'dart:typed_data';

import '../models/activation_log.dart';
import '../models/poi_category.dart';
import 'poi_source.dart';

class PoiActivation {
  /// Activation dates per category / ref (matched exactly against `HamRef.ref`).
  final ActivationLog log;

  /// Which POIs are shown.
  final ActivationFilter filter;

  /// Change counter: bump it whenever [log] changes. Work is redone only when
  /// this, [filter] or [today]'s calendar day differs from the last value.
  final int revision;

  /// "Now" for the date windows (only its calendar day matters).
  final DateTime today;

  PoiActivation({required this.log, required this.filter, required this.revision, DateTime? today})
      : today = dayOf(today ?? DateTime.now());

  /// Nothing activated.
  static final none = PoiActivation(log: ActivationLog(), filter: ActivationFilter.all, revision: 0);

  @override
  bool operator ==(Object other) =>
      other is PoiActivation &&
      other.revision == revision &&
      other.filter == filter &&
      other.today == today &&
      identical(other.log, log);

  @override
  int get hashCode => Object.hash(revision, filter, today, identityHashCode(log));
}

/// One source after applying a [PoiActivation].
class ResolvedPoiSource {
  /// The source as passed to the map.
  final PoiSource base;

  /// What to cluster: [base], or [base] without its hidden rows.
  final PoiSource effective;

  /// Shown activated rows → mark, in [effective]'s row numbering; null if none.
  final Map<int, ActivationMark>? marks;

  const ResolvedPoiSource(this.base, this.effective, this.marks);
}

/// Caches [ResolvedPoiSource]s per source until the activation data changes.
///
/// Two further caches make a filter change cheap (P5): the activated rows of a
/// source (a table scan) are kept per log + revision, so switching the filter
/// does not rescan; and the filtered source of the last hidden-row set is
/// reused when the same rows are hidden again (its cluster index too).
class PoiActivationResolver {
  final _cache = <PoiSource, ResolvedPoiSource>{};
  PoiActivation? _last;
  final _rows = <PoiSource, (ActivationLog, int, Int32List)>{};
  final _filtered = <PoiSource, (Int32List, RefPoiSource)>{};

  /// How many sources were (re)computed — for tests.
  int computeCount = 0;

  /// How many times activated rows were looked up in a table — for tests.
  int rowScanCount = 0;

  List<ResolvedPoiSource> resolve(List<PoiSource> sources, PoiActivation activation) {
    if (activation != _last) {
      _cache.clear();
      _last = activation;
    }
    final out = [for (final s in sources) _cache[s] ??= _compute(s, activation)];
    if (_cache.length > sources.length) _cache.removeWhere((s, _) => !sources.contains(s));
    if (_rows.length > sources.length) _rows.removeWhere((s, _) => !sources.contains(s));
    if (_filtered.length > sources.length) _filtered.removeWhere((s, _) => !sources.contains(s));
    return out;
  }

  Int32List _activatedRows(RefPoiSource s, PoiActivation a) {
    final hit = _rows[s];
    if (hit != null && identical(hit.$1, a.log) && hit.$2 == a.revision) return hit.$3;
    rowScanCount++;
    final rows = s.activatedRows(a.log.refsFor(s.category));
    _rows[s] = (a.log, a.revision, rows);
    return rows;
  }

  RefPoiSource _without(RefPoiSource s, Int32List hidden) {
    final hit = _filtered[s];
    if (hit != null && _sameRows(hit.$1, hidden)) return hit.$2;
    final eff = withoutRows(s, hidden);
    _filtered[s] = (hidden, eff);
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
    if (s is! RefPoiSource || a.log.countFor(c) == 0) return ResolvedPoiSource(s, s, null);
    final rows = _activatedRows(s, a);
    if (rows.isEmpty) return ResolvedPoiSource(s, s, null);
    // Activated rows are few: decode their refs once to read the dates.
    final judge = ActivationJudge(a.filter, a.today);
    final hidden = <int>[];
    final shown = <int, ActivationMark>{};
    for (final r in rows) {
      final ref = s.activationKey(r);
      final last = ref == null ? null : lastActivationIgnoreCase(a.log, c, ref);
      if (last == null) continue;
      if (judge.passes(last)) {
        shown[r] = judge.mark(last);
      } else {
        hidden.add(r);
      }
    }
    if (hidden.isEmpty) return ResolvedPoiSource(s, s, shown.isEmpty ? null : shown);
    final eff = _without(s, Int32List.fromList(hidden));
    if (shown.isEmpty) return ResolvedPoiSource(s, eff, null);
    // Re-number marks into the filtered source's rows.
    final keepMarks = <int, ActivationMark>{};
    shown.forEach((row, m) {
      final i = eff.indexOfRoot(row);
      if (i != null) keepMarks[i] = m;
    });
    return ResolvedPoiSource(s, eff, keepMarks);
  }
}

/// Last activation of [ref] in [log], matching the ref as written in the table
/// or upper-cased (imports store refs upper-cased; some tables, e.g. llota,
/// have lower-case codes). The later date wins if both forms are logged.
DateTime? lastActivationIgnoreCase(ActivationLog log, PoiCategory c, String ref) {
  final exact = log.lastActivation(c, ref);
  final up = ref.toUpperCase();
  if (up == ref) return exact;
  final other = log.lastActivation(c, up);
  if (exact == null) return other;
  if (other == null) return exact;
  return other.isAfter(exact) ? other : exact;
}
