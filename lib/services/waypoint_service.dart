import 'package:get_storage/get_storage.dart';
import '../models/waypoint.dart';
import '../utils/gpx_utils.dart';
import '../utils/waypoint_import.dart';

/// Two independent tracking concepts:
///
///  emergency (MOB) — set by the MOB button; used for life-safety tracking.
///  active (navigation) — set from the Waypoints list; used for route guidance.
///
/// Both can be shown simultaneously in the UI.
class WaypointService {
  WaypointService._();
  static final instance = WaypointService._();

  static final _store = GetStorage();
  static const _listKey   = 'waypoints';
  static const _activeKey = 'active_waypoint';
  static const _emerKey   = 'emergency_waypoint';

  final List<Waypoint> _waypoints = [];
  String? _activeId;     // navigation waypoint (from list)
  String? _emergencyId;  // MOB / emergency waypoint

  List<Waypoint> get waypoints => List.unmodifiable(_waypoints);
  String? get activeId     => _activeId;
  String? get emergencyId  => _emergencyId;

  Waypoint? get active {
    if (_activeId == null) return null;
    for (final w in _waypoints) {
      if (w.id == _activeId) return w;
    }
    return null;
  }

  Waypoint? get emergency {
    if (_emergencyId == null) return null;
    for (final w in _waypoints) {
      if (w.id == _emergencyId) return w;
    }
    return null;
  }

  void load() {
    final raw = _store.read<List>(_listKey) ?? [];
    _waypoints.clear();
    for (final e in raw) {
      try {
        _waypoints.add(Waypoint.fromJson(Map<String, dynamic>.from(e as Map)));
      } catch (_) {}
    }
    _activeId = _store.read<String>(_activeKey);
    _emergencyId = _store.read<String>(_emerKey);
    // Purge stale IDs
    if (_activeId != null && !_waypoints.any((w) => w.id == _activeId)) {
      _activeId = null;
      _store.remove(_activeKey);
    }
    if (_emergencyId != null && !_waypoints.any((w) => w.id == _emergencyId)) {
      _emergencyId = null;
      _store.remove(_emerKey);
    }
  }

  /// A new waypoint id: the creation time in ms, bumped past every existing
  /// id so two waypoints made in the same millisecond never share one (the
  /// list keys rows by id).
  String _newId() {
    var id = DateTime.now().millisecondsSinceEpoch;
    for (final w in _waypoints) {
      final n = int.tryParse(w.id);
      if (n != null && n >= id) id = n + 1;
    }
    return '$id';
  }

  // ── Emergency / MOB ────────────────────────────────────────────────────────

  /// Called by the MOB button — creates an emergency waypoint and sets it as
  /// the active emergency target.  The waypoint is also added to the list so
  /// the user can rename / review it later.
  Waypoint addEmergency(double lat, double lon) {
    final w = Waypoint(
      id: _newId(),
      name: 'MOB ${_waypoints.where((w) => w.isEmergency).length + 1}',
      lat: lat,
      lon: lon,
      timestamp: DateTime.now(),
      isEmergency: true,
    );
    _waypoints.insert(0, w);
    _emergencyId = w.id;
    _persist();
    _store.write(_emerKey, _emergencyId);
    return w;
  }

  void clearEmergency() {
    _emergencyId = null;
    _store.remove(_emerKey);
  }

  // ── Navigation (from list) ─────────────────────────────────────────────────

  /// Add a manually entered waypoint (waypoints screen +).
  Waypoint addManual(String name, double lat, double lon) {
    final w = Waypoint(
      id: _newId(),
      name: name.trim().isEmpty ? 'WPT ${_waypoints.length + 1}' : name.trim(),
      lat: lat,
      lon: lon,
      timestamp: DateTime.now(),
    );
    _waypoints.insert(0, w);
    _persist();
    return w;
  }

  /// Navigate to a point picked elsewhere (Nearby POI list): reuses a saved
  /// waypoint with the same name at the same spot (~1 m), otherwise adds one,
  /// and makes it the active navigation target. MOB tracking is unaffected.
  Waypoint navigateTo(String name, double lat, double lon) {
    final n = name.trim();
    Waypoint? w;
    for (final e in _waypoints) {
      if (!e.isEmergency && e.name == n && (e.lat - lat).abs() < 1e-5 && (e.lon - lon).abs() < 1e-5) {
        w = e;
        break;
      }
    }
    w ??= addManual(n, lat, lon);
    setActive(w.id);
    return w;
  }

  /// Set a navigation target from the waypoints list.
  /// Does NOT affect the emergency (MOB) tracking.
  void setActive(String id) {
    if (_waypoints.any((w) => w.id == id)) {
      _activeId = id;
      _store.write(_activeKey, id);
    }
  }

  void deactivate() {
    _activeId = null;
    _store.remove(_activeKey);
  }

  void rename(String id, String name) {
    final trimmed = name.trim();
    if (trimmed.isEmpty) return;
    for (final w in _waypoints) {
      if (w.id == id) {
        w.name = trimmed;
        _persist();
        return;
      }
    }
  }

  void updateCoords(String id, double lat, double lon) {
    for (final w in _waypoints) {
      if (w.id == id) {
        w.lat = lat;
        w.lon = lon;
        _persist();
        return;
      }
    }
  }

  // ── Import highlighting & undo ────────────────────────────────────────────
  final List<String> _lastImportIds = [];
  // Newly added points (green NEW badge).
  final Set<String>  _newlyAddedIds = {};
  // Existing points where the import found a match and skipped (amber DUPE badge).
  final Set<String>  _dupFoundIds   = {};

  Set<String> get newlyAddedIds => Set.unmodifiable(_newlyAddedIds);
  Set<String> get dupFoundIds   => Set.unmodifiable(_dupFoundIds);
  bool        get canUndoImport => _lastImportIds.isNotEmpty;

  void clearImportHighlights() {
    _newlyAddedIds.clear();
    _dupFoundIds.clear();
    _lastImportIds.clear();
  }

  void undoLastImport() {
    for (final id in List.of(_lastImportIds)) {
      remove(id);
    }
    _lastImportIds.clear();
    _newlyAddedIds.clear();
    _dupFoundIds.clear();
  }

  // ── Shared ─────────────────────────────────────────────────────────────────

  void remove(String id) {
    _waypoints.removeWhere((w) => w.id == id);
    if (_activeId == id) {
      _activeId = null;
      _store.remove(_activeKey);
    }
    if (_emergencyId == id) {
      _emergencyId = null;
      _store.remove(_emerKey);
    }
    _newlyAddedIds.remove(id);
    _dupFoundIds.remove(id);
    _lastImportIds.remove(id);
    _persist();
  }

  // Called by ReorderableListView.onReorderItem — index is already adjusted.
  void reorder(int oldIndex, int newIndex) {
    final w = _waypoints.removeAt(oldIndex);
    _waypoints.insert(newIndex, w);
    _persist();
  }

  /// Import parsed GPX waypoints using the pure [WaypointImporter] planner.
  /// Applies the plan: assigns IDs, sets NEW/DUPE highlight badges, persists.
  ({int added, int skipped, int renamed}) importWaypoints(List<GpxWaypoint> items) {
    _lastImportIds.clear();
    _newlyAddedIds.clear();
    _dupFoundIds.clear();

    final planResult = WaypointImporter.plan(
      existing: [
        for (final w in _waypoints)
          ExistingWaypoint(id: w.id, name: w.name, lat: w.lat, lon: w.lon),
      ],
      incoming: items,
    );

    _dupFoundIds.addAll(planResult.dupExistingIds);

    for (final p in planResult.toAdd) {
      final id = _newId();
      _waypoints.add(Waypoint(
        id: id, name: p.name, lat: p.lat, lon: p.lon, timestamp: p.time,
      ));
      _newlyAddedIds.add(id);
      _lastImportIds.add(id);
    }
    if (planResult.added > 0) _persist();
    return (
      added: planResult.added,
      skipped: planResult.skipped,
      renamed: planResult.renamed,
    );
  }

  void _persist() {
    _store.write(_listKey, _waypoints.map((w) => w.toJson()).toList());
  }
}
