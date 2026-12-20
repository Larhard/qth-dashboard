import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:get_storage/get_storage.dart';
import 'package:path_provider/path_provider.dart';

import '../config/tuning.dart';
import '../models/map_catalog.dart';
import '../models/poi_category.dart';
import '../refdata/poi_pack.dart';
import 'download_http.dart';
import 'gugik_tiles.dart';
import 'offline_map_service.dart';
import 'ortho_downloader.dart';
import 'reference_service.dart';

/// Downloads offline maps on the phone — ONLY on an explicit tap (catalogue
/// refresh, Download, Resume). PHONE-ONLY (dart:io, sqlite via the installer).
///
/// Four sources, one pipeline, one download at a time:
/// • catalogue region ([startRegion]) — parts in order, each into
///   `<job>.part<i>` with HTTP Range resume, SHA-256 checked, appended to
///   `<job>.mbtiles.tmp` (streamed) and deleted at once, so peak storage is the
///   map plus one part; then the whole file's SHA-256; then validated and
///   MOVED into the installed maps by [OfflineMapService.installFromFile].
/// • any .mbtiles link ([startLink]) — the same pipeline with one part and an
///   optional SHA-256.
/// • GUGiK aerial photo of a small area ([startOrtho]) — tiles into a raster
///   MBTiles ([downloadOrtho]); resumes by skipping tiles already stored.
/// • POI pack ([startPoiPack], e.g. playgrounds outside Europe) — the region
///   pipeline; the verified file goes to `ReferenceService.installPack`.
///
/// The job is persisted (GetStorage `map_download_job`) after every completed
/// part, so after an interruption or an app restart the screen offers Resume.
///
/// Background behaviour (decision, v1): the download runs in the app's Dart
/// isolate while the app is in the foreground. MainActivity already keeps the
/// screen on (FLAG_KEEP_SCREEN_ON — the dashboard's normal state; only the
/// pocket-lock clears it), so a download started from the Offline maps screen
/// is not cut by the screen timeout. If the user leaves the app, Android may
/// throttle the network (Doze / app standby) or kill the process; the stream
/// then times out ([MapDownloadTuning.idleTimeoutS]) or dies, the job stays
/// persisted and Resume continues from the bytes already on disk (HTTP Range),
/// so an interruption costs at most the last few chunks. A foreground service
/// is deliberately out of scope. No timers: progress is published from the
/// stream callbacks, throttled by a stopwatch.
class MapDownloadService {
  MapDownloadService({
    DownloadHttp Function()? httpFactory,
    Future<Directory> Function()? workDir,
    MapInstaller? installer,
    PoiPackInstaller? poiInstaller,
    Future<int?> Function(String path)? freeBytes,
    GetStorage? store,
  })  : _httpFactory = httpFactory ?? IoDownloadHttp.new,
        _workDir = workDir ?? _defaultWorkDir,
        _install = installer ?? _defaultInstall,
        _installPoi = poiInstaller ?? _defaultInstallPoi,
        _freeBytes = freeBytes ?? _channelFreeBytes,
        _storeOverride = store;

  static final instance = MapDownloadService();

  final DownloadHttp Function() _httpFactory;
  final Future<Directory> Function() _workDir;
  final MapInstaller _install;
  final PoiPackInstaller _installPoi;
  final Future<int?> Function(String path) _freeBytes;
  final GetStorage? _storeOverride;
  GetStorage get _store => _storeOverride ?? GetStorage();

  static const jobKey = 'map_download_job';
  static const customCatalogKey = 'map_catalog_url';
  static const catalogCacheKey = 'map_catalog_cache';

  final status = ValueNotifier<DownloadStatus>(const DownloadStatus.idle());

  bool _running = false;
  bool _cancelRequested = false;
  bool _deleteOnStop = false;
  DownloadHttp? _http;

  bool get isRunning => _running;

  // ── Catalogue ───────────────────────────────────────────────────────────────

  /// The user's catalogue URL, or null for the default.
  String? get customCatalogUrl {
    final v = _store.read<String>(customCatalogKey);
    return v == null || v.trim().isEmpty ? null : v.trim();
  }

  String get catalogUrl => customCatalogUrl ?? MapDownloadTuning.catalogUrl;

  /// Sets (or with null / empty clears) the custom catalogue URL.
  Future<void> setCustomCatalogUrl(String? url) async {
    final u = url?.trim() ?? '';
    if (u.isEmpty) {
      await _store.remove(customCatalogKey);
    } else {
      if (!isHttpUrl(u)) throw const MapDownloadException('Enter an http(s):// address.');
      await _store.write(customCatalogKey, u);
    }
    await _store.remove(catalogCacheKey);
  }

  /// The last catalogue fetched (shown offline), or null.
  MapCatalog? get cachedCatalog {
    final raw = _store.read<String>(catalogCacheKey);
    if (raw == null) return null;
    try {
      return MapCatalog.parse(raw);
    } catch (_) {
      return null;
    }
  }

  /// Downloads and parses the catalogue. Throws [MapDownloadException] with a
  /// user-facing message (offline, HTTP error, newer format, malformed).
  Future<MapCatalog> fetchCatalog() async {
    final http = _httpFactory();
    try {
      final res = await http.get(Uri.parse(catalogUrl));
      if (res.statusCode != 200) {
        await res.cancel();
        throw MapDownloadException(res.statusCode == 404
            ? 'No catalogue published at this address yet (HTTP 404).'
            : 'The catalogue server answered HTTP ${res.statusCode}. Try again later.');
      }
      final b = BytesBuilder(copy: false);
      await for (final c in res.body) {
        b.add(c);
        if (b.length > 4 << 20) throw const MapDownloadException('The catalogue is too large (over 4 MB).');
      }
      final text = utf8.decode(b.takeBytes(), allowMalformed: true);
      final cat = MapCatalog.parse(text);
      await _store.write(catalogCacheKey, text);
      return cat;
    } on MapCatalogFormatException {
      throw const MapDownloadException('This catalogue needs a newer version of the app — please update the app.');
    } on MapCatalogParseException catch (e) {
      throw MapDownloadException('The catalogue is damaged: ${e.message}');
    } on MapDownloadException {
      rethrow;
    } catch (e) {
      throw MapDownloadException(networkMessage(e));
    } finally {
      http.close();
    }
  }

  // ── Jobs ────────────────────────────────────────────────────────────────────

  /// Reads a persisted job (after an app restart) into [status] as paused.
  void restore() {
    if (_running || status.value.job != null) return;
    final raw = _store.read<Map>(jobKey);
    if (raw == null) return;
    try {
      final job = DownloadJob.fromJson(Map<String, dynamic>.from(raw));
      status.value = DownloadStatus(job: job, phase: DownloadPhase.paused, done: job.doneHint, total: job.totalHint);
    } catch (_) {
      _store.remove(jobKey);
    }
  }

  DownloadJob _regionJob(MapCatalogRegion r) => DownloadJob(
        kind: JobKind.region,
        key: 'region_${_safe(r.id)}',
        name: r.name,
        // Relative part URLs → absolute now, so the persisted job stays valid
        // even if the catalogue address changes later.
        parts: [for (final p in r.parts) p.resolvedAgainst(catalogUrl)],
        sha256: r.sha256,
        bytes: r.downloadBytes,
        attribution: r.attribution,
        regionId: r.id,
        updated: r.updated,
      );

  /// Downloads a catalogue region (see the class doc). Returns the installed map.
  Future<OfflineMapInfo?> startRegion(MapCatalogRegion r) async => await _start(_regionJob(r)) as OfflineMapInfo?;

  /// Downloads a POI pack (catalogue entry of kind "poi") through the same
  /// verified, resumable pipeline, then hands the file to
  /// `ReferenceService.installPack` — which keeps the previously installed
  /// version of the pack in use until the new file has been validated, then
  /// swaps it atomically. Returns the installed pack (null when paused).
  Future<InstalledPoiPack?> startPoiPack(MapCatalogPoiPack p) async => await _start(DownloadJob(
        kind: JobKind.poi,
        key: 'poi_${_safe(p.id)}',
        name: p.name,
        parts: [for (final x in p.parts) x.resolvedAgainst(catalogUrl)],
        sha256: p.sha256,
        bytes: p.downloadBytes,
        attribution: p.attribution,
        regionId: p.id,
        updated: p.updated,
        category: p.category,
      )) as InstalledPoiPack?;

  /// Downloads any .mbtiles from [url]; [sha256] (64 hex digits) optional.
  Future<OfflineMapInfo?> startLink(String url, {String? sha256}) async {
    final u = url.trim();
    if (!isHttpUrl(u)) throw const MapDownloadException('Enter an http(s):// link to a .mbtiles file.');
    final sha = sha256?.trim().toLowerCase() ?? '';
    if (sha.isNotEmpty && !RegExp(r'^[0-9a-f]{64}$').hasMatch(sha)) {
      throw const MapDownloadException('The SHA-256 must be 64 hexadecimal digits (or left empty).');
    }
    return await _start(DownloadJob(
      kind: JobKind.link,
      key: 'link_${DateTime.now().millisecondsSinceEpoch}',
      name: linkDisplayName(u),
      parts: [MapCatalogPart(url: u, bytes: 0, sha256: sha)],
      sha256: sha,
      bytes: 0,
      attribution: '',
    )) as OfflineMapInfo?;
  }

  /// Downloads the GUGiK aerial photo for [plan] (refused over the tile cap).
  Future<OfflineMapInfo?> startOrtho(OrthoPlan plan) async {
    if (plan.overCap) {
      throw MapDownloadException('Area too large: ${plan.tileCount} tiles '
          '(limit ${MapDownloadTuning.orthoMaxTiles}). Zoom in or lower the max zoom.');
    }
    return await _start(DownloadJob(
      kind: JobKind.ortho,
      key: 'ortho_${DateTime.now().millisecondsSinceEpoch}',
      name: 'Aerial photo (GUGiK)',
      parts: const [],
      sha256: '',
      bytes: plan.estimatedBytes,
      attribution: GugikOrtho.attribution,
      bounds: plan.bounds,
      minZoom: plan.minZoom,
      maxZoom: plan.maxZoom,
    )) as OfflineMapInfo?;
  }

  /// Continues the paused / failed job. Returns what was installed: an
  /// [OfflineMapInfo] (maps) or an [InstalledPoiPack] (POI packs), or null.
  Future<Object?> resume() async {
    restore();
    final job = status.value.job;
    if (job == null) return null;
    return _start(job, resuming: true);
  }

  /// Stops the transfer; the files stay so [resume] continues.
  void pause() {
    if (_running) _cancelRequested = true;
  }

  /// Stops and deletes the job and its partial files.
  Future<void> cancel() async {
    final job = status.value.job;
    if (_running) {
      _deleteOnStop = true;
      _cancelRequested = true;
      return; // the running loop cleans up
    }
    if (job != null) await _deleteFiles(job);
    await _store.remove(jobKey);
    status.value = const DownloadStatus.idle();
  }

  Future<void> _deleteFiles(DownloadJob job) async {
    final dir = await _workDir();
    if (!dir.existsSync()) return;
    for (final f in dir.listSync().whereType<File>()) {
      final n = f.uri.pathSegments.last;
      if (n.startsWith('${job.key}.')) {
        try {
          f.deleteSync();
        } catch (_) {}
      }
    }
  }

  Future<Object?> _start(DownloadJob job, {bool resuming = false}) async {
    if (_running) throw const MapDownloadException('Another map is downloading — wait or cancel it first.');
    final current = status.value.job;
    if (!resuming && current != null && current.key != job.key && status.value.resumable) {
      throw MapDownloadException('"${current.name}" is paused — resume or cancel it first.');
    }
    _running = true;
    _cancelRequested = false;
    _deleteOnStop = false;
    // Everything after `_running = true` is inside the try, so a failure here
    // (work dir, storage) can never leave downloads blocked until a restart.
    try {
      status.value =
          DownloadStatus(job: job, phase: DownloadPhase.downloading, done: job.doneHint, total: job.totalHint);
      final dir = await _workDir();
      if (!dir.existsSync()) dir.createSync(recursive: true);
      await _store.write(jobKey, job.toJson());
      _http = _httpFactory();
      await _checkSpace(job, dir);
      final path = job.kind == JobKind.ortho ? await _runOrtho(job, dir) : await _runFile(job, dir);
      // A Pause / Cancel during the last verification is honoured here, not
      // after the map is already installed.
      if (_cancelRequested) throw const DownloadCancelled();
      status.value = status.value.copyWith(phase: DownloadPhase.installing);
      final Object info;
      if (job.kind == JobKind.poi) {
        info = await _installPoiFile(job, path);
      } else {
        info = await _install(path,
            displayName: job.name, fallbackAttribution: job.attribution.isEmpty ? null : job.attribution);
      }
      await _deleteFiles(job);
      await _store.remove(jobKey);
      status.value = DownloadStatus(job: job, phase: DownloadPhase.done, done: 1, total: 1);
      return info;
    } on DownloadCancelled {
      if (_deleteOnStop) {
        await _deleteFiles(job);
        await _store.remove(jobKey);
        status.value = const DownloadStatus.idle();
      } else {
        await _store.write(jobKey, job.toJson());
        status.value = status.value.copyWith(phase: DownloadPhase.paused, bytesPerSec: 0);
      }
      return null;
    } on OfflineMapException catch (e) {
      // Not a usable map: nothing to resume.
      await _deleteFiles(job);
      await _store.remove(jobKey);
      status.value = DownloadStatus(job: job, phase: DownloadPhase.failed, error: e.message, retryable: false);
      throw MapDownloadException(e.message);
    } catch (e) {
      final msg = e is MapDownloadException ? e.message : (e is OrthoDownloadException ? e.message : networkMessage(e));
      status.value = status.value.job == job
          ? status.value.copyWith(phase: DownloadPhase.failed, error: msg, bytesPerSec: 0)
          : DownloadStatus(job: job, phase: DownloadPhase.failed, error: msg);
      try {
        await _store.write(jobKey, job.toJson());
      } catch (_) {} // storage itself failing must not hide the real error
      throw MapDownloadException(msg);
    } finally {
      _http?.close();
      _http = null;
      _running = false;
    }
  }

  /// Installs a verified POI pack file; a file that isn't a pack of the
  /// entry's category is not retryable (same as a broken map).
  Future<InstalledPoiPack> _installPoiFile(DownloadJob job, String path) async {
    final cat = PoiCategory.byId(job.category ?? '');
    if (cat == null || !cat.supportsPacks) {
      throw OfflineMapException('This app version cannot use "${job.category}" POI packs — please update the app.');
    }
    try {
      return await _installPoi(cat, job.regionId!, path, sha256: job.sha256);
    } on FormatException catch (e) {
      throw OfflineMapException('Not a usable POI pack: ${e.message}');
    }
  }

  Future<void> _checkSpace(DownloadJob job, Directory dir) async {
    final int need;
    if (job.kind == JobKind.ortho) {
      need = (job.bytes * 1.2).round();
    } else {
      final remaining = job.bytes - job.doneHint;
      final largest = job.parts.length > 1 ? job.parts.fold<int>(0, (a, p) => p.bytes > a ? p.bytes : a) : 0;
      need = (remaining < 0 ? 0 : remaining) + largest;
    }
    final free = await _freeBytes(dir.path);
    if (free != null && free < need + MapDownloadTuning.freeSpaceMarginBytes) {
      throw MapDownloadException('Not enough free storage: needs about ${formatMapBytes(need)}, '
          '${formatMapBytes(free)} free.');
    }
  }

  // ── Region / link pipeline ──────────────────────────────────────────────────

  final _speed = _SpeedMeter();

  void _progress(int done, int total) {
    final bps = _speed.add(done);
    if (bps == null && done < total) return; // throttled
    status.value = status.value.copyWith(
        phase: DownloadPhase.downloading, done: done, total: total, bytesPerSec: bps ?? status.value.bytesPerSec);
  }

  Future<String> _runFile(DownloadJob job, Directory dir) async {
    _speed.reset();
    final out = await runFileJob(
      job: job,
      dir: dir,
      http: _http!,
      isCancelled: () => _cancelRequested,
      onProgress: _progress,
      onVerifying: () => status.value = status.value.copyWith(phase: DownloadPhase.verifying, bytesPerSec: 0),
      persist: () => _store.write(jobKey, job.toJson()),
    );
    return out.path;
  }

  Future<String> _runOrtho(DownloadJob job, Directory dir) async {
    final plan = OrthoPlan.of(job.bounds!, minZoom: job.minZoom!, maxZoom: job.maxZoom!);
    if (plan == null) throw const MapDownloadException('The area is outside the aerial photo coverage (Poland).');
    final path = '${dir.path}/${job.key}.mbtiles';
    _speed.reset();
    final r = await downloadOrtho(
      plan: plan,
      path: path,
      http: _http!,
      isCancelled: () => _cancelRequested,
      onProgress: (done, total, bytes) {
        job.done = done;
        final bps = _speed.add(bytes);
        if (bps == null && done < total) return;
        status.value = status.value.copyWith(
            phase: DownloadPhase.downloading, done: done, total: total, bytesPerSec: bps ?? status.value.bytesPerSec);
      },
    );
    if (_cancelRequested) throw const DownloadCancelled();
    if (r.inFile == 0) {
      // Every tile was skipped (sea / outside the imagery): an empty map must
      // not be installed and made active. Nothing to resume → files deleted.
      throw const OfflineMapException('No aerial photo tiles were received for this area.');
    }
    return path;
  }

  // ── Defaults (platform) ─────────────────────────────────────────────────────

  static Future<Directory> _defaultWorkDir() async =>
      Directory('${(await getApplicationSupportDirectory()).path}/map_downloads');

  static Future<OfflineMapInfo> _defaultInstall(String path,
          {required String displayName, String? fallbackAttribution}) =>
      OfflineMapService.instance
          .installFromFile(path, displayName: displayName, fallbackAttribution: fallbackAttribution);

  static Future<InstalledPoiPack> _defaultInstallPoi(PoiCategory c, String packId, String path,
          {String sha256 = ''}) =>
      ReferenceService.instance.installPack(c, packId, path, sha256: sha256);

  static const _ch = MethodChannel('qth_helper/file_picker');

  static Future<int?> _channelFreeBytes(String path) async {
    try {
      return await _ch.invokeMethod<int>('freeBytes', {'path': path});
    } catch (_) {
      return null; // unknown → don't block the download
    }
  }
}

typedef MapInstaller = Future<OfflineMapInfo> Function(String path,
    {required String displayName, String? fallbackAttribution});

/// Installs a downloaded POI pack file (default: `ReferenceService.installPack`).
typedef PoiPackInstaller = Future<InstalledPoiPack> Function(PoiCategory c, String packId, String path,
    {String sha256});

/// Bytes/s over the last couple of seconds; [add] returns a value at most every
/// [MapDownloadTuning.progressIntervalMs] (else null = don't publish yet).
class _SpeedMeter {
  final _sw = Stopwatch();
  int _lastMs = 0, _markMs = 0, _markBytes = -1;
  double _bps = 0;

  void reset() {
    _sw
      ..reset()
      ..start();
    _lastMs = -MapDownloadTuning.progressIntervalMs;
    _markMs = 0;
    _markBytes = -1;
    _bps = 0;
  }

  double? add(int bytes) {
    final now = _sw.elapsedMilliseconds;
    if (_markBytes < 0) {
      _markBytes = bytes;
      _markMs = now;
    }
    if (now - _lastMs < MapDownloadTuning.progressIntervalMs) return null;
    _lastMs = now;
    final dt = now - _markMs;
    if (dt >= 1000) {
      _bps = (bytes - _markBytes) * 1000 / dt;
      if (dt >= 3000) {
        _markBytes = bytes;
        _markMs = now;
      }
    }
    return _bps;
  }
}

// ── Pipeline pieces (top-level: unit-tested without the service) ──────────────

/// Downloads [url] into [file], resuming from its current length with an HTTP
/// Range request. [expectedBytes] 0 = unknown (learned from the response).
/// A server that ignores Range (200) restarts the file from zero. Returns the
/// final size. [onBytes] gets the file length as it grows. Throws
/// [DownloadCancelled] when [isCancelled] turns true (the file is kept).
Future<int> downloadToFile({
  required DownloadHttp http,
  required String url,
  required File file,
  int expectedBytes = 0,
  required bool Function() isCancelled,
  void Function(int have, int total)? onBytes,
}) async {
  var have = file.existsSync() ? file.lengthSync() : 0;
  if (expectedBytes > 0 && have > expectedBytes) {
    file.deleteSync();
    have = 0;
  }
  if (expectedBytes > 0 && have == expectedBytes) return have;
  if (isCancelled()) throw const DownloadCancelled();

  final res = await http.get(Uri.parse(url), rangeStart: have);
  var total = expectedBytes;
  FileMode mode;
  if (res.statusCode == 206 && have > 0 && res.rangeStart == have) {
    mode = FileMode.append;
    total = total > 0 ? total : (res.rangeTotal ?? 0);
  } else if (res.statusCode == 200) {
    mode = FileMode.write; // no Range support: start over
    have = 0;
    total = total > 0 ? total : (res.contentLength ?? 0);
  } else if (res.statusCode == 206 && have == 0 && (res.rangeStart ?? 0) == 0) {
    mode = FileMode.write; // a partial-content answer from byte 0 is the whole file
    total = total > 0 ? total : (res.rangeTotal ?? res.contentLength ?? 0);
  } else if (res.statusCode == 206) {
    // Unexpected range: drop the partial file and let Resume start over.
    await res.cancel();
    file.deleteSync();
    throw const MapDownloadException('The server sent an unexpected range — tap Resume to start again.');
  } else if (res.statusCode == 416 && have > 0) {
    // Range not satisfiable. With an unknown size, a local file as long as the
    // remote one (or a server that does not say) is complete. With a known
    // size the local file is short here (complete files returned above), so a
    // 416 means the remote changed — never return a short file as done.
    await res.cancel();
    final remote = res.rangeTotal;
    if (expectedBytes == 0 && (remote == null || remote == have)) return have;
    file.deleteSync();
    throw const MapDownloadException('The file on the server changed — tap Resume to start it again.');
  } else {
    await res.cancel();
    throw MapDownloadException(res.statusCode == 404
        ? 'File not found on the server (HTTP 404).'
        : 'The server answered HTTP ${res.statusCode}.');
  }
  final remoteSize = res.rangeTotal ?? (res.statusCode == 200 ? res.contentLength : null);
  if (expectedBytes > 0 && remoteSize != null && remoteSize != expectedBytes) {
    await res.cancel();
    throw MapDownloadException('Size mismatch: the server has $remoteSize bytes, expected $expectedBytes.');
  }

  final sink = file.openWrite(mode: mode);
  var cancelled = false;
  try {
    await for (final chunk in res.body) {
      sink.add(chunk);
      have += chunk.length;
      onBytes?.call(have, total);
      if (expectedBytes > 0 && have > expectedBytes) {
        throw const MapDownloadException('The server sent more data than expected.');
      }
      if (isCancelled()) {
        cancelled = true;
        break; // cancels the subscription → closes the connection
      }
    }
  } finally {
    await sink.flush();
    await sink.close();
  }
  if (cancelled) throw const DownloadCancelled();
  // Unknown expected size: the response's own size (Content-Range total /
  // Content-Length) still tells a truncated body from a complete one.
  final want = expectedBytes > 0 ? expectedBytes : total;
  if (want > 0 && have != want) {
    throw MapDownloadException('Connection closed early ($have of $want bytes) — tap Resume.');
  }
  return have;
}

/// SHA-256 (lower-case hex) of a file, streamed in a background isolate.
Future<String> sha256OfFile(String path) => Isolate.run(() => _sha256Sync(path));

String _sha256Sync(String path) {
  final out = _DigestSink();
  final input = crypto.sha256.startChunkedConversion(out);
  final raf = File(path).openSync();
  try {
    final buf = Uint8List(1 << 20);
    while (true) {
      final n = raf.readIntoSync(buf);
      if (n <= 0) break;
      input.add(n == buf.length ? buf : Uint8List.sublistView(buf, 0, n));
    }
  } finally {
    raf.closeSync();
  }
  input.close();
  return out.value.toString();
}

class _DigestSink implements Sink<crypto.Digest> {
  late crypto.Digest value;
  @override
  void add(crypto.Digest data) => value = data;
  @override
  void close() {}
}

/// Appends [src] to [dest] (streamed, never in memory).
Future<void> appendFile(File src, File dest) async {
  final sink = dest.openWrite(mode: FileMode.append);
  try {
    await sink.addStream(src.openRead());
  } finally {
    await sink.close();
  }
}

/// Runs the part pipeline for a region / link [job] in [dir] and returns the
/// reassembled, verified file (`<key>.mbtiles.tmp`). Updates [DownloadJob.appended]
/// and calls [persist] after each part. See [MapDownloadService].
Future<File> runFileJob({
  required DownloadJob job,
  required Directory dir,
  required DownloadHttp http,
  required bool Function() isCancelled,
  required void Function(int done, int total) onProgress,
  void Function()? onVerifying,
  Future<void> Function()? persist,
}) async {
  final out = File('${dir.path}/${job.key}.mbtiles.tmp');
  final parts = job.parts;

  // Reconcile the output with the persisted count (a crash may have stopped
  // an append half-way: the part file is only deleted after the count is saved).
  // A link of unknown size has parts[0].bytes == 0: its learned size lives in
  // job.bytes ([DownloadJob.partBytes]) — else a Resume after a failed install
  // would truncate the finished file to 0.
  var expected = 0;
  for (var i = 0; i < job.appended && i < parts.length; i++) {
    expected += job.partBytes(i);
  }
  final outLen = out.existsSync() ? out.lengthSync() : 0;
  if (outLen > expected && job.appended > 0) {
    final raf = out.openSync(mode: FileMode.append);
    raf.truncateSync(expected);
    raf.closeSync();
  } else if (outLen < expected) {
    job.appended = 0; // output lost: start over
    if (out.existsSync()) out.deleteSync();
    expected = 0;
  }
  if (job.appended == 0 && out.existsSync() && parts.length > 1) out.deleteSync();

  var base = expected;
  for (var i = job.appended; i < parts.length; i++) {
    final p = parts[i];
    final pf = File('${dir.path}/${job.key}.part$i');
    final size = await downloadToFile(
      http: http,
      url: p.url,
      file: pf,
      expectedBytes: p.bytes,
      isCancelled: isCancelled,
      onBytes: (have, total) {
        final all = job.bytes > 0 ? job.bytes : total;
        onProgress(base + have, all);
      },
    );
    if (job.bytes == 0) job.bytes = size; // link of unknown size
    onVerifying?.call();
    if (p.sha256.isNotEmpty) {
      final got = await sha256OfFile(pf.path);
      if (got != p.sha256.toLowerCase()) {
        pf.deleteSync();
        throw MapDownloadException(parts.length > 1
            ? 'Part ${i + 1} of ${parts.length} is damaged (checksum mismatch). Tap Resume to download it again.'
            : 'The downloaded file is damaged (checksum mismatch). Tap Resume to download it again.');
      }
    }
    if (parts.length == 1) {
      if (out.existsSync()) out.deleteSync();
      pf.renameSync(out.path);
    } else {
      await appendFile(pf, out);
    }
    job.appended = i + 1;
    base += size;
    await persist?.call();
    if (pf.existsSync()) pf.deleteSync();
    if (isCancelled() && i + 1 < parts.length) throw const DownloadCancelled();
  }

  // Whole-file check (skipped when one part already carried the same hash).
  final whole = job.sha256.toLowerCase();
  if (whole.isNotEmpty && !(parts.length == 1 && parts.first.sha256.toLowerCase() == whole)) {
    onVerifying?.call();
    final got = await sha256OfFile(out.path);
    if (got != whole) {
      out.deleteSync();
      job.appended = 0;
      await persist?.call();
      throw const MapDownloadException('The assembled map is damaged (checksum mismatch). '
          'Tap Resume to download it again.');
    }
  }
  return out;
}

// ── Model ────────────────────────────────────────────────────────────────────

enum JobKind { region, link, ortho, poi }

/// A download in progress (persisted as JSON so it survives app restarts).
class DownloadJob {
  final JobKind kind;

  /// File-name stem of the job's files in the work directory.
  final String key;
  final String name;
  final List<MapCatalogPart> parts;
  final String sha256;

  /// Total download size (region / link), or the estimate (ortho). 0 = unknown.
  int bytes;
  final String attribution;
  /// Catalogue id of the region / POI pack.
  final String? regionId;
  final String updated;

  /// POI category of a POI pack job.
  final String? category;

  /// Parts already verified and appended (region / link).
  int appended;

  /// Tiles handled so far (ortho, for display only).
  int done;

  final MapBounds? bounds;
  final int? minZoom, maxZoom;

  DownloadJob({
    required this.kind,
    required this.key,
    required this.name,
    required this.parts,
    required this.sha256,
    required this.bytes,
    required this.attribution,
    this.regionId,
    this.updated = '',
    this.category,
    this.appended = 0,
    this.done = 0,
    this.bounds,
    this.minZoom,
    this.maxZoom,
  });

  /// Size of part [i]: its catalogue size, or for a single-part link of
  /// unknown size the size learned when it finished ([bytes]).
  int partBytes(int i) {
    final b = parts[i].bytes;
    return b > 0 || parts.length != 1 ? b : bytes;
  }

  /// Bytes (region / link) or tiles (ortho) done when (re)starting.
  int get doneHint {
    if (kind == JobKind.ortho) return done;
    var s = 0;
    for (var i = 0; i < appended && i < parts.length; i++) {
      s += partBytes(i);
    }
    return s;
  }

  int get totalHint => kind == JobKind.ortho ? (OrthoPlan.of(bounds!, minZoom: minZoom!, maxZoom: maxZoom!)?.tileCount ?? 0) : bytes;

  Map<String, dynamic> toJson() => {
        'kind': kind.name,
        'key': key,
        'name': name,
        'parts': [for (final p in parts) p.toJson()],
        'sha256': sha256,
        'bytes': bytes,
        'attribution': attribution,
        if (regionId != null) 'regionId': regionId,
        'updated': updated,
        if (category != null) 'category': category,
        'appended': appended,
        'done': done,
        if (bounds != null) 'bounds': bounds!.toJson(),
        if (minZoom != null) 'minZoom': minZoom,
        if (maxZoom != null) 'maxZoom': maxZoom,
      };

  factory DownloadJob.fromJson(Map<String, dynamic> j) => DownloadJob(
        kind: JobKind.values.byName(j['kind'] as String),
        key: j['key'] as String,
        name: j['name'] as String,
        parts: [
          for (final p in (j['parts'] as List))
            MapCatalogPart(
              url: (p as Map)['url'] as String,
              bytes: (p['bytes'] as num).toInt(),
              sha256: (p['sha256'] as String?) ?? '',
            ),
        ],
        sha256: (j['sha256'] as String?) ?? '',
        bytes: (j['bytes'] as num).toInt(),
        attribution: (j['attribution'] as String?) ?? '',
        regionId: j['regionId'] as String?,
        updated: (j['updated'] as String?) ?? '',
        category: j['category'] as String?,
        appended: (j['appended'] as num?)?.toInt() ?? 0,
        done: (j['done'] as num?)?.toInt() ?? 0,
        bounds: j['bounds'] == null ? null : MapBounds.parse(j['bounds']),
        minZoom: (j['minZoom'] as num?)?.toInt(),
        maxZoom: (j['maxZoom'] as num?)?.toInt(),
      );
}

enum DownloadPhase { idle, downloading, verifying, installing, paused, failed, done }

/// What the Offline maps screen shows.
class DownloadStatus {
  final DownloadJob? job;
  final DownloadPhase phase;

  /// Bytes (region / link) or tiles (ortho).
  final int done, total;
  final double bytesPerSec;
  final String? error;

  /// False when Resume makes no sense (the file is not a usable map).
  final bool retryable;

  const DownloadStatus({
    required this.job,
    required this.phase,
    this.done = 0,
    this.total = 0,
    this.bytesPerSec = 0,
    this.error,
    this.retryable = true,
  });

  const DownloadStatus.idle() : this(job: null, phase: DownloadPhase.idle);

  bool get active =>
      phase == DownloadPhase.downloading || phase == DownloadPhase.verifying || phase == DownloadPhase.installing;

  /// A job that can be resumed (paused, or failed with a transient error).
  bool get resumable =>
      job != null && (phase == DownloadPhase.paused || (phase == DownloadPhase.failed && retryable));

  double? get fraction => total > 0 ? (done / total).clamp(0.0, 1.0) : null;

  DownloadStatus copyWith({DownloadPhase? phase, int? done, int? total, double? bytesPerSec, String? error}) =>
      DownloadStatus(
        job: job,
        phase: phase ?? this.phase,
        done: done ?? this.done,
        total: total ?? this.total,
        bytesPerSec: bytesPerSec ?? this.bytesPerSec,
        error: error ?? (phase == null || phase == DownloadPhase.failed ? this.error : null),
        retryable: retryable,
      );
}

class MapDownloadException implements Exception {
  final String message;
  const MapDownloadException(this.message);
  @override
  String toString() => message;
}

/// The user paused or cancelled.
class DownloadCancelled implements Exception {
  const DownloadCancelled();
}

// ── Small helpers ────────────────────────────────────────────────────────────

bool isHttpUrl(String s) {
  final u = Uri.tryParse(s.trim());
  return u != null && (u.scheme == 'http' || u.scheme == 'https') && u.host.isNotEmpty;
}

/// "tatry.mbtiles" from `https://host/path/tatry.mbtiles?x=1`.
String linkDisplayName(String url) {
  final u = Uri.tryParse(url);
  final seg = u?.pathSegments.where((s) => s.isNotEmpty).lastOrNull;
  return seg == null || seg.isEmpty ? (u?.host ?? 'map.mbtiles') : Uri.decodeComponent(seg);
}

/// User-facing text for a network failure.
String networkMessage(Object e) {
  if (e is SocketException || e is HandshakeException || e is TimeoutException || e is HttpException) {
    return 'No connection to the server — check the internet and try again. Installed maps keep working offline.';
  }
  if (e is FileSystemException) return 'Storage error: ${e.message}';
  return 'Download failed: $e';
}

String _safe(String id) => id.replaceAll(RegExp(r'[^A-Za-z0-9_-]'), '_');
