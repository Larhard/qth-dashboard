// Builds the park and lake activation zones from OpenStreetMap: parks for
// every `ZoneKind.insideArea` reference of lib/refdata/activation_rules.dart
// (POTA, WWFF, ZLOTA parks), lakes + band for every "within N m of the
// water's edge" reference (`radius` with `zoneFromPoint: false`: LLOTA,
// ZLOTA lakes) → dist/park-zones/index.json + <program>-<group>.bin chunks.
// See docs/park-zones.md (method, format, how to run it in Docker).
//
// Runs on a bare Dart SDK (no Flutter, no `pub get`). Stages, each resumable:
//   1. source   the planet (downloaded into --work in parallel ranged parts,
//               resumed per part, md5-checked) or a local --pbf extract
//   2. extract  osmium tags-filter (parks, protected areas, water bodies when
//               lakes are in scope, elements carrying a program's
//               `communication:amateur_radio:*` tag) + osmium export
//               → <work>/<source>-parks.geojsonseq (skipped when its .done.json
//               marker matches the source)
//   3. build    scan → match every reference → lakes: grow by the band with
//               GEOS (tool/park_zones/buffer_zones.py, python3 + GDAL, as in
//               the qth-offline-maps image) → simplify → chunks → validate →
//               publish to --out (unchanged content: nothing written)
//
//   dart tool/park_zones/build_park_zones.dart                      # world (downloads the ~97 GB planet)
//   dart tool/park_zones/build_park_zones.dart --pbf poland.osm.pbf --countries PL --out dist/park-zones-pl
//   dart tool/park_zones/build_park_zones.dart --features parks.geojsonseq --out /tmp/pz
//
// Options:
//   --refs DIR          reference tables (default assets/refs)
//   --work DIR          downloads + intermediates (default .park_zones_cache)
//   --pbf FILE          use this .osm.pbf instead of the planet
//   --planet-url URL    (default https://planet.openstreetmap.org/pbf/planet-latest.osm.pbf)
//   --connections N     parallel download connections (default 6)
//   --keep-pbf          keep the downloaded planet after extraction (default: delete)
//   --features FILE     skip stages 1–2: scan this osmium geojsonseq
//   --index-type T      osmium node-location index (default sparse_mem_array)
//   --countries CC,..   only references of these countries (proof runs; scope
//                       is recorded and checked by the shrink guard)
//   --programs a,b      only these programs (default: every insideArea program)
//   --out DIR           output (default dist/park-zones)
//   --report FILE       run report (default <out>-report.json)
//   --python EXE        python with GDAL/OGR for the lake buffer (default python3)
//   --allow-shrink      accept > 10 % fewer matched zones than the previous output
//   --download-only / --extract-only
//   --log FILE          also append the log to FILE
// Exit codes: 0 ok (or unchanged), 1 failed, 2 bad usage.

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import '../../lib/map/park_boundary.dart' show ParkPolygon;
import '../../lib/refdata/park_zones.dart';
import 'park_zones_lib.dart';

class _Opts {
  String refs = 'assets/refs';
  String work = '.park_zones_cache';
  String? pbf;
  String planetUrl = 'https://planet.openstreetmap.org/pbf/planet-latest.osm.pbf';
  int connections = 6;
  bool keepPbf = false;
  String? features;
  String indexType = 'sparse_mem_array';
  List<String> countries = const [];
  List<String> programs = const [];
  String out = 'dist/park-zones';
  String? report;
  bool allowShrink = false;
  bool downloadOnly = false;
  bool extractOnly = false;
  String? log;
  String python = 'python3';
}

class _Usage implements Exception {
  final String m;
  _Usage(this.m);
}

IOSink? _logSink;

void _log(String s) {
  final line = '${DateTime.now().toUtc().toIso8601String().substring(0, 19)}Z $s';
  stdout.writeln(line);
  _logSink?.writeln(line);
}

Future<void> main(List<String> argv) async {
  final _Opts o;
  try {
    o = _parse(argv);
  } on _Usage catch (e) {
    stderr.writeln('usage: ${e.m}');
    exitCode = 2;
    return;
  }
  if (o.log != null) _logSink = File(o.log!).openWrite(mode: FileMode.append);
  try {
    await _run(o);
  } catch (e, st) {
    _log('FAILED: $e');
    stderr.writeln(st);
    exitCode = 1;
  } finally {
    await _logSink?.flush();
    await _logSink?.close();
  }
}

_Opts _parse(List<String> a) {
  final o = _Opts();
  for (var i = 0; i < a.length; i++) {
    String next() => i + 1 < a.length ? a[++i] : throw _Usage('${a[i]} needs a value');
    switch (a[i]) {
      case '--refs':
        o.refs = next();
      case '--work':
        o.work = next();
      case '--pbf':
        o.pbf = next();
      case '--planet-url':
        o.planetUrl = next();
      case '--connections':
        o.connections = int.tryParse(next()) ?? (throw _Usage('bad --connections'));
      case '--keep-pbf':
        o.keepPbf = true;
      case '--features':
        o.features = next();
      case '--index-type':
        o.indexType = next();
      case '--countries':
        o.countries = [for (final c in next().split(',')) if (c.trim().isNotEmpty) c.trim().toUpperCase()];
      case '--programs':
        o.programs = [for (final c in next().split(',')) if (c.trim().isNotEmpty) c.trim().toLowerCase()];
      case '--out':
        o.out = next();
      case '--report':
        o.report = next();
      case '--allow-shrink':
        o.allowShrink = true;
      case '--download-only':
        o.downloadOnly = true;
      case '--extract-only':
        o.extractOnly = true;
      case '--log':
        o.log = next();
      case '--python':
        o.python = next();
      default:
        throw _Usage('unknown option ${a[i]}');
    }
  }
  return o;
}

Future<void> _run(_Opts o) async {
  final total = Stopwatch()..start();
  Directory(o.work).createSync(recursive: true);

  // References first (cheap) — the osmium filter needs the program keys.
  final tables = <String, String>{};
  for (final f in Directory(o.refs).listSync().whereType<File>()) {
    final n = f.uri.pathSegments.last;
    if (n.endsWith('.tsv') && n != 'playground.tsv') tables[n.substring(0, n.length - 4)] = f.readAsStringSync();
  }
  var refs = zoneRefsFromTables(tables);
  if (o.programs.isNotEmpty) refs = [for (final r in refs) if (o.programs.contains(r.program)) r];
  final pota = tables['pota'] == null ? <RefPoint>[] : parseRefsTsv('pota', tables['pota']!);
  assignCountries(refs, pota);
  if (o.countries.isNotEmpty) refs = [for (final r in refs) if (o.countries.contains(r.country)) r];
  if (refs.isEmpty) throw StateError('no park or lake references in scope');
  final byProg = <String, int>{};
  for (final r in refs) {
    byProg[r.program] = (byProg[r.program] ?? 0) + 1;
  }
  _log('references in scope: ${refs.length} $byProg (${refs.where((r) => r.kind == ZoneRefKind.lake).length} lakes)');
  final scanner = ParkScanner(refs);

  // 1–2. Source and extraction.
  String? osmTime;
  late String sourceName;
  late File seq;
  if (o.features != null) {
    seq = File(o.features!);
    sourceName = seq.uri.pathSegments.last;
  } else {
    File? pbf;
    var downloaded = false;
    if (o.pbf != null) {
      pbf = File(o.pbf!);
      if (!pbf.existsSync()) throw StateError('no such file ${o.pbf}');
    } else {
      final dl = await _downloadPlanet(o);
      if (dl.extracted != null) {
        // This planet was extracted (and deleted) by an earlier run.
        if (o.downloadOnly || o.extractOnly) return;
        seq = dl.extracted!;
        final m = jsonDecode(File('${seq.path}.done.json').readAsStringSync()) as Map;
        osmTime = m['osmTimestamp'] as String?;
        sourceName = seq.uri.pathSegments.last.replaceAll('-parks.geojsonseq', '.osm.pbf');
        _log('extract: up to date (${seq.path}, ${_mb(seq.lengthSync())}; the planet was deleted after extraction)');
      }
      pbf = dl.pbf;
      downloaded = true;
    }
    if (pbf != null) {
      if (o.downloadOnly) return;
      sourceName = pbf.uri.pathSegments.last;
      final x = await _extract(o, pbf, scanner.osmRefKeys, water: scanner.hasLakes);
      seq = x.seq;
      osmTime = x.osmTime;
      if (downloaded && !o.keepPbf && pbf.existsSync()) {
        _log('deleting the planet (${_gb(pbf.lengthSync())}); --keep-pbf keeps it');
        pbf.deleteSync();
      }
      if (o.extractOnly) return;
    }
  }

  // 3. Scan.
  var sw = Stopwatch()..start();
  final size = seq.lengthSync();
  var nextLog = 0;
  forEachLine(seq, (line, read) {
    scanner.addLineBytes(line);
    if (read >= nextLog) {
      _log('  scan ${(100 * read / math.max(1, size)).toStringAsFixed(0)} % · ${scanner.lines} lines · '
          '${scanner.kept} kept (${scanner.keptPoints} pts)');
      nextLog += 1 << 30;
    }
  });
  final scanS = sw.elapsedMilliseconds / 1000;
  _log('scan: ${scanner.lines} lines, ${scanner.relevant} park/water/tagged, ${scanner.decoded} decoded, '
      '${scanner.kept} kept (${scanner.keptPoints} points), ${scanner.tagFar} tag hits beyond '
      '${const ParkZoneParams().tagSearchM} m — ${scanS.toStringAsFixed(1)} s');

  // Match + geometry.
  sw = Stopwatch()..start();
  final matches = <RefMatch>[];
  for (var i = 0; i < refs.length; i++) {
    matches.add(matchRef(refs[i]));
    refs[i].tagCands.clear(); // free candidates as we go
    refs[i].cands.clear();
    if ((i + 1) % 20000 == 0) _log('  matched ${i + 1}/${refs.length}');
  }
  final matchS = sw.elapsedMilliseconds / 1000;
  sw = Stopwatch()..start();
  final results = await finishMatches(matches, (jobs) => _pythonBuffer(o, jobs));
  final geomS = sw.elapsedMilliseconds / 1000;

  final scope = o.countries.isEmpty ? 'world' : 'countries:${o.countries.join(',')}';
  final set = buildChunks(results, extra: {
    'scope': scope,
    if (o.programs.isNotEmpty) 'programsScope': o.programs,
    'source': 'OpenStreetMap ($sourceName)',
    if (osmTime != null) 'osmTimestamp': osmTime,
  });
  final today = DateTime.now().toUtc().toIso8601String().substring(0, 10);
  final pub = publishParkZones(Directory(o.out), set, allowShrink: o.allowShrink, generated: today);
  final bytes = set.chunks.fold<int>(0, (n, c) => n + c.bytes.length);
  final largest = set.chunks.isEmpty ? null : (set.chunks.toList()..sort((a, b) => b.bytes.length - a.bytes.length)).first;
  _log(pub.changed
      ? 'published version ${pub.version} to ${o.out}: ${set.chunks.length} chunks, ${_mb(bytes)}'
          '${pub.removed.isEmpty ? '' : ', removed ${pub.removed.length} stale'}'
      : 'unchanged (version ${pub.version}): nothing written');

  // Report.
  final per = <String, Map<String, int>>{};
  for (final r in results) {
    final m = per.putIfAbsent(r.ref.program, () => {'refs': 0, 'tag': 0, 'name': 0, 'contains': 0, 'none': 0, 'ambiguous': 0, 'points': 0});
    m['refs'] = m['refs']! + 1;
    m[r.match.name] = m[r.match.name]! + 1;
    m['points'] = m['points']! + r.pointCount;
  }
  final reasons = <String, int>{};
  for (final r in results) {
    if (r.reason.isNotEmpty) reasons[r.reason] = (reasons[r.reason] ?? 0) + 1;
  }
  final regions = (set.index['regions'] as Map).map((k, v) => MapEntry(k, {'name': v['name'], 'kind': v['kind'],
        'bytes': v['bytes'], 'refs': v['refs'], 'zones': v['zones']}));
  final report = {
    'scope': scope,
    'source': sourceName,
    'osmTimestamp': osmTime,
    'version': pub.version,
    'changed': pub.changed,
    'seconds': {'scan': scanS, 'match': matchS, 'geometry': geomS, 'total': total.elapsedMilliseconds / 1000},
    'scan': {
      'lines': scanner.lines,
      'decoded': scanner.decoded,
      'relevant': scanner.relevant,
      'kept': scanner.kept,
      'keptPoints': scanner.keptPoints,
      'tagBeyondSearch': scanner.tagFar,
    },
    'programs': per,
    'reasons': reasons,
    'bytes': bytes,
    'chunks': set.chunks.length,
    'largestChunk': largest == null ? null : {'file': largest.file, 'bytes': largest.bytes.length},
    'regions': regions,
    'coarse': [
      for (final r in results)
        if (r.entry.flags & ParkZone.flagCoarse != 0) '${r.ref.program}:${r.ref.ref} ${r.entry.toleranceM} m',
    ],
    'noZone': [
      for (final r in results)
        if (r.entry.parts.isEmpty) '${r.ref.program}:${r.ref.ref}\t${r.match.name}\t${r.reason}\t${r.ref.name}',
    ],
  };
  final rf = File(o.report ?? '${o.out}-report.json');
  rf.parent.createSync(recursive: true);
  rf.writeAsStringSync(const JsonEncoder.withIndent(' ').convert(report));
  for (final e in per.entries) {
    _log('  ${e.key}: ${e.value}');
  }
  _log('reasons: $reasons');
  _log('done in ${(total.elapsedMilliseconds / 1000).toStringAsFixed(0)} s; report ${rf.path}');
}

String _mb(int b) => '${(b / 1e6).toStringAsFixed(1)} MB';
String _gb(int b) => '${(b / 1e9).toStringAsFixed(1)} GB';

// ── Stage 2: osmium ──────────────────────────────────────────────────────────

/// Bumped when the filter / export arguments change (invalidates markers).
const _extractVersion = 2;

/// Calls [f] with every line of [file] (a view, valid during the call) and
/// the bytes read so far. Reads 16 MB blocks; no per-line decoding.
void forEachLine(File file, void Function(Uint8List line, int read) f) {
  final raf = file.openSync();
  try {
    var buf = Uint8List(16 << 20);
    var have = 0, read = 0;
    while (true) {
      if (have == buf.length) {
        final bigger = Uint8List(buf.length * 2)..setRange(0, have, buf); // a line > the block
        buf = bigger;
      }
      final n = raf.readIntoSync(buf, have);
      if (n == 0) break;
      read += n;
      have += n;
      var start = 0;
      for (var i = have - n; i < have; i++) {
        if (buf[i] == 0x0A) {
          if (i > start) f(Uint8List.sublistView(buf, start, i), read);
          start = i + 1;
        }
      }
      buf.setRange(0, have - start, buf, start);
      have -= start;
    }
    if (have > 0) f(Uint8List.sublistView(buf, 0, have), read);
  } finally {
    raf.closeSync();
  }
}

/// Lake bands via tool/park_zones/buffer_zones.py (GEOS through GDAL/OGR).
Future<List<List<ParkPolygon>>> _pythonBuffer(_Opts o, List<({List<ParkPolygon> polys, int meters})> jobs) async {
  final w = Directory(o.work).absolute;
  final script = File('${File(Platform.script.toFilePath()).parent.path}/buffer_zones.py').path;
  _log('lakes: buffering ${jobs.length} water bodies (GEOS)');
  final sw = Stopwatch()..start();
  final out = await bufferViaScript(jobs, w, (i, o2) => _sh([o.python, script, '${w.path}/$i', '${w.path}/$o2']));
  _log('lakes: buffered in ${sw.elapsed.inSeconds} s');
  return out;
}

Future<({File seq, String? osmTime})> _extract(_Opts o, File pbf, List<String> refKeys, {required bool water}) async {
  final base = pbf.uri.pathSegments.last.replaceAll(RegExp(r'\.osm\.pbf$'), '');
  final w = Directory(o.work).absolute.path;
  final filtered = '$w/$base-parks.osm.pbf';
  final seq = File('$w/$base-parks.geojsonseq');
  final marker = File('${seq.path}.done.json');
  final vals = parkTagValues.toList()..sort();
  final exprs = [
    'wr/boundary=${vals.join(',')}',
    'wr/leisure=${vals.join(',')}',
    if (water) ...['wr/natural=water', 'wr/natural=bay', 'wr/landuse=reservoir', 'wr/waterway=riverbank', 'wr/water'],
    for (final k in refKeys) 'wr/$k',
  ];
  final want = {
    'source': pbf.absolute.path,
    'size': pbf.lengthSync(),
    'modified': pbf.lastModifiedSync().toUtc().toIso8601String(),
    'filter': exprs,
    'version': _extractVersion,
  };
  if (marker.existsSync() && seq.existsSync()) {
    final m = jsonDecode(marker.readAsStringSync()) as Map;
    if (jsonEncode(m['input']) == jsonEncode(want)) {
      _log('extract: up to date (${seq.path}, ${_mb(seq.lengthSync())})');
      return (seq: seq, osmTime: m['osmTimestamp'] as String?);
    }
  }
  if (marker.existsSync()) marker.deleteSync();
  final sw = Stopwatch()..start();
  // Sub-step marker: a finished tags-filter is not redone when only the
  // export failed (e.g. out of memory on the world run).
  final fMarker = File('$filtered.done.json');
  String? ts;
  if (fMarker.existsSync() && File(filtered).existsSync() &&
      jsonEncode((jsonDecode(fMarker.readAsStringSync()) as Map)['input']) == jsonEncode(want)) {
    ts = (jsonDecode(fMarker.readAsStringSync()) as Map)['osmTimestamp'] as String?;
    _log('extract: tags-filter up to date ($filtered)');
  } else {
    if (fMarker.existsSync()) fMarker.deleteSync();
    try {
      final r = await Process.run('osmium', ['fileinfo', '-g', 'header.option.osmosis_replication_timestamp', pbf.path]);
      final t = '${r.stdout}'.trim();
      ts = t.isEmpty ? null : t;
    } catch (_) {}
    _log('extract: osmium tags-filter ${pbf.path} (${_gb(pbf.lengthSync())})');
    await _sh(['osmium', 'tags-filter', '--overwrite', '-f', 'pbf', '-o', '$filtered.tmp', pbf.path, ...exprs]);
    File('$filtered.tmp').renameSync(filtered);
    fMarker.writeAsStringSync(jsonEncode({'input': want, 'osmTimestamp': ts}));
  }
  _log('extract: osmium export (${_mb(File(filtered).lengthSync())} filtered) after ${sw.elapsed.inMinutes} min');
  final tmp = '${seq.path}.tmp';
  await _sh(['osmium', 'export', '--overwrite', '-f', 'geojsonseq', '--geometry-types', 'polygon', '-a', 'type,id',
    '-i', o.indexType, '-o', tmp, filtered]);
  File(tmp).renameSync(seq.path);
  marker.writeAsStringSync(jsonEncode({'input': want, 'osmTimestamp': ts, 'seconds': sw.elapsed.inSeconds}));
  _log('extract: ${seq.path} ${_mb(seq.lengthSync())} in ${sw.elapsed.inMinutes} min (OSM data of $ts)');
  return (seq: seq, osmTime: ts);
}

Future<void> _sh(List<String> cmd) async {
  final p = await Process.start(cmd.first, cmd.sublist(1));
  final err = StringBuffer();
  p.stdout.drain<void>();
  await p.stderr.transform(utf8.decoder).forEach(err.write);
  final code = await p.exitCode;
  if (code != 0) throw StateError('${cmd.take(2).join(' ')} failed ($code): $err');
}

// ── Stage 1: planet download ─────────────────────────────────────────────────

/// Downloads the planet into --work: resolves the "latest" redirect to the
/// dated file, fetches it in parts of [_partBytes] over N connections (each
/// part file resumed by its length, `If-Range` on the ETag so a changed file
/// is never spliced), then concatenates the parts and checks the md5.
/// When that planet was already extracted (and deleted), returns the
/// extraction instead.
Future<({File? pbf, File? extracted})> _downloadPlanet(_Opts o) async {
  final http = HttpClient()
    ..userAgent = 'qth-dashboard park-zones builder'
    ..connectionTimeout = const Duration(seconds: 60);
  try {
    final head = await http.headUrl(Uri.parse(o.planetUrl));
    final res = await head.close();
    await res.drain<void>();
    if (res.statusCode != 200) throw StateError('HEAD ${o.planetUrl}: HTTP ${res.statusCode}');
    var url = Uri.parse(o.planetUrl);
    for (final r in res.redirects) {
      url = url.resolveUri(r.location);
    }
    final size = res.contentLength;
    final etag = res.headers.value('etag') ?? res.headers.value('last-modified') ?? '';
    if (size <= 0) throw StateError('no size for $url');
    final name = url.pathSegments.last;
    final w = Directory(o.work).absolute.path;
    final done = File('$w/$name');
    if (done.existsSync() && done.lengthSync() == size) {
      _log('planet: $name already downloaded');
      return (pbf: done, extracted: null);
    }
    // A finished extraction of this planet makes the download unnecessary.
    final base = name.replaceAll(RegExp(r'\.osm\.pbf$'), '');
    final seq = File('$w/$base-parks.geojsonseq');
    if (seq.existsSync() && File('${seq.path}.done.json').existsSync()) return (pbf: null, extracted: seq);
    final metaF = File('$w/$name.download.json');
    final meta = {'url': '$url', 'size': size, 'etag': etag, 'partBytes': _partBytes};
    if (metaF.existsSync() && jsonEncode(jsonDecode(metaF.readAsStringSync())) != jsonEncode(meta)) {
      _log('planet: the remote file changed — restarting the download');
      _deleteParts(w, name);
    }
    metaF.writeAsStringSync(jsonEncode(meta));
    final n = (size + _partBytes - 1) ~/ _partBytes;
    _log('planet: $url ${_gb(size)} in $n parts over ${o.connections} connections');
    final sw = Stopwatch()..start();
    var next = 0, got = 0;
    for (var i = 0; i < n; i++) {
      final f = File(_partPath(w, name, i));
      if (f.existsSync()) got += f.lengthSync();
    }
    final startGot = got;
    final ticker = Timer.periodic(const Duration(minutes: 1), (_) {
      final mbs = (got - startGot) / 1e6 / math.max(1, sw.elapsed.inSeconds);
      final eta = mbs <= 0 ? '?' : '${((size - got) / 1e6 / mbs / 60).toStringAsFixed(0)} min';
      _log('  planet ${(100 * got / size).toStringAsFixed(1)} % · ${mbs.toStringAsFixed(1)} MB/s · ETA $eta');
    });
    Future<void> worker() async {
      while (true) {
        final i = next++;
        if (i >= n) return;
        final start = i * _partBytes, end = math.min(size, start + _partBytes) - 1;
        await _fetchPart(http, url, etag, File(_partPath(w, name, i)), start, end, (k) => got += k);
      }
    }

    try {
      await Future.wait([for (var c = 0; c < o.connections; c++) worker()]);
    } finally {
      ticker.cancel();
    }
    _log('planet: downloaded in ${sw.elapsed.inMinutes} min; joining parts');
    final tmp = File('$w/$name.joining');
    final sink = tmp.openWrite();
    for (var i = 0; i < n; i++) {
      await sink.addStream(File(_partPath(w, name, i)).openRead());
    }
    await sink.flush();
    await sink.close();
    if (tmp.lengthSync() != size) throw StateError('joined size ${tmp.lengthSync()} != $size');
    try {
      await _checkMd5(http, o.planetUrl, url, tmp, name);
    } on StateError {
      _deleteParts(w, name);
      rethrow;
    }
    tmp.renameSync(done.path);
    _deleteParts(w, name);
    metaF.deleteSync();
    return (pbf: done, extracted: null);
  } finally {
    http.close(force: true);
  }
}

const _partBytes = 1 << 30; // 1 GiB

String _partPath(String w, String name, int i) => '$w/$name.part${i.toString().padLeft(4, '0')}';

void _deleteParts(String w, String name) {
  for (final f in Directory(w).listSync().whereType<File>()) {
    final n = f.uri.pathSegments.last;
    if (n.startsWith('$name.part') || n == '$name.joining') f.deleteSync();
  }
}

Future<void> _fetchPart(HttpClient http, Uri url, String etag, File f, int start, int end, void Function(int) progress) async {
  final want = end - start + 1;
  for (var attempt = 1;; attempt++) {
    final have = f.existsSync() ? f.lengthSync() : 0;
    if (have == want) return;
    if (have > want) {
      f.deleteSync();
      continue;
    }
    try {
      final req = await http.getUrl(url);
      req.headers.set('Range', 'bytes=${start + have}-$end');
      if (etag.isNotEmpty) req.headers.set('If-Range', etag);
      final res = await req.close();
      if (res.statusCode == 200) {
        await res.drain<void>();
        throw StateError('the remote file changed during the download (HTTP 200 to a ranged request); rerun');
      }
      if (res.statusCode != 206) {
        await res.drain<void>();
        throw HttpException('HTTP ${res.statusCode}');
      }
      final sink = f.openWrite(mode: FileMode.append);
      try {
        // A stalled connection (e.g. after the PC slept) fails after 2 min.
        await for (final b in res.timeout(const Duration(minutes: 2))) {
          sink.add(b);
          progress(b.length);
        }
      } finally {
        await sink.flush();
        await sink.close();
      }
    } on StateError {
      rethrow;
    } catch (e) {
      if (attempt >= 30) rethrow;
      final wait = math.min(300, 5 * attempt);
      _log('  part ${f.uri.pathSegments.last}: $e — retry in $wait s');
      await Future<void>.delayed(Duration(seconds: wait));
    }
  }
}

Future<void> _checkMd5(HttpClient http, String planetUrl, Uri url, File f, String name) async {
  String? want;
  // The checksum sits next to the dated file on the planet host (the file
  // itself may be redirected to a mirror / S3 that has none).
  for (final u in {Uri.parse(planetUrl).resolve('$name.md5'), Uri.parse('$url.md5')}) {
    try {
      final req = await http.getUrl(u);
      final res = await req.close();
      final body = await res.transform(utf8.decoder).join();
      if (res.statusCode == 200) want = RegExp(r'^[0-9a-f]{32}').stringMatch(body.trim());
    } catch (_) {}
    if (want != null) break;
  }
  if (want == null) {
    _log('planet: no .md5 published — not verified (osmium fails on a corrupt file)');
    return;
  }
  _log('planet: checking the md5');
  String got;
  try {
    if (Platform.isWindows) {
      final r = await Process.run('certutil', ['-hashfile', f.path, 'MD5']);
      got = RegExp(r'^[0-9a-fA-F ]{32,47}$', multiLine: true).stringMatch('${r.stdout}')?.replaceAll(' ', '').toLowerCase() ?? '';
    } else {
      final r = await Process.run('md5sum', [f.path]);
      got = '${r.stdout}'.split(' ').first.trim();
    }
  } catch (_) {
    _log('planet: md5sum / certutil not available — not verified');
    return;
  }
  if (got != want) {
    f.deleteSync();
    throw StateError('$name: md5 $got != $want — download deleted; rerun to fetch it again');
  }
  _log('planet: md5 ok');
}
