import 'dart:async';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/painting.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart';
import 'package:http/testing.dart';
import 'package:qth_dashboard/config/tuning.dart';
import 'package:qth_dashboard/map/tile_cache/cached_tile_provider.dart';
import 'package:qth_dashboard/map/tile_cache/tile_cache_backend.dart';

/// In-memory backend recording calls.
class FakeBackend implements TileCacheBackend {
  final tiles = <TileKey, StoredTile>{};
  final puts = <(TileKey, StoredTile?, int)>[]; // key, tile (null = 304), staleAt
  final preloaded = <TileKey>[];
  int refs = 0;
  int staleAtLookups = 0;

  /// The cap guard's answer, and how often it was asked.
  bool room = true;
  int roomChecks = 0;

  /// Web-like backends: no conditional headers; only some hosts cached.
  bool conditional = true;
  bool Function(String host) hosts = _all;
  static bool _all(String _) => true;

  @override
  bool get conditionalRequests => conditional;
  @override
  bool cachesHost(String host) => hosts(host);

  @override
  void acquire() => refs++;
  @override
  void release() => refs--;
  @override
  Future<StoredTile?> get(TileKey key) async => tiles[key];
  @override
  Future<int?> staleAt(TileKey key) async {
    staleAtLookups++;
    return tiles[key]?.staleAtMs;
  }

  @override
  Future<TileMeta?> meta(TileKey key) async {
    staleAtLookups++;
    final t = tiles[key];
    return t == null ? null : (staleAtMs: t.staleAtMs, lastModifiedMs: t.lastModifiedMs, etag: t.etag);
  }

  @override
  Future<bool> preloadRoom(int incomingBytes) async {
    roomChecks++;
    return room;
  }
  @override
  Future<TileFallback> fallback(TileKey key, int levels) async {
    StoredTile? a;
    var dz = 0;
    for (var d = 1; d <= levels && a == null; d++) {
      a = tiles[(source: key.source, z: key.z - d, x: key.x >> d, y: key.y >> d)];
      dz = d;
    }
    final kids = <(int, int), StoredTile>{};
    for (var dy = 0; dy < 2; dy++) {
      for (var dx = 0; dx < 2; dx++) {
        final t = tiles[(source: key.source, z: key.z + 1, x: key.x * 2 + dx, y: key.y * 2 + dy)];
        if (t != null) kids[(dx, dy)] = t;
      }
    }
    return TileFallback(dz: a == null ? 0 : dz, ancestor: a, children: kids);
  }

  @override
  void put(TileKey key,
      {required int staleAtMs, int? lastModifiedMs, String? etag, Uint8List? bytes, bool preload = false}) {
    if (preload) preloaded.add(key);
    puts.add((key, bytes == null ? null : StoredTile(bytes: bytes, staleAtMs: staleAtMs, etag: etag), staleAtMs));
    if (bytes != null) {
      tiles[key] = StoredTile(bytes: bytes, staleAtMs: staleAtMs, lastModifiedMs: lastModifiedMs, etag: etag);
    }
  }
}

final png = Uint8List.fromList([0x89, 0x50, 0x4E, 0x47, 0, 0, 0, 0]);
final png2 = Uint8List.fromList([0x89, 0x50, 0x4E, 0x47, 1, 1, 1, 1]);
const key = (source: 't.example', z: 5, x: 3, y: 4);
const url = 'https://t.example/5/3/4.png';
const fresh = {'cache-control': 'max-age=86400', 'date': 'Tue, 22 Dec 2026 10:00:00 GMT'};

int nowMs = DateTime.utc(2026, 12, 22, 10).millisecondsSinceEpoch;

Future<({Uint8List bytes, TileOrigin origin})?> resolve(FakeBackend b, Client c, {Duration? timeout}) =>
    resolveTileBytes(
      url: url,
      key: key,
      headers: const {'User-Agent': 'flutter_map (qth_dashboard)'},
      client: c,
      backend: b,
      now: () => nowMs,
      revalidateTimeout: timeout ?? const Duration(seconds: 4),
    );

void main() {
  test('looksLikeImage: PNG / JPEG yes; XML error page no', () {
    expect(looksLikeImage(png), isTrue);
    expect(looksLikeImage(Uint8List.fromList([0xFF, 0xD8, 0xFF, 0xE0])), isTrue);
    expect(looksLikeImage(Uint8List.fromList('<?xml version="1.0"?>'.codeUnits)), isFalse);
  });

  test('fresh cached tile: served without a request', () async {
    final b = FakeBackend()..tiles[key] = StoredTile(bytes: png, staleAtMs: nowMs + 1000);
    var requests = 0;
    final r = await resolve(b, MockClient((_) async {
      requests++;
      return Response('', 500);
    }));
    expect(r!.origin, TileOrigin.cache);
    expect(requests, 0);
  });

  test('not cached: downloaded, stored with metadata, User-Agent sent', () async {
    final b = FakeBackend();
    String? ua;
    final r = await resolve(b, MockClient((req) async {
      ua = req.headers['User-Agent'];
      return Response.bytes(png, 200, headers: {...fresh, 'etag': '"v1"'});
    }));
    expect(r!.origin, TileOrigin.network);
    expect(ua, 'flutter_map (qth_dashboard)');
    expect(b.tiles[key]!.etag, '"v1"');
    expect(b.tiles[key]!.staleAtMs, greaterThan(nowMs));
  });

  test('200 with a non-image body (XML exception) is not cached', () async {
    final b = FakeBackend();
    final r = await resolve(b, MockClient((_) async => Response('<ExceptionReport/>', 200, headers: fresh)));
    expect(r, isNull);
    expect(b.puts, isEmpty);
  });

  test('stale tile: conditional request; 304 refreshes metadata and serves the cached bytes', () async {
    final b = FakeBackend()
      ..tiles[key] = StoredTile(bytes: png, staleAtMs: nowMs - 1, etag: '"v1"', lastModifiedMs: 0);
    Map<String, String>? sent;
    final r = await resolve(b, MockClient((req) async {
      sent = req.headers;
      return Response('', 304, headers: fresh);
    }));
    expect(r!.origin, TileOrigin.revalidated);
    expect(r.bytes, png);
    expect(sent!['If-None-Match'], '"v1"');
    expect(sent!['If-Modified-Since'], 'Thu, 01 Jan 1970 00:00:00 GMT');
    expect(b.puts.single.$2, isNull, reason: 'metadata only');
    expect(b.puts.single.$3, greaterThan(nowMs));
  });

  test('stale tile: changed on the server → new bytes stored', () async {
    final b = FakeBackend()..tiles[key] = StoredTile(bytes: png, staleAtMs: nowMs - 1, etag: '"v1"');
    final r = await resolve(b, MockClient((_) async => Response.bytes(png2, 200, headers: fresh)));
    expect(r!.origin, TileOrigin.network);
    expect(b.tiles[key]!.bytes, png2);
  });

  test('stale tile offline (connection error) → stale bytes, quietly; nothing stored', () async {
    final b = FakeBackend()..tiles[key] = StoredTile(bytes: png, staleAtMs: nowMs - 1);
    final r = await resolve(b, MockClient((_) async => throw ClientException('Failed host lookup')));
    expect(r!.origin, TileOrigin.stale);
    expect(r.bytes, png);
    expect(b.puts, isEmpty);
  });

  test('stale tile, server error → stale bytes', () async {
    final b = FakeBackend()..tiles[key] = StoredTile(bytes: png, staleAtMs: nowMs - 1);
    final r = await resolve(b, MockClient((_) async => Response('busy', 503)));
    expect(r!.origin, TileOrigin.stale);
  });

  test('stale tile, no answer within the timeout → request aborted, stale bytes', () async {
    final b = FakeBackend()..tiles[key] = StoredTile(bytes: png, staleAtMs: nowMs - 1);
    var aborted = false;
    final c = MockClient.streaming((req, _) async {
      await (req as Abortable).abortTrigger;
      aborted = true;
      throw RequestAbortedException(req.url);
    });
    final r = await resolve(b, c, timeout: const Duration(milliseconds: 20));
    expect(r!.origin, TileOrigin.stale);
    expect(aborted, isTrue);
  });

  test('web backend (no conditional requests): a stale tile is re-fetched with a plain GET (no CORS preflight)',
      () async {
    final b = FakeBackend()
      ..conditional = false
      ..tiles[key] = StoredTile(bytes: png, staleAtMs: nowMs - 1, etag: '"v1"', lastModifiedMs: 0);
    Map<String, String>? sent;
    final r = await resolve(b, MockClient((req) async {
      sent = req.headers;
      return Response.bytes(png2, 200, headers: fresh);
    }));
    expect(sent!.containsKey('If-None-Match'), isFalse);
    expect(sent!.containsKey('If-Modified-Since'), isFalse);
    expect(r!.origin, TileOrigin.network);
    expect(b.tiles[key]!.bytes, png2);
  });

  test('browser CORS response (Cache-Control only: no Date, no ETag) is still cached, fresh for max-age', () async {
    final b = FakeBackend();
    final r = await resolve(b, MockClient((_) async => Response.bytes(png, 200, headers: {'cache-control': 'max-age=86400'})));
    expect(r!.origin, TileOrigin.network);
    final t = b.tiles[key]!;
    final expected = DateTime.now().add(const Duration(seconds: 86400)).millisecondsSinceEpoch;
    expect((t.staleAtMs - expected).abs(), lessThan(60000));
    expect(t.etag, isNull);
  });

  group('staleDisplayLimit (OSM: a year)', () {
    const osm = (source: 'tile.openstreetmap.org', z: 5, x: 3, y: 4);
    const day = 86400000;
    Future<({Uint8List bytes, TileOrigin origin})?> resolveOsm(FakeBackend b, Client c) => resolveTileBytes(
        url: 'https://tile.openstreetmap.org/5/3/4.png',
        key: osm,
        headers: const {},
        client: c,
        backend: b,
        now: () => nowMs);
    final offline = MockClient((_) async => throw ClientException('offline'));

    test('OSM tile stale for < a year: shown offline', () async {
      final b = FakeBackend()..tiles[osm] = StoredTile(bytes: png, staleAtMs: nowMs - 364 * day);
      expect((await resolveOsm(b, offline))!.origin, TileOrigin.stale);
    });

    test('OSM tile stale for > a year: not shown offline; refetched plainly online', () async {
      final b = FakeBackend()
        ..tiles[osm] = StoredTile(bytes: png, staleAtMs: nowMs - 366 * day, etag: '"v1"');
      expect(await resolveOsm(b, offline), isNull);
      final r = await resolveOsm(
          b,
          MockClient((req) async {
            expect(req.headers.containsKey('If-None-Match'), isFalse);
            return Response.bytes(png2, 200, headers: fresh);
          }));
      expect(r!.origin, TileOrigin.network);
    });

    test('other hosts: no limit', () async {
      final b = FakeBackend()..tiles[key] = StoredTile(bytes: png, staleAtMs: nowMs - 3650 * day);
      expect((await resolve(b, offline))!.origin, TileOrigin.stale);
    });

    test('fallback drops OSM tiles past the limit, keeps others', () {
      final old = StoredTile(bytes: png, staleAtMs: nowMs - 400 * day);
      final ok = StoredTile(bytes: png2, staleAtMs: nowMs - 10 * day);
      final fb = TileFallback(dz: 2, ancestor: old, children: {(0, 0): ok, (1, 1): old});
      final u = fb.usableAt('tile.openstreetmap.org', nowMs);
      expect(u.ancestor, isNull);
      expect(u.children.keys, [(0, 0)]);
      expect(identical(fb.usableAt('t.example', nowMs), fb), isTrue);
      final none = TileFallback(dz: 1, ancestor: old).usableAt('tile.openstreetmap.org', nowMs);
      expect(none.isEmpty, isTrue);
    });
  });

  test('not cached and offline → null (fallback drawing takes over)', () async {
    final r = await resolve(FakeBackend(), MockClient((_) async => throw ClientException('offline')));
    expect(r, isNull);
  });

  group('drawing (needs the engine)', () {
    Future<Uint8List> solidPng(List<ui.Color> quadrants, {int size = 256}) async {
      final rec = ui.PictureRecorder();
      final c = ui.Canvas(rec);
      final h = size / 2;
      for (var i = 0; i < 4; i++) {
        c.drawRect(ui.Rect.fromLTWH((i % 2) * h, (i ~/ 2) * h, h, h), ui.Paint()..color = quadrants[i]);
      }
      final img = await rec.endRecording().toImage(size, size);
      final data = await img.toByteData(format: ui.ImageByteFormat.png);
      return data!.buffer.asUint8List();
    }

    Future<ui.Color> pixel(ui.Image img, int x, int y) async {
      final d = (await img.toByteData(format: ui.ImageByteFormat.rawRgba))!;
      final o = (y * img.width + x) * 4;
      return ui.Color.fromARGB(d.getUint8(o + 3), d.getUint8(o), d.getUint8(o + 1), d.getUint8(o + 2));
    }

    Future<ui.Image?> decoded(TileKey _, StoredTile t) async {
      final codec = await ui.instantiateImageCodec(t.bytes);
      return (await codec.getNextFrame()).image;
    }

    const red = ui.Color(0xFFFF0000), green = ui.Color(0xFF00FF00);
    const blue = ui.Color(0xFF0000FF), white = ui.Color(0xFFFFFFFF);

    testWidgets('missing tile from its ancestor: the matching quarter, scaled up', (tester) async {
      await tester.runAsync(() async {
        final parent = await solidPng([red, green, blue, white]);
        // key (5,3,4): parent (4,1,2); x odd → right half, y even → top half → green.
        final img = await renderFallbackImage(
            key, TileFallback(dz: 1, ancestor: StoredTile(bytes: parent, staleAtMs: 0)),
            decoded: decoded);
        expect(img!.width, 256);
        expect(await pixel(img, 10, 10), green);
        expect(await pixel(img, 245, 245), green);
      });
    });

    testWidgets('missing tile from its children (zoom out): quadrants, over the ancestor', (tester) async {
      await tester.runAsync(() async {
        final r = await solidPng([red, red, red, red]);
        final b = await solidPng([blue, blue, blue, blue]);
        final parent = await solidPng([white, white, white, white]);
        final img = await renderFallbackImage(
          key,
          TileFallback(dz: 1, ancestor: StoredTile(bytes: parent, staleAtMs: 0), children: {
            (0, 0): StoredTile(bytes: r, staleAtMs: 0),
            (1, 1): StoredTile(bytes: b, staleAtMs: 0),
          }),
          decoded: decoded,
        );
        expect(await pixel(img!, 30, 30), red);
        expect(await pixel(img, 200, 200), blue);
        expect(await pixel(img, 200, 30), white, reason: 'no child there: ancestor shows');
      });
    });

    testWidgets('nothing cached → null', (tester) async {
      expect(await renderFallbackImage(key, const TileFallback(), decoded: decoded), isNull);
    });

    Future<ImageInfo> load(CachedTileProvider p, TileCoordinates c, String template) {
      final ip = p.getImageWithCancelLoadingSupport(
          c, TileLayer(urlTemplate: template), Completer<void>().future);
      final done = Completer<ImageInfo>();
      ip.resolve(ImageConfiguration.empty).addListener(ImageStreamListener(
          (info, _) => done.complete(info), onError: (e, _) => done.completeError(e)));
      return done.future;
    }

    testWidgets('provider: offline + cached ancestor → drawn, not an error; acquire / release', (tester) async {
      await tester.runAsync(() async {
        final b = FakeBackend();
        b.tiles[(source: 't.example', z: 4, x: 1, y: 2)] =
            StoredTile(bytes: await solidPng([red, green, blue, white]), staleAtMs: 0);
        final p = CachedTileProvider(backend: b, httpClient: MockClient((_) async => throw ClientException('offline')));
        expect(b.refs, 1);
        final info = await load(p, const TileCoordinates(3, 4, 5), 'https://t.example/{z}/{x}/{y}.png');
        expect(await pixel(info.image, 100, 100), green);
        await p.dispose();
        expect(b.refs, 0);
        PaintingBinding.instance.imageCache.clear();
      });
    });

    testWidgets('z15 missing, only z12 and z9 cached: the z12 tile\'s matching 1/8 sub-square, scaled up',
        (tester) async {
      await tester.runAsync(() async {
        // An 8 × 8 grid of distinct colours on the z12 tile.
        ui.Color cell(int i, int j) => ui.Color.fromARGB(255, i * 32, j * 32, 128);
        final rec = ui.PictureRecorder();
        final cv = ui.Canvas(rec);
        for (var j = 0; j < 8; j++) {
          for (var i = 0; i < 8; i++) {
            cv.drawRect(ui.Rect.fromLTWH(i * 32.0, j * 32.0, 32, 32), ui.Paint()..color = cell(i, j));
          }
        }
        final gridImg = await rec.endRecording().toImage(256, 256);
        final grid = (await gridImg.toByteData(format: ui.ImageByteFormat.png))!.buffer.asUint8List();
        final nine = await solidPng([red, red, red, red]);

        final b = FakeBackend();
        const x = 17000 + 5, y = 11000 + 2; // offset (5, 2) within its z12 ancestor's 8 × 8 grid… 
        const ox = x & 7, oy = y & 7;
        b.tiles[(source: 't.example', z: 12, x: x >> 3, y: y >> 3)] = StoredTile(bytes: grid, staleAtMs: 0);
        b.tiles[(source: 't.example', z: 9, x: x >> 6, y: y >> 6)] = StoredTile(bytes: nine, staleAtMs: 0);
        final p = CachedTileProvider(backend: b, httpClient: MockClient((_) async => throw ClientException('offline')));
        final info = await load(p, const TileCoordinates(x, y, 15), 'https://t.example/{z}/{x}/{y}.png');
        expect(await pixel(info.image, 40, 40), cell(ox, oy), reason: 'z12 (closest), not z9');
        expect(await pixel(info.image, 215, 215), cell(ox, oy), reason: 'one sub-square fills the tile');
        expect(info.debugLabel, contains('fallback'));
        await p.dispose();
        PaintingBinding.instance.imageCache.clear();
      });
    });

    testWidgets('slow download: the cached ancestor is shown meanwhile, then the downloaded tile', (tester) async {
      await tester.runAsync(() async {
        final b = FakeBackend();
        b.tiles[(source: 't.example', z: 4, x: 1, y: 2)] =
            StoredTile(bytes: await solidPng([red, green, blue, white]), staleAtMs: 0);
        final real = await solidPng([blue, blue, blue, blue]);
        final answer = Completer<void>();
        final p = CachedTileProvider(
          backend: b,
          pendingFallbackDelay: const Duration(milliseconds: 20),
          httpClient: MockClient((_) async {
            await answer.future;
            return Response.bytes(real, 200, headers: fresh);
          }),
        );
        final ip = p.getImageWithCancelLoadingSupport(const TileCoordinates(3, 4, 5),
            TileLayer(urlTemplate: 'https://t.example/{z}/{x}/{y}.png'), Completer<void>().future);
        final shown = <ui.Color>[];
        final got = StreamController<void>();
        final listener = ImageStreamListener((info, _) async {
          shown.add(await pixel(info.image, 100, 100));
          got.add(null);
        });
        final stream = ip.resolve(ImageConfiguration.empty)..addListener(listener);
        final events = StreamIterator(got.stream);
        expect(await events.moveNext(), isTrue);
        expect(shown, [green], reason: 'the ancestor\'s quarter while waiting');
        answer.complete();
        expect(await events.moveNext(), isTrue);
        expect(shown, [green, blue], reason: 'then the real tile');
        stream.removeListener(listener);
        await p.dispose();
        PaintingBinding.instance.imageCache.clear();
      });
    });

    testWidgets('fast download: no stand-in', (tester) async {
      await tester.runAsync(() async {
        final b = FakeBackend();
        b.tiles[(source: 't.example', z: 4, x: 1, y: 2)] =
            StoredTile(bytes: await solidPng([red, green, blue, white]), staleAtMs: 0);
        final real = await solidPng([blue, blue, blue, blue]);
        final p = CachedTileProvider(
          backend: b,
          pendingFallbackDelay: const Duration(milliseconds: 200),
          httpClient: MockClient((_) async => Response.bytes(real, 200, headers: fresh)),
        );
        final ip = p.getImageWithCancelLoadingSupport(const TileCoordinates(3, 4, 5),
            TileLayer(urlTemplate: 'https://t.example/{z}/{x}/{y}.png'), Completer<void>().future);
        var images = 0;
        final listener = ImageStreamListener((info, _) => images++);
        final stream = ip.resolve(ImageConfiguration.empty)..addListener(listener);
        await Future<void>.delayed(const Duration(milliseconds: 400));
        expect(images, 1);
        stream.removeListener(listener);
        await p.dispose();
        PaintingBinding.instance.imageCache.clear();
      });
    });

  });

  group('preload (ring 4 → 2 → 1 … around the view, lower zooms only)', () {
    const crs = Epsg3857();
    const cacheControl = {'cache-control': 'max-age=86400'};
    final farFuture = DateTime(2100).millisecondsSinceEpoch;

    /// A camera whose visible tiles are exactly x0..x0+w−1 × y0..y0+h−1 at z.
    MapCamera camAt(int z, int x0, int y0, int w, int h) {
      final c = Offset((x0 + w / 2) * 256, (y0 + h / 2) * 256);
      return MapCamera(
          crs: crs,
          center: crs.offsetToLatLng(c, z.toDouble()),
          zoom: z.toDouble(),
          rotation: 0,
          nonRotatedSize: Size(w * 256.0 - 2, h * 256.0 - 2));
    }

    TileLayer layer(String host) => TileLayer(urlTemplate: 'https://$host/{z}/{x}/{y}.png');

    (int, int, int) zxy(String path) {
      final p = path.split('/').where((e) => e.isNotEmpty).toList();
      return (int.parse(p[0]), int.parse(p[1]), int.parse(p[2].split('.').first));
    }

    CachedTileProvider make(FakeBackend b, Client c,
            {String host = 'g.example', Duration interval = Duration.zero, bool? preload = true}) =>
        CachedTileProvider(
            backend: b,
            httpClient: c,
            preload: preload,
            preloadInterval: interval,
            preloadDebounce: const Duration(milliseconds: 10))
          ..debugUseLayer(layer(host));

    Future<void> idle(CachedTileProvider p, {Duration max = const Duration(seconds: 20)}) async {
      final until = DateTime.now().add(max);
      await Future<void>.delayed(const Duration(milliseconds: 30));
      while (!p.preloadIdle && DateTime.now().isBefore(until)) {
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
    }

    MockClient serve(List<(int, int, int)> log, {Future<void> Function((int, int, int) t)? gate}) =>
        MockClient((req) async {
          final t = zxy(req.url.path);
          log.add(t);
          await gate?.call(t);
          return Response.bytes(png, 200, headers: cacheControl);
        });

    testWidgets('plans the settled view: the z ring nearest the centre first, then z−1 … z0; no higher zoom; '
        'stored as preloaded', (tester) async {
      await tester.runAsync(() async {
        final b = FakeBackend();
        final log = <(int, int, int)>[];
        final p = make(b, serve(log));
        p.viewChanged(camAt(5, 10, 10, 2, 2));
        await idle(p);
        final plan = p.lastPlan!;
        expect(plan.visible, const TileRect(5, 10, 10, 11, 11));
        expect(log, plan.tiles.toList(), reason: 'every wanted tile once, in priority order (concurrency 2 keeps it)');
        // z5 6..15² − 4 visible; z4 1..9²; z3 x −1..5 (7) × y 0..5; z2, z1, z0 whole.
        expect(log.length, 96 + 81 + 42 + 16 + 4 + 1);
        expect(log.every((t) => t.$1 <= 5), isTrue, reason: 'never z+1 / z+2');
        expect(log.take(96).every((t) => t.$1 == 5), isTrue, reason: 'the z ring first');
        expect(log.first.$1 == 5 && (log.first.$2 - 10.5).abs() < 2 && (log.first.$3 - 10.5).abs() < 2, isTrue,
            reason: 'next to the view');
        expect(log.contains((5, 10, 10)), isFalse, reason: 'visible tiles are flutter_map\'s');
        expect(b.preloaded.length, log.length);
        expect(b.puts.length, log.length);
        expect(p.planCount, 1);
        await p.dispose();
      });
    });

    testWidgets('fresh tiles are skipped without a request (stale-at lookup only); stale ones re-fetched',
        (tester) async {
      await tester.runAsync(() async {
        final b = FakeBackend();
        final log = <(int, int, int)>[];
        final p = make(b, serve(log));
        // Everything below z5 cached and fresh, except (2,0,0) stale; z0 missing.
        for (var z = 1; z < 5; z++) {
          final n = 1 << z;
          for (var x = 0; x < n; x++) {
            for (var y = 0; y < n; y++) {
              b.tiles[(source: 'g.example', z: z, x: x, y: y)] = StoredTile(bytes: png, staleAtMs: farFuture);
            }
          }
        }
        b.tiles[(source: 'g.example', z: 2, x: 0, y: 0)] = StoredTile(bytes: png, staleAtMs: 1);
        p.viewChanged(camAt(5, 10, 10, 2, 2));
        await idle(p);
        expect(log.where((t) => t.$1 < 5).toList(), [(2, 0, 0), (0, 0, 0)]);
        expect(b.staleAtLookups, greaterThanOrEqualTo(p.lastPlan!.tiles.length));
        // The same view again: nothing new is looked up or requested.
        final lookups = b.staleAtLookups, requests = p.preloadRequests;
        p.viewChanged(camAt(5, 10, 10, 2, 2));
        await idle(p);
        expect(p.planCount, 2);
        expect(p.preloadRequests, requests);
        expect(b.staleAtLookups, lookups, reason: 'checked this map\'s life');
        await p.dispose();
      });
    });

    testWidgets('a stale tile is revalidated with the visible tiles\' validators; 304 refreshes metadata only',
        (tester) async {
      await tester.runAsync(() async {
        for (final conditional in [true, false]) {
          final b = FakeBackend()..conditional = conditional;
          final sent = <(int, int, int), Map<String, String>>{};
          final p = make(
              b,
              MockClient((req) async {
                final t = zxy(req.url.path);
                sent[t] = Map.of(req.headers);
                if (req.headers['If-None-Match'] == '"v1"') {
                  return Response('', 304, headers: {...cacheControl, 'etag': '"v1"'});
                }
                return Response.bytes(png2, 200, headers: cacheControl);
              }));
          for (var z = 1; z < 5; z++) {
            final n = 1 << z;
            for (var x = 0; x < n; x++) {
              for (var y = 0; y < n; y++) {
                b.tiles[(source: 'g.example', z: z, x: x, y: y)] = StoredTile(bytes: png, staleAtMs: farFuture);
              }
            }
          }
          const stale = (source: 'g.example', z: 2, x: 0, y: 0);
          b.tiles[stale] = StoredTile(bytes: png, staleAtMs: 1, etag: '"v1"', lastModifiedMs: 0);
          p.viewChanged(camAt(5, 10, 10, 2, 2));
          await idle(p);
          final h = sent[(2, 0, 0)]!;
          final z0 = sent[(0, 0, 0)]!;
          expect(z0.containsKey('If-None-Match') || z0.containsKey('If-Modified-Since'), isFalse,
              reason: 'not cached: a plain GET');
          if (conditional) {
            expect(h['If-None-Match'], '"v1"');
            expect(h['If-Modified-Since'], 'Thu, 01 Jan 1970 00:00:00 GMT');
            expect(p.preloadNotModified, 1);
            final put = b.puts.where((e) => e.$1 == stale).single;
            expect(put.$2, isNull, reason: '304: metadata only, no body stored');
            expect(put.$3, greaterThan(DateTime.now().millisecondsSinceEpoch), reason: 'fresh again');
            expect(b.preloaded, contains(stale), reason: 'keeps its (preload) access time');
            expect(b.tiles[stale]!.bytes, png, reason: 'the cached bytes are kept');
            expect(p.preloadBodies, p.preloadRequests - 1, reason: 'the 304 downloaded no body');
          } else {
            expect(h.containsKey('If-None-Match') || h.containsKey('If-Modified-Since'), isFalse,
                reason: 'web: no conditional headers (CORS preflight)');
            expect(p.preloadNotModified, 0);
            expect(b.tiles[stale]!.bytes, png2, reason: 're-fetched');
            expect(p.preloadBodies, p.preloadRequests);
          }
          await p.dispose();
        }
      });
    });

    testWidgets('a new view drops queued tiles that left the wanted set; in-flight ones finish; nothing twice',
        (tester) async {
      await tester.runAsync(() async {
        final b = FakeBackend();
        final log = <(int, int, int)>[];
        var hold = Completer<void>();
        final p = make(b, serve(log, gate: (_) => hold.future));
        p.viewChanged(camAt(10, 100, 100, 2, 2));
        await Future<void>.delayed(const Duration(milliseconds: 80));
        expect(log.length, 2, reason: 'two in flight, held');
        final first = List.of(log);
        // Far away (other z10 area): the old queue goes.
        p.viewChanged(camAt(10, 600, 300, 2, 2));
        await Future<void>.delayed(const Duration(milliseconds: 80));
        expect(p.lastPlan!.visible.x0, 600);
        expect(p.preloadQueue.every((t) => t.$1 < 10 || t.$2 >= 590), isTrue);
        final hold2 = hold;
        hold = Completer<void>()..complete();
        hold2.complete();
        await idle(p);
        final z10 = log.where((t) => t.$1 == 10).toList();
        expect(z10.where((t) => t.$2 < 590).toList(), first, reason: 'only the two that were in flight');
        expect(log.toSet().length, log.length, reason: 'no tile requested twice');
        expect(p.lastPlan!.tiles.every((t) => log.contains(t) || b.tiles.containsKey((source: 'g.example', z: t.$1, x: t.$2, y: t.$3))),
            isTrue);
        await p.dispose();
      });
    });

    testWidgets('throttled: preloadInterval between request starts, at most 2 at once', (tester) async {
      await tester.runAsync(() async {
        final b = FakeBackend();
        final starts = <int>[];
        var inFlight = 0, maxInFlight = 0;
        final sw = Stopwatch()..start();
        final p = make(
            b,
            MockClient((req) async {
              starts.add(sw.elapsedMilliseconds);
              inFlight++;
              maxInFlight = inFlight > maxInFlight ? inFlight : maxInFlight;
              await Future<void>.delayed(const Duration(milliseconds: 120));
              inFlight--;
              return Response.bytes(png, 200, headers: cacheControl);
            }),
            interval: const Duration(milliseconds: 60));
        p.viewChanged(camAt(5, 10, 10, 2, 2));
        await Future<void>.delayed(const Duration(milliseconds: 700));
        await p.dispose();
        expect(starts.length, inInclusiveRange(4, 12));
        for (var i = 1; i < starts.length; i++) {
          expect(starts[i] - starts[i - 1], greaterThanOrEqualTo(55), reason: 'starts $starts');
        }
        expect(maxInFlight, lessThanOrEqualTo(TileCacheTuning.preloadConcurrency));
        expect(TileCacheTuning.preloadInterval, const Duration(milliseconds: 250), reason: '≤ 4 per second');
        expect(TileCacheTuning.preloadConcurrency, 2);
      });
    });

    testWidgets('offline: a failed request pauses preloading (queue kept); a viewed download resumes it',
        (tester) async {
      await tester.runAsync(() async {
        final rec = ui.PictureRecorder();
        ui.Canvas(rec).drawRect(const ui.Rect.fromLTWH(0, 0, 4, 4), ui.Paint());
        final real = (await (await rec.endRecording().toImage(4, 4)).toByteData(format: ui.ImageByteFormat.png))!
            .buffer
            .asUint8List();
        var offline = true;
        final b = FakeBackend();
        final p = make(
            b,
            MockClient((req) async {
              if (offline) throw ClientException('offline');
              return Response.bytes(real, 200, headers: cacheControl);
            }));
        p.viewChanged(camAt(5, 10, 10, 2, 2));
        await Future<void>.delayed(const Duration(milliseconds: 100));
        expect(p.preloadPaused, isTrue);
        expect(p.preloadRequests, lessThanOrEqualTo(2));
        expect(p.preloadQueue, isNotEmpty, reason: 'kept for when the network is back');
        final before = p.preloadRequests;
        await Future<void>.delayed(const Duration(milliseconds: 50));
        expect(p.preloadRequests, before);

        offline = false;
        // A viewed tile downloads: online again.
        final ip = p.getImageWithCancelLoadingSupport(
            const TileCoordinates(10, 10, 5), layer('g.example'), Completer<void>().future);
        final done = Completer<void>();
        ip.resolve(ImageConfiguration.empty).addListener(ImageStreamListener((_, __) => done.complete()));
        await done.future;
        await idle(p);
        expect(p.preloadPaused, isFalse);
        expect(p.lastPlan!.tiles.every((t) => b.tiles.containsKey((source: 'g.example', z: t.$1, x: t.$2, y: t.$3))),
            isTrue, reason: 'the whole wanted set fetched after all');
        await p.dispose();
        PaintingBinding.instance.imageCache.clear();
      });
    });

    testWidgets('viewed tiles first: nothing starts while one loads; a viewed tile on the wire as a preload waits '
        'for it (one request)', (tester) async {
      await tester.runAsync(() async {
        final rec = ui.PictureRecorder();
        ui.Canvas(rec).drawRect(const ui.Rect.fromLTWH(0, 0, 4, 4), ui.Paint());
        final real = (await (await rec.endRecording().toImage(4, 4)).toByteData(format: ui.ImageByteFormat.png))!
            .buffer
            .asUint8List();
        final b = FakeBackend();
        final log = <(int, int, int)>[];
        final visibleGate = Completer<void>();
        final preloadGate = Completer<void>();
        const viewed = (5, 20, 20);
        final p = make(
            b,
            MockClient((req) async {
              final t = zxy(req.url.path);
              log.add(t);
              if (t == viewed && log.where((e) => e == viewed).length == 1 && !preloadGate.isCompleted) {
                await preloadGate.future; // the preload of this tile is held on the wire
              } else if (t == (5, 0, 0)) {
                await visibleGate.future;
              }
              return Response.bytes(real, 200, headers: cacheControl);
            }));
        Future<void> show(int x, int y) {
          final ip = p.getImageWithCancelLoadingSupport(
              TileCoordinates(x, y, 5), layer('g.example'), Completer<void>().future);
          final done = Completer<void>();
          ip.resolve(ImageConfiguration.empty).addListener(ImageStreamListener((_, __) {
            if (!done.isCompleted) done.complete();
          }));
          return done.future;
        }

        // A viewed tile is loading: the settled view waits.
        final v = show(0, 0);
        p.viewChanged(camAt(5, 17, 17, 2, 2)); // ring includes (20, 20)? 15..22: yes
        await Future<void>.delayed(const Duration(milliseconds: 80));
        expect(log, [(5, 0, 0)], reason: 'no preload while a viewed tile loads');
        expect(p.planCount, 0, reason: 'planned when the viewed tiles are done');
        visibleGate.complete();
        await v;
        await Future<void>.delayed(const Duration(milliseconds: 50));
        expect(p.planCount, 1);
        // Hold the preload of `viewed` on the wire (it is in the ring), then view it.
        while (!log.contains(viewed)) {
          await Future<void>.delayed(const Duration(milliseconds: 5));
        }
        final shown = show(viewed.$2, viewed.$3);
        await Future<void>.delayed(const Duration(milliseconds: 50));
        expect(log.where((t) => t == viewed).length, 1, reason: 'the viewed load waits for the preload');
        preloadGate.complete();
        await shown;
        expect(log.where((t) => t == viewed).length, 1, reason: 'then served from the cache: one request in all');
        await p.dispose();
        PaintingBinding.instance.imageCache.clear();
      });
    });

    testWidgets('cap guard: no room → no request; asked again for the next view', (tester) async {
      await tester.runAsync(() async {
        final b = FakeBackend()..room = false;
        final log = <(int, int, int)>[];
        final p = make(b, serve(log));
        p.viewChanged(camAt(5, 10, 10, 2, 2));
        await idle(p);
        expect(log, isEmpty);
        expect(p.preloadRoomBlocked, isTrue);
        expect(b.roomChecks, 1);
        b.room = true;
        p.viewChanged(camAt(5, 12, 10, 2, 2));
        await idle(p);
        expect(b.roomChecks, greaterThan(1));
        expect(log, isNotEmpty);
        expect(b.roomChecks, lessThanOrEqualTo(2 + log.length ~/ TileCacheTuning.preloadGuardEvery + 1),
            reason: 'asked every ${TileCacheTuning.preloadGuardEvery} requests, not per tile');
        await p.dispose();
      });
    });

    testWidgets('map covered (setActive false) or app in the background: nothing; shown again: resumes',
        (tester) async {
      await tester.runAsync(() async {
        final b = FakeBackend();
        final log = <(int, int, int)>[];
        final p = make(b, serve(log));
        p.setActive(false);
        p.viewChanged(camAt(5, 10, 10, 2, 2));
        await Future<void>.delayed(const Duration(milliseconds: 80));
        expect(log, isEmpty);
        p.setActive(true);
        await idle(p);
        expect(log, isNotEmpty);
        await p.dispose();
      });
    });

    testWidgets('dispose cancels: a pending view, queued tiles and requests in flight', (tester) async {
      await tester.runAsync(() async {
        final b = FakeBackend();
        final log = <(int, int, int)>[];
        final p = make(b, serve(log));
        p.viewChanged(camAt(5, 10, 10, 2, 2));
        await p.dispose(); // before the debounce fired
        await Future<void>.delayed(const Duration(milliseconds: 60));
        expect(p.planCount, 0);
        expect(log, isEmpty);

        var aborted = 0;
        final q = make(
            b,
            MockClient.streaming((req, _) async {
              log.add(zxy(req.url.path));
              await (req as Abortable).abortTrigger;
              aborted++;
              throw RequestAbortedException(req.url);
            }),
            interval: const Duration(milliseconds: 100));
        q.viewChanged(camAt(5, 10, 10, 2, 2));
        await Future<void>.delayed(const Duration(milliseconds: 150));
        expect(log.length, inInclusiveRange(1, 2));
        await q.dispose();
        await Future<void>.delayed(const Duration(milliseconds: 300));
        expect(aborted, log.length, reason: 'in-flight requests aborted');
        expect(log.length, inInclusiveRange(1, 2), reason: 'nothing started after dispose');
        expect(q.preloadPaused, isFalse, reason: 'an abort is not "offline"');
      });
    });

    testWidgets('per source: OSM, OpenTopoMap (subdomains) and Geoportal preload; other hosts do not',
        (tester) async {
      await tester.runAsync(() async {
        expect(TileCacheTuning.preloadOsmAndTopo, isTrue);
        expect(TileCacheTuning.preloadHosts, {'mapy.geoportal.gov.pl', 'tile.openstreetmap.org', 'tile.opentopomap.org'});
        for (final host in ['mapy.geoportal.gov.pl', 'tile.openstreetmap.org', 'b.tile.opentopomap.org', 'tiles.example.org']) {
          final log = <(int, int, int)>[];
          final p = make(FakeBackend(), serve(log), host: host, preload: null);
          p.viewChanged(camAt(3, 2, 2, 1, 1));
          await idle(p);
          expect(log.isNotEmpty, host != 'tiles.example.org', reason: host);
          await p.dispose();
        }
      });
    });

    testWidgets('debounce: a stream of camera moves plans once, after the camera stops', (tester) async {
      await tester.runAsync(() async {
        final log = <(int, int, int)>[];
        final p = CachedTileProvider(
            backend: FakeBackend(),
            httpClient: serve(log),
            preload: true,
            preloadInterval: Duration.zero,
            preloadDebounce: const Duration(milliseconds: 60))
          ..debugUseLayer(layer('g.example'));
        for (var i = 0; i < 10; i++) {
          p.viewChanged(camAt(8, 100 + i, 100, 2, 2));
          await Future<void>.delayed(const Duration(milliseconds: 15));
        }
        expect(p.planCount, 0, reason: 'still moving');
        await Future<void>.delayed(const Duration(milliseconds: 120));
        expect(p.planCount, 1);
        expect(p.lastPlan!.visible.x0, 109, reason: 'the last camera');
        await p.dispose();
      });
    });

    testWidgets('simulated phone session: first view + 5 pans (requests vs the estimate)', (tester) async {
      await tester.runAsync(() async {
        final b = FakeBackend();
        final log = <(int, int, int)>[];
        final p = make(b, serve(log));
        final counts = <int>[];
        // A 3 × 5-tile phone view at z14, then 5 pans of one tile and 5 of half a screen (1.5 tiles ≈ 2).
        p.viewChanged(camAt(14, 8000, 5000, 3, 5));
        await idle(p);
        counts.add(log.length);
        for (var i = 1; i <= 5; i++) {
          final before = log.length;
          p.viewChanged(camAt(14, 8000 + i, 5000, 3, 5));
          await idle(p);
          counts.add(log.length - before);
        }
        for (var i = 1; i <= 5; i++) {
          final before = log.length;
          p.viewChanged(camAt(14, 8005 + 2 * i, 5000, 3, 5));
          await idle(p);
          counts.add(log.length - before);
        }
        // ignore: avoid_print
        print('preload session: first view ${counts.first}, 1-tile pans ${counts.sublist(1, 6)}, '
            '2-tile pans ${counts.sublist(6)}; total ${log.length}');
        expect(counts.first, 143 - 15 + 450, reason: 'ring 128 + 450 below');
        expect(log.toSet().length, log.length, reason: 'never a tile twice');
        expect(log.every((t) => t.$1 <= 14), isTrue);
        for (final c in counts.sublist(1, 6)) {
          expect(c, inInclusiveRange(13, 60));
        }
        for (final c in counts.sublist(6)) {
          expect(c, inInclusiveRange(26, 80));
        }
        await p.dispose();
      });
    });
  });
}
