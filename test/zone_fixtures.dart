/// Small fixtures for the activation-zone tests: summit-zone files in the
/// `assets/zones/` format (docs/summit-zones.md) and an Overpass JSON answer.
library;

import 'dart:convert';
import 'dart:typed_data';

void _varint(List<int> out, int v) {
  while (v >= 0x80) {
    out.add((v & 0x7F) | 0x80);
    v >>= 7;
  }
  out.add(v);
}

void _zigzag(List<int> out, int v) => _varint(out, v >= 0 ? v * 2 : -v * 2 - 1);

const _scale = 100000;

List<int> _body(int flags, int alt, double sLat, double sLon, List<List<(double, double)>> rings) {
  final b = <int>[];
  _varint(b, flags);
  _zigzag(b, alt);
  var lat = (sLat * _scale).round(), lon = (sLon * _scale).round();
  _zigzag(b, lat);
  _zigzag(b, lon);
  _varint(b, rings.length);
  for (final r in rings) {
    _varint(b, r.length);
    for (final (pLat, pLon) in r) {
      final qLat = (pLat * _scale).round(), qLon = (pLon * _scale).round();
      _zigzag(b, qLat - lat);
      _zigzag(b, qLon - lon);
      lat = qLat;
      lon = qLon;
    }
  }
  return b;
}

/// `index.json` + `sota-SP.bin` with SP/TA-001 (capped, one hole) and
/// SP/TA-002 (summit at the search edge).
Map<String, Uint8List> summitFixtureFiles() {
  final entries = <(String, List<int>)>[
    (
      'SP/TA-001',
      _body(1, 1000, 49.2, 19.9, [
        [(49.199, 19.899), (49.199, 19.901), (49.201, 19.901), (49.201, 19.899)],
        [(49.1995, 19.8995), (49.1995, 19.9), (49.2, 19.8995)],
      ]),
    ),
    (
      'SP/TA-002',
      _body(2, 900, 49.3, 19.8, [
        [(49.299, 19.799), (49.299, 19.801), (49.301, 19.8)],
      ]),
    ),
  ];
  final chunk = <int>[0x51, 0x53, 0x5A, 0x31];
  _varint(chunk, _scale);
  _varint(chunk, entries.length);
  for (final (ref, body) in entries) {
    final r = utf8.encode(ref);
    _varint(chunk, r.length);
    chunk.addAll(r);
    _varint(chunk, body.length);
    chunk.addAll(body);
  }
  final index = jsonEncode({
    'format': 1,
    'version': 1,
    'scale': _scale,
    'attribution': 'test',
    'programs': {
      'sota': {
        'zoneMeters': 25,
        'count': 2,
        'chunks': {
          'SP': {'f': 'sota-SP.bin', 'n': 2, 'b': chunk.length}
        },
      },
    },
  });
  return {'index.json': Uint8List.fromList(utf8.encode(index)), 'sota-SP.bin': Uint8List.fromList(chunk)};
}

List<Map<String, double>> _g(List<(double, double)> pts) => [
      for (final (lat, lon) in pts) {'lat': lat, 'lon': lon},
    ];

/// An Overpass `out geom` answer: relation 100 (outer ring from three open
/// ways, one reversed; one inner way; tagged PL-0001;PL-0002, name:en "Big
/// Forest National Park"), way 200 ("Small Meadow", tagged pl-0001), an
/// unclosed way 3 and a node.
String parkFixtureJson() => jsonEncode({
      'version': 0.6,
      'elements': [
        {
          'type': 'relation',
          'id': 100,
          'tags': {
            'type': 'boundary',
            'boundary': 'protected_area',
            'name': 'Puszcza Wielka',
            'name:en': 'Big Forest National Park',
            'communication:amateur_radio:pota': 'PL-0001; PL-0002',
          },
          'members': [
            {'type': 'way', 'ref': 1, 'role': 'outer', 'geometry': _g([(50, 20), (50, 21)])},
            {'type': 'way', 'ref': 2, 'role': 'outer', 'geometry': _g([(51, 21), (50, 21)])},
            {'type': 'way', 'ref': 5, 'role': 'outer', 'geometry': _g([(51, 21), (51, 20), (50, 20)])},
            {
              'type': 'way',
              'ref': 6,
              'role': 'inner',
              'geometry': _g([(50.4, 20.4), (50.4, 20.6), (50.6, 20.6), (50.6, 20.4), (50.4, 20.4)]),
            },
            {'type': 'node', 'ref': 7, 'role': 'admin_centre', 'lat': 50.5, 'lon': 20.5},
          ],
        },
        {
          'type': 'way',
          'id': 200,
          'tags': {'leisure': 'nature_reserve', 'name': 'Small Meadow', 'communication:amateur_radio:pota': 'pl-0001'},
          'geometry': _g([(50.2, 21.0), (50.2, 21.01), (50.21, 21.01), (50.21, 21.0), (50.2, 21.0)]),
        },
        {
          'type': 'way',
          'id': 3,
          'tags': {'name': 'Small Meadow'},
          'geometry': _g([(50.3, 21.0), (50.3, 21.01)]),
        },
        {'type': 'node', 'id': 4, 'lat': 50.0, 'lon': 20.0, 'tags': {'name': 'Big Forest National Park'}},
        // The relation again (Overpass lists an element once per input set it is in).
        {'type': 'relation', 'id': 100, 'tags': {}, 'members': []},
      ],
    });
