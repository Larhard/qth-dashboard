import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_storage/get_storage.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:qth_dashboard/config/tuning.dart';
import 'package:qth_dashboard/refdata/playgrounds.dart' show wrappedBox;
import 'package:qth_dashboard/services/playground_online.dart';

/// Two playgrounds near Kraków's main square (50.0617, 19.9373) and one ~8 km away.
String _answer() => jsonEncode({
      'version': 0.6,
      'elements': [
        {'type': 'node', 'id': 1, 'lat': 50.0640, 'lon': 19.9400, 'tags': {'leisure': 'playground'}},
        {
          'type': 'way',
          'id': 2,
          'center': {'lat': 50.0620, 'lon': 19.9380},
          'tags': {'leisure': 'playground', 'access': 'private', 'name': 'Podwórko'}
        },
        {'type': 'node', 'id': 3, 'lat': 50.1300, 'lon': 19.9373, 'tags': {'leisure': 'playground'}},
      ],
    });

const _lat = 50.0617, _lon = 19.9373;

void main() {
  late List<http.Request> calls;
  late MemoryPlaygroundCache cache;
  late DateTime now;

  PlaygroundOnline service(Future<http.Response> Function(http.Request) handler, {Duration? timeout}) =>
      PlaygroundOnline(
        client: () => MockClient((r) {
          calls.add(r);
          return handler(r);
        }),
        cache: cache,
        now: () => now,
        endpoints: const ['https://a.example/api/interpreter', 'https://b.example/api/interpreter'],
        clientTimeout: timeout,
      );

  /// The (south, west, north, east) boxes of a sent query.
  List<List<double>> boxes(http.Request r) => [
        for (final m in RegExp(r'\(([-\d.]+),([-\d.]+),([-\d.]+),([-\d.]+)\)')
            .allMatches(Uri.splitQueryString(r.body)['data']!))
          [for (var g = 1; g <= 4; g++) double.parse(m[g]!)],
      ];

  setUp(() {
    calls = [];
    cache = MemoryPlaygroundCache();
    now = DateTime.utc(2026, 12, 20, 12);
  });

  test('one POST with a small bbox query; results nearest first within the radius', () async {
    final s = service((_) async => http.Response.bytes(utf8.encode(_answer()), 200));
    final items = await s.fetchAround(_lat, _lon, 2);
    expect(items.map((p) => p.ref), ['w2', 'n1']); // n3 is outside 2 km
    expect(items.first.isRestricted, isTrue);
    expect(items.first.name, 'Podwórko');
    expect(calls, hasLength(1));
    final r = calls.single;
    expect(r.method, 'POST');
    expect(r.url.host, 'a.example');
    expect(r.headers['User-Agent'], PlaygroundTuning.userAgent);
    final q = Uri.splitQueryString(r.body)['data']!;
    expect(q, startsWith('[out:json][timeout:${PlaygroundTuning.onlineServerTimeoutS}];nwr[leisure=playground]('));
    expect(q, endsWith('out center tags qt;'));
  });

  test('radius is capped', () async {
    final s = service((_) async => http.Response.bytes(utf8.encode(_answer()), 200));
    final l = await s.lookupAround(_lat, _lon, radiusKm: 50);
    expect(l.radiusKm, PlaygroundTuning.onlineMaxRadiusKm);
    final q = Uri.splitQueryString(calls.single.body)['data']!;
    final box = RegExp(r'\(([-\d.]+),([-\d.]+),([-\d.]+),([-\d.]+)\)').firstMatch(q)!;
    final south = double.parse(box[1]!), north = double.parse(box[3]!);
    expect((north - south) * 110.574 / 2, closeTo(PlaygroundTuning.onlineMaxRadiusKm, 0.01));
  });

  test('busy first endpoint → the second is asked once; no further retries', () async {
    final s = service((r) async => r.url.host == 'a.example'
        ? http.Response('# 502 Gateway Timeout\nat capacity', 502)
        : http.Response.bytes(utf8.encode(_answer()), 200));
    expect(await s.fetchAround(_lat, _lon, 2), hasLength(2));
    expect(calls.map((c) => c.url.host), ['a.example', 'b.example']);
  });

  test('both endpoints failing → friendly "busy" exception', () async {
    final s = service((_) async => http.Response('<html>runtime error: open64</html>', 200));
    await expectLater(
        s.fetchAround(_lat, _lon, 2),
        throwsA(isA<PlaygroundLookupException>()
            .having((e) => e.kind, 'kind', PlaygroundLookupFailure.busy)
            .having((e) => e.message, 'message', contains('try again'))));
    expect(calls, hasLength(2));
  });

  test('no connection → "offline"', () async {
    final s = service((_) async => throw http.ClientException('Failed host lookup'));
    await expectLater(s.fetchAround(_lat, _lon, 2),
        throwsA(isA<PlaygroundLookupException>().having((e) => e.kind, 'kind', PlaygroundLookupFailure.offline)));
  });

  test('unreadable answer → "badAnswer"', () async {
    final s = service((_) async => http.Response('{"nope": 1}', 200));
    await expectLater(s.fetchAround(_lat, _lon, 2),
        throwsA(isA<PlaygroundLookupException>().having((e) => e.kind, 'kind', PlaygroundLookupFailure.badAnswer)));
  });

  group('failures (T2-7)', () {
    test('a client timeout → "busy", the second endpoint is tried once', () async {
      final s = service((_) => Completer<http.Response>().future, timeout: const Duration(milliseconds: 20));
      await expectLater(s.fetchAround(_lat, _lon, 2),
          throwsA(isA<PlaygroundLookupException>().having((e) => e.kind, 'kind', PlaygroundLookupFailure.busy)));
      expect(calls, hasLength(2));
    });

    test('HTTP 400 → "badAnswer"; 429 → "busy"', () async {
      await expectLater(service((_) async => http.Response('bad query', 400)).fetchAround(_lat, _lon, 2),
          throwsA(isA<PlaygroundLookupException>().having((e) => e.kind, 'kind', PlaygroundLookupFailure.badAnswer)));
      await expectLater(service((_) async => http.Response('slow down', 429)).fetchAround(_lat, _lon, 2),
          throwsA(isA<PlaygroundLookupException>().having((e) => e.kind, 'kind', PlaygroundLookupFailure.busy)));
    });
  });

  group('antimeridian (T2-6 / C2-7)', () {
    test('a box crossing ±180 is sent as two boxes, every longitude within ±180', () async {
      final s = service((_) async => http.Response.bytes(utf8.encode('{"elements":[]}'), 200));
      await s.lookupAround(-16.5, 179.99, radiusKm: 5); // Fiji
      final b = boxes(calls.single);
      expect(b, hasLength(2));
      for (final box in b) {
        expect(box[1], inInclusiveRange(-180, 180));
        expect(box[3], inInclusiveRange(-180, 180));
        expect(box[1], lessThanOrEqualTo(box[3]), reason: 'Overpass wants west ≤ east');
      }
      expect(b[0][3], 180);
      expect(b[1][1], -180);
      expect(b[1][3], closeTo(179.99 + 5 / (111.32 * 0.9588) - 360, 0.01));
    });

    test('a normal box stays one box; the poles clamp the latitude', () async {
      final s = service((_) async => http.Response.bytes(utf8.encode('{"elements":[]}'), 200));
      await s.lookupAround(_lat, _lon, radiusKm: 2);
      expect(boxes(calls.single), hasLength(1));
      await s.lookupAround(89.99, 0, radiusKm: 5, refresh: true);
      final polar = boxes(calls.last);
      expect(polar.single[2], 90);
      expect([polar.single[1], polar.single[3]], [-180, 180], reason: 'near the pole the box spans every longitude');
    });

    test('wrappedBox', () {
      expect(wrappedBox(0, 179, 1, 2), (south: -1.0, west: 177.0, north: 1.0, east: -179.0));
      expect(wrappedBox(0, -179, 1, 2), (south: -1.0, west: 179.0, north: 1.0, east: -177.0));
      expect(wrappedBox(0, 10, 1, 2), (south: -1.0, west: 8.0, north: 1.0, east: 12.0));
      expect(wrappedBox(0, 10, 1, 200), (south: -1.0, west: -180.0, north: 1.0, east: 180.0));
    });
  });

  group('storage (P2-9)', () {
    test('opened on first use, once (not at app start); an injected cache needs no container', () async {
      TestWidgetsFlutterBinding.ensureInitialized();
      final tmp = Directory.systemTemp.createTempSync('qth_pg_lazy');
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(const MethodChannel('plugins.flutter.io/path_provider'), (_) async => tmp.path);
      await GetStorage.init();
      await GetStorage().write(PlaygroundOnline.cacheKey, [
        {'lat': _lat, 'lon': _lon, 'r': 3, 'at': DateTime.now().millisecondsSinceEpoch, 'rows': []}
      ]);
      final first = PlaygroundOnline.initStorage();
      expect(identical(PlaygroundOnline.initStorage(), first), isTrue, reason: 'one open per process');
      final online = PlaygroundOnline();
      await online.ready();
      expect(online.cachedAround(_lat, _lon, radiusKm: 2), isNotNull, reason: 'the migrated entry, read after ready()');
      expect(GetStorage().read(PlaygroundOnline.cacheKey), isNull);
      await service((_) async => http.Response('', 500)).ready(); // memory cache: immediate
    });

    test('entries of the shared app box move into the own container once', () async {
      TestWidgetsFlutterBinding.ensureInitialized();
      final tmp = Directory.systemTemp.createTempSync('qth_pg_online');
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(const MethodChannel('plugins.flutter.io/path_provider'), (_) async => tmp.path);
      await GetStorage.init();
      await GetStorage.init(PlaygroundOnline.storageContainer);
      final shared = GetStorage(), own = GetStorage(PlaygroundOnline.storageContainer);
      await shared.write(PlaygroundOnline.cacheKey, [
        {'lat': 1, 'lon': 2, 'r': 3, 'at': 0, 'rows': []}
      ]);
      await PlaygroundOnline.migrateLegacyCache(shared, own);
      expect(shared.read(PlaygroundOnline.cacheKey), isNull, reason: 'the shared box no longer holds it');
      expect(own.read<List>(PlaygroundOnline.cacheKey), hasLength(1));
      // Nothing to move the second time; an existing own cache is never overwritten.
      await shared.write(PlaygroundOnline.cacheKey, const []);
      await PlaygroundOnline.migrateLegacyCache(shared, own);
      expect(own.read<List>(PlaygroundOnline.cacheKey), hasLength(1));
      expect(shared.read(PlaygroundOnline.cacheKey), isNull);
    });
  });

  group('cache', () {
    test('a nearby repeat is served from the cache with its timestamp; refresh asks again', () async {
      final s = service((_) async => http.Response.bytes(utf8.encode(_answer()), 200));
      final first = await s.lookupAround(_lat, _lon, radiusKm: 3);
      expect(first.fromCache, isFalse);
      expect(cache.entries, hasLength(1));

      now = now.add(const Duration(days: 2));
      final again = await s.lookupAround(_lat + 0.001, _lon, radiusKm: 2); // ~110 m away, smaller radius
      expect(again.fromCache, isTrue);
      expect(again.fetchedAt, DateTime.utc(2026, 12, 20, 12));
      expect(again.items.map((p) => p.ref), ['w2', 'n1']);
      expect(calls, hasLength(1));
      expect(s.cachedAround(_lat, _lon, radiusKm: 3), isNotNull); // no network

      await s.lookupAround(_lat, _lon, radiusKm: 3, refresh: true);
      expect(calls, hasLength(2));
      expect(cache.entries, hasLength(1)); // replaced, not duplicated
    });

    test('far away or larger radius → not reused', () async {
      final s = service((_) async => http.Response.bytes(utf8.encode(_answer()), 200));
      await s.fetchAround(_lat, _lon, 2);
      expect(s.cachedAround(_lat + 0.05, _lon, radiusKm: 2), isNull); // 5.5 km away
      expect(s.cachedAround(_lat, _lon, radiusKm: 3), isNull); // wider than what was fetched
    });

    test('older than the fresh age → asked again; expired answers still served offline', () async {
      var busy = false;
      final s = service((_) async => busy
          ? http.Response('# 504 at capacity', 504)
          : http.Response.bytes(utf8.encode(_answer()), 200));
      await s.fetchAround(_lat, _lon, 2);
      now = now.add(PlaygroundTuning.onlineCacheFreshAge + const Duration(days: 1));
      final l = await s.lookupAround(_lat, _lon, radiusKm: 2);
      expect(l.fromCache, isFalse); // refreshed over the network
      expect(calls, hasLength(2));

      busy = true;
      now = now.add(PlaygroundTuning.onlineCacheExpiredAge + const Duration(days: 1));
      final stale = await s.lookupAround(_lat, _lon, radiusKm: 2);
      expect(stale.fromCache, isTrue);
      expect(stale.expired, isTrue);
      expect(stale.failure?.kind, PlaygroundLookupFailure.busy);
      expect(stale.items, hasLength(2));
      expect(s.cachedAround(_lat, _lon, radiusKm: 2)!.expired, isTrue); // offline, no network
    });

    test('keeps at most the configured number of lookups, newest first', () async {
      final s = service((_) async => http.Response.bytes(utf8.encode(_answer()), 200));
      for (var i = 0; i < PlaygroundTuning.onlineCacheMaxEntries + 3; i++) {
        await s.fetchAround(_lat + i * 0.1, _lon, 1);
      }
      expect(cache.entries, hasLength(PlaygroundTuning.onlineCacheMaxEntries));
      expect((cache.entries!.first as Map)['lat'], closeTo(_lat + (PlaygroundTuning.onlineCacheMaxEntries + 2) * 0.1, 1e-9));
      await s.clearCache();
      expect(cache.entries, isEmpty);
    });

    test('corrupt cache entries are ignored', () async {
      cache.entries = ['junk', {'lat': 1}];
      final s = service((_) async => http.Response.bytes(utf8.encode(_answer()), 200));
      expect(s.cachedAround(_lat, _lon), isNull);
      expect(await s.fetchAround(_lat, _lon, 2), hasLength(2));
    });
  });
}
