/// Importing activation history: ADIF logs (activator side) and the app's own
/// JSON backup ([ActivationLog.toJson]; format 2 also carries favourites and
/// notes, format 3 "avoid" ratings — [PoiUserData]).
///
/// Pure Dart (no Flutter, no dart:io) — shared by the phone Settings screen
/// and the web planner. Two stages so the heavy part can run in an isolate:
///
/// 1. [scanActivationImport] (or [scanAdif] / [scanActivationJson]) reads the
///    text into an [ActivationImportScan]: every activator reference found,
///    with its dates. Needs no reference tables — safe for `compute`.
/// 2. [finishActivationImport] drops references the reference tables don't
///    know and counts what is left for the preview ([ActivationImportResult]).
///
/// [parseAdif] / [parseActivationJson] do both in one call.
///
/// ADIF rules (activator side only, by design): `MY_SOTA_REF` → SOTA,
/// `MY_POTA_REF` → POTA, `MY_WWFF_REF` → WWFF, `MY_IOTA` → IOTA, and
/// `MY_SIG` + `MY_SIG_INFO` for any program whose name matches a
/// [PoiCategory] (id, tag or label abbreviation — POTA, WWFF, GMA, HEMA, COTA/WCA,
/// BOTA, LLOTA, SiOTA, ZLOTA, MOTA, TOTA, …). The other station's fields
/// (`SIG`, `SIG_INFO`, `SOTA_REF`, `POTA_REF`, `WWFF_REF`, `IOTA`) are never
/// read: a chaser QSO is not an activation. Two-fers are split on `,` / `;`,
/// a POTA location suffix (`US-0001@US-CA`) is dropped. The day is `QSO_DATE`
/// as logged (UTC), stored as a calendar day. QSOs dated after tomorrow are
/// dropped (UTC can be one day ahead of local time).
library;

import 'dart:convert';

import 'activation_log.dart';
import 'poi_category.dart';
import 'poi_user_data.dart';

enum ActivationImportFormat {
  adif('ADIF log'),
  json('activation backup'),
  unknown('unknown');

  final String label;
  const ActivationImportFormat(this.label);
}

/// Guesses the format from the content (file names are unreliable on Android).
ActivationImportFormat detectActivationImportFormat(String text) {
  var i = 0;
  while (i < text.length && (text.codeUnitAt(i) <= 0x20 || text.codeUnitAt(i) == 0xFEFF)) {
    i++;
  }
  if (i < text.length && text.codeUnitAt(i) == 0x7B /* { */) return ActivationImportFormat.json;
  final probe = text.length > 1 << 16 ? text.substring(0, 1 << 16) : text;
  if (_adifTagProbe.hasMatch(probe)) return ActivationImportFormat.adif;
  return ActivationImportFormat.unknown;
}

final _adifTagProbe = RegExp(r'<\s*(eoh|eor|[a-z_][a-z0-9_]*\s*:\s*\d+)', caseSensitive: false);

/// Stage 1 output: what the file contains, before checking the references.
/// Plain data (sendable between isolates).
class ActivationImportScan {
  final ActivationImportFormat format;

  /// Every reference found with its dates (unchecked).
  final ActivationLog log;

  /// QSOs (ADIF records) or backup entries read.
  final int records;

  /// ADIF records without any activator reference (chaser / home QSOs).
  final int recordsWithoutRef;

  /// ADIF records dropped because their date is in the future.
  final int futureDropped;

  final List<String> warnings;

  /// False for the app's own backup: its refs are restored as they are.
  final bool checkRefs;

  /// Favourites and notes (backup format 2); null for ADIF / format 1.
  final PoiUserData? user;

  const ActivationImportScan({
    required this.format,
    required this.log,
    required this.records,
    this.user,
    this.recordsWithoutRef = 0,
    this.futureDropped = 0,
    this.warnings = const [],
    this.checkRefs = true,
  });
}

/// Reads [text] in whichever supported format it is. `compute`-friendly.
ActivationImportScan scanActivationImport(String text, {DateTime? today}) =>
    switch (detectActivationImportFormat(text)) {
      ActivationImportFormat.json => scanActivationJson(text),
      ActivationImportFormat.adif => scanAdif(text, today: today),
      ActivationImportFormat.unknown => ActivationImportScan(
          format: ActivationImportFormat.unknown,
          log: ActivationLog(),
          records: 0,
          warnings: const ['Not an ADIF log (.adi) or an activation backup (.json).'],
        ),
    };

/// What an import would add — shown in the preview, then merged.
class ActivationImportResult {
  final ActivationImportFormat format;

  /// What will be merged: only known references.
  final ActivationLog log;

  /// QSOs (ADIF) or backup entries read.
  final int records;
  final int recordsWithoutRef;

  /// Reference-days in [log] (a two-fer day counts once per reference).
  final int activationDays;

  /// References in [log].
  final int refs;

  /// References in [log] per program (programs with none are absent).
  final Map<PoiCategory, int> perProgram;

  /// Up to [unknownSampleSize] unknown references as "TAG REF", sorted.
  final List<String> unknownRefs;

  /// How many references were unknown (not imported).
  final int unknownRefCount;
  final int futureDropped;
  final List<String> warnings;

  /// Favourites and notes to merge (backup format 2); null when none.
  final PoiUserData? user;

  static const unknownSampleSize = 10;

  const ActivationImportResult({
    required this.format,
    required this.log,
    required this.records,
    required this.recordsWithoutRef,
    required this.activationDays,
    required this.refs,
    required this.perProgram,
    required this.unknownRefs,
    required this.unknownRefCount,
    required this.futureDropped,
    required this.warnings,
    this.user,
  });

  bool get isEmpty => log.isEmpty && (user?.isEmpty ?? true);

  /// The preview text (one paragraph per line). With [current] (the stored
  /// favourites / notes) it says how many favourites are new and how many
  /// notes would be added or change.
  String summary({PoiUserData? current}) {
    final lines = <String>[];
    final programs = perProgram.entries.map((e) => '${e.key.tag} ${_n(e.value)}').join(', ');
    final what = '${_n(activationDays)} activation day${activationDays == 1 ? '' : 's'} on '
        '${_n(refs)} reference${refs == 1 ? '' : 's'}${programs.isEmpty ? '' : ' ($programs)'}';
    final u = user;
    final hasUser = u != null && !u.isEmpty;
    if (format == ActivationImportFormat.json) {
      if (isEmpty) {
        lines.add('The backup holds no activations, favourites or notes.');
      } else if (!log.isEmpty) {
        lines.add('Backup: $what.');
      }
      if (hasUser) lines.add(userSummary(u, current));
    } else if (format == ActivationImportFormat.adif) {
      final qsos = '${_n(records)} QSO${records == 1 ? '' : 's'}';
      lines.add(isEmpty && unknownRefCount == 0
          ? '$qsos read — no activations found. Only your own references are imported '
              '(MY_SOTA_REF, MY_POTA_REF, MY_WWFF_REF, MY_IOTA, MY_SIG + MY_SIG_INFO).'
          : '$qsos → $what.');
    }
    if (unknownRefCount > 0) {
      final more = unknownRefCount > unknownRefs.length ? ', …' : '';
      lines.add('${_n(unknownRefCount)} unknown reference${unknownRefCount == 1 ? '' : 's'} '
          '(not imported): ${unknownRefs.join(', ')}$more');
    }
    if (futureDropped > 0) {
      lines.add('${_n(futureDropped)} QSO${futureDropped == 1 ? '' : 's'} dated in the future skipped.');
    }
    lines.addAll(warnings);
    if (format == ActivationImportFormat.adif && !isEmpty) lines.add('Dates are UTC from the log.');
    if (!isEmpty) {
      lines.add(hasUser
          ? 'Importing only adds: no date, rating or note is deleted.'
          : 'Importing only adds dates.');
    }
    return lines.join('\n');
  }

  /// "Favourites: 3 (2 new). Avoid: 1 (1 new). Notes: 4 — 1 added, 1 would
  /// change (…)". Ratings that conflict with the stored ones are named (the
  /// stored rating is kept).
  static String userSummary(PoiUserData u, PoiUserData? current) {
    final st = current?.previewMerge(u);
    final fav = u.favouriteCount, avoid = u.avoidedCount, notes = u.noteCount;
    final parts = <String>[];
    if (fav > 0) {
      parts.add('Favourites: ${_n(fav)}${st == null ? '' : ' (${_n(st.favouritesAdded)} new)'}.');
    }
    if (avoid > 0) {
      parts.add('Avoid: ${_n(avoid)}${st == null ? '' : ' (${_n(st.avoidedAdded)} new)'}.');
    }
    if (st != null && st.ratingConflicts > 0) {
      parts.add('${_n(st.ratingConflicts)} rated the other way here — '
          '${st.ratingConflicts == 1 ? 'your rating is' : 'your ratings are'} kept.');
    }
    if (notes > 0) {
      parts.add(st == null
          ? 'Notes: ${_n(notes)}.'
          : 'Notes: ${_n(notes)} — ${_n(st.notesAdded)} added, ${_n(st.notesChanged)} '
              '${st.notesChanged == 1 ? 'note would change' : 'notes would change'}'
              '${st.notesChanged > 0 ? ' (the imported text is added below yours)' : ''}.');
    }
    return parts.join(' ');
  }
}

/// Stage 2: keeps references [knownRef] accepts (all when null or when the
/// scan is a backup). Programs in [unchecked] (no reference list installed)
/// are imported without checking, with a warning.
ActivationImportResult finishActivationImport(
  ActivationImportScan scan, {
  bool Function(PoiCategory c, String ref)? knownRef,
  Set<PoiCategory> unchecked = const {},
}) {
  final out = ActivationLog();
  final unknown = <String>[];
  var unknownCount = 0;
  final warnings = [...scan.warnings];
  for (final c in PoiCategory.values) {
    final refs = scan.log.refsFor(c).toList()..sort();
    if (refs.isEmpty) continue;
    final check = scan.checkRefs && knownRef != null && !unchecked.contains(c);
    if (scan.checkRefs && knownRef != null && unchecked.contains(c)) {
      warnings.add('${c.tag}: no reference list installed — ${_n(refs.length)} '
          'reference${refs.length == 1 ? '' : 's'} imported without checking.');
    }
    for (final ref in refs) {
      if (check && !knownRef(c, ref)) {
        unknownCount++;
        if (unknown.length < ActivationImportResult.unknownSampleSize) unknown.add('${c.tag} $ref');
        continue;
      }
      for (final d in scan.log.datesFor(c, ref)) {
        out.add(c, ref, d);
      }
    }
  }
  return ActivationImportResult(
    format: scan.format,
    log: out,
    records: scan.records,
    recordsWithoutRef: scan.recordsWithoutRef,
    activationDays: out.dateCount,
    refs: out.refCount,
    perProgram: {
      for (final c in PoiCategory.values)
        if (out.countFor(c) > 0) c: out.countFor(c),
    },
    unknownRefs: unknown,
    unknownRefCount: unknownCount,
    futureDropped: scan.futureDropped,
    warnings: warnings,
    user: scan.user == null || scan.user!.isEmpty ? null : scan.user,
  );
}

/// Reads an ADIF log and keeps the references [knownRef] accepts.
ActivationImportResult parseAdif(
  String text, {
  required bool Function(PoiCategory c, String ref) knownRef,
  DateTime? today,
}) =>
    finishActivationImport(scanAdif(text, today: today), knownRef: knownRef);

/// Reads the app's own backup (`{"format":3,"activations":[…],"favourites":[…],"avoid":[…],
/// "notes":[…]}`; format 2 has no `avoid`, format 1 only `activations`).
ActivationImportResult parseActivationJson(String text) => finishActivationImport(scanActivationJson(text));

// ── JSON backup ──────────────────────────────────────────────────────────────

ActivationImportScan scanActivationJson(String text) {
  ActivationImportScan bad(String why) => ActivationImportScan(
      format: ActivationImportFormat.json, log: ActivationLog(), records: 0, warnings: [why], checkRefs: false);
  final Object? json;
  try {
    json = jsonDecode(text);
  } on FormatException {
    return bad('The file is not valid JSON.');
  }
  try {
    final log = ActivationLog.fromJson(json);
    final m = json as Map;
    final list = m['activations'];
    return ActivationImportScan(
      format: ActivationImportFormat.json,
      log: log,
      records: list is List ? list.length : 0,
      checkRefs: false,
      user: PoiUserData.fromJson(m['favourites'], m['notes'], m['avoid']),
    );
  } on FormatException catch (e) {
    return bad(e.message);
  }
}

// ── ADIF ─────────────────────────────────────────────────────────────────────

/// Program names accepted in `MY_SIG` (upper case) → category.
final Map<String, PoiCategory> _sigPrograms = () {
  final m = <String, PoiCategory>{};
  for (final c in PoiCategory.references) {
    m[c.id.toUpperCase()] = c;
    m[c.tag.toUpperCase()] = c;
    m[c.label.split(' ').first.toUpperCase()] = c; // "COTA — Castles (WCA)" → COTA
  }
  return m;
}();

/// `MY_SIG` value → program, or null when not one we show.
PoiCategory? adifSigProgram(String sig) => _sigPrograms[sig.trim().toUpperCase()];

final _ws = RegExp(r'\s+');
final _iota = RegExp(r'^([A-Z]{2})[- ]?(\d{1,3})$');
final _splitRefs = RegExp(r'[,;]');

/// One reference as the tables store it: no `@…` suffix, trimmed, upper case,
/// single spaces; IOTA as `EU-005`. Null when empty.
String? normalizeActivationRef(PoiCategory c, String raw) {
  final at = raw.indexOf('@');
  var s = (at >= 0 ? raw.substring(0, at) : raw).trim().toUpperCase().replaceAll(_ws, ' ');
  if (s.isEmpty) return null;
  if (c == PoiCategory.iota) {
    final m = _iota.firstMatch(s);
    if (m != null) s = '${m[1]}-${m[2]!.padLeft(3, '0')}';
  }
  return s;
}

DateTime? _adifDate(String? v) {
  if (v == null) return null;
  final s = v.trim();
  if (s.length != 8) return null;
  final y = int.tryParse(s.substring(0, 4)), m = int.tryParse(s.substring(4, 6)), d = int.tryParse(s.substring(6));
  if (y == null || m == null || d == null) return null;
  final r = DateTime(y, m, d);
  return (r.year == y && r.month == m && r.day == d) ? r : null;
}

final _eoh = RegExp(r'<\s*eoh\s*>', caseSensitive: false);

/// Reads an ADIF (.adi) log: the activator's references per QSO date.
/// Tolerant: malformed tags are skipped with a warning, never thrown.
ActivationImportScan scanAdif(String text, {DateTime? today}) {
  final t = dayOf(today ?? DateTime.now());
  final latest = DateTime(t.year, t.month, t.day + 1);
  final log = ActivationLog();
  var records = 0, withoutRef = 0, future = 0, noDate = 0, malformed = 0;
  var truncated = false;
  final badSig = <String, int>{};

  void record(Map<String, String> f) {
    records++;
    final found = <(PoiCategory, String)>[];
    void refs(PoiCategory c, String? v) {
      if (v == null) return;
      for (final part in v.split(_splitRefs)) {
        final r = normalizeActivationRef(c, part);
        if (r != null) found.add((c, r));
      }
    }

    refs(PoiCategory.sota, f['MY_SOTA_REF']);
    refs(PoiCategory.pota, f['MY_POTA_REF']);
    refs(PoiCategory.wwff, f['MY_WWFF_REF']);
    refs(PoiCategory.iota, f['MY_IOTA']);
    final sig = f['MY_SIG']?.trim() ?? '';
    if (sig.isNotEmpty) {
      final c = adifSigProgram(sig);
      if (c == null) {
        badSig.update(sig.toUpperCase(), (n) => n + 1, ifAbsent: () => 1);
      } else {
        refs(c, f['MY_SIG_INFO']);
      }
    }
    if (found.isEmpty) {
      withoutRef++;
      return;
    }
    final date = _adifDate(f['QSO_DATE']);
    if (date == null) {
      noDate++;
      return;
    }
    if (date.isAfter(latest)) {
      future++;
      return;
    }
    for (final (c, r) in found) {
      log.add(c, r, date);
    }
  }

  final eoh = _eoh.firstMatch(text);
  var i = eoh?.end ?? 0;
  var fields = <String, String>{};
  while (true) {
    final lt = text.indexOf('<', i);
    if (lt < 0) break;
    final gt = text.indexOf('>', lt + 1);
    if (gt < 0) {
      malformed++;
      break;
    }
    final spec = text.substring(lt + 1, gt);
    final inner = spec.lastIndexOf('<');
    if (inner >= 0) {
      // A stray '<' before the real tag: resume at the last one.
      malformed++;
      i = lt + 1 + inner;
      continue;
    }
    final colon = spec.indexOf(':');
    final name = (colon < 0 ? spec : spec.substring(0, colon)).trim().toUpperCase();
    if (colon < 0) {
      if (name == 'EOR') {
        if (fields.isNotEmpty) record(fields);
        fields = <String, String>{};
      } else if (name == 'EOH') {
        fields = <String, String>{}; // header fields seen as a record — discard
      }
      i = gt + 1;
      continue;
    }
    final rest = spec.substring(colon + 1);
    final colon2 = rest.indexOf(':');
    final len = int.tryParse((colon2 < 0 ? rest : rest.substring(0, colon2)).trim());
    if (len == null || len < 0 || name.isEmpty) {
      malformed++;
      i = gt + 1;
      continue;
    }
    final (end, complete) = _valueEnd(text, gt + 1, len);
    if (!complete) truncated = true;
    fields[name] = text.substring(gt + 1, end);
    i = end;
  }
  final warnings = <String>[];
  if (fields.isNotEmpty) {
    record(fields);
    warnings.add('The last QSO has no <EOR> — read anyway.');
  }
  if (truncated) warnings.add('The file ends in the middle of a field (truncated?).');
  if (malformed > 0) warnings.add('${_n(malformed)} malformed tag${malformed == 1 ? '' : 's'} skipped.');
  if (noDate > 0) {
    warnings.add('${_n(noDate)} QSO${noDate == 1 ? '' : 's'} with your reference but no valid QSO_DATE skipped.');
  }
  for (final e in badSig.entries) {
    warnings.add('MY_SIG "${e.key}" is not a program shown here — ${_n(e.value)} QSO${e.value == 1 ? '' : 's'} skipped.');
  }
  return ActivationImportScan(
    format: ActivationImportFormat.adif,
    log: log,
    records: records,
    recordsWithoutRef: withoutRef,
    futureDropped: future,
    warnings: warnings,
  );
}

/// End of a [len]-long ADIF value starting at [start], and whether the text
/// held all of it. ADIF counts characters, but some loggers write UTF-8 byte
/// counts; when the two differ (non-ASCII value), the cut that is followed by
/// the next tag (or the end) wins, characters first.
(int, bool) _valueEnd(String text, int start, int len) {
  var p = start, chars = 0, bytes = 0;
  int? byteEnd;
  while (chars < len && p < text.length) {
    if (byteEnd == null && bytes >= len) byteEnd = p;
    final cu = text.codeUnitAt(p);
    var w = 1, b = 3;
    if (cu < 0x80) {
      b = 1;
    } else if (cu < 0x800) {
      b = 2;
    } else if (cu >= 0xD800 && cu < 0xDC00 && p + 1 < text.length) {
      final lo = text.codeUnitAt(p + 1);
      if (lo >= 0xDC00 && lo < 0xE000) {
        w = 2;
        b = 4;
      }
    }
    p += w;
    chars++;
    bytes += b;
  }
  final complete = chars == len;
  if (byteEnd == null && bytes >= len) byteEnd = p;
  final charEnd = p;
  if (byteEnd != null) {
    if (complete && (byteEnd == charEnd || _tagFollows(text, charEnd))) return (charEnd, true);
    if (_tagFollows(text, byteEnd)) return (byteEnd, true);
  }
  return (charEnd, complete);
}

bool _tagFollows(String text, int p) {
  while (p < text.length) {
    final c = text.codeUnitAt(p);
    if (c == 0x3C /* < */) return true;
    if (c != 0x20 && c != 0x09 && c != 0x0A && c != 0x0D) return false;
    p++;
  }
  return true;
}

String _n(int n) => n.toString().replaceAllMapped(RegExp(r'\B(?=(\d{3})+(?!\d))'), (_) => ',');

/// Snack text after an import: [addedDates] new activation dates, plus what
/// [user] (merge of favourites / notes, null when the file had none) changed.
String importResultText(int addedDates, PoiUserMergeStats? user) {
  final parts = <String>[
    if (addedDates > 0) '$addedDates activation date${addedDates == 1 ? '' : 's'}',
    if (user != null && user.favouritesAdded > 0)
      '${user.favouritesAdded} favourite${user.favouritesAdded == 1 ? '' : 's'}',
    if (user != null && user.avoidedAdded > 0) '${user.avoidedAdded} avoided',
    if (user != null && user.notesAdded > 0) '${user.notesAdded} note${user.notesAdded == 1 ? '' : 's'}',
  ];
  final changed = user?.notesChanged ?? 0;
  if (parts.isEmpty && changed == 0) {
    return user == null ? 'Nothing new — every date was already stored.' : 'Nothing new — everything was already stored.';
  }
  final added = parts.isEmpty ? '' : 'Added ${parts.join(', ')}';
  final upd = changed == 0 ? '' : '$changed note${changed == 1 ? '' : 's'} updated';
  return '${[added, upd].where((x) => x.isNotEmpty).join('; ')}.';
}

/// Backup file name for [now]: `qth_activations_YYYYMMDD.json`.
String activationExportFileName(DateTime now) =>
    'qth_activations_${dayKey(now).replaceAll('-', '')}.json';
