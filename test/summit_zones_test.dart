import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:qth_dashboard/models/poi_category.dart';
import 'package:qth_dashboard/refdata/activation_rules.dart';
import 'package:qth_dashboard/refdata/summit_zones.dart';

/// Cross-language fixture written by tool/summit_zones/write_fixture.py
/// (the Python writer used for the real assets).
const _fixtureDir = 'tool/summit_zones/testdata';
const _assetsDir = 'assets/zones';

ZoneBytesLoader _dirLoader(String dir, [List<String>? log]) => (name) async {
      log?.add(name);
      final f = File('$dir/$name');
      return f.existsSync() ? f.readAsBytesSync() : null;
    };

void main() {
  group('fixture (Python writer → Dart reader)', () {
    final expected = jsonDecode(File('$_fixtureDir/expected.json').readAsStringSync())
        as Map<String, dynamic>;

    test('every zone decodes exactly', () async {
      final zones = SummitZones(_dirLoader(_fixtureDir));
      for (final e in expected.entries) {
        final want = e.value as Map<String, dynamic>;
        final z = await zones.polygonFor('sota', e.key);
        expect(z, isNotNull, reason: e.key);
        expect(z!.flags, want['flags']);
        expect(z.demAltM, want['demAlt']);
        final s = want['summit'] as List;
        expect(z.summitLat, closeTo((s[0] as int) / 1e5, 1e-12));
        expect(z.summitLon, closeTo((s[1] as int) / 1e5, 1e-12));
        final rings = want['rings'] as List;
        expect(z.rings.length, rings.length);
        for (var k = 0; k < rings.length; k++) {
          final pts = rings[k] as List;
          expect(z.rings[k].length, pts.length * 2);
          for (var i = 0; i < pts.length; i++) {
            final p = pts[i] as List;
            expect(z.rings[k][2 * i], closeTo((p[0] as int) / 1e5, 1e-12));
            expect(z.rings[k][2 * i + 1], closeTo((p[1] as int) / 1e5, 1e-12));
          }
        }
      }
    });

    test('flags', () async {
      final zones = SummitZones(_dirLoader(_fixtureDir));
      final a = (await zones.polygonFor('sota', 'SP/BZ-001'))!;
      expect(a.capped, isFalse);
      expect(a.summitAtSearchEdge, isFalse);
      final b = (await zones.polygonFor('sota', 'SP/BZ-002'))!;
      expect(b.capped, isTrue);
      expect(b.summitAtSearchEdge, isTrue);
    });

    test('lookup is case-insensitive; unknown refs and programs give null', () async {
      final zones = SummitZones(_dirLoader(_fixtureDir));
      expect(await zones.polygonFor('sota', ' sp/bz-001 '), isNotNull);
      expect(await zones.polygonFor('sota', 'SP/BZ-099'), isNull);
      expect(await zones.polygonFor('sota', 'OE/TI-001'), isNull);
      expect(await zones.polygonFor('pota', 'SP-0001'), isNull);
    });

    test('index once, each chunk loaded once (LRU)', () async {
      final log = <String>[];
      final zones = SummitZones(_dirLoader(_fixtureDir, log));
      await Future.wait([
        zones.polygonFor('sota', 'SP/BZ-001'),
        zones.polygonFor('sota', 'SP/BZ-002'),
      ]);
      await zones.polygonFor('sota', 'SP/BZ-003');
      expect(log, ['index.json', 'sota-SP.bin']);
      expect(zones.chunkLoads, 1);
    });

    test('missing index, newer format and corrupt chunk give null, not a throw', () async {
      expect(await SummitZones((_) async => null).polygonFor('sota', 'SP/BZ-001'), isNull);

      final idx = File('$_fixtureDir/index.json').readAsStringSync();
      final newer = idx.replaceFirst('"format": 1', '"format": 2');
      expect(newer, isNot(idx));
      final fixture = _dirLoader(_fixtureDir);
      final z2 = SummitZones((n) async =>
          n == 'index.json' ? Uint8List.fromList(utf8.encode(newer)) : await fixture(n));
      expect(await z2.polygonFor('sota', 'SP/BZ-001'), isNull);

      final chunk = File('$_fixtureDir/sota-SP.bin').readAsBytesSync();
      final cut = Uint8List.sublistView(chunk, 0, chunk.length - 3);
      final z3 = SummitZones(
          (n) async => n == 'index.json' ? Uint8List.fromList(utf8.encode(idx)) : cut);
      expect(await z3.polygonFor('sota', 'SP/BZ-001'), isNull);
      expect(() => SummitZoneChunk.parse(Uint8List.fromList([1, 2, 3, 4, 5])),
          throwsFormatException);
    });
  });

  test('chunk keys mirror the Python codec', () {
    expect(zoneAssocKey('SP/BZ-001'), 'SP');
    expect(zoneRegionKey('SP/BZ-001'), 'SP/BZ');
    expect(zoneAssocKey('CEM-001'), 'CEM');
    expect(zoneRegionKey('CU/CU-FA-00'), 'CU/CU-FA');
    expect(zoneAssocKey('ODD'), '_');
    expect(zoneRegionKey('ODD'), '_');
  });

  group('bundled assets/zones', () {
    final indexFile = File('$_assetsDir/index.json');
    final skip = indexFile.existsSync() ? null : 'assets/zones not generated';

    test('programs and zone heights match the vertical rules', () async {
      final idx = SummitZonesIndex.parse(indexFile.readAsBytesSync())!;
      expect(idx.supported, isTrue);
      expect(idx.attribution, contains('Copernicus'));
      final vertical = {
        for (final e in activationRules.entries)
          if (e.value.zone == ZoneKind.vertical) e.key.id: e.value.zoneMeters,
      };
      for (final e in idx.programs.entries) {
        expect(vertical[e.key], e.value.zoneMeters, reason: e.key);
        expect(e.value.count, greaterThan(0));
      }
      // Every vertical program with a reference table has zones.
      expect(idx.programs.keys.toSet(), vertical.keys.toSet());
      for (final p in PoiCategory.values) {
        if (!vertical.containsKey(p.id)) expect(idx.programs.containsKey(p.id), isFalse);
      }
    }, skip: skip);

    test('Babia Gora (SP/BZ-001): zone around the summit, every chunk parses', () async {
      final zones = SummitZones(_dirLoader(_assetsDir), maxChunks: 2);
      final z = (await zones.polygonFor('sota', 'SP/BZ-001'))!;
      expect(z.demAltM, inInclusiveRange(1700, 1740));
      expect(z.summitLat, closeTo(49.5732, 0.003));
      expect(z.summitLon, closeTo(19.5296, 0.004));
      expect(z.capped, isFalse);
      final ring = z.rings.first;
      expect(_contains(ring, z.summitLat, z.summitLon), isTrue);

      // Largest chunk: parse time stays small (UI-thread budget ~8 ms).
      final idx = (await zones.index())!;
      var largest = '';
      var largestBytes = 0;
      var total = 0;
      for (final p in idx.programs.values) {
        for (final f in p.chunks.values) {
          final b = File('$_assetsDir/$f').readAsBytesSync();
          final c = SummitZoneChunk.parse(b);
          total += c.length;
          for (final r in c.refs.take(50)) {
            final zz = c.zone(r)!;
            expect(zz.rings, isNotEmpty);
            expect(zz.rings.first.length, greaterThanOrEqualTo(6));
          }
          if (b.length > largestBytes) {
            largestBytes = b.length;
            largest = f;
          }
        }
      }
      expect(total, idx.programs.values.fold<int>(0, (s, p) => s + p.count));
      final b = File('$_assetsDir/$largest').readAsBytesSync();
      final sw = Stopwatch()..start();
      for (var i = 0; i < 10; i++) {
        SummitZoneChunk.parse(b);
      }
      final ms = sw.elapsedMicroseconds / 10 / 1000;
      // ignore: avoid_print
      print('largest chunk $largest: $largestBytes B, parse ${ms.toStringAsFixed(2)} ms');
      expect(ms, lessThan(30)); // generous for slow CI; typical ~1–3 ms
    }, skip: skip);
  });
}

bool _contains(Float64List ring, double lat, double lon) {
  var inside = false;
  final n = ring.length ~/ 2;
  for (var i = 0, j = n - 1; i < n; j = i++) {
    final yi = ring[2 * i], xi = ring[2 * i + 1];
    final yj = ring[2 * j], xj = ring[2 * j + 1];
    if ((yi > lat) != (yj > lat) && lon < (xj - xi) * (lat - yi) / (yj - yi) + xi) {
      inside = !inside;
    }
  }
  return inside;
}
