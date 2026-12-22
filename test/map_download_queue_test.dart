// S23: offline-download queue — FIFO order, persistence + restore, failure
// continues with the next, retry, remove / cancel, duplicates, free-space
// warning. No real network (in-memory HTTP), real files in a temp dir.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart' as crypto;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_storage/get_storage.dart';
import 'package:qth_dashboard/config/tuning.dart';
import 'package:qth_dashboard/models/map_catalog.dart';
import 'package:qth_dashboard/services/download_http.dart';
import 'package:qth_dashboard/services/map_download_service.dart';
import 'package:qth_dashboard/services/offline_map_service.dart';
import 'package:qth_dashboard/services/ortho_downloader.dart';

/// In-memory server; a URL with a gate waits for it before answering.
class _Http implements DownloadHttp {
  final files = <String, Uint8List>{};
  final gates = <String, Completer<void>>{};
  final requests = <String>[];

  @override
  Future<DownloadResponse> get(Uri url, {int rangeStart = 0}) async {
    final u = url.toString();
    requests.add(u);
    final g = gates[u];
    if (g != null) await g.future;
    final d = files[u];
    if (d == null) return DownloadResponse(statusCode: 404, body: const Stream.empty());
    final from = rangeStart > 0 && rangeStart < d.length ? rangeStart : 0;
    final slice = d.sublist(from);
    return DownloadResponse(
      statusCode: from > 0 ? 206 : 200,
      contentLength: slice.length,
      contentRange: from > 0 ? 'bytes $from-${d.length - 1}/${d.length}' : null,
      body: Stream.value(slice),
    );
  }

  @override
  void close() {}
}

String _sha(List<int> b) => crypto.sha256.convert(b).toString();

MapCatalogRegion _region(String id, List<int> data, {String updated = '2026-12-20'}) => MapCatalogRegion(
      id: id,
      name: 'Region $id',
      bounds: const MapBounds(19, 49, 20, 50),
      minZoom: 6,
      maxZoom: 12,
      format: 'png',
      attribution: '© OSM',
      updated: updated,
      bytes: data.length,
      sha256: _sha(data),
      parts: [MapCatalogPart(url: 'https://x/$id.mbtiles', bytes: data.length, sha256: _sha(data))],
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;
  var n = 0;

  setUpAll(() async {
    root = Directory.systemTemp.createTempSync('qth_dl_queue_test');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
        const MethodChannel('plugins.flutter.io/path_provider'), (_) async => root.path);
    await GetStorage.init();
  });
  tearDownAll(() {
    try {
      root.deleteSync(recursive: true);
    } catch (_) {}
  });

  late _Http http;
  late Directory work;
  late List<String> installs; // installed contents, in install order
  late Set<String> installedFiles;
  int? free;

  MapDownloadService svc() => MapDownloadService(
        httpFactory: () => http,
        workDir: () async => work,
        freeBytes: (_) async => free,
        installedMapFiles: () => installedFiles,
        installer: (path, {required displayName, fallbackAttribution}) async {
          installs.add(File(path).readAsStringSync());
          File(path).deleteSync();
          final f = 'map_${installs.length}.mbtiles';
          installedFiles.add(f);
          return OfflineMapInfo(fileName: f, name: displayName, format: 'png', sizeBytes: 1, attribution: 'a');
        },
      );

  setUp(() async {
    http = _Http();
    work = Directory('${root.path}/w${n++}')..createSync(recursive: true);
    installs = [];
    installedFiles = {};
    free = null;
    await GetStorage().erase();
  });

  /// Region [id] served with content "MAP-[id]"; gated when [gate].
  MapCatalogRegion serve(String id, {bool gate = false}) {
    final data = utf8.encode('MAP-$id');
    http.files['https://x/$id.mbtiles'] = Uint8List.fromList(data);
    if (gate) http.gates['https://x/$id.mbtiles'] = Completer<void>();
    return _region(id, data);
  }

  /// Waits until [s] reaches no running job and no waiting entry.
  Future<void> idle(MapDownloadService s) async {
    for (var i = 0; i < 500; i++) {
      if (!s.isRunning && !s.queue.value.any((q) => q.state == QueueState.waiting)) return;
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    fail('the queue did not finish');
  }

  Future<void> until(bool Function() cond) async {
    for (var i = 0; i < 500 && !cond(); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    expect(cond(), isTrue);
  }

  test('jobs queued while one runs install in FIFO order, one at a time', () async {
    final s = svc();
    final a = serve('a', gate: true), b = serve('b'), c = serve('c');
    expect(s.queues, isFalse);
    final ra = await s.enqueue(s.regionJob(a));
    expect(ra.queued, isFalse);
    expect(s.queues, isTrue);
    final rb = await s.enqueue(s.regionJob(b));
    final rc = await s.enqueue(s.regionJob(c));
    expect((rb.queued, rb.position), (true, 1));
    expect((rc.queued, rc.position), (true, 2));
    expect([for (final q in s.queue.value) q.job.name], ['Region b', 'Region c']);
    expect(http.requests.where((u) => u.contains('/b.') || u.contains('/c.')), isEmpty,
        reason: 'sequential: nothing else downloads while A runs');

    http.gates['https://x/a.mbtiles']!.complete();
    final outs = await Future.wait([ra.result, rb.result, rc.result]);
    expect(installs, ['MAP-a', 'MAP-b', 'MAP-c']);
    expect([for (final o in outs) (o.installed as OfflineMapInfo?)?.name], ['Region a', 'Region b', 'Region c']);
    await idle(s);
    expect(s.queue.value, isEmpty);
    expect(GetStorage().read(MapDownloadService.queueKey), isNull);
    expect(GetStorage().read(MapDownloadService.jobKey), isNull);
  });

  test('the queue persists; after a restart nothing starts until Resume, which runs the rest', () async {
    final s = svc();
    final a = serve('a', gate: true), b = serve('b');
    final ra = await s.enqueue(s.regionJob(a));
    await s.enqueue(s.regionJob(b));
    s.pause();
    http.gates['https://x/a.mbtiles']!.complete();
    expect((await ra.result).phase, DownloadPhase.paused);
    expect(GetStorage().read(MapDownloadService.queueKey), hasLength(1));
    final before = http.requests.length;

    // "App restart": a new service reads the persisted job and queue.
    final again = svc()..restore();
    expect(again.status.value.phase, DownloadPhase.paused);
    expect(again.status.value.job?.name, 'Region a');
    expect([for (final q in again.queue.value) (q.job.name, q.state)], [('Region b', QueueState.waiting)]);
    await Future<void>.delayed(const Duration(milliseconds: 30));
    expect(http.requests.length, before, reason: 'no download starts on app start');

    await again.resume();
    await idle(again);
    expect(installs, ['MAP-a', 'MAP-b']);
    expect(again.queue.value, isEmpty);
  });

  test('restore with a queue but no active job shows the first waiting one as paused (nothing starts)', () async {
    final s0 = svc();
    final a = serve('a'), b = serve('b');
    await GetStorage().write(MapDownloadService.queueKey, [
      QueuedDownload(job: s0.regionJob(a)).toJson(),
      QueuedDownload(job: s0.regionJob(b)).toJson(),
      {'job': {'kind': 'bogus'}, 'state': 'waiting'}, // corrupt → dropped
    ]);
    final s = svc()..restore();
    expect(s.status.value.phase, DownloadPhase.paused);
    expect(s.status.value.job?.name, 'Region a');
    expect([for (final q in s.queue.value) q.job.name], ['Region b']);
    expect(http.requests, isEmpty);
    expect(GetStorage().read<Map>(MapDownloadService.jobKey)?['name'], 'Region a');

    // A crash left the active job also in the queue: the active copy wins.
    await GetStorage().write(MapDownloadService.queueKey, [
      QueuedDownload(job: s0.regionJob(a)).toJson(),
      QueuedDownload(job: s0.regionJob(b)).toJson(),
    ]);
    final s2 = svc()..restore();
    expect(s2.status.value.job?.name, 'Region a');
    expect([for (final q in s2.queue.value) q.job.name], ['Region b']);
  });

  test('a failure is parked as failed and the queue continues; Retry installs it later', () async {
    final s = svc();
    final a = serve('a', gate: true), b = serve('b'), c = serve('c');
    http.files.remove('https://x/b.mbtiles'); // B: 404
    final ra = await s.enqueue(s.regionJob(a));
    final rb = await s.enqueue(s.regionJob(b));
    final rc = await s.enqueue(s.regionJob(c));
    http.gates['https://x/a.mbtiles']!.complete();
    await Future.wait([ra.result, rc.result]);
    final ob = await rb.result;
    expect(ob.error, contains('404'));
    await idle(s);
    expect(installs, ['MAP-a', 'MAP-c']);
    final failed = s.queue.value.single;
    expect((failed.job.name, failed.state, failed.retryable, failed.started),
        ('Region b', QueueState.failed, true, true));
    expect(failed.error, contains('404'));
    expect(GetStorage().read<List>(MapDownloadService.queueKey), hasLength(1), reason: 'failed entries persist');

    // Server fixed: Retry (nothing running) starts it at once.
    http.files['https://x/b.mbtiles'] = Uint8List.fromList(utf8.encode('MAP-b'));
    final o = await s.retry(failed.job.key);
    expect((o.installed as OfflineMapInfo?)?.name, 'Region b');
    expect(installs, ['MAP-a', 'MAP-c', 'MAP-b']);
    expect(s.queue.value, isEmpty);
  });

  test('a failure with nothing waiting stays the active job (Resume / Retry), a new job then parks it', () async {
    final s = svc();
    final a = serve('a'), b = serve('b');
    http.files.remove('https://x/a.mbtiles');
    final ra = await s.enqueue(s.regionJob(a));
    expect((await ra.result).error, contains('404'));
    expect(s.status.value.phase, DownloadPhase.failed);
    expect(s.queue.value, isEmpty);
    expect(s.queues, isFalse, reason: 'a failed job does not hold the queue');

    final rb = await s.enqueue(s.regionJob(b));
    expect(rb.queued, isFalse);
    expect((await rb.result).installed, isA<OfflineMapInfo>());
    expect([for (final q in s.queue.value) (q.job.name, q.state)], [('Region a', QueueState.failed)]);
  });

  test('Retry while another runs queues it again at the end', () async {
    final s = svc();
    final a = serve('a'), b = serve('b', gate: true);
    http.files.remove('https://x/a.mbtiles');
    await (await s.enqueue(s.regionJob(a))).result;
    final rb = await s.enqueue(s.regionJob(b)); // parks A, runs B (gated)
    await until(() => s.isRunning);
    http.files['https://x/a.mbtiles'] = Uint8List.fromList(utf8.encode('MAP-a'));
    final key = s.queue.value.single.job.key;
    final ra = s.retry(key);
    expect([for (final q in s.queue.value) (q.job.name, q.state)], [('Region a', QueueState.waiting)]);
    http.gates['https://x/b.mbtiles']!.complete();
    await rb.result;
    expect((await ra).installed, isA<OfflineMapInfo>());
    expect(installs, ['MAP-b', 'MAP-a']);
  });

  test('Remove drops a waiting job; Cancel of the running one deletes it and starts the next', () async {
    final s = svc();
    final a = serve('a', gate: true), b = serve('b'), c = serve('c');
    final ra = await s.enqueue(s.regionJob(a));
    final rb = await s.enqueue(s.regionJob(b));
    final rc = await s.enqueue(s.regionJob(c));
    await s.remove(s.queue.value.first.job.key); // B
    expect((await rb.result).phase, DownloadPhase.idle);
    expect([for (final q in s.queue.value) q.job.name], ['Region c']);

    await until(() => s.isRunning);
    await s.cancel(); // A is running: stops, deletes, continues with C
    http.gates['https://x/a.mbtiles']!.complete();
    expect((await ra.result).installed, isNull);
    expect((await rc.result).installed, isA<OfflineMapInfo>());
    await idle(s);
    expect(installs, ['MAP-c']);
    expect(http.requests.where((u) => u.contains('/b.')), isEmpty);
    expect(work.listSync().where((f) => f.path.contains('region_a')), isEmpty);
  });

  test('Cancel of a paused job keeps the queue stopped: the next one is shown paused', () async {
    final s = svc();
    final a = serve('a', gate: true), b = serve('b');
    final ra = await s.enqueue(s.regionJob(a));
    await s.enqueue(s.regionJob(b));
    s.pause();
    http.gates['https://x/a.mbtiles']!.complete();
    await ra.result;
    final before = http.requests.length;
    await s.cancel();
    expect(s.status.value.phase, DownloadPhase.paused);
    expect(s.status.value.job?.name, 'Region b');
    expect(s.queue.value, isEmpty);
    expect(http.requests.length, before);
    expect(await s.resume(), isA<OfflineMapInfo>());
    expect(installs, ['MAP-b']);
  });

  test('duplicates: the same region active / queued is refused; installed is reported; a newer one is not', () async {
    final s = svc();
    final a = serve('a', gate: true), b = serve('b');
    final ra = await s.enqueue(s.regionJob(a));
    await s.enqueue(s.regionJob(b));
    expect(s.duplicateOf(s.regionJob(a)), DownloadDuplicate.active);
    expect(s.duplicateOf(s.regionJob(b)), DownloadDuplicate.queued);
    await expectLater(s.enqueue(s.regionJob(a)),
        throwsA(isA<MapDownloadException>().having((e) => e.message, 'm', contains('already downloading'))));
    await expectLater(s.enqueue(s.regionJob(b)),
        throwsA(isA<MapDownloadException>().having((e) => e.message, 'm', contains('already in the download list'))));
    expect(s.queue.value, hasLength(1));

    http.gates['https://x/a.mbtiles']!.complete();
    await ra.result;
    await idle(s);
    expect(s.duplicateOf(s.regionJob(a)), DownloadDuplicate.installed);
    expect(s.duplicateOf(s.regionJob(_region('a', utf8.encode('MAP-a'), updated: '2027-06-01'))),
        DownloadDuplicate.none, reason: 'a newer catalogue version is an update');
    installedFiles.clear(); // the user removed the maps
    expect(s.duplicateOf(s.regionJob(a)), DownloadDuplicate.none);

    // Links by URL, aerial photos by area + zoom.
    final l1 = s.linkJob('https://x/l.mbtiles');
    final l2 = s.linkJob('https://x/l.mbtiles');
    expect(l1.key, isNot(l2.key));
    expect(MapDownloadService.identity(l1), MapDownloadService.identity(l2));
    final plan = OrthoPlan.of(const MapBounds(19.94, 49.27, 19.98, 49.30), maxZoom: 15)!;
    final plan16 = OrthoPlan.of(const MapBounds(19.94, 49.27, 19.98, 49.30), maxZoom: 16)!;
    expect(MapDownloadService.identity(s.orthoJob(plan)), MapDownloadService.identity(s.orthoJob(plan)));
    expect(MapDownloadService.identity(s.orthoJob(plan)), isNot(MapDownloadService.identity(s.orthoJob(plan16))));
    expect(s.orthoJob(plan).name, isNot(s.orthoJob(plan16).name), reason: 'queued aerial photos are told apart');
  });

  test('free-space warning when the whole list does not fit; each job is still checked at its start', () async {
    final s = svc();
    final a = serve('a', gate: true), b = serve('b'), c = serve('c');
    free = MapDownloadTuning.freeSpaceMarginBytes + 12; // fits one 5-byte map with its margin, not more
    final ra = await s.enqueue(s.regionJob(a));
    expect(ra.warning, isNull, reason: 'alone: its own start check reports it');
    final rb = await s.enqueue(s.regionJob(b));
    expect(rb.warning, isNull);
    final rc = await s.enqueue(s.regionJob(c));
    expect(rc.warning, contains('only'));
    expect(rc.warning, contains('free'));
    expect(rc.queued, isTrue, reason: 'a warning, not a refusal');
    free = null;
    http.gates['https://x/a.mbtiles']!.complete();
    await Future.wait([ra.result, rb.result, rc.result]);
  });

  test('the list is capped', () async {
    final s = svc();
    final a = serve('a', gate: true);
    await s.enqueue(s.regionJob(a));
    for (var i = 0; i < MapDownloadTuning.maxQueued; i++) {
      await s.enqueue(s.linkJob('https://x/l$i.mbtiles'));
    }
    await expectLater(s.enqueue(s.linkJob('https://x/more.mbtiles')),
        throwsA(isA<MapDownloadException>().having((e) => e.message, 'm', contains('full'))));
    s.pause();
    http.gates['https://x/a.mbtiles']!.complete();
  });

  test('a direct start (Settings POI update) is refused while a job from before a restart is paused', () async {
    final s = svc();
    final a = serve('a', gate: true), b = serve('b');
    final ra = await s.enqueue(s.regionJob(a));
    s.pause();
    http.gates['https://x/a.mbtiles']!.complete();
    await ra.result;
    final again = svc(); // restore() not called (screen never opened)
    await expectLater(again.startRegion(b),
        throwsA(isA<MapDownloadException>().having((e) => e.message, 'm', contains('is paused'))));
    expect(GetStorage().read<Map>(MapDownloadService.jobKey)?['name'], 'Region a');
  });
}
