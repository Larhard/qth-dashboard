/// POI data for the map, independent of how the app loads it.
///
/// The map can't import `ReferenceService` / `CityService` (they use dart:io,
/// GetStorage, platform channels — not web-safe, and the web planner gets its
/// tables differently). Instead the phone and web slices hand the map a list
/// of [PoiSource]s built from data they already hold:
///
/// ```dart
/// RefPoiSource(PoiCategory.sota, table)        // a loaded RefTable
/// CityPoiSource(PoiCategory.port, portsList)   // a List<City>
/// ```
///
/// Sources are cheap value objects (equal when they wrap the same data
/// object), so they may be re-created on every build. Each source's
/// [ClusterIndex] is built once per data object and cached ([clusterIndexFor]).
library;

import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show compute, kIsWeb, visibleForTesting;

import '../config/tuning.dart';
import '../models/city.dart';
import '../models/poi_category.dart';
import '../models/poi_hit.dart';
import '../models/poi_user_data.dart';
import '../refdata/playgrounds.dart' show restrictedPlaygroundRows;
import '../refdata/poi_cluster.dart';
import '../refdata/ref_table.dart';

/// One category's points as parallel coordinate arrays plus on-demand records.
sealed class PoiSource {
  const PoiSource(this.category);

  final PoiCategory category;

  Float64List get lats;
  Float64List get lons;

  /// The object that owns the data — sources over the same object are equal
  /// and share one cluster index.
  Object get data;

  int get length => lats.length;

  /// Short tag drawn next to a single point on the map (reference / name).
  String label(int index);

  /// Full hit for a tapped point; distance / bearing from ([fromLat], [fromLon]).
  PoiHit hit(int index, double fromLat, double fromLon);

  /// Rows (ascending) whose activation key is in [refs], ignoring ASCII case.
  /// Only program references can be activated; cities / ports return none.
  Int32List activatedRows(Set<String> refs) => Int32List(0);

  /// The unfiltered source this one views ([FilteredPoiSource]), else itself.
  PoiSource get root => this;

  /// Row in [root] of row [index] of this source.
  int rootIndex(int index) => index;

  /// Row of this source showing [root] row [rootRow]; null if filtered out.
  int? indexOfRoot(int rootRow) => rootRow >= 0 && rootRow < length ? rootRow : null;

  /// Key matched against activated refs (`HamRef.ref`) — null for cities / ports.
  String? activationKey(int index) => null;

  /// The POI's id for favourites / notes (see `poi_user_data.dart`):
  /// [poiRefId] for references, [poiPlaceId] (label + coordinates) for any
  /// other kind of POI.
  String userId(int index) => poiPlaceId(label(index), lats[index], lons[index]);

  /// Rows (ascending) whose [userId] is in [ids] (normalised ids). The
  /// default computes every row's id (O(n)) — sources override it with an
  /// index. Called only when the category has favourites, and cached by the
  /// map per revision.
  Int32List rowsWithUserIds(Set<String> ids) {
    if (ids.isEmpty) return Int32List(0);
    final out = <int>[];
    for (var i = 0; i < length; i++) {
      if (ids.contains(userId(i))) out.add(i);
    }
    return Int32List.fromList(out);
  }

  @override
  bool operator ==(Object other) =>
      other is PoiSource && other.category == category && identical(other.data, data);

  @override
  int get hashCode => Object.hash(category, identityHashCode(data));
}

/// An amateur-radio program table.
class RefPoiSource extends PoiSource {
  final RefTable table;
  const RefPoiSource(super.category, this.table);

  @override
  Object get data => table;
  @override
  Float64List get lats => table.lats;
  @override
  Float64List get lons => table.lons;
  @override
  String label(int index) => refLabel(category, table, index);
  @override
  PoiHit hit(int index, double fromLat, double fromLon) =>
      PoiHit.ref(category, table.row(index), fromLat, fromLon);
  @override
  RefPoiSource get root => this;
  @override
  // Case-insensitive: imported refs are upper-cased, some tables (llota) use
  // lower-case codes.
  Int32List activatedRows(Set<String> refs) => table.rowsWithRefsIgnoreCase(refs);
  @override
  String? activationKey(int index) => table.row(index).ref;
  @override
  String userId(int index) => poiRefId(table.row(index).ref);
  @override
  // Ids are normalised (ASCII upper case) — the same fold as the table scan.
  Int32List rowsWithUserIds(Set<String> ids) => table.rowsWithRefsIgnoreCase(ids);
}

/// Map tag of a table row: the reference code for programs; for amenities
/// (playgrounds, whose "code" is an OSM id) the name, usually empty.
String refLabel(PoiCategory c, RefTable t, int row) =>
    c.kind == PoiKind.amenity ? t.row(row).name : t.row(row).ref;

/// Some rows of a [RefTable] as an independent source (its own root and
/// cluster index) — the playgrounds without the restricted ones. Unlike a
/// [FilteredPoiSource] (a temporary view the activation filter makes), it is
/// a base the other filters can be applied to. Get it via [publicPlaygrounds]
/// (cached per table, so equal across rebuilds).
class RefSubsetPoiSource extends PoiSource {
  final RefTable table;

  /// Table rows kept, ascending.
  final Int32List rows;
  final Float64List _lats, _lons;

  RefSubsetPoiSource._(super.category, this.table, this.rows, this._lats, this._lons);

  factory RefSubsetPoiSource(PoiCategory c, RefTable t, Int32List rows) {
    final la = Float64List(rows.length), lo = Float64List(rows.length);
    for (var k = 0; k < rows.length; k++) {
      la[k] = t.lats[rows[k]];
      lo[k] = t.lons[rows[k]];
    }
    return RefSubsetPoiSource._(c, t, rows, la, lo);
  }

  @override
  Object get data => this;
  @override
  Float64List get lats => _lats;
  @override
  Float64List get lons => _lons;
  @override
  String label(int index) => refLabel(category, table, rows[index]);
  @override
  PoiHit hit(int index, double fromLat, double fromLon) =>
      PoiHit.ref(category, table.row(rows[index]), fromLat, fromLon);
  @override
  String? activationKey(int index) => table.row(rows[index]).ref;
  @override
  String userId(int index) => poiRefId(table.row(rows[index]).ref);
  @override
  Int32List activatedRows(Set<String> refs) => _map(table.rowsWithRefsIgnoreCase(refs));
  @override
  Int32List rowsWithUserIds(Set<String> ids) => _map(table.rowsWithRefsIgnoreCase(ids));

  /// Index in this source of table row [tableRow], or null.
  int? indexOfTableRow(int tableRow) {
    var lo = 0, hi = rows.length - 1;
    while (lo <= hi) {
      final mid = (lo + hi) >> 1;
      final v = rows[mid];
      if (v == tableRow) return mid;
      v < tableRow ? lo = mid + 1 : hi = mid - 1;
    }
    return null;
  }

  Int32List _map(Int32List tableRows) {
    final out = <int>[];
    for (final r in tableRows) {
      final i = indexOfTableRow(r);
      if (i != null) out.add(i);
    }
    return Int32List.fromList(out);
  }
}

final _publicPlaygrounds = Expando<PoiSource>('publicPlaygrounds');

/// [source] (a playground table) without its restricted rows — cached per
/// table, so it stays the same object (same cluster index) across rebuilds.
/// The restricted rows themselves come with the table from the loader
/// isolate (`restrictedPlaygroundRows`, P2-2); here only the kept-row list and
/// its coordinates are made (one O(n) pass, no row decoding). Other sources
/// are returned unchanged.
PoiSource publicPlaygrounds(PoiSource source) {
  if (source is! RefPoiSource || source.category != PoiCategory.playground) return source;
  final t = source.table;
  return _publicPlaygrounds[t] ??= () {
    final drop = restrictedPlaygroundRows(t);
    if (drop.isEmpty) return source;
    final keep = Int32List(t.length - drop.length);
    var d = 0, k = 0;
    for (var i = 0; i < t.length; i++) {
      if (d < drop.length && drop[d] == i) {
        d++;
        continue;
      }
      keep[k++] = i;
    }
    return RefSubsetPoiSource(source.category, t, keep);
  }();
}

/// The map's POI sources after the playground access filter: without
/// restricted playgrounds unless [showRestricted] ([publicPlaygrounds] is
/// cached per table, so the list stays equal across rebuilds).
///
/// Only the view in use keeps its data (P2-7): with restricted playgrounds
/// shown, the public view and its cluster index are dropped; with them
/// hidden, the whole table's cluster index is dropped once the public view's
/// index has been started (derived from it when ready). Toggling back
/// rebuilds the dropped index in the background.
List<PoiSource> applyRestrictedFilter(List<PoiSource> sources, {required bool showRestricted}) {
  final out = <PoiSource>[];
  for (final s in sources) {
    if (s is! RefPoiSource || s.category != PoiCategory.playground) {
      out.add(s);
      continue;
    }
    if (showRestricted) {
      final pub = _publicPlaygrounds[s.table];
      if (pub != null && !identical(pub, s)) {
        _publicPlaygrounds[s.table] = null;
        releaseClusterIndex(pub);
      }
      out.add(s);
    } else {
      final pub = publicPlaygrounds(s);
      if (!identical(pub, s) && readyClusterIndex(s) != null) {
        clusterIndexFor(pub); // derived from the whole table's index…
        releaseClusterIndex(s); // …which is then no longer needed
      }
      out.add(pub);
    }
  }
  return out;
}

/// Cities / ports. The coordinate arrays are derived once per list (cached).
class CityPoiSource extends PoiSource {
  final List<City> cities;
  const CityPoiSource(super.category, this.cities);

  static final _coords = Expando<(Float64List, Float64List)>('cityCoords');

  (Float64List, Float64List) get _arrays => _coords[cities] ??= (
        Float64List.fromList([for (final c in cities) c.lat]),
        Float64List.fromList([for (final c in cities) c.lon]),
      );

  @override
  Object get data => cities;
  @override
  Float64List get lats => _arrays.$1;
  @override
  Float64List get lons => _arrays.$2;
  @override
  String label(int index) => cities[index].name;
  @override
  PoiHit hit(int index, double fromLat, double fromLon) =>
      PoiHit.city(category, cities[index], fromLat, fromLon);

  static final _ids = Expando<Map<String, int>>('cityUserIds');

  @override
  String userId(int index) {
    final c = cities[index];
    return poiPlaceId(c.name, c.lat, c.lon);
  }

  @override
  Int32List rowsWithUserIds(Set<String> ids) {
    if (ids.isEmpty) return Int32List(0);
    // id → row, built once per list (only for categories with favourites).
    final m = _ids[cities] ??= {for (var i = cities.length - 1; i >= 0; i--) userId(i): i};
    final rows = [for (final id in ids) m[id]].whereType<int>().toList()..sort();
    return Int32List.fromList(rows);
  }
}

/// [root] without some of its rows (POIs hidden by the activation filter or
/// "Favourites only") — a compact copy of the kept coordinates plus an index
/// remap, so the cluster index and its counts cover only the kept points.
/// Every instance is its own data object (own cluster index, derived from
/// the root's in O(n)); create one per filter change, not per frame
/// ([withoutRows] / [onlyRows]). Works over any kind of source.
class FilteredPoiSource extends PoiSource {
  @override
  final PoiSource root;

  /// Row in [root] of each kept row, ascending.
  final Int32List keep;
  final Float64List _lats, _lons;

  FilteredPoiSource._(this.root, this.keep, this._lats, this._lons) : super(root.category);

  @override
  Float64List get lats => _lats;
  @override
  Float64List get lons => _lons;

  @override
  Object get data => this;
  @override
  int rootIndex(int index) => keep[index];
  @override
  int? indexOfRoot(int rootRow) {
    var lo = 0, hi = keep.length - 1;
    while (lo <= hi) {
      final mid = (lo + hi) >> 1;
      final v = keep[mid];
      if (v == rootRow) return mid;
      v < rootRow ? lo = mid + 1 : hi = mid - 1;
    }
    return null;
  }
  @override
  String? activationKey(int index) => root.activationKey(keep[index]);
  @override
  String userId(int index) => root.userId(keep[index]);
  @override
  Int32List activatedRows(Set<String> refs) => _mapRows(root.activatedRows(refs));
  @override
  Int32List rowsWithUserIds(Set<String> ids) => _mapRows(root.rowsWithUserIds(ids));

  Int32List _mapRows(Int32List rootRows) {
    final out = <int>[];
    for (final r in rootRows) {
      final i = indexOfRoot(r);
      if (i != null) out.add(i);
    }
    return Int32List.fromList(out);
  }

  @override
  String label(int index) => root.label(keep[index]);
  @override
  PoiHit hit(int index, double fromLat, double fromLon) => root.hit(keep[index], fromLat, fromLon);
}

/// Unfiltered [source] minus its rows in [drop] (ascending, as from
/// [PoiSource.activatedRows]); [source]'s root itself when nothing is dropped.
PoiSource withoutRows(PoiSource source, Int32List drop) {
  final base = source.root;
  final n = base.length;
  // Count distinct in-range drops (tolerates duplicates / stale rows).
  var dropped = 0;
  for (var j = 0; j < drop.length; j++) {
    final r = drop[j];
    if (r >= 0 && r < n && (j == 0 || r != drop[j - 1])) dropped++;
  }
  if (dropped == 0) return base;
  final keep = Int32List(n - dropped);
  var d = 0, k = 0;
  for (var i = 0; i < n; i++) {
    while (d < drop.length && drop[d] < i) {
      d++;
    }
    if (d < drop.length && drop[d] == i) continue;
    keep[k++] = i;
  }
  return _view(base, keep);
}

/// Only rows [keep] (ascending) of unfiltered [source]; its root when every
/// row is kept.
PoiSource onlyRows(PoiSource source, Int32List keep) {
  final base = source.root;
  final n = base.length;
  final rows = <int>[];
  for (var j = 0; j < keep.length; j++) {
    final r = keep[j];
    if (r >= 0 && r < n && (rows.isEmpty || r > rows.last)) rows.add(r);
  }
  if (rows.length == n) return base;
  return _view(base, Int32List.fromList(rows));
}

FilteredPoiSource _view(PoiSource base, Int32List keep) {
  final la = Float64List(keep.length), lo = Float64List(keep.length);
  final bl = base.lats, bo = base.lons;
  for (var k = 0; k < keep.length; k++) {
    la[k] = bl[keep[k]];
    lo[k] = bo[keep[k]];
  }
  return FilteredPoiSource._(base, keep, la, lo);
}

final _indexCache = Expando<Future<ClusterIndex>>('clusterIndex');

/// Whether [clusterIndexFor] may use background isolates by default (native:
/// yes; web: there are none). Tests running in fake async set it to false.
@visibleForTesting
bool clusterIndexInBackground = !kIsWeb;

/// Whether a build that does not go to an isolate is time-sliced on the event
/// loop ([ClusterIndex.buildSliced], slices of [PlannerTuning.webWorkSliceMs])
/// instead of running in one go. Web: yes — there are no isolates, and the
/// playground table (1 M points) would otherwise block the page for one long
/// task. Native: no (builds go to isolates; tests that pass
/// `background: false` get the one-shot build).
@visibleForTesting
bool clusterIndexSliced = kIsWeb;

/// The cluster index of [source], built once per data object. Built in a
/// background isolate on native platforms (SOTA ≈ 50 ms); on web in
/// time-sliced steps on the event loop ([clusterIndexSliced]) — the map keeps
/// its last drawn state for the category (or nothing) until it is ready. The
/// index shares [source]'s coordinate arrays (the isolate sends back only the
/// sort order and prefix sums).
///
/// [releaseClusterIndex] during a sliced build stops it; its future then
/// completes with an empty index that is never cached, so whoever waits for
/// it just asks again ([clusterIndexFor] starts a new build).
///
/// A filtered view ([FilteredPoiSource], the public playgrounds
/// [RefSubsetPoiSource]) gets its index from its parent's when that is ready
/// (no re-sort): a small view ([MapTuning.clusterFreshIndexMaxRows]) gets a
/// fresh index of its own; a view of a parent up to
/// [MapTuning.clusterSyncSubsetMaxRows] points is derived synchronously, so a
/// filter change shows in the same frame; a bigger one (playgrounds) in a
/// background isolate, while the map keeps showing its last state (P2-3).
Future<ClusterIndex> clusterIndexFor(PoiSource source, {bool? background}) {
  final data = source.data;
  final cached = _indexCache[data];
  if (cached != null) return cached;
  final bg = background ?? clusterIndexInBackground;
  final token = _tokens[data] = _BuildToken();
  if (source is RefSubsetPoiSource) {
    final base = _ready[source.table];
    if (base != null) return _store(data, _deriveIndex(source, base, source.rows, bg, token));
  }
  if (source is FilteredPoiSource) {
    final base = _ready[source.root.data];
    if (base != null) return _store(data, _deriveIndex(source, base, source.keep, bg, token));
    return _store(
        data,
        clusterIndexFor(source.root, background: background).then<ClusterIndex>((b) =>
            // The parent's build was released: so is this one (asked again later).
            identical(b, _released) ? b : _deriveIndex(source, b, source.keep, bg, token)));
  }
  if (bg) return _store(data, _buildInIsolate(source.lats, source.lons));
  if (clusterIndexSliced) return _store(data, _sliced(ClusterIndexBuilder(source.lats, source.lons), token));
  return _store(data, ClusterIndex(source.lats, source.lons));
}

/// Caches [r] as [data]'s index: a ready one at once (same frame), a pending
/// one when it lands — unless [releaseClusterIndex] dropped it meanwhile. A
/// build stopped by a release ([_released]) is never cached.
Future<ClusterIndex> _store(Object data, FutureOr<ClusterIndex> r) {
  if (r is ClusterIndex) {
    _ready[data] = r;
    return _indexCache[data] = Future.value(r);
  }
  late final Future<ClusterIndex> f;
  f = r.then((ix) {
    if (identical(_indexCache[data], f)) {
      if (identical(ix, _released)) {
        _indexCache[data] = null;
        _tokens[data] = null;
      } else {
        _ready[data] = ix;
      }
    }
    return ix;
  });
  return _indexCache[data] = f;
}

/// Cancellation flag of one [clusterIndexFor] build (set by
/// [releaseClusterIndex]); only time-sliced builds look at it.
class _BuildToken {
  bool cancelled = false;
}

final _tokens = Expando<_BuildToken>('clusterBuildToken');

/// What a released time-sliced build completes with: an empty index, never
/// cached (see [_store]).
final ClusterIndex _released = ClusterIndex(Float64List(0), Float64List(0));

/// [b] run in time slices on the event loop; [_released] if [token] is
/// cancelled before it finishes.
Future<ClusterIndex> _sliced(ClusterIndexBuilder b, _BuildToken token) =>
    ClusterIndex.buildSliced(b, cancelled: () => token.cancelled).then((ix) => ix ?? _released);

/// [source]'s index from its parent's [base] index (see [clusterIndexFor]).
FutureOr<ClusterIndex> _deriveIndex(
    PoiSource source, ClusterIndex base, Int32List keep, bool background, _BuildToken token) {
  if (keep.length <= MapTuning.clusterFreshIndexMaxRows) return ClusterIndex(source.lats, source.lons);
  if (base.length <= MapTuning.clusterSyncSubsetMaxRows) return base.subset(keep, source.lats, source.lons);
  final lats = source.lats, lons = source.lons;
  if (background) {
    return compute(_subsetIsolate, (base.orderOnly(), keep, lats, lons)).then((ix) => ix.withCoords(lats, lons));
  }
  if (clusterIndexSliced) return _sliced(ClusterIndexBuilder.subset(base, keep, lats, lons), token);
  return base.subset(keep, lats, lons);
}

ClusterIndex _subsetIsolate((ClusterIndex, Int32List, Float64List, Float64List) a) =>
    a.$1.subset(a.$2, a.$3, a.$4).withoutCoords();

/// Uses [index] as [source]'s cluster index (one restored from the web
/// planner's table cache, [ClusterIndex.fromBinary]) instead of building it;
/// a build in progress is stopped. No-op when an index is already ready.
void seedClusterIndex(PoiSource source, ClusterIndex index) {
  final data = source.data;
  if (_ready[data] != null) return;
  _tokens[data]?.cancelled = true;
  _tokens[data] = null;
  _store(data, index);
}

/// The index if [clusterIndexFor] has already finished for [source], else null.
ClusterIndex? readyClusterIndex(PoiSource source) => _ready[source.data];
final _ready = Expando<ClusterIndex>('clusterIndexReady');

/// Forgets [source]'s cluster index (built or building) so its memory can be
/// freed; a later [clusterIndexFor] builds it again. A time-sliced build in
/// progress stops at its next slice.
void releaseClusterIndex(PoiSource source) {
  final data = source.data;
  _tokens[data]?.cancelled = true;
  _tokens[data] = null;
  _indexCache[data] = null;
  _ready[data] = null;
}

Future<ClusterIndex> _buildInIsolate(Float64List lats, Float64List lons) async {
  final ix = await compute(_buildIndexIsolate, (lats, lons));
  return ix.withCoords(lats, lons);
}

ClusterIndex _buildIndexIsolate((Float64List, Float64List) a) => ClusterIndex(a.$1, a.$2).withoutCoords();
