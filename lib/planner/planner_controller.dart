/// State of the web planner screen: tile source, enabled POI categories (multi-
/// select, loaded in the background), selection, add mode, day/night and the
/// waypoint operations (delegated to [WaypointService], the same store and
/// GPX format the phone uses).
library;

import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:get_storage/get_storage.dart';

import '../config/tuning.dart';
import '../map/map_tiles.dart';
import '../map/poi_source.dart';
import '../models/poi_category.dart';
import '../models/poi_hit.dart';
import '../models/waypoint.dart';
import '../services/gugik_tiles.dart';
import '../services/waypoint_service.dart';
import '../utils/gpx_utils.dart';
import 'planner_data.dart';

/// A saved map view (centre + zoom).
typedef PlannerView = ({double lat, double lon, double zoom});

/// Default view when nothing (valid) is saved.
const PlannerView defaultPlannerView =
    (lat: PlannerTuning.startLat, lon: PlannerTuning.startLon, zoom: PlannerTuning.startZoom);

/// Decodes a stored view; null if missing or invalid (out of range, NaN…).
PlannerView? decodePlannerView(Object? raw) {
  if (raw is! Map) return null;
  final lat = raw['lat'], lon = raw['lon'], zoom = raw['zoom'];
  if (lat is! num || lon is! num || zoom is! num) return null;
  final v = (lat: lat.toDouble(), lon: lon.toDouble(), zoom: zoom.toDouble());
  if (!v.lat.isFinite || !v.lon.isFinite || !v.zoom.isFinite) return null;
  if (v.lat.abs() > 90 || v.zoom < MapTuning.minZoom || v.zoom > MapTuning.maxZoom) return null;
  // Panning across the antimeridian yields unwrapped longitudes — wrap them.
  final wrapped = v.lon.abs() <= 180 ? v.lon : ((v.lon + 180) % 360 + 360) % 360 - 180;
  return (lat: v.lat, lon: wrapped, zoom: v.zoom);
}

Map<String, double> encodePlannerView(PlannerView v) => {'lat': v.lat, 'lon': v.lon, 'zoom': v.zoom};

/// Background map choice.
enum PlannerTiles {
  osm('OpenStreetMap'),
  topo('OpenTopoMap'),
  ortho('Poland – aerial photo (GUGiK)', short: 'Aerial photo (PL)'),
  basemap('Basemap only (offline)');

  /// Menu text.
  final String label;
  final String? _short;
  const PlannerTiles(this.label, {String? short}) : _short = short;

  /// Toolbar text (long labels shortened so the toolbar fits).
  String get shortLabel => _short ?? label;

  MapTiles get tiles => switch (this) {
        PlannerTiles.osm => OnlineTiles.osm,
        PlannerTiles.topo => OnlineTiles.openTopoMap,
        PlannerTiles.ortho => GugikOrtho.tiles,
        PlannerTiles.basemap => const NoTiles(),
      };

  /// The bundled vector basemap is drawn without online tiles, and under the
  /// GUGiK aerial photo: it covers Poland only — outside, the server answers
  /// with an XML error page that flutter_map cannot decode; such tiles are
  /// simply not drawn (no errorImage), so the basemap shows through.
  bool get showBasemap => this == PlannerTiles.basemap || this == PlannerTiles.ortho;
}

class PlannerController extends ChangeNotifier {
  PlannerController({required this.data, GetStorage? store}) : _store = store ?? GetStorage() {
    _dayMode = _store.read<bool>(dayModeKey) ?? true;
    _tiles = PlannerTiles.values.firstWhere((t) => t.name == _store.read<String>(tilesKey),
        orElse: () => PlannerTiles.osm);
    final available = data.categories.toSet();
    final saved = _store.read<List>(enabledKey)?.map((e) => PoiCategory.byId('$e')).whereType<PoiCategory>();
    final initial = (saved ?? defaultCategories).where(available.contains);
    for (final c in PoiCategory.values) {
      if (initial.contains(c)) _enable(c);
    }
    final bar = _store.read<List>(barKey)?.map((e) => PoiCategory.byId('$e')).whereType<PoiCategory>();
    if (bar != null) _bar = [for (final c in bar) if (available.contains(c)) c];
  }

  static const dayModeKey = 'day_mode';
  static const tilesKey = 'planner_tiles';
  static const enabledKey = 'planner_poi_enabled';
  static const viewKey = 'planner_view';

  /// The programs on the top bar, in order (absent: all of them).
  static const barKey = 'planner_bar';

  /// Shown on first start: a planning set — the big activation programs plus
  /// large cities for orientation. Everything else is one click away.
  static const defaultCategories = [
    PoiCategory.cityLarge,
    PoiCategory.sota,
    PoiCategory.pota,
    PoiCategory.wwff,
  ];

  final PlannerData data;
  final GetStorage _store;
  final WaypointService _wps = WaypointService.instance;

  late bool _dayMode;
  late PlannerTiles _tiles;
  final Set<PoiCategory> _enabled = {};
  final Map<PoiCategory, PoiSource> _sources = {};
  final Set<PoiCategory> _loading = {};
  final Set<PoiCategory> _empty = {};
  Future<void> _queue = Future.value();
  PoiHit? _selectedPoi;
  String? _selectedWaypointId;
  bool _addMode = false;
  bool _disposed = false;
  Timer? _viewTimer;
  PlannerView? _pendingView;

  bool get dayMode => _dayMode;
  PlannerTiles get tiles => _tiles;
  bool get addMode => _addMode;
  PoiHit? get selectedPoi => _selectedPoi;
  String? get selectedWaypointId => _selectedWaypointId;

  List<PoiCategory> get categories => data.categories;

  // ── The top bar ("bar programs") ──────────────────────────────────────────
  // The pinned programs show as chips in the user's order, and digits 1–9
  // are the first nine of them: they change only when the user edits the
  // bar (pin, unpin, reorder), never when programs go on or off. A program
  // that is on (by any route: t + letter, picker, palette, solo, 0, an
  // address) but not pinned "emerges" after a divider, in program order,
  // with no digit (its t + letter instead), until it is turned off. Off the
  // bar is not off the map: t + letter, the picker and the palette still
  // reach every program.

  /// Null: the default, every program pinned in [categories] order.
  List<PoiCategory>? _bar;

  /// The pinned programs, in bar order: digits 1–9 are the first nine.
  List<PoiCategory> get pinnedCategories => _bar ?? categories;

  /// On but not pinned: shown after the pinned chips, program order, no
  /// digit.
  List<PoiCategory> get emergedCategories {
    if (_bar == null) return const [];
    final pinned = pinnedCategories;
    return [for (final c in categories) if (_enabled.contains(c) && !pinned.contains(c)) c];
  }

  /// Every chip of the bar: the pinned ones, then the emerged ones.
  List<PoiCategory> get barCategories => [...pinnedCategories, ...emergedCategories];

  /// The user chose the pinned set (else the default: all programs).
  bool get barCustomised => _bar != null;

  bool isPinned(PoiCategory c) => pinnedCategories.contains(c);

  /// Pins [c] to the bar or unpins it. A new pin goes to its program-order
  /// place among the pinned ones (before the first pinned program that
  /// comes after it in [categories]), so WWFF pinned to TOWN PORT SOTA PLAY
  /// lands between SOTA and PLAY; the user can then move it.
  void setPinned(PoiCategory c, bool on) {
    if (on == isPinned(c) || !categories.contains(c)) return;
    final b = [...pinnedCategories];
    if (on) {
      final rank = categories.indexOf(c);
      final at = b.indexWhere((p) => categories.indexOf(p) > rank);
      b.insert(at < 0 ? b.length : at, c);
    } else {
      b.remove(c);
    }
    _setBar(b);
  }

  /// Moves pinned [c] [delta] places along the bar (clamped).
  void movePinned(PoiCategory c, int delta) {
    final b = [...pinnedCategories];
    final i = b.indexOf(c);
    if (i < 0) return;
    final j = (i + delta).clamp(0, b.length - 1);
    if (j == i) return;
    b
      ..removeAt(i)
      ..insert(j, c);
    _setBar(b);
  }

  /// Back to the default bar (every program pinned).
  void resetBar() {
    if (_bar == null) return;
    _bar = null;
    _store.remove(barKey);
    notifyListeners();
  }

  void _setBar(List<PoiCategory> b) {
    _bar = b;
    _store.write(barKey, [for (final c in b) c.id]);
    notifyListeners();
  }
  bool isEnabled(PoiCategory c) => _enabled.contains(c);
  bool isLoading(PoiCategory c) => _loading.contains(c);
  bool isEmpty(PoiCategory c) => _empty.contains(c);
  bool get anyLoading => _loading.isNotEmpty;

  /// Points loaded for [c] (0 while loading / disabled).
  int pointCount(PoiCategory c) => _sources[c]?.length ?? 0;

  /// The loaded (unfiltered) source of [c], or null.
  PoiSource? sourceOf(PoiCategory c) => _sources[c];

  /// Map sources for the enabled, loaded categories (enum order: places under
  /// programs). Instances are reused, so the map keeps its cluster indexes.
  List<PoiSource> get sources => [
        for (final c in PoiCategory.values)
          if (_enabled.contains(c) && _sources[c] != null) _sources[c]!,
      ];

  // ── Settings ──────────────────────────────────────────────────────────────

  void toggleDayMode() {
    _dayMode = !_dayMode;
    _store.write(dayModeKey, _dayMode);
    notifyListeners();
  }

  void setTiles(PlannerTiles t) {
    if (t == _tiles) return;
    _tiles = t;
    _store.write(tilesKey, t.name);
    notifyListeners();
  }

  // ── Map view (restored on the next visit) ─────────────────────────────────

  /// Where the map opens: the last saved view, else [defaultPlannerView].
  PlannerView get initialView => decodePlannerView(_store.read(viewKey)) ?? defaultPlannerView;

  /// The view now (a camera move not yet saved, else [initialView]).
  PlannerView get currentView => _pendingView ?? initialView;

  /// Camera moved: saved once it has been still for
  /// [PlannerTuning.cameraSaveDelayMs] (one write per pan / zoom, not per frame).
  void viewChanged(double lat, double lon, double zoom) {
    _pendingView = (lat: lat, lon: lon, zoom: zoom);
    _viewTimer?.cancel();
    _viewTimer = Timer(const Duration(milliseconds: PlannerTuning.cameraSaveDelayMs), flushView);
  }

  /// Writes a pending view now (also called on dispose).
  void flushView() {
    _viewTimer?.cancel();
    _viewTimer = null;
    final v = _pendingView;
    _pendingView = null;
    if (v == null) return;
    final valid = decodePlannerView(encodePlannerView(v));
    if (valid != null) {
      _store.write(viewKey, encodePlannerView(valid));
      if (!_disposed) settledView.value = valid;
    }
  }

  /// The view after the camera came to rest (set with each save above, so
  /// the same one-shot debounce drives the address bar's /map?lat=…).
  final ValueNotifier<PlannerView?> settledView = ValueNotifier(null);

  // ── POI categories ────────────────────────────────────────────────────────

  void setEnabled(PoiCategory c, bool on) {
    if (on == _enabled.contains(c)) return;
    if (on) {
      _enable(c);
    } else {
      _enabled.remove(c);
      _sources.remove(c);
      data.unload(c);
      if (_selectedPoi?.category == c) _selectedPoi = null;
    }
    _store.write(enabledKey, [for (final e in PoiCategory.values) if (_enabled.contains(e)) e.id]);
    notifyListeners();
  }

  /// The shown categories (enum order).
  Set<PoiCategory> get enabledSet => {for (final c in PoiCategory.values) if (_enabled.contains(c)) c};

  /// Shows exactly [want] (of the available categories): one save, one
  /// notification.
  void setEnabledSet(Iterable<PoiCategory> want) {
    final w = want.toSet().intersection(categories.toSet());
    var changed = false;
    for (final c in categories) {
      final on = w.contains(c);
      if (on == _enabled.contains(c)) continue;
      changed = true;
      if (on) {
        _enable(c);
      } else {
        _enabled.remove(c);
        _sources.remove(c);
        data.unload(c);
        if (_selectedPoi?.category == c) _selectedPoi = null;
      }
    }
    if (!changed) return;
    _store.write(enabledKey, [for (final e in PoiCategory.values) if (_enabled.contains(e)) e.id]);
    notifyListeners();
  }

  // "Show only" (T + letter, Shift+digit) and "all programs" (0) remember
  // the set from before, in memory only.
  PoiCategory? _solo;
  Set<PoiCategory>? _beforeSolo, _beforeAll;

  /// Shows only [c]; the same again (still showing only [c]) brings back
  /// the set from before the first "show only".
  void solo(PoiCategory c) {
    final cur = enabledSet;
    final inSolo = _solo != null && cur.length == 1 && cur.first == _solo;
    if (inSolo && _solo == c && _beforeSolo != null) {
      final back = _beforeSolo!;
      _solo = null;
      _beforeSolo = null;
      setEnabledSet(back);
      return;
    }
    if (!inSolo) _beforeSolo = cur;
    _solo = c;
    setEnabledSet({c});
  }

  /// Every award program on (places and playgrounds as they are); again
  /// (all still on): back to the set from before.
  void toggleAllPrograms() {
    final refs = {for (final c in categories) if (c.isReference) c};
    final cur = enabledSet;
    if (cur.containsAll(refs)) {
      final back = _beforeAll;
      _beforeAll = null;
      if (back != null) setEnabledSet(back);
      return;
    }
    _beforeAll = cur;
    setEnabledSet({...cur, ...refs});
  }

  void _enable(PoiCategory c) {
    _enabled.add(c);
    if (_sources.containsKey(c) || _loading.contains(c)) return;
    _empty.remove(c);
    _loading.add(c);
    // Reads (browser store, table cache) start ahead of the queue
    // ([_prefetchAhead]), but processing goes one category at a time, with a frame in between:
    // on web parsing runs on the main thread, so the progress indicator gets
    // painted and each category appears on the map as soon as it's ready.
    // The cheapest pending one first ([_loadCost]): a page refresh with
    // every program on shows the reference lists in a second or two instead
    // of waiting behind TOWN's parse and the playground index.
    _pendingLoads.add(c);
    _prefetchAhead();
    _queue = _queue.then((_) => _loadNext());
  }

  /// Programs whose reads run ahead of the load queue. Not all of them: each
  /// prefetched program holds its file and cached table until its turn —
  /// with every program on, ~150 MB at once, too much for a phone browser
  /// (2026-12-26). A few overlap the reads well enough.
  static const prefetchAhead = 3;

  /// Starts the reads of the next [prefetchAhead] pending loads (in queue
  /// order; already started ones are no-ops).
  void _prefetchAhead() {
    final next = [..._pendingLoads]..sort(_queueOrder);
    for (final c in next.take(prefetchAhead)) {
      data.prefetch(c);
    }
  }

  static int _queueOrder(PoiCategory a, PoiCategory b) {
    final d = _loadCost(a) - _loadCost(b);
    return d != 0 ? d : a.index - b.index;
  }

  final List<PoiCategory> _pendingLoads = [];

  /// Rough load cost on a page refresh: reference lists restore from the
  /// table cache (tens of ms), city lists parse (TOWN ≈ 2–3 s), playgrounds
  /// build a million-point cluster index (several seconds).
  static int _loadCost(PoiCategory c) => switch (c) {
        PoiCategory.playground => 3,
        PoiCategory.cityLocal => 2,
        PoiCategory.cityRegional || PoiCategory.port => 1,
        _ => 0,
      };

  Future<void> _loadNext() {
    if (_pendingLoads.isEmpty) return Future.value();
    var best = 0;
    for (var i = 1; i < _pendingLoads.length; i++) {
      if (_queueOrder(_pendingLoads[i], _pendingLoads[best]) < 0) best = i;
    }
    final c = _pendingLoads.removeAt(best);
    _prefetchAhead(); // the next ones' reads overlap this load
    return _load(c);
  }

  Future<void> _load(PoiCategory c) async {
    await Future<void>.delayed(const Duration(milliseconds: 16));
    if (_disposed) return;
    PoiSource? src;
    if (_enabled.contains(c)) {
      try {
        src = await data.load(c);
      } catch (e) {
        debugPrint('[planner] ${c.id} failed: $e');
      }
    }
    if (_disposed) return;
    _loading.remove(c);
    if (!_enabled.contains(c)) {
      data.unload(c);
    } else if (src == null || src.length == 0) {
      _empty.add(c);
    } else {
      _sources[c] = src;
    }
    notifyListeners();
  }

  /// Completes when every queued category load has finished (tests).
  Future<void> get idle => _queue;

  // ── Reference lookup (web address /poi/<program>/<ref>) ──────────────────

  /// Reference [ref] (matched like [poiRefId]: trimmed, ASCII letter case
  /// ignored) as POIs.
  ///
  /// With [program]: that program's entry only (its layer is switched on).
  /// Without (a hand-typed /poi/<ref>): every reference program with data —
  /// one code can exist in several (GMA + HEMA, ZLOTA + WWFF…), so nothing
  /// is guessed: the shown layers are scanned, the others loaded once to
  /// look (a scan is ~10 ms for the largest table) and freed again; the
  /// caller switches on the layer the user picks ([setEnabled]).
  Future<List<PoiHit>> findRefs(String ref, {String? program}) async {
    final want = {ref.trim()};
    PoiHit? inSource(PoiCategory c, PoiSource? s) {
      final table = switch (s) { RefPoiSource(:final table) => table, _ => null };
      if (table == null) return null;
      final rows = table.rowsWithRefsIgnoreCase(want);
      if (rows.isEmpty) return null;
      final r = table.row(rows.first);
      return PoiHit.ref(c, r, r.lat, r.lon);
    }

    final available = data.categories.where((c) => c.isReference).toList();
    if (program != null) {
      final p = PoiCategory.byId(program);
      if (p == null || !available.contains(p)) return const [];
      setEnabled(p, true);
      await idle;
      if (_disposed) return const [];
      final hit = inSource(p, _sources[p]);
      return hit == null ? const [] : [hit];
    }
    await idle;
    final hits = <PoiHit>[];
    for (final c in available) {
      if (_disposed) return const [];
      PoiSource? src = _sources[c];
      final loadedHere = src == null && !_enabled.contains(c);
      if (src == null && !loadedHere) continue; // enabled but failed / empty
      if (loadedHere) {
        try {
          src = await data.load(c);
        } catch (e) {
          debugPrint('[planner] ${c.id} failed: $e');
        }
      }
      final hit = inSource(c, src);
      if (hit != null) hits.add(hit);
      // Kept only while switched on (a picked one is switched on by the
      // caller and served from the reference cache again).
      if (loadedHere && !_enabled.contains(c)) data.unload(c);
    }
    return hits;
  }

  // ── Selection / add mode ──────────────────────────────────────────────────

  void selectPoi(PoiHit? hit) {
    _selectedPoi = hit;
    if (hit != null) _selectedWaypointId = null;
    notifyListeners();
  }

  void selectWaypoint(String? id) {
    _selectedWaypointId = id;
    if (id != null) _selectedPoi = null;
    notifyListeners();
  }

  void setAddMode(bool on) {
    if (on == _addMode) return;
    _addMode = on;
    notifyListeners();
  }

  // ── Waypoints ─────────────────────────────────────────────────────────────

  List<Waypoint> get waypoints => _wps.waypoints;
  String? get activeId => _wps.activeId;
  Waypoint? get active => _wps.active;

  /// Adds a waypoint (named "WPT n" if [name] is blank) and selects it.
  Waypoint addWaypoint(double lat, double lon, {String name = ''}) {
    final w = _wps.addManual(name, lat, lon);
    _addMode = false;
    _selectedWaypointId = w.id;
    _selectedPoi = null;
    notifyListeners();
    return w;
  }

  /// "Add as waypoint" from a POI: reuses an identical saved point.
  Waypoint addPoi(PoiHit hit) {
    for (final w in _wps.waypoints) {
      if (!w.isEmergency && w.name == hit.label && (w.lat - hit.lat).abs() < 1e-5 && (w.lon - hit.lon).abs() < 1e-5) {
        selectWaypoint(w.id);
        return w;
      }
    }
    return addWaypoint(hit.lat, hit.lon, name: hit.label);
  }

  void rename(String id, String name) {
    _wps.rename(id, name);
    notifyListeners();
  }

  void moveWaypoint(String id, double lat, double lon) {
    _wps.updateCoords(id, lat, lon);
    notifyListeners();
  }

  void remove(String id) {
    _wps.remove(id);
    if (_selectedWaypointId == id) _selectedWaypointId = null;
    notifyListeners();
  }

  /// [newIndex] already adjusted (ReorderableListView.onReorderItem).
  void reorder(int oldIndex, int newIndex) {
    _wps.reorder(oldIndex, newIndex);
    notifyListeners();
  }

  /// Toggle the highlighted navigation target (drawn with a route marker on
  /// the map; GPX itself has no "active" flag).
  void toggleActive(String id) {
    _wps.activeId == id ? _wps.deactivate() : _wps.setActive(id);
    notifyListeners();
  }

  // ── GPX ───────────────────────────────────────────────────────────────────

  /// GPX 1.1 of all waypoints (same writer as the phone's export).
  String exportGpx() => GpxUtils.build(_wps.waypoints);

  /// Imports GPX text with the phone's duplicate rules. Throws on bad XML.
  ({int added, int skipped, int renamed}) importGpx(String text) {
    final r = _wps.importWaypoints(GpxUtils.parse(text));
    notifyListeners();
    return r;
  }

  @override
  void dispose() {
    flushView();
    _disposed = true;
    settledView.dispose();
    super.dispose();
  }
}
