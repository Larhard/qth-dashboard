/// Web planner: [OfflineBridge] over `window.qthOffline` (web/qth_offline.js,
/// loaded by index.html). All the caching logic lives in that script and in
/// the service worker (web/qth_sw.js); this file only forwards calls and
/// decodes their JSON answers. When the script is missing (e.g. a page
/// without it) offline mode reports itself unavailable.
library;

import 'dart:js_interop';
import 'dart:js_interop_unsafe';

import '../models/web_offline_manifest.dart';
import 'offline_bridge.dart';

/// `window.qthOffline`, or null when the script is not loaded.
_QthOffline? get _api {
  final o = globalContext['qthOffline'];
  return o == null ? null : _QthOffline(o as JSObject);
}

/// Thin typed wrapper (the SDK floor predates extension types).
class _QthOffline {
  final JSObject o;
  _QthOffline(this.o);

  T _call<T extends JSAny?>(String m, [JSAny? a, JSAny? b]) => o.callMethod<T>(m.toJS, a, b);

  JSString supported() => _call<JSString>('supported');
  JSPromise<JSString> status() => _call<JSPromise<JSString>>('status');
  JSPromise<JSString> manifest() => _call<JSPromise<JSString>>('manifest');
  JSPromise<JSString> estimate() => _call<JSPromise<JSString>>('estimate');
  JSPromise<JSBoolean> persisted() => _call<JSPromise<JSBoolean>>('persisted');
  JSPromise<JSBoolean> persist() => _call<JSPromise<JSBoolean>>('persist');
  JSPromise<JSString> sync(JSString groups, JSFunction progress) => _call<JSPromise<JSString>>('sync', groups, progress);
  void cancel() => _call<JSAny?>('cancel');
  JSPromise<JSString> remove() => _call<JSPromise<JSString>>('remove');
  void onUpdate(JSFunction cb) => _call<JSAny?>('onUpdate', cb);
  JSPromise<JSAny?> applyUpdate() => _call<JSPromise<JSAny?>>('applyUpdate');
}

OfflineBridge? webOfflineBridge() => _WebOfflineBridge();

class _WebOfflineBridge implements OfflineBridge {
  @override
  String? get unsupportedReason {
    final a = _api;
    if (a == null) return 'the offline script (qth_offline.js) is not loaded';
    try {
      final why = a.supported().toDart;
      return why.isEmpty ? null : why;
    } catch (e) {
      return '$e';
    }
  }

  _QthOffline get _a => _api!;

  @override
  Future<OfflineStatus> status() async {
    if (unsupportedReason != null) return OfflineStatus.none;
    try {
      return OfflineStatus.parse((await _a.status().toDart).toDart);
    } catch (_) {
      return OfflineStatus.none;
    }
  }

  @override
  Future<OfflineManifestInfo> manifest() async {
    final String s;
    try {
      s = (await _a.manifest().toDart).toDart;
    } catch (e) {
      throw StateError(_jsMessage(e));
    }
    final m = OfflineManifestInfo.parse(s);
    if (m == null) throw StateError('offline_manifest.json is not readable');
    return m;
  }

  @override
  Future<OfflineStorage?> estimate() async {
    try {
      return OfflineStorage.parse((await _a.estimate().toDart).toDart);
    } catch (_) {
      return null;
    }
  }

  @override
  Future<bool> persisted() async {
    try {
      return (await _a.persisted().toDart).toDart;
    } catch (_) {
      return false;
    }
  }

  @override
  Future<bool> persist() async {
    try {
      return (await _a.persist().toDart).toDart;
    } catch (_) {
      return false;
    }
  }

  @override
  Future<OfflineSyncResult> sync(Set<OfflineGroup> groups, void Function(int done, int total) onProgress) async {
    final names = [for (final g in OfflineGroup.values) if (groups.contains(g)) g.name];
    void progress(JSNumber done, JSNumber total) => onProgress(done.toDartInt, total.toDartInt);
    try {
      final r = await _a.sync('[${names.map((n) => '"$n"').join(',')}]'.toJS, progress.toJS).toDart;
      return OfflineSyncResult.parse(r.toDart);
    } catch (e) {
      return OfflineSyncResult(OfflineSyncOutcome.error, _jsMessage(e));
    }
  }

  @override
  void cancel() => _api?.cancel();

  @override
  Future<void> remove() async {
    await _a.remove().toDart;
  }

  @override
  void onUpdateReady(void Function() cb) {
    final a = _api;
    if (a == null || unsupportedReason != null) return;
    a.onUpdate(cb.toJS);
  }

  @override
  Future<void> applyUpdate() async {
    await _a.applyUpdate().toDart;
  }

  static String _jsMessage(Object e) => '$e'.replaceFirst(RegExp(r'^(Error|TypeError|StateError|Bad state): '), '');
}
