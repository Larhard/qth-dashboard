import 'dart:async';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:geolocator/geolocator.dart';
import 'package:path_provider/path_provider.dart';
import 'package:share_plus/share_plus.dart';
import '../utils/gpx_utils.dart';
import '../services/anchor_service.dart';
import '../services/live_position.dart';
import '../services/overlay_service.dart';
import '../widgets/bandplan_screen.dart';
import 'about_screen.dart';
import 'map_screen.dart';
import 'nearby_poi_screen.dart';
import 'offline_maps_screen.dart';
import 'settings_screen.dart';
import '../models/waypoint.dart';
import '../services/waypoint_service.dart';
import '../utils/coordinate_utils.dart' show formatLatF, formatLonF, maidenhead, parseCoordValue, coordLatHint, coordLonHint;
import '../utils/geo_utils.dart';
import '../widgets/program_guide_screen.dart' show openProgramList;
import '../utils/mgrs_utils.dart';
import '../utils/units.dart';

class WaypointsScreen extends StatefulWidget {
  final Position? currentPosition;
  final SpeedUnit speedUnit;
  final CoordFormat coordFormat;
  final LocatorType locatorType;
  final bool timeUtc;
  final bool dayMode;
  /// Called when the user confirms a new anchor drop or updates anchor settings.
  final void Function(double lat, double lon, double radiusM, double warnFrac)? onAnchorDrop;
  /// Called when the user HOLDS "Lift anchor" in the setup sheet.
  final VoidCallback? onAnchorLift;

  const WaypointsScreen({
    super.key,
    required this.currentPosition,
    required this.speedUnit,
    required this.coordFormat,
    required this.locatorType,
    required this.timeUtc,
    required this.dayMode,
    this.onAnchorDrop,
    this.onAnchorLift,
  });

  @override
  State<WaypointsScreen> createState() => _WaypointsScreenState();
}

class _WaypointsScreenState extends State<WaypointsScreen> with WidgetsBindingObserver {
  /// Drives only the "elapsed" texts (no full-list rebuild): every second
  /// while some waypoint is under an hour old (seconds are shown then),
  /// otherwise once a minute; stopped while the app is in the background.
  final ValueNotifier<int> _tick = ValueNotifier(0);
  Timer? _ticker;
  Duration? _tickEvery;
  final Set<String> _selected = {};
  bool _selectModeActive = false;
  bool get _inSelectMode => _selectModeActive;

  /// Deleted from the list but not yet from [WaypointService]: the UNDO
  /// snackbar is still up. Committed when it closes, before leaving the
  /// screen, before a reorder and before the next delete.
  final Set<String> _pendingDelete = {};
  ScaffoldFeatureController<SnackBar, SnackBarClosedReason>? _undoBar;

  bool get _day => widget.dayMode;
  Palette get _pal => Palette.of(_day);
  Color get _cPrimary  => _pal.textPrimary;
  Color get _cSecond   => _pal.textTertiary;
  Color get _cTertiary => _pal.textDim;
  Color get _cDim      => _pal.textDim;
  Color get _cDistText => _pal.textDim;
  Color _locColor(LocatorType t) => !_day
      ? kN2
      : t == LocatorType.maidenhead ? kDGps : kDAmb;

  /// The list as shown (pending deletes hidden).
  List<Waypoint> get _shown => _pendingDelete.isEmpty
      ? WaypointService.instance.waypoints
      : WaypointService.instance.waypoints.where((w) => !_pendingDelete.contains(w.id)).toList();

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _syncTicker();
    // This is a settings-style screen (not glanced at while driving), so show the
    // system bars — otherwise immersive mode hides the status bar and the AppBar
    // back arrow can sit under a display cutout.
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _stopTicker();
    _tick.dispose();
    _commitPendingDeletes();
    WaypointService.instance.clearImportHighlights();
    // Restore the dashboard's immersive (full-screen) mode on the way out.
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _tick.value++; // catch up at once
      _syncTicker();
    } else if (state == AppLifecycleState.paused || state == AppLifecycleState.hidden) {
      _stopTicker();
    }
  }

  /// Test seam: the current tick period (null = no timer).
  @visibleForTesting
  Duration? get tickPeriod => _tickEvery;

  void _stopTicker() {
    _ticker?.cancel();
    _ticker = null;
    _tickEvery = null;
  }

  /// (Re)starts the elapsed-text timer at the period the list needs: 1 s
  /// while a waypoint is under an hour old, 1 min otherwise, none when empty.
  void _syncTicker() {
    final now = DateTime.now();
    final shown = _shown;
    final Duration? want = shown.isEmpty
        ? null
        : shown.any((w) => now.difference(w.timestamp) < const Duration(hours: 1))
            ? const Duration(seconds: 1)
            : const Duration(minutes: 1);
    if (want == _tickEvery && (_ticker != null || want == null)) return;
    _stopTicker();
    if (want == null) return;
    _tickEvery = want;
    _ticker = Timer.periodic(want, (_) {
      _tick.value++;
      // A waypoint crossing the 1 h mark slows the timer down.
      if (want == const Duration(seconds: 1)) _syncTicker();
    });
  }

  /// After the list changed: rebuild and re-pick the timer period.
  void _changed() {
    if (!mounted) return;
    setState(() {});
    _syncTicker();
  }

  void _commitPendingDeletes() {
    if (_pendingDelete.isEmpty) return;
    final ids = List.of(_pendingDelete);
    _pendingDelete.clear();
    for (final id in ids) {
      WaypointService.instance.remove(id);
    }
    final bar = _undoBar;
    _undoBar = null;
    try {
      bar?.close();
    } catch (_) {
      // Already gone (e.g. replaced by another snackbar a moment ago).
    }
  }

  // ── Snackbar helper (mirrors _HomeScreenState style) ─────────────────────
  void _snack(String msg, {Duration duration = const Duration(milliseconds: 2200)}) {
    final bg = _pal.snackBg;
    final fg = _pal.textSecondary;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
      content: Text(msg, style: TextStyle(color: fg, fontSize: 13), maxLines: 3),
      backgroundColor: bg,
      duration: duration,
      behavior: SnackBarBehavior.floating,
      margin: const EdgeInsets.fromLTRB(16, 0, 16, 8),
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
    ));
  }

  // ── Floating overlay toggle ───────────────────────────────────────────────
  /// Nearby POI list. If a POI was picked as the navigation target, close this
  /// screen too and tell the dashboard to refresh (same as tapping a waypoint).
  Future<void> _openNearby() async {
    _commitPendingDeletes();
    final picked = await Navigator.push<bool>(context, MaterialPageRoute(builder: (_) => NearbyPoiScreen(
          position: widget.currentPosition,
          dayMode: widget.dayMode,
          speedUnit: widget.speedUnit,
          coordFormat: widget.coordFormat,
          locatorType: widget.locatorType,
        )));
    if (picked == true && mounted) Navigator.pop(context, true);
  }

  /// Offline map. Same contract as [_openNearby]: a navigation target picked on
  /// the map closes this screen too.
  Future<void> _openMap() async {
    _commitPendingDeletes();
    final picked = await Navigator.push<bool>(context, MaterialPageRoute(builder: (_) => MapScreen(
          position: widget.currentPosition,
          dayMode: widget.dayMode,
          speedUnit: widget.speedUnit,
          coordFormat: widget.coordFormat,
          locatorType: widget.locatorType,
        )));
    if (picked == true && mounted) {
      Navigator.pop(context, true);
    } else {
      _changed(); // waypoints may have been added on the map
    }
  }

  void _openBandplan() => openBandplan(context,
      dayMode: widget.dayMode,
      lat: (LivePosition.notifier.value ?? widget.currentPosition)?.latitude,
      lon: (LivePosition.notifier.value ?? widget.currentPosition)?.longitude);

  Future<void> _toggleOverlay() async {
    final oc = OverlayController.instance;
    if (oc.enabled) {
      oc.enabled = false;
      await oc.hide();
      setState(() {});
      _snack('Floating compass disabled.');
      return;
    }
    if (!await oc.hasPermission()) {
      await oc.requestPermission();
      _snack('Grant "Display over other apps", then tap the overlay button again.',
          duration: const Duration(seconds: 5));
      return;
    }
    oc.enabled = true;
    setState(() {});
    _snack('Floating compass enabled — it appears when you switch to another app.',
        duration: const Duration(seconds: 5));
  }

  // ── Multi-select delete ───────────────────────────────────────────────────
  /// A MOB point: the active MOB, or any point the MOB button created.
  static bool _isMob(Waypoint w) => w.isEmergency || w.id == WaypointService.instance.emergencyId;

  /// Deletes the selection with an 8 s UNDO (CONSTITUTION §5.8); asks first
  /// when a MOB point is selected (it may be the live MOB track).
  Future<void> _deleteSelected() async {
    final ws = WaypointService.instance;
    final mobs = ws.waypoints.where((w) => _selected.contains(w.id) && _isMob(w)).toList();
    if (mobs.isNotEmpty) {
      final activeMob = mobs.any((w) => w.id == ws.emergencyId);
      final ok = await showDialog<bool>(
        context: context,
        builder: (d) => AlertDialog(
          backgroundColor: _pal.sheetBg,
          title: Text(activeMob ? 'Delete the active MOB?' : 'Delete MOB points?',
              style: TextStyle(color: _pal.textPrimary)),
          content: Text(
              activeMob
                  ? 'The selection includes the active man-overboard point. Deleting it stops MOB tracking '
                      'on the dashboard.'
                  : 'The selection includes ${mobs.length == 1 ? 'a MOB point' : '${mobs.length} MOB points'}.',
              style: TextStyle(color: _pal.textSecondary)),
          actions: [
            TextButton(
                key: const ValueKey('wpDeleteMobCancel'),
                onPressed: () => Navigator.pop(d, false),
                child: Text('Keep', style: TextStyle(color: _pal.textSecondary))),
            TextButton(
                key: const ValueKey('wpDeleteMobConfirm'),
                onPressed: () => Navigator.pop(d, true),
                child: Text('Delete', style: TextStyle(color: _pal.emergency))),
          ],
        ),
      );
      if (ok != true || !mounted) return;
    }
    _commitPendingDeletes(); // a previous batch can no longer be undone
    final batch = Set.of(_selected);
    final count = batch.length;
    _pendingDelete.addAll(batch);
    setState(() { _selected.clear(); _selectModeActive = false; });
    _syncTicker();
    final bar = ScaffoldMessenger.of(context)
      ..clearSnackBars();
    final ctrl = bar.showSnackBar(SnackBar(
      content: Text('Deleted $count waypoint${count == 1 ? '' : 's'}.',
          style: TextStyle(color: _pal.textSecondary, fontSize: 13)),
      backgroundColor: _pal.snackBg,
      duration: const Duration(seconds: 8),
      persist: false, // an action would otherwise keep it up forever
      action: SnackBarAction(
        label: 'UNDO',
        textColor: _pal.pick(kDFg0, kN0),
        onPressed: () {
          _undoBar = null;
          _pendingDelete.removeAll(batch);
          _changed();
        },
      ),
      behavior: SnackBarBehavior.floating,
      margin: const EdgeInsets.fromLTRB(16, 0, 16, 8),
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
    ));
    _undoBar = ctrl;
    ctrl.closed.then((reason) {
      if (reason == SnackBarClosedReason.action || !identical(_undoBar, ctrl)) return;
      _undoBar = null; // closed already: nothing to close
      _commitPendingDeletes();
    });
  }

  // ── GPX export ────────────────────────────────────────────────────────────
  Future<void> _exportGpx() async {
    final all   = _shown;
    final wpts  = (_inSelectMode && _selected.isNotEmpty)
        ? all.where((w) => _selected.contains(w.id)).toList()
        : all.toList();
    if (wpts.isEmpty) { _snack('No waypoints to export.'); return; }

    final dir  = await getTemporaryDirectory();
    final file = File('${dir.path}/qth_waypoints.gpx');
    await file.writeAsString(GpxUtils.build(wpts));
    await Share.shareXFiles(
      [XFile(file.path, mimeType: 'application/gpx+xml')],
      subject: 'QTH Dashboard waypoints',
    );
  }

  static const _filePickerChannel = MethodChannel('qth_helper/file_picker');

  // ── GPX import (from in-app file picker) ─────────────────────────────────
  Future<void> _importGpx() async {
    final String? content;
    try {
      content = await _filePickerChannel.invokeMethod<String>('pickTextFile');
    } on PlatformException catch (e) {
      _snack('Could not read file: ${e.message}');
      return;
    }
    if (content == null) return; // user cancelled
    await _doImport(content);
  }

  // ── Shared import logic ───────────────────────────────────────────────────
  Future<void> _doImport(String content) async {
    List<GpxWaypoint> parsed;
    try {
      parsed = GpxUtils.parse(content);
    } catch (_) {
      _snack('The file is not valid GPX — could not import.');
      return;
    }
    if (parsed.isEmpty) {
      _snack('No waypoints found. Track points and route points are not imported.');
      return;
    }
    final r = WaypointService.instance.importWaypoints(parsed);
    _changed();
    _snackWithUndo(_importSummary(r, parsed.length), r.added);
  }

  void _snackWithUndo(String msg, int added) {
    final bg  = _pal.snackBg;
    final fg  = _pal.textSecondary;
    final act = _pal.pick(kDFg0, kN0);
    ScaffoldMessenger.of(context)
      ..clearSnackBars()
      ..showSnackBar(SnackBar(
        content: Text(msg, style: TextStyle(color: fg, fontSize: 13), maxLines: 3),
        backgroundColor: bg,
        duration: const Duration(seconds: 8),
        persist: false, // an action would otherwise keep it up forever
        action: added > 0 ? SnackBarAction(
          label: 'UNDO',
          textColor: act,
          onPressed: () {
            WaypointService.instance.undoLastImport();
            _changed();
          },
        ) : null,
        behavior: SnackBarBehavior.floating,
        margin: const EdgeInsets.fromLTRB(16, 0, 16, 8),
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
      ));
  }

  static String _importSummary(
      ({int added, int skipped, int renamed}) r, int total) {
    final parts = <String>[];
    if (r.added   > 0) parts.add('${r.added} added');
    if (r.renamed > 0) parts.add('${r.renamed} renamed (name conflict)');
    if (r.skipped > 0) parts.add('${r.skipped} already existed');
    if (parts.isEmpty) return 'No new waypoints — all already existed.';
    return 'Imported: ${parts.join(', ')}.';
  }

  @override
  Widget build(BuildContext context) {
    final wpts = _shown;
    return PopScope(
      canPop: !_inSelectMode,
      onPopInvokedWithResult: (didPop, _) {
        // Leaving: deletions still awaiting UNDO become final now, before the
        // dashboard reads the list.
        if (didPop) _commitPendingDeletes();
        if (!didPop && _inSelectMode) setState(() {
          _selected.clear();
          _selectModeActive = false;
        });
      },
      child: Scaffold(
      backgroundColor: Colors.black,
      appBar: _inSelectMode ? _selectionAppBar(wpts) : _normalAppBar(),
      body: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        if (!_inSelectMode) _quickRow(),
        _sectionHeader('Waypoints'),
        Expanded(child: _list(wpts)),
      ]),
      ),   // Scaffold
    );   // PopScope
  }

  // ── Quick actions (the screen is the app's main menu) ─────────────────────
  Widget _quickButton(String label, IconData icon, VoidCallback onTap, Key key) => Expanded(
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 4),
          child: OutlinedButton(
            key: key,
            onPressed: onTap,
            style: OutlinedButton.styleFrom(
              minimumSize: const Size(48, 56),
              padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 6),
              foregroundColor: _pal.textSecondary,
              overlayColor: _pal.rippleMuted,
              side: BorderSide(color: _pal.border),
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
            ),
            child: Column(mainAxisSize: MainAxisSize.min, children: [
              Icon(icon, size: 22, color: _pal.textSecondary),
              const SizedBox(height: 2),
              Text(label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: _pal.textSecondary)),
            ]),
          ),
        ),
      );

  Widget _quickRow() => Padding(
        padding: const EdgeInsets.fromLTRB(12, 4, 12, 4),
        child: Row(children: [
          _quickButton('Map', Icons.map_outlined, _openMap, const ValueKey('menuMap')),
          _quickButton('Nearby', Icons.near_me_outlined, _openNearby, const ValueKey('menuNearby')),
          _quickButton('Bandplan', Icons.settings_input_antenna, _openBandplan, const ValueKey('menuBandplan')),
        ]),
      );

  Widget _sectionHeader(String title) => Padding(
        padding: const EdgeInsets.fromLTRB(16, 10, 16, 4),
        child: Text(title.toUpperCase(),
            style: TextStyle(fontSize: 11, color: _pal.textDim, letterSpacing: 2, fontWeight: FontWeight.w700)),
      );

  Widget _list(List<Waypoint> wpts) => wpts.isEmpty
          ? Center(
              child: SingleChildScrollView(
                padding: const EdgeInsets.all(32),
                child: Text(
                  'No waypoints saved.\n\nUse + to save your current position or to enter coordinates.',
                  textAlign: TextAlign.center,
                  style: TextStyle(color: _cDim, fontSize: 15, height: 1.6),
                ),
              ),
            )
          : ReorderableListView.builder(
              buildDefaultDragHandles: false,
              // Prevent the default grey Material elevation overlay during drag.
              proxyDecorator: (child, index, animation) => Material(
                color: Colors.black,
                elevation: 4,
                shadowColor: (_pal.divider).withValues(alpha: 0.5),
                child: child,
              ),
              onReorderItem: (oldIndex, newIndex) {
                // Indices are of the shown list: make it the stored one first.
                _commitPendingDeletes();
                setState(() => WaypointService.instance.reorder(oldIndex, newIndex));
              },
              itemCount: wpts.length,
              itemBuilder: (ctx, i) => _tile(wpts[i], index: i, key: ValueKey(wpts[i].id)),
            );

  // ── Import badge ─────────────────────────────────────────────────────────
  Widget _importBadge(String label, Color color) => Container(
    padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 2),
    decoration: BoxDecoration(
      border: Border.all(color: color, width: 1),
      borderRadius: BorderRadius.circular(3),
    ),
    child: Text(label,
        style: TextStyle(
            color: color, fontSize: 9, fontWeight: FontWeight.w700, letterSpacing: 0.5)),
  );

  // ── AppBar variants ───────────────────────────────────────────────────────
  AppBar _normalAppBar() => AppBar(
    backgroundColor: Colors.black,
    foregroundColor: _cTertiary,
    elevation: 0,
    title: Text('Menu',
        style: TextStyle(fontSize: 18, fontWeight: FontWeight.w600, color: _cTertiary)),
    actions: [
      IconButton(
        icon: const Icon(Icons.add_location_alt_outlined),
        tooltip: 'Add waypoint',
        onPressed: () => _showEditSheet(null),
      ),
      // Anchor alarm — long-press required to prevent accidental activation.
      // Rebuilt on every anchor change (e.g. lifted from the sheet), so the icon
      // never stays "active" after a lift.
      ValueListenableBuilder<int>(
        valueListenable: AnchorService.instance.revision,
        builder: (_, __, ___) => Semantics(
        button: true,
        label: AnchorService.instance.isActive ? 'Anchor alarm (active)' : 'Anchor alarm',
        hint: 'Long-press to set up',
        child: InkResponse(
          key: const ValueKey('wpAnchor'),
          radius: 24,
          onLongPress: () {
            // An active anchor can always be changed / lifted, fix or not.
            if (!AnchorService.instance.isActive && _newestFix() == null) {
              _snack('No GPS fix yet — cannot drop anchor without a position.');
              return;
            }
            _showAnchorSetupSheet();
          },
          onTap: () => _snack(
            AnchorService.instance.isActive
                ? 'Anchor is active. Long-press to change settings.'
                : 'Long-press the anchor icon to drop anchor.',
            duration: const Duration(milliseconds: 1800),
          ),
          child: SizedBox.square(
            dimension: 48,
            child: Icon(
              Icons.anchor,
              key: const ValueKey('wpAnchorIcon'),
              color: AnchorService.instance.isActive
                  ? (_pal.port)
                  : _cTertiary,
              size: 24,
            ),
          ),
        ),
      ),
      ),
      IconButton(
        icon: Icon(Icons.checklist_outlined, color: _cTertiary),
        tooltip: 'Select waypoints',
        onPressed: () => setState(() => _selectModeActive = true),
      ),
      // Less-frequent actions live in an overflow menu to keep the bar uncluttered.
      _overflowMenu(),
    ],
  );

  Widget _overflowMenu() {
    final overlayOn = OverlayController.instance.enabled;
    PopupMenuItem<String> item(String value, IconData icon, String label, {Color? color}) =>
        PopupMenuItem<String>(
          value: value,
          child: Row(children: [
            Icon(icon, size: 18, color: color ?? (_pal.textTertiary)),
            const SizedBox(width: 12),
            Text(label, style: TextStyle(color: color ?? (_pal.textSecondary))),
          ]),
        );
    return PopupMenuButton<String>(
      icon: Icon(Icons.more_vert, color: _cTertiary),
      tooltip: 'More',
      color: _pal.sheetBg,
      onSelected: (v) {
        switch (v) {
          case 'import': _importGpx();
          case 'export': _exportGpx();
          case 'overlay': _toggleOverlay();
          case 'offline':
            _commitPendingDeletes();
            Navigator.push(context,
                MaterialPageRoute(builder: (_) => OfflineMapsScreen(dayMode: widget.dayMode)));
          case 'guides':
            openProgramList(context, dayMode: widget.dayMode);
          case 'settings':
            Navigator.push(context,
                MaterialPageRoute(builder: (_) => SettingsScreen(dayMode: widget.dayMode)));
          case 'about':
            Navigator.push(context,
                MaterialPageRoute(builder: (_) => AboutScreen(dayMode: widget.dayMode)));
        }
      },
      itemBuilder: (_) => [
        item('import', Icons.file_download_outlined, 'Import GPX'),
        item('export', Icons.file_upload_outlined, 'Export all GPX'),
        item('overlay',
            overlayOn ? Icons.picture_in_picture_alt : Icons.picture_in_picture_alt_outlined,
            overlayOn ? 'Floating compass: ON' : 'Floating compass',
            color: overlayOn ? (_pal.port) : null),
        // Map, Nearby and Bandplan are the buttons at the top of the screen.
        item('guides', Icons.checklist, 'Program guides'),
        item('settings', Icons.tune, 'Settings & reference data'),
        item('offline', Icons.download_for_offline_outlined, 'Offline maps'),
        item('about', Icons.info_outline, 'About & Legal'),
      ],
    );
  }

  AppBar _selectionAppBar(List<Waypoint> wpts) => AppBar(
    backgroundColor: Colors.black,
    elevation: 0,
    leading: IconButton(
      icon: Icon(Icons.close, color: _cTertiary),
      tooltip: 'Exit selection mode',
      onPressed: () => setState(() {
        _selected.clear();
        _selectModeActive = false;
      }),
    ),
    title: Text(
      _selected.isEmpty ? 'Select waypoints' : '${_selected.length} selected',
      style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600, color: _cTertiary),
    ),
    actions: [
      IconButton(
        icon: Icon(Icons.select_all, color: _cTertiary),
        tooltip: 'Select all (MOB points only by ticking them)',
        // MOB points only by an explicit tick (a stray "all" + delete must
        // not stop MOB tracking).
        onPressed: () => setState(() {
          _selected.addAll(wpts.where((w) => !_isMob(w)).map((w) => w.id));
        }),
      ),
      IconButton(
        icon: Icon(Icons.file_upload_outlined, color: _cTertiary),
        tooltip: _selected.isEmpty ? 'Export all GPX' : 'Export selected GPX',
        onPressed: _exportGpx,
      ),
      if (_selected.isNotEmpty) IconButton(
        icon: Icon(Icons.delete_outline, color: _pal.stale),
        tooltip: 'Delete selected',
        onPressed: _deleteSelected,
      ),
    ],
  );

  Widget _tile(Waypoint wp, {required int index, Key? key}) {
    final isActive    = WaypointService.instance.activeId == wp.id;
    final isEmergency = WaypointService.instance.emergencyId == wp.id;
    final pos = widget.currentPosition;
    final dist = pos != null
        ? formatDistanceUnit(
            haversineKm(pos.latitude, pos.longitude, wp.lat, wp.lon),
            widget.speedUnit)
        : null;

    final latStr = formatLatF(wp.lat, widget.coordFormat);
    final lonStr = formatLonF(wp.lon, widget.coordFormat);
    final locStr = widget.locatorType == LocatorType.maidenhead
        ? maidenhead(wp.lat, wp.lon)
        : mgrs(wp.lat, wp.lon);
    final locLabel = widget.locatorType == LocatorType.maidenhead ? 'IARU' : 'MGRS';
    final locColor = _locColor(widget.locatorType);

    final isSelected  = _selected.contains(wp.id);
    final isNew       = WaypointService.instance.newlyAddedIds.contains(wp.id);
    final isDupFound  = WaypointService.instance.dupFoundIds.contains(wp.id);
    final inkColor = (_pal.pick(kDFg0, kN2)).withValues(alpha: 0.12);
    return DecoratedBox(
      key: key,
      decoration: BoxDecoration(
        color: isSelected ? _pal.pick(kDFg3.withValues(alpha: 0.12), kN3.withValues(alpha: 0.18)) : null,
        border: Border(
          bottom: BorderSide(color: _pal.divider, width: 1),
          left: isNew      ? BorderSide(color: _pal.pick(kDGps, kN0), width: 3)
               : isDupFound ? BorderSide(color: _pal.amber, width: 3)
               : BorderSide.none,
        ),
      ),
      // Own (transparent) Material: the ink ripple and the tile colour paint
      // above the selection tint instead of under it on the Scaffold's.
      child: Material(
      type: MaterialType.transparency,
      child: Theme(
      data: Theme.of(context).copyWith(splashColor: inkColor, highlightColor: inkColor),
      child: ListTile(
      tileColor: (isEmergency || isActive) ? _pal.cardBg : Colors.transparent,
      leading: _inSelectMode
          ? Checkbox(
              value: isSelected,
              onChanged: (_) => setState(() {
                isSelected ? _selected.remove(wp.id) : _selected.add(wp.id);
              }),
              side: BorderSide(color: _cDim),
              checkColor: Colors.black,
              fillColor: WidgetStateProperty.resolveWith((s) =>
                  s.contains(WidgetState.selected)
                      ? (_pal.textPrimary)
                      : Colors.transparent),
            )
          : Icon(
              isEmergency
                  ? Icons.warning_rounded
                  : isActive ? Icons.navigation : Icons.location_on_outlined,
              color: isEmergency
                  ? (_pal.emergency)
                  : isActive ? (_pal.pick(kDNav, kN0)) : _cDim,
              size: 22,
            ),
      title: Row(crossAxisAlignment: CrossAxisAlignment.center, children: [
        Flexible(child: Text(
          wp.name,
          style: TextStyle(
            color: isEmergency
                ? (_pal.emergency)
                : isActive
                    ? (_pal.pick(kDNav, kN0))
                    : _cPrimary,
            fontWeight: (isEmergency || isActive) ? FontWeight.w700 : FontWeight.w400,
            fontSize: 16,
          ),
        )),
        if (isNew)      ...[const SizedBox(width: 6), _importBadge('NEW',  _pal.pick(kDGps, kN0))],
        if (isDupFound) ...[const SizedBox(width: 6), _importBadge('DUPE', _pal.amber)],
      ]),
      subtitle: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // Wraps (no overflow at large text scales on 360 dp).
          Wrap(spacing: 8, children: [
            Text(_fmtTimestamp(wp.timestamp, widget.timeUtc),
                style: TextStyle(color: _cDim, fontSize: 11)),
            // Only this text follows the clock (see [_tick]).
            ValueListenableBuilder<int>(
              valueListenable: _tick,
              builder: (_, __, ___) => Text(
                formatElapsed(DateTime.now().difference(wp.timestamp)),
                style: TextStyle(
                    color: _cTertiary,
                    fontSize: 11,
                    fontWeight: FontWeight.w600),
              ),
            ),
          ]),
          const SizedBox(height: 2),
          Text(latStr,
              style: TextStyle(
                  color: _cSecond,
                  fontSize: 11,
                  fontFeatures: const [FontFeature.tabularFigures()])),
          Text(lonStr,
              style: TextStyle(
                  color: _cSecond,
                  fontSize: 11,
                  fontFeatures: const [FontFeature.tabularFigures()])),
          Wrap(spacing: 4, crossAxisAlignment: WrapCrossAlignment.center, children: [
            Text(locStr,
                style: TextStyle(
                    color: locColor,
                    fontSize: 11,
                    fontFeatures: const [FontFeature.tabularFigures()])),
            Text(locLabel,
                style: TextStyle(
                    color: _cDim,
                    fontSize: 9,
                    fontWeight: FontWeight.w700,
                    letterSpacing: 1.0)),
          ]),
        ],
      ),
      isThreeLine: true,
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (dist != null)
            Text(dist,
                style: TextStyle(
                    color: _cDistText,
                    fontSize: 14,
                    fontWeight: FontWeight.w600)),
          if (!_inSelectMode) ...[
            const SizedBox(width: 6),
            ReorderableDragStartListener(
              index: index,
              child: Semantics(
                label: 'Drag to reorder',
                child: SizedBox.square(
                  key: ValueKey('wpDrag_${wp.id}'),
                  dimension: 48,
                  child: Icon(Icons.drag_handle, color: _cDim, size: 22),
                ),
              ),
            ),
          ],
        ],
      ),
      onTap: () {
        HapticFeedback.lightImpact();
        if (_inSelectMode) {
          setState(() {
            isSelected ? _selected.remove(wp.id) : _selected.add(wp.id);
          });
          return;
        }
        if (isActive) {
          WaypointService.instance.deactivate();
          _stoppedSnack(wp.id);
        } else {
          WaypointService.instance.setActive(wp.id);
        }
        Navigator.pop(context, true);
      },
      onLongPress: () {
        HapticFeedback.mediumImpact();
        if (_inSelectMode) {
          setState(() {
            isSelected ? _selected.remove(wp.id) : _selected.add(wp.id);
          });
        } else {
          _showEditSheet(wp);
        }
      },
    ),   // ListTile
    ),   // Theme
    ),   // Material
    );   // DecoratedBox
  }

  /// Tapping the active waypoint stops navigation: say so, with UNDO. Shown
  /// on the app-wide messenger, so it stays up on the dashboard this screen
  /// returns to.
  void _stoppedSnack(String id) {
    ScaffoldMessenger.of(context)
      ..clearSnackBars()
      ..showSnackBar(SnackBar(
        key: const ValueKey('wpNavStopped'),
        content: Text('Navigation stopped.', style: TextStyle(color: _pal.textSecondary, fontSize: 13)),
        backgroundColor: _pal.snackBg,
        duration: const Duration(seconds: 6),
        persist: false,
        action: SnackBarAction(
          label: 'UNDO',
          textColor: _pal.pick(kDFg0, kN0),
          // The dashboard reads the target on its next rebuild (every fix).
          onPressed: () => WaypointService.instance.setActive(id),
        ),
        behavior: SnackBarBehavior.floating,
        margin: const EdgeInsets.fromLTRB(16, 0, 16, 8),
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
      ));
  }

  // ── Anchor setup ─────────────────────────────────────────────────────────

  /// The newest fix known to this screen: the live stream (LivePosition) or the
  /// one the screen opened with, whichever is newer.
  Position? _newestFix() {
    final a = LivePosition.notifier.value, b = widget.currentPosition;
    if (a == null) return b;
    if (b == null) return a;
    return a.timestamp.isAfter(b.timestamp) ? a : b;
  }

  /// The position to drop the anchor at, taken at the moment of the drop: the
  /// newest fix if it is fresh ([AnchorService.isFreshFix]: at most
  /// [AnchorService.freshFixMaxAge] old, a future timestamp only within the
  /// clock-skew allowance), else a fresh one-shot fix (a stationary boat on the
  /// battery GPS profile may not have had a fix for a while). Null = no fresh
  /// fix: the drop is refused.
  Future<Position?> _freshFixForDrop(ScaffoldMessengerState messenger, Palette pal) async {
    final p = _newestFix();
    if (p != null && AnchorService.isFreshFix(p.timestamp, DateTime.now())) {
      return p;
    }
    _snackOn(messenger, pal, 'Getting a fresh GPS fix…', duration: const Duration(seconds: 3));
    try {
      return await Geolocator.getCurrentPosition(
          locationSettings: const LocationSettings(
              accuracy: LocationAccuracy.best, timeLimit: AnchorService.freshFixMaxAge));
    } catch (_) {
      return null;
    }
  }

  /// A snackbar on [messenger] — the ROOT messenger captured before an await,
  /// so a result is still reported after the user has left this screen.
  static void _snackOn(ScaffoldMessengerState messenger, Palette pal, String msg,
      {Duration duration = const Duration(milliseconds: 2200)}) {
    messenger.showSnackBar(SnackBar(
      content: Text(msg, style: TextStyle(color: pal.textSecondary, fontSize: 13), maxLines: 3),
      backgroundColor: pal.snackBg,
      duration: duration,
      behavior: SnackBarBehavior.floating,
      margin: const EdgeInsets.fromLTRB(16, 0, 16, 8),
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
    ));
  }

  /// Drop (or re-drop) at the live position. Refuses without a fresh fix.
  ///
  /// The drop is NOT abandoned when the user leaves this screen while the fresh
  /// fix is pending: only the context-dependent UI (the accuracy confirmation)
  /// needs this screen; the result goes to the root ScaffoldMessenger. A drop
  /// that became obsolete meanwhile (lifted / re-dropped elsewhere: the anchor
  /// generation changed) is discarded instead.
  Future<void> _dropAtLivePosition(double radius, double warnFrac, {required bool redrop}) async {
    final svc = AnchorService.instance;
    final gen = svc.generation;
    final messenger = ScaffoldMessenger.of(context);
    final pal = _pal;
    final onDrop = widget.onAnchorDrop;
    final what = redrop ? 'Re-drop' : 'Drop';
    bool obsolete() => svc.generation != gen;

    final p = await _freshFixForDrop(messenger, pal);
    messenger.clearSnackBars(); // drop "Getting a fresh GPS fix…"
    if (obsolete()) {
      _snackOn(messenger, pal, '$what cancelled — the anchor was changed meanwhile.',
          duration: const Duration(seconds: 4));
      return;
    }
    if (p == null) {
      _snackOn(messenger, pal, 'No fresh GPS fix — anchor ${redrop ? 'not moved' : 'not dropped'}. '
          'Try again with a clear view of the sky.',
          duration: const Duration(seconds: 4));
      return;
    }
    final acc = p.accuracy.round();
    if (p.accuracy > AnchorService.dropAccuracyLimitM(radius)) {
      // Needs this screen to ask; gone → refuse (never drop on a poor fix unasked).
      final go = mounted && await _confirmUncertainDrop(acc);
      if (!go) {
        _snackOn(messenger, pal, 'Anchor ${redrop ? 'not moved' : 'not dropped'} — position '
            'uncertain (±$acc m). Wait for a better GPS fix and try again.',
            duration: const Duration(seconds: 4));
        return;
      }
      if (obsolete()) {
        _snackOn(messenger, pal, '$what cancelled — the anchor was changed meanwhile.',
            duration: const Duration(seconds: 4));
        return;
      }
    }
    onDrop?.call(p.latitude, p.longitude, radius, warnFrac);
    _snackOn(messenger, pal, redrop
        ? 'Anchor re-dropped at your current position (±$acc m).'
        : 'Anchor dropped at current position (±$acc m).\n'
          'GPS-on-lock has been enabled automatically.',
      duration: const Duration(seconds: 4));
  }

  /// "Position uncertain (±N m) — drop anyway?" True = drop anyway.
  /// What the native watch knows about GPS: setting warnings, live receiver
  /// status (while anchored) and the recent GPS event log — the evidence for a
  /// "GPS lost" in the field. Selectable, so it can be copied into a report.
  Future<void> _showGpsDiagnostics(BuildContext ctx) async {
    final h = await AnchorService.instance.gpsHealth();
    if (h == null || !ctx.mounted) return;
    List<String> list(String k) => (h[k] as List?)?.cast<String>() ?? const [];
    final warnings = list('warnings'), status = list('status'), log = list('log');
    final text = [
      '${h['device'] ?? ''}',
      if (warnings.isNotEmpty) ...['', 'Settings:', ...warnings.map((w) => '• $w')],
      if (status.isNotEmpty) ...['', 'Now:', ...status],
      '', 'GPS log (newest last):',
      if (log.isEmpty) '(empty — it fills while the anchor watch runs)' else ...log,
    ].join('\n');
    await showDialog<void>(
      context: ctx,
      builder: (d) => AlertDialog(
        key: const ValueKey('anchorGpsDiagnosticsDialog'),
        backgroundColor: _pal.sheetBg,
        title: Text('GPS diagnostics', style: TextStyle(color: _pal.textPrimary, fontSize: 17)),
        content: SizedBox(
          width: double.maxFinite,
          child: SingleChildScrollView(
            reverse: true, // newest log lines in view
            child: SelectableText(text,
                style: TextStyle(fontSize: 11, color: _pal.textSecondary, height: 1.4,
                    fontFamily: 'monospace')),
          ),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(d), child: const Text('Close')),
        ],
      ),
    );
  }

  Future<bool> _confirmUncertainDrop(int accM) async {
    final r = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        key: const ValueKey('anchorUncertainDialog'),
        backgroundColor: _pal.sheetBg,
        title: Text('Position uncertain (±$accM m) — drop anyway?',
            style: TextStyle(color: _pal.textPrimary, fontSize: 17)),
        content: Text(
            'The GPS fix is not accurate enough for a reliable anchor position. '
            'Waiting a moment with a clear view of the sky usually improves it.',
            style: TextStyle(color: _pal.textSecondary, height: 1.4)),
        actions: [
          TextButton(
              key: const ValueKey('anchorUncertainWait'),
              onPressed: () => Navigator.pop(c, false),
              child: const Text('Wait for better fix')),
          TextButton(
              key: const ValueKey('anchorUncertainDrop'),
              onPressed: () => Navigator.pop(c, true),
              child: const Text('Drop anyway')),
        ],
      ),
    );
    return r ?? false;
  }

  void _showAnchorSetupSheet() {
    final svc   = AnchorService.instance;
    final isActive = svc.isActive;
    // Initialise sliders from existing or default values.
    double radius   = isActive ? svc.radiusM         : 50.0;
    double warnFrac = isActive ? svc.warningFraction  : 0.80;
    // Messages while the sheet is open are shown IN the sheet (a snackbar would
    // sit behind the modal sheet, unseen).
    String? msg;
    // Settings that would silence GPS during the watch (Battery Saver, location
    // off, approximate only…), checked natively when the sheet opens.
    final health = svc.gpsHealth();

    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: _pal.sheetBg,
      shape: const RoundedRectangleBorder(
          borderRadius: BorderRadius.vertical(top: Radius.circular(12))),
      builder: (ctx) => StatefulBuilder(
        builder: (_, setS) {
          void say(String m) {
            if (ctx.mounted) setS(() => msg = m);
          }
          return Padding(
          padding: EdgeInsets.fromLTRB(
              24, 20, 24, MediaQuery.of(ctx).viewInsets.bottom + 24),
          child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(isActive ? 'Anchor settings' : 'Drop anchor',
                  style: TextStyle(fontSize: 18, fontWeight: FontWeight.w700,
                      color: _pal.textPrimary)),
              const SizedBox(height: 4),
              Text(
                isActive
                    ? '"Change radius" keeps the anchor where it is. '
                      'Hold "Re-drop here" to move it to your current position, '
                      'or hold "Lift anchor" to switch the watch off.'
                    : 'Anchor will be placed at your current GPS position.\n'
                      'GPS-on-lock is automatically enabled while anchored.',
                style: TextStyle(fontSize: 12, color: _pal.textDim, height: 1.5),
              ),
              const SizedBox(height: 20),

              // ── Alarm radius ────────────────────────────────────────────
              Row(children: [
                Text('Alarm radius', style: TextStyle(fontSize: 13, color: _pal.textTertiary)),
                const Spacer(),
                Text('${radius.round()} m',
                    style: TextStyle(fontSize: 14, fontWeight: FontWeight.w700,
                        color: _pal.textPrimary)),
              ]),
              SliderTheme(
                data: SliderTheme.of(ctx).copyWith(
                  activeTrackColor:     _pal.port,
                  thumbColor:           _pal.pick(kDPort, kN0),
                  inactiveTrackColor:   _pal.divider,
                  // Tick marks default to grey in dark themes — pin them to the
                  // palette so night mode stays pure black/red.
                  activeTickMarkColor:   _pal.pick(kDPortL, kN0),
                  inactiveTickMarkColor: _pal.border,
                  overlayColor: (_pal.port).withValues(alpha: 0.18),
                  valueIndicatorColor: _pal.pick(kDPort, kNBg),
                ),
                child: Slider(
                  value: radius.clamp(10.0, 1000.0),
                  min: 10, max: 1000,
                  divisions: 99,
                  onChanged: (v) => setS(() => radius = v),
                ),
              ),
              Row(children: [
                Text('10 m', style: TextStyle(fontSize: 10, color: _pal.textDim)),
                const Spacer(),
                Text('1 000 m', style: TextStyle(fontSize: 10, color: _pal.textDim)),
              ]),
              const SizedBox(height: 16),

              // ── Warning threshold ───────────────────────────────────────
              Row(children: [
                Text('Warning at', style: TextStyle(fontSize: 13, color: _pal.textTertiary)),
                const Spacer(),
                Text('${(warnFrac * 100).round()} % of radius'
                    ' (${(radius * warnFrac).round()} m)',
                    style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600,
                        color: _pal.stale)),
              ]),
              SliderTheme(
                data: SliderTheme.of(ctx).copyWith(
                  activeTrackColor:     _pal.pick(kDStale, kN2),
                  thumbColor:           _pal.stale,
                  inactiveTrackColor:   _pal.divider,
                  activeTickMarkColor:   _pal.pick(kDAmbs, kN1),
                  inactiveTickMarkColor: _pal.border,
                  overlayColor: (_pal.stale).withValues(alpha: 0.18),
                  valueIndicatorColor: _pal.pick(kDStale, kNBg),
                ),
                child: Slider(
                  value: warnFrac.clamp(0.5, 0.95),
                  min: 0.5, max: 0.95,
                  divisions: 18,
                  onChanged: (v) => setS(() => warnFrac = v),
                ),
              ),
              Row(children: [
                Text('50 %', style: TextStyle(fontSize: 10, color: _pal.textDim)),
                const Spacer(),
                Text('95 %', style: TextStyle(fontSize: 10, color: _pal.textDim)),
              ]),
              const SizedBox(height: 16),

              // ── Test alarm ───────────────────────────────────────────────
              // Toggle: plays the alarm timbre at 10 % volume from the speaker so
              // the crew can verify audibility. Tap again to stop; auto-stops
              // after 60 s. Refused while a real warning / alarm is active, and
              // stopping it never stops a real alarm (native authority).
              // The label follows the NATIVE test state (AnchorService.testing,
              // from the snapshot): a warning that replaced the test tone turns
              // "Stop test" back into "Test alarm" by itself.
              ValueListenableBuilder<int>(
                valueListenable: svc.revision,
                builder: (_, __, ___) {
                  final testing = svc.testing;
                  return OutlinedButton.icon(
                    key: const ValueKey('anchorTest'),
                    style: OutlinedButton.styleFrom(
                      foregroundColor: testing ? (_pal.stale) : (_pal.textDim),
                      side: BorderSide(
                          color: testing ? (_pal.stale) : (_pal.border)),
                    ),
                    icon: Icon(testing ? Icons.stop_circle_outlined : Icons.volume_up_outlined, size: 16),
                    label: Text(testing ? 'Stop test' : 'Test alarm (quiet)'),
                    onPressed: () async {
                      if (svc.testing) {
                        await svc.stopTest();
                        say('Test stopped.');
                        return;
                      }
                      final started = await svc.startTest();
                      say(started
                          ? 'Testing alarm at 10 % volume — tap again to stop.'
                          : 'Test unavailable while an anchor warning or alarm is active.');
                    },
                  );
                },
              ),
              const SizedBox(height: 8),

              // ── Position sources ─────────────────────────────────────────
              ValueListenableBuilder<int>(
                valueListenable: svc.revision,
                builder: (_, __, ___) => SwitchListTile(
                  key: const ValueKey('anchorUseNetwork'),
                  contentPadding: EdgeInsets.zero,
                  title: Text('Use Wi-Fi / cell positions',
                      style: TextStyle(fontSize: 14, color: _pal.textPrimary)),
                  subtitle: Text(
                      'When the GPS receiver goes quiet (below deck, phone covered), '
                      'Wi-Fi and cell-tower positions keep the watch from reporting '
                      '"GPS lost". They are too coarse to measure drift, so after '
                      'a while without precise fixes you get a "can\'t measure '
                      'drift" warning instead. Off = GPS receiver only.',
                      style: TextStyle(fontSize: 11, color: _pal.textDim, height: 1.35)),
                  value: svc.useNetworkPositions,
                  onChanged: (v) async {
                    await svc.setUseNetworkPositions(v);
                    say(v ? 'Wi-Fi / cell positions on.' : 'GPS receiver only.');
                  },
                  thumbColor: WidgetStateProperty.resolveWith(
                      (s) => s.contains(WidgetState.selected) ? _pal.textPrimary : _pal.textFaint),
                  trackColor: WidgetStateProperty.resolveWith((s) => s.contains(WidgetState.selected)
                      ? _pal.textSecondary.withValues(alpha: 0.5)
                      : _pal.tileBg),
                  trackOutlineColor: WidgetStateProperty.all(_pal.border),
                ),
              ),

              // ── GPS health ───────────────────────────────────────────────
              FutureBuilder<Map<String, Object?>?>(
                future: health,
                builder: (_, snap) {
                  final warnings =
                      (snap.data?['warnings'] as List?)?.cast<String>() ?? const <String>[];
                  return Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      for (final w in warnings)
                        Padding(
                          padding: const EdgeInsets.only(top: 6),
                          child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                            Icon(Icons.warning_amber_rounded, size: 16, color: _pal.stale),
                            const SizedBox(width: 6),
                            Expanded(
                              child: Text(w,
                                  style: TextStyle(fontSize: 12, color: _pal.stale, height: 1.35)),
                            ),
                          ]),
                        ),
                      if (snap.data != null)
                        TextButton.icon(
                          key: const ValueKey('anchorGpsDiagnostics'),
                          style: TextButton.styleFrom(
                              foregroundColor: _pal.textSecondary, padding: EdgeInsets.zero),
                          icon: const Icon(Icons.satellite_alt_outlined, size: 16),
                          label: const Text('GPS diagnostics & log'),
                          onPressed: () => _showGpsDiagnostics(ctx),
                        ),
                    ],
                  );
                },
              ),
              if (msg != null) ...[
                const SizedBox(height: 8),
                Text(msg!,
                    key: const ValueKey('anchorSheetMsg'),
                    style: TextStyle(fontSize: 13, color: _pal.textSecondary, height: 1.3)),
              ],
              const SizedBox(height: 16),

              // ── Actions ─────────────────────────────────────────────────
              if (isActive) ...[
                SizedBox(
                  width: double.infinity,
                  child: ElevatedButton(
                    key: const ValueKey('anchorChangeRadius'),
                    style: ElevatedButton.styleFrom(
                      backgroundColor: _pal.pick(kDPort, kNBg),
                      foregroundColor: _pal.pick(Colors.black, kN1),
                    ),
                    onPressed: () {
                      final lat = svc.anchorLat, lon = svc.anchorLon;
                      Navigator.pop(ctx);
                      if (lat == null || lon == null) return;
                      // Same anchor position, new limits.
                      widget.onAnchorDrop?.call(lat, lon, radius, warnFrac);
                      _snack('Anchor radius changed — the anchor stays where it is.',
                          duration: const Duration(seconds: 4));
                    },
                    child: const Text('Change radius'),
                  ),
                ),
                const SizedBox(height: 8),
                Row(children: [
                  Expanded(
                    // Lifting disables the anchor watch: a deliberate HOLD (§5.8),
                    // like the drop and the re-drop. A tap only explains.
                    child: OutlinedButton(
                      key: const ValueKey('anchorLift'),
                      style: OutlinedButton.styleFrom(
                        foregroundColor: _pal.stale,
                        side: BorderSide(color: _pal.pick(kDStale, kN2)),
                      ),
                      onPressed: () =>
                          say('Hold to lift the anchor — this switches the anchor watch off.'),
                      onLongPress: () {
                        Navigator.pop(ctx);
                        widget.onAnchorLift?.call();
                      },
                      child: const Text('Lift anchor (hold)', textAlign: TextAlign.center),
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    // Moving the anchor is a deliberate HOLD, like the drop.
                    child: OutlinedButton(
                      key: const ValueKey('anchorRedrop'),
                      style: OutlinedButton.styleFrom(
                        foregroundColor: _pal.port,
                        side: BorderSide(color: _pal.port),
                      ),
                      onPressed: () => say('Hold to re-drop the anchor here.'),
                      onLongPress: () {
                        Navigator.pop(ctx);
                        _dropAtLivePosition(radius, warnFrac, redrop: true);
                      },
                      child: const Text('Re-drop here (hold)', textAlign: TextAlign.center),
                    ),
                  ),
                ]),
              ] else
                SizedBox(
                  width: double.infinity,
                  child: ElevatedButton(
                    key: const ValueKey('anchorDrop'),
                    style: ElevatedButton.styleFrom(
                      backgroundColor: _pal.pick(kDPort, kNBg),
                      foregroundColor: _pal.pick(Colors.black, kN1),
                    ),
                    onPressed: () {
                      Navigator.pop(ctx);
                      _dropAtLivePosition(radius, warnFrac, redrop: false);
                    },
                    child: const Text('Drop anchor'),
                  ),
                ),
            ],
          ),
          ),
        );
        },
      ),
    ).whenComplete(() {
      // Always stop a running test when the sheet is dismissed (stops the TEST
      // tone only — a real alarm raised meanwhile keeps sounding).
      if (svc.testing) svc.stopTest();
    });
  }

  void _showEditSheet(Waypoint? existing) {
    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: widget.dayMode ? kDSheetBg : kNSheet,
      shape: const RoundedRectangleBorder(
          borderRadius: BorderRadius.vertical(top: Radius.circular(12))),
      builder: (_) => _WptEditSheet(
        existing: existing,
        screenCtx: context,
        coordFormat: widget.coordFormat,
        dayMode: widget.dayMode,
        // Last known fix: the dashboard's live stream (no new GPS request),
        // else the fix this screen was opened with.
        lastPosition: () => LivePosition.notifier.value ?? widget.currentPosition,
        onSaved: _changed,
      ),
    );
  }

  static String _fmtTimestamp(DateTime dt, bool utc) {
    final d = utc ? dt.toUtc() : dt.toLocal();
    final zone = utc ? 'UTC' : 'LCL';
    return '${d.year}-'
        '${d.month.toString().padLeft(2,'0')}-'
        '${d.day.toString().padLeft(2,'0')} '
        '${d.hour.toString().padLeft(2,'0')}:'
        '${d.minute.toString().padLeft(2,'0')}:'
        '${d.second.toString().padLeft(2,'0')} $zone';
  }
}

// ── Edit / add bottom sheet ────────────────────────────────────────────────────

class _WptEditSheet extends StatefulWidget {
  final Waypoint? existing;
  final BuildContext screenCtx;
  final CoordFormat coordFormat;
  final bool dayMode;
  final Position? Function() lastPosition;
  final VoidCallback onSaved;

  const _WptEditSheet({
    required this.existing,
    required this.screenCtx,
    required this.coordFormat,
    required this.dayMode,
    required this.lastPosition,
    required this.onSaved,
  });

  @override
  State<_WptEditSheet> createState() => _WptEditSheetState();
}

class _WptEditSheetState extends State<_WptEditSheet> {
  late final TextEditingController _nameCtrl;
  late final TextEditingController _latCtrl;
  late final TextEditingController _lonCtrl;
  late final FocusNode _latFocus;
  late final FocusNode _lonFocus;
  bool _latFocused = true;
  String? _latError;
  String? _lonError;

  @override
  void initState() {
    super.initState();
    final wp = widget.existing;
    _nameCtrl = TextEditingController(text: wp?.name ?? '');
    _latCtrl = TextEditingController(
        text: wp != null ? formatLatF(wp.lat, widget.coordFormat) : '');
    _lonCtrl = TextEditingController(
        text: wp != null ? formatLonF(wp.lon, widget.coordFormat) : '');

    _latFocus = FocusNode()
      ..addListener(() {
        if (_latFocus.hasFocus) setState(() => _latFocused = true);
      });
    _lonFocus = FocusNode()
      ..addListener(() {
        if (_lonFocus.hasFocus) setState(() => _latFocused = false);
      });
  }

  @override
  void dispose() {
    _nameCtrl.dispose();
    _latCtrl.dispose();
    _lonCtrl.dispose();
    _latFocus.dispose();
    _lonFocus.dispose();
    super.dispose();
  }

  void _insertSym(String sym) {
    final ctrl = _latFocused ? _latCtrl : _lonCtrl;
    final focus = _latFocused ? _latFocus : _lonFocus;
    final sel = ctrl.selection;
    final pos = sel.isValid ? sel.extentOffset.clamp(0, ctrl.text.length) : ctrl.text.length;
    final text = ctrl.text;
    ctrl.value = TextEditingValue(
      text: text.substring(0, pos) + sym + text.substring(pos),
      selection: TextSelection.collapsed(offset: pos + sym.length),
    );
    focus.requestFocus();
  }

  /// Fills latitude / longitude with the last known fix.
  void _useCurrentPosition() {
    final p = widget.lastPosition();
    if (p == null) return;
    setState(() {
      _latCtrl.text = formatLatF(p.latitude, widget.coordFormat);
      _lonCtrl.text = formatLonF(p.longitude, widget.coordFormat);
      _latError = null;
      _lonError = null;
    });
  }

  void _save() {
    final lat = parseCoordValue(_latCtrl.text);
    final lon = parseCoordValue(_lonCtrl.text);
    final latOk = lat != null && lat >= -90 && lat <= 90;
    final lonOk = lon != null && lon >= -180 && lon <= 180;
    if (!latOk || !lonOk) {
      setState(() {
        _latError = latOk ? null : 'Invalid latitude';
        _lonError = lonOk ? null : 'Invalid longitude';
      });
      return;
    }
    Navigator.pop(context);
    final wp = widget.existing;
    if (wp != null) {
      WaypointService.instance.rename(wp.id, _nameCtrl.text);
      WaypointService.instance.updateCoords(wp.id, lat, lon);
    } else {
      WaypointService.instance.addManual(_nameCtrl.text, lat, lon);
    }
    widget.onSaved();
  }

  // ── Night-safe colour helpers ─────────────────────────────────────────────
  bool get _day => widget.dayMode;
  Palette get _pal => Palette.of(_day);
  Color get _cText    => _pal.textPrimary;
  Color get _cLabel   => _pal.pick(kDFg3, kN2);
  Color get _cHint    => _pal.textDim;
  Color get _cBorder  => _pal.border;
  Color get _cFocus   => _pal.pick(kDFoc, kN2);
  Color get _cSymBg   => _pal.pick(kDFormBg, kNBg); // green-tinted form bg
  Color get _cSymFg   => _pal.gps;
  Color get _cSaveBg  => _pal.pick(kDSaveBg, kNBg); // green-tinted save bg
  Color get _cCancel  => _pal.pick(kDFg3, kN2);
  Color get _cDlgBg   => _pal.pick(kDDiv, kNBg);
  Color get _cDlgBody => _pal.textTertiary;

  void _confirmDelete() {
    Navigator.pop(context);
    showDialog(
      context: widget.screenCtx,
      builder: (dlgCtx) => AlertDialog(
        backgroundColor: _cDlgBg,
        title: Text('Delete waypoint?', style: TextStyle(color: _cText)),
        content: Text('Remove "${widget.existing!.name}"?',
            style: TextStyle(color: _cDlgBody)),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dlgCtx),
            child: Text('Cancel', style: TextStyle(color: _cCancel)),
          ),
          TextButton(
            onPressed: () {
              WaypointService.instance.remove(widget.existing!.id);
              Navigator.pop(dlgCtx);
              widget.onSaved();
            },
            style: TextButton.styleFrom(
                foregroundColor: _pal.emergency),
            child: const Text('Delete'),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final latHint = coordLatHint(widget.coordFormat);
    final lonHint = coordLonHint(widget.coordFormat);
    final needsSymbols = widget.coordFormat != CoordFormat.degDec;

    return Padding(
      padding: EdgeInsets.fromLTRB(
          24, 20, 24, MediaQuery.of(context).viewInsets.bottom + 24),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // ── Header ──────────────────────────────────────────────────────
          Text(widget.existing != null ? 'Edit Waypoint' : 'Add Waypoint',
              style: TextStyle(
                  color: _cText, fontSize: 18, fontWeight: FontWeight.w600)),
          const SizedBox(height: 20),

          // ── Name ────────────────────────────────────────────────────────
          TextField(
            controller: _nameCtrl,
            style: TextStyle(color: _cText),
            decoration: _dec('Name', 'e.g. Summit KR-001'),
            textCapitalization: TextCapitalization.sentences,
          ),
          const SizedBox(height: 16),

          // ── Latitude ─────────────────────────────────────────────────────
          TextField(
            controller: _latCtrl,
            focusNode: _latFocus,
            style: TextStyle(color: _cText),
            decoration: _dec('Latitude', latHint, errorText: _latError),
            keyboardType: const TextInputType.numberWithOptions(
                signed: true, decimal: true),
          ),
          const SizedBox(height: 12),

          // ── Longitude ────────────────────────────────────────────────────
          TextField(
            controller: _lonCtrl,
            focusNode: _lonFocus,
            style: TextStyle(color: _cText),
            decoration: _dec('Longitude', lonHint, errorText: _lonError),
            keyboardType: const TextInputType.numberWithOptions(
                signed: true, decimal: true),
          ),

          // ── Current position (add only) ─────────────────────────────────
          if (widget.existing == null) ...[
            const SizedBox(height: 8),
            Builder(builder: (_) {
              final fix = widget.lastPosition() != null;
              return TextButton.icon(
                key: const ValueKey('wpUseCurrentPosition'),
                onPressed: fix ? _useCurrentPosition : null,
                style: TextButton.styleFrom(
                  minimumSize: const Size(48, 48),
                  foregroundColor: _cSymFg,
                  disabledForegroundColor: _pal.textFaint,
                  overlayColor: _pal.rippleMuted,
                ),
                icon: const Icon(Icons.my_location, size: 20),
                label: Text(fix ? 'Use current position' : 'Use current position (no GPS fix yet)'),
              );
            }),
          ],

          // ── Symbol buttons (DDM / DMS only) ──────────────────────────────
          if (needsSymbols) ...[
            const SizedBox(height: 10),
            Wrap(
              spacing: 6,
              runSpacing: 4,
              children: ["°", "'", "\"", 'N', 'S', 'E', 'W']
                  .map((s) => TextButton(
                        onPressed: () => _insertSym(s),
                        style: TextButton.styleFrom(
                          minimumSize: const Size(48, 48), // ≥48 dp target
                          padding: const EdgeInsets.symmetric(horizontal: 12),
                          backgroundColor: _cSymBg,
                          foregroundColor: _cSymFg,
                          shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(4)),
                        ),
                        child: Text(s,
                            style: const TextStyle(
                                fontSize: 15, fontWeight: FontWeight.w600)),
                      ))
                  .toList(),
            ),
          ],

          const SizedBox(height: 20),

          // ── Action row ───────────────────────────────────────────────────
          Row(children: [
            if (widget.existing != null)
              TextButton(
                onPressed: _confirmDelete,
                style: TextButton.styleFrom(
                    foregroundColor: _pal.emergency),
                child: const Text('Delete'),
              ),
            const Spacer(),
            TextButton(
              onPressed: () => Navigator.pop(context),
              style: TextButton.styleFrom(foregroundColor: _cCancel),
              child: const Text('Cancel'),
            ),
            const SizedBox(width: 8),
            ElevatedButton(
              style: ElevatedButton.styleFrom(
                backgroundColor: _cSaveBg,
                foregroundColor: _cText,
              ),
              onPressed: _save,
              child: Text(widget.existing != null ? 'Save' : 'Add'),
            ),
          ]),
        ],
      ),
    );
  }

  InputDecoration _dec(String label, String hint, {String? errorText}) {
    return InputDecoration(
      labelText: label,
      hintText: hint,
      errorText: errorText,
      labelStyle: TextStyle(color: _cLabel),
      hintStyle: TextStyle(color: _cHint),
      errorStyle: TextStyle(color: _pal.pick(kDEmg, kN1)),
      enabledBorder: UnderlineInputBorder(
          borderSide: BorderSide(color: _cBorder)),
      focusedBorder: UnderlineInputBorder(
          borderSide: BorderSide(color: _cFocus)),
      errorBorder: UnderlineInputBorder(
          borderSide: BorderSide(color: _pal.pick(kDEmg, kN1))),
      focusedErrorBorder: UnderlineInputBorder(
          borderSide: BorderSide(color: _pal.pick(kDEmg, kN1))),
    );
  }
}
