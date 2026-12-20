#!/usr/bin/env python3
"""Writes testdata/ (a tiny chunk + index + expected values) for the Dart
reader's cross-language test (test/summit_zones_test.dart). Re-run after a
format change: python3 tool/summit_zones/write_fixture.py"""

import json
import os
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import codec  # noqa: E402

ZONES = {
    'SP/BZ-001': {'flags': 0, 'demAlt': 1721, 'sLat': 4957325, 'sLon': 1952962,
                  'rings': [[(4957290, 1952910), (4957300, 1953050), (4957360, 1953000), (4957340, 1952900)]]},
    'SP/BZ-002': {'flags': codec.FLAG_CAPPED | codec.FLAG_SEARCH_EDGE, 'demAlt': 1200,
                  'sLat': 4960000, 'sLon': 1960000,
                  'rings': [[(4958000, 1958000), (4958000, 1962000), (4962000, 1962000), (4962000, 1958000)],
                            [(4959500, 1959500), (4960500, 1959500), (4960500, 1960500), (4959500, 1960500)]]},
    # southern + western hemisphere, negative elevation, long deltas
    'SP/BZ-003': {'flags': 0, 'demAlt': -12, 'sLat': -3391234, 'sLon': -17012345,
                  'rings': [[(-3400000, -17020000), (-3380000, -17020000), (-3391234, -17000000)]]},
    # near the antimeridian
    'SP/BZ-010': {'flags': 0, 'demAlt': 300, 'sLat': -1650000, 'sLon': 17999990,
                  'rings': [[(-1650100, 17999900), (-1650100, 17999999), (-1649900, 17999999)]]},
}


def main():
    out = os.path.join(HERE, 'testdata')
    os.makedirs(out, exist_ok=True)
    data = codec.encode_chunk(100000, ZONES)
    name = codec.chunk_file('sota', 'SP')
    with open(os.path.join(out, name), 'wb') as f:
        f.write(data)
    index = {'format': 1, 'version': 1, 'generated': '2026-12-20', 'scale': 100000,
             'contentSha256': codec.content_hash({name: data}),
             'programs': {'sota': {'zoneMeters': 25, 'count': len(ZONES),
                                   'chunks': {'SP': {'f': name, 'n': len(ZONES), 'b': len(data)}}}}}
    with open(os.path.join(out, 'index.json'), 'w', encoding='utf-8', newline='\n') as f:
        json.dump(index, f, indent=1, sort_keys=True)
        f.write('\n')
    expected = {ref: {'flags': z['flags'], 'demAlt': z['demAlt'], 'summit': [z['sLat'], z['sLon']],
                      'rings': [[list(p) for p in r] for r in z['rings']]} for ref, z in ZONES.items()}
    with open(os.path.join(out, 'expected.json'), 'w', encoding='utf-8', newline='\n') as f:
        json.dump(expected, f, indent=1, sort_keys=True)
        f.write('\n')
    print(f'wrote {name} ({len(data)} bytes), index.json, expected.json')


if __name__ == '__main__':
    main()
