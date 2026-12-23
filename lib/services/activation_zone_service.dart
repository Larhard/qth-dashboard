/// Loads the estimated activation zone of a SELECTED program POI (phone map
/// and web planner) and tracks the current selection ([ZoneSelection]).
///
///  * radius programs → a circle, computed at once (no I/O);
///  * summit programs → the bundled precomputed zone (`assets/zones/`, read
///    through [SummitZones]: index once, one chunk of a few kB–100 kB per
///    association, LRU-cached); no data / no zone → nothing drawn;
///  * park programs → the boundary from OpenStreetMap ([ParkBoundaryOnline]):
///    ONE Overpass request when the user selects the park and the device is
///    connected (never on a timer), cached in memory and — on the phone — in a
///    small persistent store, so a park looked up at home still shows offline.
///    A "not found" answer is saved too (for [ZoneTuning.parkNotFoundMaxAge]),
///    so it is not asked again every session; Retry looks up again.
///
/// Web-safe: rootBundle, package:http, GetStorage only off the web.
library;

import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart' show rootBundle;
import 'package:get_storage/get_storage.dart';
import 'package:http/http.dart' as http;

import '../config/tuning.dart';
import '../map/activation_zone.dart';
import '../map/park_boundary.dart';
import '../models/poi_category.dart';
import '../models/poi_hit.dart';
import '../refdata/playgrounds.dart' show isOverpassErrorBody;
import '../refdata/summit_zones.dart';
import 'network_status.dart';

/// Why a zone that could exist is not drawn.
enum ZoneUnavailable {
  /// No connection (park boundaries only).
  offline,

  /// Overpass busy / timed out / bad answer.
  busy,

  /// No matching boundary (or an ambiguous one); summits: no bundled zone.
  notFound,

  /// A pinned park reloaded on the phone without a saved boundary: no
  /// request is made by itself (network only on a tap); the user can look
  /// it up again from the park's details.
  notSaved,
}

enum ZoneStatus { none, loading, shown, unavailable }

/// The zone of the current selection (for the map layer and the sheet).
class ZoneState {
  final PoiHit? hit;
  final ZonePlan? plan;
  final ZoneStatus status;
  final ActivationZoneShape? shape;
  final ZoneUnavailable? reason;

  /// Park boundary served from the on-device cache.
  final bool fromCache;

  const ZoneState(this.hit, this.plan, this.status, {this.shape, this.reason, this.fromCache = false});

  static const idle = ZoneState(null, null, ZoneStatus.none);
}

/// Result of a park lookup.
class ParkLookup {
  final ParkMatch? match;
  final ZoneUnavailable? failure;
  final bool fromCache;
  const ParkLookup(this.match, {this.failure, this.fromCache = false});
}

/// Persistent store of park boundaries (GetStorage on the phone, memory in
/// tests and on the web).
abstract interface class ParkCacheStore {
  Future<Map<String, Object?>> read();
  Future<void> write(Map<String, Object?> entries);
}

class MemoryParkCache implements ParkCacheStore {
  Map<String, Object?> entries = {};
  int writes = 0;
  @override
  Future<Map<String, Object?>> read() async => entries;
  @override
  Future<void> write(Map<String, Object?> e) async {
    writes++;
    entries = Map.of(e);
  }
}

/// Own GetStorage container (its whole file is rewritten on each write, so it
/// must not share the app box), opened on first use.
class _GetStorageParkCache implements ParkCacheStore {
  static const container = 'park_boundaries';
  static const key = 'parks';
  Future<GetStorage>? _box;
  Future<GetStorage> _open() => _box ??= GetStorage.init(container).then((_) => GetStorage(container));

  @override
  Future<Map<String, Object?>> read() async {
    try {
      final m = (await _open()).read<Map>(key);
      return m == null ? {} : Map<String, Object?>.from(m);
    } catch (_) {
      return {};
    }
  }

  @override
  Future<void> write(Map<String, Object?> entries) async {
    try {
      await (await _open()).write(key, entries);
    } catch (_) {}
  }
}

/// Park boundary from OpenStreetMap via Overpass (see `map/park_boundary.dart`
/// for the query and the matching). One request per selection at most: the
/// second endpoint only when the first fails, no retries, short timeout.
class ParkBoundaryOnline {
  ParkBoundaryOnline({
    http.Client Function()? client,
    Future<bool?> Function()? isOnline,
    List<String>? endpoints,
    Duration? timeout,
    ParkCacheStore? cache,
    DateTime Function()? now,
    bool parseInBackground = !kIsWeb,
  })  : _client = client ?? http.Client.new,
        _isOnline = isOnline ?? NetworkStatus.isOnline,
        _endpoints = endpoints ?? PlaygroundTuning.overpassEndpoints,
        _timeout = timeout ?? const Duration(seconds: ZoneTuning.parkClientTimeoutS),
        _cacheOverride = cache,
        _now = now ?? DateTime.now,
        _background = parseInBackground;

  static final instance = ParkBoundaryOnline();

  final http.Client Function() _client;
  final Future<bool?> Function() _isOnline;
  final List<String> _endpoints;
  final Duration _timeout;
  final ParkCacheStore? _cacheOverride;
  ParkCacheStore? _defaultCache;
  final DateTime Function() _now;
  final bool _background;

  ParkCacheStore get _cache => _cacheOverride ?? (_defaultCache ??= kIsWeb ? MemoryParkCache() : _GetStorageParkCache());

  /// This session's answers (found and not found), per reference.
  final _memory = <String, ParkLookup>{};
  final _inFlight = <String, Future<ParkLookup>>{};

  /// Network requests made (tests).
  int get requests => _requests;
  int _requests = 0;

  static String cacheKey(PoiCategory c, String ref) => '${c.id}:${ref.trim().toUpperCase()}';

  /// The boundary of [hit]'s park. With [cacheOnly] no request is made:
  /// only this session's answers and the saved boundaries are used (even an
  /// old one); nothing saved → [ZoneUnavailable.notSaved]. A saved "not
  /// found" younger than [ZoneTuning.parkNotFoundMaxAge] answers without a
  /// request. [force] (the user's Retry): skips this session's answer and
  /// the saved ones and asks Overpass (when online).
  Future<ParkLookup> lookup(PoiHit hit, {String? refKey, bool cacheOnly = false, bool force = false}) {
    final r = hit.ref!;
    final key = cacheKey(hit.category, r.ref);
    final mem = force ? null : _memory[key];
    if (mem != null) return Future.value(mem);
    final flightKey = cacheOnly ? '$key|cache' : (force ? '$key|force' : key);
    return _inFlight[flightKey] ??= _lookup(key, hit, refKey, cacheOnly && !force, force).whenComplete(() {
      _inFlight.remove(flightKey); // a block: `=> remove()` would await this very future
    });
  }

  Future<ParkLookup> _lookup(String key, PoiHit hit, String? refKey, bool cacheOnly, bool force) async {
    final stored = await _cache.read();
    final cached = _decode(stored[key]);
    if (!force && cached != null && _now().difference(cached.at) <= ZoneTuning.parkCacheMaxAge) {
      return _memory[key] = ParkLookup(cached.match, fromCache: true);
    }
    final notFoundAt = cached == null ? _decodeNotFound(stored[key]) : null;
    if (!force && notFoundAt != null && _now().difference(notFoundAt) <= ZoneTuning.parkNotFoundMaxAge) {
      return _memory[key] = const ParkLookup(null, failure: ZoneUnavailable.notFound, fromCache: true);
    }
    if (cacheOnly) {
      return cached != null
          ? ParkLookup(cached.match, fromCache: true)
          : const ParkLookup(null, failure: ZoneUnavailable.notSaved);
    }
    final online = await _isOnline();
    if (online == false) {
      // No request offline; an old cached boundary is better than nothing.
      return cached != null
          ? ParkLookup(cached.match, fromCache: true)
          : const ParkLookup(null, failure: ZoneUnavailable.offline);
    }
    final r = hit.ref!;
    final q = parkBoundaryQuery(r.lat, r.lon, refKey: refKey, ref: r.ref);
    ZoneUnavailable failure = ZoneUnavailable.busy;
    for (final ep in _endpoints) {
      final client = _client();
      try {
        _requests++;
        final res = await client
            .post(Uri.parse(ep),
                headers: {
                  'Content-Type': 'application/x-www-form-urlencoded; charset=utf-8',
                  if (!kIsWeb) 'User-Agent': ZoneTuning.userAgent,
                },
                body: 'data=${Uri.encodeQueryComponent(q)}')
            .timeout(_timeout);
        final body = utf8.decode(res.bodyBytes, allowMalformed: true);
        if (res.statusCode != 200 || isOverpassErrorBody(body)) {
          failure = ZoneUnavailable.busy;
          continue;
        }
        final ParkMatch? m;
        try {
          final args = _ParseArgs(body, r.lat, r.lon, r.ref, r.name, refKey);
          m = _background && body.length > 100000 ? await compute(_parse, args) : _parse(args);
        } on FormatException {
          failure = ZoneUnavailable.busy;
          continue;
        }
        if (m == null) {
          await _store(stored, key, {'at': _now().millisecondsSinceEpoch, 'nf': 1});
          return _memory[key] = const ParkLookup(null, failure: ZoneUnavailable.notFound);
        }
        await _store(stored, key, {
          'at': _now().millisecondsSinceEpoch,
          'how': m.how,
          'p': [
            for (final p in m.polygons) [_e5(p.outer), for (final h in p.holes) _e5(h)],
          ],
        });
        return _memory[key] = ParkLookup(m);
      } on TimeoutException {
        failure = ZoneUnavailable.busy;
      } on http.ClientException {
        failure = ZoneUnavailable.offline;
      } catch (_) {
        // dart:io SocketException / HandshakeException (not importable on web).
        failure = ZoneUnavailable.offline;
      } finally {
        client.close();
      }
    }
    return cached != null ? ParkLookup(cached.match, fromCache: true) : ParkLookup(null, failure: failure);
  }

  /// Saves [value] (a boundary, or a "not found" `{at, nf: 1}`) under
  /// [key]: boundaries keep the [ZoneTuning.parkCacheMaxEntries] most recent,
  /// "not found" answers the [ZoneTuning.parkNotFoundMaxEntries] most recent
  /// still younger than [ZoneTuning.parkNotFoundMaxAge] — separately, so
  /// those answers never push out a saved boundary.
  Future<void> _store(Map<String, Object?> stored, String key, Map<String, Object?> value) async {
    final entries = <MapEntry<String, Object?>>[
      MapEntry(key, value),
      for (final e in stored.entries)
        if (e.key != key) e,
    ];
    int age(Object? v) => v is Map && v['at'] is num ? (v['at'] as num).toInt() : 0;
    entries.sort((a, b) => age(b.value).compareTo(age(a.value)));
    final now = _now();
    final found = entries.where((e) => _decodeNotFound(e.value) == null).take(ZoneTuning.parkCacheMaxEntries);
    final notFound = entries
        .where((e) {
          final at = _decodeNotFound(e.value);
          return at != null && now.difference(at) <= ZoneTuning.parkNotFoundMaxAge;
        })
        .take(ZoneTuning.parkNotFoundMaxEntries);
    await _cache.write(Map.fromEntries([...found, ...notFound]));
  }

  /// When a saved "not found" answer was received, or null (not one).
  static DateTime? _decodeNotFound(Object? v) =>
      v is Map && v['nf'] == 1 && v['at'] is num ? DateTime.fromMillisecondsSinceEpoch((v['at'] as num).toInt()) : null;

  static List<int> _e5(List<double> ring) => [for (final v in ring) (v * 1e5).round()];

  static ({DateTime at, ParkMatch match})? _decode(Object? v) {
    try {
      if (v is! Map || v['at'] is! num || v['p'] is! List) return null;
      final polys = <ParkPolygon>[];
      for (final p in v['p'] as List) {
        final rings = [
          for (final r in p as List) [for (final x in r as List) (x as num) / 1e5],
        ];
        if (rings.isEmpty || rings.first.length < 6) continue;
        polys.add(ParkPolygon(rings.first, rings.skip(1).toList()));
      }
      if (polys.isEmpty) return null;
      return (
        at: DateTime.fromMillisecondsSinceEpoch((v['at'] as num).toInt()),
        match: ParkMatch(polys, '${v['how'] ?? 'cache'}', const [], null),
      );
    } catch (_) {
      return null;
    }
  }
}

class _ParseArgs {
  final String body;
  final double lat, lon;
  final String ref, name;
  final String? refKey;
  const _ParseArgs(this.body, this.lat, this.lon, this.ref, this.name, this.refKey);
}

ParkMatch? _parse(_ParseArgs a) =>
    parkBoundaryFromOverpass(a.body, lat: a.lat, lon: a.lon, ref: a.ref, name: a.name, refKey: a.refKey);

/// Bytes of `assets/zones/<name>` from the app bundle (phone: APK assets;
/// web: the same asset URL), or null when missing.
Future<Uint8List?> bundleZoneBytes(String name) async {
  try {
    final bd = await rootBundle.load('assets/zones/$name');
    return bd.buffer.asUint8List(bd.offsetInBytes, bd.lengthInBytes);
  } catch (_) {
    return null;
  }
}

/// Builds the zone shape of a selected POI.
class ActivationZoneService {
  ActivationZoneService({SummitZones? summits, ParkBoundaryOnline? parks})
      : _summitsOverride = summits,
        _parksOverride = parks;

  static final instance = ActivationZoneService();

  final SummitZones? _summitsOverride;
  final ParkBoundaryOnline? _parksOverride;
  SummitZones? _summitsDefault;

  SummitZones get summits =>
      _summitsOverride ?? (_summitsDefault ??= SummitZones(bundleZoneBytes, maxChunks: ZoneTuning.summitChunkCache));
  ParkBoundaryOnline get parks => _parksOverride ?? ParkBoundaryOnline.instance;

  /// The state for [hit] when it needs no I/O (no zone, or a circle); null
  /// when it has to be loaded with [load].
  static ZoneState? immediate(PoiHit hit, ZonePlan? plan) {
    if (plan == null || !hit.isRef) return ZoneState(hit, plan, ZoneStatus.none);
    if (plan.source == ZoneSource.circle) {
      return ZoneState(hit, plan, ZoneStatus.shown,
          shape: ActivationZoneShape.circle(hit.category, hit.ref!.lat, hit.ref!.lon, plan.radiusM));
    }
    return null;
  }

  /// Loads [hit]'s zone. [parkCacheOnly]: park boundaries only from the
  /// caches, no request (reloading pinned zones on the phone). [parkForce]:
  /// the user's Retry — look the park up again, past any saved answer.
  Future<ZoneState> load(PoiHit hit, ZonePlan plan, {bool parkCacheOnly = false, bool parkForce = false}) async {
    final now = immediate(hit, plan);
    if (now != null) return now;
    switch (plan.source) {
      case ZoneSource.summit:
        SummitZone? z;
        try {
          z = await summits.polygonFor(plan.programId, hit.ref!.ref);
        } catch (_) {
          z = null;
        }
        if (z == null || z.rings.isEmpty || z.rings.first.length < 6) {
          return ZoneState(hit, plan, ZoneStatus.unavailable, reason: ZoneUnavailable.notFound);
        }
        return ZoneState(hit, plan, ZoneStatus.shown,
            shape: ActivationZoneShape(
              category: hit.category,
              source: ZoneSource.summit,
              polygons: [zonePolygonFromRings(z.rings)],
              capped: z.capped,
              uncertainSummit: z.summitAtSearchEdge,
            ));
      case ZoneSource.park:
        final r = await parks.lookup(hit, refKey: plan.osmRefKey, cacheOnly: parkCacheOnly, force: parkForce);
        final m = r.match;
        if (m == null) {
          return ZoneState(hit, plan, ZoneStatus.unavailable, reason: r.failure ?? ZoneUnavailable.notFound);
        }
        return ZoneState(hit, plan, ZoneStatus.shown,
            fromCache: r.fromCache,
            shape: ActivationZoneShape(
              category: hit.category,
              source: ZoneSource.park,
              polygons: [for (final p in m.polygons) ActivationZoneShape.polygonFromFlat(p.outer, p.holes)],
            ));
      case ZoneSource.circle:
        throw StateError('unreachable');
    }
  }
}

/// The selected POI's zone: [select] on selection, `select(null)` when it
/// clears (sheet closed). A late answer for an older selection is dropped
/// (generation counter). No timers; work only on [select].
class ZoneSelection extends ValueNotifier<ZoneState> {
  ZoneSelection({ActivationZoneService? service})
      : _service = service ?? ActivationZoneService.instance,
        super(ZoneState.idle);

  final ActivationZoneService _service;
  int _gen = 0;

  PoiHit? get hit => value.hit;

  void select(PoiHit? hit) {
    final gen = ++_gen;
    if (hit == null) {
      value = ZoneState.idle;
      return;
    }
    final plan = hit.isRef ? zonePlanFor(hit.category, hit.ref!.ref) : null;
    final now = ActivationZoneService.immediate(hit, plan);
    if (now != null) {
      value = now;
      return;
    }
    value = ZoneState(hit, plan, ZoneStatus.loading);
    _service.load(hit, plan!).then((s) {
      if (gen == _gen) value = s;
    }, onError: (_) {
      if (gen == _gen) value = ZoneState(hit, plan, ZoneStatus.unavailable, reason: ZoneUnavailable.busy);
    });
  }

  @override
  void dispose() {
    _gen++;
    super.dispose();
  }
}
