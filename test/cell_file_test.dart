// Audit batch A, item 1: the cell-sorted copy (QCEL) of a normalized file —
// layout round trip, the data section is a valid normalized file with every
// row, and the byte ranges of a box hold every row a streaming scan could
// return (antimeridian, poles, non-finite coordinates, CRLF files).
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:qth_dashboard/refdata/cell_file.dart';
import 'package:qth_dashboard/refdata/playgrounds.dart';
import 'package:qth_dashboard/refdata/ref_table.dart';

Uint8List _file(List<String> rows, {String eol = '\n'}) => Uint8List.fromList(utf8.encode([
      '#qthrefs\t1\tplayground\t2026-12-21\t${rows.length}',
      '#pack\tid=playground-world\tversion=1\tcoverage=world',
      ...rows,
    ].join(eol) + eol));

String _row(String ref, Object lat, Object lon, {String flags = ''}) => '$ref\t\t$lat\t$lon\t\t\t\t$flags';

List<String> _refsOf(Uint8List data) => [
      for (final l in utf8.decode(data).split('\n'))
        if (l.isNotEmpty && !l.startsWith('#')) l.split('\t').first,
    ];

void main() {
  final rnd = Random(11);
  final rows = [
    for (var i = 0; i < 2000; i++)
      _row('n$i', (-90 + rnd.nextDouble() * 180).toStringAsFixed(5), (-180 + rnd.nextDouble() * 360).toStringAsFixed(5),
          flags: i % 5 == 0 ? 'R' : ''),
    _row('pole-n', 90, 0), _row('pole-s', -90, 45), _row('am-e', 10, 180), _row('am-w', 10, -180),
    _row('nan', 'NaN', 3), _row('inf', 5, 'Infinity'),
    'nocoords\tname',
    _row('bad', 'x', 'y'),
  ];
  final src = _file(rows);

  test('round trip: header, stamp, cells ascending; data = header lines + every row with coordinates', () {
    final f = buildCellFile(src, 'stamp-1');
    final idx = CellIndex.parse(f)!;
    expect(idx.stamp, 'stamp-1');
    expect(cellIndexLength(Uint8List.sublistView(f, 0, cellHeaderPrefix)), idx.dataOffset);
    for (var i = 1; i < idx.keys.length; i++) {
      expect(idx.keys[i], greaterThan(idx.keys[i - 1]));
    }
    expect(idx.keys.first, alwaysScanKey, reason: 'NaN / infinite rows');
    final data = cellFileData(f, 'stamp-1')!;
    expect(cellFileData(f, 'stamp-2'), isNull, reason: 'stale stamp');
    expect(cellFileData(Uint8List.sublistView(f, 0, f.length - 1), 'stamp-1'), isNull, reason: 'truncated');
    final text = utf8.decode(data);
    expect(text.startsWith('#qthrefs\t1\tplayground'), isTrue);
    final want = _refsOf(src)
      ..remove('nocoords')
      ..remove('bad');
    expect(_refsOf(data)..sort(), want..sort());
    // The data loads as a table with the same rows and header (RefTable
    // can't index non-finite coordinates, so without those two rows).
    final finite = _file([for (final r in rows) if (!r.startsWith('nan') && !r.startsWith('inf')) r]);
    final a = RefTable.fromBytes(finite), b = RefTable.fromBytes(cellFileData(buildCellFile(finite, 's'), 's')!);
    expect(b.length, a.length);
    expect(b.header?.count, a.header?.count);
    expect(restrictedPlaygroundRows(b).length, restrictedPlaygroundRows(a).length);
  });

  test('CRLF files and a missing final newline give the same copy', () {
    final crlf = _file(rows, eol: '\r\n');
    final lf = _file(rows);
    final noFinal = Uint8List.sublistView(lf, 0, lf.length - 1);
    expect(buildCellFile(crlf, 's'), buildCellFile(lf, 's'));
    expect(buildCellFile(noFinal, 's'), buildCellFile(lf, 's'));
  });

  test('rows of a cell keep file order', () {
    final f = buildCellFile(_file([_row('a', 50.5, 20.5), _row('x', 10, 10), _row('b', 50.1, 20.9)]), 's');
    expect(_refsOf(cellFileData(f, 's')!), ['x', 'a', 'b']);
  });

  test('box ranges hold every row a streaming scan finds (random boxes, poles, antimeridian)', () {
    final f = buildCellFile(src, 's');
    final idx = CellIndex.parse(f)!;
    final queries = [
      for (var i = 0; i < 300; i++) (-90 + rnd.nextDouble() * 180, -180 + rnd.nextDouble() * 360),
      (90.0, 0.0), (-90.0, 0.0), (10.0, 180.0), (10.0, -180.0), (10.0, 179.99), (89.99, 179.99), (0.0, 540.0),
    ];
    for (final (lat, lon) in queries) {
      for (final r in [1000.0, 150000.0, 900000.0]) {
        final dLat = r / 110574.0 * 1.000001 + 1e-9, dLon = boxHalfWidthLonDeg(lat, r) * 1.000001 + 1e-9;
        final chunks = [
          for (final (s, e) in idx.rangesForBox(lat - dLat, lat + dLat, lon, dLon))
            Uint8List.sublistView(f, idx.dataOffset + s, idx.dataOffset + e),
        ];
        final got = scanPlaygroundsNear(chunks, lat, lon, r);
        final want = scanPlaygroundsNear([src], lat, lon, r);
        // (NaN != NaN: rows with non-finite coordinates compare by ref.)
        Set<(String, double)> key(List<PlaygroundNearHit> l) =>
            {for (final h in l) (h.row.ref, h.distM.isNaN ? -1 : h.distM)};
        expect(key(got), key(want), reason: '($lat, $lon) r=$r');
        expect(got.length, want.length);
      }
    }
  });

  test('ranges: whole lines only, contiguous cells merged, the always-scan cell included', () {
    final f = buildCellFile(src, 's');
    final idx = CellIndex.parse(f)!;
    final ranges = idx.rangesForBox(-90, 90, 0, 180);
    expect(ranges, hasLength(1), reason: 'the whole world is one range');
    expect(ranges.single, (idx.dataStart, idx.dataLength));
    final small = idx.rangesForBox(50, 50.001, 20, 0.001);
    final data = Uint8List.sublistView(f, idx.dataOffset);
    for (final (s, e) in small) {
      expect(s == idx.dataStart || data[s - 1] == 0x0A, isTrue);
      expect(data[e - 1], 0x0A);
    }
    expect(_refsOf(Uint8List.fromList([for (final (s, e) in small) ...data.sublist(s, e)])), contains('nan'));
  });

  test('cellKeyOf matches the table grid rule', () {
    expect(cellKeyOf(90, 0), cellKeyOf(89.5, 0));
    expect(cellKeyOf(-91, 0), cellKeyOf(-90, 0));
    expect(cellKeyOf(0, 180), cellKeyOf(0, -180));
    expect(cellKeyOf(0, 359.5), cellKeyOf(0, -0.5));
    expect(cellKeyOf(double.nan, 0), alwaysScanKey);
  });
}
