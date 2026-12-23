/// Web planner: big data assets served from the browser's Cache Storage.
///
/// A page refresh used to fetch every shown list again (SOTA 14.6 MB, POTA
/// 7.8 MB, …): from the HTTP cache at best (one 304 round trip per file),
/// in full where the server or browser didn't cache. The reference-table
/// cache ([WebTableCache]) can't help on its own: its binary index points
/// into the file's bytes, so the file was needed anyway.
///
/// Now: the build's `offline_manifest.json` (written by
/// tool/web_offline_manifest.dart at deploy; one conditional request per page
/// load) gives each file's size and SHA-256. A data asset listed there is
/// read from Cache Storage entry `qth-data/<sha256>` when present; otherwise
/// it is fetched as before and stored (size checked). A deploy that changes a
/// file changes its SHA, so the new bytes are fetched once; entries no
/// longer in the manifest are deleted. Without a manifest (local dev
/// builds), without Cache Storage (no secure context), or while the offline
/// mode's service worker controls the page (it already serves these files
/// from its own cache), everything goes to [rootBundle] as before.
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

/// SHA-256 (hex) of asset [key] in this build per `offline_manifest.json`,
/// or null when unknown.
Future<String?> dataAssetSha(String key) async => (await _store._manifest())?['assets/$key']?.sha;

class _WebDataBundle extends CachingAssetBundle {
  @override
  Future<ByteData> load(String key) => _store.load(key);
}

final _store = _DataStore();

typedef _Entry = ({String sha, int size});

class _DataStore {
  Future<Map<String, _Entry>?>? _man;
  Future<web.Cache>? _cache;
  bool _pruneScheduled = false, _logged = false;
  int _hits = 0, _stored = 0;

  Future<Map<String, _Entry>?> _manifest() => _man ??= _fetchManifest();

  void _log(Object why) {
    if (_logged) return;
    _logged = true;
    debugPrint('[data assets] browser store off/failed, fetching instead: $why');
  }

  bool get _usable {
    if (!web.window.isSecureContext || !web.window.has('caches')) return false;
    // Offline mode: its service worker already answers from its own cache.
    final nav = web.window.navigator;
    if (nav.has('serviceWorker') && nav.serviceWorker.controller != null) return false;
    return true;
  }

  Future<Map<String, _Entry>?> _fetchManifest() async {
    try {
      if (!_usable) return null;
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
      _log(e);
      return null;
    }
  }

  Future<web.Cache> _open() => _cache ??= web.window.caches.open(DataAssetTuning.cacheName).toDart;

  static String _url(String sha) => '${DataAssetTuning.keyPath}$sha';

  Future<ByteData> load(String key) async {
    final e = (await _manifest())?['assets/$key'];
    if (e == null) return rootBundle.load(key);
    try {
      final hit = await (await _open()).match(_url(e.sha).toJS).toDart;
      if (hit != null) {
        final b = (await hit.arrayBuffer().toDart).toDart;
        if (b.lengthInBytes == e.size) {
          if (_hits++ == 0) debugPrint('[data assets] served from the browser store (no request): $key …');
          return b.asByteData();
        }
      }
    } catch (err) {
      _log(err);
    }
    final bd = await rootBundle.load(key);
    // Same size as listed: these are this build's bytes (a deploy between
    // the manifest and this fetch would show as another size or, rarely, be
    // dropped by the prune of the next load's manifest).
    if (bd.lengthInBytes == e.size) unawaited(_put(e.sha, bd));
    return bd;
  }

  Future<void> _put(String sha, ByteData bd) async {
    try {
      final view = bd.buffer.asUint8List(bd.offsetInBytes, bd.lengthInBytes);
      final blob = web.Blob(<JSAny>[view.toJS].toJS);
      await (await _open()).put(_url(sha).toJS, web.Response(blob)).toDart;
      _stored++;
      if (!_pruneScheduled) {
        _pruneScheduled = true;
        Timer(DataAssetTuning.pruneDelay, _prune);
      }
    } catch (e) {
      _log(e); // e.g. QuotaExceededError: that file just isn't kept
    }
  }

  /// Deletes entries whose SHA is not in this build's manifest (older
  /// deploys) and older cache versions.
  Future<void> _prune() async {
    try {
      final m = await _manifest();
      if (m == null) return;
      final live = {for (final e in m.values) e.sha};
      final cache = await _open();
      for (final req in (await cache.keys().toDart).toDart) {
        final url = req.url;
        final sha = url.substring(url.lastIndexOf('/') + 1);
        if (!live.contains(sha)) await cache.delete(req).toDart;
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
