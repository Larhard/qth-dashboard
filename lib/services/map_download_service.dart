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
/// refresh, Download / Queue, Resume, Retry). PHONE-ONLY (dart:io, sqlite via
/// the installer).
///
/// Four sources, one pipeline, one download at a time; more can wait in a
/// persisted FIFO queue ([enqueue], [queue]):
/// • catalogue region ([startRegion]) — parts in order, each into
///   `<job>.part<i>` with HTTP Range resume, SHA-256 checked, appended to
///   `<job>.mbtiles.tmp` (streamed) and deleted at once, so peak storage is the
///   map plus one part; then the whole file's SHA-256; then validated and
///   MOVED into the installed maps by [OfflineMapService.installFromFile].
/// • any .mbtiles link ([startLink]) — the same pipeline with one part and an
///   optional SHA-256.
/// • GUGiK aerial photo of a small area ([startOrtho]) — tiles into a raster
///   MBTiles ([downloadOrtho]); resumes by skipping tiles already stored.
/// • POI pack ([startPoiPack], e.g. newer playground data) — the region
///   pipeline; the verified file goes to `ReferenceService.installPack`.
///
/// The job is persisted (GetStorage `map_download_job`) after every completed
/// part, so after an interruption or an app restart the screen offers Resume.
///
/// Queue (S23): jobs the user queued while another one runs or is paused wait
/// in [queue] (GetStorage `map_download_queue`). When the active job is
/// installed (or cancelled while running) the next waiting one starts at
/// once; installs therefore happen in completion order and the last installed
/// map becomes the active map ([OfflineMapService.installFromFile]). A job that
/// fails while others wait is parked in [queue] as failed (files kept, Retry /
/// Remove) and the next one starts. Pause stops the whole queue. Nothing
/// starts on app start: [restore] shows the persisted job as paused (or the
/// first waiting job, when none was active) and the user's Resume continues
/// the queue the user built.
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
    Iterable<String> Function()? installedMapFiles,
    SupersededMapRemover? removeSuperseded,
  })  : _installedMapFiles = installedMapFiles ?? _defaultInstalledFiles,
        _removeSupersededMap = removeSuperseded ?? _defaultRemoveSuperseded,
        _httpFactory = httpFactory ?? IoDownloadHttp.new,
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
  final Iterable<String> Function() _installedMapFiles;
  final SupersededMapRemover _removeSupersededMap;
  GetStorage get _store => _storeOverride ?? GetStorage();

  static const jobKey = 'map_download_job';
  static const queueKey = 'map_download_queue';

  /// Installed downloads: identity ([installedIdentity]) → installed file name.
  static const installedKey = 'map_download_installed';
  static const customCatalogKey = 'map_catalog_url';
  static const catalogCacheKey = 'map_catalog_cache';

  final status = ValueNotifier<DownloadStatus>(const DownloadStatus.idle());

  /// Jobs waiting for the active one, and jobs that failed while others
  /// waited (FIFO; the active job is never in here). Read via [restore] first.
  final queue = ValueNotifier<List<QueuedDownload>>(const []);
  bool _queueLoaded = false;

  /// Completers of [enqueue] / [retry] results, by job key (not persisted).
  final _waiters = <String, Completer<DownloadOutcome>>{};

  bool _running = false;
  bool _cancelling = false;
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

  /// Reads a persisted job (after an app restart) into [status] as paused,
  /// and the persisted [queue]. Never starts anything: with no active job the
  /// first waiting one is shown as paused (Resume starts it and the rest).
  void restore() {
    _restoreActive();
    // A crash between "next job persisted as active" and "removed from the
    // queue" leaves it in both: the active copy wins.
    final active = status.value.job;
    if (active != null && queue.value.any((q) => q.job.key == active.key)) {
      _setQueue([for (final q in queue.value) if (q.job.key != active.key) q]);
    }
    if (!_running && status.value.job == null) _promoteNextPaused();
  }

  /// Loads the queue and the persisted active job (as paused), no promotion.
  void _restoreActive() {
    _loadQueue();
    if (!_running && status.value.job == null) {
      final raw = _store.read<Map>(jobKey);
      if (raw != null) {
        try {
          final job = DownloadJob.fromJson(Map<String, dynamic>.from(raw));
          status.value =
              DownloadStatus(job: job, phase: DownloadPhase.paused, done: job.doneHint, total: job.totalHint);
        } catch (_) {
          _store.remove(jobKey);
        }
      }
    }
  }

  void _loadQueue() {
    if (_queueLoaded) return;
    _queueLoaded = true;
    final raw = _store.read<List>(queueKey);
    if (raw == null) return;
    final out = <QueuedDownload>[];
    for (final e in raw) {
      try {
        out.add(QueuedDownload.fromJson(Map<String, dynamic>.from(e as Map)));
      } catch (_) {} // a corrupt entry is dropped, the rest kept
    }
    queue.value = List.unmodifiable(out);
    if (out.length != raw.length) _persistQueue();
  }

  void _setQueue(List<QueuedDownload> q) {
    queue.value = List.unmodifiable(q);
    _persistQueue();
  }

  void _persistQueue() {
    final q = queue.value;
    unawaited(q.isEmpty ? _store.remove(queueKey) : _store.write(queueKey, [for (final e in q) e.toJson()]));
  }

  /// Shows the first waiting job as the paused active job (nothing starts).
  void _promoteNextPaused() {
    final i = queue.value.indexWhere((q) => q.state == QueueState.waiting);
    if (i < 0) return;
    final job = queue.value[i].job;
    unawaited(_store.write(jobKey, job.toJson()));
    _setQueue([...queue.value]..removeAt(i));
    status.value = DownloadStatus(job: job, phase: DownloadPhase.paused, done: job.doneHint, total: job.totalHint);
  }

  /// The job for a catalogue region (for [enqueue] / [duplicateOf]).
  DownloadJob regionJob(MapCatalogRegion r) => DownloadJob(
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

  /// The job for a POI pack (catalogue entry of kind "poi").
  DownloadJob poiPackJob(MapCatalogPoiPack p) => DownloadJob(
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
      );

  /// The job for any .mbtiles at [url]; [sha256] (64 hex digits) optional.
  /// Throws [MapDownloadException] for a bad link / hash.
  DownloadJob linkJob(String url, {String? sha256}) {
    final u = url.trim();
    if (!isHttpUrl(u)) throw const MapDownloadException('Enter an http(s):// link to a .mbtiles file.');
    final sha = sha256?.trim().toLowerCase() ?? '';
    if (sha.isNotEmpty && !RegExp(r'^[0-9a-f]{64}$').hasMatch(sha)) {
      throw const MapDownloadException('The SHA-256 must be 64 hexadecimal digits (or left empty).');
    }
    return DownloadJob(
      kind: JobKind.link,
      key: 'link_${_uniqueStamp()}',
      name: linkDisplayName(u),
      parts: [MapCatalogPart(url: u, bytes: 0, sha256: sha)],
      sha256: sha,
      bytes: 0,
      attribution: '',
    );
  }

  /// The job for the GUGiK aerial photo of [plan] (refused over the tile cap).
  DownloadJob orthoJob(OrthoPlan plan) {
    if (plan.overCap) {
      throw MapDownloadException('Area too large: ${plan.tileCount} tiles '
          '(limit ${MapDownloadTuning.orthoMaxTiles}). Zoom in or lower the max zoom.');
    }
    final b = plan.bounds;
    return DownloadJob(
      kind: JobKind.ortho,
      key: 'ortho_${_uniqueStamp()}',
      // The area in the name tells queued aerial downloads apart.
      name: 'Aerial photo ${b.south.toStringAsFixed(2)}N ${b.west.toStringAsFixed(2)}E · zoom ${plan.maxZoom}',
      parts: const [],
      sha256: '',
      bytes: plan.estimatedBytes,
      attribution: GugikOrtho.attribution,
      bounds: plan.bounds,
      minZoom: plan.minZoom,
      maxZoom: plan.maxZoom,
    );
  }

  static int _stampSeq = 0;
  static String _uniqueStamp() => '${DateTime.now().microsecondsSinceEpoch}_${_stampSeq++}';

  /// Downloads a catalogue region now (see the class doc). Returns the installed map.
  Future<OfflineMapInfo?> startRegion(MapCatalogRegion r) async => await _drive(regionJob(r)) as OfflineMapInfo?;

  /// Downloads a POI pack (catalogue entry of kind "poi") through the same
  /// verified, resumable pipeline, then hands the file to
  /// `ReferenceService.installPack` — which keeps the previously installed
  /// version of the pack in use until the new file has been validated, then
  /// swaps it atomically. Returns the installed pack (null when paused).
  Future<InstalledPoiPack?> startPoiPack(MapCatalogPoiPack p) async =>
      await _drive(poiPackJob(p)) as InstalledPoiPack?;

  /// Downloads any .mbtiles from [url]; [sha256] (64 hex digits) optional.
  Future<OfflineMapInfo?> startLink(String url, {String? sha256}) async =>
      await _drive(linkJob(url, sha256: sha256)) as OfflineMapInfo?;

  /// Downloads the GUGiK aerial photo for [plan] (refused over the tile cap).
  Future<OfflineMapInfo?> startOrtho(OrthoPlan plan) async => await _drive(orthoJob(plan)) as OfflineMapInfo?;

  /// Continues the paused / failed job (and then the queue). Returns what was
  /// installed: an [OfflineMapInfo] (maps) or an [InstalledPoiPack] (POI
  /// packs), or null.
  Future<Object?> resume() async {
    if (_cancelling) return null; // its files are being deleted
    restore();
    final job = status.value.job;
    if (job == null) return null;
    return _drive(job, resuming: true);
  }

  // ── Queue ───────────────────────────────────────────────────────────────────

  /// True when [enqueue] would queue (a download runs or is paused) instead
  /// of starting at once — the screen's buttons then say "Queue".
  bool get queues {
    final s = status.value;
    return _running ||
        s.phase == DownloadPhase.paused ||
        (s.phase == DownloadPhase.failed && s.networkError && s.job != null);
  }

  /// Identity used for duplicates: the same region / POI pack, link URL, or
  /// aerial area + zoom range.
  static String identity(DownloadJob j) => switch (j.kind) {
        JobKind.region => 'region:${j.regionId}',
        JobKind.poi => 'poi:${j.regionId}',
        JobKind.link => 'link:${j.parts.isEmpty ? j.key : j.parts.first.url}',
        JobKind.ortho => 'ortho:${[
            j.bounds!.west,
            j.bounds!.south,
            j.bounds!.east,
            j.bounds!.north
          ].map((v) => v.toStringAsFixed(4)).join(',')}:${j.minZoom}-${j.maxZoom}',
      };

  /// Identity of an installed download: a region counts as installed only
  /// in the same catalogue version (a newer one is an update, not a duplicate).
  static String installedIdentity(DownloadJob j) =>
      j.kind == JobKind.region ? '${identity(j)}@${j.updated}' : identity(j);

  /// Whether [job] is already active, in the queue, or installed.
  DownloadDuplicate duplicateOf(DownloadJob job) {
    final listed = listedAs(job);
    if (listed != DownloadDuplicate.none) return listed;
    if (job.kind != JobKind.poi) {
      final file = _installedRecords()[installedIdentity(job)];
      if (file != null && _installedMapFiles().contains(file)) return DownloadDuplicate.installed;
    }
    return DownloadDuplicate.none;
  }

  /// Like [duplicateOf] without the installed check (cheap: per list row).
  ///
  /// A job that finished or failed for good no longer counts. A queued
  /// entry of an OLDER catalogue version (region / POI pack `updated`) does
  /// not count either: [enqueue] replaces it with the new version.
  DownloadDuplicate listedAs(DownloadJob job) {
    _loadQueue();
    final id = identity(job);
    final s = status.value;
    final finished = s.phase == DownloadPhase.done || (s.phase == DownloadPhase.failed && !s.retryable);
    if (s.job != null && !finished && identity(s.job!) == id) return DownloadDuplicate.active;
    for (final q in queue.value) {
      if (_blocks(q, job, id)) return DownloadDuplicate.queued;
    }
    return DownloadDuplicate.none;
  }

  /// Queue entry [q] is the same download as [job] (identity [id]).
  static bool _blocks(QueuedDownload q, DownloadJob job, String id) =>
      identity(q.job) == id &&
      !(q.state == QueueState.failed && !q.retryable) &&
      !_isOtherVersion(q.job, job);

  static bool _isOtherVersion(DownloadJob a, DownloadJob b) =>
      (a.kind == JobKind.region || a.kind == JobKind.poi) && a.updated != b.updated;

  Map<String, String> _installedRecords() {
    final raw = _store.read<Map>(installedKey);
    if (raw == null) return const {};
    return {for (final e in raw.entries) '${e.key}': '${e.value}'};
  }

  void _recordInstalled(DownloadJob job, OfflineMapInfo info) {
    final files = _installedMapFiles().toSet()..add(info.fileName);
    final m = {
      for (final e in _installedRecords().entries)
        if (files.contains(e.value)) e.key: e.value, // forget removed maps
      installedIdentity(job): info.fileName,
    };
    unawaited(_store.write(installedKey, m));
  }

  /// Adds [job] to the downloads: starts it at once when nothing runs or is
  /// paused, else queues it (FIFO). Throws [MapDownloadException] when it is
  /// already active / queued or the queue is full. An installed duplicate is
  /// the caller's question ([duplicateOf]). [EnqueueResult.result] completes
  /// (never with an error) when the job is installed, fails, is paused,
  /// cancelled or removed.
  Future<EnqueueResult> enqueue(DownloadJob job) async {
    restore();
    _checkNotListed(job);
    if (queue.value.length >= MapDownloadTuning.maxQueued) {
      throw const MapDownloadException('The download list is full — wait for some to finish or remove one.');
    }
    final warning = await spaceWarning(job);
    _checkNotListed(job); // the state may have changed during the await
    // Same download already in the list as another catalogue version, or
    // as a failure for good: the new job replaces it ("Replaced …").
    final id = identity(job);
    final replaced = [for (final q in queue.value) if (identity(q.job) == id) q];
    String? replacedName;
    if (replaced.isNotEmpty) {
      _setQueue([for (final q in queue.value) if (identity(q.job) != id) q]);
      for (final q in replaced) {
        _waiters.remove(q.job.key)?.complete(DownloadOutcome(job: q.job, phase: DownloadPhase.idle));
        if (q.job.key != job.key) {
          unawaited(_deleteFiles(q.job).catchError((_) {}));
        } else {
          // Same file stem (region / pack key): the new version starts afresh.
          await _deleteFiles(q.job).catchError((_) {});
        }
      }
      if (replaced.any((q) => _isOtherVersion(q.job, job))) replacedName = replaced.first.job.name;
    }
    final waiter = Completer<DownloadOutcome>();
    _waiters[job.key] = waiter;
    if (queues) {
      _setQueue([...queue.value, QueuedDownload(job: job)]);
      final position = queue.value.where((q) => q.state == QueueState.waiting).length;
      return EnqueueResult(
          queued: true, position: position, warning: warning, result: waiter.future, replacedOlder: replacedName);
    }
    _parkFailedActive(keepFinal: false);
    unawaited(_drive(job).then<void>((_) {}, onError: (_) {}));
    return EnqueueResult(
        queued: false, position: 0, warning: warning, result: waiter.future, replacedOlder: replacedName);
  }

  void _checkNotListed(DownloadJob job) {
    final d = listedAs(job);
    if (d == DownloadDuplicate.active) {
      throw MapDownloadException('"${job.name}" is already downloading (or paused) — see Downloads.');
    }
    if (d == DownloadDuplicate.queued) throw MapDownloadException('"${job.name}" is already in the download list.');
  }

  /// A warning when the active job, the waiting ones and [job] together need
  /// more storage than is free (null: fits, unknown, or [job] would be alone —
  /// its own start-time check then reports it). Each job is still checked
  /// when it starts.
  Future<String?> spaceWarning(DownloadJob job) async {
    final jobs = <DownloadJob>[job];
    final s = status.value;
    if (s.job != null && s.job!.key != job.key && (s.active || s.phase == DownloadPhase.paused || queues)) {
      jobs.add(s.job!);
    }
    for (final q in queue.value) {
      if (q.state == QueueState.waiting && q.job.key != job.key) jobs.add(q.job);
    }
    if (jobs.length == 1) return null;
    // The jobs run (and are installed) one after another: all of them stay on
    // the phone, plus the scratch room of the largest single job.
    var total = 0, scratch = 0, unknown = 0;
    for (final j in jobs) {
      final (rest, extra) = _need(j);
      if (_sizeUnknown(j)) unknown++;
      total += rest;
      if (extra > scratch) scratch = extra;
    }
    total += scratch;
    final int? free;
    try {
      final dir = await _workDir();
      if (!dir.existsSync()) dir.createSync(recursive: true);
      free = await _freeBytes(dir.path);
    } catch (_) {
      return null;
    }
    if (free == null || total + MapDownloadTuning.freeSpaceMarginBytes <= free) return null;
    final plus = unknown == 0 ? '' : ' plus $unknown download${unknown == 1 ? '' : 's'} of unknown size';
    return 'The downloads in the list need about ${formatMapBytes(total)}$plus, but only ${formatMapBytes(free)} '
        'is free — the later ones will stop for lack of space. Free some storage or remove a download.';
  }

  static bool _sizeUnknown(DownloadJob j) => j.kind != JobKind.ortho && j.bytes <= 0;

  /// Storage a job still needs: (bytes that stay, extra scratch while it
  /// runs). Same formula as the start-time check ([_checkSpace]): the rest
  /// of the file plus, for multi-part jobs, the largest part (it sits next to
  /// the growing output before it is appended); aerial: estimate + 20 %.
  static (int, int) _need(DownloadJob j) {
    if (j.kind == JobKind.ortho) return ((j.bytes * 1.2).round(), 0);
    final remaining = j.bytes - j.doneHint;
    final largest = j.parts.length > 1 ? j.parts.fold<int>(0, (a, p) => p.bytes > a ? p.bytes : a) : 0;
    return (remaining < 0 ? 0 : remaining, largest);
  }

  /// Retries a failed queue entry: starts it now (continuing from the data on
  /// disk) when nothing runs or is paused, else queues it again at the end.
  /// The future completes when that run ends (see [EnqueueResult.result]).
  Future<DownloadOutcome> retry(String key) {
    _loadQueue();
    final i = queue.value.indexWhere((q) => q.job.key == key && q.state == QueueState.failed);
    if (i < 0) return Future.value(DownloadOutcome(job: null, phase: DownloadPhase.idle));
    final item = queue.value[i];
    final waiter = Completer<DownloadOutcome>();
    _waiters[key] = waiter;
    final rest = [...queue.value]..removeAt(i);
    if (queues) {
      _setQueue([...rest, QueuedDownload(job: item.job, started: true)]);
    } else {
      _setQueue(rest);
      _parkFailedActive(keepFinal: false);
      unawaited(_drive(item.job, resuming: true).then<void>((_) {}, onError: (_) {}));
    }
    return waiter.future;
  }

  /// Retries every retryable failed entry, in list order (the first starts
  /// when nothing runs, the rest wait behind it).
  void retryAllFailed() {
    _loadQueue();
    for (final q in [...queue.value]) {
      if (q.state == QueueState.failed && q.retryable) unawaited(retry(q.job.key));
    }
  }

  /// Removes a waiting or failed entry and deletes its partial files.
  Future<void> remove(String key) async {
    _loadQueue();
    final i = queue.value.indexWhere((q) => q.job.key == key);
    if (i < 0) return;
    final job = queue.value[i].job;
    _setQueue([...queue.value]..removeAt(i));
    _waiters.remove(key)?.complete(DownloadOutcome(job: job, phase: DownloadPhase.idle));
    await _deleteFiles(job);
  }

  /// Clears a finished / failed-for-good status card (never touches a
  /// running or resumable job).
  void dismissFinished() {
    final s = status.value;
    if (_running || s.job == null) return;
    if (s.phase == DownloadPhase.done || (s.phase == DownloadPhase.failed && !s.retryable)) {
      status.value = const DownloadStatus.idle();
      _promoteNextPaused();
    }
  }

  /// A failed active job moves into [queue] (files kept for Retry) so the
  /// next job can start; a failure for good keeps only its message.
  void _parkFailedActive({bool keepFinal = true}) {
    final s = status.value;
    final job = s.job;
    if (_running || job == null || s.phase != DownloadPhase.failed) return;
    if (!s.retryable && !keepFinal) {
      // Its message was already on the card; nothing to retry.
      status.value = const DownloadStatus.idle();
      return;
    }
    _setQueue([
      ...queue.value,
      QueuedDownload(
          job: job, state: QueueState.failed, error: s.error, retryable: s.retryable, started: true),
    ]);
    unawaited(_store.remove(jobKey));
    status.value = const DownloadStatus.idle();
  }

  /// Runs [job] now and, when it settles, the queue: next job on install or
  /// cancel, park-and-continue on failure, stop on pause.
  Future<Object?> _drive(DownloadJob job, {bool resuming = false}) async {
    // A direct start (not the queue / Resume) must see a job paused before an
    // app restart — else it would overwrite it.
    if (!resuming) _restoreActive();
    if (_running) throw const MapDownloadException('Another map is downloading — wait or cancel it first.');
    final current = status.value.job;
    if (!resuming && current != null && current.key != job.key && status.value.resumable) {
      throw MapDownloadException('"${current.name}" is paused — resume or cancel it first.');
    }
    Object? result;
    String? error;
    try {
      result = await _start(job);
      return result;
    } on MapDownloadException catch (e) {
      error = e.message;
      rethrow;
    } finally {
      _settled(job, result, error);
    }
  }

  void _settled(DownloadJob job, Object? result, String? error) {
    final s = status.value;
    _waiters.remove(job.key)?.complete(DownloadOutcome(
        job: job,
        phase: s.job == null ? DownloadPhase.idle : s.phase,
        installed: result,
        error: error,
        removedOldBytes: result is OfflineMapInfo ? removedOldBytes : null));
    switch (s.phase) {
      case DownloadPhase.done:
        if (result is OfflineMapInfo) _recordInstalled(job, result);
        _advance();
      case DownloadPhase.idle: // cancelled while running
        _advance();
      case DownloadPhase.failed:
        // A connection failure would fail every next job in seconds (with a
        // burst of messages): the queue waits for Retry, like a pause. Only a
        // failure of this job (checksum, 404, space, unusable file) parks it.
        if (!s.networkError && queue.value.any((q) => q.state == QueueState.waiting)) {
          _parkFailedActive();
          _advance();
        }
      default: // paused: the whole queue waits for Resume
        break;
    }
  }

  /// Starts the first waiting job (if nothing runs).
  void _advance() {
    if (_running) return;
    final i = queue.value.indexWhere((q) => q.state == QueueState.waiting);
    if (i < 0) return;
    final next = queue.value[i].job;
    // Persist it as the active job before it leaves the queue (crash-safe:
    // [restore] drops the queue copy of the active job).
    unawaited(_store.write(jobKey, next.toJson()));
    _setQueue([...queue.value]..removeAt(i));
    unawaited(_drive(next, resuming: true).then<void>((_) {}, onError: (_) {}));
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
    // Everything that makes the job resumable goes BEFORE the first await, so
    // a Resume tapped meanwhile cannot start the job these files belong to.
    _cancelling = true;
    status.value = const DownloadStatus.idle();
    unawaited(_store.remove(jobKey));
    if (job != null) _waiters.remove(job.key)?.complete(DownloadOutcome(job: job, phase: DownloadPhase.idle));
    try {
      if (job != null) await _deleteFiles(job);
    } finally {
      _cancelling = false;
    }
    // The queue was stopped (paused / failed): the next job waits for a tap
    // (unless something was started meanwhile).
    if (!_running && status.value.job == null) _promoteNextPaused();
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

  /// Runs one job (checks are in [_drive]).
  Future<Object?> _start(DownloadJob job) async {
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
      if (info is OfflineMapInfo) removedOldBytes = await _removeSuperseded(job, info);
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
      final net = isTransientDownloadError(e);
      status.value = status.value.job == job
          ? status.value.copyWith(phase: DownloadPhase.failed, error: msg, bytesPerSec: 0, networkError: net)
          : DownloadStatus(job: job, phase: DownloadPhase.failed, error: msg, networkError: net);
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

  /// Bytes freed by removing the version a just-installed region map
  /// replaced ([_removeSuperseded]); null when nothing was removed. Set when
  /// a map job is installed (read it right after [resume] / a `start*` call
  /// returned the map — the next job only changes it when it installs;
  /// [DownloadOutcome.removedOldBytes] carries it for queued jobs).
  int? removedOldBytes;

  /// After a region map was downloaded, verified (sha256, in [runFileJob])
  /// and installed as the active map ([info]): deletes the earlier installed
  /// version(s) of the SAME region (an update would otherwise leave the old
  /// file using storage forever). Only files this service recorded for that
  /// region ([installedKey]) and still installed qualify; the remover refuses
  /// the active map. Returns the bytes freed, or null when nothing was
  /// removed. Links / aerial photos / imports are never touched: there is no
  /// "same map" for them.
  Future<int?> _removeSuperseded(DownloadJob job, OfflineMapInfo info) async {
    if (job.kind != JobKind.region) return null;
    try {
      return await _removeSupersededOf(job, info);
    } catch (_) {
      return null; // the new map is installed; a failed clean-up must not fail the job
    }
  }

  Future<int?> _removeSupersededOf(DownloadJob job, OfflineMapInfo info) async {
    final prefix = '${identity(job)}@';
    final installed = _installedMapFiles().toSet();
    final old = {
      for (final e in _installedRecords().entries)
        if (e.key.startsWith(prefix) && e.value != info.fileName && installed.contains(e.value)) e.value,
    };
    var freed = 0;
    var any = false;
    for (final f in old) {
      try {
        final n = await _removeSupersededMap(f, keep: info.fileName);
        if (n != null) {
          freed += n;
          any = true;
        }
      } catch (_) {
        // Best effort: a file that can't be deleted now is dropped as an
        // orphan on a later start (OfflineMapService._deleteOrphans) or stays listed.
      }
    }
    return any ? freed : null;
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
    final (rest, extra) = _need(job);
    final need = rest + extra;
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

  static Iterable<String> _defaultInstalledFiles() => OfflineMapService.instance.maps.map((m) => m.fileName);

  static Future<int?> _defaultRemoveSuperseded(String fileName, {required String keep}) =>
      OfflineMapService.instance.removeSuperseded(fileName, keep: keep);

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

/// Deletes the installed map [fileName] that the newly installed [keep]
/// replaced; returns the bytes freed, or null when it was not removed (not
/// installed, or still the active map). Default:
/// `OfflineMapService.removeSuperseded`.
typedef SupersededMapRemover = Future<int?> Function(String fileName, {required String keep});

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
    final st = res.statusCode;
    if (st == 429 || st >= 500) throw MapDownloadNetworkException('The server is busy (HTTP $st) — try again later.');
    throw MapDownloadException(st == 404
        ? 'File not found on the server (HTTP 404).'
        : 'The server answered HTTP $st.');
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
    throw MapDownloadNetworkException('Connection closed early ($have of $want bytes) — tap Resume.');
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

  /// The failure was the connection (no signal, timeout, server busy), not
  /// this job: the queue waits for Retry instead of failing every next job.
  final bool networkError;

  const DownloadStatus({
    required this.job,
    required this.phase,
    this.done = 0,
    this.total = 0,
    this.bytesPerSec = 0,
    this.error,
    this.retryable = true,
    this.networkError = false,
  });

  const DownloadStatus.idle() : this(job: null, phase: DownloadPhase.idle);

  bool get active =>
      phase == DownloadPhase.downloading || phase == DownloadPhase.verifying || phase == DownloadPhase.installing;

  /// A job that can be resumed (paused, or failed with a transient error).
  bool get resumable =>
      job != null && (phase == DownloadPhase.paused || (phase == DownloadPhase.failed && retryable));

  double? get fraction => total > 0 ? (done / total).clamp(0.0, 1.0) : null;

  DownloadStatus copyWith(
          {DownloadPhase? phase, int? done, int? total, double? bytesPerSec, String? error, bool? networkError}) =>
      DownloadStatus(
        job: job,
        phase: phase ?? this.phase,
        done: done ?? this.done,
        total: total ?? this.total,
        bytesPerSec: bytesPerSec ?? this.bytesPerSec,
        error: error ?? (phase == null || phase == DownloadPhase.failed ? this.error : null),
        retryable: retryable,
        networkError: networkError ?? (phase == null ? this.networkError : false),
      );
}

/// Whether a job is already in the downloads or installed ([MapDownloadService.duplicateOf]).
enum DownloadDuplicate { none, active, queued, installed }

enum QueueState { waiting, failed }

/// An entry of the download queue (persisted).
class QueuedDownload {
  final DownloadJob job;
  final QueueState state;

  /// Failure message (failed entries).
  final String? error;

  /// False when Retry makes no sense (the file was not a usable map).
  final bool retryable;

  /// It ran before (may have partial data on disk → Remove asks first).
  final bool started;

  const QueuedDownload(
      {required this.job, this.state = QueueState.waiting, this.error, this.retryable = true, this.started = false});

  Map<String, dynamic> toJson() => {
        'job': job.toJson(),
        'state': state.name,
        if (error != null) 'error': error,
        'retryable': retryable,
        'started': started,
      };

  factory QueuedDownload.fromJson(Map<String, dynamic> j) => QueuedDownload(
        job: DownloadJob.fromJson(Map<String, dynamic>.from(j['job'] as Map)),
        state: QueueState.values.byName(j['state'] as String),
        error: j['error'] as String?,
        retryable: (j['retryable'] as bool?) ?? true,
        started: (j['started'] as bool?) ?? false,
      );
}

/// What [MapDownloadService.enqueue] did.
class EnqueueResult {
  /// False: started at once.
  final bool queued;

  /// 1-based place among the waiting jobs (0 when started at once).
  final int position;

  /// Free-space warning for the whole list, or null.
  final String? warning;

  /// Completes when the job settles (never with an error).
  final Future<DownloadOutcome> result;

  /// Name of an older catalogue version of the same region / POI pack that
  /// was in the list and was replaced by this job, or null.
  final String? replacedOlder;

  const EnqueueResult(
      {required this.queued, required this.position, required this.warning, required this.result, this.replacedOlder});
}

/// How a job settled: [installed] (OfflineMapInfo / InstalledPoiPack) on
/// success, [error] on failure, else paused / cancelled / removed.
class DownloadOutcome {
  final DownloadJob? job;
  final DownloadPhase phase;
  final Object? installed;
  final String? error;

  /// A region map update: the bytes freed by deleting the replaced version
  /// (null: nothing removed).
  final int? removedOldBytes;
  const DownloadOutcome({required this.job, required this.phase, this.installed, this.error, this.removedOldBytes});
}

class MapDownloadException implements Exception {
  final String message;
  const MapDownloadException(this.message);
  @override
  String toString() => message;
}

/// A transfer failure caused by the connection or an overloaded server
/// (HTTP 429 / 5xx, body cut short) — not by the file itself.
class MapDownloadNetworkException extends MapDownloadException {
  const MapDownloadNetworkException(super.message);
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

/// True for failures of the connection / server rather than of the job:
/// no signal, timeouts, TLS, HTTP 429 / 5xx, a body cut short, a busy or
/// unreachable aerial-photo server. The queue then waits instead of moving on.
bool isTransientDownloadError(Object e) {
  if (e is MapDownloadNetworkException) return true;
  if (e is MapDownloadException) return false;
  if (e is OrthoDownloadException) {
    // ortho_downloader's connection / throttling messages.
    return e.message.startsWith('Network problem') || e.message.contains('server is busy');
  }
  return e is SocketException || e is HandshakeException || e is TimeoutException || e is HttpException;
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
