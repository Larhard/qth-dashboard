import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/foundation.dart' show kIsWeb, visibleForTesting;
import 'package:get_storage/get_storage.dart';
import 'package:http/http.dart' as http;

import '../config/tuning.dart';
import '../models/ham_ref.dart';
import '../refdata/playgrounds.dart';
import '../utils/geo_utils.dart';

/// Why an online playground lookup failed (for a friendly message).
enum PlaygroundLookupFailure {
  /// No connection / DNS / TLS failure.
  offline,

  /// The service is overloaded, rate-limited or timed out — try later.
  busy,

  /// The service answered something we could not read.
  badAnswer,
}

class PlaygroundLookupException implements Exception {
  final PlaygroundLookupFailure kind;
  final String detail;
  const PlaygroundLookupException(this.kind, [this.detail = '']);

  /// Text for a snackbar.
  String get message => switch (kind) {
        PlaygroundLookupFailure.offline => 'No internet connection — playgrounds could not be looked up.',
        PlaygroundLookupFailure.busy =>
          'The OpenStreetMap lookup service is busy right now. Please try again in a few minutes.',
        PlaygroundLookupFailure.badAnswer => 'The lookup service gave an unexpected answer. Please try again later.',
      };

  @override
  String toString() => 'PlaygroundLookupException($kind${detail.isEmpty ? '' : ': $detail'})';
}

/// Result of a lookup: playgrounds within the radius, nearest first.
class PlaygroundLookup {
  final double lat, lon, radiusKm;

  /// When the data was fetched from the service (show its age).
  final DateTime fetchedAt;
  final List<Playground> items;

  /// True when served from the on-device cache (no network used).
  final bool fromCache;

  /// Older than [PlaygroundTuning.onlineCacheExpiredAge] (display hint).
  final bool expired;

  /// Set when a fresh lookup failed and this older cached answer is offered
  /// instead (say so next to it).
  final PlaygroundLookupException? failure;

  const PlaygroundLookup(this.lat, this.lon, this.radiusKm, this.fetchedAt, this.items,
      {this.fromCache = false, this.expired = false, this.failure});
}

/// Where cached lookups are kept (GetStorage on the device; in memory in tests).
abstract interface class PlaygroundCacheStore {
  List<Object?>? read();
  Future<void> write(List<Object?> entries);
}

/// The lookup cache in its OWN GetStorage container ([PlaygroundOnline.storageContainer]):
/// GetStorage rewrites a container's whole file on every write, and these
/// entries (up to 20 lookups of a few hundred rows) must not make every
/// favourite / waypoint / setting write in the shared app box slower (P2-9).
class _GetStorageCache implements PlaygroundCacheStore {
  final _box = GetStorage(PlaygroundOnline.storageContainer);
  @override
  List<Object?>? read() => _box.read<List>(PlaygroundOnline.cacheKey);
  @override
  Future<void> write(List<Object?> entries) => _box.write(PlaygroundOnline.cacheKey, entries);
}

/// In-memory [PlaygroundCacheStore] (tests, or when no storage is wanted).
class MemoryPlaygroundCache implements PlaygroundCacheStore {
  List<Object?>? entries;
  @override
  List<Object?>? read() => entries;
  @override
  Future<void> write(List<Object?> e) async => entries = List.of(e);
}

/// "Find playgrounds around me online": ONE explicit Overpass query for a small
/// box around a point, for places the bundled table / installed packs don't
/// cover. Never called automatically (CONSTITUTION: network only on an
/// explicit user action).
///
/// Politeness: small box (radius capped at [PlaygroundTuning.onlineMaxRadiusKm]),
/// a unique User-Agent (native), no retry loop — the second endpoint is asked
/// only if the first fails, then a friendly [PlaygroundLookupException].
/// Results are cached on the device with a timestamp and reused for a nearby
/// position (see [PlaygroundTuning]) unless [lookupAround]'s `refresh` is set.
/// Web-safe: package:http (browser fetch on web); both endpoints send CORS `*`.
class PlaygroundOnline {
  PlaygroundOnline({
    http.Client Function()? client,
    PlaygroundCacheStore? cache,
    DateTime Function()? now,
    List<String>? endpoints,
    Duration? clientTimeout,
  })  : _client = client ?? http.Client.new,
        _cacheOverride = cache,
        _now = now ?? DateTime.now,
        _endpoints = endpoints ?? PlaygroundTuning.overpassEndpoints,
        _timeout = clientTimeout ?? const Duration(seconds: PlaygroundTuning.onlineClientTimeoutS);

  static final instance = PlaygroundOnline();

  /// GetStorage container of the lookup cache, and its key.
  static const storageContainer = 'playground_online';
  static const cacheKey = 'playground_online_cache';

  /// Opens the cache container (after `GetStorage.init()`) and moves entries
  /// an older version kept in the shared app box into it — once; the shared
  /// key is then removed. Runs once per process, on first use ([ready]), not
  /// at start-up: most launches never look at saved lookups.
  static Future<void> initStorage() => _storageInit ??= () async {
        await GetStorage.init(storageContainer);
        await migrateLegacyCache(GetStorage(), GetStorage(storageContainer));
      }();
  static Future<void>? _storageInit;

  /// Completes once the cache can be read: the device container is opened
  /// ([initStorage], once); immediate with an injected cache. Await before
  /// [cachedAround] (sync); [lookupAround] / [clearCache] await it themselves.
  Future<void> ready() => _cacheOverride != null ? Future.value() : initStorage();

  /// The one-time move of [initStorage] (test seam).
  @visibleForTesting
  static Future<void> migrateLegacyCache(GetStorage shared, GetStorage own) async {
    final old = shared.read<List>(cacheKey);
    if (old == null) return;
    if (own.read<List>(cacheKey) == null) await own.write(cacheKey, old);
    await shared.remove(cacheKey);
  }

  final http.Client Function() _client;
  final PlaygroundCacheStore? _cacheOverride;
  PlaygroundCacheStore? _defaultCache;
  final DateTime Function() _now;
  final List<String> _endpoints;
  final Duration _timeout;

  PlaygroundCacheStore get _cache => _cacheOverride ?? (_defaultCache ??= _GetStorageCache());

  /// Playgrounds within [radiusKm] of the point, nearest first.
  Future<List<Playground>> fetchAround(double lat, double lon,
          [double radiusKm = PlaygroundTuning.onlineDefaultRadiusKm]) async =>
      (await lookupAround(lat, lon, radiusKm: radiusKm)).items;

  /// [fetchAround] with metadata (time, cache). A cached answer younger than
  /// [PlaygroundTuning.onlineCacheFreshAge] is reused unless [refresh]. When
  /// the service can't be reached, an older cached answer for the place is
  /// returned with [PlaygroundLookup.failure] set; with none, the
  /// [PlaygroundLookupException] is thrown.
  Future<PlaygroundLookup> lookupAround(double lat, double lon,
      {double radiusKm = PlaygroundTuning.onlineDefaultRadiusKm, bool refresh = false}) async {
    await ready();
    final r = radiusKm.clamp(0.1, PlaygroundTuning.onlineMaxRadiusKm).toDouble();
    final cached = cachedAround(lat, lon, radiusKm: r);
    if (!refresh && cached != null && _now().difference(cached.fetchedAt) <= PlaygroundTuning.onlineCacheFreshAge) {
      return cached;
    }
    final List<Playground> items;
    try {
      items = await _query(lat, lon, r);
    } on PlaygroundLookupException catch (e) {
      if (cached == null) rethrow;
      return PlaygroundLookup(cached.lat, cached.lon, cached.radiusKm, cached.fetchedAt, cached.items,
          fromCache: true, expired: cached.expired, failure: e);
    }
    final at = _now();
    await _store(lat, lon, r, at, items);
    return PlaygroundLookup(lat, lon, r, at, _within(items, lat, lon, r));
  }

  /// The newest cached lookup covering the point and radius (any age — see
  /// [PlaygroundLookup.expired]), or null. No network: usable offline. Await
  /// [ready] first (the device container opens on first use).
  PlaygroundLookup? cachedAround(double lat, double lon,
      {double radiusKm = PlaygroundTuning.onlineDefaultRadiusKm}) {
    final now = _now();
    _Entry? best;
    for (final e in _entries()) {
      final d = haversineKm(lat, lon, e.lat, e.lon);
      if (d > PlaygroundTuning.onlineCacheReuseKm || e.r + 1e-9 < radiusKm + d) continue;
      if (best == null || e.at.isAfter(best.at)) best = e;
    }
    if (best == null) return null;
    return PlaygroundLookup(lat, lon, radiusKm, best.at, _within(best.items, lat, lon, radiusKm),
        fromCache: true, expired: now.difference(best.at) > PlaygroundTuning.onlineCacheExpiredAge);
  }

  /// Forget every cached lookup.
  Future<void> clearCache() async {
    await ready();
    await _cache.write(const []);
  }

  // ── network ────────────────────────────────────────────────────────────────

  Future<List<Playground>> _query(double lat, double lon, double r) async {
    final dLat = r / 110.574;
    final dLon = r / (111.320 * math.max(1e-9, math.cos(lat * math.pi / 180)).abs());
    // Longitudes wrapped into ±180 (near the antimeridian: two boxes; near a
    // pole the box spans every longitude).
    final b = wrappedBox(lat, lon, dLat, dLon);
    final q = overpassBboxJsonQuery(b.south, b.west, b.north, b.east, timeoutS: PlaygroundTuning.onlineServerTimeoutS);
    PlaygroundLookupException? last;
    for (final ep in _endpoints) {
      final client = _client();
      try {
        final res = await client
            .post(Uri.parse(ep),
                headers: {
                  'Content-Type': 'application/x-www-form-urlencoded; charset=utf-8',
                  if (!kIsWeb) 'User-Agent': PlaygroundTuning.userAgent,
                },
                body: 'data=${Uri.encodeQueryComponent(q)}')
            .timeout(_timeout);
        final body = utf8.decode(res.bodyBytes, allowMalformed: true);
        if (res.statusCode == 200 && !isOverpassErrorBody(body)) {
          try {
            return parseOverpassJson(body);
          } on FormatException catch (e) {
            last = PlaygroundLookupException(PlaygroundLookupFailure.badAnswer, e.message);
            continue;
          }
        }
        last = PlaygroundLookupException(
            res.statusCode == 200 || res.statusCode == 429 || res.statusCode >= 500
                ? PlaygroundLookupFailure.busy
                : PlaygroundLookupFailure.badAnswer,
            'HTTP ${res.statusCode}');
      } on TimeoutException {
        last = const PlaygroundLookupException(PlaygroundLookupFailure.busy, 'timeout');
      } on http.ClientException catch (e) {
        last = PlaygroundLookupException(PlaygroundLookupFailure.offline, e.message);
      } catch (e) {
        // dart:io SocketException / HandshakeException (not importable on web).
        last = PlaygroundLookupException(PlaygroundLookupFailure.offline, '$e');
      } finally {
        client.close();
      }
    }
    throw last ?? const PlaygroundLookupException(PlaygroundLookupFailure.busy, 'no endpoint');
  }

  // ── cache ──────────────────────────────────────────────────────────────────

  List<_Entry> _entries() {
    final raw = _cache.read() ?? const [];
    return [
      for (final e in raw)
        if (_Entry.fromJson(e) case final x?) x,
    ];
  }

  Future<void> _store(double lat, double lon, double r, DateTime at, List<Playground> items) async {
    final keep = _entries()
        .where((e) => !(haversineKm(lat, lon, e.lat, e.lon) <= PlaygroundTuning.onlineCacheReuseKm && e.r <= r))
        .toList()
      ..insert(0, _Entry(lat, lon, r, at, items));
    final list = keep.take(PlaygroundTuning.onlineCacheMaxEntries).map((e) => e.toJson()).toList();
    await _cache.write(list);
  }

  static List<Playground> _within(List<Playground> items, double lat, double lon, double r) {
    final withD = [
      for (final p in items)
        if (haversineKm(lat, lon, p.lat, p.lon) case final d when d <= r) (p, d),
    ]..sort((a, b) => a.$2.compareTo(b.$2));
    return [for (final x in withD) x.$1];
  }
}

class _Entry {
  final double lat, lon, r;
  final DateTime at;
  final List<Playground> items;
  _Entry(this.lat, this.lon, this.r, this.at, this.items);

  Map<String, Object?> toJson() => {
        'lat': lat,
        'lon': lon,
        'r': r,
        'at': at.millisecondsSinceEpoch,
        'rows': [for (final p in items) p.toRow()],
      };

  static _Entry? fromJson(Object? j) {
    if (j is! Map) return null;
    final lat = j['lat'], lon = j['lon'], r = j['r'], at = j['at'], rows = j['rows'];
    if (lat is! num || lon is! num || r is! num || at is! num || rows is! List) return null;
    return _Entry(lat.toDouble(), lon.toDouble(), r.toDouble(), DateTime.fromMillisecondsSinceEpoch(at.toInt(), isUtc: true), [
      for (final row in rows)
        if (row is String)
          if (HamRef.fromTsv(row) case final h?)
            if (Playground.fromHamRef(h) case final p?) p,
    ]);
  }
}
