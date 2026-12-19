// Adds / updates one region in the offline-map catalogue (catalog.json) from
// the <id>.package.json written by scripts/offline_maps/package_region.(ps1|sh).
// See docs/offline-maps.md and the contract in lib/models/map_catalog.dart.
//
// Usage (from the project root):
//   dart tool/build_map_catalog.dart --package dist/offline-maps/release/pl-mountains.package.json
//       [--catalog dist/offline-maps/release/catalog.json]
//       [--regions scripts/offline_maps/regions.json]
//       [--base-url https://github.com/Larhard/qth-dashboard/releases/download/offline-maps]
//   dart tool/build_map_catalog.dart --check dist/offline-maps/release/catalog.json
//
// Runs on a plain Dart VM without `pub get` (the package scripts fall back to
// the `dart` Docker image): only dart: imports plus a RELATIVE import of the
// pure-Dart catalogue model, so the catalogue is validated by the exact code
// the phone parses it with.

import 'dart:convert';
import 'dart:io';

import '../lib/models/map_catalog.dart';

const defaultBaseUrl = 'https://github.com/Larhard/qth-dashboard/releases/download/offline-maps';

void main(List<String> argv) {
  try {
    final args = _parse(argv);
    if (args.containsKey('check')) {
      _check(args['check']!);
      return;
    }
    final packagePath = args['package'];
    if (packagePath == null) _usage('missing --package');
    final catalogPath = args['catalog'] ?? '${File(packagePath).parent.path}/catalog.json';
    final regionsPath = args['regions'] ?? 'scripts/offline_maps/regions.json';
    final baseUrl = (args['base-url'] ?? defaultBaseUrl).replaceAll(RegExp(r'/+$'), '');

    final pkg = _readJson(packagePath);
    final region = buildRegion(pkg, _regionDefaults(regionsPath, pkg['id'] as String), baseUrl);

    final catalogFile = File(catalogPath);
    final old = catalogFile.existsSync()
        ? MapCatalog.parse(catalogFile.readAsStringSync())
        : const MapCatalog();
    final today = DateTime.now().toUtc().toIso8601String().substring(0, 10);
    final updated = old.withRegion(region, generated: today);
    // Round-trip through the parser: what we write is what the phone reads.
    MapCatalog.parse(updated.encode());
    catalogFile.parent.createSync(recursive: true);
    catalogFile.writeAsStringSync(updated.encode());
    stdout.writeln('${region.id}: ${formatMapBytes(region.bytes)} in ${region.parts.length} part(s), '
        'z${region.minZoom}–${region.maxZoom} → $catalogPath '
        '(${updated.regions.length} region(s), ${formatMapBytes(updated.totalBytes)} total)');
  } on _UsageError catch (e) {
    stderr.writeln('error: ${e.message}\n$_help');
    exitCode = 64;
  } on Exception catch (e) {
    stderr.writeln('error: $e');
    exitCode = 1;
  }
}

/// Builds the catalogue entry: geometry/zoom/format/size/hashes come from the
/// actual file (package.json); names and licence text prefer regions.json.
MapCatalogRegion buildRegion(Map<String, Object?> pkg, Map<String, Object?> defaults, String baseUrl) {
  final parts = (pkg['parts'] as List).cast<Map<String, Object?>>();
  String pick(String key) {
    final v = defaults[key] ?? pkg[key];
    return v is String ? v : '';
  }

  final json = <String, Object?>{
    'id': pkg['id'],
    'name': pick('name'),
    'description': pick('description'),
    'bounds': pkg['bounds'],
    'minZoom': pkg['minZoom'],
    'maxZoom': pkg['maxZoom'],
    'format': pkg['format'],
    'attribution': pick('attribution'),
    'license': pick('license'),
    'updated': pkg['updated'],
    'bytes': pkg['bytes'],
    'sha256': pkg['sha256'],
    'parts': [
      for (final p in parts)
        {'url': '$baseUrl/${Uri.encodeComponent(p['name'] as String)}', 'bytes': p['bytes'], 'sha256': p['sha256']},
    ],
  };
  final region = MapCatalogRegion.fromJson(json);
  if (!region.partsConsistent) {
    throw FormatException('parts add up to ${region.downloadBytes} bytes, file is ${region.bytes}');
  }
  return region;
}

Map<String, Object?> _regionDefaults(String regionsPath, String id) {
  final f = File(regionsPath);
  if (!f.existsSync()) return const {};
  final j = jsonDecode(f.readAsStringSync()) as Map<String, Object?>;
  final defaults = (j['defaults'] as Map?)?.cast<String, Object?>() ?? const {};
  for (final r in (j['regions'] as List? ?? const [])) {
    final m = (r as Map).cast<String, Object?>();
    if (m['id'] == id) {
      if (m['publish'] == false) {
        stderr.writeln('warning: region $id is marked "publish": false in $regionsPath');
      }
      return {...defaults, ...m};
    }
  }
  stderr.writeln('note: $id is not in $regionsPath — using the MBTiles metadata for names');
  return defaults;
}

void _check(String path) {
  final c = MapCatalog.parse(File(path).readAsStringSync());
  stdout.writeln('$path: format ${c.format}, generated ${c.generated}, ${c.regions.length} region(s)');
  for (final r in c.regions) {
    stdout.writeln('  ${r.id}: ${r.name} · z${r.minZoom}–${r.maxZoom} · ${r.format} · '
        '${formatMapBytes(r.bytes)} · ${r.parts.length} part(s)${r.partsConsistent ? '' : ' · PART SIZES DO NOT ADD UP'}');
    if (!r.partsConsistent) exitCode = 1;
  }
}

Map<String, Object?> _readJson(String path) =>
    (jsonDecode(File(path).readAsStringSync()) as Map).cast<String, Object?>();

class _UsageError implements Exception {
  final String message;
  _UsageError(this.message);
}

Never _usage(String msg) => throw _UsageError(msg);

const _flags = {'package', 'catalog', 'regions', 'base-url', 'check'};

Map<String, String> _parse(List<String> argv) {
  final out = <String, String>{};
  for (var i = 0; i < argv.length; i++) {
    final a = argv[i];
    if (a == '-h' || a == '--help') _usage('help');
    if (!a.startsWith('--')) _usage('unexpected argument $a');
    final eq = a.indexOf('=');
    final key = eq > 0 ? a.substring(2, eq) : a.substring(2);
    if (!_flags.contains(key)) _usage('unknown option --$key');
    if (eq > 0) {
      out[key] = a.substring(eq + 1);
    } else {
      if (i + 1 >= argv.length) _usage('--$key needs a value');
      out[key] = argv[++i];
    }
  }
  return out;
}

const _help = '''
usage: dart tool/build_map_catalog.dart --package <id>.package.json
         [--catalog catalog.json] [--regions scripts/offline_maps/regions.json] [--base-url URL]
       dart tool/build_map_catalog.dart --check catalog.json''';
