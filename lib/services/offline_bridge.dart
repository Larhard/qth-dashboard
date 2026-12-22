/// Web planner offline mode (S22 part B): what the planner's "Make available
/// offline…" dialog needs from the browser. The web implementation
/// (`web_offline_web.dart`) talks to `window.qthOffline` (web/qth_offline.js);
/// off the web there is none ([webOfflineBridge] returns null); tests use a
/// fake. Pure Dart: no Flutter, no JS interop here.
library;

import 'dart:convert';

import '../models/web_offline_manifest.dart';

/// The browser's offline state, as `qthOffline.status()` reports it.
class OfflineStatus {
  /// A planner service worker is active (offline data was made available).
  final bool active;

  /// This page is served by it (false right after the first opt-in).
  final bool controlled;

  /// The active worker's build version.
  final String? version;

  /// Groups kept offline (the user's choice; [OfflineGroup.app] implied).
  final Set<OfflineGroup> groups;

  /// A download was started and has not finished (closed tab, crash).
  final bool pending;

  /// A newer build is installed and waits for "New version — reload".
  final bool updateReady;

  /// CanvasKit variant this browser loads (sizes count only that one).
  final String? variant;

  const OfflineStatus(
      {this.active = false,
      this.controlled = false,
      this.version,
      this.groups = const {},
      this.pending = false,
      this.updateReady = false,
      this.variant});

  static const none = OfflineStatus();

  /// Offline use works: a worker is active and its download completed.
  bool get ready => active && !pending;

  OfflineStatus copyWith({bool? updateReady}) => OfflineStatus(
      active: active,
      controlled: controlled,
      version: version,
      groups: groups,
      pending: pending,
      updateReady: updateReady ?? this.updateReady,
      variant: variant);

  static OfflineStatus parse(String json) {
    try {
      final m = jsonDecode(json);
      if (m is! Map) return none;
      final gs = m['groups'];
      return OfflineStatus(
        active: m['active'] == true,
        controlled: m['controlled'] == true,
        version: m['version'] is String ? m['version'] as String : null,
        groups: {
          if (gs is List)
            for (final g in gs)
              if (OfflineGroup.byName('$g') case final OfflineGroup x) x,
        },
        pending: m['pending'] == true,
        updateReady: m['updateReady'] == true,
        variant: m['variant'] is String ? m['variant'] as String : null,
      );
    } catch (_) {
      return none;
    }
  }
}

/// `navigator.storage.estimate()` in bytes.
class OfflineStorage {
  final int usage;
  final int quota;
  const OfflineStorage(this.usage, this.quota);
  int get free => quota > usage ? quota - usage : 0;

  static OfflineStorage? parse(String json) {
    if (json.isEmpty) return null;
    try {
      final m = jsonDecode(json);
      if (m is! Map || m['quota'] is! num) return null;
      return OfflineStorage((m['usage'] as num? ?? 0).toInt(), (m['quota'] as num).toInt());
    } catch (_) {
      return null;
    }
  }
}

/// The manifest the dialog works with: the installed build's (offline data
/// exists) or the server's (first opt-in).
class OfflineManifestInfo {
  final WebOfflineManifest manifest;
  final bool installed;
  const OfflineManifestInfo(this.manifest, {required this.installed});

  static OfflineManifestInfo? parse(String json) {
    try {
      final m = jsonDecode(json);
      if (m is! Map) return null;
      final man = WebOfflineManifest.tryParse(jsonEncode(m['manifest']));
      return man == null ? null : OfflineManifestInfo(man, installed: m['installed'] == true);
    } catch (_) {
      return null;
    }
  }
}

enum OfflineSyncOutcome { ok, cancelled, stale, error }

class OfflineSyncResult {
  final OfflineSyncOutcome outcome;
  final String message;
  const OfflineSyncResult(this.outcome, [this.message = '']);

  /// `qthOffline.sync()`'s answer: 'ok' | 'cancelled' | 'stale: …' | 'error: …'.
  static OfflineSyncResult parse(String s) {
    if (s == 'ok') return const OfflineSyncResult(OfflineSyncOutcome.ok);
    if (s == 'cancelled') return const OfflineSyncResult(OfflineSyncOutcome.cancelled);
    if (s.startsWith('stale: ')) return OfflineSyncResult(OfflineSyncOutcome.stale, s.substring(7));
    if (s.startsWith('error: ')) return OfflineSyncResult(OfflineSyncOutcome.error, s.substring(7));
    return OfflineSyncResult(OfflineSyncOutcome.error, s);
  }
}

abstract class OfflineBridge {
  /// Null when offline mode can be used here, else why not (no https,
  /// private window, localhost without ?offline-dev=1, …).
  String? get unsupportedReason;

  Future<OfflineStatus> status();

  /// Throws with a readable message when the server has no manifest.
  Future<OfflineManifestInfo> manifest();

  Future<OfflineStorage?> estimate();
  Future<bool> persisted();

  /// Asks for persistent storage (Firefox asks the user; Chrome decides on
  /// its own; Safari mostly refuses).
  Future<bool> persist();

  /// Downloads [groups] (app implied) and turns the service worker on.
  /// [onProgress] gets bytes done / total.
  Future<OfflineSyncResult> sync(Set<OfflineGroup> groups, void Function(int done, int total) onProgress);

  void cancel();

  /// Unregisters the worker and deletes every offline cache.
  Future<void> remove();

  /// [cb] runs when a newer build is installed and waiting.
  void onUpdateReady(void Function() cb);

  /// Switches to the waiting build and reloads the page.
  Future<void> applyUpdate();
}
