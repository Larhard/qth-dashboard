// Builds — and optionally publishes — the playground tables (OpenStreetMap
// leisure=playground): the bundled world file and the (optional) regional POI packs.
// See docs/playgrounds.md.
//
// Runs on a bare Dart SDK (no Flutter, no `pub get`): only dart: imports and
// RELATIVE imports of pure-Dart app files. So it works from the repo on the PC
// and unattended on a Linux server (cron / systemd timer):
//
//   dart tool/fetch_playgrounds.dart                        # world → assets/refs/playground.tsv + dist/poi-packs
//   dart tool/fetch_playgrounds.dart --cache-only           # world from the per-country cache only (no network)
//   dart tool/fetch_playgrounds.dart --pack north-america   # → dist/poi-packs/playground-north-america.tsv.gz
//   dart tool/fetch_playgrounds.dart --pack all --publish-dir /home/qth/maps   # refresh + publish (cron)
//   dart tool/fetch_playgrounds.dart --countries SG --id singapore --name Singapore
//   docker run --rm -v "$PWD:/src" -w /src dart:stable dart tool/fetch_playgrounds.dart --pack all --source overpass ...
//
// Options:
//   --pack ID[,ID]     world (default; bundled) | a pack id | all (world + regions) |
//                      all-downloadable (the regional packs)   (see --list)
//   --countries CC,..  --id ID [--name NAME]   ad-hoc pack
//   --source S         auto (default) | overpass | geofabrik
//   --cache DIR        per-country cache + lock file (default .playgrounds_cache)
//   --max-age-days N   re-fetch a country whose cache is older (default 60) — incremental refresh
//   --refresh          ignore the cache (re-fetch every country)
//   --cache-only       never use the network: every country comes from the cache,
//                      whatever its age; a country missing from the cache fails its pack
//   --out-dir DIR      pack files + <id>.package.json (default dist/poi-packs)
//   --assets / --no-assets   write assets/refs/playground.tsv + manifest for world
//                      (default: on when building world without --publish-dir)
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
//   --allow-shrink     accept a country answer with 0 rows or < 50% of its cached count
//                      (otherwise such an answer is a FAILED attempt: the previous cache
//                      is kept and the pack fails — manual runs only)
//   --mirror URL       extract mirror tried first with Geofabrik's paths (default
//                      https://download.openstreetmap.fr/extracts/ — measured 3–6× faster);
//                      '' = Geofabrik only
//   --min-free-disk S  keep at least S free (default 1G): checked before downloading an
//                      extract and before publishing — if short, abort, previous data kept
//                      (env QTH_FAKE_FREE_BYTES=N|unknown overrides the probe, for tests)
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
// "update available") changes only when the data does. Changed rows always get
// a version above the previous one (also when the data time is the same), and
// a published versioned file is never overwritten with other bytes.
//
// Safety: an Overpass answer must end with its `out count` footer matching the
// rows (else truncated → retried); a country answer with 0 rows or < 50% of its
// cached count fails (previous cache kept; --allow-shrink to accept).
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
import 'src/playground_build.dart';

export 'src/playground_build.dart' show stampVersion;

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
  /// Never fetch: every country from the cache (any age).
  bool cacheOnly = false;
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
  /// Accept a country answer with 0 rows or less than half the cached count.
  bool allowShrink = false;
  String? logPath;
  /// Free disk space to keep on the publish / cache file system (bytes).
  int minFreeDisk = 1000 * 1000 * 1000;
  /// Extract mirror tried before Geofabrik (same paths); '' = Geofabrik only.
  String mirror = 'https://download.openstreetmap.fr/extracts/';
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
          ...[worldPlaygroundPack, ...playgroundPacks]
        else if (id == 'all-downloadable')
          ...playgroundPacks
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
  _log('== done: ${built.length} pack(s) ok, $failed failed; cache ${_mb(_dirBytes(Directory('${o.cache}/countries')))}; '
      'peak RSS ${_mb(ProcessInfo.maxRss)}');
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
      case '--cache-only':
        o.cacheOnly = true;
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
      case '--allow-shrink':
        o.allowShrink = true;
      case '--mirror':
        o.mirror = next();
      case '--min-free-disk':
        o.minFreeDisk = _parseSize(next()) ?? (throw _Usage('--min-free-disk takes e.g. 1G, 500M or bytes'));
      case '--log':
        o.logPath = next();
      case '--list':
        for (final p in [worldPlaygroundPack, ...playgroundPacks]) {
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
  if (o.cacheOnly && o.refresh) throw _Usage('--cache-only and --refresh exclude each other');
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

/// A country's encoded (sorted, de-duplicated) table, as cached.
class _CountryFile {
  final Uint8List bytes;
  final DateTime sourceTime;
  final int count;
  _CountryFile(this.bytes, this.sourceTime, this.count);
}

/// Merges normalized playground files whose rows are sorted by (type, id)
/// — as [encodePlaygroundFile] writes them — into one sorted body (rows +
/// line breaks, no header). A ref present in several files is kept once (the
/// first file's row). Streaming over the byte arrays: no per-row objects.
({Uint8List body, int count, ({double w, double s, double e, double n})? bounds}) mergeSortedRows(
    List<Uint8List> files) {
  // A binary min-heap of the cursors, ordered by (type, id, file index): the
  // world pack merges ~250 country files, so a linear scan of every cursor
  // per row would cost ~250 comparisons per row. Ties go to the earlier file.
  final heap = <_RowCursor>[
    for (var i = 0; i < files.length; i++)
      if ((_RowCursor(files[i])..order = i..next()) case final c when !c.done) c,
  ];
  bool less(_RowCursor a, _RowCursor b) =>
      a.type != b.type ? a.type < b.type : (a.id != b.id ? a.id < b.id : a.order < b.order);
  void down(int i) {
    while (true) {
      final l = 2 * i + 1, r = l + 1;
      var m = i;
      if (l < heap.length && less(heap[l], heap[m])) m = l;
      if (r < heap.length && less(heap[r], heap[m])) m = r;
      if (m == i) return;
      final t = heap[i];
      heap[i] = heap[m];
      heap[m] = t;
      i = m;
    }
  }

  for (var i = heap.length ~/ 2 - 1; i >= 0; i--) {
    down(i);
  }
  final out = BytesBuilder(); // copies each row: no per-row views kept alive
  var count = 0;
  int? lastType, lastId;
  var w = 180.0, s = 90.0, e = -180.0, n = -90.0;
  while (heap.isNotEmpty) {
    final best = heap.first;
    if (best.type != lastType || best.id != lastId) {
      out
        ..add(Uint8List.sublistView(best.bytes, best.start, best.end))
        ..addByte(0x0A);
      count++;
      lastType = best.type;
      lastId = best.id;
      final (lat, lon) = best.latLon();
      if (lat < s) s = lat;
      if (lat > n) n = lat;
      if (lon < w) w = lon;
      if (lon > e) e = lon;
    }
    best.next();
    if (best.done) {
      final last = heap.removeLast();
      if (heap.isNotEmpty) {
        heap[0] = last;
        down(0);
      }
    } else {
      down(0);
    }
  }
  return (body: out.takeBytes(), count: count, bounds: count == 0 ? null : (w: w, s: s, e: e, n: n));
}

class _RowCursor {
  _RowCursor(this.bytes);
  final Uint8List bytes;
  /// Index of the file (ties between files go to the lower one).
  int order = 0;
  int _pos = 0;
  int start = 0, end = 0, type = 0, id = 0;
  bool done = false;

  /// Moves to the next data row (skips '#' lines, empty and malformed ones).
  void next() {
    while (_pos < bytes.length) {
      final s = _pos;
      var e = s;
      while (e < bytes.length && bytes[e] != 0x0A) {
        e++;
      }
      _pos = e + 1;
      if (e > s && bytes[e - 1] == 0x0D) e--;
      if (e - s < 2 || bytes[s] == 0x23) continue;
      final t = switch (bytes[s]) { 0x6E => 0, 0x77 => 1, 0x72 => 2, _ => -1 }; // n w r
      if (t < 0) continue;
      var i = s + 1, v = 0;
      while (i < e && bytes[i] >= 0x30 && bytes[i] <= 0x39) {
        v = v * 10 + bytes[i] - 0x30;
        i++;
      }
      if (i == s + 1 || i >= e || bytes[i] != 0x09) continue;
      start = s;
      end = e;
      type = t;
      id = v;
      return;
    }
    done = true;
  }

  (double, double) latLon() {
    final cols = String.fromCharCodes(bytes, start, end).split('\t');
    return (double.tryParse(cols.length > 2 ? cols[2] : '') ?? 0, double.tryParse(cols.length > 3 ? cols[3] : '') ?? 0);
  }
}

/// True when two normalized files have the same rows (ignoring the header
/// and #pack lines) — "did the data change".
bool sameBody(Uint8List a, Uint8List b) {
  final ia = _bodyStart(a), ib = _bodyStart(b);
  if (a.length - ia != b.length - ib) return false;
  for (var k = 0; k < a.length - ia; k++) {
    if (a[ia + k] != b[ib + k]) return false;
  }
  return true;
}

int _bodyStart(Uint8List b) {
  var i = 0;
  while (i < b.length && b[i] == 0x23) {
    while (i < b.length && b[i] != 0x0A) {
      i++;
    }
    i++;
  }
  return i.clamp(0, b.length);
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
  int _overpassFailsInRow = 0, _overpassSkip = 0;

  void close() => _http.close(force: true);

  Future<_Built> buildPack(PlaygroundPack pack) async {
    _log('== pack ${pack.id}: ${pack.countries.length} countries');
    final files = <Uint8List>[];
    final perCountry = <String, int>{};
    final failed = <String>[];
    DateTime? newest;
    for (final cc in pack.countries) {
      try {
        final d = await _country(cc);
        perCountry[cc] = d.count;
        files.add(d.bytes);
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
    // Streaming k-way merge of the (sorted) country files: no row objects,
    // memory ≈ the compressed inputs + the output bytes.
    final merged = mergeSortedRows(files);
    files.clear();
    Uint8List assemble(int version) => _assemble(
        RefFileHeader(playgroundCategoryId, dataTime, merged.count), PoiPackMeta(packId, version, pack.id), merged.body);
    var bytes = assemble(stampVersion(dataTime));

    // Same rows as last time → keep the previous file byte for byte. Changed
    // rows → a version above the previous one even when the source time is
    // the same (e.g. one country re-fetched from the same snapshot), so a
    // changed file never reuses a published versioned path.
    final outFile = File('${o.outDir}/${playgroundPackFileName(pack.id)}');
    final prev = _readPrevious(outFile) ?? _readPublished(packId);
    if (prev != null && sameBody(prev, bytes)) {
      bytes = prev;
      _log('  unchanged since the previous build — keeping its file (same sha256)');
    } else if (prev != null) {
      final version = nextPackVersion(dataTime, PoiPackMeta.of(prev)?.version);
      if (version != stampVersion(dataTime)) {
        _log('  rows changed with the same data time — version bumped to $version');
        bytes = assemble(version);
      }
    }
    final header = refFileHeaderOf(bytes)!;
    final meta = PoiPackMeta.of(bytes)!;
    final gz = deterministicGzip(bytes);
    final sha = sha256Hex(gz);
    final total = perCountry.values.fold(0, (a, b) => a + b);
    _log('  per country: ${perCountry.entries.map((e) => '${e.key} ${e.value}').join(', ')}');
    _log('  ${pack.id}: ${header.count} playgrounds (${total - header.count} duplicates across countries dropped), '
        '${_mb(bytes.length)} raw, ${_mb(gz.length)} gzip, data ${_ymd(header.date)}, version ${meta.version}');

    if (o.assets ?? (pack.bundled && o.publishDir == null)) {
      if (pack.bundled) {
        final f = File('assets/refs/$bundledPlaygroundAsset')..parent.createSync(recursive: true);
        _writeIfChanged(f, bytes);
        _updateManifest(header, bytes.length, meta);
        _log('✓ ${f.path} (manifest updated)');
      }
    }
    outFile.parent.createSync(recursive: true);
    _writeIfChanged(outFile, gz);
    final pkg = _packageJson(pack, header, meta, gz, sha, merged.bounds);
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

  static Uint8List _assemble(RefFileHeader h, PoiPackMeta meta, Uint8List body) {
    final b = BytesBuilder(copy: false)
      ..add(utf8.encode('${h.encode()}\n${meta.encode()}\n'))
      ..add(body);
    return b.takeBytes();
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

  /// The pack as currently published in --publish-dir (decompressed), when
  /// the out-dir copy is gone: so a rebuild still compares against (and
  /// versions above) what phones see.
  Uint8List? _readPublished(String packId) {
    final dir = o.publishDir;
    if (dir == null) return null;
    try {
      final cat = File('$dir/catalog.json');
      if (!cat.existsSync()) return null;
      final pack = MapCatalog.parse(cat.readAsStringSync()).poiPack(packId);
      if (pack == null || pack.parts.length != 1) return null;
      final s = Uri.parse(pack.parts.single.url).pathSegments;
      if (s.length < 3) return null;
      return _readPrevious(File('$dir/${s.sublist(s.length - 3).join('/')}'));
    } catch (_) {
      return null;
    }
  }

  void _writeIfChanged(File f, List<int> data) {
    if (f.existsSync() && f.lengthSync() == data.length && sha256Hex(f.readAsBytesSync()) == sha256Hex(data)) return;
    final tmp = File('${f.path}.part')..writeAsBytesSync(data, flush: true);
    if (f.existsSync()) f.deleteSync(); // Windows: rename doesn't replace
    tmp.renameSync(f.path);
  }

  Map<String, Object?> _packageJson(PlaygroundPack pack, RefFileHeader header, PoiPackMeta meta, Uint8List gz,
      String sha, ({double w, double s, double e, double n})? bounds) {
    double floor2(double v) => (v * 100).floorToDouble() / 100;
    double ceil2(double v) => (v * 100).ceilToDouble() / 100;
    final b = bounds;
    final ok = b != null && b.w < b.e && b.s < b.n;
    final name = playgroundPackFileName(pack.id);
    return {
      'kind': 'poi',
      'category': playgroundCategoryId,
      'id': meta.id,
      'name': 'Playgrounds — ${pack.name}',
      'description': 'OpenStreetMap leisure=playground: ${pack.countries.join(', ')}',
      'format': 'tsv.gz',
      'bounds': ok ? [floor2(b.w), floor2(b.s), ceil2(b.e), ceil2(b.n)] : [-180, -90, 180, 90],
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

  // ── one country, cached (gzip) ────────────────────────────────────────────

  File _cacheFile(String cc) => File('${o.cache}/countries/$cc.tsv.gz');

  Future<_CountryFile> _country(String cc) async {
    final cached = _cacheFile(cc);
    final legacy = File('${o.cache}/countries/$cc.tsv'); // uncompressed cache of older tool versions
    final have = cached.existsSync() ? cached : (legacy.existsSync() ? legacy : null);
    if (o.cacheOnly && have == null) throw StateError('$cc is not in the cache (--cache-only: no network)');
    if (!o.refresh && have != null) {
      final age = DateTime.now().difference(have.lastModifiedSync()).inDays;
      if (age <= o.maxAgeDays || o.cacheOnly) {
        var bytes = have.readAsBytesSync();
        if (isGzip(bytes)) bytes = Uint8List.fromList(gzip.decode(bytes));
        final meta = PoiPackMeta.of(bytes);
        final header = refFileHeaderOf(bytes);
        final t = meta != null && meta.version > 1000000000
            ? _fromVersion(meta.version)
            : (header?.date ?? have.lastModifiedSync()).toUtc();
        if (have == legacy) {
          // Older tool versions kept the cache uncompressed: convert it (same mtime, so its age is kept).
          final mtime = legacy.lastModifiedSync();
          _writeIfChanged(cached, deterministicGzip(bytes));
          cached.setLastModifiedSync(mtime);
          legacy.deleteSync();
        }
        _log('  · $cc ${header?.count ?? '?'} (cached, $age d old)');
        return _CountryFile(bytes, t, header?.count ?? 0);
      }
    }
    // The previous cached count (even when stale): a fresh answer with no
    // rows, or less than half of it, is a failed attempt (an empty or
    // truncated Overpass answer must not wipe a country from the packs).
    final previousCount = have == null ? null : _cachedCount(have);
    String? suspicious(_CountryData d) => shrinkProblem(d.rows.length, previousCount, allowShrink: o.allowShrink);
    _CountryData? d;
    var via = '';
    final geofabrik = o.source != 'overpass' && await _geofabrikAvailable();
    if (o.source == 'geofabrik' && !geofabrik) throw StateError('no osmium (local or Docker) for --source geofabrik');
    // Circuit breaker: after 2 countries in a row that Overpass wouldn't
    // serve, skip it for the next 6 (then probe again) — each failed country
    // costs minutes of back-off.
    final skipOverpass = geofabrik && o.source == 'auto' && _overpassSkip > 0;
    if (skipOverpass) _overpassSkip--;
    if (o.source != 'geofabrik' && !skipOverpass) {
      d = await _overpassCountry(cc, attempts: geofabrik ? 3 : 8);
      via = 'overpass';
      final why = d == null ? null : suspicious(d);
      if (why != null) {
        _warn('    $cc via Overpass: $why');
        d = null;
      }
      if (d == null) {
        if (++_overpassFailsInRow >= 2) {
          _overpassSkip = 6;
          _overpassFailsInRow = 0;
          _warn('  Overpass keeps failing — using extracts for the next 6 countries');
        }
      } else {
        _overpassFailsInRow = 0;
      }
    }
    if (d == null && geofabrik) {
      d = await _geofabrikCountry(cc);
      via = 'geofabrik';
      final why = d == null ? null : suspicious(d);
      if (why != null) throw StateError('$cc via extracts: $why — previous cache kept');
    }
    if (d == null) throw StateError('no source could serve $cc (previous cache kept)');
    if (d.rows.isEmpty) _warn('  ! $cc: 0 playgrounds accepted (--allow-shrink)');
    final bytes = Uint8List.fromList(utf8.encode(
        encodePlaygroundFile(d.sourceTime, d.rows, meta: PoiPackMeta('country-$cc', stampVersion(d.sourceTime), via))));
    cached.parent.createSync(recursive: true);
    _writeIfChanged(cached, deterministicGzip(bytes));
    if (legacy.existsSync()) legacy.deleteSync();
    final count = refFileHeaderOf(bytes)!.count;
    _log('  ✓ $cc $count ($via, data ${d.sourceTime.toIso8601String()})');
    return _CountryFile(bytes, d.sourceTime, count);
  }

  /// Row count in the header of a cached country file; null if unreadable.
  int? _cachedCount(File f) {
    try {
      var bytes = f.readAsBytesSync();
      if (isGzip(bytes)) bytes = Uint8List.fromList(gzip.decode(bytes));
      return refFileHeaderOf(bytes)?.count;
    } catch (_) {
      return null;
    }
  }

  // ── Overpass ──────────────────────────────────────────────────────────────

  /// Rows, or null when no endpoint answered within [attempts] tries.
  Future<_CountryData?> _overpassCountry(String cc, {required int attempts}) async {
    final query = overpassCountedCsvQuery(cc);
    var wait = Duration(seconds: o.pauseS * 2);
    for (var a = 0; a < attempts; a++) {
      final ep = o.endpoints[a % o.endpoints.length];
      await _politePause();
      try {
        final (status, body) = await _post(ep, query, const Duration(minutes: 16));
        _lastOverpass = DateTime.now();
        final incomplete = status == 200 && !isOverpassErrorBody(body) ? overpassCsvIncomplete(body) : null;
        if (status == 200 && !isOverpassErrorBody(body) && incomplete == null) {
          return _CountryData(parseOverpassCsv(body), await _overpassTimestamp(ep));
        }
        final why = incomplete ??
            (status == 200
                ? body.split('\n').firstWhere((l) => l.contains('rror') || l.startsWith('#'), orElse: () => 'error page')
                : 'HTTP $status');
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
    final url = interpreterUrl.replaceFirst(RegExp(r'/interpreter$'), '/timestamp');
    for (var attempt = 0; attempt < 3; attempt++) {
      if (attempt > 0) await Future<void>.delayed(const Duration(seconds: 5));
      try {
        final req = await _http.getUrl(Uri.parse(url));
        final res = await req.close().timeout(const Duration(seconds: 30));
        final body = (await res.transform(utf8.decoder).join()).trim();
        final t = DateTime.tryParse(body);
        if (res.statusCode == 200 && t != null) return t.toUtc();
      } catch (_) {}
    }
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
    // Also fail when the answer stalls mid-transfer (e.g. a connection that
    // died while the PC was suspended): no bytes for 5 minutes.
    final body = await res
        .timeout(const Duration(minutes: 5))
        .transform(utf8.decoder)
        .join()
        .timeout(timeout);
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
    return _CountryData(clipTerritory(cc, out), newest!);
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
    if (cands.isEmpty) {
      // Territories the index doesn't tag with their code: the extract that contains them.
      final alias = geofabrikAlias[cc];
      for (final f in feats) {
        if ((f['properties'] as Map)['id'] == alias) cands.add((f['properties'] as Map).cast<String, Object?>());
      }
    }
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
      final size = await _headSize(url) ?? 0;
      final free = freeDiskBytes(dir.path);
      if (free != null && free < size + o.minFreeDisk) {
        throw StateError('only ${_mb(free)} free for the ${_mb(size)} extract $id (--min-free-disk ${_mb(o.minFreeDisk)})');
      }
      // The mirror first, Geofabrik when it lacks the file (or it is > 5 GB).
      var src = url;
      for (final m in mirrorCandidates(url, o.mirror)) {
        final size = await _headSize(m);
        if (size != null && size > 0 && size <= _maxExtractBytes) {
          src = m;
          break;
        }
      }
      // Partial downloads are kept per source (never resume one server's file from another).
      final part = File('${dir.path}/$name.${Uri.parse(src).host}.osm.pbf');
      _log('    ↓ $id from ${Uri.parse(src).host} (${_mb(await _headSize(src) ?? 0)})');
      await _download(src, part);
      part.renameSync(local.path);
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
    if (r.exitCode != 0) {
      // Most likely a corrupt (e.g. badly resumed) extract: delete it and any
      // partial download, so the next run fetches it afresh.
      for (final f in dir.listSync().whereType<File>()) {
        final n = f.uri.pathSegments.last;
        if (n == '$name.osm.pbf' || (n.startsWith('$name.') && (n.endsWith('.osm.pbf') || n.endsWith('.osm.pbf.part') ||
            n.endsWith('.osm.pbf.part.validator'))) || n.startsWith('$name-pg.')) {
          f.deleteSync();
        }
      }
      throw StateError('osmium failed for $id (extract deleted, re-downloaded next run): ${r.stderr}');
    }
    final ts = DateTime.tryParse('${r.stdout}'.trim().split('\n').last.trim())?.toUtc();
    if (ts == null) _warn('    (no replication timestamp in $id — using the file time)');
    final seq = File('${dir.path}/$name-pg.geojsonseq');
    // Streamed line by line (Germany's file is ~100 MB) and de-duplicated
    // at once (osmium exports a closed way as a line AND an area).
    final byRef = <String, Playground>{};
    await for (final line in seq.openRead().transform(utf8.decoder).transform(const LineSplitter())) {
      final p = playgroundFromGeoJsonFeature(line);
      if (p != null) byRef[p.ref] = p;
    }
    final rows = byRef.values.toList();
    _log('    osmium $id: ${rows.length} features in ${sw.elapsed.inSeconds}s');
    final time = ts ?? local.lastModifiedSync().toUtc();
    for (final f in [seq, File('${dir.path}/$name-pg.osm.pbf'), if (!o.keepPbf) local]) {
      if (f.existsSync()) f.deleteSync();
    }
    return _extracted[id] = _CountryData(rows, time);
  }

  Future<int?> _headSize(String url) async => (await _head(url))?.size;

  /// HEAD: size (null if unknown) and validator (ETag, else Last-Modified).
  Future<({int? size, String? validator})?> _head(String url) async {
    try {
      final req = await _http.headUrl(Uri.parse(url));
      final res = await req.close();
      await res.drain<void>();
      if (res.statusCode != 200) return null;
      return (
        size: res.contentLength >= 0 ? res.contentLength : null,
        validator: res.headers.value(HttpHeaders.etagHeader) ?? res.headers.value(HttpHeaders.lastModifiedHeader),
      );
    } catch (_) {
      return null;
    }
  }

  /// Resumable download into [dest] via `<dest>.part`. A resume sends
  /// `Range` + `If-Range` with the validator (ETag / Last-Modified) saved
  /// when the partial file was started (`<dest>.part.validator`), so a
  /// changed file on the server restarts from zero (200) instead of being
  /// spliced; the result must match the server's size when it is known.
  Future<void> _download(String url, File dest) async {
    final part = File('${dest.path}.part');
    final validatorFile = File('${dest.path}.part.validator');
    void restart() {
      for (final f in [part, validatorFile]) {
        if (f.existsSync()) f.deleteSync();
      }
    }

    int? expected;
    for (var attempt = 1;; attempt++) {
      try {
        final head = await _head(url);
        expected = head?.size ?? expected;
        var have = part.existsSync() ? part.lengthSync() : 0;
        final saved = validatorFile.existsSync() ? validatorFile.readAsStringSync().trim() : '';
        if (have > 0 && (saved.isEmpty || (head?.validator != null && head!.validator != saved) ||
            (expected != null && have > expected))) {
          restart(); // no validator to resume safely, or the server's file changed / is smaller
          have = 0;
        }
        if (have > 0 && expected != null && have == expected) break; // complete
        final req = await _http.getUrl(Uri.parse(url));
        if (have > 0) {
          req.headers
            ..set(HttpHeaders.rangeHeader, 'bytes=$have-')
            ..set(HttpHeaders.ifRangeHeader, saved);
        }
        final res = await req.close();
        if (res.statusCode == 416) {
          await res.drain<void>();
          restart(); // size didn't match the server's (checked above): start over
          throw HttpException('HTTP 416 for a ${_mb(have)} partial file — restarting', uri: Uri.parse(url));
        }
        if (res.statusCode != 200 && res.statusCode != 206) {
          await res.drain<void>();
          throw HttpException('HTTP ${res.statusCode}', uri: Uri.parse(url));
        }
        if (res.statusCode == 200) {
          // Full body (fresh start, or If-Range didn't match): remember its validator.
          final v = res.headers.value(HttpHeaders.etagHeader) ?? res.headers.value(HttpHeaders.lastModifiedHeader);
          if (v != null) {
            validatorFile.writeAsStringSync(v);
          } else if (validatorFile.existsSync()) {
            validatorFile.deleteSync();
          }
          if (res.contentLength >= 0) expected = res.contentLength;
        } else if (res.headers.value(HttpHeaders.contentRangeHeader) case final cr?) {
          final total = int.tryParse(cr.split('/').last.trim());
          if (total != null) expected = total;
        }
        final sink = part.openWrite(mode: res.statusCode == 206 ? FileMode.append : FileMode.write);
        await res.timeout(const Duration(seconds: 120)).pipe(sink);
        final got = part.lengthSync();
        if (expected != null && got != expected) {
          throw HttpException('got ${_mb(got)} of ${_mb(expected)}', uri: Uri.parse(url));
        }
        break;
      } catch (e) {
        if (attempt >= 5) rethrow;
        _warn('    download $url: $e — retry $attempt/5 in ${10 * attempt}s');
        await Future<void>.delayed(Duration(seconds: 10 * attempt));
      }
    }
    if (validatorFile.existsSync()) validatorFile.deleteSync();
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
  final need = built.fold<int>(0, (a, b) => a + b.data.length) + o.minFreeDisk;
  final free = freeDiskBytes(dir.path);
  if (free != null && free < need) {
    throw StateError('only ${_mb(free)} free on ${dir.path}, need ${_mb(need)} (--min-free-disk) — nothing published');
  }
  final catFile = File('${dir.path}/catalog.json');
  final oldText = catFile.existsSync() ? catFile.readAsStringSync() : null;
  final entries = <Map<String, Object?>>[];
  for (final b in built) {
    final version = b.package['version'];
    final rel = 'v/${b.package['updated']}/${b.packId}-$version.tsv.gz';
    // Versioned files are immutable: never overwritten with other bytes.
    if (publishVersionedFile(File('${dir.path}/$rel'), b.data, b.sha256)) _log('  published $rel');
    final entry = MapCatalogPoiPack.fromJson({
      ...b.package,
      'parts': [
        {'url': o.baseUrl == null ? rel : '${o.baseUrl}/$rel', 'bytes': b.data.length, 'sha256': b.sha256},
      ],
    });
    entries.add(entry.toJson());
  }
  final now = DateTime.now().toUtc();
  // Raw-JSON merge: only our poiPacks items change; every other key, region
  // and pack (even ones this version can't parse) is kept verbatim.
  final text = mergeCatalogPoiPacks(oldText, entries, _ymd(now));
  if (text != null) {
    final tmp = File('${catFile.path}.tmp')..writeAsStringSync(text, flush: true);
    tmp.renameSync(catFile.path); // atomic on POSIX
    _log('✓ ${catFile.path} updated (${MapCatalog.parse(text).poiPacks.length} POI pack(s))');
  } else {
    _log('· ${catFile.path} unchanged');
  }
  _prune(o, dir, catalogPoiPartUrls(text ?? oldText ?? '{}'), now);
}

void _prune(_Opts o, Directory dir, List<String> partUrls, DateTime now) {
  // Referenced files as "v/<date>/<name>" (the last 3 URL path segments).
  final referenced = {
    for (final url in partUrls)
      if (Uri.parse(url).pathSegments case final s when s.length >= 3) s.sublist(s.length - 3).join('/'),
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

/// "1G", "500M", "200k" or plain bytes (decimal units).
int? _parseSize(String s) {
  final m = RegExp(r'^\s*(\d+(?:\.\d+)?)\s*([kKmMgG]?)[bB]?\s*$').firstMatch(s);
  if (m == null) return null;
  final mult = switch (m[2]!.toLowerCase()) { 'k' => 1e3, 'm' => 1e6, 'g' => 1e9, _ => 1.0 };
  return (double.parse(m[1]!) * mult).round();
}

int _dirBytes(Directory d) {
  if (!d.existsSync()) return 0;
  var n = 0;
  for (final f in d.listSync(recursive: true).whereType<File>()) {
    n += f.lengthSync();
  }
  return n;
}

/// Mirror URLs to try for a Geofabrik extract URL: the same path under
/// [mirror], and the flat form mirrors such as openstreetmap.fr use
/// (`europe/netherlands/netherlands-latest.osm.pbf` → `europe/netherlands-latest.osm.pbf`).
List<String> mirrorCandidates(String geofabrikUrl, String mirror) {
  if (mirror.isEmpty) return const [];
  final base = mirror.endsWith('/') ? mirror : '$mirror/';
  final m = RegExp(r'^https://download\.geofabrik\.de/(.*)$').firstMatch(geofabrikUrl);
  if (m == null) return const [];
  final path = m.group(1)!;
  final flat = path.replaceFirstMapped(RegExp(r'(^|/)([^/]+)/\2-latest\.osm\.pbf$'), (x) => '${x[1]}${x[2]}-latest.osm.pbf');
  return {'$base$flat', '$base$path'}.toList();
}

String _mb(int bytes) =>
    bytes < 1e6 ? '${(bytes / 1e3).toStringAsFixed(1)} kB' : '${(bytes / 1e6).toStringAsFixed(1)} MB';

String _ymd(DateTime d) => d.toIso8601String().substring(0, 10);
