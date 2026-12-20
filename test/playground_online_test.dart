import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:qth_dashboard/config/tuning.dart';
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

  PlaygroundOnline service(Future<http.Response> Function(http.Request) handler) => PlaygroundOnline(
        client: () => MockClient((r) {
          calls.add(r);
          return handler(r);
        }),
        cache: cache,
        now: () => now,
        endpoints: const ['https://a.example/api/interpreter', 'https://b.example/api/interpreter'],
      );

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
