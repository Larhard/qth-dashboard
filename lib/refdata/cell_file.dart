/// Cell-sorted copy of a normalized reference file ("QCEL"), for the phone's
/// extracted copies of bundled tables and its POI packs. Pure Dart.
///
/// Why: a bundled table is a compressed asset that only the UI isolate can
/// read (inflating the 34 MB world playground table there takes a few
/// hundred ms each time), and "playgrounds within X m" used to scan the whole
/// file for every program sheet. The phone extracts each bundled table once
/// per data version into a QCEL file (written in a background isolate); from
/// then on tables load from the file in the worker, and a radius query reads
/// only the byte ranges of the 1° cells it needs.
///
/// Layout (little-endian):
///   u32 magic "QCEL" · u32 [cellFileVersion] · u32 stamp length s ·
///   u32 cells m · u32 data offset D · stamp (UTF-8, s bytes, zero-padded to
///   4) · Int32 keys[m] (ascending) · Int32 ends[m] (cell i's rows are
///   data[ends[i-1] .. ends[i]), cell 0 starts after the header lines) ·
///   data from byte D.
/// The data section is itself a valid normalized file: the source's `#`
/// header lines first, then every row grouped by cell (file order within a
/// cell), lines ending in `\n`. Rows whose coordinates aren't finite numbers
/// go to the cell [alwaysScanKey] that every query reads (a streaming scan
/// can't rule them out either); rows without coordinates are dropped (no
/// table or scan uses them).
library;

import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';

import 'ref_table.dart';

/// Bump on any change to the layout or the cell rule: copies of another
/// version are rebuilt.
const cellFileVersion = 1;
const _magic = 0x4C454351; // "QCEL" little-endian
const _fixedWords = 5;

/// Cell of rows whose coordinates aren't finite (always scanned).
const alwaysScanKey = -1;

/// The 1° cell key of a coordinate — the same rule as [RefTable]'s grid
/// (latitude bins clamped to −90…89, longitude bins wrapped to −180…179).
int cellKeyOf(double lat, double lon) {
  if (!lat.isFinite || !lon.isFinite) return alwaysScanKey;
  final la = lat.floor().clamp(-90, 89);
  final lo = ((lon.floor() + 180) % 360 + 360) % 360 - 180;
  return (la + 90) * 1000 + (lo + 180);
}

/// Bytes needed to read a QCEL file's fixed header (then [cellIndexLength]).
const cellHeaderPrefix = _fixedWords * 4;

/// Total header length (prefix + stamp + index) = the data offset, from the
/// first [cellHeaderPrefix] bytes; null if they aren't a QCEL header of this
/// version.
int? cellIndexLength(Uint8List prefix) {
  if (prefix.length < cellHeaderPrefix) return null;
  final b = ByteData.sublistView(prefix);
  if (b.getUint32(0, Endian.little) != _magic || b.getUint32(4, Endian.little) != cellFileVersion) return null;
  return b.getUint32(16, Endian.little);
}

/// The parsed header of a QCEL file.
class CellIndex {
  CellIndex._(this.stamp, this.keys, this.ends, this.dataOffset, this.dataStart);

  /// What the copy was built from (e.g. the bundled table's date / version,
  /// or a pack file's size and time); a copy whose stamp differs is stale.
  final String stamp;
  final Int32List keys, ends;

  /// File offset of the data section.
  final int dataOffset;

  /// Data offset of the first row (the header lines come before it).
  final int dataStart;

  int get dataLength => ends.isEmpty ? dataStart : ends[ends.length - 1];

  /// Parses the header ([head] = the file's first [cellIndexLength] bytes at
  /// least); null if it isn't a valid QCEL header of this version.
  static CellIndex? parse(Uint8List head) {
    try {
      final total = cellIndexLength(head);
      if (total == null || head.length < total) return null;
      final b = ByteData.sublistView(head);
      final s = b.getUint32(8, Endian.little), m = b.getUint32(12, Endian.little);
      final stampAt = cellHeaderPrefix, keysAt = stampAt + _pad4(s), endsAt = keysAt + 4 * m;
      // dataStart is stored as a sentinel "end" before the cells.
      if (endsAt + 4 * (m + 1) != total) return null;
      final stamp = utf8.decode(Uint8List.sublistView(head, stampAt, stampAt + s));
      final keys = Int32List(m), ends = Int32List(m);
      for (var i = 0; i < m; i++) {
        keys[i] = b.getInt32(keysAt + 4 * i, Endian.little);
        ends[i] = b.getInt32(endsAt + 4 * (i + 1), Endian.little);
      }
      final dataStart = b.getInt32(endsAt, Endian.little);
      var prev = dataStart;
      for (var i = 0; i < m; i++) {
        if (ends[i] < prev || (i > 0 && keys[i] <= keys[i - 1])) return null;
        prev = ends[i];
      }
      return CellIndex._(stamp, keys, ends, total, dataStart);
    } catch (_) {
      return null;
    }
  }

  /// Data-section byte ranges [start, end) holding every row that can lie
  /// in the box [south]…[north] × ([lon] ± [dLon]) — contiguous cells merged,
  /// ascending. Includes the [alwaysScanKey] cell.
  List<(int, int)> rangesForBox(double south, double north, double lon, double dLon) {
    final wanted = <int>{alwaysScanKey};
    final la0 = south.floor().clamp(-90, 89), la1 = north.floor().clamp(-90, 89);
    final allLon = !(2 * dLon < 359);
    final lo0 = (lon - dLon).floor(), lo1 = (lon + dLon).floor();
    for (var la = la0; la <= la1; la++) {
      if (allLon) {
        for (var lo = -180; lo < 180; lo++) {
          wanted.add((la + 90) * 1000 + (lo + 180));
        }
      } else {
        for (var lo = lo0; lo <= lo1; lo++) {
          final w = ((lo + 180) % 360 + 360) % 360 - 180;
          wanted.add((la + 90) * 1000 + (w + 180));
        }
      }
    }
    final out = <(int, int)>[];
    for (var i = 0; i < keys.length; i++) {
      if (!wanted.contains(keys[i])) continue;
      final start = i == 0 ? dataStart : ends[i - 1], end = ends[i];
      if (end <= start) continue;
      if (out.isNotEmpty && out.last.$2 == start) {
        out[out.length - 1] = (out.last.$1, end);
      } else {
        out.add((start, end));
      }
    }
    return out;
  }
}

int _pad4(int n) => (n + 3) & ~3;

/// Builds the QCEL file for a normalized file's [src] bytes. One pass to
/// find rows and cells, one to copy them into place; ~2× the source in
/// memory at the peak. For a background isolate.
Uint8List buildCellFile(Uint8List src, String stamp) {
  final len = src.length;
  // Pass 1: header lines and rows (start, end, key).
  final head = BytesBuilder(copy: false);
  var cap = rowCapacity(src), n = 0; // exact: no growing (2 GB phones)
  var starts = Int32List(cap), ends = Int32List(cap), keys = Int32List(cap);
  final counts = <int, int>{};
  var pos = 0;
  while (pos < len) {
    var eol = pos;
    while (eol < len && src[eol] != 0x0A) {
      eol++;
    }
    final start = pos;
    pos = eol + 1;
    if (eol > start && src[eol - 1] == 0x0D) eol--;
    if (eol == start) continue;
    if (src[start] == 0x23) {
      head
        ..add(Uint8List.sublistView(src, start, eol))
        ..addByte(0x0A);
      continue;
    }
    // Columns: ref, name, lat, lon, … (as RefTable / scanPlaygroundsNear).
    var t1 = start;
    while (t1 < eol && src[t1] != 0x09) {
      t1++;
    }
    var t2 = t1 + 1;
    while (t2 < eol && src[t2] != 0x09) {
      t2++;
    }
    var t3 = t2 + 1;
    while (t3 < eol && src[t3] != 0x09) {
      t3++;
    }
    if (t3 >= eol) continue;
    var t4 = t3 + 1;
    while (t4 < eol && src[t4] != 0x09) {
      t4++;
    }
    final la = RefTable.parseNumber(src, t2 + 1, t3), lo = RefTable.parseNumber(src, t3 + 1, t4);
    if (la == null || lo == null) continue;
    if (n == cap) {
      cap *= 2;
      starts = Int32List(cap)..setRange(0, n, starts);
      ends = Int32List(cap)..setRange(0, n, ends);
      keys = Int32List(cap)..setRange(0, n, keys);
    }
    final k = cellKeyOf(la, lo);
    starts[n] = start;
    ends[n] = eol;
    keys[n] = k;
    n++;
    counts[k] = (counts[k] ?? 0) + eol - start + 1;
  }
  final headBytes = head.takeBytes();
  final cellKeys = Int32List.fromList(counts.keys.toList()..sort());
  final m = cellKeys.length;
  final stampBytes = utf8.encode(stamp);
  final dataOffset = cellHeaderPrefix + _pad4(stampBytes.length) + 4 * m + 4 * (m + 1);
  // Cell ends and the write cursor per cell.
  final cellEnds = Int32List(m), at = <int, int>{};
  var off = headBytes.length;
  for (var i = 0; i < m; i++) {
    at[cellKeys[i]] = off;
    off += counts[cellKeys[i]]!;
    cellEnds[i] = off;
  }
  final out = Uint8List(dataOffset + off);
  final b = ByteData.sublistView(out);
  b
    ..setUint32(0, _magic, Endian.little)
    ..setUint32(4, cellFileVersion, Endian.little)
    ..setUint32(8, stampBytes.length, Endian.little)
    ..setUint32(12, m, Endian.little)
    ..setUint32(16, dataOffset, Endian.little);
  out.setRange(cellHeaderPrefix, cellHeaderPrefix + stampBytes.length, stampBytes);
  final keysAt = cellHeaderPrefix + _pad4(stampBytes.length), endsAt = keysAt + 4 * m;
  for (var i = 0; i < m; i++) {
    b.setInt32(keysAt + 4 * i, cellKeys[i], Endian.little);
    b.setInt32(endsAt + 4 * (i + 1), cellEnds[i], Endian.little);
  }
  b.setInt32(endsAt, headBytes.length, Endian.little);
  // Pass 2: copy the header lines, then each row into its cell (file order).
  out.setRange(dataOffset, dataOffset + headBytes.length, headBytes);
  for (var r = 0; r < n; r++) {
    final k = keys[r], s = starts[r], e = ends[r];
    final w = dataOffset + at[k]!;
    out.setRange(w, w + e - s, src, s);
    out[w + e - s] = 0x0A;
    at[k] = at[k]! + e - s + 1;
  }
  return out;
}

/// The data section of a whole QCEL [file] (a normalized file: header lines
/// + rows) if it is valid and built from [stamp]; null otherwise.
Uint8List? cellFileData(Uint8List file, String stamp) {
  final idx = CellIndex.parse(file);
  if (idx == null || idx.stamp != stamp || file.length != idx.dataOffset + idx.dataLength) return null;
  return Uint8List.sublistView(file, idx.dataOffset);
}

/// Half-width in degrees of longitude of a box of [radiusM] around latitude
/// [lat] (as the playground queries use), capped at 180.
double boxHalfWidthLonDeg(double lat, double radiusM) {
  final cosLat = math.cos(lat * math.pi / 180).abs();
  if (cosLat < 1e-6) return 180;
  return math.min(180.0, radiusM / (111320.0 * cosLat));
}
