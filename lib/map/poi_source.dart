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

import 'dart:typed_data';

import 'package:flutter/foundation.dart' show compute, kIsWeb;

import '../models/city.dart';
import '../models/poi_category.dart';
import '../models/poi_hit.dart';
import '../models/poi_user_data.dart';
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
  String label(int index) => table.row(index).ref;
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

/// The cluster index of [source], built once per data object. Built in a
/// background isolate on native platforms (SOTA ≈ 50 ms); on web [compute]
/// runs inline. The index shares [source]'s coordinate arrays (the isolate
/// sends back only the sort order and prefix sums).
///
/// A [FilteredPoiSource]'s index is derived from its root's index in O(n)
/// ([ClusterIndex.subset], no re-sort) — synchronously when the root's index
/// is ready, so a filter change shows in the same frame.
Future<ClusterIndex> clusterIndexFor(PoiSource source, {bool? background}) {
  final data = source.data;
  final cached = _indexCache[data];
  if (cached != null) return cached;
  if (source is FilteredPoiSource) {
    final base = _ready[source.root.data];
    if (base != null) {
      final ix = _ready[data] = base.subset(source.keep, source.lats, source.lons);
      return _indexCache[data] = Future.value(ix);
    }
    return _indexCache[data] = clusterIndexFor(source.root, background: background)
        .then((b) => _ready[data] = b.subset(source.keep, source.lats, source.lons));
  }
  return _indexCache[data] =
      _buildIndex(source.lats, source.lons, background ?? !kIsWeb).then((ix) => _ready[data] = ix);
}

/// The index if [clusterIndexFor] has already finished for [source], else null.
ClusterIndex? readyClusterIndex(PoiSource source) => _ready[source.data];
final _ready = Expando<ClusterIndex>('clusterIndexReady');

Future<ClusterIndex> _buildIndex(Float64List lats, Float64List lons, bool background) async {
  if (!background) return ClusterIndex(lats, lons);
  final ix = await compute(_buildIndexIsolate, (lats, lons));
  return ix.withCoords(lats, lons);
}

ClusterIndex _buildIndexIsolate((Float64List, Float64List) a) => ClusterIndex(a.$1, a.$2).withoutCoords();
