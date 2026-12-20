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
class PoiActivationResolver {
  final _cache = <PoiSource, ResolvedPoiSource>{};
  PoiActivation? _last;

  /// How many sources were (re)computed — for tests.
  int computeCount = 0;

  List<ResolvedPoiSource> resolve(List<PoiSource> sources, PoiActivation activation) {
    if (activation != _last) {
      _cache.clear();
      _last = activation;
    }
    final out = [for (final s in sources) _cache[s] ??= _compute(s, activation)];
    if (_cache.length > sources.length) _cache.removeWhere((s, _) => !sources.contains(s));
    return out;
  }

  ResolvedPoiSource _compute(PoiSource s, PoiActivation a) {
    computeCount++;
    final c = s.category;
    if (s is! RefPoiSource || a.log.countFor(c) == 0) return ResolvedPoiSource(s, s, null);
    final rows = s.activatedRows(a.log.refsFor(c));
    if (rows.isEmpty) return ResolvedPoiSource(s, s, null);
    // Activated rows are few: decode their refs once to read the dates.
    final judge = ActivationJudge(a.filter, a.today);
    final hidden = <int>[];
    final shown = <int, ActivationMark>{};
    for (final r in rows) {
      final ref = s.activationKey(r);
      final last = ref == null ? null : a.log.lastActivation(c, ref);
      if (last == null) continue;
      if (judge.passes(last)) {
        shown[r] = judge.mark(last);
      } else {
        hidden.add(r);
      }
    }
    if (hidden.isEmpty) return ResolvedPoiSource(s, s, shown.isEmpty ? null : shown);
    final eff = withoutRows(s, Int32List.fromList(hidden));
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
