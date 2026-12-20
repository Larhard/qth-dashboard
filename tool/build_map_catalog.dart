// Adds / updates one region in the offline-map catalogue (catalog.json) from
// the <id>.package.json written by scripts/offline_maps/package_region.(ps1|sh).
// See docs/offline-maps.md and the contract in lib/models/map_catalog.dart.
//
// Usage (from the project root):
//   dart tool/build_map_catalog.dart --package dist/offline-maps/release/pl-mountains.package.json
//       [--catalog dist/offline-maps/release/catalog.json]
//       [--regions scripts/offline_maps/regions.json]
//       [--base-url https://github.com/Larhard/qth-dashboard/releases/download/offline-maps]
//   dart tool/build_map_catalog.dart --poi-pack dist/poi-packs/playground-north-america.package.json
//       [--catalog dist/offline-maps/release/catalog.json] [--base-url URL]
//   dart tool/build_map_catalog.dart --check dist/offline-maps/release/catalog.json
//
// --poi-pack adds / updates a POI pack (written by tool/fetch_playgrounds.dart)
// under the catalogue's "poiPacks" key — see docs/playgrounds.md. Its part
// files (<name>.tsv.gz next to the package.json) are copied next to
// catalog.json (sha256 verified), so the release dir holds everything to upload.
//
// Runs on a plain Dart VM without `pub get` (the package scripts fall back to
// the `dart` Docker image): only dart: imports plus a RELATIVE import of the
// pure-Dart catalogue model, so the catalogue is validated by the exact code
// the phone parses it with.

import 'dart:convert';
import 'dart:io';

import '../lib/models/map_catalog.dart';
import 'src/digest.dart';

const defaultBaseUrl = 'https://github.com/Larhard/qth-dashboard/releases/download/offline-maps';

void main(List<String> argv) {
  try {
    final args = _parse(argv);
    if (args.containsKey('check')) {
      _check(args['check']!);
      return;
    }
    final poiPath = args['poi-pack'];
    if (poiPath != null) {
      _addPoiPack(poiPath, args);
      return;
    }
    final packagePath = args['package'];
    if (packagePath == null) _usage('missing --package or --poi-pack');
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

void _addPoiPack(String pkgPath, Map<String, String> args) {
  final catalogPath = args['catalog'] ?? 'dist/offline-maps/release/catalog.json';
  final baseUrl = (args['base-url'] ?? defaultBaseUrl).replaceAll(RegExp(r'/+$'), '');
  final pkg = _readJson(pkgPath);
  final pack = buildPoiPack(pkg, baseUrl);
  final catalogFile = File(catalogPath);
  for (final name in copyPoiPackParts(pkg, File(pkgPath).parent, catalogFile.parent)) {
    stdout.writeln('copied $name → ${catalogFile.parent.path}');
  }
  final old = catalogFile.existsSync() ? MapCatalog.parse(catalogFile.readAsStringSync()) : const MapCatalog();
  final today = DateTime.now().toUtc().toIso8601String().substring(0, 10);
  final updated = old.withPoiPack(pack, generated: today);
  MapCatalog.parse(updated.encode()); // what we write is what the phone reads
  catalogFile.parent.createSync(recursive: true);
  catalogFile.writeAsStringSync(updated.encode());
  stdout.writeln('${pack.id}: ${pack.count} POIs, ${formatMapBytes(pack.bytes)} (${pack.format}) → $catalogPath '
      '(${updated.poiPacks.length} POI pack(s), ${updated.regions.length} region(s))');
}

/// Builds a catalogue POI-pack entry from the <id>.package.json written by
/// tool/fetch_playgrounds.dart (part names become URLs under [baseUrl]).
MapCatalogPoiPack buildPoiPack(Map<String, Object?> pkg, String baseUrl) {
  final parts = (pkg['parts'] as List).cast<Map<String, Object?>>();
  final json = <String, Object?>{
    ...pkg,
    'kind': pkg['kind'] ?? 'poi',
    'parts': [
      for (final p in parts)
        {'url': '$baseUrl/${Uri.encodeComponent(p['name'] as String)}', 'bytes': p['bytes'], 'sha256': p['sha256']},
    ],
  };
  final pack = MapCatalogPoiPack.fromJson(json);
  if (!pack.partsConsistent) {
    throw FormatException('parts add up to ${pack.downloadBytes} bytes, file is ${pack.bytes}');
  }
  return pack;
}

/// Copies the part files of POI package [pkg] from [from] (the package.json's
/// directory) into [to] (the catalogue's directory), verifying each sha256.
/// Parts already in [to] with the right sha256 are left alone. Returns the
/// names copied. Throws [FormatException] when a part is missing or corrupt.
List<String> copyPoiPackParts(Map<String, Object?> pkg, Directory from, Directory to) {
  final copied = <String>[];
  for (final p in (pkg['parts'] as List).cast<Map<String, Object?>>()) {
    final name = p['name'] as String;
    final sha = p['sha256'] as String;
    if (name.contains('/') || name.contains(r'\') || name.startsWith('.')) throw FormatException('bad part name $name');
    final dst = File('${to.path}/$name');
    if (dst.existsSync() && sha256Hex(dst.readAsBytesSync()) == sha) continue;
    final src = File('${from.path}/$name');
    if (!src.existsSync()) throw FormatException('part $name not found next to the package (${from.path})');
    final data = src.readAsBytesSync();
    if (sha256Hex(data) != sha) throw FormatException('part $name: sha256 does not match the package');
    to.createSync(recursive: true);
    final tmp = File('${dst.path}.part')..writeAsBytesSync(data, flush: true);
    if (dst.existsSync()) dst.deleteSync();
    tmp.renameSync(dst.path);
    copied.add(name);
  }
  return copied;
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
  for (final p in c.poiPacks) {
    stdout.writeln('  poi ${p.id}: ${p.name} · ${p.category} · ${p.count} POIs · ${p.format} · '
        '${formatMapBytes(p.bytes)} · ${p.parts.length} part(s)${p.partsConsistent ? '' : ' · PART SIZES DO NOT ADD UP'}');
    if (!p.partsConsistent) exitCode = 1;
  }
}

Map<String, Object?> _readJson(String path) =>
    (jsonDecode(File(path).readAsStringSync()) as Map).cast<String, Object?>();

class _UsageError implements Exception {
  final String message;
  _UsageError(this.message);
}

Never _usage(String msg) => throw _UsageError(msg);

const _flags = {'package', 'poi-pack', 'catalog', 'regions', 'base-url', 'check'};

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
       dart tool/build_map_catalog.dart --poi-pack playground-<id>.package.json [--catalog catalog.json] [--base-url URL]
       dart tool/build_map_catalog.dart --check catalog.json''';
