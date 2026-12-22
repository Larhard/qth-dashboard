import 'package:flutter/material.dart';

import '../config/tuning.dart';
import '../models/map_catalog.dart';
import '../models/poi_category.dart';
import '../services/map_download_service.dart';
import '../services/poi_pack_updater.dart';
import '../services/reference_service.dart';
import '../theme/palette.dart';

/// Settings → Reference data → Playgrounds: the data date in use and an
/// explicit "Update" (network only on that tap): fetches the offline-map
/// catalogue, and installs a newer copy of the built-in world pack and of
/// every installed pack through the verified, resumable POI-pack download
/// ([PoiPackUpdater] → [MapDownloadService.startPoiPack]); otherwise reports
/// "Up to date (data …)". [onOpenPoiPacks] opens Offline maps → POI packs
/// (other regions). No background checks.
class PlaygroundDataTile extends StatefulWidget {
  final bool dayMode;
  final VoidCallback onOpenPoiPacks;

  /// Test seams (default: the app's singletons).
  final MapDownloadService? downloads;
  final PoiPackRegistry? packs;

  /// Row count shown in the subtitle (default: [ReferenceService.info]).
  final int? Function()? count;

  const PlaygroundDataTile(
      {super.key, required this.dayMode, required this.onOpenPoiPacks, this.downloads, this.packs, this.count});

  @override
  State<PlaygroundDataTile> createState() => _PlaygroundDataTileState();
}

class _PlaygroundDataTileState extends State<PlaygroundDataTile> {
  static const _cat = PoiCategory.playground;

  late final PoiPackUpdater _updater = PoiPackUpdater(downloads: widget.downloads, packs: widget.packs);
  bool _checking = false;
  bool _installing = false;

  Palette get _pal => Palette.of(widget.dayMode);
  MapDownloadService get _dl => _updater.downloads;
  PoiPackRegistry get _packs => _updater.packs;

  @override
  void initState() {
    super.initState();
    _packs.revision.addListener(_refresh);
  }

  @override
  void dispose() {
    _packs.revision.removeListener(_refresh);
    _dl.status.removeListener(_refresh);
    super.dispose();
  }

  void _refresh() {
    if (mounted) setState(() {});
  }

  static String _ymd(DateTime d) => d.toIso8601String().substring(0, 10);
  static String _n(int n) => n.toString().replaceAllMapped(RegExp(r'\B(?=(\d{3})+(?!\d))'), (_) => ',');

  String _subtitle() {
    final s = poiDataSummary(_cat, _packs);
    final count = widget.count != null ? widget.count!() : ReferenceService.instance.info(_cat)?.count;
    if (s.date == null) return 'No data — download a region in Offline maps';
    final parts = <String>[
      if (count != null && count > 0) '${_n(count)} places',
      '${s.updated ? 'updated' : 'built in'} ${_ymd(s.date!)}',
      if (s.extraPacks > 0) '+ ${s.extraPacks} pack${s.extraPacks == 1 ? '' : 's'}',
    ];
    return parts.join(' · ');
  }

  void _snack(ScaffoldMessengerState m, String msg) => m
    ..clearSnackBars()
    ..showSnackBar(SnackBar(
      content: Text(msg, style: TextStyle(color: _pal.textSecondary, fontSize: 13)),
      backgroundColor: _pal.snackBg,
      behavior: SnackBarBehavior.floating,
    ));

  Future<bool> _confirm(PoiPackUpdatePlan plan) async {
    if (plan.bytes <= MapDownloadTuning.confirmAboveBytes) return true;
    final ok = await showDialog<bool>(
      context: context,
      builder: (d) => AlertDialog(
        backgroundColor: _pal.sheetBg,
        title: Text('Download ${formatMapBytes(plan.bytes)}?', style: TextStyle(color: _pal.textPrimary)),
        content: Text('Newer playground data: ${plan.updates.map((e) => e.name).join(', ')}.\n\nWi-Fi recommended.',
            style: TextStyle(color: _pal.textSecondary)),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(d, false), child: Text('Cancel', style: TextStyle(color: _pal.textDim))),
          TextButton(
              onPressed: () => Navigator.pop(d, true),
              child: Text('Download', style: TextStyle(color: _pal.textPrimary))),
        ],
      ),
    );
    return ok == true;
  }

  Future<void> _update() async {
    // Captured first: the result still shows if the user left Settings.
    final messenger = ScaffoldMessenger.of(context);
    setState(() => _checking = true);
    PoiPackUpdatePlan plan;
    try {
      plan = await _updater.check(_cat);
    } on MapDownloadException catch (e) {
      _snack(messenger, 'Playgrounds: ${e.message}');
      return;
    } finally {
      if (mounted) setState(() => _checking = false);
    }
    final date = poiDataSummary(_cat, _packs).date;
    final dataText = date == null ? '' : ' (data ${_ymd(date)})';
    if (plan.upToDate) {
      _snack(
          messenger,
          plan.listed == 0
              ? 'Playgrounds: the catalogue has no update for the data on this phone$dataText.'
              : 'Playgrounds: up to date$dataText.');
      return;
    }
    if (!mounted || !await _confirm(plan) || !mounted) return;
    setState(() => _installing = true);
    _dl.status.addListener(_refresh);
    try {
      final done = await _updater.install(plan);
      if (done.length < plan.updates.length) {
        _snack(messenger, 'Playgrounds: download paused — resume it in Offline maps.');
      } else {
        final d = poiDataSummary(_cat, _packs).date;
        _snack(messenger, 'Playgrounds updated${d == null ? '' : ' (data ${_ymd(d)})'}.');
      }
    } on MapDownloadException catch (e) {
      _snack(messenger, 'Playgrounds: ${e.message}');
    } finally {
      _dl.status.removeListener(_refresh);
      if (mounted) setState(() => _installing = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final busy = _checking || _installing;
    final s = _dl.status.value;
    // Only the playground pack's own progress (other queued downloads may run first).
    final fraction = _installing && s.job?.kind == JobKind.poi ? s.fraction : null;
    return ListTile(
      key: const ValueKey('playgroundDataTile'),
      leading: Container(
        width: 12,
        height: 12,
        decoration: BoxDecoration(color: _pal.poi(_cat), shape: BoxShape.circle),
      ),
      title: Text(_cat.label, style: TextStyle(color: _pal.textPrimary)),
      subtitle: busy
          ? Padding(
              padding: const EdgeInsets.only(top: 6),
              child: LinearProgressIndicator(value: fraction, color: _pal.poi(_cat), backgroundColor: _pal.divider),
            )
          : Text(_subtitle(), style: TextStyle(fontSize: 12, color: _pal.textDim)),
      trailing: Row(mainAxisSize: MainAxisSize.min, children: [
        IconButton(
          key: const ValueKey('playgroundOtherRegions'),
          tooltip: 'Other regions (Offline maps → POI packs)',
          icon: Icon(Icons.public, color: _pal.textDim),
          onPressed: widget.onOpenPoiPacks,
        ),
        IconButton(
          key: const ValueKey('playgroundUpdate'),
          tooltip: 'Update via network',
          icon: Icon(Icons.cloud_download_outlined, color: busy ? _pal.textFaint : _pal.textSecondary),
          onPressed: busy ? null : _update,
        ),
      ]),
    );
  }
}
