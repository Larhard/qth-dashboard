import 'dart:async';
import 'dart:io' show HttpException, SocketException;
import 'dart:math' as math;
import 'dart:typed_data';

import '../config/tuning.dart';
import '../models/map_catalog.dart' show MapBounds;
import 'download_http.dart';
import 'gugik_tiles.dart';
import 'mbtiles_writer.dart';

/// Inclusive XYZ tile range of one zoom level.
class TileRange {
  final int z, minX, maxX, minY, maxY;
  const TileRange(this.z, this.minX, this.maxX, this.minY, this.maxY);
  int get count => (maxX - minX + 1) * (maxY - minY + 1);

  @override
  String toString() => 'z$z x$minX–$maxX y$minY–$maxY';
}

int _lonToX(double lon, int z) {
  final n = 1 << z;
  return ((lon + 180) / 360 * n).floor().clamp(0, n - 1);
}

int _latToY(double lat, int z) {
  final n = 1 << z;
  final l = lat.clamp(-85.05112878, 85.05112878) * math.pi / 180;
  final y = (1 - math.log(math.tan(l) + 1 / math.cos(l)) / math.pi) / 2 * n;
  return y.floor().clamp(0, n - 1);
}

/// Tiles covering [b] at zoom [z] (XYZ, y = 0 at the north).
TileRange tileRangeFor(MapBounds b, int z) =>
    TileRange(z, _lonToX(b.west, z), _lonToX(b.east, z), _latToY(b.north, z), _latToY(b.south, z));

/// One range per zoom from [minZoom] to [maxZoom].
List<TileRange> tileRangesFor(MapBounds b, int minZoom, int maxZoom) =>
    [for (var z = minZoom; z <= maxZoom; z++) tileRangeFor(b, z)];

/// [area] clipped to the GUGiK imagery ([GugikOrtho.coverage]); null when
/// they don't overlap.
MapBounds? clipToOrthoCoverage(MapBounds area) {
  const c = GugikOrtho.coverage;
  final w = math.max(area.west, c.west), e = math.min(area.east, c.east);
  final s = math.max(area.south, c.south), n = math.min(area.north, c.north);
  if (w >= e || s >= n) return null;
  return MapBounds(w, s, e, n);
}

/// What an aerial download of an area will cost, shown BEFORE starting.
class OrthoPlan {
  final MapBounds bounds;
  final int minZoom, maxZoom;
  final List<TileRange> ranges;
  const OrthoPlan._(this.bounds, this.minZoom, this.maxZoom, this.ranges);

  /// Plans [area] (clipped to the imagery) for [minZoom]..[maxZoom]; maxZoom
  /// is clamped to [MapDownloadTuning.orthoMaxZoom]. Null when the area is
  /// outside Poland.
  static OrthoPlan? of(MapBounds area, {int minZoom = MapDownloadTuning.orthoMinZoom,
      int maxZoom = MapDownloadTuning.orthoMaxZoom}) {
    final b = clipToOrthoCoverage(area);
    if (b == null) return null;
    final hi = maxZoom.clamp(0, MapDownloadTuning.orthoMaxZoom);
    final lo = minZoom.clamp(0, hi);
    return OrthoPlan._(b, lo, hi, tileRangesFor(b, lo, hi));
  }

  int get tileCount => ranges.fold(0, (a, r) => a + r.count);
  int get estimatedBytes => tileCount * MapDownloadTuning.orthoAvgTileBytes;
  bool get overCap => tileCount > MapDownloadTuning.orthoMaxTiles;

  /// Deepest zoom ≤ [maxZoom] that stays under the cap (null: even [minZoom] is over).
  int? get maxZoomUnderCap {
    var total = 0;
    int? best;
    for (final r in ranges) {
      total += r.count;
      if (total > MapDownloadTuning.orthoMaxTiles) break;
      best = r.z;
    }
    return best;
  }

  /// All tiles, low zooms first.
  Iterable<(int, int, int)> tiles() sync* {
    for (final r in ranges) {
      for (var y = r.minY; y <= r.maxY; y++) {
        for (var x = r.minX; x <= r.maxX; x++) {
          yield (r.z, x, y);
        }
      }
    }
  }
}

bool _isJpeg(List<int> b) => b.length > 3 && b[0] == 0xFF && b[1] == 0xD8 && b[2] == 0xFF;

/// Thrown when a tile keeps failing; the download pauses (resumable).
class OrthoDownloadException implements Exception {
  final String message;
  const OrthoDownloadException(this.message);
  @override
  String toString() => message;
}

/// Back-off before retry [attempt] (1-based): base × 2^(attempt−1), capped.
/// A server's `Retry-After` ([retryAfter]) wins when longer, also capped.
Duration orthoBackoff(int attempt, {Duration? retryAfter}) {
  const cap = Duration(seconds: MapDownloadTuning.orthoBackoffMaxS);
  final exp = MapDownloadTuning.orthoBackoffBaseMs * (1 << (attempt - 1).clamp(0, 16));
  var d = Duration(milliseconds: exp);
  if (retryAfter != null && retryAfter > d) d = retryAfter;
  return d > cap ? cap : d;
}

/// The server asked us to slow down (HTTP 429 / 503).
class _Throttled implements Exception {
  final int status;
  final Duration? retryAfter;
  const _Throttled(this.status, this.retryAfter);
  @override
  String toString() => 'HTTP $status';
}

Future<void> _defaultSleep(Duration d) => Future<void>.delayed(d);

/// Downloads a [plan] into the MBTiles at [path] (created or resumed: tiles
/// already in the file are skipped). [OrthoPlan.overCap] plans are refused.
///
/// Usage terms (Geoportal.gov.pl / GUGiK ORTOFOTOMAPA WMTS), verified
/// 2026-12-19: the service's GetCapabilities declares AccessConstraints
/// "brak ograniczeń" (no restrictions); the Geoportal Regulamin §3 ust. 2
/// requires citing the source — hence [GugikOrtho.attribution] in the file's
/// metadata, shown on the map. No published rate limit, so we stay polite:
/// [MapDownloadTuning.orthoParallel] workers, each pausing
/// [MapDownloadTuning.orthoDelayMs] after a request, a per-job tile cap
/// ([MapDownloadTuning.orthoMaxTiles]), exponential back-off on failures and,
/// on HTTP 429 / 503, a pause of ALL workers honouring `Retry-After`
/// ([orthoBackoff]).
///
/// Answers that are not JPEG (the server sends an XML ExceptionReport outside
/// its coverage) are skipped, not stored; so is a 404. [onProgress] gets
/// (tiles handled, total, bytes received). [isCancelled] is checked between
/// tiles and during back-off. [sleep] is a test seam.
///
/// Returns the tiles stored by this run, the tiles skipped, and [inFile]: the
/// tiles now in the file (including those from earlier runs).
Future<({int stored, int skipped, int inFile})> downloadOrtho({
  required OrthoPlan plan,
  required String path,
  required DownloadHttp http,
  required void Function(int done, int total, int bytes) onProgress,
  required bool Function() isCancelled,
  int delayMs = MapDownloadTuning.orthoDelayMs,
  String Function(int z, int x, int y) urlOf = GugikOrtho.tileUrl,
  Future<void> Function(Duration) sleep = _defaultSleep,
}) async {
  if (plan.overCap) {
    throw OrthoDownloadException('Too many tiles (${plan.tileCount} > ${MapDownloadTuning.orthoMaxTiles}).');
  }
  final w = MbtilesWriter.open(path, batch: MapDownloadTuning.orthoBatch);
  var stored = 0, skipped = 0, done = 0, bytes = 0;
  try {
    w.writeMetadata(
      name: 'Aerial photo ${plan.bounds.south.toStringAsFixed(2)}N ${plan.bounds.west.toStringAsFixed(2)}E',
      format: 'jpg',
      bounds: plan.bounds,
      minZoom: plan.minZoom,
      maxZoom: plan.maxZoom,
      attribution: GugikOrtho.attribution,
      description: 'Orthophoto, zoom ${plan.minZoom}–${plan.maxZoom}',
    );
    final have = w.existing();
    final total = plan.tileCount;
    final it = plan.tiles().iterator;
    Object? failure;

    // Shared "nobody requests before this" (set by a 429 / 503) — every worker
    // honours it, so a throttled server gets a real pause, not the other worker.
    final clock = Stopwatch()..start();
    var notBeforeMs = 0;

    // Sleeps [d] in short slices so Pause / Cancel stay responsive.
    Future<void> wait(Duration d) async {
      var left = d.inMilliseconds;
      while (left > 0 && !isCancelled()) {
        final step = left > 500 ? 500 : left;
        await sleep(Duration(milliseconds: step));
        left -= step;
      }
    }

    Future<void> worker() async {
      while (failure == null && !isCancelled()) {
        if (!it.moveNext()) return; // single-threaded event loop: no race
        final (z, x, y) = it.current;
        if (have.contains('$z/$x/$y')) {
          done++;
          continue;
        }
        Uint8List? data;
        var errors = 0, throttles = 0;
        while (data == null) {
          final hold = notBeforeMs - clock.elapsedMilliseconds;
          if (hold > 0) await wait(Duration(milliseconds: hold));
          if (isCancelled() || failure != null) return;
          try {
            final res = await http.get(Uri.parse(urlOf(z, x, y)));
            final b = BytesBuilder(copy: false);
            await for (final c in res.body) {
              b.add(c);
            }
            if (res.statusCode == 404) break; // no tile here
            if (res.statusCode == 429 || res.statusCode == 503) {
              throw _Throttled(res.statusCode, res.retryAfterDelay());
            }
            if (res.statusCode != 200) throw HttpException('HTTP ${res.statusCode}');
            data = b.takeBytes();
            bytes += data.length;
            if (!_isJpeg(data)) {
              data = null;
              break; // outside the imagery
            }
          } on _Throttled catch (e) {
            if (++throttles >= MapDownloadTuning.orthoThrottleRetries) {
              failure = e;
              return;
            }
            final until = clock.elapsedMilliseconds + orthoBackoff(throttles, retryAfter: e.retryAfter).inMilliseconds;
            if (until > notBeforeMs) notBeforeMs = until;
            continue;
          } catch (e) {
            if (++errors >= MapDownloadTuning.orthoRetries) {
              failure = e;
              return;
            }
            await wait(orthoBackoff(errors));
            continue;
          }
          if (delayMs > 0) await sleep(Duration(milliseconds: delayMs));
        }
        if (data != null) {
          w.put(z, x, y, data);
          stored++;
        } else {
          skipped++;
        }
        done++;
        onProgress(done, total, bytes);
      }
    }

    await Future.wait([for (var i = 0; i < MapDownloadTuning.orthoParallel; i++) worker()]);
    final f = failure;
    if (f != null) {
      throw OrthoDownloadException(switch (f) {
        SocketException() || TimeoutException() => 'Network problem — check the connection and resume.',
        _Throttled(:final status) =>
          'The aerial photo server is busy (HTTP $status) — try again later with Resume.',
        _ => 'Download stopped: $f',
      });
    }
    onProgress(done, total, bytes);
    return (stored: stored, skipped: skipped, inFile: have.length + stored);
  } finally {
    w.close();
  }
}

/// Approximate visible area of a Web-Mercator map centred on [lat]/[lon] at
/// [zoom] in a [widthPx]×[heightPx] (logical px) view — used when only the
/// saved camera (`map_camera` = [lat, lon, zoom]) is known.
MapBounds boundsAround(double lat, double lon, double zoom, double widthPx, double heightPx) {
  final world = 256 * math.pow(2, zoom).toDouble();
  final cx = (lon + 180) / 360 * world;
  final l = lat.clamp(-85.05112878, 85.05112878) * math.pi / 180;
  final cy = (1 - math.log(math.tan(l) + 1 / math.cos(l)) / math.pi) / 2 * world;
  double lonAt(double x) => (x / world * 360 - 180).clamp(-180.0, 180.0);
  double latAt(double y) {
    final n = math.pi * (1 - 2 * (y / world).clamp(0.0, 1.0));
    return 180 / math.pi * math.atan((math.exp(n) - math.exp(-n)) / 2);
  }

  return MapBounds(lonAt(cx - widthPx / 2), latAt(cy + heightPx / 2), lonAt(cx + widthPx / 2), latAt(cy - heightPx / 2));
}
