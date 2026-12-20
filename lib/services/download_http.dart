import 'dart:async';
import 'dart:io';

import '../config/tuning.dart';

/// Minimal HTTP GET used by the offline-map downloaders (phone only, dart:io).
/// An interface so tests inject a fake server — no real network in tests.
abstract class DownloadHttp {
  /// GET [url]; with [rangeStart] > 0 asks for `Range: bytes=<rangeStart>-`.
  /// Redirects are followed. The caller must drain or [DownloadResponse.cancel]
  /// the body.
  Future<DownloadResponse> get(Uri url, {int rangeStart = 0});

  /// Releases sockets.
  void close();
}

class DownloadResponse {
  final int statusCode;

  /// Body length of THIS response (null = unknown / chunked).
  final int? contentLength;

  /// Raw `Content-Range` header, e.g. `bytes 100-999/1000`.
  final String? contentRange;
  final String? contentType;

  /// Raw `Retry-After` header (seconds or an HTTP date), sent with 429 / 503.
  final String? retryAfter;
  final Stream<List<int>> body;

  const DownloadResponse({
    required this.statusCode,
    required this.body,
    this.contentLength,
    this.contentRange,
    this.contentType,
    this.retryAfter,
  });

  /// [retryAfter] as a delay from [now] (null when absent or unparsable;
  /// never negative).
  Duration? retryAfterDelay([DateTime? now]) {
    final v = retryAfter?.trim();
    if (v == null || v.isEmpty) return null;
    final s = int.tryParse(v);
    if (s != null) return Duration(seconds: s < 0 ? 0 : s);
    try {
      final d = HttpDate.parse(v).difference(now ?? DateTime.now());
      return d.isNegative ? Duration.zero : d;
    } catch (_) {
      return null;
    }
  }

  /// Total size of the resource from `Content-Range` (`…/1000`), else null.
  int? get rangeTotal {
    final m = RegExp(r'/(\d+)\s*$').firstMatch(contentRange ?? '');
    return m == null ? null : int.parse(m[1]!);
  }

  /// First byte of the body from `Content-Range` (`bytes 100-…`), else null.
  int? get rangeStart {
    final m = RegExp(r'bytes\s+(\d+)-').firstMatch(contentRange ?? '');
    return m == null ? null : int.parse(m[1]!);
  }

  /// Drops the body without reading it (closes the connection).
  Future<void> cancel() async {
    try {
      await body.listen(null).cancel();
    } catch (_) {}
  }
}

/// dart:io implementation with the downloader's unique User-Agent and timeouts.
class IoDownloadHttp implements DownloadHttp {
  final HttpClient _client = HttpClient()
    ..userAgent = MapDownloadTuning.userAgent
    ..connectionTimeout = const Duration(seconds: MapDownloadTuning.connectTimeoutS)
    ..idleTimeout = const Duration(seconds: 15)
    ..autoUncompress = false;

  @override
  Future<DownloadResponse> get(Uri url, {int rangeStart = 0}) async {
    final req = await _client.getUrl(url);
    req.followRedirects = true;
    req.maxRedirects = 8;
    // Map files and tiles are already compressed; identity keeps Range offsets
    // meaningful.
    req.headers.set(HttpHeaders.acceptEncodingHeader, 'identity');
    if (rangeStart > 0) req.headers.set(HttpHeaders.rangeHeader, 'bytes=$rangeStart-');
    final res = await req.close();
    return DownloadResponse(
      statusCode: res.statusCode,
      contentLength: res.contentLength < 0 ? null : res.contentLength,
      contentRange: res.headers.value(HttpHeaders.contentRangeHeader),
      contentType: res.headers.contentType?.mimeType,
      retryAfter: res.headers.value(HttpHeaders.retryAfterHeader),
      // No bytes for idleTimeoutS → TimeoutException (the download pauses, resumable).
      body: res.timeout(const Duration(seconds: MapDownloadTuning.idleTimeoutS)),
    );
  }

  @override
  void close() => _client.close(force: true);
}
