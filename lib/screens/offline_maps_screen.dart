import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:get_storage/get_storage.dart';

import '../config/tuning.dart';
import '../models/map_catalog.dart';
import '../models/poi_category.dart';
import '../refdata/poi_pack.dart';
import '../services/gugik_tiles.dart';
import '../services/map_download_service.dart';
import '../services/offline_map_service.dart';
import '../services/ortho_downloader.dart';
import '../services/poi_pack_updater.dart';
import '../services/reference_service.dart';
import '../theme/palette.dart';

export '../services/poi_pack_updater.dart' show poiPackStateFor, poiPackCoveredByWorld;

/// Offline maps (phone): installed maps, the download in progress, the
/// catalogue (map regions and POI packs), download from a link, the Polish
/// aerial photo of an area, and import from a file. Reached from Settings and from the map's layer menu
/// (which passes the visible area as [viewBounds]).
///
/// Network only on an explicit tap (Refresh catalogue / Download / Resume).
/// Big downloads ask first ("Download 812 MB? Wi-Fi recommended").
class OfflineMapsScreen extends StatefulWidget {
  final bool dayMode;

  /// Area for the aerial download (the map's visible bounds); null → derived
  /// from the map's last saved camera.
  final MapBounds? viewBounds;

  /// Test seams.
  final MapDownloadService? downloads;
  final OfflineMapService? maps;
  final PoiPackRegistry? packs;

  /// Opens scrolled to the "POI packs" section (Settings → Playgrounds →
  /// other regions).
  final bool showPoiPacks;

  const OfflineMapsScreen(
      {super.key,
      required this.dayMode,
      this.viewBounds,
      this.downloads,
      this.maps,
      this.packs,
      this.showPoiPacks = false});

  @override
  State<OfflineMapsScreen> createState() => _OfflineMapsScreenState();
}

class _OfflineMapsScreenState extends State<OfflineMapsScreen> {
  Palette get _pal => Palette.of(widget.dayMode);
  MapDownloadService get _dl => widget.downloads ?? MapDownloadService.instance;
  OfflineMapService get _svc => widget.maps ?? OfflineMapService.instance;
  PoiPackRegistry get _packs => widget.packs ?? ReferenceService.instance;

  MapCatalog? _catalog;
  bool _catalogBusy = false;
  String? _catalogError;
  bool _importBusy = false;
  MapBounds? _area;
  int _orthoMaxZoom = MapDownloadTuning.orthoMaxZoom;
  final _scroll = ScrollController();
  final _poiPacksKey = GlobalKey();

  @override
  void initState() {
    super.initState();
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    _dl.restore();
    _dl.status.addListener(_refresh);
    _svc.revision.addListener(_refresh);
    _packs.revision.addListener(_refresh);
    _svc.ensureLoaded().then((_) => _refresh());
    _catalog = _dl.cachedCatalog;
    _area = widget.viewBounds;
    if (widget.showPoiPacks) WidgetsBinding.instance.addPostFrameCallback((_) => _scrollToPoiPacks());
  }

  /// Scrolls the (lazily built) list until the "POI packs" header exists,
  /// then brings it to the top. Bounded: one viewport per frame.
  Future<void> _scrollToPoiPacks() async {
    for (var i = 0; i < 20 && mounted; i++) {
      final ctx = _poiPacksKey.currentContext;
      if (ctx != null) {
        await Scrollable.ensureVisible(ctx);
        return;
      }
      if (!_scroll.hasClients) return;
      final pos = _scroll.position;
      if (pos.pixels >= pos.maxScrollExtent) return;
      _scroll.jumpTo((pos.pixels + pos.viewportDimension).clamp(0.0, pos.maxScrollExtent));
      await WidgetsBinding.instance.endOfFrame;
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _area ??= _areaFromSavedCamera();
  }

  @override
  void dispose() {
    _dl.status.removeListener(_refresh);
    _svc.revision.removeListener(_refresh);
    _packs.revision.removeListener(_refresh);
    _scroll.dispose();
    super.dispose();
  }

  void _refresh() {
    if (mounted) setState(() {});
  }

  /// The map's last view (`map_camera`), sized like this screen's body.
  MapBounds? _areaFromSavedCamera() {
    final cam = GetStorage().read<List>('map_camera');
    if (cam == null || cam.length != 3 || !cam.every((e) => e is num)) return null;
    final size = MediaQuery.sizeOf(context);
    return boundsAround((cam[0] as num).toDouble(), (cam[1] as num).toDouble(), (cam[2] as num).toDouble(),
        size.width, size.height - 140);
  }

  void _snack(String msg) => _snackTo(ScaffoldMessenger.of(context), msg);

  /// Shows [msg] on [m] — captured BEFORE a long await, so the outcome of a
  /// download still shows (on the previous screen) after the user left this one.
  void _snackTo(ScaffoldMessengerState m, String msg) => m
    ..clearSnackBars()
    ..showSnackBar(SnackBar(
      content: Text(msg, style: TextStyle(color: _pal.textSecondary, fontSize: 13)),
      backgroundColor: _pal.snackBg,
      behavior: SnackBarBehavior.floating,
    ));

  Future<bool> _confirm(String title, String body, String action) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (d) => AlertDialog(
        backgroundColor: _pal.sheetBg,
        title: Text(title, style: TextStyle(color: _pal.textPrimary)),
        content: Text(body, style: TextStyle(color: _pal.textSecondary)),
        actions: [
          TextButton(onPressed: () => Navigator.pop(d, false),
              child: Text('Cancel', style: TextStyle(color: _pal.textDim))),
          TextButton(onPressed: () => Navigator.pop(d, true),
              child: Text(action, style: TextStyle(color: _pal.textPrimary))),
        ],
      ),
    );
    return ok == true;
  }

  /// Runs a download; reports the outcome. Errors also stay on the status card.
  Future<void> _run(Future<Object?> Function() start) async {
    // The download can take minutes; the screen may be gone when it ends.
    final messenger = ScaffoldMessenger.of(context);
    final name = _dl.status.value.job?.name;
    try {
      final m = await start();
      if (m is OfflineMapInfo) _snackTo(messenger, 'Offline map installed: ${m.name}');
      if (m is InstalledPoiPack) {
        _snackTo(messenger, 'POI pack installed: ${_dl.status.value.job?.name ?? name ?? m.id}');
      }
    } on MapDownloadException catch (e) {
      _snackTo(messenger, e.message);
    } catch (e) {
      _snackTo(messenger, 'Download failed — $e');
    }
  }

  // ── Catalogue ───────────────────────────────────────────────────────────────

  Future<void> _fetchCatalog() async {
    setState(() {
      _catalogBusy = true;
      _catalogError = null;
    });
    try {
      final c = await _dl.fetchCatalog();
      if (mounted) setState(() => _catalog = c);
    } on MapDownloadException catch (e) {
      if (mounted) setState(() => _catalogError = e.message);
    } finally {
      if (mounted) setState(() => _catalogBusy = false);
    }
  }

  Future<void> _downloadRegion(MapCatalogRegion r) async {
    final size = formatMapBytes(r.downloadBytes);
    if (r.downloadBytes > MapDownloadTuning.confirmAboveBytes &&
        !await _confirm('Download $size?', '${r.name}\n\nWi-Fi recommended. The download can be paused '
            'and resumed; keep the app open while it runs.', 'Download')) {
      return;
    }
    if (!mounted) return;
    await _run(() => _dl.startRegion(r));
  }

  Future<void> _downloadPack(MapCatalogPoiPack p) async {
    final size = formatMapBytes(p.downloadBytes);
    if (p.downloadBytes > MapDownloadTuning.confirmAboveBytes &&
        !await _confirm('Download $size?', '${p.name}\n\nWi-Fi recommended.', 'Download')) {
      return;
    }
    if (!mounted) return;
    // An update keeps the installed version in use until the new file is verified.
    await _run(() => _dl.startPoiPack(p));
  }

  Future<void> _removePack(PoiCategory cat, String id, String name, {required bool replacesBuiltIn}) async {
    if (!await _confirm('Remove POI pack?',
        'Deletes "$name" from the phone.${replacesBuiltIn ? ' The data built into the app is used again.' : ''}',
        'Remove') ||
        !mounted) {
      return;
    }
    final messenger = ScaffoldMessenger.of(context);
    await _packs.removePack(cat, id);
    _snackTo(messenger, 'POI pack removed');
  }

  Future<void> _editCatalogUrl() async {
    final url = await showDialog<List<String>>(
      context: context,
      builder: (_) => _TextDialog(
        pal: _pal,
        title: 'Catalogue address',
        hint: 'Empty = default (${MapDownloadTuning.catalogUrl})',
        fields: const ['URL'],
        initial: [_dl.customCatalogUrl ?? ''],
        action: 'Save',
      ),
    ).then((v) => v?.first);
    if (url == null || !mounted) return;
    try {
      await _dl.setCustomCatalogUrl(url);
      if (mounted) setState(() => _catalog = null);
    } on MapDownloadException catch (e) {
      if (mounted) _snack(e.message);
    }
  }

  // ── Link ────────────────────────────────────────────────────────────────────

  Future<void> _downloadLink() async {
    final v = await showDialog<List<String>>(
      context: context,
      builder: (_) => _TextDialog(
        pal: _pal,
        title: 'Download from link',
        hint: 'A raster .mbtiles file (PNG / JPEG / WebP tiles). The size is known once the download '
            'starts. Wi-Fi recommended.',
        fields: const ['https://… .mbtiles', 'SHA-256 (optional)'],
        initial: const ['', ''],
        action: 'Download',
      ),
    );
    if (v == null || !mounted) return;
    await _run(() => _dl.startLink(v[0], sha256: v[1]));
  }

  // ── Aerial photo ────────────────────────────────────────────────────────────

  Future<void> _downloadOrtho(OrthoPlan plan) async {
    if (!await _confirm(
        'Download ${_n(plan.tileCount)} tiles (~${formatMapBytes(plan.estimatedBytes)})?',
        'Aerial photo of the shown area, zoom ${plan.minZoom}–${plan.maxZoom}, from Geoportal.gov.pl '
            '(GUGiK). Wi-Fi recommended; keep the app open while it runs.',
        'Download') || !mounted) {
      return;
    }
    await _run(() => _dl.startOrtho(plan));
  }

  // ── Installed ───────────────────────────────────────────────────────────────

  Future<void> _import() async {
    setState(() => _importBusy = true);
    final messenger = ScaffoldMessenger.of(context);
    try {
      final m = await _svc.import();
      if (m != null) _snackTo(messenger, 'Offline map installed: ${m.name}');
    } on OfflineMapException catch (e) {
      _snackTo(messenger, e.message);
    } catch (e) {
      _snackTo(messenger, 'Import failed — $e');
    } finally {
      if (mounted) setState(() => _importBusy = false);
    }
  }

  Future<void> _remove(OfflineMapInfo m) async {
    if (!await _confirm('Remove offline map?',
        'Deletes "${m.name}" (${m.sizeText}) from the phone. The basic world map stays.', 'Remove') ||
        !mounted) {
      return;
    }
    final messenger = ScaffoldMessenger.of(context);
    await _svc.remove(m.fileName);
    _snackTo(messenger, 'Offline map removed');
  }

  // ── UI ──────────────────────────────────────────────────────────────────────

  static String _n(int n) => n.toString().replaceAllMapped(RegExp(r'\B(?=(\d{3})+(?!\d))'), (_) => ',');

  TextStyle get _sub => TextStyle(fontSize: 12, color: _pal.textDim, height: 1.35);

  Widget _section(String title, [String? hint]) => Padding(
        padding: const EdgeInsets.fromLTRB(16, 20, 16, 4),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text(title.toUpperCase(),
              style: TextStyle(fontSize: 11, color: _pal.textDim, letterSpacing: 2, fontWeight: FontWeight.w700)),
          if (hint != null)
            Padding(
              padding: const EdgeInsets.only(top: 4),
              child: Text(hint, style: TextStyle(fontSize: 12, color: _pal.textFaint, height: 1.35)),
            ),
        ]),
      );

  Widget _button(String label, IconData icon, VoidCallback? onPressed) => Padding(
        padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
        child: OutlinedButton.icon(
          onPressed: onPressed,
          icon: Icon(icon, color: onPressed == null ? _pal.textFaint : _pal.textSecondary),
          label: Text(label, style: TextStyle(color: onPressed == null ? _pal.textFaint : _pal.textSecondary)),
          style: OutlinedButton.styleFrom(side: BorderSide(color: _pal.border), overlayColor: _pal.rippleMuted),
        ),
      );

  Widget _progressBar(double? value) => Padding(
        padding: const EdgeInsets.only(top: 6, bottom: 2),
        child: LinearProgressIndicator(value: value, color: _pal.textSecondary, backgroundColor: _pal.divider),
      );

  List<Widget> _installed() {
    final maps = _svc.maps;
    final active = _svc.info;
    if (maps.isEmpty) {
      return [
        ListTile(
          leading: Icon(Icons.map_outlined, color: _pal.textFaint),
          title: Text('No offline map installed', style: TextStyle(color: _pal.textFaint)),
          subtitle: Text('Only the built-in world map is shown offline.', style: _sub),
        ),
      ];
    }
    return [
      for (final m in maps)
        ListTile(
          leading: IconButton(
            tooltip: m.fileName == active?.fileName ? 'Shown on the map' : 'Show this map',
            icon: Icon(m.fileName == active?.fileName ? Icons.radio_button_checked : Icons.radio_button_unchecked,
                color: m.fileName == active?.fileName ? _pal.textPrimary : _pal.textDim),
            onPressed: () => _svc.setActive(m.fileName),
          ),
          title: Text(m.name, style: TextStyle(color: _pal.textPrimary)),
          subtitle: Text('${m.format.toUpperCase()} · ${m.sizeText} · ${m.zoomText}\n${m.boundsText}\n${m.attribution}',
              style: _sub),
          isThreeLine: true,
          trailing: IconButton(
            tooltip: 'Remove',
            icon: Icon(Icons.delete_outline, color: _pal.textDim),
            onPressed: () => _remove(m),
          ),
        ),
    ];
  }

  Widget? _statusCard() {
    final s = _dl.status.value;
    final job = s.job;
    if (job == null) return null;
    final ortho = job.kind == JobKind.ortho;
    String amount() {
      if (ortho) return '${_n(s.done)} of ${_n(s.total)} tiles';
      final total = s.total > 0 ? ' of ${formatMapBytes(s.total)}' : '';
      return '${formatMapBytes(s.done)}$total';
    }

    final line = switch (s.phase) {
      DownloadPhase.downloading =>
        '${amount()}${s.bytesPerSec > 0 ? ' · ${formatMapBytes(s.bytesPerSec.round())}/s' : ''}',
      DownloadPhase.verifying => 'Checking the file (SHA-256)…',
      DownloadPhase.installing => 'Installing…',
      DownloadPhase.paused => 'Paused · ${amount()}',
      DownloadPhase.failed => s.error ?? 'Failed',
      DownloadPhase.done => 'Installed',
      DownloadPhase.idle => '',
    };
    final running = _dl.isRunning;
    // Checking / installing can't be stopped half-way (the file is being
    // hashed or moved): Pause / Cancel are disabled, not silently ignored.
    final locked = s.phase == DownloadPhase.verifying || s.phase == DownloadPhase.installing;
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 0),
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: _pal.tileBg,
          border: Border.all(color: _pal.border),
          borderRadius: BorderRadius.circular(8),
        ),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(12, 10, 4, 6),
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(job.name, style: TextStyle(color: _pal.textPrimary, fontWeight: FontWeight.w600)),
            if (s.phase != DownloadPhase.done && s.phase != DownloadPhase.failed)
              _progressBar(s.phase == DownloadPhase.downloading || s.phase == DownloadPhase.paused ? s.fraction : null),
            Text(line, style: _sub),
            Row(mainAxisAlignment: MainAxisAlignment.end, children: [
              if (running)
                TextButton(
                    onPressed: locked ? null : _dl.pause,
                    child: Text('Pause', style: TextStyle(color: locked ? _pal.textFaint : _pal.textSecondary)))
              else if (s.resumable)
                TextButton(
                    onPressed: () => _run(_dl.resume),
                    child: Text('Resume', style: TextStyle(color: _pal.textPrimary))),
              if (s.phase != DownloadPhase.done)
                TextButton(
                  onPressed: locked
                      ? null
                      : () async {
                          if (await _confirm(
                              'Cancel the download?', 'The partly downloaded data is deleted.', 'Delete')) {
                            await _dl.cancel();
                          }
                        },
                  child: Text('Cancel', style: TextStyle(color: locked ? _pal.textFaint : _pal.textDim)),
                )
              else
                TextButton(
                    onPressed: () => _dl.cancel(), child: Text('OK', style: TextStyle(color: _pal.textDim))),
            ]),
          ]),
        ),
      ),
    );
  }

  bool get _jobPending {
    final s = _dl.status.value;
    return s.job != null && s.phase != DownloadPhase.done;
  }

  List<Widget> _catalogSection() {
    final c = _catalog;
    final busy = _jobPending;
    return [
      _section('Download — catalogue',
          'Region maps prepared for this app (OpenStreetMap-based). ${_dl.customCatalogUrl == null ? '' : 'Custom catalogue: ${_dl.catalogUrl}'}'),
      if (_catalogBusy) Padding(padding: const EdgeInsets.symmetric(horizontal: 16), child: _progressBar(null)),
      if (_catalogError != null)
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 4, 16, 0),
          child: Text(_catalogError!, style: TextStyle(fontSize: 12, color: _pal.textSecondary)),
        ),
      if (c != null && c.regions.isEmpty) ListTile(title: Text('The catalogue lists no maps yet.', style: _sub)),
      if (c != null)
        for (final r in c.regions)
          ListTile(
            title: Text(r.name, style: TextStyle(color: _pal.textPrimary)),
            subtitle: Text(
                [
                  if (r.description.isNotEmpty) r.description,
                  '${formatMapBytes(r.downloadBytes)} · zoom ${r.minZoom}–${r.maxZoom}'
                      '${r.updated.isEmpty ? '' : ' · updated ${r.updated}'}',
                ].join('\n'),
                style: _sub),
            isThreeLine: r.description.isNotEmpty,
            trailing: IconButton(
              tooltip: 'Download',
              icon: Icon(Icons.download, color: busy ? _pal.textFaint : _pal.textSecondary),
              onPressed: busy ? null : () => _downloadRegion(r),
            ),
          ),
      Row(children: [
        Expanded(child: _button(c == null ? 'Load catalogue' : 'Refresh', Icons.sync, _catalogBusy ? null : _fetchCatalog)),
        Padding(
          padding: const EdgeInsets.fromLTRB(0, 8, 8, 0),
          child: IconButton(
            tooltip: 'Catalogue address',
            icon: Icon(Icons.edit_outlined, color: _pal.textDim),
            onPressed: _editCatalogUrl,
          ),
        ),
      ]),
    ];
  }

  /// Catalogue entries of kind "poi" plus installed packs the (cached)
  /// catalogue doesn't list: install, update ("Update available (date)"),
  /// remove. Checking for updates = refreshing the catalogue (explicit tap).
  List<Widget> _poiPackSection() {
    final c = _catalog;
    final busy = _jobPending;
    final entries = c?.poiPacks ?? const <MapCatalogPoiPack>[];
    final listed = {for (final e in entries) e.id};
    final orphans = <(PoiCategory, InstalledPoiPack)>[
      for (final cat in PoiCategory.values)
        if (cat.supportsPacks)
          for (final p in _packs.installedPacks(cat))
            if (!listed.contains(p.id)) (cat, p),
    ];
    Widget iconButton(String key, String tip, IconData icon, VoidCallback? onPressed) => IconButton(
          key: ValueKey(key),
          tooltip: tip,
          icon: Icon(icon, color: onPressed == null ? _pal.textFaint : _pal.textSecondary),
          onPressed: onPressed,
        );

    final rows = <Widget>[];
    for (final e in entries) {
      final cat = PoiCategory.byId(e.category);
      if (cat == null || !cat.supportsPacks) continue;
      final state = poiPackStateFor(e, _packs);
      InstalledPoiPack? inst;
      for (final p in _packs.installedPacks(cat)) {
        if (p.id == e.id) inst = p;
      }
      final bundled = _packs.bundledPack(cat);
      final isBundledPack = bundled?.packId == e.id;
      final covered = poiPackCoveredByWorld(e, _packs);
      final stateText = switch (state) {
        PoiPackState.notInstalled => 'Not installed',
        PoiPackState.builtIn when covered => 'Included in the worldwide data — no download needed',
        PoiPackState.builtIn => 'Built into the app (data ${_ymd(bundled!.stamp.date)})',
        PoiPackState.upToDate =>
          'Installed (data ${_ymd(inst!.date)})${isBundledPack ? ' — replaces the built-in data' : ''}',
        PoiPackState.updateAvailable => 'Update available (${e.updated.isEmpty ? 'newer data' : e.updated})',
      };
      final canRemove = inst != null && state != PoiPackState.builtIn && state != PoiPackState.notInstalled;
      rows.add(ListTile(
        key: ValueKey('poiPack_${e.id}'),
        title: Text(e.name, style: TextStyle(color: _pal.textPrimary)),
        subtitle: Text(
            '${_n(e.count)} places · ${formatMapBytes(e.downloadBytes)}'
            '${e.updated.isEmpty ? '' : ' · data ${e.updated}'}\n$stateText',
            style: _sub),
        isThreeLine: true,
        trailing: Row(mainAxisSize: MainAxisSize.min, children: [
          if (state == PoiPackState.notInstalled)
            iconButton('poiPackDownload_${e.id}', 'Download', Icons.download, busy ? null : () => _downloadPack(e)),
          if (state == PoiPackState.updateAvailable)
            iconButton('poiPackUpdate_${e.id}', 'Update', Icons.system_update_alt,
                busy ? null : () => _downloadPack(e)),
          if (canRemove)
            // Disabled while this pack's own download / update runs (the job
            // would re-install it a moment later).
            iconButton('poiPackRemove_${e.id}', 'Remove', Icons.delete_outline,
                _packJobActive(e.id) ? null : () => _removePack(cat, e.id, e.name, replacesBuiltIn: isBundledPack)),
        ]),
      ));
    }
    for (final (cat, p) in orphans) {
      rows.add(ListTile(
        key: ValueKey('poiPack_${p.id}'),
        title: Text(p.id, style: TextStyle(color: _pal.textPrimary)),
        subtitle: Text('${cat.label} · ${_n(p.count)} places · ${formatMapBytes(p.bytes)} · data ${_ymd(p.date)}',
            style: _sub),
        trailing: iconButton('poiPackRemove_${p.id}', 'Remove', Icons.delete_outline,
            _packJobActive(p.id)
                ? null
                : () => _removePack(cat, p.id, p.id, replacesBuiltIn: _packs.bundledPack(cat)?.packId == p.id)),
      ));
    }
    return [
      KeyedSubtree(
        key: _poiPacksKey,
        child: _section('POI packs',
          'Points of interest for the map and lists — e.g. newer playground data (playgrounds worldwide are '
          'built in). Updates are checked only when you refresh the catalogue.'),
      ),
      if (rows.isEmpty)
        ListTile(
            title: Text(
                c == null ? 'Load the catalogue above to see the packs.' : 'The catalogue lists no POI packs yet.',
                style: _sub)),
      ...rows,
    ];
  }

  static String _ymd(DateTime d) => d.toIso8601String().substring(0, 10);

  /// True while a POI-pack job for [packId] is downloading / verifying /
  /// installing.
  bool _packJobActive(String packId) {
    final s = _dl.status.value;
    return s.active && s.job?.kind == JobKind.poi && s.job?.regionId == packId;
  }

  List<Widget> _orthoSection() {
    final area = _area;
    final plan = area == null ? null : OrthoPlan.of(area, maxZoom: _orthoMaxZoom);
    final String info;
    if (area == null) {
      info = 'Open the map, move to the area, then use Layers → Offline maps… to download what you see.';
    } else if (plan == null) {
      info = 'The shown area is outside Poland — no aerial photo there.';
    } else {
      final b = plan.bounds;
      info = 'Area: ${b.south.toStringAsFixed(3)}–${b.north.toStringAsFixed(3)} N, '
          '${b.west.toStringAsFixed(3)}–${b.east.toStringAsFixed(3)} E\n'
          '${_n(plan.tileCount)} tiles · about ${formatMapBytes(plan.estimatedBytes)}'
          '${plan.overCap ? '\nToo large (limit ${_n(MapDownloadTuning.orthoMaxTiles)} tiles) — zoom the map in or lower the max zoom.' : ''}';
    }
    return [
      _section('Download — Poland aerial photo',
          'Orthophoto from Geoportal.gov.pl (GUGiK) for a SMALL area — the map view'
          '${widget.viewBounds == null ? ' you last looked at' : ''}. ${GugikOrtho.attribution}.'),
      Padding(padding: const EdgeInsets.fromLTRB(16, 4, 16, 0), child: Text(info, style: _sub)),
      if (plan != null)
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 4, 16, 0),
          child: Row(children: [
            Text('Max zoom', style: TextStyle(color: _pal.textSecondary)),
            const SizedBox(width: 12),
            DropdownButton<int>(
              value: _orthoMaxZoom,
              dropdownColor: _pal.sheetBg,
              style: TextStyle(color: _pal.textPrimary),
              underline: Container(height: 1, color: _pal.border),
              // Without these the arrow keeps Flutter's default (white at night).
              iconEnabledColor: _pal.textSecondary,
              iconDisabledColor: _pal.textFaint,
              items: [
                for (var z = 12; z <= MapDownloadTuning.orthoMaxZoom; z++)
                  DropdownMenuItem(value: z, child: Text('$z')),
              ],
              onChanged: (z) => setState(() => _orthoMaxZoom = z ?? _orthoMaxZoom),
            ),
          ]),
        ),
      _button('Download aerial photo', Icons.satellite_alt_outlined,
          plan == null || plan.overCap || _jobPending ? null : () => _downloadOrtho(plan)),
    ];
  }

  @override
  Widget build(BuildContext context) {
    final card = _statusCard();
    return Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(
        backgroundColor: Colors.black,
        iconTheme: IconThemeData(color: _pal.textDim),
        title: Text('Offline maps',
            style: TextStyle(fontSize: 18, fontWeight: FontWeight.w600, color: _pal.textDim)),
      ),
      body: ListView(
        controller: _scroll,
        padding: const EdgeInsets.only(bottom: 32),
        children: [
          _section('Installed',
              'Raster maps drawn under waypoints and POIs; the selected one is the map\'s "Offline map file" '
              'layer. They work without network.'),
          ..._installed(),
          if (card != null) card,
          Divider(color: _pal.divider, height: 32),
          ..._catalogSection(),
          Divider(color: _pal.divider, height: 32),
          ..._poiPackSection(),
          Divider(color: _pal.divider, height: 32),
          _section('Download — from a link', 'Any http(s) link to a raster .mbtiles file.'),
          _button('Download from link…', Icons.link, _jobPending ? null : _downloadLink),
          Divider(color: _pal.divider, height: 32),
          ..._orthoSection(),
          Divider(color: _pal.divider, height: 32),
          _section('Import a file',
              'A raster .mbtiles file (PNG / JPEG / WebP tiles) already on the phone — e.g. made with '
              'the PC scripts (docs/offline-maps.md). Vector (pbf) files are not supported.'),
          if (_importBusy) Padding(padding: const EdgeInsets.symmetric(horizontal: 16), child: _progressBar(null)),
          _button('Import…', Icons.file_open_outlined, _importBusy ? null : _import),
        ],
      ),
    );
  }
}

/// A dialog with one or more text fields; pops their values or null.
class _TextDialog extends StatefulWidget {
  final Palette pal;
  final String title, hint, action;
  final List<String> fields, initial;
  const _TextDialog({
    required this.pal,
    required this.title,
    required this.hint,
    required this.fields,
    required this.initial,
    required this.action,
  });

  @override
  State<_TextDialog> createState() => _TextDialogState();
}

class _TextDialogState extends State<_TextDialog> {
  late final _ctrls = [for (final v in widget.initial) TextEditingController(text: v)];

  @override
  void dispose() {
    for (final c in _ctrls) {
      c.dispose();
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final pal = widget.pal;
    return AlertDialog(
      backgroundColor: pal.sheetBg,
      title: Text(widget.title, style: TextStyle(color: pal.textPrimary)),
      content: SingleChildScrollView(
        child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text(widget.hint, style: TextStyle(color: pal.textDim, fontSize: 12)),
          for (var i = 0; i < _ctrls.length; i++)
            TextField(
              controller: _ctrls[i],
              autofocus: i == 0,
              keyboardType: TextInputType.url,
              style: TextStyle(color: pal.textPrimary, fontSize: 14),
              cursorColor: pal.textPrimary,
              decoration: InputDecoration(
                labelText: widget.fields[i],
                labelStyle: TextStyle(color: pal.textDim),
                enabledBorder: UnderlineInputBorder(borderSide: BorderSide(color: pal.border)),
                focusedBorder: UnderlineInputBorder(borderSide: BorderSide(color: pal.focus)),
              ),
            ),
        ]),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context),
            child: Text('Cancel', style: TextStyle(color: pal.textDim))),
        TextButton(onPressed: () => Navigator.pop(context, [for (final c in _ctrls) c.text]),
            child: Text(widget.action, style: TextStyle(color: pal.textPrimary))),
      ],
    );
  }
}
