import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:qth_dashboard/models/map_catalog.dart';

final _h1 = 'a' * 64;
final _h2 = 'b' * 64;
final _h3 = 'C' * 64; // upper case must be accepted and normalised

Map<String, Object?> _region({String id = 'pl-mountains', List<Map<String, Object?>>? parts, int? bytes}) => {
      'id': id,
      'name': 'Polish mountains',
      'description': 'Topographic, zoom 6–15',
      'bounds': [14.8, 49.0, 23.0, 51.0],
      'minZoom': 6,
      'maxZoom': 15,
      'format': 'jpg',
      'attribution': '© OpenStreetMap contributors',
      'license': 'ODbL',
      'updated': '2026-12-20',
      'bytes': bytes ?? 3000,
      'sha256': _h1,
      'parts': parts ??
          [
            {'url': 'https://x/pl-mountains.mbtiles.part1', 'bytes': 2000, 'sha256': _h2},
            {'url': 'https://x/pl-mountains.mbtiles.part2', 'bytes': 1000, 'sha256': _h3},
          ],
      'futureField': {'ignored': true},
    };

String _catalog(List<Map<String, Object?>> regions, {Object format = 1}) =>
    jsonEncode({'format': format, 'generated': '2026-12-20', 'regions': regions, 'extra': 1});

void main() {
  group('MapCatalog parsing', () {
    test('parses the contract example, ignores unknown fields', () {
      final c = MapCatalog.parse(_catalog([_region()]));
      expect(c.format, 1);
      expect(c.generated, '2026-12-20');
      final r = c.region('pl-mountains')!;
      expect(r.name, 'Polish mountains');
      expect(r.bounds, const MapBounds(14.8, 49.0, 23.0, 51.0));
      expect(r.minZoom, 6);
      expect(r.maxZoom, 15);
      expect(r.format, 'jpg');
      expect(r.isSplit, isTrue);
      expect(r.parts, hasLength(2));
      expect(r.parts[1].sha256, 'c' * 64);
      expect(r.downloadBytes, 3000);
      expect(r.partsConsistent, isTrue);
      expect(r.fileName, 'pl-mountains.mbtiles');
      expect(c.totalBytes, 3000);
      expect(c.region('nope'), isNull);
    });

    test('single-part region is not split', () {
      final r = MapCatalogRegion.fromJson(_region(bytes: 10, parts: [
        {'url': 'https://x/a.mbtiles', 'bytes': 10, 'sha256': _h2},
      ]));
      expect(r.isSplit, isFalse);
      expect(r.partsConsistent, isTrue);
    });

    test('inconsistent part sizes are detectable', () {
      final r = MapCatalogRegion.fromJson(_region(bytes: 5));
      expect(r.partsConsistent, isFalse);
    });

    test('newer major format → MapCatalogFormatException', () {
      expect(() => MapCatalog.parse(_catalog([_region()], format: 2)),
          throwsA(isA<MapCatalogFormatException>().having((e) => e.found, 'found', 2)));
    });

    test('minor format revision (1.1) is still readable', () {
      expect(MapCatalog.parse(_catalog([_region()], format: 1.1)).regions, hasLength(1));
    });

    test('malformed input → MapCatalogParseException', () {
      final bad = <String>[
        'not json',
        '[]',
        jsonEncode({'regions': []}),
        _catalog([{..._region(), 'sha256': 'xyz'}]),
        _catalog([{..._region(), 'parts': []}]),
        _catalog([{..._region(), 'bounds': [1, 2, 3]}]),
        _catalog([{..._region(), 'bounds': [23, 49, 14, 51]}]),
        _catalog([{..._region(), 'minZoom': 16}]),
        _catalog([{..._region(), 'format': 'pbf'}]),
        _catalog([{..._region(), 'bytes': -1}]),
        _catalog([{..._region(), 'name': ''}]),
        _catalog([_region(), _region()]),
      ];
      for (final s in bad) {
        expect(() => MapCatalog.parse(s), throwsA(isA<MapCatalogParseException>()), reason: s);
      }
    });

    test('empty catalogue is valid', () {
      final c = MapCatalog.parse(jsonEncode({'format': 1}));
      expect(c.regions, isEmpty);
      expect(c.totalBytes, 0);
    });
  });

  group('MapCatalog serialization', () {
    test('round-trips', () {
      final c = MapCatalog.parse(_catalog([_region(), _region(id: 'pl-country')]));
      final again = MapCatalog.parse(c.encode());
      expect(again.toJson(), c.toJson());
      expect(c.encode().endsWith('\n'), isTrue);
    });

    test('withRegion replaces in place or appends', () {
      final c = MapCatalog.parse(_catalog([_region(), _region(id: 'pl-baltic')]));
      final replaced = c.withRegion(
          MapCatalogRegion.fromJson({..._region(), 'name': 'New name'}), generated: '2027-01-01');
      expect(replaced.regions.map((r) => r.id), ['pl-mountains', 'pl-baltic']);
      expect(replaced.region('pl-mountains')!.name, 'New name');
      expect(replaced.generated, '2027-01-01');
      final added = c.withRegion(MapCatalogRegion.fromJson(_region(id: 'pl-country')));
      expect(added.regions.map((r) => r.id), ['pl-mountains', 'pl-baltic', 'pl-country']);
      expect(added.generated, '2026-12-20');
    });
  });

  group('MapBounds', () {
    test('parses list and CSV, unions, contains, intersects', () {
      expect(MapBounds.parse('19.9, 49.2,20.1,49.3'), const MapBounds(19.9, 49.2, 20.1, 49.3));
      final u = MapBounds.union(const [MapBounds(15, 50, 17, 51), MapBounds(19, 49, 21, 49.5)]);
      expect(u, const MapBounds(15, 49, 21, 51));
      expect(u.toCsv(), '15.0,49.0,21.0,51.0');
      expect(u.contains(49.5, 18), isTrue);
      expect(u.contains(52, 18), isFalse);
      expect(u.intersects(const MapBounds(20, 50, 30, 60)), isTrue);
      expect(u.intersects(const MapBounds(22, 50, 30, 60)), isFalse);
      expect(() => MapBounds.union(const []), throwsArgumentError);
    });
  });

  test('formatMapBytes', () {
    expect(formatMapBytes(999), '999 B');
    expect(formatMapBytes(1500), '1.5 kB');
    expect(formatMapBytes(812345678), '812 MB');
    expect(formatMapBytes(1900000000), '1.9 GB');
  });

  test('regions.json and map_catalog.dart stay consistent', () {
    // The first-release region definitions must satisfy the catalogue's rules.
    final f = File('scripts/offline_maps/regions.json');
    final j = jsonDecode(f.readAsStringSync()) as Map<String, dynamic>;
    final defaults = j['defaults'] as Map<String, dynamic>;
    final regions = (j['regions'] as List).cast<Map<String, dynamic>>();
    expect(regions.map((r) => r['id']), containsAll(['pl-mountains', 'pl-country', 'pl-baltic']));
    for (final r in regions) {
      final boxes = (r['bboxes'] as List).map(MapBounds.parse).toList();
      expect(boxes, isNotEmpty);
      // Build a catalogue entry the way tool/build_map_catalog.dart does.
      final entry = MapCatalogRegion.fromJson({
        ...defaults,
        ...r,
        'bounds': MapBounds.union(boxes).toJson(),
        'bytes': 1,
        'sha256': _h1,
        'parts': [
          {'url': 'https://x/${r['id']}.mbtiles', 'bytes': 1, 'sha256': _h1}
        ],
      });
      expect(entry.attribution, contains('OpenStreetMap'));
      expect(entry.maxZoom, lessThanOrEqualTo(15));
    }
  });
}
