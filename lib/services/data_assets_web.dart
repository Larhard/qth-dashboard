/// Web planner: big data assets served from the browser's Cache Storage.
///
/// A page refresh used to fetch every shown list again (SOTA 14.6 MB, POTA
/// 7.8 MB, …) and the POI sections waited for it. The reference-table cache
/// ([WebTableCache]) can't help on its own: its binary index points into the
/// file's bytes, so the file was needed anyway.
///
/// Now every data asset fetched once is kept in Cache Storage under its path
/// (`qth-data/<asset path>`, with its SHA-256 and size in headers) and the
/// next load is answered from there AT ONCE — no request, not even for the
/// manifest, also offline and also while the offline mode's service worker
/// controls the page. Then, in the background, the build's
/// `offline_manifest.json` (written by tool/web_offline_manifest.dart at
/// deploy) is compared: a file a deploy changed is downloaded (one at a time,
/// size checked) and replaces the stored copy, used from the next load on;
/// entries no longer in the manifest are deleted.
///
/// A file not stored yet is fetched as before and then stored, when the
/// manifest lists it with that size (local dev builds have no manifest:
/// nothing is stored). Files kept by the previous version of this store
/// (`qth-data-v1`, keyed by SHA) are taken over without a download.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:web/web.dart' as web;

import '../config/tuning.dart';
import '../models/web_offline_manifest.dart';

final AssetBundle _bundle = _WebDataBundle();

/// Bundle for the big data assets (see the library comment).
AssetBundle get dataBundle => _bundle;

/// SHA-256 (hex) of the bytes last served for asset [key] (the stored copy's,
/// which may be an older build's until the background update replaces it),
/// else of this build's file per `offline_manifest.json`, or null.
Future<String?> dataAssetSha(String key) async =>
    _store._served[key] ?? (await _store._manifest())?['assets/$key']?.sha;

class _WebDataBundle extends CachingAssetBundle {
  @override
  Future<ByteData> load(String key) => _store.load(key);
}

final _store = _DataStore();

typedef _Entry = ({String sha, int size});

const _shaHeader = 'x-qth-sha256';

class _DataStore {
  Future<Map<String, _Entry>?>? _man;
  Future<web.Cache>? _cache;
  bool _pruneScheduled = false, _logged = false;
  int _hits = 0, _stored = 0;

  /// Asset key → SHA-256 of the bytes served this visit.
  final Map<String, String> _served = {};

  /// Background updates run one after another (bandwidth, memory).
  Future<void> _updates = Future.value();

  Future<Map<String, _Entry>?> _manifest() => _man ??= _fetchManifest();

  void _log(Object why) {
    if (_logged) return;
    _logged = true;
    debugPrint('[data assets] browser store off/failed, fetching instead: $why');
  }

  bool get _usable => web.window.isSecureContext && web.window.has('caches');

  Future<Map<String, _Entry>?> _fetchManifest() async {
    try {
      final url = Uri.parse(web.document.baseURI).resolve(WebOfflineManifest.fileName).toString();
      final r = await web.window.fetch(url.toJS, web.RequestInit(cache: 'no-cache')).toDart;
      if (!r.ok) return null; // local dev build: no manifest
      final j = jsonDecode((await r.text().toDart).toDart) as Map;
      return {
        for (final f in (j['files'] as List).cast<Map>())
          if (f['path'] is String && f['sha256'] is String && f['size'] is num)
            f['path'] as String: (sha: (f['sha256'] as String).toLowerCase(), size: (f['size'] as num).toInt()),
      };
    } catch (e) {
      debugPrint('[data assets] no manifest (offline?): $e');
      return null;
    }
  }

  Future<web.Cache> _open() => _cache ??= web.window.caches.open(DataAssetTuning.cacheName).toDart;

  static String _url(String key) => '${DataAssetTuning.keyPath}assets/$key';

  Future<ByteData> load(String key) async {
    if (!_usable) return rootBundle.load(key);
    try {
      final hit = await (await _open()).match(_url(key).toJS).toDart;
      if (hit != null) {
        final sha = hit.headers.get(_shaHeader);
        final b = (await hit.arrayBuffer().toDart).toDart;
        if (sha != null && sha.isNotEmpty && b.lengthInBytes > 0) {
          _served[key] = sha;
          if (_hits++ == 0) debugPrint('[data assets] served from the browser store (no request): $key …');
          _updates = _updates.then((_) => _update(key, sha));
          return b.asByteData();
        }
      }
      final legacy = await _fromLegacy(key);
      if (legacy != null) return legacy;
    } catch (err) {
      _log(err);
    }
    final bd = await rootBundle.load(key);
    unawaited(_storeIfListed(key, bd));
    return bd;
  }

  /// A file kept by `qth-data-v1` (keyed by this build's SHA): moved over.
  Future<ByteData?> _fromLegacy(String key) async {
    final e = (await _manifest())?['assets/$key'];
    if (e == null) return null;
    final c = await web.window.caches.open(DataAssetTuning.legacyCacheName).toDart;
    final hit = await c.match('${DataAssetTuning.keyPath}${e.sha}'.toJS).toDart;
    if (hit == null) return null;
    final b = (await hit.arrayBuffer().toDart).toDart;
    if (b.lengthInBytes != e.size) return null;
    final bd = b.asByteData();
    _served[key] = e.sha;
    unawaited(_put(key, e.sha, bd));
    return bd;
  }

  Future<void> _storeIfListed(String key, ByteData bd) async {
    final e = (await _manifest())?['assets/$key'];
    // Same size as listed: these are this build's bytes.
    if (e != null && bd.lengthInBytes == e.size) {
      _served[key] = e.sha;
      await _put(key, e.sha, bd);
    }
  }

  /// Background: replaces the stored copy of [key] when this build's file
  /// differs (served from the next load on).
  Future<void> _update(String key, String storedSha) async {
    try {
      final e = (await _manifest())?['assets/$key'];
      _schedulePrune();
      if (e == null || e.sha == storedSha) return;
      final bd = await rootBundle.load(key);
      if (bd.lengthInBytes != e.size) return; // another deploy meanwhile
      await _put(key, e.sha, bd);
      debugPrint('[data assets] $key updated in the background (used from the next load)');
    } catch (err) {
      debugPrint('[data assets] background update of $key failed: $err');
    }
  }

  Future<void> _put(String key, String sha, ByteData bd) async {
    try {
      final view = bd.buffer.asUint8List(bd.offsetInBytes, bd.lengthInBytes);
      final blob = web.Blob(<JSAny>[view.toJS].toJS);
      final headers = web.Headers()..set(_shaHeader, sha);
      await (await _open()).put(_url(key).toJS, web.Response(blob, web.ResponseInit(headers: headers))).toDart;
      _stored++;
      _schedulePrune();
    } catch (e) {
      _log(e); // e.g. QuotaExceededError: that file just isn't kept
    }
  }

  void _schedulePrune() {
    if (_pruneScheduled) return;
    _pruneScheduled = true;
    Timer(DataAssetTuning.pruneDelay, _prune);
  }

  /// Deletes entries for files no longer in this build's manifest and older
  /// cache versions.
  Future<void> _prune() async {
    try {
      final m = await _manifest();
      if (m == null) return; // offline: keep everything
      final cache = await _open();
      final marker = '/${DataAssetTuning.keyPath}';
      for (final req in (await cache.keys().toDart).toDart) {
        final url = req.url;
        final i = url.indexOf(marker);
        if (i < 0 || !m.containsKey(url.substring(i + marker.length))) await cache.delete(req).toDart;
      }
      for (final name in (await web.window.caches.keys().toDart).toDart) {
        final n = name.toDart;
        if (n.startsWith(DataAssetTuning.cacheNamePrefix) && n != DataAssetTuning.cacheName) {
          await web.window.caches.delete(n).toDart;
        }
      }
      debugPrint('[data assets] stored $_stored file(s) this visit; pruned to this build');
    } catch (e) {
      _log(e);
    }
  }
}
