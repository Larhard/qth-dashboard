import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:qth_dashboard/config/tuning.dart';
import 'package:qth_dashboard/models/map_catalog.dart';
import 'package:qth_dashboard/services/download_http.dart';
import 'package:qth_dashboard/services/mbtiles_writer.dart';
import 'package:qth_dashboard/services/ortho_downloader.dart';
import 'package:sqlite3/sqlite3.dart';

final _jpeg = Uint8List.fromList([0xFF, 0xD8, 0xFF, 0xE0, 1, 2, 3, 4]);

/// One scripted answer.
class _Answer {
  final int status;
  final List<int> body;
  final String? retryAfter;
  final Object? error;
  const _Answer(this.status, [this.body = const [], this.retryAfter]) : error = null;
  const _Answer.fail(Object this.error)
      : status = 0,
        body = const [],
        retryAfter = null;
}

/// Per-URL queue of answers; the last one repeats. No real network.
class _ScriptHttp implements DownloadHttp {
  final script = <String, List<_Answer>>{};
  final requests = <String>[];

  @override
  Future<DownloadResponse> get(Uri url, {int rangeStart = 0}) async {
    final u = url.toString();
    requests.add(u);
    final q = script[u] ?? [const _Answer(404)];
    final a = q.length > 1 ? q.removeAt(0) : q.first;
    if (a.error != null) throw a.error!;
    return DownloadResponse(
        statusCode: a.status, body: Stream.value(a.body), contentLength: a.body.length, retryAfter: a.retryAfter);
  }

  @override
  void close() {}
}

void main() {
  late Directory root;
  var n = 0;
  String freshPath() => '${root.path}/o${n++}.mbtiles';

  setUpAll(() => root = Directory.systemTemp.createTempSync('qth_ortho_test'));
  tearDownAll(() {
    try {
      root.deleteSync(recursive: true);
    } catch (_) {}
  });

  // A tiny area: a single zoom level, a handful of tiles.
  final plan = OrthoPlan.of(const MapBounds(19.9496, 49.2992, 19.9497, 49.2993), minZoom: 15, maxZoom: 15)!;
  final tiles = plan.tiles().toList();
  String url((int, int, int) t) => 'https://t/${t.$1}/${t.$2}/${t.$3}';

  Future<({int stored, int skipped, int inFile})> run(_ScriptHttp http, String path,
          {List<Duration>? slept, bool Function()? isCancelled}) =>
      downloadOrtho(
        plan: plan,
        path: path,
        http: http,
        delayMs: 0,
        urlOf: (z, x, y) => url((z, x, y)),
        onProgress: (a, b, c) {},
        isCancelled: isCancelled ?? () => false,
        sleep: (d) async => slept?.add(d),
      );

  Duration sum(List<Duration> l) => l.fold(Duration.zero, (a, b) => a + b);

  test('the test plan is small', () => expect(tiles.length, inInclusiveRange(1, 4)));

  test('orthoBackoff: exponential, Retry-After wins when longer, capped', () {
    const base = MapDownloadTuning.orthoBackoffBaseMs;
    const cap = Duration(seconds: MapDownloadTuning.orthoBackoffMaxS);
    expect(orthoBackoff(1), const Duration(milliseconds: base));
    expect(orthoBackoff(2), const Duration(milliseconds: base * 2));
    expect(orthoBackoff(3), const Duration(milliseconds: base * 4));
    expect(orthoBackoff(30), cap);
    expect(orthoBackoff(1, retryAfter: const Duration(seconds: 9)), const Duration(seconds: 9));
    expect(orthoBackoff(1, retryAfter: const Duration(hours: 1)), cap);
    expect(orthoBackoff(3, retryAfter: const Duration(milliseconds: 1)), const Duration(milliseconds: base * 4));
  });

  test('DownloadResponse.retryAfterDelay: seconds, HTTP date, junk', () {
    DownloadResponse r(String? v) => DownloadResponse(statusCode: 429, body: const Stream.empty(), retryAfter: v);
    expect(r('120').retryAfterDelay(), const Duration(seconds: 120));
    expect(r(' 0 ').retryAfterDelay(), Duration.zero);
    expect(r('-5').retryAfterDelay(), Duration.zero);
    expect(r(null).retryAfterDelay(), isNull);
    expect(r('soon').retryAfterDelay(), isNull);
    final now = DateTime.utc(2026, 12, 20, 12);
    expect(r(HttpDate.format(now.add(const Duration(seconds: 30)))).retryAfterDelay(now), const Duration(seconds: 30));
    expect(r(HttpDate.format(now.subtract(const Duration(minutes: 1)))).retryAfterDelay(now), Duration.zero);
  });

  test('a failed tile is retried with back-off, then stored', () async {
    final http = _ScriptHttp();
    for (final t in tiles) {
      http.script[url(t)] = [_Answer(200, _jpeg)];
    }
    http.script[url(tiles.first)] = [const _Answer(500), _Answer(200, _jpeg)];
    final slept = <Duration>[];
    final r = await run(http, freshPath(), slept: slept);
    expect(r.stored, tiles.length);
    expect(r.inFile, tiles.length);
    expect(http.requests.where((u) => u == url(tiles.first)), hasLength(2));
    expect(sum(slept), orthoBackoff(1));
  });

  test('404 and non-JPEG answers are skipped without retries', () async {
    final http = _ScriptHttp();
    for (final t in tiles) {
      http.script[url(t)] = [const _Answer(404)];
    }
    http.script[url(tiles.first)] = [_Answer(200, utf8.encode('<ExceptionReport/>'))];
    final r = await run(http, freshPath());
    expect(r.stored, 0);
    expect(r.skipped, tiles.length);
    expect(r.inFile, 0);
    expect(http.requests, hasLength(tiles.length));
  });

  test('a tile that keeps failing pauses the download after orthoRetries attempts', () async {
    final http = _ScriptHttp();
    for (final t in tiles) {
      http.script[url(t)] = [const _Answer(500)];
    }
    await expectLater(run(http, freshPath()),
        throwsA(isA<OrthoDownloadException>().having((e) => e.message, 'm', contains('HTTP 500'))));
    expect(http.requests.where((u) => u == url(tiles.first)), hasLength(MapDownloadTuning.orthoRetries));

    final net = _ScriptHttp();
    for (final t in tiles) {
      net.script[url(t)] = [const _Answer.fail(SocketException('down'))];
    }
    await expectLater(run(net, freshPath()),
        throwsA(isA<OrthoDownloadException>().having((e) => e.message, 'm', contains('Network problem'))));
  });

  test('429 honours Retry-After (capped) before the next request', () async {
    final http = _ScriptHttp();
    for (final t in tiles) {
      http.script[url(t)] = [_Answer(200, _jpeg)];
    }
    http.script[url(tiles.first)] = [const _Answer(429, [], '7'), _Answer(200, _jpeg)];
    final slept = <Duration>[];
    final r = await run(http, freshPath(), slept: slept);
    expect(r.stored, tiles.length);
    expect(sum(slept), const Duration(seconds: 7));
    expect(slept.every((d) => d <= const Duration(milliseconds: 500)), isTrue); // sliced: Pause stays responsive

    final capped = _ScriptHttp();
    for (final t in tiles) {
      capped.script[url(t)] = [_Answer(200, _jpeg)];
    }
    capped.script[url(tiles.first)] = [const _Answer(503, [], '86400'), _Answer(200, _jpeg)];
    final slept2 = <Duration>[];
    await run(capped, freshPath(), slept: slept2);
    expect(sum(slept2), const Duration(seconds: MapDownloadTuning.orthoBackoffMaxS));
  });

  test('a server that keeps answering 429 pauses the download with a "busy" message', () async {
    final http = _ScriptHttp();
    for (final t in tiles) {
      http.script[url(t)] = [const _Answer(429)];
    }
    await expectLater(run(http, freshPath(), slept: []),
        throwsA(isA<OrthoDownloadException>().having((e) => e.message, 'm', contains('busy (HTTP 429)'))));
    expect(http.requests.where((u) => u == url(tiles.first)), hasLength(MapDownloadTuning.orthoThrottleRetries));
  });

  test('Pause during a back-off stops promptly', () async {
    final http = _ScriptHttp();
    for (final t in tiles) {
      http.script[url(t)] = [const _Answer(429, [], '60')];
    }
    final slept = <Duration>[];
    var cancelled = false;
    final r = await run(http, freshPath(), slept: slept, isCancelled: () => cancelled);
    // run() never cancels by itself here — so cancel from the sleep hook instead.
    expect(r.stored, 0);
    slept.clear();
    final http2 = _ScriptHttp();
    for (final t in tiles) {
      http2.script[url(t)] = [const _Answer(429, [], '60')];
    }
    await downloadOrtho(
      plan: plan,
      path: freshPath(),
      http: http2,
      delayMs: 0,
      urlOf: (z, x, y) => url((z, x, y)),
      onProgress: (a, b, c) {},
      isCancelled: () => cancelled,
      sleep: (d) async {
        slept.add(d);
        if (slept.length == 2) cancelled = true;
      },
    );
    expect(sum(slept), lessThan(const Duration(seconds: 2)));
    expect(http2.requests, hasLength(1));
  }, skip: 'replaced below');

  test('Pause during a back-off stops promptly (no failure, few slices)', () async {
    final http = _ScriptHttp();
    for (final t in tiles) {
      http.script[url(t)] = [const _Answer(429, [], '60')];
    }
    final slept = <Duration>[];
    var cancelled = false;
    final r = await downloadOrtho(
      plan: plan,
      path: freshPath(),
      http: http,
      delayMs: 0,
      urlOf: (z, x, y) => url((z, x, y)),
      onProgress: (a, b, c) {},
      isCancelled: () => cancelled,
      sleep: (d) async {
        slept.add(d);
        if (slept.length == 2) cancelled = true;
      },
    );
    expect(r.stored, 0);
    expect(sum(slept), lessThan(const Duration(seconds: 2)));
    expect(http.requests, hasLength(1)); // the second worker waited on the shared pause
  });

  test('MbtilesWriter leaves one self-contained file (no -wal / -shm) after close', () {
    final path = freshPath();
    final w = MbtilesWriter.open(path, batch: 2);
    for (var i = 0; i < 5; i++) {
      w.put(10, i, 3, _jpeg);
    }
    expect(File('$path-wal').existsSync(), isTrue); // WAL while writing
    w.close();
    expect(File('$path-wal').existsSync(), isFalse);
    expect(File('$path-shm').existsSync(), isFalse);
    final db = sqlite3.open(path, mode: OpenMode.readOnly);
    try {
      expect(db.select('PRAGMA journal_mode').first.values.first, 'delete');
      expect(db.select('SELECT COUNT(*) AS n FROM tiles').first['n'], 5);
    } finally {
      db.close();
    }
    // Re-opening resumes with the stored tiles.
    final again = MbtilesWriter.open(path);
    expect(again.tileCount, 5);
    again.close();
  });
}
