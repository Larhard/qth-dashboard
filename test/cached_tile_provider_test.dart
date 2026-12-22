import 'dart:async';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/painting.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart';
import 'package:http/testing.dart';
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

    testWidgets('provider: ancestor fetch only where allowed; deduplicated; low priority', (tester) async {
      await tester.runAsync(() async {
        final tile = await solidPng([red, red, red, red]);
        final requested = <String>[];
        Client client() => MockClient((req) async {
              requested.add(req.url.path);
              return Response.bytes(tile, 200, headers: fresh);
            });

        final b = FakeBackend();
        final p = CachedTileProvider(backend: b, httpClient: client(), ancestorFetch: true);
        await load(p, const TileCoordinates(8, 8, 6), 'https://g.example/{z}/{x}/{y}.png');
        await Future<void>.delayed(const Duration(milliseconds: 50));
        expect(p.ancestorRequests, 4, reason: 'z5..z2');
        expect(requested.first, '/6/8/8.png', reason: 'the viewed tile first');
        expect(requested.toSet(), {'/6/8/8.png', '/5/4/4.png', '/4/2/2.png', '/3/1/1.png', '/2/0/0.png'});
        expect(b.tiles.length, 5);
        // A neighbour shares all its ancestors: no new ancestor request.
        await load(p, const TileCoordinates(9, 8, 6), 'https://g.example/{z}/{x}/{y}.png');
        await Future<void>.delayed(const Duration(milliseconds: 50));
        expect(p.ancestorRequests, 4);
        await p.dispose();

        // OSM-like host (default rules): view-only, no ancestor requests.
        final osm = CachedTileProvider(backend: FakeBackend(), httpClient: client());
        await load(osm, const TileCoordinates(8, 8, 6), 'https://tile.openstreetmap.org/{z}/{x}/{y}.png');
        await Future<void>.delayed(const Duration(milliseconds: 50));
        expect(osm.ancestorRequests, 0);
        await osm.dispose();
        PaintingBinding.instance.imageCache.clear();
      });
    });
  });
}
