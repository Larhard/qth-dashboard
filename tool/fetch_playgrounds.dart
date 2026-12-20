// Builds — and optionally publishes — the playground tables (OpenStreetMap
// leisure=playground): the bundled Europe file and the downloadable POI packs.
// See docs/playgrounds.md.
//
// Runs on a bare Dart SDK (no Flutter, no `pub get`): only dart: imports and
// RELATIVE imports of pure-Dart app files. So it works from the repo on the PC
// and unattended on a Linux server (cron / systemd timer):
//
//   dart tool/fetch_playgrounds.dart                        # europe → assets/refs/playground.tsv + dist/poi-packs
//   dart tool/fetch_playgrounds.dart --pack north-america   # → dist/poi-packs/playground-north-america.tsv.gz
//   dart tool/fetch_playgrounds.dart --pack all --publish-dir /var/www/qth/maps   # refresh + publish (cron)
//   dart tool/fetch_playgrounds.dart --countries SG --id singapore --name Singapore
//   docker run --rm -v "$PWD:/src" -w /src dart:stable dart tool/fetch_playgrounds.dart --pack all --source overpass ...
//
// Options:
//   --pack ID[,ID]     europe (default) | a pack id | all | all-downloadable   (see --list)
//   --countries CC,..  --id ID [--name NAME]   ad-hoc pack
//   --source S         auto (default) | overpass | geofabrik
//   --cache DIR        per-country cache + lock file (default .playgrounds_cache)
//   --max-age-days N   re-fetch a country whose cache is older (default 60) — incremental refresh
//   --refresh          ignore the cache (re-fetch every country)
//   --out-dir DIR      pack files + <id>.package.json (default dist/poi-packs)
//   --assets / --no-assets   write assets/refs/playground.tsv + manifest for europe
//                      (default: on when building europe without --publish-dir)
//   --publish-dir DIR  copy versioned pack files to DIR/v/<data-date>/ and merge them into
//                      DIR/catalog.json (atomic; map regions and other entries kept)
//   --base-url URL     prefix for the part URLs (default: relative to catalog.json, "v/…")
//   --keep-days N      keep superseded published files this long (default 14)
//   --endpoint URL     Overpass interpreter URL (repeatable; default overpass-api.de, private.coffee)
//   --pause-s N        pause between Overpass queries (default 15)
//   --osmium M         auto (default: local `osmium` if on PATH, else Docker if available,
//                      else no Geofabrik source) | local | docker
//   --docker-image I   image with osmium for --osmium docker (default qth-offline-maps:1)
//   --keep-pbf         keep downloaded .osm.pbf extracts in the cache
//   --log FILE         also append the log to FILE
//   --list             print the packs and exit
//
// Exit codes: 0 = every pack built (and published);
//   1 = partial: some packs failed (e.g. a country no source could serve) —
//       the others were written/published, the failed ones keep their
//       previous files and catalogue entries;
//   2 = failed: no pack built, publishing failed, or bad usage;
//   75 = another run holds the lock (skipped; EX_TEMPFAIL).
//
// Deterministic: rows sorted by OSM type + id, fixed number format, the header
// date / pack version come from the SOURCE data timestamp (Overpass
// /api/timestamp, the extract's replication timestamp), gzip with a fixed
// header. If a rebuild yields the same rows as the previous output, the
// previous file is kept byte for byte — so sha256 (and what phones see as
// "update available") changes only when the data does.
//
// Sources, per country (cached per country, so an interrupted run resumes):
//   overpass  — one `out center` CSV query per country (tiny download),
//               sequential with a pause, exponential back-off on 429/50x.
//               Public instances discourage bulk automated use and are often
//               at capacity, so `auto` tries each country there 3 times only.
//   geofabrik — the country's .osm.pbf from download.geofabrik.de (never a
//               file over 5 GB: larger countries use their sub-regions),
//               filtered with osmium. Reliable, but downloads whole extracts.
//   auto      — overpass, then geofabrik for countries overpass won't serve.

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import '../lib/models/ham_ref.dart';
import '../lib/models/map_catalog.dart';
import '../lib/refdata/playground_packs.dart';
import '../lib/refdata/playgrounds.dart';
import '../lib/refdata/poi_pack.dart';
import 'src/digest.dart';

const _userAgent = 'QTH-Dashboard playground data builder (+https://github.com/Larhard/qth-dashboard)';
const _maxExtractBytes = 5 * 1000 * 1000 * 1000; // never download a single file larger than this
const _geofabrikIndex = 'https://download.geofabrik.de/index-v1-nogeom.json';

class _Opts {
  List<String> packs = [bundledPlaygroundPack];
  List<String>? countries;
  String? id;
  String? name;
  String source = 'auto';
  String cache = '.playgrounds_cache';
  int maxAgeDays = 60;
  bool refresh = false;
  String outDir = 'dist/poi-packs';
  bool? assets;
  String? publishDir;
  String? baseUrl;
  int keepDays = 14;
  final endpoints = <String>[];
  int pauseS = 15;
  String osmium = 'auto';
  String dockerImage = 'qth-offline-maps:1';
  bool keepPbf = false;
  String? logPath;
}

IOSink? _logSink;

void _log(String s) {
  stdout.writeln(s);
  _logSink?.writeln(s);
}

void _warn(String s) {
  stderr.writeln(s);
  _logSink?.writeln(s);
}

Future<void> main(List<String> argv) async {
  final _Opts o;
  try {
    o = _parseArgs(argv);
  } on _Usage catch (e) {
    stderr.writeln('fetch_playgrounds: ${e.message}  (see --help)');
    exitCode = 2;
    return;
  }
  if (o.logPath != null) {
    File(o.logPath!).parent.createSync(recursive: true);
    _logSink = File(o.logPath!).openWrite(mode: FileMode.append);
  }
  final lock = _Lock('${o.cache}/fetch_playgrounds.lock');
  if (!lock.acquire()) {
    _warn('fetch_playgrounds: another run holds ${lock.path} — exiting');
    exitCode = 75; // EX_TEMPFAIL: the systemd unit / wrapper treat it as "skipped"
    await _logSink?.close();
    return;
  }
  try {
    exitCode = await _run(o);
  } catch (e, st) {
    _warn('fetch_playgrounds: FAILED: $e\n$st');
    exitCode = 2;
  } finally {
    lock.release();
    await _logSink?.flush();
    await _logSink?.close();
  }
}

Future<int> _run(_Opts o) async {
  _log('== fetch_playgrounds ${DateTime.now().toUtc().toIso8601String()} packs=${o.countries != null ? o.id : o.packs.join(',')} source=${o.source}');
  final List<PlaygroundPack> packs;
  if (o.countries != null) {
    packs = [PlaygroundPack(o.id!, o.name ?? o.id!, o.countries!, 0)];
  } else {
    packs = [
      for (final id in o.packs)
        if (id == 'all')
          ...playgroundPacks
        else if (id == 'all-downloadable')
          ...playgroundPacks.where((p) => !p.bundled)
        else
          playgroundPack(id) ?? (throw _Usage('unknown pack $id (see --list)')),
    ];
  }
  final b = _Builder(o);
  final built = <_Built>[];
  var failed = 0;
  for (final p in packs) {
    try {
      built.add(await b.buildPack(p));
    } catch (e) {
      failed++;
      _warn('✗ pack ${p.id} FAILED: $e');
    }
  }
  b.close();
  if (o.publishDir != null && built.isNotEmpty) {
    try {
      _publish(o, built);
    } catch (e) {
      _warn('✗ publish FAILED: $e');
      return 2;
    }
  }
  _log('== done: ${built.length} pack(s) ok, $failed failed');
  if (failed == 0) return 0;
  return built.isEmpty ? 2 : 1;
}

class _Usage implements Exception {
  final String message;
  _Usage(this.message);
}

_Opts _parseArgs(List<String> argv) {
  final o = _Opts();
  for (var i = 0; i < argv.length; i++) {
    final a = argv[i];
    String next() => i + 1 < argv.length ? argv[++i] : throw _Usage('missing value for $a');
    int nextInt() => int.tryParse(next()) ?? (throw _Usage('$a needs a number'));
    switch (a) {
      case '--pack':
        o.packs = next().split(',').map((s) => s.trim()).where((s) => s.isNotEmpty).toList();
      case '--countries':
        o.countries = next().split(',').map((s) => s.trim().toUpperCase()).where((s) => s.isNotEmpty).toList();
      case '--id':
        o.id = next();
      case '--name':
        o.name = next();
      case '--source':
        o.source = next();
        if (!{'auto', 'overpass', 'geofabrik'}.contains(o.source)) throw _Usage('bad --source ${o.source}');
      case '--cache':
        o.cache = next();
      case '--max-age-days':
        o.maxAgeDays = nextInt();
      case '--refresh':
        o.refresh = true;
      case '--out-dir':
        o.outDir = next();
      case '--assets':
        o.assets = true;
      case '--no-assets':
        o.assets = false;
      case '--publish-dir':
        o.publishDir = next();
      case '--base-url':
        o.baseUrl = next().replaceAll(RegExp(r'/+$'), '');
      case '--keep-days':
        o.keepDays = nextInt();
      case '--endpoint':
        o.endpoints.add(next());
      case '--pause-s':
        o.pauseS = nextInt();
      case '--osmium':
        o.osmium = next();
        if (!{'auto', 'local', 'docker'}.contains(o.osmium)) throw _Usage('bad --osmium ${o.osmium}');
      case '--docker-image':
        o.dockerImage = next();
      case '--keep-pbf':
        o.keepPbf = true;
      case '--log':
        o.logPath = next();
      case '--list':
        for (final p in playgroundPacks) {
          stdout.writeln('${p.id.padRight(24)} ${p.bundled ? 'bundled+published' : 'download         '} '
              '~${p.estimatedRows} rows  ${p.countries.join(',')}');
        }
        exit(0);
      case '-h' || '--help':
        stdout.writeln(File.fromUri(Platform.script).readAsLinesSync().takeWhile((l) => l.startsWith('//')).join('\n'));
        exit(0);
      default:
        throw _Usage('unknown argument: $a');
    }
  }
  if (o.countries != null && o.id == null) throw _Usage('--countries needs --id');
  if (o.endpoints.isEmpty) {
    o.endpoints.addAll(['https://overpass-api.de/api/interpreter', 'https://overpass.private.coffee/api/interpreter']);
  }
  return o;
}

/// Exclusive lock file; a lock older than 2 days is considered stale (a
/// crashed run) and taken over with a warning.
class _Lock {
  _Lock(this.path);
  final String path;
  bool _held = false;

  bool acquire() {
    final f = File(path)..parent.createSync(recursive: true);
    for (var attempt = 0; attempt < 2; attempt++) {
      try {
        f.createSync(exclusive: true);
        f.writeAsStringSync('pid $pid since ${DateTime.now().toUtc().toIso8601String()}\n');
        return _held = true;
      } on FileSystemException {
        if (!f.existsSync()) continue;
        if (DateTime.now().difference(f.lastModifiedSync()) > const Duration(days: 2)) {
          _warn('stale lock $path (${f.readAsStringSync().trim()}) — taking over');
          f.deleteSync();
          continue;
        }
        return false;
      }
    }
    return false;
  }

  void release() {
    if (_held && File(path).existsSync()) File(path).deleteSync();
    _held = false;
  }
}

/// A built pack (output file written).
class _Built {
  final PlaygroundPack pack;
  final String packId;
  final Uint8List data; // the published file (gzip)
  final String sha256;
  final Map<String, Object?> package;
  _Built(this.pack, this.packId, this.data, this.sha256, this.package);
}

/// A country's rows and the source data time.
class _CountryData {
  final List<Playground> rows;
  final DateTime sourceTime;
  _CountryData(this.rows, this.sourceTime);
}

/// yyyymmddHH of the source data time — the pack version.
int stampVersion(DateTime t) {
  final u = t.toUtc();
  return ((u.year * 100 + u.month) * 100 + u.day) * 100 + u.hour;
}

DateTime _fromVersion(int v) =>
    DateTime.utc(v ~/ 1000000, (v ~/ 10000) % 100, (v ~/ 100) % 100, v % 100);

class _Builder {
  _Builder(this.o) {
    _http.userAgent = _userAgent;
    _http.connectionTimeout = const Duration(seconds: 30);
  }

  final _Opts o;
  final _http = HttpClient();
  Map<String, Object?>? _index;
  DateTime? _lastOverpass;
  bool? _localOsmium;

  void close() => _http.close(force: true);

  Future<_Built> buildPack(PlaygroundPack pack) async {
    _log('== pack ${pack.id}: ${pack.countries.length} countries');
    final all = <Playground>[];
    final perCountry = <String, int>{};
    final failed = <String>[];
    DateTime? newest;
    for (final cc in pack.countries) {
      try {
        final d = await _country(cc);
        perCountry[cc] = d.rows.length;
        all.addAll(d.rows);
        if (newest == null || d.sourceTime.isAfter(newest)) newest = d.sourceTime;
      } catch (e) {
        failed.add(cc);
        _warn('  ✗ $cc: $e');
      }
    }
    if (failed.isNotEmpty) {
      throw StateError('countries failed: ${failed.join(',')} — re-run to resume (finished countries are cached)');
    }
    final packId = 'playground-${pack.id}';
    final dataTime = newest ?? DateTime.utc(1970);
    var text = encodePlaygroundFile(dataTime, all, meta: PoiPackMeta(packId, stampVersion(dataTime), pack.id));
    var bytes = Uint8List.fromList(utf8.encode(text));

    // Same rows as last time → keep the previous file byte for byte.
    final outFile = File('${o.outDir}/${playgroundPackFileName(pack.id)}');
    final prev = _readPrevious(outFile);
    if (prev != null && _body(prev) == _body(bytes)) {
      bytes = prev;
      text = utf8.decode(prev);
      _log('  unchanged since the previous build — keeping its file (same sha256)');
    }
    final header = RefFileHeader.parse(text.substring(0, text.indexOf('\n')))!;
    final meta = PoiPackMeta.of(bytes)!;
    final gz = deterministicGzip(bytes);
    final sha = sha256Hex(gz);
    _log('  per country: ${perCountry.entries.map((e) => '${e.key} ${e.value}').join(', ')}');
    _log('  ${pack.id}: ${header.count} playgrounds (${all.length - header.count} duplicate features dropped), '
        '${_mb(bytes.length)} raw, ${_mb(gz.length)} gzip, data ${_ymd(header.date)}, version ${meta.version}');

    if (o.assets ?? (pack.bundled && o.publishDir == null)) {
      if (pack.bundled) {
        final f = File('assets/refs/$bundledPlaygroundAsset');
        if (!f.existsSync() || _body(f.readAsBytesSync()) != _body(bytes) || f.lengthSync() != bytes.length) {
          f.writeAsBytesSync(bytes);
        }
        _updateManifest(header, bytes.length, meta);
        _log('✓ ${f.path} (manifest updated)');
      }
    }
    outFile.parent.createSync(recursive: true);
    _writeIfChanged(outFile, gz);
    final pkg = _packageJson(pack, header, meta, gz, sha, all);
    final pkgFile = File('${o.outDir}/$packId.package.json');
    _writeIfChanged(pkgFile, utf8.encode('${const JsonEncoder.withIndent('  ').convert(pkg)}\n'));
    _log('✓ ${outFile.path} (${_mb(gz.length)}, sha256 ${sha.substring(0, 12)}…) + ${pkgFile.path}');
    File('${o.cache}/report-${pack.id}.json')
      ..parent.createSync(recursive: true)
      ..writeAsStringSync(const JsonEncoder.withIndent('  ').convert({
        'pack': pack.id,
        'date': _ymd(header.date),
        'version': meta.version,
        'count': header.count,
        'rawBytes': bytes.length,
        'gzipBytes': gz.length,
        'sha256': sha,
        'perCountry': perCountry,
      }));
    return _Built(pack, packId, gz, sha, pkg);
  }

  /// The previous pack output (decompressed), if any.
  Uint8List? _readPrevious(File gzFile) {
    try {
      if (!gzFile.existsSync()) return null;
      return Uint8List.fromList(gzip.decode(gzFile.readAsBytesSync()));
    } catch (_) {
      return null;
    }
  }

  /// Rows only (after the header and #pack lines), for "did the data change".
  static String _body(Uint8List bytes) {
    final lines = const LineSplitter().convert(utf8.decode(bytes, allowMalformed: true));
    return lines.where((l) => !l.startsWith('#')).join('\n');
  }

  void _writeIfChanged(File f, List<int> data) {
    if (f.existsSync() && f.lengthSync() == data.length && sha256Hex(f.readAsBytesSync()) == sha256Hex(data)) return;
    final tmp = File('${f.path}.part')..writeAsBytesSync(data, flush: true);
    if (f.existsSync()) f.deleteSync(); // Windows: rename doesn't replace
    tmp.renameSync(f.path);
  }

  Map<String, Object?> _packageJson(
      PlaygroundPack pack, RefFileHeader header, PoiPackMeta meta, Uint8List gz, String sha, List<Playground> rows) {
    var w = 180.0, s = 90.0, e = -180.0, n = -90.0;
    for (final p in rows) {
      if (p.lon < w) w = p.lon;
      if (p.lon > e) e = p.lon;
      if (p.lat < s) s = p.lat;
      if (p.lat > n) n = p.lat;
    }
    double floor2(double v) => (v * 100).floorToDouble() / 100;
    double ceil2(double v) => (v * 100).ceilToDouble() / 100;
    final ok = rows.isNotEmpty && w < e && s < n;
    final name = playgroundPackFileName(pack.id);
    return {
      'kind': 'poi',
      'category': playgroundCategoryId,
      'id': meta.id,
      'name': 'Playgrounds — ${pack.name}',
      'description': 'OpenStreetMap leisure=playground: ${pack.countries.join(', ')}',
      'format': 'tsv.gz',
      'bounds': ok ? [floor2(w), floor2(s), ceil2(e), ceil2(n)] : [-180, -90, 180, 90],
      'count': header.count,
      'version': meta.version,
      'updated': _ymd(header.date),
      'attribution': '© OpenStreetMap contributors',
      'license': 'ODbL 1.0 (https://opendatacommons.org/licenses/odbl/1.0/)',
      'bytes': gz.length,
      'sha256': sha,
      'parts': [
        {'name': name, 'bytes': gz.length, 'sha256': sha},
      ],
    };
  }

  void _updateManifest(RefFileHeader header, int bytes, PoiPackMeta meta) {
    final f = File('assets/refs/manifest.json');
    final m = f.existsSync() ? (jsonDecode(f.readAsStringSync()) as Map<String, dynamic>) : <String, dynamic>{};
    final cats = (m['categories'] as Map?)?.cast<String, dynamic>() ?? <String, dynamic>{};
    cats[playgroundCategoryId] = {
      'date': _ymd(header.date),
      'count': header.count,
      'bytes': bytes,
      'pack': meta.id, // published under this id too; a newer installed copy replaces the bundled one
      'version': meta.version,
    };
    m['categories'] = cats;
    m['generated'] ??= _ymd(header.date);
    f.writeAsStringSync(const JsonEncoder.withIndent('  ').convert(m));
  }

  // ── one country, cached ───────────────────────────────────────────────────

  Future<_CountryData> _country(String cc) async {
    final cached = File('${o.cache}/countries/$cc.tsv');
    if (!o.refresh && cached.existsSync()) {
      final age = DateTime.now().difference(cached.lastModifiedSync()).inDays;
      if (age <= o.maxAgeDays) {
        final bytes = cached.readAsBytesSync();
        final text = utf8.decode(bytes);
        final rows = decodePlaygroundFile(text);
        final meta = PoiPackMeta.of(bytes);
        final header = RefFileHeader.parse(text.substring(0, text.indexOf('\n')));
        final t = meta != null && meta.version > 1000000000
            ? _fromVersion(meta.version)
            : (header?.date ?? cached.lastModifiedSync()).toUtc();
        _log('  · $cc ${rows.length} (cached, $age d old)');
        return _CountryData(rows, t);
      }
    }
    _CountryData? d;
    var via = '';
    final geofabrik = o.source != 'overpass' && await _geofabrikAvailable();
    if (o.source == 'geofabrik' && !geofabrik) throw StateError('no osmium (local or Docker) for --source geofabrik');
    if (o.source != 'geofabrik') {
      d = await _overpassCountry(cc, attempts: geofabrik ? 3 : 8);
      via = 'overpass';
    }
    if (d == null && geofabrik) {
      d = await _geofabrikCountry(cc);
      via = 'geofabrik';
    }
    if (d == null) throw StateError('no source could serve $cc');
    if (d.rows.isEmpty) _warn('  ! $cc: 0 playgrounds — check the ISO code / area');
    cached.parent.createSync(recursive: true);
    final tmp = File('${cached.path}.part')
      ..writeAsStringSync(
          encodePlaygroundFile(d.sourceTime, d.rows, meta: PoiPackMeta('country-$cc', stampVersion(d.sourceTime), via)));
    if (cached.existsSync()) cached.deleteSync();
    tmp.renameSync(cached.path);
    _log('  ✓ $cc ${d.rows.length} ($via, data ${d.sourceTime.toIso8601String()})');
    return d;
  }

  // ── Overpass ──────────────────────────────────────────────────────────────

  /// Rows, or null when no endpoint answered within [attempts] tries.
  Future<_CountryData?> _overpassCountry(String cc, {required int attempts}) async {
    final query = overpassAreaCsvQuery(cc);
    var wait = Duration(seconds: o.pauseS * 2);
    for (var a = 0; a < attempts; a++) {
      final ep = o.endpoints[a % o.endpoints.length];
      await _politePause();
      try {
        final (status, body) = await _post(ep, query, const Duration(minutes: 16));
        _lastOverpass = DateTime.now();
        if (status == 200 && !isOverpassErrorBody(body)) {
          return _CountryData(parseOverpassCsv(body), await _overpassTimestamp(ep));
        }
        final why = status == 200
            ? body.split('\n').firstWhere((l) => l.contains('rror') || l.startsWith('#'), orElse: () => 'error page')
            : 'HTTP $status';
        _warn('    $cc @ ${Uri.parse(ep).host}: ${why.trim()} — retry in ${wait.inSeconds}s');
      } catch (e) {
        _lastOverpass = DateTime.now();
        _warn('    $cc @ ${Uri.parse(ep).host}: $e — retry in ${wait.inSeconds}s');
      }
      if (a + 1 < attempts) {
        await Future<void>.delayed(wait);
        wait = Duration(seconds: (wait.inSeconds * 2).clamp(0, 600));
      }
    }
    return null;
  }

  /// The database time of the Overpass instance (`/api/timestamp`); now if
  /// it can't be read.
  Future<DateTime> _overpassTimestamp(String interpreterUrl) async {
    try {
      final url = interpreterUrl.replaceFirst(RegExp(r'/interpreter$'), '/timestamp');
      final req = await _http.getUrl(Uri.parse(url));
      final res = await req.close().timeout(const Duration(seconds: 30));
      final body = (await res.transform(utf8.decoder).join()).trim();
      final t = DateTime.tryParse(body);
      if (res.statusCode == 200 && t != null) return t.toUtc();
    } catch (_) {}
    _warn('    (no Overpass timestamp — using the current time)');
    return DateTime.now().toUtc();
  }

  Future<void> _politePause() async {
    final last = _lastOverpass;
    if (last == null) return;
    final left = Duration(seconds: o.pauseS) - DateTime.now().difference(last);
    if (left > Duration.zero) await Future<void>.delayed(left);
  }

  Future<(int, String)> _post(String url, String query, Duration timeout) async {
    final req = await _http.postUrl(Uri.parse(url));
    req.headers.contentType = ContentType('application', 'x-www-form-urlencoded', charset: 'utf-8');
    req.write('data=${Uri.encodeQueryComponent(query)}');
    final res = await req.close().timeout(timeout);
    final body = await res.transform(utf8.decoder).join().timeout(timeout);
    return (res.statusCode, body);
  }

  // ── Geofabrik + osmium ────────────────────────────────────────────────────

  Future<_CountryData?> _geofabrikCountry(String cc) async {
    final regions = await _extractsFor(cc);
    if (regions.isEmpty) {
      _warn('    $cc: no Geofabrik extract carries this ISO code');
      return null;
    }
    final out = <Playground>[];
    DateTime? newest;
    for (final r in regions) {
      final e = await _extract(r.id, r.url);
      out.addAll(e.rows);
      if (newest == null || e.sourceTime.isAfter(newest)) newest = e.sourceTime;
    }
    return _CountryData(out, newest!);
  }

  Future<Map<String, Object?>> _geofabrik() async {
    if (_index != null) return _index!;
    final f = File('${o.cache}/geofabrik-index.json');
    if (!f.existsSync() || DateTime.now().difference(f.lastModifiedSync()).inDays > 7) {
      f.parent.createSync(recursive: true);
      await _download(_geofabrikIndex, f);
    }
    return _index = (jsonDecode(f.readAsStringSync()) as Map).cast<String, Object?>();
  }

  /// Extract (id, pbf url) list covering [cc]: the most specific Geofabrik
  /// region tagged with the code, or its sub-regions when it is over 5 GB.
  Future<List<({String id, String url})>> _extractsFor(String cc) async {
    final feats = ((await _geofabrik())['features'] as List).cast<Map>();
    List<String> isoOf(Map p) => [
          ...((p['iso3166-1:alpha2'] as List?) ?? const []).map((e) => '$e'),
          ...((p['iso3166-2'] as List?) ?? const []).map((e) => '$e'),
        ];
    final cands = [
      for (final f in feats)
        if (isoOf(f['properties'] as Map).contains(cc)) (f['properties'] as Map).cast<String, Object?>(),
    ]..sort((a, b) {
        final c = isoOf(a).length.compareTo(isoOf(b).length);
        return c != 0 ? c : '${a['id']}'.compareTo('${b['id']}');
      });
    if (cands.isEmpty) return const [];
    Future<List<({String id, String url})>> expand(Map<String, Object?> p) async {
      final id = '${p['id']}';
      final url = '${((p['urls'] as Map?) ?? const {})['pbf'] ?? ''}';
      final size = await _headSize(url);
      if (size != null && size <= _maxExtractBytes) return [(id: id, url: url)];
      final kids = [
        for (final f in feats)
          if ((f['properties'] as Map)['parent'] == id) (f['properties'] as Map).cast<String, Object?>(),
      ];
      if (kids.isEmpty) throw StateError('$id is ${_mb(size ?? 0)} and has no sub-regions — refusing (> 5 GB)');
      _log('    $id is ${_mb(size ?? 0)} > 5 GB → ${kids.length} sub-regions');
      return [for (final k in kids) ...await expand(k)];
    }

    return expand(cands.first);
  }

  final _extracted = <String, _CountryData>{};

  Future<bool> _useLocalOsmium() async {
    if (_localOsmium != null) return _localOsmium!;
    if (o.osmium != 'auto') return _localOsmium = o.osmium == 'local';
    return _localOsmium = await _runs('osmium', ['--version']);
  }

  bool? _geofabrikOk;

  /// osmium usable locally or through Docker (else the Geofabrik source is off).
  Future<bool> _geofabrikAvailable() async =>
      _geofabrikOk ??= await _useLocalOsmium() || (o.osmium != 'local' && await _runs('docker', ['version']));

  static Future<bool> _runs(String exe, List<String> args) async {
    try {
      return (await Process.run(exe, args)).exitCode == 0;
    } catch (_) {
      return false;
    }
  }

  Future<_CountryData> _extract(String id, String url) async {
    final done = _extracted[id];
    if (done != null) return done; // e.g. two ISO codes served by one extract
    final dir = Directory('${o.cache}/pbf')..createSync(recursive: true);
    final name = id.replaceAll('/', '_');
    final local = File('${dir.path}/$name.osm.pbf');
    if (!local.existsSync()) {
      _log('    ↓ $id (${_mb(await _headSize(url) ?? 0)})');
      await _download(url, local);
    }
    final sw = Stopwatch()..start();
    final String w;
    final List<String> cmd;
    final script = 'osmium tags-filter -O -o {w}/$name-pg.osm.pbf {w}/$name.osm.pbf nwr/leisure=playground && '
        'osmium export -O -f geojsonseq -a type,id -o {w}/$name-pg.geojsonseq {w}/$name-pg.osm.pbf && '
        'osmium fileinfo -g header.option.osmosis_replication_timestamp {w}/$name.osm.pbf';
    if (await _useLocalOsmium()) {
      w = dir.absolute.path;
      cmd = ['sh', '-c', script.replaceAll('{w}', w)];
    } else {
      w = '/w';
      cmd = ['docker', 'run', '--rm', '-v', '${dir.absolute.path}:/w', '--entrypoint', 'sh', o.dockerImage, '-c',
        script.replaceAll('{w}', w)];
    }
    final r = await Process.run(cmd.first, cmd.sublist(1));
    if (r.exitCode != 0) throw StateError('osmium failed for $id: ${r.stderr}');
    final ts = DateTime.tryParse('${r.stdout}'.trim().split('\n').last.trim())?.toUtc();
    if (ts == null) _warn('    (no replication timestamp in $id — using the file time)');
    final seq = File('${dir.path}/$name-pg.geojsonseq');
    final rows = [
      for (final line in seq.readAsLinesSync())
        if (playgroundFromGeoJsonFeature(line) case final p?) p,
    ];
    _log('    osmium $id: ${rows.length} features in ${sw.elapsed.inSeconds}s');
    final time = ts ?? local.lastModifiedSync().toUtc();
    for (final f in [seq, File('${dir.path}/$name-pg.osm.pbf'), if (!o.keepPbf) local]) {
      if (f.existsSync()) f.deleteSync();
    }
    return _extracted[id] = _CountryData(rows, time);
  }

  Future<int?> _headSize(String url) async {
    try {
      final req = await _http.headUrl(Uri.parse(url));
      final res = await req.close();
      await res.drain<void>();
      return res.contentLength >= 0 ? res.contentLength : null;
    } catch (_) {
      return null;
    }
  }

  /// Resumable download (HTTP Range) into [dest] via `<dest>.part`.
  Future<void> _download(String url, File dest) async {
    final part = File('${dest.path}.part');
    for (var attempt = 1;; attempt++) {
      try {
        final have = part.existsSync() ? part.lengthSync() : 0;
        final req = await _http.getUrl(Uri.parse(url));
        if (have > 0) req.headers.set(HttpHeaders.rangeHeader, 'bytes=$have-');
        final res = await req.close();
        if (res.statusCode == 416) break; // already complete
        if (res.statusCode != 200 && res.statusCode != 206) {
          await res.drain<void>();
          throw HttpException('HTTP ${res.statusCode}', uri: Uri.parse(url));
        }
        final sink = part.openWrite(mode: res.statusCode == 206 ? FileMode.append : FileMode.write);
        await res.timeout(const Duration(seconds: 120)).pipe(sink);
        break;
      } catch (e) {
        if (attempt >= 5) rethrow;
        _warn('    download $url: $e — retry $attempt/5 in ${10 * attempt}s');
        await Future<void>.delayed(Duration(seconds: 10 * attempt));
      }
    }
    if (dest.existsSync()) dest.deleteSync();
    part.renameSync(dest.path);
  }
}

// ── publishing (self-hosted server) ─────────────────────────────────────────

/// Copies each pack into [_Opts.publishDir] under a VERSIONED path
/// `v/<data-date>/playground-<id>-<version>.tsv.gz` (a phone mid-download
/// keeps its file), verifies its sha256, then MERGES the entries into
/// `catalog.json` (temp file + atomic rename; map regions and other packs are
/// kept). Part URLs are relative to catalog.json (`v/…`) unless --base-url is
/// given. Files no longer referenced are pruned [_Opts.keepDays] after they
/// were superseded (tracked in `.superseded.json`); only `playground-*` files
/// under `v/` are ever touched.
void _publish(_Opts o, List<_Built> built) {
  final dir = Directory(o.publishDir!)..createSync(recursive: true);
  final catFile = File('${dir.path}/catalog.json');
  var catalog = catFile.existsSync() ? MapCatalog.parse(catFile.readAsStringSync()) : const MapCatalog();
  final old = catalog.encode();
  for (final b in built) {
    final version = b.package['version'];
    final rel = 'v/${b.package['updated']}/${b.packId}-$version.tsv.gz';
    final target = File('${dir.path}/$rel')..parent.createSync(recursive: true);
    final name = rel;
    if (!(target.existsSync() && sha256Hex(target.readAsBytesSync()) == b.sha256)) {
      final tmp = File('${target.path}.part')..writeAsBytesSync(b.data, flush: true);
      if (sha256Hex(tmp.readAsBytesSync()) != b.sha256) {
        tmp.deleteSync();
        throw StateError('$name: sha256 mismatch after writing');
      }
      if (target.existsSync()) target.deleteSync();
      tmp.renameSync(target.path);
      _log('  published $name');
    }
    final entry = MapCatalogPoiPack.fromJson({
      ...b.package,
      'parts': [
        {'url': o.baseUrl == null ? rel : '${o.baseUrl}/$rel', 'bytes': b.data.length, 'sha256': b.sha256},
      ],
    });
    catalog = catalog.withPoiPack(entry);
  }
  final now = DateTime.now().toUtc();
  if (catalog.encode() != old) {
    catalog = MapCatalog(
        format: catalog.format, generated: _ymd(now), regions: catalog.regions, poiPacks: catalog.poiPacks);
    final text = catalog.encode();
    MapCatalog.parse(text); // what we publish is what the phone reads
    final tmp = File('${catFile.path}.tmp')..writeAsStringSync(text, flush: true);
    tmp.renameSync(catFile.path); // atomic on POSIX
    _log('✓ ${catFile.path} updated (${catalog.poiPacks.length} POI pack(s))');
  } else {
    _log('· ${catFile.path} unchanged');
  }
  _prune(o, dir, catalog, now);
}

void _prune(_Opts o, Directory dir, MapCatalog catalog, DateTime now) {
  // Referenced files as "v/<date>/<name>" (the last 3 URL path segments).
  final referenced = {
    for (final p in catalog.poiPacks)
      for (final part in p.parts)
        if (Uri.parse(part.url).pathSegments case final s when s.length >= 3) s.sublist(s.length - 3).join('/'),
  };
  final trackFile = File('${dir.path}/.superseded.json');
  final track = trackFile.existsSync()
      ? (jsonDecode(trackFile.readAsStringSync()) as Map).cast<String, Object?>()
      : <String, Object?>{};
  final pattern = RegExp(r'^playground-.+-\d+\.tsv\.gz$');
  final vDir = Directory('${dir.path}/v');
  final files = vDir.existsSync() ? vDir.listSync(recursive: true).whereType<File>() : const <File>[];
  for (final f in files) {
    final segs = f.uri.pathSegments;
    if (segs.length < 3 || !pattern.hasMatch(segs.last)) continue;
    final name = 'v/${segs[segs.length - 2]}/${segs.last}';
    if (referenced.contains(name)) {
      track.remove(name);
      continue;
    }
    final since = DateTime.tryParse('${track[name] ?? ''}');
    if (since == null) {
      track[name] = now.toIso8601String();
    } else if (now.difference(since).inDays >= o.keepDays) {
      f.deleteSync();
      track.remove(name);
      _log('  pruned $name (superseded ${_ymd(since)})');
    }
  }
  track.removeWhere((k, _) => !File('${dir.path}/$k').existsSync());
  trackFile.writeAsStringSync(const JsonEncoder.withIndent('  ').convert(track));
  if (vDir.existsSync()) {
    for (final d in vDir.listSync().whereType<Directory>()) {
      if (d.listSync().isEmpty) d.deleteSync();
    }
  }
}

String _mb(int bytes) =>
    bytes < 1e6 ? '${(bytes / 1e3).toStringAsFixed(1)} kB' : '${(bytes / 1e6).toStringAsFixed(1)} MB';

String _ymd(DateTime d) => d.toIso8601String().substring(0, 10);
