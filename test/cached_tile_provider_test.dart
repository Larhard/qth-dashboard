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
  int refs = 0;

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
  Future<int?> staleAt(TileKey key) async => tiles[key]?.staleAtMs;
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
  void put(TileKey key, {required int staleAtMs, int? lastModifiedMs, String? etag, Uint8List? bytes}) {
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

    testWidgets('ancestor fetch: tiles shown from the cache count; fresh ancestors not re-fetched, stale ones are',
        (tester) async {
      await tester.runAsync(() async {
        final tile = await solidPng([red, red, red, red]);
        final requested = <String>[];
        final b = FakeBackend();
        final future = DateTime.now().add(const Duration(days: 3)).millisecondsSinceEpoch;
        b.tiles[(source: 'g.example', z: 3, x: 1, y: 1)] = StoredTile(bytes: tile, staleAtMs: future); // viewed, fresh
        b.tiles[(source: 'g.example', z: 2, x: 0, y: 0)] = StoredTile(bytes: tile, staleAtMs: future); // fresh
        b.tiles[(source: 'g.example', z: 1, x: 0, y: 0)] = StoredTile(bytes: tile, staleAtMs: 1); // stale
        final p = CachedTileProvider(
          backend: b,
          ancestorFetch: true,
          ancestorInterval: Duration.zero,
          httpClient: MockClient((req) async {
            requested.add(req.url.path);
            return Response.bytes(tile, 200, headers: {'cache-control': 'max-age=86400'});
          }),
        );
        await load(p, const TileCoordinates(1, 1, 3), 'https://g.example/{z}/{x}/{y}.png');
        await Future<void>.delayed(const Duration(milliseconds: 50));
        expect(requested.toSet(), {'/1/0/0.png', '/0/0/0.png'}, reason: 'z1 stale, z0 missing; z3 / z2 fresh');
        await p.dispose();
        PaintingBinding.instance.imageCache.clear();
      });
    });

    testWidgets('ancestor fetch: throttled to the interval between requests', (tester) async {
      await tester.runAsync(() async {
        final tile = await solidPng([red, red, red, red]);
        final b = FakeBackend();
        final p = CachedTileProvider(
          backend: b,
          ancestorFetch: true,
          ancestorInterval: const Duration(milliseconds: 150),
          httpClient: MockClient((req) async => Response.bytes(tile, 200, headers: fresh)),
        );
        await load(p, const TileCoordinates(8, 8, 6), 'https://th.example/{z}/{x}/{y}.png');
        await Future<void>.delayed(const Duration(milliseconds: 80));
        expect(p.ancestorRequests, lessThanOrEqualTo(1));
        await Future<void>.delayed(const Duration(milliseconds: 400));
        expect(p.ancestorRequests, inInclusiveRange(2, 4));
        await p.dispose(); // cancels the wait; nothing pending afterwards
        await Future<void>.delayed(const Duration(milliseconds: 400));
        final after = p.ancestorRequests;
        expect(after, lessThan(6));
        PaintingBinding.instance.imageCache.clear();
      });
    });

    testWidgets('ancestor fetch: offline pauses it (queue dropped) until a tile downloads again', (tester) async {
      await tester.runAsync(() async {
        final tile = await solidPng([red, red, red, red]);
        var offline = true;
        final b = FakeBackend();
        final future = DateTime.now().add(const Duration(days: 3)).millisecondsSinceEpoch;
        b.tiles[(source: 'off.example', z: 6, x: 8, y: 8)] = StoredTile(bytes: tile, staleAtMs: future);
        final p = CachedTileProvider(
          backend: b,
          ancestorFetch: true,
          ancestorInterval: Duration.zero,
          httpClient: MockClient((req) async {
            if (offline) throw ClientException('offline');
            return Response.bytes(tile, 200, headers: fresh);
          }),
        );
        await load(p, const TileCoordinates(8, 8, 6), 'https://off.example/{z}/{x}/{y}.png'); // from the cache
        await Future<void>.delayed(const Duration(milliseconds: 50));
        expect(p.ancestorFetchPaused, isTrue);
        expect(p.ancestorRequests, lessThanOrEqualTo(2), reason: 'concurrency 2, then the queue is dropped');
        final before = p.ancestorRequests;
        b.tiles[(source: 'off.example', z: 6, x: 9, y: 8)] = StoredTile(bytes: tile, staleAtMs: future);
        await load(p, const TileCoordinates(9, 8, 6), 'https://off.example/{z}/{x}/{y}.png');
        await Future<void>.delayed(const Duration(milliseconds: 50));
        expect(p.ancestorRequests, before, reason: 'paused: nothing queued');

        offline = false;
        await load(p, const TileCoordinates(10, 8, 6), 'https://off.example/{z}/{x}/{y}.png'); // downloaded
        await Future<void>.delayed(const Duration(milliseconds: 50));
        expect(p.ancestorFetchPaused, isFalse);
        expect(b.tiles.keys.where((k) => k.z < 6).length, 6, reason: 'every ancestor z5..z0 now cached');
        await p.dispose();
        PaintingBinding.instance.imageCache.clear();
      });
    });

    testWidgets('provider: ancestor fetch only where allowed; deduplicated; low priority', (tester) async {
      await tester.runAsync(() async {
        final tile = await solidPng([red, red, red, red]);
        final requested = <String>[];
        Client client() => MockClient((req) async {
              requested.add(req.url.path);
              return Response.bytes(tile, 200, headers: fresh);
            });

        final b = FakeBackend();
        final p = CachedTileProvider(
            backend: b, httpClient: client(), ancestorFetch: true, ancestorInterval: Duration.zero);
        await load(p, const TileCoordinates(8, 8, 6), 'https://g.example/{z}/{x}/{y}.png');
        await Future<void>.delayed(const Duration(milliseconds: 50));
        expect(p.ancestorRequests, 6, reason: 'z5..z0: every level');
        expect(requested.first, '/6/8/8.png', reason: 'the viewed tile first');
        expect(requested.toSet(),
            {'/6/8/8.png', '/5/4/4.png', '/4/2/2.png', '/3/1/1.png', '/2/0/0.png', '/1/0/0.png', '/0/0/0.png'});
        expect(b.tiles.length, 7);
        // A neighbour shares all its ancestors: no new ancestor request.
        await load(p, const TileCoordinates(9, 8, 6), 'https://g.example/{z}/{x}/{y}.png');
        await Future<void>.delayed(const Duration(milliseconds: 50));
        expect(p.ancestorRequests, 6);
        await p.dispose();

        // Default rules (user decision 2026-12-23): every source fetches its
        // ancestors — OSM, OpenTopoMap and Geoportal.
        expect(TileCacheTuning.ancestorFetchOsmAndTopo, isTrue);
        expect(TileCacheTuning.ancestorFetchHosts,
            {'mapy.geoportal.gov.pl', 'tile.openstreetmap.org', 'tile.opentopomap.org'});
        for (final host in ['mapy.geoportal.gov.pl', 'tile.openstreetmap.org', 'tile.opentopomap.org']) {
          final q = CachedTileProvider(backend: FakeBackend(), httpClient: client(), ancestorInterval: Duration.zero);
          await load(q, const TileCoordinates(8, 8, 6), 'https://$host/{z}/{x}/{y}.png');
          await Future<void>.delayed(const Duration(milliseconds: 50));
          expect(q.ancestorRequests, 6, reason: host);
          await q.dispose();
        }
        // A host not in the list (and no override): view-only.
        final other = CachedTileProvider(backend: FakeBackend(), httpClient: client());
        await load(other, const TileCoordinates(8, 8, 6), 'https://tiles.example.org/{z}/{x}/{y}.png');
        await Future<void>.delayed(const Duration(milliseconds: 50));
        expect(other.ancestorRequests, 0);
        await other.dispose();
        PaintingBinding.instance.imageCache.clear();
      });
    });
  });
}
