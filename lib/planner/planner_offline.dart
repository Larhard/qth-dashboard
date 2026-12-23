/// Web planner offline mode (S22 part B): the "Make available offline…"
/// dialog, its state ([OfflineController]) and the small toolbar indicator
/// ("Offline ready" / "New version — reload"). The browser side is behind
/// [OfflineBridge] (web/qth_offline.js + web/qth_sw.js); docs/hosting.md §3.2.
library;

import 'dart:async';

import 'package:flutter/material.dart';

import '../config/tuning.dart';
import '../models/web_offline_manifest.dart';
import '../services/offline_bridge.dart';
import '../widgets/keyboard_nav.dart';
import '../theme/palette.dart';

/// Planner storage key of the last chosen groups (re-ticked next time).
const String offlineSelectionKey = 'planner_offline_groups';

class OfflineController extends ChangeNotifier {
  final OfflineBridge bridge;

  /// The last chosen groups (planner storage); null = never chosen.
  final List<String>? Function() readSelection;
  final void Function(List<String> groups) saveSelection;

  OfflineController({required this.bridge, required this.readSelection, required this.saveSelection}) {
    bridge.onUpdateReady(_onUpdate);
  }

  OfflineStatus status = OfflineStatus.none;
  OfflineManifestInfo? manifest;
  OfflineStorage? storage;
  bool persisted = false;
  Set<OfflineGroup> selection = {};

  bool loading = false;
  bool running = false;
  int done = 0, total = 0;

  /// Result of the last action, for the dialog ([messageIsError] → warning).
  String? message;
  bool messageIsError = false;

  /// Bumped when a new build is waiting (the screen shows a snack once).
  final ValueNotifier<int> updates = ValueNotifier(0);

  String? get unsupportedReason => bridge.unsupportedReason;
  bool _disposed = false;
  DateTime _lastPaint = DateTime.fromMillisecondsSinceEpoch(0);

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  void _onUpdate() {
    status = status.copyWith(updateReady: true);
    updates.value++;
    _notify();
  }

  /// Startup: only the cheap status (indicator); nothing when unsupported.
  Future<void> refreshStatus() async {
    if (unsupportedReason != null) return;
    final s = await bridge.status();
    status = status.updateReady && !s.updateReady ? s.copyWith(updateReady: true) : s;
    _notify();
  }

  /// Dialog open: status, manifest, storage estimate, persistence.
  Future<void> load() async {
    if (unsupportedReason != null) return;
    loading = true;
    message = null;
    _notify();
    try {
      await refreshStatus();
      final results = await Future.wait<Object?>([
        bridge.manifest().then<Object?>((m) => m, onError: (Object e) => e),
        bridge.estimate(),
        bridge.persisted(),
      ]);
      final m = results[0];
      if (m is OfflineManifestInfo) {
        manifest = m;
      } else {
        manifest = null;
        message = 'No offline data on this server: ${_why(m)}';
        messageIsError = true;
      }
      storage = results[1] as OfflineStorage?;
      persisted = results[2] as bool;
      selection = _initialSelection();
    } finally {
      loading = false;
      _notify();
    }
  }

  static String _why(Object? e) => '$e'.replaceFirst(RegExp(r'^(Bad state|StateError): '), '');

  Set<OfflineGroup> _initialSelection() {
    final Set<OfflineGroup> s;
    if (status.active && status.groups.isNotEmpty) {
      s = {...status.groups};
    } else {
      final saved = readSelection();
      s = saved == null
          ? {for (final g in OfflineGroup.values) if (g.defaultOn) g}
          : {for (final n in saved) if (OfflineGroup.byName(n) case final OfflineGroup g) g};
    }
    s.add(OfflineGroup.app);
    final m = manifest?.manifest;
    if (m != null) s.removeWhere((g) => m.countOf(g) == 0);
    return s;
  }

  /// Groups this build has (empty ones are not offered).
  List<OfflineGroup> get groups {
    final m = manifest?.manifest;
    if (m == null) return const [];
    return [for (final g in OfflineGroup.values) if (m.countOf(g) > 0) g];
  }

  int sizeOf(OfflineGroup g) => manifest?.manifest.sizeOf(g, variant: status.variant) ?? 0;

  /// Kept offline. While a download is unfinished ([OfflineStatus.pending]:
  /// a tab closed mid-way) the listed groups are what was asked for, not
  /// what is here — only the app shell (installed with the worker) counts.
  bool isHeld(OfflineGroup g) =>
      status.active && (g == OfflineGroup.app || (!status.pending && status.groups.contains(g)));

  int get selectedBytes => selection.fold(0, (a, g) => a + sizeOf(g));

  /// Roughly what the next download adds (groups not kept yet).
  int get newBytes => selection.where((g) => !isHeld(g)).fold(0, (a, g) => a + sizeOf(g));

  bool get canStart => manifest != null && !running && !loading && !status.updateReady;

  /// Nothing to do: everything selected is kept and nothing to drop.
  bool get upToDate =>
      status.ready && selection.every(isHeld) && status.groups.every((g) => selection.contains(g));

  void toggle(OfflineGroup g) {
    if (g == OfflineGroup.app || running) return;
    selection = {...selection};
    if (!selection.remove(g)) selection.add(g);
    _notify();
  }

  Future<void> start() async {
    if (!canStart) return;
    running = true;
    done = 0;
    total = selectedBytes;
    message = null;
    messageIsError = false;
    _notify();
    final names = [for (final g in OfflineGroup.values) if (selection.contains(g)) g.name];
    saveSelection(names);
    final before = status;
    if (!persisted) persisted = await bridge.persist();
    final r = await bridge.sync(selection, _progress);
    running = false;
    switch (r.outcome) {
      case OfflineSyncOutcome.ok:
        message = 'Ready: the planner and the chosen data open without a network in this browser.';
        messageIsError = false;
      case OfflineSyncOutcome.cancelled:
        message = 'Cancelled: nothing changed.';
        messageIsError = false;
      case OfflineSyncOutcome.stale:
        message = 'A newer version of the planner is on the server: reload the page, then try again. (${r.message})';
        messageIsError = true;
      case OfflineSyncOutcome.error:
        message = 'Download failed: ${r.message}';
        messageIsError = true;
    }
    await refreshStatus();
    // An earlier download had been interrupted (tab closed): the browser
    // kept only the groups that are complete (web/qth_offline.js rollback),
    // so "nothing changed" would not be true.
    if (r.outcome != OfflineSyncOutcome.ok && before.pending) {
      final kept = [for (final g in OfflineGroup.values) if (g != OfflineGroup.app && isHeld(g)) g.label];
      final what = status.pending
          ? 'it is still incomplete — download again to finish'
          : 'kept offline ${kept.isEmpty ? 'only the planner itself' : 'only what was complete: ${kept.join(', ')}'}';
      message = '${r.outcome == OfflineSyncOutcome.cancelled ? 'Cancelled.' : message} '
          'An earlier download had been interrupted; $what.';
    }
    storage = await bridge.estimate() ?? storage;
    _notify();
  }

  void _progress(int d, int t) {
    done = d;
    total = t;
    final now = DateTime.now();
    if (d >= t || now.difference(_lastPaint) >= WebOfflineTuning.progressRepaintInterval) {
      _lastPaint = now;
      _notify();
    }
  }

  void cancel() {
    if (running) bridge.cancel();
  }

  Future<void> remove() async {
    try {
      await bridge.remove();
      message = 'Offline data removed from this browser.';
      messageIsError = false;
    } catch (e) {
      message = 'Could not remove all offline data: $e';
      messageIsError = true;
    }
    status = OfflineStatus.none;
    storage = await bridge.estimate() ?? storage;
    _notify();
  }

  Future<void> applyUpdate() => bridge.applyUpdate();

  @override
  void dispose() {
    _disposed = true;
    updates.dispose();
    super.dispose();
  }
}

String formatMb(int bytes) {
  final mb = bytes / 1048576;
  if (mb >= 1024) return '${(mb / 1024).toStringAsFixed(1)} GB';
  return mb >= 10 ? '${mb.round()} MB' : '${mb.toStringAsFixed(1)} MB';
}

/// Opens the "Make available offline…" dialog.
///
/// A click beside it does not close it (barrierDismissible: false — that
/// also switches off Flutter's own Esc), so Esc is wired here: it closes the
/// dialog like "Close"; a download keeps running (reopen to see it).
Future<void> showOfflineDialog(BuildContext context, {required OfflineController controller, required bool dayMode}) {
  controller.load();
  return showDialog<void>(
    context: context,
    barrierDismissible: false,
    builder: (ctx) => Actions(
      actions: {
        DismissIntent: CallbackAction<DismissIntent>(onInvoke: (_) => Navigator.of(ctx).maybePop()),
      },
      // The dialog's keys (autofocused) sit inside the Actions, so Esc finds
      // them (the route's own scope is above).
      child: OfflineDialog(controller: controller, dayMode: dayMode),
    ),
  );
}

class OfflineDialog extends StatelessWidget {
  final OfflineController controller;
  final bool dayMode;
  const OfflineDialog({super.key, required this.controller, required this.dayMode});

  @override
  Widget build(BuildContext context) {
    final p = Palette.of(dayMode);
    return ListenableBuilder(
      listenable: controller,
      builder: (context, _) {
        final c = controller;
        final why = c.unsupportedReason;
        final body = <Widget>[];
        TextStyle small(Color col) => TextStyle(color: col, fontSize: 13);

        if (why != null) {
          body.add(Text('Offline mode is not available here: $why.', style: small(p.textSecondary)));
        } else if (c.loading && c.manifest == null) {
          body.add(const Padding(padding: EdgeInsets.all(16), child: Center(child: CircularProgressIndicator())));
        } else {
          body.add(Text(
              'Keeps the planner and the data you choose in this browser, so it opens without a network. '
              'Map tiles are not downloaded here: the online maps show offline only the areas you '
              'viewed (menu → Map tile cache…); elsewhere choose Tiles → Basemap only.',
              style: small(p.textSecondary)));
          if (c.status.updateReady) {
            body.add(Padding(
              padding: const EdgeInsets.only(top: 8),
              child: Text('A new version of the planner is ready: reload first.', style: small(p.amber)),
            ));
          }
          for (final g in c.groups) {
            body.add(CheckboxListTile(
              key: ValueKey('offline_group_${g.name}'),
              dense: true,
              contentPadding: EdgeInsets.zero,
              controlAffinity: ListTileControlAffinity.leading,
              activeColor: p.nav,
              checkColor: Colors.black,
              side: BorderSide(color: p.textSecondary),
              value: c.selection.contains(g),
              onChanged: g == OfflineGroup.app || c.running ? null : (_) => c.toggle(g),
              title: Text(g.label, style: TextStyle(color: p.textPrimary, fontSize: 14)),
              subtitle: Text(
                  '${formatMb(c.sizeOf(g))}${g == OfflineGroup.app ? ' · always included' : ''}'
                  '${c.isHeld(g) ? ' · kept offline' : ''}',
                  style: small(p.textDim)),
            ));
          }
          if (c.manifest != null) {
            final st = c.storage;
            body.add(Padding(
              padding: const EdgeInsets.only(top: 4),
              child: Text(
                'Selected: ${formatMb(c.selectedBytes)}'
                '${c.newBytes > 0 && c.status.active ? ' (${formatMb(c.newBytes)} new)' : ''}'
                '${st == null ? '' : ' · free for this site: ${formatMb(st.free)}'}',
                key: const ValueKey('offline_summary'),
                style: small(p.textPrimary),
              ),
            ));
            body.add(Padding(
              padding: const EdgeInsets.only(top: 4),
              child: Text(
                c.persisted
                    ? 'Storage is persistent: the browser keeps it until you remove it.'
                    : 'The browser may delete offline data when disk space runs low. Safari can delete it after '
                        '7 days without a visit; private windows lose it when closed.',
                key: const ValueKey('offline_persist_note'),
                style: small(p.textDim),
              ),
            ));
          }
          if (c.running) {
            final v = c.total > 0 ? (c.done / c.total).clamp(0.0, 1.0) : null;
            body.add(Padding(
              padding: const EdgeInsets.only(top: 12),
              child: LinearProgressIndicator(value: v, color: p.nav, backgroundColor: p.divider),
            ));
            body.add(Padding(
              padding: const EdgeInsets.only(top: 4),
              child: Text('${formatMb(c.done)} of ${formatMb(c.total)}',
                  key: const ValueKey('offline_progress'), style: small(p.textSecondary)),
            ));
          }
        }
        if (c.message != null) {
          body.add(Padding(
            padding: const EdgeInsets.only(top: 12),
            child: Text(c.message!,
                key: const ValueKey('offline_message'), style: small(c.messageIsError ? p.amber : p.textPrimary)),
          ));
        }

        final actions = <Widget>[
          if (why == null && (c.status.active || c.status.pending) && !c.running)
            TextButton(
              key: const ValueKey('offline_remove'),
              onPressed: () => _confirmRemove(context, p),
              child: keyLabel('x', 'Remove offline data', dayMode: dayMode),
            ),
          if (c.status.updateReady && !c.running)
            TextButton(
              key: const ValueKey('offline_reload'),
              onPressed: c.applyUpdate,
              child: keyLabel('r', 'Reload', dayMode: dayMode),
            ),
          if (c.running)
            TextButton(key: const ValueKey('offline_cancel'), onPressed: c.cancel, child: const Text('Cancel'))
          else
            TextButton(
                key: const ValueKey('offline_close'),
                onPressed: () => Navigator.of(context).pop(),
                child: const Text('Close')),
          if (why == null && c.manifest != null && !c.running)
            TextButton(
              key: const ValueKey('offline_start'),
              onPressed: c.canStart && !c.upToDate ? c.start : null,
              child: keyLabel('d', c.status.active ? 'Update offline data' : 'Download', dayMode: dayMode),
            ),
        ];
        final canStart = why == null && c.manifest != null && !c.running && c.canStart && !c.upToDate;

        // Keyboard: d download / update, x remove, r reload; j k / Tab move
        // (check boxes: Space), Esc closes.
        return DialogKeys(
          autofocus: true,
          keys: {
            const KeyChord.char('d'): canStart ? c.start : null,
            const KeyChord.char('x'):
                why == null && (c.status.active || c.status.pending) && !c.running ? () => _confirmRemove(context, p) : null,
            const KeyChord.char('r'): c.status.updateReady && !c.running ? c.applyUpdate : null,
          },
          child: AlertDialog(
            scrollable: true,
            title: const Text('Make available offline'),
            content: SizedBox(width: 460, child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: body)),
            actions: actions,
          ),
        );
      },
    );
  }

  Future<void> _confirmRemove(BuildContext context, Palette p) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Remove offline data?'),
        content: const Text('The planner will need a network again. Waypoints, activations and settings stay.'),
        actions: [
          TextButton(autofocus: true, onPressed: () => Navigator.of(ctx).pop(false), child: const Text('Keep')),
          TextButton(
              key: const ValueKey('offline_remove_confirm'),
              onPressed: () => Navigator.of(ctx).pop(true),
              child: const Text('Remove')),
        ],
      ),
    );
    if (ok == true) await controller.remove();
  }
}

/// Toolbar indicator: nothing until the user opted in; then a small "offline
/// ready" pin (opens the dialog), or "New version — reload" when a newer
/// build is waiting.
class OfflineIndicator extends StatelessWidget {
  final OfflineController controller;
  final bool dayMode;
  final VoidCallback onOpen;
  const OfflineIndicator({super.key, required this.controller, required this.dayMode, required this.onOpen});

  @override
  Widget build(BuildContext context) {
    final p = Palette.of(dayMode);
    return ListenableBuilder(
      listenable: controller,
      builder: (context, _) {
        final s = controller.status;
        if (s.updateReady) {
          return IconButton(
            key: const ValueKey('planner_offline_update'),
            tooltip: 'New version of the planner — reload',
            icon: Icon(Icons.system_update_alt, color: p.nav),
            onPressed: controller.applyUpdate,
          );
        }
        if (s.ready) {
          return IconButton(
            key: const ValueKey('planner_offline_ready'),
            tooltip: 'Offline ready — opens without a network in this browser',
            icon: Icon(Icons.offline_pin_outlined, color: p.textDim),
            onPressed: onOpen,
          );
        }
        return const SizedBox.shrink();
      },
    );
  }
}
