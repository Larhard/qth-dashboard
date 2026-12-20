// Pure helpers of tool/fetch_playgrounds.dart, split out so they can be unit
// tested (test/playground_tool_test.dart, test/playground_build_test.dart).
//
// dart: imports and RELATIVE imports of pure-Dart app files only: the tool
// runs on a bare Dart SDK (no Flutter, no `pub get`).

import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import '../../lib/models/map_catalog.dart';
import '../../lib/refdata/playgrounds.dart';
import 'digest.dart';

// ── territories served from a larger extract ───────────────────────────────

/// ISO codes the Geofabrik index carries on no region → the extract containing them.
const geofabrikAlias = {
  'XK': 'kosovo',
  'JE': 'guernsey-jersey',
  'GG': 'guernsey-jersey',
  'VA': 'italy',
  'AX': 'finland',
};

/// Territories served from a larger extract: only rows inside this box
/// (west, south, east, north) are kept, so the cache holds the territory and
/// the per-country counts are honest. (The parent's rows would be dropped as
/// duplicates in the pack anyway.) Every key must be in [geofabrikAlias].
const aliasClip = <String, (double, double, double, double)>{
  'VA': (12.44, 41.89, 12.46, 41.91),
  'AX': (19.0, 59.65, 21.4, 60.7),
  'JE': (-2.3, 49.1, -1.9, 49.3),
  'GG': (-2.8, 49.38, -2.1, 49.8),
};

/// [rows] of the extract serving [cc], clipped to the territory's box when
/// [cc] is in [aliasClip] (inclusive edges); other codes pass through as is.
List<Playground> clipTerritory(String cc, List<Playground> rows) {
  final box = aliasClip[cc];
  if (box == null) return rows;
  final (w, s, e, n) = box;
  return [
    for (final p in rows)
      if (p.lon >= w && p.lon <= e && p.lat >= s && p.lat <= n) p,
  ];
}

// ── Overpass completeness ───────────────────────────────────────────────────

/// [overpassAreaCsvQuery] plus a trailing `out count;` and a `::count`
/// column: Overpass then ends the CSV with a pseudo-row of type `count`
/// whose last column is the number of objects in the set
/// (https://wiki.openstreetmap.org/wiki/Overpass_API/Overpass_QL, "CSV
/// output mode": "if this final line is missing or the total doesn't match,
/// the results are incomplete"). [parseOverpassCsv] skips that row (its type
/// is no OSM type) and ignores the extra column.
String overpassCountedCsvQuery(String iso) {
  final q = overpassAreaCsvQuery(iso);
  const cols = ';false;';
  final i = q.indexOf(cols);
  if (i < 0 || !q.endsWith('out center qt;')) throw StateError('unexpected Overpass query shape: $q');
  return '${q.substring(0, i)},::count${q.substring(i)}out count;';
}

/// Why an answer to [overpassCountedCsvQuery] is incomplete (no `count`
/// footer, or its total differs from the data rows), or null when complete.
String? overpassCsvIncomplete(String body) {
  var rows = 0;
  int? total;
  for (final line in const LineSplitter().convert(body)) {
    if (line.trim().isEmpty) continue;
    final cols = line.split('\t');
    final type = cols.first.trim();
    if (type == 'count') {
      total = int.tryParse(cols.last.trim());
      if (total == null) return 'unreadable count footer';
      continue;
    }
    if (total != null) return 'data after the count footer';
    if (OsmType.parse(type) != null) rows++;
  }
  if (total == null) return 'no count footer (truncated answer?)';
  if (total != rows) return 'count footer says $total, got $rows rows (truncated answer?)';
  return null;
}

// ── shrink guard ────────────────────────────────────────────────────────────

/// Why a country's fresh row count [count] should not replace the cached
/// [previous] count (null = no previous cache): no rows at all, or a drop of
/// more than half. Null when acceptable or [allowShrink].
String? shrinkProblem(int count, int? previous, {bool allowShrink = false}) {
  if (allowShrink) return null;
  if (count == 0) {
    return '0 playgrounds${previous != null ? ' (previously $previous)' : ''} — '
        'empty answer? (--allow-shrink to accept)';
  }
  if (previous != null && previous > 0 && count * 2 < previous) {
    return '$count playgrounds, previously $previous (> 50% drop) — truncated answer? (--allow-shrink to accept)';
  }
  return null;
}

// ── versions ────────────────────────────────────────────────────────────────

/// yyyymmddHH of the source data time — the pack version.
int stampVersion(DateTime t) {
  final u = t.toUtc();
  return ((u.year * 100 + u.month) * 100 + u.day) * 100 + u.hour;
}

/// The version for a pack built from data at [dataTime] whose rows DIFFER
/// from the previous output (version [previous], null = none): never lower
/// than or equal to the previous one, so a changed file never reuses a
/// published versioned path.
int nextPackVersion(DateTime dataTime, int? previous) =>
    previous == null ? stampVersion(dataTime) : math.max(stampVersion(dataTime), previous + 1);

/// Writes [data] (sha256 [sha]) to the versioned, immutable [target]: a no-op
/// when it already holds those bytes; throws when it holds OTHER bytes (a
/// published version must never change under a phone); else writes
/// `<target>.part`, verifies it and renames it into place. True when written.
bool publishVersionedFile(File target, List<int> data, String sha) {
  if (target.existsSync()) {
    final have = sha256Hex(target.readAsBytesSync());
    if (have == sha) return false;
    throw StateError('${target.path} already exists with another sha256 ($have, new $sha) — '
        'refusing to overwrite a published version');
  }
  target.parent.createSync(recursive: true);
  final tmp = File('${target.path}.part')..writeAsBytesSync(data, flush: true);
  if (sha256Hex(tmp.readAsBytesSync()) != sha) {
    tmp.deleteSync();
    throw StateError('${target.path}: sha256 mismatch after writing');
  }
  tmp.renameSync(target.path);
  return true;
}

// ── catalogue merge ─────────────────────────────────────────────────────────

/// Merges POI pack [entries] (catalogue JSON objects with an `id`) into the
/// catalogue text [existing] (null = no catalogue yet) at the raw-JSON level:
/// only `poiPacks` items with a matching id are replaced (new ids appended);
/// every other key, region and pack — including ones this app version can't
/// parse — is kept verbatim. Returns the new text (with `generated` set to
/// [generated]), or null when the packs are unchanged. The result is
/// validated with [MapCatalog.parse] (throws when the phone couldn't read it).
String? mergeCatalogPoiPacks(String? existing, List<Map<String, Object?>> entries, String generated) {
  final Map<String, Object?> root = existing == null
      ? <String, Object?>{'format': mapCatalogFormat, 'generated': '', 'regions': <Object?>[]}
      : (jsonDecode(existing) as Map).cast<String, Object?>();
  if (existing != null) MapCatalog.parse(existing); // refuse to build on a catalogue the phone can't read
  final packsRaw = root['poiPacks'];
  if (packsRaw != null && packsRaw is! List) throw const FormatException('"poiPacks" must be a list');
  final packs = [...?(packsRaw as List?)];
  final before = jsonEncode(packs);
  for (final e in entries) {
    final i = packs.indexWhere((p) => p is Map && p['id'] == e['id']);
    if (i >= 0) {
      packs[i] = e;
    } else {
      packs.add(e);
    }
  }
  if (existing != null && jsonEncode(packs) == before) return null;
  root['poiPacks'] = packs;
  root['generated'] = generated;
  final text = '${const JsonEncoder.withIndent('  ').convert(root)}\n';
  MapCatalog.parse(text); // what we publish is what the phone reads
  return text;
}

/// Part URLs of every `poiPacks` item of catalogue [text] (raw JSON, so
/// items this app version skips still count as referenced).
List<String> catalogPoiPartUrls(String text) {
  final root = jsonDecode(text);
  final packs = root is Map ? root['poiPacks'] : null;
  return [
    if (packs is List)
      for (final p in packs)
        if (p is Map && p['parts'] is List)
          for (final part in p['parts'] as List)
            if (part is Map && part['url'] is String) part['url'] as String,
  ];
}

// ── disk ────────────────────────────────────────────────────────────────────

/// Free bytes on the file system holding [path] (`df -Pk`), or null where it
/// can't be told (e.g. Windows without df) — then the check is skipped.
/// Tests set the environment variable QTH_FAKE_FREE_BYTES (a byte count, or
/// `unknown` for null) to make the probe deterministic.
int? freeDiskBytes(String path, {Map<String, String>? environment}) {
  final fake = (environment ?? Platform.environment)['QTH_FAKE_FREE_BYTES'];
  if (fake != null) return int.tryParse(fake.trim());
  try {
    final r = Process.runSync('df', ['-Pk', path]);
    if (r.exitCode != 0) return null;
    final lines = '${r.stdout}'.trim().split('\n');
    final cols = lines.last.trim().split(RegExp(r'\s+'));
    final kb = cols.length >= 4 ? int.tryParse(cols[3]) : null;
    return kb == null ? null : kb * 1024;
  } catch (_) {
    return null;
  }
}
