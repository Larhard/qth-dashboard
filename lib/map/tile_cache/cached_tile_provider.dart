/// Online tile provider over a persistent tile cache ([TileCacheBackend]).
///
/// Web-safe (flutter, flutter_map, http only); the phone passes its SQLite
/// cache, the web planner its IndexedDB cache (`platformTileCache()`).
///
/// Serving a tile ([resolveTileBytes]):
/// • fresh cached tile → shown, no request;
/// • stale cached tile → revalidated (If-None-Match / If-Modified-Since); a
///   304 refreshes its metadata; offline, an error or no answer within
///   [TileCacheTuning.revalidateTimeout] → the stale tile is shown, quietly;
/// • not cached → downloaded and stored (only bytes that look like an image).
/// A tile that cannot be had at all is drawn from the cache
/// ([renderFallbackImage]): the nearest (highest-zoom) cached ancestor that
/// may still be shown — searched from z-1 down to z0 — cropped and scaled,
/// with any cached children at z+1 drawn over it, so zooming in or out of a
/// viewed area offline shows the map, not blanks. A download that has not
/// answered within [TileCacheTuning.pendingFallbackDelay] shows the same
/// drawing meanwhile (weak signal); the real tile replaces it on arrival.
///
/// Web differences (the backend says so): stale tiles are re-fetched with a
/// plain GET (no conditional headers, which would need a CORS preflight; the
/// browser's HTTP cache revalidates), and only hosts the backend
/// [TileCacheBackend.cachesHost] go through the cache — others load straight
/// from the network, as without a cache.
///
/// Preload ([TileCacheTuning.preloadHosts] only; `preload_plan.dart`): when
/// the camera has settled ([viewChanged], debounced by
/// [TileCacheTuning.preloadDebounce]) and the visible tiles have finished,
/// the area around the view is fetched and cached at low priority: a 4-tile
/// ring at the viewed zoom (nearest the centre first), then the parents plus
/// a 2-tile ring one zoom lower, then a 1-tile ring at every zoom down to z0
/// — never a higher zoom. Tiles cached and fresh are skipped (a stale-at
/// lookup, no bytes); stale ones are revalidated (conditional GET, a 304 keeps
/// the bytes) or re-fetched. Only while no visible tile
/// is loading, the map is shown ([setActive]) and the app is in the
/// foreground; at most [TileCacheTuning.preloadConcurrency] at once and
/// [TileCacheTuning.preloadInterval] apart; paused after a request fails
/// without an answer (offline) until a viewed tile downloads again (or
/// [TileCacheTuning.preloadOfflineRetry]); stopped when the cache cannot
/// take more without evicting recently used tiles
/// ([TileCacheBackend.preloadRoom]); a new view replaces the queue (requests
/// in flight finish); a tile is never requested twice at once (a visible
/// tile waits for its preload); cancelled when the map closes. Preloaded
/// tiles are stored as "older" than viewed ones ([TileCacheBackend.put]
/// preload), so they are evicted first.
library;

import 'dart:async';
import 'dart:collection';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/painting.dart';
import 'package:flutter/scheduler.dart' show SchedulerBinding;
import 'package:flutter/widgets.dart' show AppLifecycleListener, AppLifecycleState;
import 'package:flutter_map/flutter_map.dart';
import 'package:http/http.dart';
import 'package:http/retry.dart';

import '../../config/tuning.dart';
import 'preload_plan.dart';
import 'tile_cache_backend.dart';

export 'preload_plan.dart' show PreloadPlan, TileRect, TileZxy;
export 'tile_cache_backend.dart' show TileCacheBackend, TileKey;

/// Where the bytes of a tile came from.
enum TileOrigin { cache, network, revalidated, stale, aborted }

/// True when [b] starts like a PNG, JPEG, WebP or GIF (servers sometimes
/// answer 200 with an XML / HTML error page — never cached).
bool looksLikeImage(Uint8List b) {
  if (b.length < 4) return false;
  if (b[0] == 0x89 && b[1] == 0x50 && b[2] == 0x4E && b[3] == 0x47) return true; // PNG
  if (b[0] == 0xFF && b[1] == 0xD8) return true; // JPEG
  if (b[0] == 0x47 && b[1] == 0x49 && b[2] == 0x46) return true; // GIF
  return b.length >= 12 && b[0] == 0x52 && b[1] == 0x49 && b[8] == 0x57 && b[9] == 0x45; // RIFF…WEBP
}

/// Freshness metadata of a response, via flutter_map's header parser.
///
/// A missing `Date` counts as "now": in a browser, a cross-origin response
/// exposes only CORS-safelisted headers (Cache-Control, Expires,
/// Last-Modified, …; not Date or ETag), and the parser needs Date with
/// max-age.
({int staleAtMs, int? lastModifiedMs, String? etag})? _meta(Map<String, String> headers) {
  try {
    final h = headers.containsKey('date')
        ? headers
        : {...headers, 'date': _httpDate(DateTime.now().millisecondsSinceEpoch)};
    final m = CachedMapTileMetadata.fromHttpHeaders(h);
    return (
      staleAtMs: m.staleAt.millisecondsSinceEpoch,
      lastModifiedMs: m.lastModified?.millisecondsSinceEpoch,
      etag: m.etag,
    );
  } catch (_) {
    return null; // malformed headers: serve, don't cache
  }
}

String _httpDate(int ms) {
  const days = ['Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat', 'Sun'];
  const months = ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'];
  final d = DateTime.fromMillisecondsSinceEpoch(ms, isUtc: true);
  String two(int n) => n.toString().padLeft(2, '0');
  return '${days[d.weekday - 1]}, ${two(d.day)} ${months[d.month - 1]} ${d.year} '
      '${two(d.hour)}:${two(d.minute)}:${two(d.second)} GMT';
}

/// Gets the bytes of one tile per the rules in the library comment. Returns
/// null when neither the network nor the cache has it. Pure of Flutter
/// decoding, so it is testable with a fake backend and a mock HTTP client.
/// [ignoreCache]: the cached copy failed to decode — fetch unconditionally.
Future<({Uint8List bytes, TileOrigin origin})?> resolveTileBytes({
  required String url,
  required TileKey key,
  required Map<String, String> headers,
  required Client client,
  required TileCacheBackend backend,
  Future<void>? abortTrigger,
  bool ignoreCache = false,
  Duration revalidateTimeout = TileCacheTuning.revalidateTimeout,
  int Function()? now,
}) async {
  final nowMs = (now ?? () => DateTime.now().millisecondsSinceEpoch)();
  StoredTile? cached;
  if (!ignoreCache) {
    try {
      cached = await backend.get(key);
    } catch (_) {}
    if (cached != null && !cached.isStaleAt(nowMs)) return (bytes: cached.bytes, origin: TileOrigin.cache);
    // Stale beyond the host's limit: never shown again; fetched as if missing.
    if (cached != null && !staleTileUsable(key.source, cached.staleAtMs, nowMs)) cached = null;
  }

  // A stale copy waits at most revalidateTimeout for the server.
  final abort = Completer<void>();
  abortTrigger?.then((_) {
    if (!abort.isCompleted) abort.complete();
  });
  Timer? timeout;
  var timedOut = false;
  if (cached != null) {
    timeout = Timer(revalidateTimeout, () {
      timedOut = true;
      if (!abort.isCompleted) abort.complete();
    });
  }
  try {
    final req = AbortableRequest('GET', Uri.parse(url), abortTrigger: abort.future)..headers.addAll(headers);
    if (cached != null && backend.conditionalRequests) {
      if (cached.etag case final etag?) req.headers['If-None-Match'] = etag;
      if (cached.lastModifiedMs case final lm?) req.headers['If-Modified-Since'] = _httpDate(lm);
    }
    final resp = await client.send(req);
    final bytes = await resp.stream.toBytes();
    if (resp.statusCode == 304 && cached != null) {
      final m = _meta(resp.headers);
      if (m != null) backend.put(key, staleAtMs: m.staleAtMs, lastModifiedMs: m.lastModifiedMs, etag: m.etag);
      return (bytes: cached.bytes, origin: TileOrigin.revalidated);
    }
    if (resp.statusCode == 200 && looksLikeImage(bytes)) {
      final m = _meta(resp.headers);
      if (m != null) {
        backend.put(key, staleAtMs: m.staleAtMs, lastModifiedMs: m.lastModifiedMs, etag: m.etag, bytes: bytes);
      }
      return (bytes: bytes, origin: TileOrigin.network);
    }
    // An error answer: the stale copy beats nothing.
    if (cached != null) return (bytes: cached.bytes, origin: TileOrigin.stale);
    return null;
  } on RequestAbortedException {
    if (timedOut && cached != null) return (bytes: cached.bytes, origin: TileOrigin.stale);
    return (bytes: TileProvider.transparentImage, origin: TileOrigin.aborted);
  } catch (_) {
    // Offline, DNS failure, connection reset, …
    if (cached != null) return (bytes: cached.bytes, origin: TileOrigin.stale);
    return null;
  } finally {
    timeout?.cancel();
  }
}

/// Draws a missing tile from cached neighbours in the zoom pyramid: the
/// ancestor's matching sub-square scaled up, then any children over their
/// quadrants. [decoded] decodes (and may cache) a stored tile's image and
/// hands over an image this function disposes (a clone when cached). Null
/// when [fb] is empty. Cost: one picture of ≤ 5 image draws, rasterised by
/// `toImageSync` (GPU); no work unless a tile is missing.
Future<ui.Image?> renderFallbackImage(
  TileKey key,
  TileFallback fb, {
  required Future<ui.Image?> Function(TileKey key, StoredTile tile) decoded,
  int tileSize = 256,
}) async {
  if (fb.isEmpty) return null;
  final ancestor = fb.ancestor;
  final aImg = ancestor == null
      ? null
      : await decoded((source: key.source, z: key.z - fb.dz, x: key.x >> fb.dz, y: key.y >> fb.dz), ancestor);
  final kids = <(int, int), ui.Image>{};
  for (final e in fb.children.entries) {
    final (dx, dy) = e.key;
    final img = await decoded((source: key.source, z: key.z + 1, x: key.x * 2 + dx, y: key.y * 2 + dy), e.value);
    if (img != null) kids[e.key] = img;
  }
  if (aImg == null && kids.isEmpty) return null;

  final s = tileSize.toDouble();
  final recorder = ui.PictureRecorder();
  final canvas = ui.Canvas(recorder);
  final paint = ui.Paint()..filterQuality = ui.FilterQuality.low;
  if (aImg != null) {
    final n = 1 << fb.dz;
    final sub = aImg.width / n;
    final ox = key.x & (n - 1), oy = key.y & (n - 1);
    canvas.drawImageRect(
        aImg, ui.Rect.fromLTWH(ox * sub, oy * sub, sub, sub), ui.Rect.fromLTWH(0, 0, s, s), paint);
  }
  kids.forEach((q, img) {
    final (dx, dy) = q;
    canvas.drawImageRect(img, ui.Rect.fromLTWH(0, 0, img.width.toDouble(), img.height.toDouble()),
        ui.Rect.fromLTWH(dx * s / 2, dy * s / 2, s / 2, s / 2), paint);
  });
  final picture = recorder.endRecording();
  final out = picture.toImageSync(tileSize, tileSize);
  picture.dispose();
  aImg?.dispose();
  for (final i in kids.values) {
    i.dispose();
  }
  return out;
}

Future<ui.Image> _decode(Uint8List bytes) async {
  final codec = await ui.instantiateImageCodec(bytes);
  try {
    return (await codec.getNextFrame()).image;
  } finally {
    codec.dispose();
  }
}

/// A host the cache does not take ([TileCacheBackend.cachesHost] false):
/// network only — nothing read, stored or drawn from the cache.
class _NoCache implements TileCacheBackend {
  const _NoCache();
  @override
  bool get conditionalRequests => false;
  @override
  bool cachesHost(String host) => false;
  @override
  void acquire() {}
  @override
  void release() {}
  @override
  Future<StoredTile?> get(TileKey key) async => null;
  @override
  Future<int?> staleAt(TileKey key) async => null;
  @override
  Future<TileMeta?> meta(TileKey key) async => null;
  @override
  Future<TileFallback> fallback(TileKey key, int levels) async => const TileFallback();
  @override
  void put(TileKey key,
      {required int staleAtMs, int? lastModifiedMs, String? etag, Uint8List? bytes, bool preload = false}) {}
  @override
  Future<bool> preloadRoom(int incomingBytes) async => false;
}

/// Network tiles through a persistent cache; one per online source per map
/// (QthMap keeps it; the [TileLayer] disposes it).
class CachedTileProvider extends TileProvider {
  final TileCacheBackend backend;
  final Client _client;
  final bool _ownClient;

  /// Preload around the view; null = by host ([TileCacheTuning.preloadHosts]).
  final bool? preload;

  /// Minimum time between two preload requests starting.
  final Duration preloadInterval;

  /// The view is planned this long after the camera stopped.
  final Duration preloadDebounce;

  /// See [TileCacheTuning.pendingFallbackDelay].
  final Duration pendingFallbackDelay;

  CachedTileProvider({
    required this.backend,
    Client? httpClient,
    this.preload,
    this.preloadInterval = TileCacheTuning.preloadInterval,
    this.preloadDebounce = TileCacheTuning.preloadDebounce,
    this.pendingFallbackDelay = TileCacheTuning.pendingFallbackDelay,
    super.headers,
  })  : _client = httpClient ?? RetryClient(Client()),
        _ownClient = httpClient == null {
    backend.acquire();
  }

  bool _disposed = false;
  final _closed = Completer<void>();

  // Decoded tiles for the missing-tile fallback (small LRU).
  final _images = LinkedHashMap<String, ui.Image>();

  /// Slow-download stand-in timers of loading tiles (cancelled on dispose).
  final _interimTimers = <Timer>{};

  // ── Visible tiles (flutter_map's loads) ──────────────────────────────────
  int _visibleLoading = 0;
  final _visibleKeys = <TileZxy, int>{};
  final _visibleIdle = <Completer<void>>[];

  /// The layer the tiles are asked for (URL template, bounds, zooms).
  TileLayer? _layer;

  // ── Preload (see the library comment) ────────────────────────────────────
  /// Monotonic clock (ms) for the debounce, throttle and pause.
  static final Stopwatch _clock = Stopwatch()..start();
  static int get _ms => _clock.elapsedMilliseconds;

  MapCamera? _camera;
  int _cameraAtMs = 0;
  Timer? _viewTimer;

  /// A settled view waits to be planned (until the visible tiles finished).
  bool _viewPending = false;

  /// Wanted tiles in priority order; [_queueAt] = the next to start.
  List<TileZxy> _queue = const [];
  int _queueAt = 0;

  /// Preload tasks running (stale-at check, wait for a slot, request).
  final _tasks = <TileZxy>{};

  /// Preload requests on the wire; a visible load of the same tile waits.
  final _onWire = <TileZxy, Future<void>>{};

  /// Checked this map's life (fresh, fetched or refused): not looked up again.
  final _checked = <TileZxy>{};

  int _nextSlotMs = 0;
  final _slotWaits = <(Timer, Completer<void>)>[];

  /// Paused (offline) until this time ([_ms]), or a viewed tile downloads.
  int _pausedUntilMs = -1;

  bool _active = true;
  bool _foreground = true;
  AppLifecycleListener? _lifecycle;

  bool _roomBlocked = false;
  int _sinceRoomCheck = TileCacheTuning.preloadGuardEvery;
  Future<bool>? _roomCheck;

  /// Preload network requests made (tests, the report).
  @visibleForTesting
  int preloadRequests = 0;

  /// Preload requests answered 304 Not Modified (a stale tile revalidated:
  /// metadata refreshed, no body downloaded) (tests).
  @visibleForTesting
  int preloadNotModified = 0;

  /// Preload requests that downloaded and stored a tile body (tests).
  @visibleForTesting
  int preloadBodies = 0;

  /// Views planned so far, and the last plan (tests).
  @visibleForTesting
  int planCount = 0;
  @visibleForTesting
  PreloadPlan? lastPlan;

  /// Preload is paused after a failed request (tests).
  @visibleForTesting
  bool get preloadPaused => _pausedUntilMs > _ms;

  /// The cache guard stopped preloading for this view (tests).
  @visibleForTesting
  bool get preloadRoomBlocked => _roomBlocked;

  /// Tiles still queued for preload (tests).
  @visibleForTesting
  List<TileZxy> get preloadQueue => _queue.sublist(math.min(_queueAt, _queue.length));

  /// Nothing to preload or planned, no task running (tests).
  @visibleForTesting
  bool get preloadIdle => _tasks.isEmpty && _queueAt >= _queue.length && !_viewPending && _viewTimer == null;

  /// Uses [layer] without a tile having been asked for (tests).
  @visibleForTesting
  void debugUseLayer(TileLayer layer) => _layer = layer;

  @override
  bool get supportsCancelLoading => true;

  @override
  ImageProvider getImageWithCancelLoadingSupport(
      TileCoordinates coordinates, TileLayer options, Future<void> cancelLoading) {
    _layer = options;
    final url = getTileUrl(coordinates, options);
    final key = (source: Uri.parse(url).host, z: coordinates.z, x: coordinates.x, y: coordinates.y);
    return CachedTileImageProvider(
      url: url,
      key: key,
      provider: this,
      abortTrigger: cancelLoading,
      tileSize: options.tileDimension,
      urlFor: (k) => getTileUrl(TileCoordinates(k.x, k.y, k.z), options),
    );
  }

  /// The cache for tiles of [host], or a network-only stand-in.
  TileCacheBackend _backendFor(String host) => backend.cachesHost(host) ? backend : const _NoCache();

  bool _preloadFor(String host) {
    if (!backend.cachesHost(host)) return false;
    if (preload case final on?) return on;
    final h = host.toLowerCase();
    for (final a in TileCacheTuning.preloadHosts) {
      if (h == a || h.endsWith('.$a')) return true;
    }
    return false;
  }

  String _urlOf(TileZxy t, TileLayer layer) => getTileUrl(TileCoordinates(t.$2, t.$3, t.$1), layer);

  /// A viewed tile was downloaded: the network is there.
  void _online() => _pausedUntilMs = -1;

  /// The map shown (true) or covered by another screen (false): preloading
  /// runs only while shown. QthMap passes its [TickerMode].
  void setActive(bool active) {
    if (active == _active) return;
    _active = active;
    if (active) _pump();
  }

  /// The camera moved (QthMap calls this for every map event; cheap: it
  /// keeps the camera and arms one one-shot timer per settle). The view is
  /// planned [preloadDebounce] after the last call, once the visible tiles
  /// have finished loading.
  void viewChanged(MapCamera camera) {
    if (_disposed) return;
    _camera = camera;
    _cameraAtMs = _ms;
    _viewTimer ??= Timer(preloadDebounce, _viewSettled);
  }

  void _viewSettled() {
    _viewTimer = null;
    if (_disposed) return;
    final left = _cameraAtMs + preloadDebounce.inMilliseconds - _ms;
    if (left > 0) {
      _viewTimer = Timer(Duration(milliseconds: left), _viewSettled);
      return;
    }
    _viewPending = true;
    _plan();
  }

  /// Plans the settled view (when no visible tile is loading; else when the
  /// last one finishes) and replaces the queue: queued tiles that left the
  /// wanted set are dropped, requests in flight finish.
  void _plan() {
    if (!_viewPending || _visibleLoading > 0 || _disposed) return;
    final camera = _camera, layer = _layer;
    if (camera == null || layer == null) return; // planned when the first tile loads
    _viewPending = false;
    _queue = const [];
    _queueAt = 0;
    if (!_preloadFor(Uri.parse(_urlOf((0, 0, 0), layer)).host)) return;
    final visible = visibleTileRect(camera, layer);
    if (visible == null) return;
    final plan = preloadPlan(visible, minZoom: layer.minNativeZoom, inBounds: _boundsTest(camera, layer));
    planCount++;
    lastPlan = plan;
    _queue = plan.tiles.toList(growable: false);
    _roomBlocked = false;
    _sinceRoomCheck = TileCacheTuning.preloadGuardEvery; // ask the guard again
    if (_checked.length > TileCacheTuning.preloadCheckedMax) _checked.clear();
    _watchLifecycle();
    _pump();
  }

  /// The tiles flutter_map shows for [camera] (without its pan buffer), at
  /// the zoom it loads (rounded, within the layer's native zooms); null when
  /// the layer shows nothing there. Same arithmetic as flutter_map's
  /// TileRangeCalculator.
  static TileRect? visibleTileRect(MapCamera camera, TileLayer layer) {
    if (layer.zoomOffset != 0 || layer.zoomReverse) return null;
    final z = camera.zoom.round().clamp(layer.minNativeZoom, layer.maxNativeZoom);
    if (z < layer.minZoom || z > layer.maxZoom || camera.size.isEmpty) return null;
    final d = layer.tileDimension.toDouble();
    final scale = camera.getZoomScale(camera.zoom, z.toDouble());
    final c = camera.projectAtZoom(camera.center, z.toDouble());
    final hw = camera.size.width / (scale * 2), hh = camera.size.height / (scale * 2);
    final n = 1 << z;
    final y0 = ((c.dy - hh) / d).floor().clamp(0, n - 1), y1 = (((c.dy + hh) / d).ceil() - 1).clamp(0, n - 1);
    return TileRect(z, ((c.dx - hw) / d).floor(), y0, ((c.dx + hw) / d).ceil() - 1, y1);
  }

  /// The layer's coverage ([TileLayer.tileBounds]) as a per-zoom test.
  static bool Function(int z, int x, int y)? _boundsTest(MapCamera camera, TileLayer layer) {
    final b = layer.tileBounds;
    if (b == null) return null;
    final d = layer.tileDimension;
    final rects = <int, TileRect>{};
    return (z, x, y) => rects.putIfAbsent(z, () {
          final nw = camera.crs.latLngToOffset(b.northWest, z.toDouble());
          final se = camera.crs.latLngToOffset(b.southEast, z.toDouble());
          return TileRect(z, (nw.dx / d).floor(), (nw.dy / d).floor(), (se.dx / d).ceil() - 1, (se.dy / d).ceil() - 1);
        }).contains(x, y);
  }

  void _watchLifecycle() {
    if (_lifecycle != null) return;
    try {
      _foreground = _isForeground(SchedulerBinding.instance.lifecycleState);
      _lifecycle = AppLifecycleListener(onStateChange: (s) {
        _foreground = _isForeground(s);
        if (_foreground) _pump();
      });
    } catch (_) {
      // No binding (a plain unit test): always in the foreground.
    }
  }

  /// Resumed or inactive (a pulled-down shade, an unfocused browser window);
  /// not hidden / paused / detached.
  static bool _isForeground(AppLifecycleState? s) =>
      s == null || s == AppLifecycleState.resumed || s == AppLifecycleState.inactive;

  /// Starts preload tasks while allowed (see the library comment).
  void _pump() {
    while (!_disposed &&
        _active &&
        _foreground &&
        !_roomBlocked &&
        _visibleLoading == 0 &&
        _pausedUntilMs <= _ms &&
        _tasks.length < TileCacheTuning.preloadConcurrency &&
        _queueAt < _queue.length) {
      final t = _queue[_queueAt++];
      if (_checked.contains(t) || _tasks.contains(t) || _visibleKeys.containsKey(t)) continue;
      final layer = _layer!;
      _tasks.add(t);
      _preloadOne(t, layer).whenComplete(() {
        _tasks.remove(t);
        _pump();
      });
    }
  }

  /// Waits for this request's turn: [preloadInterval] after the previous
  /// start (one-shot timer only while a request waits).
  Future<void> _slot() {
    final now = _ms;
    final at = math.max(now, _nextSlotMs);
    _nextSlotMs = at + preloadInterval.inMilliseconds;
    if (at <= now) return Future.value();
    final c = Completer<void>();
    late final (Timer, Completer<void>) entry;
    entry = (
      Timer(Duration(milliseconds: at - now), () {
        _slotWaits.remove(entry);
        c.complete();
      }),
      c
    );
    _slotWaits.add(entry);
    return c.future;
  }

  Future<void> _whenVisibleIdle() {
    if (_visibleLoading == 0) return Future.value();
    final c = Completer<void>();
    _visibleIdle.add(c);
    return c.future;
  }

  bool _fresh(int? staleAt) => staleAt != null && staleAt > DateTime.now().millisecondsSinceEpoch;

  /// One preload: skip when cached and fresh; ask the cap guard; wait for a
  /// slot (and for the visible tiles); fetch and store as preloaded. A stale
  /// cached tile is revalidated like a visible one (If-None-Match /
  /// If-Modified-Since, where the backend allows conditional requests): a
  /// 304 refreshes only its metadata, keeping the bytes.
  Future<void> _preloadOne(TileZxy t, TileLayer layer) async {
    final url = _urlOf(t, layer);
    final k = (source: Uri.parse(url).host, z: t.$1, x: t.$2, y: t.$3);
    try {
      var meta = await backend.meta(k);
      if (_fresh(meta?.staleAtMs)) {
        _checked.add(t);
        return;
      }
      if (_disposed || !await _roomOk()) return;
      var waited = false;
      while (true) {
        await _slot();
        if (_disposed) return;
        if (_visibleLoading == 0) break;
        waited = true;
        await _whenVisibleIdle(); // viewed tiles first
        if (_disposed) return;
      }
      if (_visibleKeys.containsKey(t) || _pausedUntilMs > _ms || !_active || !_foreground) return;
      if (waited) {
        meta = await backend.meta(k);
        if (_fresh(meta?.staleAtMs)) {
          _checked.add(t); // a viewed load got it meanwhile
          return;
        }
      }
      final wire = Completer<void>();
      _onWire[t] = wire.future;
      try {
        preloadRequests++;
        final req = AbortableRequest('GET', Uri.parse(url), abortTrigger: _closed.future)..headers.addAll(headers);
        // Same validators as a visible tile's revalidation (resolveTileBytes):
        // only for a stale copy that may still be shown.
        final cond = meta != null &&
            backend.conditionalRequests &&
            staleTileUsable(k.source, meta.staleAtMs, DateTime.now().millisecondsSinceEpoch);
        if (cond) {
          if (meta.etag case final etag?) req.headers['If-None-Match'] = etag;
          if (meta.lastModifiedMs case final lm?) req.headers['If-Modified-Since'] = _httpDate(lm);
        }
        final resp = await _client.send(req);
        final bytes = await resp.stream.toBytes();
        _checked.add(t); // answered: not asked again this map's life
        if (_disposed) return;
        if (resp.statusCode == 304 && cond) {
          preloadNotModified++;
          final m = _meta(resp.headers);
          if (m != null) {
            backend.put(k, staleAtMs: m.staleAtMs, lastModifiedMs: m.lastModifiedMs, etag: m.etag, preload: true);
          }
          return;
        }
        if (resp.statusCode != 200 || !looksLikeImage(bytes)) return;
        preloadBodies++;
        final m = _meta(resp.headers);
        if (m != null) {
          backend.put(k,
              staleAtMs: m.staleAtMs, lastModifiedMs: m.lastModifiedMs, etag: m.etag, bytes: bytes, preload: true);
        }
      } finally {
        _onWire.remove(t);
        wire.complete();
      }
    } on RequestAbortedException {
      // The map closed.
    } catch (_) {
      // Offline, DNS failure, connection reset, …: stop until back online
      // (the queue stays; this tile is tried again then).
      if (_disposed) return;
      _pausedUntilMs = _ms + TileCacheTuning.preloadOfflineRetry.inMilliseconds;
      final i = _queue.indexOf(t);
      if (i >= 0 && i < _queueAt) _queueAt = i; // back in line
    }
  }

  /// The cap guard, asked before the first request of a view and every
  /// [TileCacheTuning.preloadGuardEvery] requests after it.
  Future<bool> _roomOk() async {
    if (_roomBlocked) return false;
    if (_sinceRoomCheck < TileCacheTuning.preloadGuardEvery) {
      _sinceRoomCheck++;
      return true;
    }
    final check = _roomCheck ??= backend.preloadRoom(TileCacheTuning.preloadGuardBytes);
    bool ok;
    try {
      ok = await check;
    } catch (_) {
      ok = false;
    }
    if (identical(_roomCheck, check)) {
      _roomCheck = null;
      _sinceRoomCheck = 1;
      if (!ok) _roomBlocked = true;
    }
    return ok && !_roomBlocked;
  }

  void _visibleStarted(TileZxy t) {
    _visibleLoading++;
    _visibleKeys[t] = (_visibleKeys[t] ?? 0) + 1;
  }

  void _visibleDone(TileZxy t) {
    _visibleLoading--;
    final n = (_visibleKeys[t] ?? 1) - 1;
    if (n <= 0) {
      _visibleKeys.remove(t);
    } else {
      _visibleKeys[t] = n;
    }
    if (_visibleLoading == 0) {
      for (final c in _visibleIdle) {
        c.complete();
      }
      _visibleIdle.clear();
      _plan(); // a view that settled meanwhile
    }
    _pump();
  }

  Future<ui.Image?> _decodedForFallback(TileKey k, StoredTile t) async {
    final id = '${k.z}/${k.x}/${k.y}';
    final hit = _images.remove(id);
    if (hit != null) {
      _images[id] = hit; // most recent last
      return hit.clone();
    }
    try {
      final img = await _decode(t.bytes);
      if (_disposed) {
        img.dispose();
        return null;
      }
      _images[id] = img;
      while (_images.length > TileCacheTuning.fallbackImageCacheSize) {
        final first = _images.keys.first;
        _images.remove(first)!.dispose();
      }
      return img.clone();
    } catch (_) {
      return null;
    }
  }

  @override
  Future<void> dispose() async {
    if (!_disposed) {
      _disposed = true;
      _queue = const [];
      _viewTimer?.cancel();
      _viewTimer = null;
      for (final (t, c) in _slotWaits) {
        t.cancel();
        c.complete(); // the task sees _disposed and ends
      }
      _slotWaits.clear();
      for (final c in _visibleIdle) {
        c.complete();
      }
      _visibleIdle.clear();
      _lifecycle?.dispose();
      _lifecycle = null;
      for (final t in _interimTimers) {
        t.cancel();
      }
      _interimTimers.clear();
      _closed.complete();
      for (final i in _images.values) {
        i.dispose();
      }
      _images.clear();
      if (_ownClient) _client.close();
      backend.release();
    }
    super.dispose();
  }
}

/// A one-frame completer that tolerates being disposed before its image
/// arrives: flutter_map drops a tile that scrolled away (or a zoom step was
/// skipped) while it is still loading, which disposes the stream; Flutter's
/// [OneFrameImageStreamCompleter] then throws "Stream has been disposed" from
/// setImage (an uncaught StateError per dropped tile).  Here the late image
/// is released instead and a late error is dropped.
///
/// [showInterim] shows a stand-in image (a cached ancestor while the
/// download is slow) until the final one arrives; flutter_map's tile keeps
/// listening and shows each image it gets.
class TileImageStreamCompleter extends ImageStreamCompleter {
  bool _gone = false;
  bool _final = false;

  TileImageStreamCompleter(Future<ImageInfo> image, {InformationCollector? informationCollector}) {
    image.then<void>((info) {
      _final = true;
      if (_gone) {
        info.dispose();
        return;
      }
      setImage(info);
    }, onError: (Object error, StackTrace stack) {
      _final = true;
      if (_gone) return;
      reportError(
        context: ErrorDescription('resolving a map tile'),
        exception: error,
        stack: stack,
        informationCollector: informationCollector,
        silent: true,
      );
    });
  }

  /// Whether a stand-in may still be shown (not disposed, no final image).
  bool get wantsInterim => !_gone && !_final;

  /// Shows [info] until the final image (or error) arrives; takes ownership.
  void showInterim(ImageInfo info) {
    if (!wantsInterim) {
      info.dispose();
      return;
    }
    setImage(info);
  }

  @override
  void onDisposed() {
    _gone = true;
    super.onDisposed();
  }
}

/// One tile of a [CachedTileProvider]; equal by URL (Flutter's image cache).
@immutable
class CachedTileImageProvider extends ImageProvider<CachedTileImageProvider> {
  final String url;
  final TileKey key;
  final CachedTileProvider provider;
  final Future<void>? abortTrigger;
  final int tileSize;
  final String Function(TileKey) urlFor;

  const CachedTileImageProvider({
    required this.url,
    required this.key,
    required this.provider,
    required this.abortTrigger,
    required this.tileSize,
    required this.urlFor,
  });

  @override
  Future<CachedTileImageProvider> obtainKey(ImageConfiguration configuration) => SynchronousFuture(this);

  @override
  ImageStreamCompleter loadImage(CachedTileImageProvider key, ImageDecoderCallback decode) {
    final sink = Completer<TileImageStreamCompleter>();
    final c = TileImageStreamCompleter(_load(sink.future), informationCollector: () => [DiagnosticsProperty('URL', url)]);
    sink.complete(c);
    return c;
  }

  void _evict() => scheduleMicrotask(() => PaintingBinding.instance.imageCache.evict(this));

  /// While the download is slow: the stale cached copy of this tile if it
  /// may be shown, else the cached-ancestor drawing; null when neither.
  Future<ui.Image?> _interimImage(TileCacheBackend backend) async {
    try {
      final t = await backend.get(key);
      if (t != null && staleTileUsable(key.source, t.staleAtMs, DateTime.now().millisecondsSinceEpoch)) {
        return await _decode(t.bytes);
      }
    } catch (_) {}
    return _fallbackImage(backend);
  }

  /// The cached-ancestor drawing of this tile, or null.
  Future<ui.Image?> _fallbackImage(TileCacheBackend backend) async {
    final p = provider;
    if (p._disposed) return null;
    final fb = (await backend.fallback(key, TileCacheTuning.ancestorLevels))
        .usableAt(key.source, DateTime.now().millisecondsSinceEpoch);
    if (p._disposed) return null;
    return renderFallbackImage(key, fb, decoded: p._decodedForFallback, tileSize: tileSize);
  }

  Future<ImageInfo> _load(Future<TileImageStreamCompleter> sink) async {
    final p = provider;
    final backend = p._backendFor(key.source);
    final zxy = (key.z, key.x, key.y);
    p._visibleStarted(zxy);
    // The same tile on the wire as a preload: wait for it (then it is
    // usually cached) instead of a second request.
    if (p._onWire[zxy] case final wire?) await wire;
    // A slow download: show the cached ancestor meanwhile.
    Timer? interim;
    if (!identical(backend, const _NoCache()) && !p._disposed) {
      final t = interim = Timer(p.pendingFallbackDelay, () async {
        p._interimTimers.remove(interim);
        final c = await sink;
        if (!c.wantsInterim) return;
        final img = await _interimImage(backend);
        if (img != null) c.showInterim(ImageInfo(image: img, debugLabel: '$url (fallback)'));
      });
      p._interimTimers.add(t);
      abortTrigger?.then((_) {
        t.cancel(); // the tile was dropped
        p._interimTimers.remove(t);
      });
    }
    try {
      var r = await resolveTileBytes(
          url: url, key: key, headers: p.headers, client: p._client, backend: backend, abortTrigger: abortTrigger);
      interim?.cancel();
      p._interimTimers.remove(interim);
      if (r != null && r.origin != TileOrigin.aborted) {
        try {
          final img = await _decode(r.bytes);
          if (r.origin == TileOrigin.stale) _evict(); // try the server again next time
          if (r.origin == TileOrigin.network || r.origin == TileOrigin.revalidated) p._online();
          return ImageInfo(image: img, debugLabel: url);
        } catch (_) {
          if (r.origin == TileOrigin.cache) {
            // Corrupt cached copy: fetch it again (and overwrite it).
            r = await resolveTileBytes(
                url: url,
                key: key,
                headers: p.headers,
                client: p._client,
                backend: backend,
                abortTrigger: abortTrigger,
                ignoreCache: true);
            if (r != null && r.origin == TileOrigin.network) {
              try {
                return ImageInfo(image: await _decode(r.bytes), debugLabel: url);
              } catch (_) {}
            }
          }
        }
      }
      _evict();
      if (r?.origin == TileOrigin.aborted) return ImageInfo(image: await _decode(TileProvider.transparentImage));
      // Missing: draw it from cached ancestors / children.
      final img = await _fallbackImage(backend);
      if (img != null) {
        return ImageInfo(image: img, debugLabel: '$url (fallback)');
      }
      throw NetworkImageLoadException(statusCode: 0, uri: Uri.parse(url));
    } finally {
      interim?.cancel();
      p._interimTimers.remove(interim);
      p._visibleDone(zxy);
    }
  }

  @override
  bool operator ==(Object other) => other is CachedTileImageProvider && other.url == url;

  @override
  int get hashCode => url.hashCode;
}
