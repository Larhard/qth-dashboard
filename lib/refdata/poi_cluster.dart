/// Viewport clustering of large point sets (POI tables, cities). Pure Dart.
///
/// A map must never build one marker per POI for a whole-world view (SOTA has
/// ~172k summits). [ClusterIndex] is built once per point set and answers
/// "what should be drawn in this viewport at this zoom" with at most one
/// [PointCluster] per screen cell of ≈ `cellPx` pixels.
///
/// How: every point gets a Web-Mercator cell at [ClusterIndex.maxLevel]
/// (2^24 cells per axis, ≈2.4 m at the equator) and the points are sorted by
/// the Morton (Z-order) code of that cell, so every coarser cell is a
/// contiguous run. A query walks the quadtree from the root, binary-searching
/// each node's run and pruning empty / off-screen nodes, so its cost depends on
/// what is visible, not on the table size. Prefix sums of lat/lon in that
/// order give any cell's centroid in O(1), and a cell's extent is found by a
/// galloping search, so one precomputed structure serves every zoom level
/// (no per-level caches) and a query never scans all points.
///
/// Codes are 48-bit and kept in doubles (exact below 2^53); bit operations
/// only touch 24-bit halves, so the same results come out on the VM, dart2js
/// and wasm. Everything is deterministic: same input → same clusters in the
/// same order.
library;

import 'dart:math' as math;
import 'dart:typed_data';

/// One drawable item: a cluster of [count] points, or a single point when
/// [count] == 1.
class PointCluster {
  /// Centroid of the cluster's points (the point itself when [count] == 1).
  final double lat, lon;
  final int count;

  /// Index of a representative point in the arrays the index was built from —
  /// the only point when [count] == 1.
  final int index;

  const PointCluster(this.lat, this.lon, this.count, this.index);

  bool get isSingle => count == 1;

  @override
  String toString() => 'PointCluster($lat, $lon, n=$count, #$index)';
}

class ClusterIndex {
  /// Finest grid level (2^24 Web-Mercator cells per axis).
  static const maxLevel = 24;

  /// Web-Mercator latitude limit.
  static const maxLat = 85.05112877980659;

  static const double _two24 = 16777216.0;

  final Float64List _lats, _lons;
  final Int32List _perm; // point indices in Morton order
  final Float64List _codes; // Morton code at maxLevel, ascending (parallel to _perm)
  final Float64List _latSum, _lonSum; // prefix sums in Morton order (length n + 1)

  ClusterIndex._(this._lats, this._lons, this._perm, this._codes, this._latSum, this._lonSum);

  /// Builds the index. Points with non-finite coordinates are skipped; the
  /// arrays are kept (not copied), so don't modify them afterwards.
  factory ClusterIndex(Float64List lats, Float64List lons) {
    final total = math.min(lats.length, lons.length);
    final hiK = Int32List(total), loK = Int32List(total), rows = Int32List(total);
    var n = 0;
    for (var i = 0; i < total; i++) {
      final la = lats[i], lo = lons[i];
      if (!la.isFinite || !lo.isFinite) continue;
      var fx = (lo + 180) * (1 / 360);
      if (fx < 0 || fx >= 1) fx = _mercX(lo);
      final x = (fx * _two24).toInt(); // fx in [0,1) → [0, 2^24)
      final y = _cellOf(_mercY(la), _two24);
      hiK[n] = _interleave(x >> 12, y >> 12);
      loK[n] = _interleave(x & 0xFFF, y & 0xFFF);
      rows[n] = i;
      n++;
    }

    // Stable LSD radix sort of positions by (hi, lo): 4 passes of 12 bits.
    var idx = Int32List(n), tmp = Int32List(n);
    for (var k = 0; k < n; k++) {
      idx[k] = k;
    }
    final bucket = Int32List(4097);
    for (var pass = 0; pass < 4; pass++) {
      final keys = pass < 2 ? loK : hiK;
      final shift = (pass & 1) * 12;
      bucket.fillRange(0, 4097, 0);
      for (var k = 0; k < n; k++) {
        bucket[((keys[k] >> shift) & 0xFFF) + 1]++;
      }
      for (var b = 0; b < 4096; b++) {
        bucket[b + 1] += bucket[b];
      }
      for (var k = 0; k < n; k++) {
        final p = idx[k];
        tmp[bucket[(keys[p] >> shift) & 0xFFF]++] = p;
      }
      final t = idx;
      idx = tmp;
      tmp = t;
    }

    final perm = Int32List(n), codes = Float64List(n);
    final latSum = Float64List(n + 1), lonSum = Float64List(n + 1);
    var sLat = 0.0, sLon = 0.0;
    for (var k = 0; k < n; k++) {
      final p = idx[k], row = rows[p];
      perm[k] = row;
      codes[k] = hiK[p] * _two24 + loK[p];
      latSum[k + 1] = sLat += lats[row];
      lonSum[k + 1] = sLon += lons[row];
    }
    return ClusterIndex._(lats, lons, perm, codes, latSum, lonSum);
  }

  /// The same index over other coordinate arrays holding the same values —
  /// used to drop the copies an isolate sends back ([withoutCoords]) and share
  /// the caller's arrays instead (P9: no duplicate lat/lon per table).
  ClusterIndex withCoords(Float64List lats, Float64List lons) =>
      ClusterIndex._(lats, lons, _perm, _codes, _latSum, _lonSum);

  /// This index without its coordinate arrays (cheap to send between
  /// isolates); call [withCoords] before querying it.
  ClusterIndex withoutCoords() => ClusterIndex._(_empty, _empty, _perm, _codes, _latSum, _lonSum);
  static final _empty = Float64List(0);

  /// Only the Morton order of this index (no coordinates, no prefix sums) —
  /// all [subset] needs; the smallest thing to send to an isolate that
  /// derives a subset. Not queryable.
  ClusterIndex orderOnly() => ClusterIndex._(_empty, _empty, _perm, _codes, _empty, _empty);

  /// The index of only the rows in [keep] (ascending, in-range, as row numbers
  /// of this index's arrays), renumbered 0..keep.length-1 in that order, over
  /// [lats] / [lons] — the kept coordinates in the same order. O(n): reuses
  /// this index's Morton order (no re-sort) and only rebuilds the prefix sums.
  /// Same clusters as `ClusterIndex(lats, lons)`.
  ClusterIndex subset(Int32List keep, Float64List lats, Float64List lons) {
    var rows = 0;
    for (var i = 0; i < _perm.length; i++) {
      if (_perm[i] >= rows) rows = _perm[i] + 1;
    }
    for (var j = 0; j < keep.length; j++) {
      if (keep[j] >= rows) rows = keep[j] + 1;
    }
    final newRow = Int32List(rows)..fillRange(0, rows, -1);
    for (var j = 0; j < keep.length; j++) {
      newRow[keep[j]] = j;
    }
    var n = 0;
    for (var i = 0; i < _perm.length; i++) {
      if (newRow[_perm[i]] >= 0) n++;
    }
    final perm = Int32List(n), codes = Float64List(n);
    final latSum = Float64List(n + 1), lonSum = Float64List(n + 1);
    var sLat = 0.0, sLon = 0.0, k = 0;
    for (var i = 0; i < _perm.length; i++) {
      final r = newRow[_perm[i]];
      if (r < 0) continue;
      perm[k] = r;
      codes[k] = _codes[i];
      latSum[k + 1] = sLat += lats[r];
      lonSum[k + 1] = sLon += lons[r];
      k++;
    }
    return ClusterIndex._(lats, lons, perm, codes, latSum, lonSum);
  }

  /// Number of indexed (finite) points.
  int get length => _perm.length;
  bool get isEmpty => _perm.isEmpty;

  /// Grid level used for [zoom]: cells of ≈ [cellPx] screen pixels with
  /// 256-px tiles (within a factor of √2).
  static int levelFor(double zoom, {double cellPx = 48}) {
    final l = (zoom + math.log(256 / cellPx) / math.ln2).round();
    return l < 0 ? 0 : (l > maxLevel ? maxLevel : l);
  }

  /// Clusters for the viewport at [zoom]. A box with [west] > [east] crosses
  /// the antimeridian; unwrapped longitudes are accepted and a span ≥ 360°
  /// means the whole world. Latitudes are clamped to ±[maxLat]. Every cell
  /// that overlaps the box contributes all its points, so counts may include
  /// points up to one cell outside it.
  List<PointCluster> query({
    required double south,
    required double west,
    required double north,
    required double east,
    required double zoom,
    double cellPx = 48,
  }) {
    if (isEmpty) return const [];
    final level = levelFor(zoom, cellPx: cellPx);
    final size = 1 << level;
    final sz = size.toDouble();
    final ry0 = _cellOf(_mercY(math.max(south, north)), sz);
    final ry1 = _cellOf(_mercY(math.min(south, north)), sz);
    final s = _Search(this, level, ry0, ry1);
    var span = east - west;
    if (span < 0) span += 360;
    if (!(span < 360)) {
      s.run(0, size - 1);
    } else {
      final w = ((west + 180) % 360 + 360) % 360 - 180;
      final e = w + span;
      final cx0 = _cellOf(_mercX(w), sz);
      if (e < 180) {
        s.run(cx0, _cellOf((e + 180) / 360, sz));
      } else {
        final cx1 = _cellOf((e - 180) / 360, sz);
        if (cx1 >= cx0 - 1) {
          s.run(0, size - 1);
        } else {
          s.run(cx0, size - 1);
          s.run(0, cx1);
        }
      }
    }
    return s.out;
  }

  // ---- geometry / bit helpers -------------------------------------------

  static double _mercX(double lon) {
    final x = (((lon + 180) % 360 + 360) % 360) / 360;
    return x < 1 ? x : 0.0; // a tiny negative remainder rounds up to 360
  }

  static double _mercY(double lat) {
    final la = lat < -maxLat ? -maxLat : (lat > maxLat ? maxLat : lat);
    final s = math.sin(la * math.pi / 180);
    return 0.5 - math.log((1 + s) / (1 - s)) / (4 * math.pi);
  }

  static int _cellOf(double v, double size) {
    final c = (v * size).floor();
    final max = size.toInt() - 1;
    return c < 0 ? 0 : (c > max ? max : c);
  }

  static int _spread(int v) {
    v &= 0xFFF;
    v = (v | (v << 8)) & 0x00FF00FF;
    v = (v | (v << 4)) & 0x0F0F0F0F;
    v = (v | (v << 2)) & 0x33333333;
    return (v | (v << 1)) & 0x55555555;
  }

  static int _compact(int v) {
    v &= 0x55555555;
    v = (v | (v >> 1)) & 0x33333333;
    v = (v | (v >> 2)) & 0x0F0F0F0F;
    v = (v | (v >> 4)) & 0x00FF00FF;
    return (v | (v >> 8)) & 0x0000FFFF;
  }

  static int _interleave(int x, int y) => _spread(x) | (_spread(y) << 1);

  static final List<double> _pow4 = [for (var i = 0, v = 1.0; i <= maxLevel; i++, v *= 4) v];
}

/// One query: quadtree descent over the Morton-sorted points, emitting one
/// cluster per target-level cell inside [rx0..rx1]×[ry0..ry1].
class _Search {
  final ClusterIndex ix;
  final int level; // target level
  final int ry0, ry1;
  final Float64List keys;
  final double div; // key → target-level cell code
  int rx0 = 0, rx1 = 0;
  final out = <PointCluster>[];

  static const _smallRun = 8;

  _Search(this.ix, this.level, this.ry0, this.ry1)
      : keys = ix._codes,
        div = ClusterIndex._pow4[ClusterIndex.maxLevel - level];

  void run(int x0, int x1) {
    rx0 = x0;
    rx1 = x1;
    _visit(0, 0, 0, 0, 0, keys.length);
  }

  void _visit(int l, double code, int px, int py, int lo, int hi) {
    if (lo >= hi) return;
    final s = 1 << (level - l);
    final x0 = px * s, y0 = py * s, x1 = x0 + s - 1, y1 = y0 + s - 1;
    if (x1 < rx0 || x0 > rx1 || y1 < ry0 || y0 > ry1) return;
    if (l == level || (x0 >= rx0 && x1 <= rx1 && y0 >= ry0 && y1 <= ry1)) {
      _emit(lo, hi, false);
      return;
    }
    if (hi - lo <= _smallRun) {
      _emit(lo, hi, true);
      return;
    }
    final unit = ClusterIndex._pow4[ClusterIndex.maxLevel - l - 1];
    final base = code * 4;
    var from = lo;
    for (var q = 0; q < 4; q++) {
      final child = base + q;
      final to = q == 3 ? hi : _lowerBound(from, hi, (child + 1) * unit);
      _visit(l + 1, child, px * 2 + (q & 1), py * 2 + (q >> 1), from, to);
      from = to;
    }
  }

  /// First index in [lo, hi) whose key is ≥ [v] (hi if none).
  int _lowerBound(int lo, int hi, double v) {
    while (lo < hi) {
      final mid = (lo + hi) >> 1;
      if (keys[mid] < v) {
        lo = mid + 1;
      } else {
        hi = mid;
      }
    }
    return lo;
  }

  /// Like [_lowerBound] but galloping from [lo]: cost grows with the distance
  /// to the answer, so walking a run of cells is O(cells · log run).
  int _gallop(int lo, int hi, double v) {
    var step = 1;
    var prev = lo;
    while (lo + step < hi && keys[lo + step] < v) {
      prev = lo + step;
      step <<= 1;
    }
    return _lowerBound(prev, math.min(lo + step, hi), v);
  }

  bool _inRect(double code) {
    final hi = (code / ClusterIndex._two24).floor();
    final lo = (code - hi * ClusterIndex._two24).toInt();
    final x = ClusterIndex._compact(lo) | (ClusterIndex._compact(hi) << 12);
    final y = ClusterIndex._compact(lo >> 1) | (ClusterIndex._compact(hi >> 1) << 12);
    return x >= rx0 && x <= rx1 && y >= ry0 && y <= ry1;
  }

  /// Emits the target-level cells of the points keys[lo, hi); [test] checks
  /// each cell against the rectangle (otherwise the run is known to be inside).
  void _emit(int lo, int hi, bool test) {
    final perm = ix._perm, latSum = ix._latSum, lonSum = ix._lonSum;
    var k = lo;
    while (k < hi) {
      final cell = (keys[k] / div).floorToDouble();
      final end = _gallop(k, hi, (cell + 1) * div);
      if (!test || _inRect(cell)) {
        final first = perm[k];
        final cnt = end - k;
        if (cnt == 1) {
          out.add(PointCluster(ix._lats[first], ix._lons[first], 1, first));
        } else {
          out.add(PointCluster(
              (latSum[end] - latSum[k]) / cnt, (lonSum[end] - lonSum[k]) / cnt, cnt, first));
        }
      }
      k = end;
    }
  }
}
