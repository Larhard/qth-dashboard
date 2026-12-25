import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../config/ref_sources.dart';
import '../map/tile_cache/tile_cache_settings_tile.dart';
import '../models/poi_category.dart';
import '../refdata/bandplan.dart' show BandplanConfig;
import '../services/bandplan_service.dart';
import '../services/live_position.dart';
import '../services/offline_map_service.dart';
import '../services/poi_service.dart';
import '../services/ref_updater.dart';
import '../services/reference_service.dart';
import '../theme/palette.dart';
import '../widgets/activation_filter_chip.dart';
import '../widgets/activation_transfer_section.dart';
import '../widgets/bandplan_screen.dart';
import '../widgets/driving_layout_tile.dart';
import '../widgets/in_zone_badge.dart' show InZoneAlertSwitchTile;
import '../widgets/playground_data_tile.dart';
import '../widgets/program_guide_screen.dart';
import 'offline_maps_screen.dart';

/// App settings, reached from the Waypoints screen menu (deliberately NOT from
/// the dashboard, so nothing here can be changed by an accidental touch while
/// driving).
///
/// • Nearby POI categories — which categories the dashboard cycles through.
///   With Playgrounds on: the shared "Private playgrounds" switch.
/// • Reference data — re-download amateur-radio reference lists from the
///   programs' official sources, and update the playground data from the
///   offline-map catalogue ([PlaygroundDataTile]); network only on a tap.
/// • Offline maps — entry to [OfflineMapsScreen] (installed maps, downloads, import),
///   and the online map cache's size / usage / clear ([OnlineTileCacheTile]).
/// • Programs — the program guides (activator / chaser checklists, read-only
///   here; [ProgramListScreen]).
/// • Bandplan — the band-plan reference and its settings (region, licence,
///   bands, modes; [BandplanScreen], [BandplanSettingsScreen]).
/// • Activations — import (ADIF log / backup), export backup, clear
///   ([ActivationTransferSection]).
class SettingsScreen extends StatefulWidget {
  final bool dayMode;
  const SettingsScreen({super.key, required this.dayMode});

  @override
  State<SettingsScreen> createState() => _SettingsScreenState();
}

class _SettingsScreenState extends State<SettingsScreen> {
  Palette get _pal => Palette.of(widget.dayMode);
  final _progress = <PoiCategory, double?>{}; // null = indeterminate
  final _busy = <PoiCategory>{};
  OfflineMapInfo? _map;

  @override
  void initState() {
    super.initState();
    ReferenceService.instance.revision.addListener(_refresh);
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    OfflineMapService.instance.ensureLoaded().then((m) {
      if (mounted) setState(() => _map = m);
    });
  }

  @override
  void dispose() {
    ReferenceService.instance.revision.removeListener(_refresh);
    super.dispose();
  }

  void _refresh() {
    if (mounted) setState(() {});
  }

  void _snack(String msg) => ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        content: Text(msg, style: TextStyle(color: _pal.textSecondary, fontSize: 13)),
        backgroundColor: _pal.snackBg,
        behavior: SnackBarBehavior.floating,
      ));

  String _status(PoiCategory c) {
    if (!c.isReference) {
      return PoiService.instance.hasData(c) ? 'Built in' : 'Not included in this version';
    }
    final info = ReferenceService.instance.info(c);
    if (info == null) {
      return refSources[c] == null ? 'No data source yet' : 'No data — tap Update below';
    }
    final d = info.date.toIso8601String().substring(0, 10);
    final origin = info.origin == RefOrigin.downloaded ? 'updated' : 'built in';
    return '${_n(info.count)} refs · $origin $d';
  }

  static String _n(int n) => n.toString().replaceAllMapped(RegExp(r'\B(?=(\d{3})+(?!\d))'), (_) => ',');

  Future<void> _update(PoiCategory c) async {
    setState(() {
      _busy.add(c);
      _progress[c] = null;
    });
    try {
      final count = await RefUpdater.update(c, onProgress: (got, total) {
        if (!mounted) return;
        setState(() => _progress[c] = total == null ? null : got / total);
      });
      _snack('${c.tag}: ${_n(count)} references installed');
    } catch (e) {
      _snack('${c.tag}: update failed — $e');
    } finally {
      if (mounted) {
        setState(() {
          _busy.remove(c);
          _progress.remove(c);
        });
      }
    }
  }

  Future<void> _updateAll() async {
    for (final c in PoiCategory.references.where(RefUpdater.canUpdate)) {
      if (!mounted) return;
      await _update(c);
    }
  }

  Future<void> _confirmUpdateAll() async {
    final mb = PoiCategory.references
            .where(RefUpdater.canUpdate)
            .fold<int>(0, (s, c) => s + refSources[c]!.approxBytes) ~/
        (1024 * 1024);
    final ok = await showDialog<bool>(
      context: context,
      builder: (d) => AlertDialog(
        backgroundColor: _pal.sheetBg,
        title: Text('Update all reference lists?', style: TextStyle(color: _pal.textPrimary)),
        content: Text('Downloads about $mb MB from the programs\' sites and GMA\'s '
            'map service. Wi-Fi recommended; HEMA takes a few minutes.', style: TextStyle(color: _pal.textSecondary)),
        actions: [
          TextButton(onPressed: () => Navigator.pop(d, false),
              child: Text('Cancel', style: TextStyle(color: _pal.textDim))),
          TextButton(onPressed: () => Navigator.pop(d, true),
              child: Text('Update', style: TextStyle(color: _pal.textPrimary))),
        ],
      ),
    );
    if (ok == true) _updateAll();
  }

  /// "Revert to built-in data" deletes the downloaded list: ask first.
  Future<void> _confirmRevert(PoiCategory c) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (d) => AlertDialog(
        backgroundColor: _pal.sheetBg,
        title: Text('Revert ${c.tag} to built-in data?', style: TextStyle(color: _pal.textPrimary)),
        content: Text('Deletes the downloaded ${c.label} list from the phone. The list built into the app '
            'is used again; Update downloads the current one again.', style: TextStyle(color: _pal.textSecondary)),
        actions: [
          TextButton(key: const ValueKey('revertCancel'), onPressed: () => Navigator.pop(d, false),
              child: Text('Keep', style: TextStyle(color: _pal.textSecondary))),
          TextButton(key: const ValueKey('revertConfirm'), onPressed: () => Navigator.pop(d, true),
              child: Text('Revert', style: TextStyle(color: _pal.textPrimary))),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    await ReferenceService.instance.deleteDownloaded(c);
    if (mounted) _snack('${c.tag}: reverted to built-in data');
  }

  Future<void> _openOfflineMaps({bool poiPacks = false}) async {
    await Navigator.push(context,
        MaterialPageRoute(builder: (_) => OfflineMapsScreen(dayMode: widget.dayMode, showPoiPacks: poiPacks)));
    final m = await OfflineMapService.instance.ensureLoaded();
    if (mounted) setState(() => _map = m);
  }

  Widget _offlineMapTile() {
    final m = _map;
    final n = OfflineMapService.instance.maps.length;
    return ListTile(
      leading: Icon(Icons.map_outlined, color: _pal.textSecondary),
      title: Text('Offline maps…', style: TextStyle(color: _pal.textPrimary)),
      subtitle: Text(
          m == null
              ? 'None installed — only the built-in world map is shown offline.'
              : 'Shown: ${m.name}${n > 1 ? ' · $n installed' : ''}',
          style: TextStyle(fontSize: 12, color: _pal.textDim, height: 1.35)),
      trailing: Icon(Icons.chevron_right, color: _pal.textDim),
      onTap: () => _openOfflineMaps(),
    );
  }

  Widget _section(String title, [String? hint]) => Padding(
        padding: const EdgeInsets.fromLTRB(16, 20, 16, 4),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text(title.toUpperCase(),
              style: TextStyle(fontSize: 11, color: _pal.textDim, letterSpacing: 2, fontWeight: FontWeight.w700)),
          if (hint != null)
            Padding(
              padding: const EdgeInsets.only(top: 4),
              // Hints use the dim role (≥4.5:1 by day); faint is for disabled items.
              child: Text(hint, style: TextStyle(fontSize: 12, color: _pal.textDim, height: 1.35)),
            ),
        ]),
      );

  Widget _dot(PoiCategory c) => Container(
        width: 12, height: 12,
        decoration: BoxDecoration(color: _pal.poi(c), shape: BoxShape.circle),
      );

  /// The dashboard's second POI row (default off), e.g. the nearest town for
  /// "where am I" plus the nearest POTA park as a possible detour.
  Widget _secondPoiTile() {
    final poi = PoiService.instance;
    final on = poi.secondEnabled;
    final cat = poi.secondOrNull;
    return SwitchListTile(
      key: const ValueKey('settingsSecondPoi'),
      secondary: Icon(Icons.playlist_add, color: _pal.textSecondary),
      title: Text('Second POI row', style: TextStyle(color: _pal.textPrimary)),
      subtitle: Text(
          'A smaller row under the first with the nearest point of another category, '
          'e.g. the nearest town plus the nearest POTA park. Long-press it to change '
          'its category.${!on ? '' : cat != null ? ' Now: ${cat.label}.' : ' Enable another category below to show it.'}',
          style: TextStyle(fontSize: 12, color: _pal.textDim, height: 1.35)),
      value: on,
      onChanged: (v) async {
        await poi.setSecondEnabled(v);
        if (mounted) setState(() {});
      },
      thumbColor: WidgetStateProperty.resolveWith(
          (s) => s.contains(WidgetState.selected) ? _pal.textPrimary : _pal.textFaint),
      trackColor: WidgetStateProperty.resolveWith(
          (s) => s.contains(WidgetState.selected) ? _pal.textSecondary.withValues(alpha: 0.5) : _pal.tileBg),
      trackOutlineColor: WidgetStateProperty.all(_pal.border),
    );
  }

  Widget _categoryTile(PoiCategory c) {
    final hasData = PoiService.instance.hasData(c);
    final on = PoiService.instance.isEnabled(c);
    return SwitchListTile(
      secondary: _dot(c),
      title: Text(c.label, style: TextStyle(color: hasData ? _pal.textPrimary : _pal.textFaint)),
      subtitle: Text(_status(c), style: TextStyle(fontSize: 12, color: _pal.textDim)),
      value: on,
      onChanged: (v) async {
        await PoiService.instance.setEnabled(c, v);
        setState(() {});
      },
      // Pin every state to the palette — Material's grey defaults would leak
      // non-red light in night mode.
      thumbColor: WidgetStateProperty.resolveWith(
          (s) => s.contains(WidgetState.selected) ? _pal.textPrimary : _pal.textFaint),
      trackColor: WidgetStateProperty.resolveWith(
          (s) => s.contains(WidgetState.selected) ? _pal.poi(c).withValues(alpha: 0.5) : _pal.tileBg),
      trackOutlineColor: WidgetStateProperty.all(_pal.border),
    );
  }

  Widget _updateTile(PoiCategory c) {
    final busy = _busy.contains(c);
    final info = ReferenceService.instance.info(c);
    final src = refSources[c]!;
    return ListTile(
      leading: _dot(c),
      title: Text(c.label, style: TextStyle(color: _pal.textPrimary)),
      subtitle: busy
          ? Padding(
              padding: const EdgeInsets.only(top: 6),
              child: LinearProgressIndicator(
                value: _progress[c],
                color: _pal.poi(c),
                backgroundColor: _pal.divider,
              ),
            )
          : Text('${_status(c)} · ~${(src.approxBytes / 1048576).toStringAsFixed(src.approxBytes < 2 << 20 ? 1 : 0)} MB',
              style: TextStyle(fontSize: 12, color: _pal.textDim)),
      trailing: busy
          ? null
          : Row(mainAxisSize: MainAxisSize.min, children: [
              if (info?.origin == RefOrigin.downloaded)
                IconButton(
                  tooltip: 'Revert to built-in data',
                  icon: Icon(Icons.restore, color: _pal.textDim),
                  onPressed: () => _confirmRevert(c),
                ),
              IconButton(
                tooltip: 'Update via network',
                icon: Icon(Icons.cloud_download_outlined, color: _pal.textSecondary),
                onPressed: _busy.isEmpty ? () => _update(c) : null,
              ),
            ]),
    );
  }

  @override
  Widget build(BuildContext context) {
    final places = PoiCategory.values.where((c) => !c.isReference);
    final ham = PoiCategory.references;
    return Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(
        backgroundColor: Colors.black,
        iconTheme: IconThemeData(color: _pal.textDim),
        title: Text('Settings',
            style: TextStyle(fontSize: 18, fontWeight: FontWeight.w600, color: _pal.textDim)),
      ),
      body: ListView(
        padding: const EdgeInsets.only(bottom: 32),
        children: [
          _section('Dashboard'),
          DrivingLayoutTile(dayMode: widget.dayMode),
          _secondPoiTile(),
          Divider(color: _pal.divider, height: 32),
          _section('Nearby POI categories',
              'The dashboard shows the nearest point of the current category. '
              'Long-press it to cycle through the categories enabled here; tap it to '
              'copy its coordinates. Categories without data are skipped. The second '
              'row (Dashboard above) cycles the same way, skipping the first row\'s.'),
          _section('Places'),
          for (final c in places) ...[
            _categoryTile(c),
            // Same persisted setting as the map / Nearby "Private" chip.
            if (c == PoiCategory.playground && PoiService.instance.isEnabled(c))
              RestrictedPlaygroundsSwitchTile(dayMode: widget.dayMode),
          ],
          _section('Amateur radio — on the air'),
          ...ham.map(_categoryTile),
          // In-zone entry alert (S24; default off).
          InZoneAlertSwitchTile(dayMode: widget.dayMode),
          Divider(color: _pal.divider, height: 32),
          _section('Programs',
              'Checklists per program: what to prepare, do on site, prove and send afterwards, '
              'for activators and chasers. Not the full rules.'),
          ListTile(
            key: const ValueKey('settingsProgramGuides'),
            leading: Icon(Icons.checklist, color: _pal.textSecondary),
            title: Text('Program guides…', style: TextStyle(color: _pal.textPrimary)),
            trailing: Icon(Icons.chevron_right, color: _pal.textDim),
            onTap: () => openProgramList(context, dayMode: widget.dayMode),
          ),
          Divider(color: _pal.divider, height: 32),
          _section('Bandplan',
              'Quick band-plan reference for portable operation: calling and QRP frequencies, '
              'a frequency lookup and the segments of each band, for your region, licence and modes.'),
          ListTile(
            key: const ValueKey('settingsBandplan'),
            leading: Icon(Icons.settings_input_antenna, color: _pal.textSecondary),
            title: Text('Bandplan…', style: TextStyle(color: _pal.textPrimary)),
            trailing: Icon(Icons.chevron_right, color: _pal.textDim),
            onTap: () {
              final pos = LivePosition.notifier.value;
              openBandplan(context, dayMode: widget.dayMode, lat: pos?.latitude, lon: pos?.longitude);
            },
          ),
          ValueListenableBuilder<BandplanConfig>(
            valueListenable: BandplanService.instance.config,
            builder: (context, c, _) => ListTile(
              key: const ValueKey('settingsBandplanSettings'),
              leading: Icon(Icons.tune, color: _pal.textSecondary),
              title: Text('Bandplan settings…', style: TextStyle(color: _pal.textPrimary)),
              subtitle: Text(bandplanSummary(c), style: TextStyle(fontSize: 12, color: _pal.textDim)),
              trailing: Icon(Icons.chevron_right, color: _pal.textDim),
              onTap: () {
                final pos = LivePosition.notifier.value;
                openBandplanSettings(context, dayMode: widget.dayMode, lat: pos?.latitude, lon: pos?.longitude);
              },
            ),
          ),
          Divider(color: _pal.divider, height: 32),
          _section('Reference data',
              'Each release includes the full world lists as of its build date. '
              'Update downloads the current lists from the programs\' official sites '
              '(network only when you tap Update). Wi-Fi recommended.'),
          ...ham.where(RefUpdater.canUpdate).map(_updateTile),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
            child: OutlinedButton.icon(
              onPressed: _busy.isEmpty ? _confirmUpdateAll : null,
              icon: Icon(Icons.sync, color: _pal.textSecondary),
              label: Text('Update all', style: TextStyle(color: _pal.textSecondary)),
              style: OutlinedButton.styleFrom(
                  side: BorderSide(color: _pal.border), overlayColor: _pal.rippleMuted),
            ),
          ),
          _section('Playgrounds',
              'Playgrounds worldwide are built into the app. Update checks the offline-map catalogue '
              'for newer data (network only when you tap Update).'),
          PlaygroundDataTile(dayMode: widget.dayMode, onOpenPoiPacks: () => _openOfflineMaps(poiPacks: true)),
          Divider(color: _pal.divider, height: 32),
          _section('Offline maps',
              'Detailed raster maps (MBTiles) under the waypoints and POIs: download from the '
              'catalogue, a link or the Polish aerial photo (network only when you tap Download), '
              'or import a file from the phone.'),
          _offlineMapTile(),
          OnlineTileCacheTile(dayMode: widget.dayMode),
          Divider(color: _pal.divider, height: 32),
          _section('Activations',
              'Dates you activated references (shown on the map and in the Nearby list). '
              'Import your ADIF log — only your own references (MY_SOTA_REF, MY_POTA_REF, '
              'MY_WWFF_REF, MY_IOTA, MY_SIG) are read — or a backup exported here or from the planner.'),
          ActivationTransferSection(dayMode: widget.dayMode),
        ],
      ),
    );
  }
}
