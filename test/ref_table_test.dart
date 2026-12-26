import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:qth_dashboard/services/poi_service.dart';
import 'package:qth_dashboard/models/ham_ref.dart';
import 'package:qth_dashboard/models/poi_category.dart';
import 'package:qth_dashboard/refdata/activation_rules.dart';
import 'package:qth_dashboard/refdata/ref_table.dart';
import 'package:qth_dashboard/utils/geo_utils.dart';

RefTable _table(List<(double, double)> pts) => RefTable.fromColumns(
      [for (var i = 0; i < pts.length; i++) 'R$i\tn$i\t${pts[i].$1}\t${pts[i].$2}\t0\t0\t0\t'],
      Float64List.fromList([for (final p in pts) p.$1]),
      Float64List.fromList([for (final p in pts) p.$2]),
    );

List<int> _brute(List<(double, double)> pts, double lat, double lon, int k) {
  final idx = List<int>.generate(pts.length, (i) => i)
    ..sort((a, b) => haversineKm(lat, lon, pts[a].$1, pts[a].$2)
        .compareTo(haversineKm(lat, lon, pts[b].$1, pts[b].$2)));
  return idx.take(k).toList();
}

void main() {
  group('loading sizes the arrays exactly (2 GB phones)', () {
    test('countLines counts line breaks', () {
      expect(countLines(Uint8List(0)), 0);
      expect(countLines(Uint8List.fromList('a\nb\n'.codeUnits)), 2);
      expect(countLines(Uint8List.fromList('a\nb'.codeUnits)), 1);
      expect(rowCapacity(Uint8List.fromList('a\nb'.codeUnits)), 2);
      expect(rowCapacity(Uint8List.fromList('a\nb\n'.codeUnits)), 2);
      expect(rowCapacity(Uint8List(0)), 0);
    });

    test('rows far shorter than the old 40-byte guess (playground-like) all load, with or without a final break', () {
      // ~17-byte rows: the old size guess held under half of them.
      final rows = [for (var i = 0; i < 5000; i++) '$i\t\t${(i % 80) * 0.5}\t${(i % 300) * 0.5}'];
      for (final text in ['# header\n${rows.join('\n')}\n', '# header\n${rows.join('\n')}', rows.join('\r\n')]) {
        final t = RefTable.fromTsv(text);
        expect(t.length, rows.length);
        expect(t.lats[4999], (4999 % 80) * 0.5);
        expect(t.lons[123], (123 % 300) * 0.5);
        expect(t.row(42).ref, '42');
      }
    });
  });

  group('RefTable spatial search', () {
    final rnd = Random(42);
    // Dense cluster in Europe + sparse world-wide points + Pacific dateline points.
    final pts = <(double, double)>[
      for (var i = 0; i < 4000; i++) (45 + rnd.nextDouble() * 10, 5 + rnd.nextDouble() * 20),
      for (var i = 0; i < 400; i++) (-80 + rnd.nextDouble() * 160, -180 + rnd.nextDouble() * 360),
      (-17.0, 179.8), (-17.1, -179.9), (65.0, 179.5), (65.1, -179.6),
    ];
    final t = _table(pts);

    test('nearestK equals brute force for many random queries', () {
      for (var q = 0; q < 120; q++) {
        final lat = -85 + rnd.nextDouble() * 170, lon = -180 + rnd.nextDouble() * 360;
        final got = t.nearestK(lat, lon, 5).map((h) => h.index).toList();
        expect(got, _brute(pts, lat, lon, 5), reason: 'query ($lat, $lon)');
      }
    });

    test('far from everything (the brute-force fallback with its latitude cut) = brute force', () {
      // Only a dense blob and a few far points: open-sea queries leave the
      // 60-ring search and take the fallback, with and without k found.
      final r2 = Random(7);
      final sparse = <(double, double)>[
        for (var i = 0; i < 3000; i++) (50 + r2.nextDouble(), 19 + r2.nextDouble()),
        for (var i = 0; i < 12; i++) (-70 + r2.nextDouble() * 140, -180 + r2.nextDouble() * 360),
      ];
      final ts = _table(sparse);
      for (final (lat, lon) in [(-40.0, -120.0), (0.0, -30.0), (-80.0, 100.0), (85.0, -170.0), (10.0, 170.0)]) {
        for (final k in [1, 3, 20]) {
          expect(ts.nearestK(lat, lon, k).map((h) => h.index).toList(), _brute(sparse, lat, lon, k),
              reason: '($lat, $lon) k=$k');
        }
      }
    });

    test('finds neighbours across the antimeridian', () {
      // Query just west of 180°: the closest point is just east of it (lon -179.9).
      final hit = t.nearest(-17.1, 179.95)!;
      expect(pts[hit.index], (-17.1, -179.9));
    });

    test('high-latitude queries stay exact', () {
      expect(t.nearestK(65.05, -179.99, 2).map((h) => h.index).toList(),
          _brute(pts, 65.05, -179.99, 2));
    });

    test('nearest distance matches haversine and lines decode', () {
      final hit = t.nearest(50, 10)!;
      expect(hit.distKm, closeTo(haversineKm(50, 10, pts[hit.index].$1, pts[hit.index].$2), 1e-9));
      expect(t.row(hit.index).ref, 'R${hit.index}');
    });

    test('empty table and k larger than the table', () {
      expect(_table(const []).nearest(0, 0), isNull);
      expect(_table(const [(1.0, 1.0), (2.0, 2.0)]).nearestK(0, 0, 10), hasLength(2));
    });

    test('P2-6 bounded heap: nearest (k = 1) and large k equal brute force, distances ascending', () {
      for (var q = 0; q < 60; q++) {
        final lat = 44 + rnd.nextDouble() * 12, lon = 4 + rnd.nextDouble() * 22; // inside the dense cluster
        expect(t.nearest(lat, lon)!.index, _brute(pts, lat, lon, 1).single, reason: 'query ($lat, $lon)');
        final many = t.nearestK(lat, lon, 300);
        expect(many.map((h) => h.index).toList(), _brute(pts, lat, lon, 300));
        for (var i = 1; i < many.length; i++) {
          expect(many[i].distKm, greaterThanOrEqualTo(many[i - 1].distKm));
        }
      }
      expect(t.nearestK(0, 0, pts.length + 5), hasLength(pts.length), reason: 'k capped at the table size');
    });

    test('fromTsv reads a normalized file and its header', () {
      final text = encodeRefFile('pota', DateTime(2026, 1, 2), const [
        HamRef(ref: 'US-0001', name: 'Acadia', lat: 44.31, lon: -68.2034),
        HamRef(ref: 'US-0002', name: 'Alagnak', lat: 59.0908, lon: -156.463),
      ]);
      final tt = RefTable.fromTsv(text);
      expect(tt.length, 2);
      expect(tt.header!.count, 2);
      expect(tt.row(tt.nearest(44, -68)!.index).name, 'Acadia');
    });
  });

  group('activation rules', () {
    test('every reference program has a rule entry', () {
      for (final c in PoiCategory.references) {
        expect(activationRules[c], isNotNull, reason: '${c.id} has no activation rule');
      }
    });

    test('SOTA: 25 m vertical zone, 4 QSOs, points', () {
      final r = activationRules[PoiCategory.sota]!;
      expect(r.zone, ZoneKind.vertical);
      expect(r.zoneMeters, 25);
      expect(r.minQsos, 4);
      expect(r.hasPoints, isTrue);
    });

    test('vertical-zone estimate: inside, below, too far, no altitude', () {
      final inside = estimateVerticalZone(summitAltM: 1310, gpsAltM: 1295, distKm: 0.2, zoneMeters: 25)!;
      expect(inside.deltaM, -15);
      expect(inside.likelyInZone, isTrue);
      final below = estimateVerticalZone(summitAltM: 1310, gpsAltM: 1250, distKm: 0.8, zoneMeters: 25)!;
      expect(below.likelyInZone, isFalse);
      expect(estimateVerticalZone(summitAltM: 1310, gpsAltM: 1400, distKm: 12, zoneMeters: 25), isNull,
          reason: 'being high on another hill must not count');
      expect(estimateVerticalZone(summitAltM: 0, gpsAltM: 900, distKm: 0.1, zoneMeters: 25), isNull);
      expect(estimateVerticalZone(summitAltM: 900, gpsAltM: 0, distKm: 0.1, zoneMeters: 25), isNull);
    });
  });

  test('shared ref-data layer stays Flutter-free (the build tool imports it)', () {
    // tool/fetch_refs.dart runs on the plain Dart VM, which has no dart:ui.
    for (final dir in ['lib/models', 'lib/refdata', 'lib/config']) {
      for (final f in Directory(dir).listSync().whereType<File>().where((f) => f.path.endsWith('.dart'))) {
        expect(f.readAsStringSync(), isNot(contains('package:flutter')),
            reason: '${f.path} imports Flutter but is shared with tool/fetch_refs.dart');
      }
    }
  });

  test('radius-zone check: point objects only, not LLOTA (measured from shore)', () {
    final bota = activationRules[PoiCategory.bota]!;
    expect(inRadiusZone(bota, 0.9), isTrue);
    expect(inRadiusZone(bota, 1.2), isFalse);
    expect(inRadiusZone(activationRules[PoiCategory.llota]!, 0.05), isNull);
    expect(inRadiusZone(activationRules[PoiCategory.sota]!, 0.0), isNull);
  });

  group('POI long-press cycling', () {
    const a = PoiCategory.cityLarge, b = PoiCategory.sota, c = PoiCategory.pota;
    test('advances and wraps', () {
      expect(PoiService.nextActive([a, b, c], a), b);
      expect(PoiService.nextActive([a, b, c], c), a);
    });
    test('current no longer enabled → first active', () {
      expect(PoiService.nextActive([b, c], a), b);
    });
    test('nothing enabled → null', () {
      expect(PoiService.nextActive([], a), isNull);
    });
  });

  group('RefTable time-sliced parse (web)', () {
    void expectSame(RefTable a, RefTable b) {
      expect(a.length, b.length);
      expect(a.header?.count, b.header?.count);
      for (var i = 0; i < a.length; i++) {
        expect(a.lats[i], b.lats[i]);
        expect(a.lons[i], b.lons[i]);
        expect(a.rowStart(i), b.rowStart(i));
        expect(a.rowEnd(i), b.rowEnd(i));
      }
      expect(a.indicesInBounds(-90, -180, 90, 180, limit: 1 << 30),
          b.indicesInBounds(-90, -180, 90, 180, limit: 1 << 30));
      expect(a.nearestK(50, 20, 7).map((h) => h.index), b.nearestK(50, 20, 7).map((h) => h.index));
    }

    test('fromBytesAsync with tiny slices equals fromBytes (comments, CRLF, bad rows)', () async {
      final b = StringBuffer('#qthrefs\t1\tsota\t2026-01-01\t2000\r\n');
      final rnd = Random(7);
      for (var i = 0; i < 2000; i++) {
        if (i % 97 == 0) b.write('BAD\tno coords\tx\ty\n');
        if (i % 131 == 0) b.write('\n');
        b.write('R/$i\tName $i\t${(-80 + rnd.nextDouble() * 160).toStringAsFixed(5)}\t'
            '${(-180 + rnd.nextDouble() * 360).toStringAsFixed(5)}\t0\t0\t0\t${i.isEven ? '\r' : ''}\n');
      }
      final bytes = Uint8List.fromList(b.toString().codeUnits);
      final sync = RefTable.fromBytes(bytes);
      expect(sync.length, 2000);
      expectSame(await RefTable.fromBytesAsync(bytes, sliceMs: 0), sync);
      expect((await RefTable.fromBytesAsync(Uint8List(0), sliceMs: 0)).isEmpty, isTrue);
    });

    test('real SOTA file: sliced parse equals one-shot parse', () async {
      final f = File('assets/refs/sota.tsv');
      if (!f.existsSync()) return markTestSkipped('no bundled reference data');
      final bytes = f.readAsBytesSync();
      expectSame(await RefTable.fromBytesAsync(bytes, sliceMs: 2), RefTable.fromBytes(bytes));
    });
  });

  group('RefTable.rowsWithRefsIgnoreCase', () {
    final t = RefTable.fromColumns(
      ['llro-0156\tLacul\t45\t25', 'LLRO-0001\tMorii\t44\t26', 'Ab/Cd-1\tX\t1\t1', 'ŁÓ-1\tY\t2\t2'],
      Float64List.fromList([45, 44, 1, 2]),
      Float64List.fromList([25, 26, 1, 2]),
    );

    test('matches regardless of ASCII case; exact variant stays exact', () {
      expect(t.rowsWithRefsIgnoreCase({'LLRO-0156', 'llro-0001', 'AB/CD-1'}), [0, 1, 2]);
      expect(t.rowsWithRefs({'LLRO-0156', 'llro-0001'}), isEmpty);
      expect(t.rowsWithRefs({'llro-0156'}), [0]);
    });

    test('no partial / prefix matches; non-ASCII must match exactly', () {
      expect(t.rowsWithRefsIgnoreCase({'LLRO-015', 'LLRO-01566', 'LLRO'}), isEmpty);
      expect(t.rowsWithRefsIgnoreCase({'ŁÓ-1'}), [3]);
      expect(t.rowsWithRefsIgnoreCase({'łó-1'}), isEmpty);
      expect(t.rowsWithRefsIgnoreCase(const {}), isEmpty);
    });

    test('P2-5: the answer for a recently asked set is reused (no rescan); the caller\'s set may change', () {
      final u = RefTable.fromColumns(['A\tx\t1\t1', 'B\tx\t2\t2', 'C\tx\t3\t3'], Float64List.fromList([1, 2, 3]),
          Float64List.fromList([1, 2, 3]));
      final ids = {'A', 'C'};
      expect(u.rowsWithRefsIgnoreCase(ids), [0, 2]);
      final scans = u.refScanCount;
      expect(u.rowsWithRefsIgnoreCase({'C', 'A'}), [0, 2]);
      expect(u.refScanCount, scans, reason: 'same set → memo');
      ids.add('B'); // the memo kept a copy
      expect(u.rowsWithRefsIgnoreCase(ids), [0, 1, 2]);
      expect(u.refScanCount, scans + 1);
      for (final s in [{'A'}, {'B'}, {'C'}, {'A', 'B'}, {'B', 'C'}]) {
        u.rowsWithRefsIgnoreCase(s);
      }
      expect(u.rowsWithRefsIgnoreCase({'A', 'C'}), [0, 2]);
      expect(u.refScanCount, scans + 7, reason: 'only a few recent sets are kept');
    });
  });

  test('P2-7: a parsed table keeps no spare array capacity', () {
    // Short rows (≈ playgrounds: 25 bytes) make the builder's arrays grow.
    final text = StringBuffer();
    for (var i = 0; i < 5000; i++) {
      text.write('n$i\t\t${50 + i * 1e-4}\t20\n');
    }
    final t = RefTable.fromTsv(text.toString());
    expect(t.length, 5000);
    expect(t.lats.buffer.lengthInBytes, 5000 * 8);
    expect(t.lons.buffer.lengthInBytes, 5000 * 8);
    expect(t.lats[4999], closeTo(50.4999, 1e-9));
    expect(t.row(4999).ref, 'n4999');
  });
}
