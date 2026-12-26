/// Compact, spatially indexed store of one program's references. Pure Dart.
///
/// Memory / load time: SOTA alone is ~170k summits (14 MB of TSV). The table
/// keeps the file's raw UTF-8 bytes plus an offset per row and typed
/// `lats`/`lons` arrays — no per-row String or [HamRef] objects — and decodes a
/// full record only for rows actually displayed ([row]). Loading is one pass
/// over the bytes (coordinates are parsed in place), so it runs in a fraction
/// of the time and about half the memory of splitting the text into lines.
///
/// Lookup: references are bucketed in a 1° grid. [nearest]/[nearestK] search
/// expanding rings of cells and stop once no unvisited cell can contain a closer
/// point. Longitude bins wrap at ±180° (Pacific island groups, Chukotka…); a very
/// sparse neighbourhood falls back to a brute-force scan, which is always correct.
library;

import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';

import '../config/tuning.dart';
import '../models/ham_ref.dart';
import '../utils/geo_utils.dart';

typedef RefHit = ({int index, double distKm});

class RefTable {
  final Uint8List _data;
  final Int32List _start; // row i = _data[_start[i] .. _end[i])
  final Int32List _end;
  final Float64List lats;
  final Float64List lons;
  final Map<int, Int32List> _grid;
  final RefFileHeader? header;

  RefTable._(this._data, this._start, this._end, this.lats, this.lons, this._grid, this.header);

  /// Last few [rowsWithRefsIgnoreCase] answers (copy of the asked set → rows),
  /// most recent first: the map, the Nearby list and the resolver ask the
  /// same favourites / activated sets again on every filter change, and a
  /// 560 k-row scan each time is ~10 ms. Tiny (sets of user refs) and
  /// per-table, so it goes away with the table.
  final _refMemo = <(Set<String>, Int32List)>[];
  static const _refMemoSize = 4;

  static const _cellDeg = 1.0;
  static const _lonBins = 360; // 360 / _cellDeg
  static const _maxRing = 60; // beyond this, brute force is cheaper & exact

  int get length => lats.length;
  bool get isEmpty => lats.isEmpty;

  /// Full record for row [i] (decoded on demand).
  HamRef row(int i) =>
      HamRef.fromTsv(utf8.decode(Uint8List.sublistView(_data, _start[i], _end[i]), allowMalformed: true))!;

  /// Raw UTF-8 bytes of the file (read-only). Row i is
  /// `rawBytes[rowStart(i) .. rowEnd(i))`, without the line break. For
  /// allocation-free scans over the columns (e.g. the planner's search keys).
  Uint8List get rawBytes => _data;
  int rowStart(int i) => _start[i];
  int rowEnd(int i) => _end[i];

  /// Rows whose reference code (first column, verbatim) is in [refs], ascending.
  /// One pass over the raw bytes with no per-row allocation: each row's code
  /// is hashed in place and compared byte-wise only on a hash match.
  Int32List rowsWithRefs(Set<String> refs) => _rowsWithRefs(refs, false);

  /// [rowsWithRefs] ignoring ASCII letter case ("llro-0156" matches
  /// "LLRO-0156"; non-ASCII bytes must match exactly). Same single pass, no
  /// per-row allocation: bytes are folded while hashing / comparing. The
  /// answer for a set asked recently is reused (don't modify the result).
  Int32List rowsWithRefsIgnoreCase(Set<String> refs) {
    if (refs.isEmpty || isEmpty) return Int32List(0);
    for (var i = 0; i < _refMemo.length; i++) {
      final m = _refMemo[i];
      if (m.$1.length == refs.length && m.$1.containsAll(refs)) {
        if (i > 0) _refMemo.insert(0, _refMemo.removeAt(i));
        return m.$2;
      }
    }
    final rows = _rowsWithRefs(refs, true);
    _refMemo.insert(0, (Set.of(refs), rows));
    if (_refMemo.length > _refMemoSize) _refMemo.removeLast();
    return rows;
  }

  /// How many [rowsWithRefsIgnoreCase] scans ran over the bytes — for tests.
  int get refScanCount => _refScans;
  int _refScans = 0;

  Int32List _rowsWithRefs(Set<String> refs, bool fold) {
    if (refs.isEmpty || isEmpty) return Int32List(0);
    _refScans++;
    final byHash = <int, List<Uint8List>>{};
    for (final r in refs) {
      final b = utf8.encode(r);
      if (fold) {
        for (var k = 0; k < b.length; k++) {
          b[k] = _upper(b[k]);
        }
      }
      (byHash[_hashBytes(b, 0, b.length, false)] ??= []).add(b);
    }
    final out = <int>[];
    for (var i = 0; i < length; i++) {
      final s = _start[i], e = _end[i];
      final t = _indexOf(_data, 0x09, s, e);
      final end = t < 0 ? e : t;
      final cands = byHash[_hashBytes(_data, s, end, fold)];
      if (cands == null) continue;
      for (final c in cands) {
        if (c.length != end - s) continue;
        var k = 0;
        if (fold) {
          while (k < c.length && _upper(_data[s + k]) == c[k]) {
            k++;
          }
        } else {
          while (k < c.length && _data[s + k] == c[k]) {
            k++;
          }
        }
        if (k == c.length) {
          out.add(i);
          break;
        }
      }
    }
    return Int32List.fromList(out);
  }

  /// ASCII upper case of one byte (others unchanged).
  static int _upper(int c) => c >= 0x61 && c <= 0x7A ? c - 0x20 : c;

  /// FNV-1a over bytes [from, to) (ASCII-upper-cased first when [fold]),
  /// 26-bit so the product stays exact in a JS double (same result on VM and
  /// web).
  static int _hashBytes(Uint8List b, int from, int to, bool fold) {
    var h = 0x811C9DC5 & 0x3FFFFFF;
    for (var i = from; i < to; i++) {
      h = ((h ^ (fold ? _upper(b[i]) : b[i])) * 0x01000193) & 0x3FFFFFF;
    }
    return h;
  }

  /// Builds a table from a normalized reference file (see `ham_ref.dart`).
  factory RefTable.fromTsv(String text) => RefTable.fromBytes(utf8.encode(text));

  /// Builds a table from the UTF-8 bytes of a normalized reference file.
  /// The table keeps [bytes]; don't modify them afterwards.
  factory RefTable.fromBytes(Uint8List bytes) => (_Builder(bytes)..run(null)).table();

  /// [fromBytes] for the web, where there are no isolates: the same work cut
  /// into slices of about [sliceMs], yielding to the event loop between them,
  /// so the page keeps painting and taking input while SOTA (~1 s of work in
  /// a browser) loads. The result is identical to [fromBytes].
  static Future<RefTable> fromBytesAsync(Uint8List bytes, {int sliceMs = PlannerTuning.webWorkSliceMs}) async {
    final b = _Builder(bytes);
    final sw = Stopwatch()..start();
    final budgetUs = sliceMs * 1000;
    bool timeUp() => sw.elapsedMicroseconds >= budgetUs;
    while (!b.run(timeUp)) {
      await Future<void>.delayed(Duration.zero);
      sw.reset();
    }
    return b.table();
  }

  /// For tests: a table from already-split rows and their coordinates.
  factory RefTable.fromColumns(List<String> lines, Float64List lats, Float64List lons, {RefFileHeader? header}) {
    final b = BytesBuilder(copy: false);
    final starts = Int32List(lines.length), ends = Int32List(lines.length);
    for (var i = 0; i < lines.length; i++) {
      starts[i] = b.length;
      b.add(utf8.encode(lines[i]));
      ends[i] = b.length;
      b.addByte(0x0A);
    }
    return (_Builder.columns(b.takeBytes(), starts, ends, lats, lons, header)..run(null)).table();
  }

  // ── Binary index (web planner table cache, S22) ─────────────────────────────

  /// Version of the [binaryParts] layout. Bump on ANY change to it (or to
  /// what [_Builder] derives from the bytes): cached binaries of another
  /// version are never read (the cache key carries it, and [fromBinary]
  /// checks it).
  static const binaryFormatVersion = 1;
  static const _binMagic = 0x54425251; // "QRBT" little-endian
  static const _binHeaderWords = 8;

  /// The table's derived index — everything [fromBytes] computes from the
  /// file except the file itself — as a few byte views, ready to be stored
  /// as one blob (concatenated in order; see [toBinary]). Views of the
  /// table's own arrays, so no copy is made here; only the 32-byte header,
  /// the header record and the grid's flat row list are new.
  ///
  /// Layout (host byte order — little-endian on every supported platform; a
  /// mismatch fails the magic check), all sections 8-byte aligned:
  /// header words [magic, format, rows n, file length, cells m, record
  /// length h (-1: no [header]), 0, 0] · record (UTF-8, h bytes, padded) ·
  /// row starts Int32[n] · row ends Int32[n] · lats Float64[n] ·
  /// lons Float64[n] · cell keys Int32[m] (ascending) · cell offsets
  /// Int32[m+1] · cell rows Int32[n].
  List<Uint8List> binaryParts() {
    final n = length;
    final keys = Int32List.fromList(_grid.keys.toList()..sort());
    final offsets = Int32List(keys.length + 1);
    final rows = Int32List(n);
    var at = 0;
    for (var c = 0; c < keys.length; c++) {
      offsets[c] = at;
      final cell = _grid[keys[c]]!;
      rows.setRange(at, at + cell.length, cell);
      at += cell.length;
    }
    offsets[keys.length] = at;
    final h = header;
    final record = h == null ? null : utf8.encode('${h.categoryId}\t${h.date.toIso8601String()}\t${h.count}');
    final head = Int32List(_binHeaderWords)
      ..[0] = _binMagic
      ..[1] = binaryFormatVersion
      ..[2] = n
      ..[3] = _data.length
      ..[4] = keys.length
      ..[5] = record?.length ?? -1;
    Uint8List pad(int len) => Uint8List((8 - len % 8) % 8);
    Uint8List u8(TypedData d) => Uint8List.sublistView(d);
    return [
      u8(head),
      if (record != null) ...[record, pad(record.length)],
      u8(_start),
      u8(_end), // starts + ends = 8n bytes: lats stay 8-byte aligned
      u8(lats),
      u8(lons),
      u8(keys),
      u8(offsets),
      u8(rows),
    ];
  }

  /// [binaryParts] as one buffer.
  Uint8List toBinary() {
    final b = BytesBuilder(copy: false);
    for (final p in binaryParts()) {
      b.add(p);
    }
    return b.takeBytes();
  }

  /// The table [fromBytes] would build from [data], restored from [bin]
  /// (written by [binaryParts] for exactly these bytes) without parsing:
  /// the arrays are views into [bin], only the grid's map (one entry per
  /// occupied 1° cell, a few thousand) is built. Null — never a throw — when
  /// [bin] is short, corrupt, of another [binaryFormatVersion] or doesn't fit
  /// [data]'s length. Keeps both buffers; don't modify them afterwards.
  ///
  /// It cannot tell same-length files apart: the caller keys the stored
  /// binary on the file's content hash.
  static RefTable? fromBinary(Uint8List bin, Uint8List data) {
    try {
      return _fromBinary(bin, data);
    } catch (_) {
      return null;
    }
  }

  static RefTable? _fromBinary(Uint8List bin, Uint8List data) {
    if (bin.lengthInBytes < _binHeaderWords * 4) return null;
    // Typed views need aligned offsets; a blob read back fresh starts at 0.
    if (bin.offsetInBytes % 8 != 0) bin = Uint8List.fromList(bin);
    final buf = bin.buffer, base = bin.offsetInBytes;
    final head = buf.asInt32List(base, _binHeaderWords);
    if (head[0] != _binMagic || head[1] != binaryFormatVersion) return null;
    final n = head[2], dataLen = head[3], m = head[4], h = head[5];
    if (n < 0 || m < 0 || h < -1 || dataLen != data.length) return null;
    int pad8(int x) => (x + 7) & ~7;
    var at = _binHeaderWords * 4;
    final recAt = at;
    if (h >= 0) at += pad8(h);
    final startsAt = at, endsAt = at + 4 * n;
    at = endsAt + 4 * n;
    final latsAt = at, lonsAt = at + 8 * n;
    final keysAt = lonsAt + 8 * n, offsAt = keysAt + 4 * m, rowsAt = offsAt + 4 * (m + 1);
    if (rowsAt + 4 * n != bin.lengthInBytes) return null;

    RefFileHeader? header;
    if (h >= 0) {
      final p = utf8.decode(Uint8List.sublistView(bin, recAt, recAt + h)).split('\t');
      if (p.length != 3) return null;
      header = RefFileHeader(p[0], DateTime.parse(p[1]), int.parse(p[2]));
    }
    final starts = buf.asInt32List(base + startsAt, n), ends = buf.asInt32List(base + endsAt, n);
    // Every row must be a whole line of [data] (cheap; catches an index that
    // doesn't belong to these bytes even when the lengths agree).
    for (var i = 0; i < n; i++) {
      final s = starts[i], e = ends[i];
      if (s < 0 || e <= s || e > dataLen) return null;
      if (s > 0 && data[s - 1] != 0x0A) return null;
      if (e < dataLen && data[e] != 0x0A && data[e] != 0x0D) return null;
    }
    final keys = buf.asInt32List(base + keysAt, m), offs = buf.asInt32List(base + offsAt, m + 1);
    final rows = buf.asInt32List(base + rowsAt, n);
    if (offs[0] != 0 || offs[m] != n) return null;
    final grid = <int, Int32List>{};
    for (var c = 0; c < m; c++) {
      final from = offs[c], to = offs[c + 1];
      if (to <= from || (c > 0 && keys[c] <= keys[c - 1])) return null;
      grid[keys[c]] = Int32List.sublistView(rows, from, to);
    }
    for (var i = 0; i < n; i++) {
      final r = rows[i];
      if (r < 0 || r >= n) return null;
    }
    return RefTable._(data, starts, ends, buf.asFloat64List(base + latsAt, n), buf.asFloat64List(base + lonsAt, n),
        grid, header);
  }

  static int _indexOf(Uint8List b, int byte, int from, int to) {
    for (var i = from; i < to; i++) {
      if (b[i] == byte) return i;
    }
    return -1;
  }

  static Int32List _grow(Int32List a, int cap) => Int32List(cap)..setRange(0, a.length, a);
  static Float64List _growF(Float64List a, int cap) => Float64List(cap)..setRange(0, a.length, a);

  /// Parses a decimal number in [b] between [from] and [to] (the parser the
  /// table uses for coordinates; null if it isn't one) — for streaming scans
  /// over normalized files.
  static double? parseNumber(Uint8List b, int from, int to) => _parseNum(b, from, to);

  static const _pow10 = [1e0, 1e1, 1e2, 1e3, 1e4, 1e5, 1e6, 1e7, 1e8, 1e9, 1e10, 1e11, 1e12, 1e13, 1e14, 1e15];

  /// Parses `-?digits(.digits)?` in place; exact (one correctly rounded
  /// division, same result as double.parse). Anything else falls back to
  /// double.tryParse.
  static double? _parseNum(Uint8List b, int from, int to) {
    var i = from;
    final neg = i < to && b[i] == 0x2D;
    if (neg) i++;
    var mant = 0, digits = 0, frac = 0;
    var dot = false;
    for (; i < to; i++) {
      final c = b[i];
      if (c >= 0x30 && c <= 0x39) {
        mant = mant * 10 + (c - 0x30);
        if (++digits > 15) break;
        if (dot) frac++;
      } else if (c == 0x2E && !dot) {
        dot = true;
      } else {
        break;
      }
    }
    if (i == to && digits > 0) {
      final v = mant / _pow10[frac];
      return neg ? -v : v;
    }
    return double.tryParse(String.fromCharCodes(b, from, to).trim());
  }

  static int _latBin(double lat) => (lat / _cellDeg).floor().clamp(-90, 89);
  static int _lonBin(double lon) {
    final b = (lon / _cellDeg).floor();
    return ((b + 180) % _lonBins + _lonBins) % _lonBins - 180; // wrap to [-180,179]
  }

  static int _key(int latBin, int lonBin) => (latBin + 90) * 1000 + (lonBin + 180);

  /// Earth radius of [haversineKm] (km) and the factor that keeps the
  /// lower bounds below strictly on the safe side of float rounding.
  static const _earthKm = 6371.0;
  static const _degToRad = math.pi / 180;
  static const _boundMargin = 1 - 1e-9;

  /// Lower bound (km) on the great-circle distance from ([lat], [lonW]) to any
  /// row OUTSIDE the box of cells within [ring] of the point's cell
  /// ([latBin], [lonBin]) — i.e. to every cell not yet visited. Infinity when
  /// the box already covers every cell. [lonW] is the longitude wrapped to
  /// [-180, 180) (so `floor(lonW) == lonBin`).
  ///
  /// North / south: a row beyond the box edge differs by at least the
  /// latitude gap, and the distance is ≥ R·|Δφ|. East / west: a row beyond the
  /// edge differs by at least the longitude gap Δλ, and the distance to the
  /// meridian at Δλ (any latitude) is asin(cos φ · sin Δλ) — capped at 90°.
  static double _boxBoundKm(double lat, double lonW, int latBin, int lonBin, int ring) {
    var deg = double.infinity;
    if (latBin + ring < 89) deg = math.min(deg, (latBin + ring + 1) * _cellDeg - lat);
    if (latBin - ring > -90) deg = math.min(deg, lat - (latBin - ring) * _cellDeg);
    if (2 * ring + 1 < _lonBins) {
      final dl = math.min(lonW - (lonBin - ring) * _cellDeg, (lonBin + ring + 1) * _cellDeg - lonW);
      final s = math.cos(lat * _degToRad).abs() * math.sin(math.min(90.0, math.max(0.0, dl)) * _degToRad);
      deg = math.min(deg, math.asin(math.min(1.0, s)) / _degToRad);
    }
    if (deg == double.infinity) return deg;
    return math.max(0.0, deg) * _degToRad * _earthKm * _boundMargin;
  }

  /// Indices of rows inside the box (edges inclusive), found via the grid.
  ///
  /// A box with [west] > [east] crosses the antimeridian; longitudes outside
  /// ±180 (unwrapped map bounds) are accepted, and a span of 360° or more means
  /// every longitude. Stops after [limit] hits; order is deterministic (grid
  /// cell order, then row order within a cell).
  List<int> indicesInBounds(double south, double west, double north, double east, {int limit = 5000}) {
    if (isEmpty || limit <= 0) return const [];
    if (south > north) {
      final t = south;
      south = north;
      north = t;
    }
    var span = east - west;
    if (span < 0) span += 360;
    final allLon = !(span < 360);
    final w = ((west + 180) % 360 + 360) % 360 - 180; // wrap to [-180,180)
    final lonCells = allLon ? _lonBins : math.min(_lonBins, (w + span).floor() - w.floor() + 1);
    final firstLon = allLon ? -180 : w.floor();
    final out = <int>[];
    final lat0 = _latBin(math.max(-90, south)), lat1 = _latBin(math.min(90, north));
    for (var lb = lat0; lb <= lat1; lb++) {
      for (var c = 0; c < lonCells; c++) {
        final cell = _grid[_key(lb, _lonBin((firstLon + c).toDouble()))];
        if (cell == null) continue;
        for (final i in cell) {
          final la = lats[i];
          if (la < south || la > north) continue;
          if (!allLon && ((lons[i] - w) % 360 + 360) % 360 > span) continue;
          out.add(i);
          if (out.length >= limit) return out;
        }
      }
    }
    return out;
  }

  /// The single closest reference, or null if the table is empty.
  RefHit? nearest(double lat, double lon) {
    final r = nearestK(lat, lon, 1);
    return r.isEmpty ? null : r.first;
  }

  /// The [k] closest references, nearest first; with [skipRows] (row
  /// indices, ascending — e.g. restricted playgrounds) those rows are never
  /// returned, so exactly [k] others come back whenever the table has them.
  ///
  /// The answer is exactly a brute-force search's: the [k] smallest
  /// ([haversineKm], row index) pairs — equal distances are ordered by row.
  ///
  /// Keeps only the best [k] candidates seen so far (a bounded max-heap)
  /// instead of collecting and sorting every row of the visited cells — the
  /// dense cells of the million-row playground table hold thousands of rows
  /// each. Rings of cells are visited until no unvisited cell can hold a
  /// closer row (the bound is the real distance to the visited box's edge,
  /// so a well-filled centre cell is often enough), and once [k] are held a
  /// row whose latitude alone puts it farther away is skipped before the
  /// haversine.
  List<RefHit> nearestK(double lat, double lon, int k, {Int32List? skipRows}) {
    if (isEmpty || k <= 0) return const [];
    if (k > length) k = length;
    final skip = skipRows == null || skipRows.isEmpty ? null : skipRows;
    final latBin = _latBin(lat), lonBin = _lonBin(lon);
    final lonW = ((lon + 180) % 360 + 360) % 360 - 180;
    final best = _BestK(k);
    // km per degree of latitude difference, slightly low (a lower bound).
    const kmPerDeg = _earthKm * _degToRad * _boundMargin;

    final la = lats, lo = lons;
    // Latitude gap (degrees) beyond which a row can't beat the worst kept one.
    var maxDLat = double.infinity;
    for (var ring = 0; ring <= _maxRing; ring++) {
      for (var dlat = -ring; dlat <= ring; dlat++) {
        final lb = latBin + dlat;
        if (lb < -90 || lb > 89) continue;
        for (var dlon = -ring; dlon <= ring; dlon++) {
          if (ring > 0 && dlat.abs() < ring && dlon.abs() < ring) continue; // inner
          final cell = _grid[_key(lb, _lonBin((lonBin + dlon).toDouble()))];
          if (cell == null) continue;
          for (var j = 0; j < cell.length; j++) {
            final i = cell[j];
            final dLat = la[i] - lat;
            if (dLat > maxDLat || -dLat > maxDLat) continue;
            final d = haversineKm(lat, lon, la[i], lo[i]);
            if (!best.admits(i, d)) continue;
            if (skip != null && _sortedContains(skip, i)) continue;
            best.offer(i, d);
            if (best.isFull) maxDLat = best.worst / kmPerDeg;
          }
        }
      }
      if (best.isFull && best.worst < _boxBoundKm(lat, lonW, latBin, lonBin, ring)) return best.sorted();
    }
    // Sparse neighbourhood (or k ≥ what the rings held): exact brute force.
    // The k rows the rings found (if they found k) bound the answer, so a
    // row whose latitude alone is farther is skipped before the haversine —
    // and the bound tightens as better rows come. Open sea on the million-row
    // playground table: ~100 ms → ~12 ms (2026-12-26, desktop AOT).
    var cut = maxDLat;
    if (!best.isFull && length > 4096) {
      // Nothing (or too little) within the rings: k real rows from a sample
      // (every 64th) give a first bound, so the scan below skips most rows.
      final seed = _BestK(k);
      for (var i = 0; i < length; i += 64) {
        if (skip != null && _sortedContains(skip, i)) continue;
        final d = haversineKm(lat, lon, la[i], lo[i]);
        if (seed.admits(i, d)) seed.offer(i, d);
      }
      if (seed.isFull) cut = seed.worst / kmPerDeg;
    }
    final all = _BestK(k);
    for (var i = 0; i < length; i++) {
      final dLat = la[i] - lat;
      if (dLat > cut || -dLat > cut) continue;
      final d = haversineKm(lat, lon, la[i], lo[i]);
      if (!all.admits(i, d)) continue;
      if (skip != null && _sortedContains(skip, i)) continue;
      all.offer(i, d);
      if (all.isFull && all.worst / kmPerDeg < cut) cut = all.worst / kmPerDeg;
    }
    return all.sorted();
  }

  /// Binary search in an ascending list.
  static bool _sortedContains(Int32List a, int v) {
    var lo = 0, hi = a.length - 1;
    while (lo <= hi) {
      final m = (lo + hi) >> 1;
      final x = a[m];
      if (x == v) return true;
      if (x < v) {
        lo = m + 1;
      } else {
        hi = m - 1;
      }
    }
    return false;
  }
}

/// The [k] smallest (distance, row) pairs offered so far — ordered by
/// distance, equal distances by row, so the result doesn't depend on the
/// order rows are offered in: a max-heap (the root is the worst kept one),
/// O(log k) per offer, no per-candidate record.
class _BestK {
  _BestK(this.k)
      : _idx = Int32List(k),
        _dist = Float64List(k);
  final int k;
  final Int32List _idx;
  final Float64List _dist;
  int _n = 0;

  bool get isFull => _n == k;

  /// The largest kept distance (only meaningful when [isFull]).
  double get worst => _dist[0];

  /// (a, ia) after (b, ib) in the result order.
  static bool _after(double a, int ia, double b, int ib) => a > b || (a == b && ia > ib);

  /// Whether [offer] would keep ([index], [d]).
  bool admits(int index, double d) => _n < k || _after(_dist[0], _idx[0], d, index);

  void offer(int index, double d) {
    if (_n < k) {
      var c = _n++;
      while (c > 0) {
        final p = (c - 1) >> 1;
        if (!_after(d, index, _dist[p], _idx[p])) break;
        _dist[c] = _dist[p];
        _idx[c] = _idx[p];
        c = p;
      }
      _dist[c] = d;
      _idx[c] = index;
      return;
    }
    if (!_after(_dist[0], _idx[0], d, index)) return;
    // Replace the root and sift down.
    var c = 0;
    while (true) {
      final l = 2 * c + 1;
      if (l >= _n) break;
      final r = l + 1;
      final m = r < _n && _after(_dist[r], _idx[r], _dist[l], _idx[l]) ? r : l;
      if (!_after(_dist[m], _idx[m], d, index)) break;
      _dist[c] = _dist[m];
      _idx[c] = _idx[m];
      c = m;
    }
    _dist[c] = d;
    _idx[c] = index;
  }

  /// Kept hits, nearest first (equal distances by row).
  List<RefHit> sorted() {
    final out = <RefHit>[for (var i = 0; i < _n; i++) (index: _idx[i], distKm: _dist[i])];
    out.sort((a, b) {
      final c = a.distKm.compareTo(b.distKm);
      return c != 0 ? c : a.index.compareTo(b.index);
    });
    return out;
  }
}

/// Incremental construction of a [RefTable]: parse the rows (coordinates in
/// place), then bucket them into the grid (count per cell, then place). [run]
/// can stop between rows and resume, which is what lets [RefTable.fromBytesAsync]
/// time-slice the work; [RefTable.fromBytes] runs it in one go.
/// Number of line breaks in [b].
int countLines(Uint8List b) {
  var n = 0;
  for (var i = 0; i < b.length; i++) {
    if (b[i] == 0x0A) n++;
  }
  return n;
}

/// Number of lines in [b] (a last one without a break counted): sizes the
/// per-row arrays once, with no growing.
int rowCapacity(Uint8List b) => countLines(b) + (b.isNotEmpty && b.last != 0x0A ? 1 : 0);

class _Builder {
  _Builder(this.bytes) {
    // Exactly the number of lines (a quick pass): a guess from the size
    // was too small for the playgrounds (~33 B / row), and growing doubled
    // ~60 MB at the peak — a kill on a 2 GB phone. Header lines make it a
    // few too many (a few bytes each, not trimmed).
    _cap = rowCapacity(bytes);
    _starts = Int32List(_cap);
    _ends = Int32List(_cap);
    _la = Float64List(_cap);
    _lo = Float64List(_cap);
  }

  _Builder.columns(this.bytes, Int32List starts, Int32List ends, Float64List lats, Float64List lons, this._header) {
    _starts = starts;
    _ends = ends;
    _la = lats;
    _lo = lons;
    _n = _cap = lats.length;
    _phase = 1;
  }

  final Uint8List bytes;
  RefFileHeader? _header;
  late int _cap;
  late Int32List _starts, _ends;
  late Float64List _la, _lo;
  int _n = 0;
  int _phase = 0; // 0 parse rows · 1 count cells · 2 place rows · 3 done
  int _pos = 0; // phase 0: byte offset of the next line
  int _i = 0; // phases 1–2: next row
  Int32List _keys = Int32List(0);
  final Map<int, int> _counts = {};
  final Map<int, int> _fill = {};
  final Map<int, Int32List> _grid = {};

  /// Works until done (true) or until [timeUp] — asked every 256 rows —
  /// returns true (false: call again to continue).
  bool run(bool Function()? timeUp) {
    var tick = 0;
    bool stop() => timeUp != null && (++tick & 255) == 0 && timeUp();
    if (_phase == 0) {
      const nl = 0x0A, cr = 0x0D, tab = 0x09, hash = 0x23;
      final b = bytes, len = b.length;
      while (_pos < len) {
        if (stop()) return false;
        final pos = _pos;
        var eol = pos;
        while (eol < len && b[eol] != nl) {
          eol++;
        }
        _pos = eol + 1;
        if (eol > pos && b[eol - 1] == cr) eol--;
        if (eol == pos) continue;
        if (b[pos] == hash) {
          _header ??= RefFileHeader.parse(utf8.decode(Uint8List.sublistView(b, pos, eol), allowMalformed: true));
          continue;
        }
        // Columns: ref, name, lat, lon, … — only the coordinates are parsed now.
        final t1 = RefTable._indexOf(b, tab, pos, eol);
        final t2 = t1 < 0 ? -1 : RefTable._indexOf(b, tab, t1 + 1, eol);
        final t3 = t2 < 0 ? -1 : RefTable._indexOf(b, tab, t2 + 1, eol);
        if (t3 < 0) continue;
        final t4 = RefTable._indexOf(b, tab, t3 + 1, eol);
        final lat = RefTable._parseNum(b, t2 + 1, t3);
        final lon = RefTable._parseNum(b, t3 + 1, t4 < 0 ? eol : t4);
        if (lat == null || lon == null) continue;
        if (_n == _cap) {
          _cap *= 2;
          _starts = RefTable._grow(_starts, _cap);
          _ends = RefTable._grow(_ends, _cap);
          _la = RefTable._growF(_la, _cap);
          _lo = RefTable._growF(_lo, _cap);
        }
        _starts[_n] = pos;
        _ends[_n] = eol;
        _la[_n] = lat;
        _lo[_n] = lon;
        _n++;
      }
      _phase = 1;
    }
    if (_phase == 1) {
      // Two-pass bucket fill: count per cell, then place indices — no growable lists.
      if (_keys.length != _n) _keys = Int32List(_n);
      for (; _i < _n; _i++) {
        if (stop()) return false;
        final k = _keys[_i] = RefTable._key(RefTable._latBin(_la[_i]), RefTable._lonBin(_lo[_i]));
        _counts[k] = (_counts[k] ?? 0) + 1;
      }
      for (final e in _counts.entries) {
        _grid[e.key] = Int32List(e.value);
      }
      _phase = 2;
      _i = 0;
    }
    if (_phase == 2) {
      for (; _i < _n; _i++) {
        if (stop()) return false;
        final k = _keys[_i];
        final at = _fill[k] ?? 0;
        _grid[k]![at] = _i;
        _fill[k] = at + 1;
      }
      _phase = 3;
    }
    return true;
  }

  RefTable table() {
    assert(_phase == 3);
    // The arrays grow by doubling: when more than ~10 % would be unused
    // capacity (≈ 9 MB for the 560 k-row playground table), keep exact-size
    // copies so the spare capacity is freed with the builder.
    final trim = _n * 10 < _starts.length * 9;
    Int32List i32(Int32List a) =>
        trim ? Int32List.fromList(Int32List.sublistView(a, 0, _n)) : Int32List.sublistView(a, 0, _n);
    Float64List f64(Float64List a) =>
        trim ? Float64List.fromList(Float64List.sublistView(a, 0, _n)) : Float64List.sublistView(a, 0, _n);
    return RefTable._(bytes, i32(_starts), i32(_ends), f64(_la), f64(_lo), _grid, _header);
  }
}
