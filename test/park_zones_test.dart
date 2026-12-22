import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:qth_dashboard/refdata/park_zones.dart';

/// Reader tests over a set written by the build tool's own codec
/// (encodeParkZoneChunk + a hand-written index in the tool's shape).

ParkZoneBytesLoader _dirLoader(String dir, [List<String>? log]) => (name) async {
      log?.add(name);
      final f = File('$dir/$name');
      return f.existsSync() ? f.readAsBytesSync() : null;
    };

const _square = [4925000, 1990000, 4925000, 2000000, 4930000, 2000000, 4930000, 1990000];
const _hole = [4926000, 1991000, 4929000, 1991000, 4929000, 1999000, 4926000, 1999000];
const _island = [4940000, 1990000, 4940000, 1991000, 4941000, 1991000, 4941000, 1990000];

late Directory _dir;

void _write(String name, List<int> bytes) => File('${_dir.path}/$name').writeAsBytesSync(bytes);

void main() {
  setUpAll(() {
    _dir = Directory.systemTemp.createTempSync('park_zones_test');
    _write(
        'pota-PL-1.bin',
        encodeParkZoneChunk([
          const ParkZoneEntry(
            ref: 'PL-0910',
            match: ParkZoneMatch.tag,
            flags: ParkZone.flagMultipart | ParkZone.flagHoles | ParkZone.flagSeveralElements,
            toleranceM: 30,
            osmIds: [ParkOsmId('relation', 2226518), ParkOsmId('way', 12345678901)],
            osmName: 'Tatrzański Park Narodowy',
            parts: [
              [_square, _hole],
              [_island],
            ],
          ),
          const ParkZoneEntry(ref: 'PL-0001', match: ParkZoneMatch.none),
        ]));
    _write(
        'pota-PL-2.bin',
        encodeParkZoneChunk([
          const ParkZoneEntry(ref: 'PL-1110', match: ParkZoneMatch.ambiguous),
          const ParkZoneEntry(
              ref: 'PL-2000', match: ParkZoneMatch.name, toleranceM: 15, parts: [
            [_square]
          ]),
        ]));
    _write(
        'zlota-ZLL.bin',
        encodeParkZoneChunk([
          const ParkZoneEntry(
              ref: 'ZLL/1068',
              match: ParkZoneMatch.contains,
              flags: ParkZone.flagLakeBand,
              toleranceM: 15,
              zoneMeters: 500,
              parts: [
                [_square]
              ]),
        ]));
    _write('wwff-SPFF.bin', utf8.encode('QPZ1garbage'));
    _write(
        'index.json',
        utf8.encode(jsonEncode({
          'format': 1,
          'version': 3,
          'scale': 100000,
          'attribution': '© OpenStreetMap contributors',
          'contentSha256': 'x',
          'programs': {
            'pota': {
              'groups': {
                'PL': [
                  {'from': 'PL-1110', 'f': 'pota-PL-2.bin', 'n': 2, 'b': 1},
                  {'from': 'PL-0001', 'f': 'pota-PL-1.bin', 'n': 2, 'b': 1},
                ],
              },
            },
            'zlota': {
              'groups': {
                'ZLL': [
                  {'from': 'ZLL/1068', 'f': 'zlota-ZLL.bin', 'n': 1, 'b': 1}
                ]
              }
            },
            'wwff': {
              'groups': {
                'SPFF': [
                  {'from': 'SPFF-0001', 'f': 'wwff-SPFF.bin', 'n': 1, 'b': 1}
                ]
              }
            },
          },
          'regions': {
            'PL': {'name': 'Poland', 'kind': 'country', 'group': 'europe', 'files': ['pota-PL-1.bin'], 'bytes': 9, 'refs': 2},
          },
        })));
  });

  tearDownAll(() => _dir.deleteSync(recursive: true));

  test('entry decodes exactly: parts, holes, flags, ids, name', () async {
    final z = (await ParkZones(_dirLoader(_dir.path)).polygonFor('pota', 'PL-0910'))!;
    expect(z.match, ParkZoneMatch.tag);
    expect(z.multipart && z.hasHoles && !z.coarse && !z.lakeBand, isTrue);
    expect(z.toleranceM, 30);
    expect(z.osmIds.map((e) => '$e'), ['relation/2226518', 'way/12345678901']);
    expect(z.osmName, 'Tatrzański Park Narodowy');
    expect(z.parts.length, 2);
    expect(z.parts[0].length, 2);
    for (final (got, want) in [(z.parts[0][0], _square), (z.parts[0][1], _hole), (z.parts[1][0], _island)]) {
      expect(got.length, want.length);
      for (var i = 0; i < want.length; i++) {
        expect(got[i], closeTo(want[i] / 1e5, 1e-12));
      }
    }
    expect(z.pointCount, 12);
    expect(z.contains(49.27, 19.905), isTrue); // in the square, outside the hole
    expect(z.contains(49.27, 19.95), isFalse); // in the hole
    expect(z.contains(49.405, 19.905), isTrue); // the island part
    expect(z.contains(49.5, 19.95), isFalse);
  });

  test('none / ambiguous verdicts: lookup returns them, polygonFor does not', () async {
    final zones = ParkZones(_dirLoader(_dir.path));
    expect((await zones.lookup('pota', 'PL-0001'))!.match, ParkZoneMatch.none);
    expect(await zones.polygonFor('pota', 'PL-0001'), isNull);
    expect((await zones.lookup('pota', 'pl-1110'))!.match, ParkZoneMatch.ambiguous);
    expect(await zones.polygonFor('pota', 'PL-1110'), isNull);
  });

  test('lake entry: band flag and width', () async {
    final z = (await ParkZones(_dirLoader(_dir.path)).polygonFor('zlota', 'zll/1068'))!;
    expect(z.match, ParkZoneMatch.contains);
    expect(z.lakeBand, isTrue);
    expect(z.zoneMeters, 500);
  });

  test('chunk ranges: the last chunk whose first ref is <= the ref', () async {
    final idx = (await ParkZones(_dirLoader(_dir.path)).index())!;
    expect(idx.version, 3);
    expect(idx.chunkFileFor('pota', 'PL-0001'), 'pota-PL-1.bin');
    expect(idx.chunkFileFor('pota', 'PL-0910'), 'pota-PL-1.bin');
    expect(idx.chunkFileFor('pota', 'PL-1110'), 'pota-PL-2.bin');
    expect(idx.chunkFileFor('pota', 'PL-9999'), 'pota-PL-2.bin');
    expect(idx.chunkFileFor('pota', 'PL-0000'), 'pota-PL-1.bin'); // before the first: first chunk (no entry)
    expect(idx.chunkFileFor('pota', 'DE-0001'), isNull);
    expect(idx.chunkFileFor('sota', 'SP/BZ-001'), isNull);
    expect(idx.regions['PL']!.name, 'Poland');
    expect(idx.regions['PL']!.group, 'europe');
  });

  test('unknown refs / programs, missing and malformed chunks give null', () async {
    final zones = ParkZones(_dirLoader(_dir.path));
    expect(await zones.lookup('pota', 'PL-0002'), isNull);
    expect(await zones.lookup('pota', 'US-0001'), isNull);
    expect(await zones.lookup('wwff', 'SPFF-0001'), isNull); // garbage chunk
    expect(await zones.lookup('llota', 'LLPL-0001'), isNull);
  });

  test('index once, each chunk once (LRU), missing data is not cached', () async {
    final log = <String>[];
    final zones = ParkZones(_dirLoader(_dir.path, log));
    await Future.wait([zones.lookup('pota', 'PL-0910'), zones.lookup('pota', 'PL-0001')]);
    await zones.lookup('pota', 'PL-1110');
    await zones.lookup('pota', 'PL-0910');
    expect(log, ['index.json', 'pota-PL-1.bin', 'pota-PL-2.bin']);
    expect(zones.chunkLoads, 2);
  });

  test('no index or a newer format: no data', () async {
    expect(await ParkZones((_) async => null).lookup('pota', 'PL-0910'), isNull);
    final newer = utf8.encode(jsonEncode({'format': 2, 'scale': 100000, 'programs': {}}));
    expect(await ParkZones((n) async => n == 'index.json' ? Uint8List.fromList(newer) : null).index(), isNull);
  });

  test('group keys and file-name escaping', () {
    expect(parkGroupKey('PL-0910'), 'PL');
    expect(parkGroupKey('SPFF-0001'), 'SPFF');
    expect(parkGroupKey('ZLP/WK-0118'), 'ZLP/WK');
    expect(parkGroupKey('ZLL/1068'), 'ZLL');
    expect(parkGroupKey('X'), '_');
    expect(escapeParkFileKey('ZLP/WK'), 'ZLP_2FWK');
    expect(escapeParkFileKey('A-B'), 'A_2DB');
    expect(escapeParkFileKey('Ł'), '_C5_81');
  });

  test('encoder rejects unsorted duplicates and non-normalised refs', () {
    expect(() => encodeParkZoneChunk([
          const ParkZoneEntry(ref: 'A-1', match: ParkZoneMatch.none),
          const ParkZoneEntry(ref: 'A-1', match: ParkZoneMatch.none),
        ]), throwsArgumentError);
    expect(() => encodeParkZoneChunk([const ParkZoneEntry(ref: 'a-1', match: ParkZoneMatch.none)]), throwsArgumentError);
  });

  test('truncated chunk throws FormatException', () {
    final b = encodeParkZoneChunk([
      const ParkZoneEntry(ref: 'A-1', match: ParkZoneMatch.name, parts: [
        [_square]
      ])
    ]);
    expect(() => ParkZoneChunk.parse(Uint8List.sublistView(b, 0, b.length - 3)), throwsFormatException);
  });
}
