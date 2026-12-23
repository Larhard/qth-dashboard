// Web path of clusterIndexFor (audit D): no isolates, so builds and big
// derived subsets are time-sliced on the event loop; a release mid-build stops
// it and nothing stale is cached.
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:qth_dashboard/config/tuning.dart';
import 'package:qth_dashboard/map/poi_source.dart';
import 'package:qth_dashboard/models/poi_category.dart';
import 'package:qth_dashboard/refdata/poi_cluster.dart';
import 'package:qth_dashboard/refdata/ref_table.dart';

RefPoiSource _source(int n, int seed) {
  final r = Random(seed);
  final la = Float64List(n), lo = Float64List(n);
  for (var i = 0; i < n; i++) {
    la[i] = -60 + r.nextDouble() * 130;
    lo[i] = -180 + r.nextDouble() * 360;
  }
  return RefPoiSource(PoiCategory.sota, RefTable.fromColumns([for (var i = 0; i < n; i++) 'R$i\tn\t0\t0'], la, lo));
}

void _expectBits(ClusterIndex a, ClusterIndex b) {
  expect(a.length, b.length);
  expect(a.order, b.order);
  expect(a.codes, b.codes);
  expect(a.latPrefixSums, b.latPrefixSums);
  expect(a.lonPrefixSums, b.lonPrefixSums);
}

void main() {
  setUp(() => clusterIndexSliced = true);
  tearDown(() => clusterIndexSliced = false);

  test('sliced build: not ready in the same frame, then equal to the one-shot build', () async {
    final s = _source(40000, 1);
    final f = clusterIndexFor(s, background: false);
    expect(readyClusterIndex(s), isNull, reason: 'built in later event-loop turns');
    final ix = await f;
    expect(readyClusterIndex(s), same(ix));
    expect(identical(clusterIndexFor(s, background: false), f), isTrue, reason: 'cached');
    _expectBits(ix, ClusterIndex(s.lats, s.lons));
  });

  test('release mid-build: stops, resolves empty, caches nothing; asking again rebuilds', () async {
    final s = _source(40000, 2);
    final f = clusterIndexFor(s, background: false);
    releaseClusterIndex(s);
    final stopped = await f;
    expect(stopped.isEmpty, isTrue);
    expect(readyClusterIndex(s), isNull);
    final again = clusterIndexFor(s, background: false);
    expect(identical(again, f), isFalse);
    expect((await again).length, 40000);
    expect(readyClusterIndex(s), isNotNull);
  });

  test('a filtered view whose parent is released mid-build is not cached as empty', () async {
    final root = _source(30000, 3);
    final view = withoutRows(root, Int32List.fromList([for (var i = 0; i < 30000; i += 2) i]));
    final f = clusterIndexFor(view, background: false);
    releaseClusterIndex(root);
    expect((await f).isEmpty, isTrue);
    expect(readyClusterIndex(view), isNull);
    final ix = await clusterIndexFor(view, background: false);
    expect(ix.length, 15000);
    _expectBits(ix, ClusterIndex(view.lats, view.lons));
  });

  test('a big view of a big parent is derived in slices, equal to the one-shot subset', () async {
    const n = MapTuning.clusterSyncSubsetMaxRows + 1000;
    final root = _source(n, 4);
    final base = await clusterIndexFor(root, background: false);
    final view = withoutRows(root, Int32List.fromList([for (var i = 0; i < n; i += 3) i]));
    final f = clusterIndexFor(view, background: false);
    expect(readyClusterIndex(view), isNull, reason: 'not derived in the same frame on the web');
    final ix = await f;
    expect(readyClusterIndex(view), same(ix));
    final v = view as FilteredPoiSource;
    _expectBits(ix, base.subset(v.keep, v.lats, v.lons));
  });

  test('native / tests (not sliced): the same derive stays synchronous', () async {
    clusterIndexSliced = false;
    final root = _source(20000, 5);
    await clusterIndexFor(root, background: false);
    final view = withoutRows(root, Int32List.fromList([0, 1, 2]));
    clusterIndexFor(view, background: false);
    expect(readyClusterIndex(view), isNotNull);
    final other = _source(1000, 6);
    clusterIndexFor(other, background: false);
    expect(readyClusterIndex(other), isNotNull, reason: 'one-shot build, same frame');
  });
}
