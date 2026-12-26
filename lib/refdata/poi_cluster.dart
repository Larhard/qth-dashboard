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

import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';

import '../config/tuning.dart';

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

/// Merges clusters of one query whose drawn bubbles would overlap on screen.
///
/// The index groups points by grid cell, and each group is drawn at its
/// centroid — so points either side of a cell edge make two bubbles almost
/// on top of each other ("a dot with several numbers", user report
/// 2026-12-26), while points far apart inside one cell make one. This
/// greedy pass, biggest first, folds every cluster into an already kept one
/// it would overlap ([radiusPx] of each + [gapPx]): counts add up, the
/// position becomes the count-weighted mean, the bigger one's
/// representative stays. Two single points are never merged (at the finest
/// zoom that would make a "2" that can't be zoomed apart). [worldPx]: the
/// map's width in px at the zoom drawn. O(k log k) for k clusters (the
/// visible ones, not all points), via a uniform screen grid.
List<PointCluster> mergeOverlapping(List<PointCluster> cs,
    {required double worldPx, required double Function(int count) radiusPx, double gapPx = 1}) {
  // A bubble that absorbs others moves to their weighted middle and grows
  // (its size is that of its total count, as if grouped so at once), so it
  // may now touch one checked before: repeat until nothing overlaps
  // (normally one or two passes over the visible bubbles).
  var out = cs;
  for (var pass = 0; pass < 8; pass++) {
    final next = _mergePass(out, worldPx: worldPx, radiusPx: radiusPx, gapPx: gapPx);
    if (identical(next, out)) break;
    out = next;
  }
  return out;
}

List<PointCluster> _mergePass(List<PointCluster> cs,
    {required double worldPx, required double Function(int count) radiusPx, required double gapPx}) {
  final n = cs.length;
  if (n < 2) return cs;
  final order = List<int>.generate(n, (i) => i)
    ..sort((a, b) {
      final d = cs[b].count - cs[a].count;
      return d != 0 ? d : a - b; // deterministic
    });
  var total = 0;
  for (final c in cs) {
    total += c.count;
  }
  // No two bubbles further apart than this can touch.
  final cell = 2 * radiusPx(total) + gapPx;
  final kx = Float64List(n), ky = Float64List(n), kLat = Float64List(n), kLon = Float64List(n);
  final kCount = Int32List(n), kIndex = Int32List(n);
  final grid = <int, List<int>>{};
  int keyOf(int cx, int cy) => cx * 1048576 + cy;
  var m = 0;
  var merged = false;
  for (final i in order) {
    final c = cs[i];
    final x = ClusterIndex._mercX(c.lon) * worldPx, y = ClusterIndex._mercY(c.lat) * worldPx;
    final cx = (x / cell).floor(), cy = (y / cell).floor();
    final r = radiusPx(c.count);
    var best = -1;
    var bestD = double.infinity;
    // A kept bubble moves when it absorbs others (at most half a cell): ±2 cells.
    for (var dx = -2; dx <= 2; dx++) {
      for (var dy = -2; dy <= 2; dy++) {
        final list = grid[keyOf(cx + dx, cy + dy)];
        if (list == null) continue;
        for (final k in list) {
          if (c.count == 1 && kCount[k] == 1) continue;
          final ddx = kx[k] - x, ddy = ky[k] - y;
          final d = math.sqrt(ddx * ddx + ddy * ddy);
          if (d < r + radiusPx(kCount[k]) + gapPx && d < bestD) {
            best = k;
            bestD = d;
          }
        }
      }
    }
    if (best >= 0) {
      final a = kCount[best], b = c.count, t = a + b;
      kx[best] = (kx[best] * a + x * b) / t;
      ky[best] = (ky[best] * a + y * b) / t;
      kLat[best] = (kLat[best] * a + c.lat * b) / t;
      kLon[best] = (kLon[best] * a + c.lon * b) / t;
      kCount[best] = t;
      merged = true;
      continue;
    }
    kx[m] = x;
    ky[m] = y;
    kLat[m] = c.lat;
    kLon[m] = c.lon;
    kCount[m] = c.count;
    kIndex[m] = c.index;
    (grid[keyOf(cx, cy)] ??= []).add(m);
    m++;
  }
  if (!merged) return cs;
  // Smallest first, biggest last: a big bubble is drawn on top of the dots
  // that touch it, never under them.
  final out = [for (var k = 0; k < m; k++) PointCluster(kLat[k], kLon[k], kCount[k], kIndex[k])]
    ..sort((a, b) => a.count - b.count);
  return out;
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
  factory ClusterIndex(Float64List lats, Float64List lons) =>
      (ClusterIndexBuilder(lats, lons)..run()).result;

  /// [ClusterIndexBuilder] run in slices of about [sliceMs], yielding to the
  /// event loop between them (web: no isolates — a 1 M-point build in one go
  /// would block the page for hundreds of ms). The result is identical to the
  /// one-shot build. Returns null, without finishing, as soon as [cancelled]
  /// says so (asked after every yield, never before the first one).
  static Future<ClusterIndex?> buildSliced(ClusterIndexBuilder builder,
      {int sliceMs = PlannerTuning.webWorkSliceMs, bool Function()? cancelled}) async {
    final sw = Stopwatch();
    final budgetUs = sliceMs * 1000;
    bool timeUp() => sw.elapsedMicroseconds >= budgetUs;
    do {
      await Future<void>.delayed(Duration.zero);
      if (cancelled != null && cancelled()) return null;
      sw
        ..reset()
        ..start();
    } while (!builder.run(timeUp));
    return builder.result;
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
  ClusterIndex subset(Int32List keep, Float64List lats, Float64List lons) =>
      (ClusterIndexBuilder.subset(this, keep, lats, lons)..run()).result;

  /// Layout version of [binaryParts]. Bump it whenever the index itself
  /// changes (cell grid, Morton order, which points are indexed): a stored
  /// index of another version is never used.
  static const binaryFormatVersion = 1;
  static const _magic = 0x58494351; // "QCIX", little-endian

  /// This index as bytes, for the web planner's table cache (a reload then
  /// skips the build: the world playground table takes seconds): a 16-byte
  /// header, the Morton codes (8 bytes per point) and the order (4 bytes per
  /// point). The prefix sums are not stored — [fromBinary] recomputes them
  /// in one pass. The parts share this index's arrays (no copy).
  List<Uint8List> binaryParts() {
    final h = ByteData(16)
      ..setUint32(0, _magic, Endian.little)
      ..setUint32(4, binaryFormatVersion, Endian.little)
      ..setUint32(8, _perm.length, Endian.little)
      ..setUint32(12, _lats.length, Endian.little);
    return [
      h.buffer.asUint8List(),
      _codes.buffer.asUint8List(_codes.offsetInBytes, _codes.lengthInBytes),
      _perm.buffer.asUint8List(_perm.offsetInBytes, _perm.lengthInBytes),
    ];
  }

  /// The index stored by [binaryParts] over [lats] / [lons] (the arrays it
  /// was built from), or null when [bin] is not such an index for arrays of
  /// this length (other version, truncated, rows out of range). Identical to
  /// the built index (same prefix sums, summed in the same order).
  static ClusterIndex? fromBinary(Uint8List bin, Float64List lats, Float64List lons) {
    if (bin.lengthInBytes < 16) return null;
    final h = ByteData.sublistView(bin, 0, 16);
    if (h.getUint32(0, Endian.little) != _magic || h.getUint32(4, Endian.little) != binaryFormatVersion) return null;
    final n = h.getUint32(8, Endian.little), src = h.getUint32(12, Endian.little);
    if (src != lats.length || src != lons.length || n > src || bin.lengthInBytes != 16 + 12 * n) return null;
    final at = bin.offsetInBytes + 16;
    // Typed views need aligned offsets; a stored entry starts at 0, else copy.
    final codes = at % 8 == 0
        ? bin.buffer.asFloat64List(at, n)
        : Float64List.sublistView(Uint8List.fromList(Uint8List.sublistView(bin, 16, 16 + 8 * n)));
    final permAt = at + 8 * n;
    final perm = permAt % 4 == 0
        ? bin.buffer.asInt32List(permAt, n)
        : Int32List.sublistView(Uint8List.fromList(Uint8List.sublistView(bin, 16 + 8 * n)));
    final latSum = Float64List(n + 1), lonSum = Float64List(n + 1);
    var sLat = 0.0, sLon = 0.0;
    for (var k = 0; k < n; k++) {
      final r = perm[k];
      if (r < 0 || r >= src) return null;
      latSum[k + 1] = sLat += lats[r];
      lonSum[k + 1] = sLon += lons[r];
    }
    return ClusterIndex._(lats, lons, perm, codes, latSum, lonSum);
  }

  /// Read-only views of the index arrays (Morton order): point index, Morton
  /// code, and the lat / lon prefix sums — for tests and serialisation.
  Int32List get order => _perm;
  Float64List get codes => _codes;
  Float64List get latPrefixSums => _latSum;
  Float64List get lonPrefixSums => _lonSum;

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

/// Resumable construction of a [ClusterIndex] — a full build (Morton codes,
/// 4-pass radix sort, prefix sums) or a [ClusterIndex.subset] — cut into
/// chunks of [chunk] points, so the web (no isolates) can time-slice it
/// ([ClusterIndex.buildSliced]). [run] without a time limit does it all in
/// one go; either way the arithmetic and its order are the same, so the
/// result is bit-for-bit the one-shot build.
class ClusterIndexBuilder {
  /// A fresh index over [lats] / [lons] (kept, not copied).
  ClusterIndexBuilder(this._lats, this._lons)
      : _base = null,
        _keep = null,
        _total = math.min(_lats.length, _lons.length);

  /// The index of only rows [keep] of [base] (see [ClusterIndex.subset]).
  ClusterIndexBuilder.subset(ClusterIndex base, Int32List keep, this._lats, this._lons)
      : _base = base,
        _keep = keep,
        _total = 0;

  /// Points per chunk between time checks when sliced.
  static const chunk = 16384;

  final Float64List _lats, _lons;
  final ClusterIndex? _base;
  final Int32List? _keep;
  final int _total;

  ClusterIndex? _result;
  int _phase = 0, _k = 0, _n = 0, _out = 0, _limit = 0;
  double _sLat = 0, _sLon = 0;
  // Full build.
  Int32List _hiK = _none, _loK = _none, _rows = _none, _idx = _none, _tmp = _none;
  final Int32List _bucket = Int32List(4097);
  // Subset.
  int _maxRow = 0;
  Int32List _newRow = _none;
  // Output.
  Int32List _perm = _none;
  Float64List _codes = _noneF, _latSum = _noneF, _lonSum = _noneF;

  static final _none = Int32List(0);
  static final _noneF = Float64List(0);

  bool get isDone => _result != null;

  /// The finished index ([run] returned true).
  ClusterIndex get result => _result ?? (throw StateError('ClusterIndexBuilder: not finished'));

  /// Works until done (true) or until [timeUp] — asked after every chunk —
  /// returns true (false: call again to continue).
  bool run([bool Function()? timeUp]) {
    _limit = timeUp == null ? 0x3FFFFFFF : chunk;
    while (_result == null) {
      _base == null ? _buildStep() : _subsetStep();
      if (_result == null && timeUp != null && timeUp()) return false;
    }
    return true;
  }

  /// End of the next chunk starting at [_k] in a loop of [len].
  int _end(int len) => len - _k > _limit ? _k + _limit : len;

  void _buildStep() {
    final lats = _lats, lons = _lons;
    switch (_phase) {
      case 0: // Morton halves of every finite point.
        if (_k == 0 && _hiK.isEmpty) {
          _hiK = Int32List(_total);
          _loK = Int32List(_total);
          _rows = Int32List(_total);
          _idx = Int32List(_total);
        }
        final hiK = _hiK, loK = _loK, rows = _rows, idx = _idx;
        var n = _n;
        final end = _end(_total);
        for (var i = _k; i < end; i++) {
          final la = lats[i], lo = lons[i];
          if (!la.isFinite || !lo.isFinite) continue;
          var fx = (lo + 180) * (1 / 360);
          if (fx < 0 || fx >= 1) fx = ClusterIndex._mercX(lo);
          final x = (fx * ClusterIndex._two24).toInt(); // fx in [0,1) → [0, 2^24)
          final y = ClusterIndex._cellOf(ClusterIndex._mercY(la), ClusterIndex._two24);
          hiK[n] = ClusterIndex._interleave(x >> 12, y >> 12);
          loK[n] = ClusterIndex._interleave(x & 0xFFF, y & 0xFFF);
          rows[n] = i;
          idx[n] = n;
          n++;
        }
        _n = n;
        _k = end;
        if (end == _total) {
          _tmp = Int32List(_total);
          _next(1);
        }
      case >= 1 && <= 8:
        // Stable LSD radix sort of positions by (hi, lo): 4 passes of 12 bits,
        // each a count step (odd phase) and a scatter step (even phase).
        final pass = (_phase - 1) >> 1;
        final keys = pass < 2 ? _loK : _hiK;
        final shift = (pass & 1) * 12;
        final bucket = _bucket, idx = _idx, n = _n;
        final end = _end(n);
        if (_phase.isOdd) {
          if (_k == 0) bucket.fillRange(0, 4097, 0);
          for (var k = _k; k < end; k++) {
            bucket[((keys[k] >> shift) & 0xFFF) + 1]++;
          }
          _k = end;
          if (end == n) {
            for (var b = 0; b < 4096; b++) {
              bucket[b + 1] += bucket[b];
            }
            _next(_phase + 1);
          }
        } else {
          final tmp = _tmp;
          for (var k = _k; k < end; k++) {
            final p = idx[k];
            tmp[bucket[(keys[p] >> shift) & 0xFFF]++] = p;
          }
          _k = end;
          if (end == n) {
            _tmp = idx;
            _idx = tmp;
            _next(_phase + 1);
          }
        }
      default: // 9: output arrays in Morton order + prefix sums.
        final n = _n;
        if (_k == 0) _allocOut(n);
        final idx = _idx, rows = _rows, hiK = _hiK, loK = _loK;
        final perm = _perm, codes = _codes, latSum = _latSum, lonSum = _lonSum;
        var sLat = _sLat, sLon = _sLon;
        final end = _end(n);
        for (var k = _k; k < end; k++) {
          final p = idx[k], row = rows[p];
          perm[k] = row;
          codes[k] = hiK[p] * ClusterIndex._two24 + loK[p];
          latSum[k + 1] = sLat += lats[row];
          lonSum[k + 1] = sLon += lons[row];
        }
        _sLat = sLat;
        _sLon = sLon;
        _k = end;
        if (end == n) {
          _hiK = _loK = _rows = _idx = _tmp = _none;
          _finish();
        }
    }
  }

  void _subsetStep() {
    final base = _base!, keep = _keep!, bPerm = base._perm;
    switch (_phase) {
      case 0: // Highest row number among the base's points…
        var rows = _maxRow;
        final end = _end(bPerm.length);
        for (var i = _k; i < end; i++) {
          if (bPerm[i] >= rows) rows = bPerm[i] + 1;
        }
        _maxRow = rows;
        _k = end;
        if (end == bPerm.length) _next(1);
      case 1: // …and the kept rows.
        var rows = _maxRow;
        final end = _end(keep.length);
        for (var j = _k; j < end; j++) {
          if (keep[j] >= rows) rows = keep[j] + 1;
        }
        _maxRow = rows;
        _k = end;
        if (end == keep.length) {
          _newRow = Int32List(_maxRow)..fillRange(0, _maxRow, -1);
          _next(2);
        }
      case 2: // Old row → new row (-1: dropped).
        final newRow = _newRow;
        final end = _end(keep.length);
        for (var j = _k; j < end; j++) {
          newRow[keep[j]] = j;
        }
        _k = end;
        if (end == keep.length) _next(3);
      case 3: // Count the kept points.
        final newRow = _newRow;
        var n = _n;
        final end = _end(bPerm.length);
        for (var i = _k; i < end; i++) {
          if (newRow[bPerm[i]] >= 0) n++;
        }
        _n = n;
        _k = end;
        if (end == bPerm.length) {
          _allocOut(_n);
          _next(4);
        }
      default: // 4: kept points in the base's Morton order + prefix sums.
        final newRow = _newRow, bCodes = base._codes, lats = _lats, lons = _lons;
        final perm = _perm, codes = _codes, latSum = _latSum, lonSum = _lonSum;
        var sLat = _sLat, sLon = _sLon, k = _out;
        final end = _end(bPerm.length);
        for (var i = _k; i < end; i++) {
          final r = newRow[bPerm[i]];
          if (r < 0) continue;
          perm[k] = r;
          codes[k] = bCodes[i];
          latSum[k + 1] = sLat += lats[r];
          lonSum[k + 1] = sLon += lons[r];
          k++;
        }
        _sLat = sLat;
        _sLon = sLon;
        _k = end;
        _out = k;
        if (end == bPerm.length) {
          _newRow = _none;
          _finish();
        }
    }
  }

  void _allocOut(int n) {
    _perm = Int32List(n);
    _codes = Float64List(n);
    _latSum = Float64List(n + 1);
    _lonSum = Float64List(n + 1);
  }

  void _next(int phase) {
    _phase = phase;
    _k = 0;
  }

  void _finish() {
    _result = ClusterIndex._(_lats, _lons, _perm, _codes, _latSum, _lonSum);
    _perm = _none;
    _codes = _latSum = _lonSum = _noneF;
  }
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
