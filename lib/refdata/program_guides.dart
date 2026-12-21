/// Program guides: a per-program CHECKLIST for activators and chasers (what to
/// prepare, do on site, prove and send afterwards; how logging works). Pure
/// Dart (web-safe, Flutter-free).
///
/// Not the full rules: short, sourced reminders curated from each program's
/// official pages (`assets/guides/program_guides.json`, one small file loaded
/// on first use). Every item names its source; items that could not be
/// confirmed from an official page carry `verified: false`.
///
/// Item ids (`b1`, `o3`, `c2`, `hut1` …) are explicit and stable: ticks are
/// stored by id, so editing an item's text keeps its tick. Give a new item a
/// new id; never reuse an id for a different step.
library;

import 'dart:convert';

import '../models/poi_category.dart';

class GuideSource {
  final String id;
  final String title;
  final String url;
  const GuideSource(this.id, this.title, this.url);
}

class GuideItem {
  /// Stable within its program (tick key).
  final String id;
  final String text;

  /// [GuideSource.id] of the page it comes from.
  final String src;
  final bool verified;
  const GuideItem(this.id, this.text, this.src, this.verified);
}

/// Who uploads where, and how QSOs are matched.
class GuideLogging {
  final String? activatorUpload;
  final String? chaserUpload;

  /// Null: not stated by the program.
  final bool? bothMustLog;
  final String? matching;
  const GuideLogging({this.activatorUpload, this.chaserUpload, this.bothMustLog, this.matching});
}

/// The activator checklist's sections, in display order.
enum GuideSection {
  before('before', 'Before you go'),
  onSite('onSite', 'On site'),
  proof('proof', 'Proof'),
  after('after', 'After');

  final String key;
  final String title;
  const GuideSection(this.key, this.title);
}

/// Order and labels of [ProgramGuide.links].
const guideLinkLabels = <String, String>{
  'rules': 'Rules',
  'logUpload': 'Log upload',
  'alerts': 'Alerts',
  'spotting': 'Spotting',
  'map': 'Map',
};

/// ZLOTA asset types by reference prefix (ontheair.nz).
const zlotaTypeLabels = <String, String>{
  'hut': 'Hut',
  'park': 'Park',
  'island': 'Island',
  'lake': 'Lake',
  'lighthouse': 'Lighthouse',
  'volcano': 'Volcano',
};

const _zlotaPrefixes = <String, String>{
  'ZLH/': 'hut',
  'ZLP/': 'park',
  'ZLI/': 'island',
  'ZLL/': 'lake',
  'ZLB/': 'lighthouse',
  'ZLV/': 'volcano',
};

/// The ZLOTA asset type of [ref] ("ZLH/HB-072" → `hut`), or null.
String? zlotaAssetType(String? ref) {
  if (ref == null || ref.length < 4) return null;
  return _zlotaPrefixes[ref.substring(0, 4).toUpperCase()];
}

class ProgramGuide {
  /// [PoiCategory.id].
  final String program;

  /// Date the sources were read (YYYY-MM-DD).
  final String checked;
  final List<GuideSource> sources;
  final String summary;
  final Map<GuideSection, List<GuideItem>> activator;
  final List<GuideItem> chaser;
  final GuideLogging logging;
  final String? multiRef;

  /// Non-empty links by [guideLinkLabels] key.
  final Map<String, String> links;

  /// Asset-type specific items (ZLOTA), keyed by [zlotaTypeLabels] key.
  final Map<String, List<GuideItem>> perType;

  const ProgramGuide({
    required this.program,
    required this.checked,
    required this.sources,
    required this.summary,
    required this.activator,
    required this.chaser,
    required this.logging,
    this.multiRef,
    this.links = const {},
    this.perType = const {},
  });

  PoiCategory? get category => PoiCategory.byId(program);

  GuideSource? source(String id) {
    for (final s in sources) {
      if (s.id == id) return s;
    }
    return null;
  }

  List<GuideItem> section(GuideSection s) => activator[s] ?? const [];

  /// Items of the activator checklist: [perType] items of [type] (all types
  /// when null) come with the on-site section.
  Iterable<GuideItem> activatorItems({String? type}) sync* {
    for (final s in GuideSection.values) {
      yield* section(s);
    }
    for (final e in perType.entries) {
      if (type == null || e.key == type) yield* e.value;
    }
  }

  /// Every item (ids, sources and length checks).
  Iterable<GuideItem> get allItems sync* {
    yield* activatorItems();
    yield* chaser;
  }

  static ProgramGuide fromJson(Map<String, dynamic> j) {
    List<GuideItem> items(Object? l) => [
          if (l is List)
            for (final i in l)
              if (i is Map && i['id'] is String && i['text'] is String)
                GuideItem(i['id'] as String, (i['text'] as String).trim(), '${i['src'] ?? ''}',
                    i['verified'] != false),
        ];
    String? str(Object? v) => v is String && v.trim().isNotEmpty ? v.trim() : null;

    final act = j['activator'] is Map ? j['activator'] as Map : const {};
    final log = j['logging'] is Map ? j['logging'] as Map : const {};
    final links = j['links'] is Map ? j['links'] as Map : const {};
    final per = j['perType'] is Map ? j['perType'] as Map : const {};
    return ProgramGuide(
      program: '${j['program']}',
      checked: '${j['checked'] ?? ''}',
      sources: [
        if (j['sources'] is List)
          for (final s in j['sources'] as List)
            if (s is Map && s['id'] is String && s['url'] is String)
              GuideSource(s['id'] as String, '${s['title'] ?? s['url']}', s['url'] as String),
      ],
      summary: str(j['summary']) ?? '',
      activator: {for (final s in GuideSection.values) s: items(act[s.key])},
      chaser: items(j['chaser'] is Map ? (j['chaser'] as Map)['items'] : null),
      logging: GuideLogging(
        activatorUpload: str(log['activatorUpload']),
        chaserUpload: str(log['chaserUpload']),
        bothMustLog: log['bothMustLog'] is bool ? log['bothMustLog'] as bool : null,
        matching: str(log['matching']),
      ),
      multiRef: str(j['multiRef']),
      links: {
        for (final k in guideLinkLabels.keys)
          if (str(links[k]) case final u?) k: u,
      },
      perType: {
        for (final e in per.entries)
          if (zlotaTypeLabels.containsKey('${e.key}')) '${e.key}': items(e.value),
      },
    );
  }
}

/// The whole guide file.
class ProgramGuides {
  /// Supported file format.
  static const supportedFormat = 1;

  final int format;

  /// Content version (date).
  final String version;
  final Map<String, ProgramGuide> byProgram;

  const ProgramGuides({required this.format, required this.version, required this.byProgram});

  ProgramGuide? of(PoiCategory c) => byProgram[c.id];

  /// Guides in [PoiCategory] order.
  List<ProgramGuide> get ordered => [
        for (final c in PoiCategory.references)
          if (byProgram[c.id] case final g?) g,
      ];

  /// Throws [FormatException] on an unknown format or malformed JSON.
  static ProgramGuides parse(String text) {
    final j = jsonDecode(text);
    if (j is! Map) throw const FormatException('program guides: not an object');
    final format = j['format'];
    if (format != supportedFormat) throw FormatException('program guides: unsupported format $format');
    final list = j['programs'];
    if (list is! List) throw const FormatException('program guides: no programs');
    return ProgramGuides(
      format: format as int,
      version: '${j['version'] ?? ''}',
      byProgram: {
        for (final p in list)
          if (p is Map<String, dynamic> && p['program'] is String) p['program'] as String: ProgramGuide.fromJson(p),
      },
    );
  }
}

// ── Ticks (per reference) ─────────────────────────────────────────────────────

/// The ticked items of one reference's checklist and when ticking started.
class GuideTicks {
  /// First tick (local time); null when nothing is ticked.
  final DateTime? started;
  final Set<String> ids;
  const GuideTicks(this.started, this.ids);

  static const empty = GuideTicks(null, {});

  bool get isEmpty => ids.isEmpty;

  /// [id] ticked or unticked. The start time is kept while anything stays
  /// ticked, set by the first tick, and cleared with the last.
  GuideTicks toggled(String id, DateTime now) {
    final next = {...ids};
    if (!next.remove(id)) next.add(id);
    if (next.isEmpty) return empty;
    return GuideTicks(started ?? now, next);
  }

  Object toJson() => {'s': started?.millisecondsSinceEpoch ?? 0, 't': ids.toList()..sort()};

  static GuideTicks fromJson(Object? j) {
    if (j is! Map) return empty;
    final t = j['t'];
    final ids = <String>{if (t is List) for (final x in t) if (x is String && x.isNotEmpty) x};
    if (ids.isEmpty) return empty;
    final s = j['s'];
    return GuideTicks(s is int && s > 0 ? DateTime.fromMillisecondsSinceEpoch(s) : null, ids);
  }

  /// The "start a fresh checklist?" offer: an activation was logged on or after
  /// the day ticking started (the trip these ticks were for is done). Ticks
  /// are never cleared by themselves — the "After" steps (uploading the log)
  /// are usually ticked after the activation is logged.
  bool activatedSinceStart(DateTime? lastActivation) {
    final s = started;
    if (s == null || lastActivation == null || ids.isEmpty) return false;
    final startDay = DateTime(s.year, s.month, s.day);
    final act = DateTime(lastActivation.year, lastActivation.month, lastActivation.day);
    return !act.isBefore(startDay);
  }
}
