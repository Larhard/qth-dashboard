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
/// Ancestor fetch ([TileCacheTuning.ancestorFetchHosts] only): every tile
/// shown — downloaded, from the cache, or drawn from a cached ancestor — has
/// its ancestors (all levels to z0) that are missing or stale fetched and
/// cached at low priority, so zooming out of any viewed area works offline:
/// only while no viewed tile is loading, at most
/// [TileCacheTuning.ancestorFetchConcurrency] at once and
/// [TileCacheTuning.ancestorFetchInterval] apart, deduplicated per map,
/// paused after a request fails without an answer (offline) until a viewed
/// tile downloads again (or [TileCacheTuning.ancestorFetchOfflineRetry]),
/// cancelled when the map closes.
library;

import 'dart:async';
import 'dart:collection';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/painting.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:http/http.dart';
import 'package:http/retry.dart';

import '../../config/tuning.dart';
import 'tile_cache_backend.dart';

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
  Future<TileFallback> fallback(TileKey key, int levels) async => const TileFallback();
  @override
  void put(TileKey key, {required int staleAtMs, int? lastModifiedMs, String? etag, Uint8List? bytes}) {}
}

/// Network tiles through a persistent cache; one per online source per map
/// (QthMap keeps it; the [TileLayer] disposes it).
class CachedTileProvider extends TileProvider {
  final TileCacheBackend backend;
  final Client _client;
  final bool _ownClient;

  /// Fetch missing ancestors of shown tiles; null = by host
  /// ([TileCacheTuning.ancestorFetchHosts]).
  final bool? ancestorFetch;

  /// Minimum time between two ancestor requests starting.
  final Duration ancestorInterval;

  /// See [TileCacheTuning.pendingFallbackDelay].
  final Duration pendingFallbackDelay;

  CachedTileProvider({
    required this.backend,
    Client? httpClient,
    this.ancestorFetch,
    this.ancestorInterval = TileCacheTuning.ancestorFetchInterval,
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

  // Ancestor fetch.
  int _visibleLoading = 0;
  int _ancestorActive = 0;
  final _ancestorQueue = Queue<(TileKey, String)>();
  final _ancestorSeen = <String>{};
  int _lastAncestorRequestMs = 0;

  /// Slow-download stand-in timers of loading tiles (cancelled on dispose).
  final _interimTimers = <Timer>{};
  Timer? _ancestorWait;

  /// Paused (offline) until this time (ms), or a viewed tile downloads.
  int _ancestorPausedUntilMs = 0;

  /// Ancestor requests made (tests).
  @visibleForTesting
  int ancestorRequests = 0;

  /// Ancestor fetching is paused after a failed request (tests).
  @visibleForTesting
  bool get ancestorFetchPaused => _ancestorPausedUntilMs > DateTime.now().millisecondsSinceEpoch;

  @override
  bool get supportsCancelLoading => true;

  @override
  ImageProvider getImageWithCancelLoadingSupport(
      TileCoordinates coordinates, TileLayer options, Future<void> cancelLoading) {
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

  bool _fetchAncestorsFor(String host) {
    if (!backend.cachesHost(host)) return false;
    if (ancestorFetch case final on?) return on;
    final h = host.toLowerCase();
    for (final a in TileCacheTuning.ancestorFetchHosts) {
      if (h == a || h.endsWith('.$a')) return true;
    }
    return false;
  }

  /// The cache for tiles of [host], or a network-only stand-in.
  TileCacheBackend _backendFor(String host) => backend.cachesHost(host) ? backend : const _NoCache();

  /// A viewed tile was downloaded: the network is there.
  void _online() => _ancestorPausedUntilMs = 0;

  /// Queues the ancestors of a shown tile [k] (all levels to z0). Each is
  /// queued once per map; a tile whose parent was already queued queues
  /// nothing (its other ancestors went with that parent).
  void _queueAncestors(TileKey k, String Function(TileKey) urlFor) {
    if (_disposed || !_fetchAncestorsFor(k.source)) return;
    if (_ancestorPausedUntilMs > DateTime.now().millisecondsSinceEpoch) return;
    for (var d = 1; d <= TileCacheTuning.ancestorLevels && k.z - d >= 0; d++) {
      final a = (source: k.source, z: k.z - d, x: k.x >> d, y: k.y >> d);
      if (!_ancestorSeen.add('${a.source}/${a.z}/${a.x}/${a.y}')) break; // its own ancestors were queued with it
      _ancestorQueue.add((a, urlFor(a)));
    }
    if (_ancestorSeen.length > 4096) _ancestorSeen.clear();
    _pumpAncestors();
  }

  void _pumpAncestors() {
    while (!_disposed &&
        _visibleLoading == 0 &&
        _ancestorWait == null &&
        _ancestorActive < TileCacheTuning.ancestorFetchConcurrency &&
        _ancestorQueue.isNotEmpty) {
      final now = DateTime.now().millisecondsSinceEpoch;
      final wait = _lastAncestorRequestMs + ancestorInterval.inMilliseconds - now;
      if (wait > 0) {
        // One-shot, only while ancestors are queued.
        _ancestorWait = Timer(Duration(milliseconds: wait), () {
          _ancestorWait = null;
          _pumpAncestors();
        });
        return;
      }
      // The slot is taken now (so concurrent starts respect the interval) and
      // given back if the ancestor turns out fresh (no request made).
      final prev = _lastAncestorRequestMs;
      _lastAncestorRequestMs = now;
      final (k, url) = _ancestorQueue.removeFirst();
      _ancestorActive++;
      _fetchAncestor(k, url, () {
        if (_lastAncestorRequestMs == now) _lastAncestorRequestMs = prev;
      }).whenComplete(() {
        _ancestorActive--;
        _pumpAncestors();
      });
    }
  }

  /// Fetches one ancestor unless it is cached and fresh. A failure without
  /// an answer (offline) pauses ancestor fetching and drops the queue.
  Future<void> _fetchAncestor(TileKey k, String url, void Function() noRequest) async {
    try {
      final staleAt = await backend.staleAt(k);
      if (_disposed || (staleAt != null && staleAt > DateTime.now().millisecondsSinceEpoch)) {
        noRequest(); // the throttle counts requests only
        return;
      }
      ancestorRequests++;
      final req = AbortableRequest('GET', Uri.parse(url), abortTrigger: _closed.future)..headers.addAll(headers);
      final resp = await _client.send(req);
      final bytes = await resp.stream.toBytes();
      if (_disposed || resp.statusCode != 200 || !looksLikeImage(bytes)) return;
      final m = _meta(resp.headers);
      if (m != null) {
        backend.put(k, staleAtMs: m.staleAtMs, lastModifiedMs: m.lastModifiedMs, etag: m.etag, bytes: bytes);
      }
    } on RequestAbortedException {
      // The map closed.
    } catch (_) {
      // Offline, DNS failure, connection reset, …: stop until back online.
      if (_disposed) return;
      _ancestorPausedUntilMs =
          DateTime.now().millisecondsSinceEpoch + TileCacheTuning.ancestorFetchOfflineRetry.inMilliseconds;
      _ancestorQueue.clear();
      _ancestorSeen.clear();
    }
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
      _ancestorQueue.clear();
      _ancestorWait?.cancel();
      _ancestorWait = null;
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
    p._visibleLoading++;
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
          p._queueAncestors(key, urlFor);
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
        p._queueAncestors(key, urlFor); // fills the levels between, when online
        return ImageInfo(image: img, debugLabel: '$url (fallback)');
      }
      throw NetworkImageLoadException(statusCode: 0, uri: Uri.parse(url));
    } finally {
      interim?.cancel();
      p._interimTimers.remove(interim);
      p._visibleLoading--;
      p._pumpAncestors();
    }
  }

  @override
  bool operator ==(Object other) => other is CachedTileImageProvider && other.url == url;

  @override
  int get hashCode => url.hashCode;
}
