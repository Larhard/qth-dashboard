// Builds the offline world basemap the app bundles (assets/basemap/*.bin plus
// assets/basemap/manifest.json) from Natural Earth (public domain) GeoJSON.
//
// One file per level of detail (LOD), each with land + coastline + lakes +
// country borders + rivers:
//   world_110m.bin   zoom 0–3.99   Natural Earth 1:110m
//   world_50m.bin    zoom 4–6.99   Natural Earth 1:50m
//   world_10m.bin    zoom ≥ 7      Natural Earth 1:10m
// Geometry is Douglas–Peucker simplified per LOD, quantized and delta/varint
// encoded by the SAME codec the app decodes with (lib/refdata/basemap.dart).
// Big polygons are cut into grid cells so the map can cull them by bbox.
//
// Usage (from the project root; network needed only for this build step):
//   dart run tool/fetch_basemap.dart
//   dart run tool/fetch_basemap.dart --only 10m          # one LOD
//   dart run tool/fetch_basemap.dart --out assets/basemap --cache .dart_tool/basemap_cache
//   dart run tool/fetch_basemap.dart --offline           # use the cache only
//
// Downloads are cached (default .dart_tool/basemap_cache) so re-tuning
// tolerances does not hit GitHub again.

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:qth_dashboard/refdata/basemap.dart';

const _base = 'https://raw.githubusercontent.com/nvkelso/natural-earth-vector/master/geojson';

/// Hard cap for the whole assets/basemap folder (APK size budget).
const _budgetBytes = 5 * 1024 * 1024;

class _Lod {
  final String id; // '110m', '50m', '10m'
  final int minZoom, maxZoom;
  final int scale; // units per degree
  final double tol; // Douglas–Peucker tolerance, degrees
  final double clipCell; // grid cell for cutting big polygons, 0 = none
  const _Lod(this.id, this.minZoom, this.maxZoom, this.scale, this.tol, this.clipCell);
}

const _lods = [
  _Lod('110m', 0, 4, 1000, 0.05, 0),
  _Lod('50m', 4, 7, 10000, 0.01, 15),
  _Lod('10m', 7, BasemapLayer.unbounded, 10000, 0.0015, 5),
];

/// Natural Earth theme per layer kind.
const _themes = {
  BasemapKind.land: 'land',
  BasemapKind.coastline: 'coastline',
  BasemapKind.lake: 'lakes',
  BasemapKind.border: 'admin_0_boundary_lines_land',
  BasemapKind.river: 'rivers_lake_centerlines',
};

const _lineChunk = 256; // max points per stored polyline piece

Future<void> main(List<String> args) async {
  var outDir = 'assets/basemap';
  var cacheDir = '.dart_tool/basemap_cache';
  var offline = false;
  Set<String>? only;
  for (var i = 0; i < args.length; i++) {
    final a = args[i];
    String next() => i + 1 < args.length ? args[++i] : _die('missing value for $a');
    switch (a) {
      case '--out':
        outDir = next();
      case '--cache':
        cacheDir = next();
      case '--only':
        only = next().split(',').map((s) => s.trim()).toSet();
      case '--offline':
        offline = true;
      case '-h' || '--help':
        stdout.writeln('dart run tool/fetch_basemap.dart [--only 110m,50m,10m] [--out dir] [--cache dir] [--offline]');
        return;
      default:
        _die('unknown argument: $a');
    }
  }

  final out = Directory(outDir)..createSync(recursive: true);
  final cache = Directory(cacheDir)..createSync(recursive: true);
  final client = HttpClient()..userAgent = 'QTH-Dashboard basemap builder';
  final sources = <String>[];

  try {
    for (final lod in _lods) {
      if (only != null && !only.contains(lod.id)) continue;
      stdout.writeln('LOD ${lod.id} (zoom ${lod.minZoom}–${lod.maxZoom == BasemapLayer.unbounded ? '∞' : lod.maxZoom})');
      final layers = <BasemapSourceLayer>[];
      for (final e in _themes.entries) {
        final name = 'ne_${lod.id}_${e.value}.geojson';
        final url = '$_base/$name';
        sources.add(url);
        final text = await _cached(client, url, File('${cache.path}/$name'), offline);
        final layer = _buildLayer(e.key, lod, jsonDecode(text) as Map<String, dynamic>);
        final pts = layer.features.fold<int>(0, (n, f) => n + f.parts.fold<int>(0, (m, p) => m + p.length ~/ 2));
        stdout.writeln('  ${e.key.name.padRight(9)} ${layer.features.length.toString().padLeft(6)} features '
            '${pts.toString().padLeft(8)} points');
        layers.add(layer);
      }
      final bytes = encodeBasemap(layers);
      final f = File('${out.path}/world_${lod.id}.bin')..writeAsBytesSync(bytes);
      // Self-check: what we wrote decodes.
      final back = Basemap.decode(f.readAsBytesSync());
      stdout.writeln('  → ${f.path}  ${_kb(bytes.length)}  (${back.featureCount} features, '
          '${back.pointCount} points after quantization)');
    }
  } finally {
    client.close();
  }

  // Manifest lists every LOD file present (so --only keeps the others).
  final files = <Map<String, Object>>[];
  var total = 0;
  for (final lod in _lods) {
    final f = File('${out.path}/world_${lod.id}.bin');
    if (!f.existsSync()) continue;
    final len = f.lengthSync();
    total += len;
    files.add({'file': 'world_${lod.id}.bin', 'minZoom': lod.minZoom, 'maxZoom': lod.maxZoom, 'bytes': len});
  }
  final manifest = {
    'format': Basemap.formatVersion,
    'generated': DateTime.now().toUtc().toIso8601String().substring(0, 10),
    'source': 'Natural Earth (public domain), naturalearthdata.com, via github.com/nvkelso/natural-earth-vector',
    'files': files,
  };
  final mf = File('${out.path}/manifest.json')
    ..writeAsStringSync(const JsonEncoder.withIndent('  ').convert(manifest));
  total += mf.lengthSync();
  stdout.writeln('Total ${out.path}: ${_kb(total)} (budget ${_kb(_budgetBytes)})');
  if (total > _budgetBytes) {
    stderr.writeln('✗ over budget — raise tolerances / drop layers');
    exitCode = 1;
  }
}

BasemapSourceLayer _buildLayer(BasemapKind kind, _Lod lod, Map<String, dynamic> geojson) {
  final feats = <BasemapSourceFeature>[];
  for (final f in (geojson['features'] as List).cast<Map<String, dynamic>>()) {
    final geom = f['geometry'] as Map<String, dynamic>?;
    if (geom == null) continue;
    final props = (f['properties'] as Map?) ?? const {};
    final minZoom = (props['min_zoom'] as num?)?.toDouble() ?? 0;
    final type = geom['type'] as String;
    final c = geom['coordinates'] as List;
    if (kind.isPolygon) {
      final polys = switch (type) {
        'Polygon' => [c],
        'MultiPolygon' => c,
        _ => const <List>[],
      };
      for (final p in polys.cast<List>()) {
        final rings = [for (final r in p.cast<List>()) simplifyLine(_flat(r), lod.tol)];
        if (rings.isEmpty || rings.first.length < 8) continue; // < 4 points incl. closing
        final pieces = lod.clipCell > 0 ? clipPolygonToGrid(rings, lod.clipCell) : [rings];
        for (final piece in pieces) {
          feats.add(BasemapSourceFeature(piece, minZoom: minZoom));
        }
      }
    } else {
      final lines = switch (type) {
        'LineString' => [c],
        'MultiLineString' => c,
        _ => const <List>[],
      };
      for (final l in lines.cast<List>()) {
        final s = simplifyLine(_flat(l), lod.tol);
        if (s.length < 4) continue;
        for (final chunk in chunkLine(s, _lineChunk)) {
          feats.add(BasemapSourceFeature([chunk], minZoom: minZoom));
        }
      }
    }
  }
  return BasemapSourceLayer(
    kind: kind,
    minZoom: lod.minZoom,
    maxZoom: lod.maxZoom,
    scale: lod.scale,
    clipped: kind.isPolygon && lod.clipCell > 0,
    features: feats,
  );
}

List<double> _flat(List pts) {
  final out = <double>[];
  for (final p in pts.cast<List>()) {
    out
      ..add((p[0] as num).toDouble().clamp(-180.0, 180.0))
      ..add((p[1] as num).toDouble().clamp(-90.0, 90.0));
  }
  return out;
}

Future<String> _cached(HttpClient client, String url, File cache, bool offline) async {
  if (cache.existsSync() && cache.lengthSync() > 0) return cache.readAsStringSync();
  if (offline) _die('not cached: ${cache.path}');
  stdout.write('  ↓ $url … ');
  final res = await (await client.getUrl(Uri.parse(url))).close();
  if (res.statusCode != 200) throw HttpException('HTTP ${res.statusCode}', uri: Uri.parse(url));
  final bytes = await res.fold<BytesBuilder>(BytesBuilder(copy: false), (b, d) => b..add(d));
  final data = bytes.takeBytes();
  cache.writeAsBytesSync(data);
  stdout.writeln(_kb(data.length));
  return utf8.decode(data);
}

String _kb(int bytes) => '${(bytes / 1024).toStringAsFixed(0)} KB';

Never _die(String msg) {
  stderr.writeln('fetch_basemap: $msg');
  exit(64);
}
