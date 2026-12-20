/// Activation history of POIs (program references) and the list / map filter
/// over it. Pure Dart (no Flutter) — reused by the app service, the map, the
/// web planner and later import / export tools.
///
/// Dates are local calendar days (`yyyy-mm-dd`, no time, no zone): the day the
/// operator activated the reference, as they would log it.
library;

import 'dart:convert';

import 'poi_category.dart';
import 'poi_user_data.dart';

/// Normalises [d] to its local calendar day (midnight, local time).
DateTime dayOf(DateTime d) => DateTime(d.year, d.month, d.day);

/// `yyyy-mm-dd` of [d]'s calendar day.
String dayKey(DateTime d) =>
    '${d.year.toString().padLeft(4, '0')}-${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}';

/// Parses `yyyy-mm-dd` (strict, valid calendar day) to a local day, else null.
DateTime? parseDay(String s) {
  final m = RegExp(r'^(\d{4})-(\d{2})-(\d{2})$').firstMatch(s.trim());
  if (m == null) return null;
  final y = int.parse(m[1]!), mo = int.parse(m[2]!), d = int.parse(m[3]!);
  final r = DateTime(y, mo, d);
  return (r.year == y && r.month == mo && r.day == d) ? r : null;
}

/// [today]'s calendar day minus [months] calendar months, the day clamped to
/// the target month's length (31 May − 3 months = 28/29 Feb).
DateTime monthsBefore(DateTime today, int months) {
  var y = today.year, m = today.month - months;
  while (m < 1) {
    m += 12;
    y--;
  }
  final lastDay = DateTime(y, m + 1, 0).day;
  return DateTime(y, m, today.day > lastDay ? lastDay : today.day);
}

/// Which POIs lists and maps show, by last activation date. Never-activated
/// POIs pass every filter.
enum ActivationFilter {
  all('all', 'All'),
  never('never', 'Never activated'),
  notThisCalendarYear('not_this_year', 'Not this calendar year'),
  notLast3Months('not_3m', 'Not in 3 months'),
  notLast12Months('not_12m', 'Not in 1 year'),
  notLast24Months('not_24m', 'Not in 2 years');

  /// Stable id for persistence.
  final String id;
  final String label;
  const ActivationFilter(this.id, this.label);

  static ActivationFilter byId(String? id) {
    for (final f in values) {
      if (f.id == id) return f;
    }
    return all;
  }

  /// First day an activation still counts as "recent" for this filter (an
  /// activation on or after it hides the POI); null for [all] / [never].
  DateTime? cutoff(DateTime today) => switch (this) {
        all || never => null,
        notThisCalendarYear => DateTime(today.year, 1, 1),
        notLast3Months => monthsBefore(today, 3),
        notLast12Months => monthsBefore(today, 12),
        notLast24Months => monthsBefore(today, 24),
      };

  /// True when a POI last activated on [last] (null = never) is shown.
  bool passes(DateTime? last, DateTime today) {
    if (last == null) return true;
    if (this == all) return true;
    if (this == never) return false;
    return dayOf(last).isBefore(cutoff(dayOf(today))!);
  }
}

/// [ActivationFilter] + [ActivationMark] for one [today], with the cutoff days
/// computed once — use it when judging many POIs (local `DateTime`
/// construction is slow on some platforms). Dates passed in must be calendar
/// days (as stored in [ActivationLog]).
class ActivationJudge {
  final ActivationFilter filter;
  final DateTime today;
  final DateTime? _cutoff;
  final DateTime _recent;

  ActivationJudge(this.filter, DateTime today)
      : today = dayOf(today),
        _cutoff = filter.cutoff(dayOf(today)),
        _recent = monthsBefore(dayOf(today), 12);

  /// Same as [ActivationFilter.passes].
  bool passes(DateTime? last) {
    if (last == null || filter == ActivationFilter.all) return true;
    if (filter == ActivationFilter.never) return false;
    return last.isBefore(_cutoff!);
  }

  /// Same as [ActivationMark.of].
  ActivationMark mark(DateTime? last) =>
      last == null ? ActivationMark.none : (last.isBefore(_recent) ? ActivationMark.old : ActivationMark.recent);
}

/// How an activated POI is drawn (map dot, list row) — the shared style hook.
enum ActivationMark {
  none,

  /// Activated within the last 12 months: strong ring / check mark.
  recent,

  /// Activated longer ago: faint ring.
  old;

  static ActivationMark of(DateTime? last, DateTime today) {
    if (last == null) return none;
    return dayOf(last).isBefore(monthsBefore(dayOf(today), 12)) ? old : recent;
  }
}

/// Per category, per reference: the sorted, de-duplicated activation days.
///
/// References are keyed by their normalised id ([poiRefId]: trimmed, ASCII
/// upper case), and every lookup normalises its argument, so a table's
/// lower-case `llro-0156` finds an imported `LLRO-0156`. [refsFor] returns the
/// normalised ids.
class ActivationLog {
  final Map<PoiCategory, Map<String, List<DateTime>>> _m = {};

  ActivationLog();

  bool get isEmpty => _m.isEmpty;

  /// Number of activated references across all categories.
  int get refCount => _m.values.fold(0, (n, e) => n + e.length);

  /// Activated refs of [c], normalised ([poiRefId]; unmodifiable; empty when none).
  Set<String> refsFor(PoiCategory c) {
    final e = _m[c];
    return e == null ? const <String>{} : Set.unmodifiable(e.keys);
  }

  /// Number of activated refs of [c] (cheap; no copy).
  int countFor(PoiCategory c) => _m[c]?.length ?? 0;

  /// Number of stored activation days across all refs (a two-fer day counts
  /// once per reference).
  int get dateCount =>
      _m.values.fold(0, (n, refs) => refs.values.fold(n, (k, days) => k + days.length));

  /// Forgets everything; false if it was already empty.
  bool clearAll() {
    if (_m.isEmpty) return false;
    _m.clear();
    return true;
  }

  /// Refs of [c] that [filter] hides on [today] (activated, last date too recent).
  Set<String> hiddenRefs(PoiCategory c, ActivationFilter filter, DateTime today) {
    final e = _m[c];
    if (e == null || filter == ActivationFilter.all) return const <String>{};
    final j = ActivationJudge(filter, today);
    return {
      for (final x in e.entries)
        if (!j.passes(x.value.last)) x.key,
    };
  }

  List<DateTime> datesFor(PoiCategory c, String ref) =>
      List.unmodifiable(_m[c]?[poiRefId(ref)] ?? const <DateTime>[]);

  DateTime? lastActivation(PoiCategory c, String ref) => _m[c]?[poiRefId(ref)]?.last;

  bool isActivated(PoiCategory c, String ref) => _m[c]?.containsKey(poiRefId(ref)) ?? false;

  /// Adds [date]'s day; false if it was already there.
  bool add(PoiCategory c, String ref, DateTime date) {
    ref = poiRefId(ref);
    if (ref.isEmpty) return false;
    final day = dayOf(date);
    final list = (_m[c] ??= {})[ref] ??= <DateTime>[];
    var i = 0;
    while (i < list.length && list[i].isBefore(day)) {
      i++;
    }
    if (i < list.length && list[i] == day) return false;
    list.insert(i, day);
    return true;
  }

  /// Removes [date]'s day; false if it wasn't there.
  bool remove(PoiCategory c, String ref, DateTime date) {
    ref = poiRefId(ref);
    final refs = _m[c];
    final list = refs?[ref];
    if (list == null || !list.remove(dayOf(date))) return false;
    if (list.isEmpty) _drop(c, ref);
    return true;
  }

  /// Forgets every activation of [ref]; false if there were none.
  bool clear(PoiCategory c, String ref) {
    if (!isActivated(c, ref)) return false;
    _drop(c, poiRefId(ref));
    return true;
  }

  void _drop(PoiCategory c, String ref) {
    final refs = _m[c]!..remove(ref);
    if (refs.isEmpty) _m.remove(c);
  }

  // ── Storage: {"<categoryId>|<ref>": ["yyyy-mm-dd", …]} ──────────────────

  Map<String, List<String>> toStorage() => {
        for (final c in PoiCategory.values)
          for (final e in (_m[c] ?? const <String, List<DateTime>>{}).entries)
            '${c.id}|${e.key}': [for (final d in e.value) dayKey(d)],
      };

  /// Tolerant reader: bad keys / dates are skipped. Refs are normalised
  /// ([poiRefId]); keys stored before that (e.g. `llota|llro-0156` next to
  /// `llota|LLRO-0156`) merge into one entry — see [needsRewrite].
  factory ActivationLog.fromStorage(Map? raw) {
    final log = ActivationLog();
    raw?.forEach((k, v) {
      final s = '$k';
      final bar = s.indexOf('|');
      if (bar <= 0 || bar == s.length - 1 || v is! List) return;
      final c = PoiCategory.byId(s.substring(0, bar));
      if (c == null) return;
      final ref = s.substring(bar + 1);
      for (final d in v) {
        final day = parseDay('$d');
        if (day != null) log.add(c, ref, day);
      }
    });
    return log;
  }

  /// True when [raw] (as read from storage) differs from what [toStorage]
  /// writes for this log — e.g. keys from before ref normalisation. The
  /// service then rewrites the stored map once.
  bool needsRewrite(Map? raw) {
    if (raw == null) return false;
    final now = toStorage();
    if (now.length != raw.length) return true;
    for (final k in raw.keys) {
      if (!now.containsKey('$k')) return true;
    }
    return false;
  }

  // ── Exchange format (import / export) ─────────────────────────────────────

  /// Backup format written by [toJson]. 1 = activations only; 2 adds the
  /// optional `favourites` and `notes` arrays ([PoiUserData.favouritesToJson]
  /// / [PoiUserData.notesToJson]); 3 adds the optional `avoid` array
  /// ([PoiUserData.avoidedToJson]). Readers accept 1 to 3.
  static const formatVersion = 3;

  /// `{"format":3,"activations":[{"program":"sota","ref":"SP/BT-001","dates":["2025-07-14"]}],
  /// "favourites":[…],"avoid":[…],"notes":[…]}` — ratings / notes from [user].
  Map<String, Object> toJson({PoiUserData? user}) => {
        'format': formatVersion,
        'activations': [
          for (final c in PoiCategory.values)
            for (final e in (_m[c] ?? const <String, List<DateTime>>{}).entries)
              {
                'program': c.id,
                'ref': e.key,
                'dates': [for (final d in e.value) dayKey(d)],
              },
        ],
        if (user != null) 'favourites': user.favouritesToJson(),
        if (user != null) 'avoid': user.avoidedToJson(),
        if (user != null) 'notes': user.notesToJson(),
      };

  String encode({PoiUserData? user}) => jsonEncode(toJson(user: user));

  /// Reads the exchange format; throws [FormatException] for a wrong / newer
  /// format. Unknown programs and invalid dates are skipped.
  factory ActivationLog.fromJson(Object? json) {
    if (json is! Map) throw const FormatException('Not an activation file');
    final f = json['format'];
    if (f is! int || f < 1 || f > formatVersion) {
      throw FormatException('Unsupported activation file format: $f');
    }
    final log = ActivationLog();
    final list = json['activations'];
    if (list is! List) return log;
    for (final a in list) {
      if (a is! Map) continue;
      final c = PoiCategory.byId('${a['program']}');
      final ref = a['ref'];
      final dates = a['dates'];
      if (c == null || ref is! String || dates is! List) continue;
      for (final d in dates) {
        final day = parseDay('$d');
        if (day != null) log.add(c, ref, day);
      }
    }
    return log;
  }

  factory ActivationLog.decode(String text) => ActivationLog.fromJson(jsonDecode(text));

  /// Adds every activation of [other]; returns how many days were new.
  int merge(ActivationLog other) {
    var n = 0;
    other._m.forEach((c, refs) => refs.forEach((ref, days) {
          for (final d in days) {
            if (add(c, ref, d)) n++;
          }
        }));
    return n;
  }
}

/// Human age of an activation on [last] as of [today] (calendar days):
/// "today", "yesterday", "12 days ago", "5 months ago", "2 years ago".
/// Up to 30 days in days, then whole calendar months, from 12 months in
/// whole years. A [last] after [today] reads "today".
String activationAgeText(DateTime last, DateTime today) {
  final l = dayOf(last), t = dayOf(today);
  // Calendar-day difference (DST-safe: compare UTC midnights).
  final days = DateTime.utc(t.year, t.month, t.day).difference(DateTime.utc(l.year, l.month, l.day)).inDays;
  if (days <= 0) return 'today';
  if (days == 1) return 'yesterday';
  final months = (t.year - l.year) * 12 + (t.month - l.month) - (t.day < l.day ? 1 : 0);
  if (days <= 30 || months < 1) return '$days days ago';
  if (months < 12) return months == 1 ? '1 month ago' : '$months months ago';
  final years = months ~/ 12;
  return years == 1 ? '1 year ago' : '$years years ago';
}
