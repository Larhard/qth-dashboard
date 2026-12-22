import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:qth_dashboard/refdata/ref_table.dart';

/// S22: RefTable.binaryParts / fromBinary — the web planner's table cache
/// restores a table without parsing; it must be the very same table.
void main() {
  /// Exact equality of everything fromBytes derives, plus query answers.
  void expectSame(RefTable a, RefTable b, {Random? rnd}) {
    expect(a.length, b.length);
    expect(identical(a.rawBytes, b.rawBytes) || _eqBytes(a.rawBytes, b.rawBytes), isTrue);
    expect(a.header?.categoryId, b.header?.categoryId);
    expect(a.header?.date, b.header?.date);
    expect(a.header?.count, b.header?.count);
    for (var i = 0; i < a.length; i++) {
      if (a.lats[i] != b.lats[i] || a.lons[i] != b.lons[i] || a.rowStart(i) != b.rowStart(i) ||
          a.rowEnd(i) != b.rowEnd(i)) {
        fail('row $i differs');
      }
    }
    // Grid: every cell in the same order (box queries walk cells; a world box
    // lists every row in grid order).
    expect(a.indicesInBounds(-90, -180, 90, 180, limit: 1 << 30), b.indicesInBounds(-90, -180, 90, 180, limit: 1 << 30));
    expect(a.indicesInBounds(-20, 170, 10, -170), b.indicesInBounds(-20, 170, 10, -170)); // antimeridian
    expect(a.indicesInBounds(49, 14, 55, 24, limit: 300), b.indicesInBounds(49, 14, 55, 24, limit: 300));
    final r = rnd ?? Random(1);
    for (var q = 0; q < 40; q++) {
      final lat = -70 + r.nextDouble() * 140, lon = -180 + r.nextDouble() * 360;
      expect(a.nearestK(lat, lon, 9), b.nearestK(lat, lon, 9), reason: 'nearestK at $lat,$lon');
    }
    if (a.length > 0) {
      final picks = {for (var q = 0; q < 20; q++) a.row(r.nextInt(a.length)).ref};
      expect(a.rowsWithRefsIgnoreCase(picks), b.rowsWithRefsIgnoreCase(picks));
      final i = r.nextInt(a.length);
      expect(a.row(i).toTsv(), b.row(i).toTsv());
    }
  }

  RefTable roundTrip(RefTable t, Uint8List data) {
    final back = RefTable.fromBinary(t.toBinary(), data);
    expect(back, isNotNull);
    return back!;
  }

  Uint8List synthetic() {
    final b = StringBuffer('#qthrefs\t1\tsota\t2026-01-01\t3000\r\n# comment\n');
    final rnd = Random(3);
    for (var i = 0; i < 3000; i++) {
      if (i % 97 == 0) b.write('BAD\tno coords\tx\ty\n');
      if (i % 131 == 0) b.write('\n');
      b.write('R/$i\tName $i\t${(-89 + rnd.nextDouble() * 178).toStringAsFixed(5)}\t'
          '${(-180 + rnd.nextDouble() * 360).toStringAsFixed(5)}\t0\t0\t0\t${i.isEven ? '\r' : ''}\n');
    }
    return Uint8List.fromList(b.toString().codeUnits);
  }

  group('round trip', () {
    test('synthetic file (header, comments, CRLF, bad rows, poles and antimeridian)', () {
      final data = synthetic();
      final t = RefTable.fromBytes(data);
      expect(t.length, 3000);
      expectSame(roundTrip(t, data), t);
    });

    test('empty file, header only, no header', () {
      for (final s in ['', '#qthrefs\t1\tgia\t2026-02-03\t0\n', 'A\tx\t1\t2\nB\ty\t-3\t179.5\n']) {
        final data = Uint8List.fromList(s.codeUnits);
        final t = RefTable.fromBytes(data);
        expectSame(roundTrip(t, data), t);
      }
    });

    test('a header with a UTC time of day survives exactly', () {
      final data = Uint8List.fromList('#qthrefs\t1\tpota\t2026-02-03T04:05:06.789Z\t1\nA\tx\t1\t2\n'.codeUnits);
      final t = RefTable.fromBytes(data);
      expect(t.header!.date.isUtc, isTrue);
      final back = roundTrip(t, data);
      expect(back.header!.date, t.header!.date);
      expect(back.header!.date.isUtc, isTrue);
    });

    test('binaryParts are 8-byte aligned and concatenate to toBinary', () {
      final t = RefTable.fromBytes(synthetic());
      final parts = t.binaryParts();
      var at = 0;
      for (final p in parts) {
        if (p.length == 4 * t.length) expect(at % 4, 0); // row starts / ends / grid rows (Int32)
        if (p.length == 8 * t.length) expect(at % 8, 0); // lats / lons (Float64)
        at += p.length;
      }
      expect(t.toBinary().length, at);
    });

    for (final id in ['sota', 'pota', 'wwff']) {
      test('real $id file', () {
        final f = File('assets/refs/$id.tsv');
        if (!f.existsSync()) return markTestSkipped('no bundled reference data');
        final data = f.readAsBytesSync();
        final t = RefTable.fromBytes(data);
        final sw = Stopwatch()..start();
        final bin = t.toBinary();
        final tWrite = sw.elapsedMilliseconds;
        sw.reset();
        final back = RefTable.fromBinary(bin, data)!;
        // ignore: avoid_print
        print('$id: ${t.length} rows, binary ${bin.length} B, toBinary ${tWrite}ms, fromBinary ${sw.elapsedMilliseconds}ms');
        expectSame(back, t);
      });
    }

    test('real playground file (first ~6 MB slice)', () {
      final f = File('assets/refs/playground.tsv');
      if (!f.existsSync()) return markTestSkipped('no bundled playground data');
      final all = f.readAsBytesSync();
      var end = min(all.length, 6 << 20);
      while (end < all.length && all[end - 1] != 0x0A) {
        end++;
      }
      final data = Uint8List.sublistView(all, 0, end);
      final t = RefTable.fromBytes(data);
      expect(t.length, greaterThan(50000));
      expectSame(roundTrip(t, data), t);
    });
  });

  group('bad input → null, never a throw', () {
    final data = synthetic();
    final t = RefTable.fromBytes(data);
    final good = t.toBinary();

    Uint8List patched(int word, int value) {
      final b = Uint8List.fromList(good);
      b.buffer.asInt32List()[word] = value;
      return b;
    }

    test('empty / short / truncated / extended', () {
      expect(RefTable.fromBinary(Uint8List(0), data), isNull);
      expect(RefTable.fromBinary(Uint8List(16), data), isNull);
      expect(RefTable.fromBinary(Uint8List.sublistView(good, 0, good.length - 4), data), isNull);
      expect(RefTable.fromBinary(Uint8List.fromList([...good, 0, 0, 0, 0, 0, 0, 0, 0]), data), isNull);
    });

    test('wrong magic, other format version, wrong file length', () {
      expect(RefTable.fromBinary(patched(0, 0x12345678), data), isNull);
      expect(RefTable.fromBinary(patched(1, RefTable.binaryFormatVersion + 1), data), isNull);
      expect(RefTable.fromBinary(patched(1, 0), data), isNull);
      expect(RefTable.fromBinary(good, Uint8List.sublistView(data, 0, data.length - 1)), isNull);
      expect(RefTable.fromBinary(patched(2, -5), data), isNull);
      expect(RefTable.fromBinary(patched(2, 1 << 29), data), isNull);
      expect(RefTable.fromBinary(patched(4, 1 << 29), data), isNull);
      expect(RefTable.fromBinary(patched(5, 1 << 29), data), isNull);
    });

    test('out-of-range row offsets and grid entries', () {
      final n = t.length;
      final words = good.lengthInBytes ~/ 4;
      final rowsAt = words - n; // cell rows are the last section
      final recWords = (good.buffer.asInt32List()[5] + 7) ~/ 8 * 2;
      final startsAt = 8 + recWords;
      expect(RefTable.fromBinary(patched(startsAt, -1), data), isNull);
      expect(RefTable.fromBinary(patched(startsAt + n, data.length + 1), data), isNull); // an end
      expect(RefTable.fromBinary(patched(rowsAt, n), data), isNull);
      expect(RefTable.fromBinary(patched(rowsAt - 1, n + 1), data), isNull); // last cell offset
    });

    test('random garbage and random byte flips', () {
      final rnd = Random(9);
      for (var k = 0; k < 50; k++) {
        final junk = Uint8List.fromList(List.generate(rnd.nextInt(4000), (_) => rnd.nextInt(256)));
        expect(() => RefTable.fromBinary(junk, data), returnsNormally);
        final flipped = Uint8List.fromList(good);
        for (var j = 0; j < 8; j++) {
          flipped[rnd.nextInt(flipped.length)] = rnd.nextInt(256);
        }
        final r = RefTable.fromBinary(flipped, data);
        if (r != null) {
          // Undetected flips can only hit coordinates or rows inside the
          // bounds checks: queries must still run.
          expect(() => r.nearestK(50, 20, 5), returnsNormally);
          expect(() => r.indicesInBounds(-90, -180, 90, 180), returnsNormally);
        }
      }
    });

    test('a misaligned buffer is copied, not rejected', () {
      final shifted = Uint8List(good.length + 1)..setRange(1, good.length + 1, good);
      final back = RefTable.fromBinary(Uint8List.sublistView(shifted, 1), data);
      expect(back, isNotNull);
      expectSame(back!, t);
    });
  });
}

bool _eqBytes(Uint8List a, Uint8List b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}
