"""Zone extraction on synthetic DEMs + codec round trip + inputs.

Run in the image: python3 -m pytest -q -p no:cacheprovider tool/summit_zones
"""

import math
import os
import sys

import numpy as np
import pytest

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import codec  # noqa: E402
import make_zones  # noqa: E402
import zones  # noqa: E402

LAT0, LON0 = 50.0, 20.0
DX, DY = 1.5 / 3600, -1.0 / 3600  # GLO-30 spacing at 50–60° N
N = 400  # ~12 km × 8.6 km


def make_grid(fn):
    """fn(east_m, north_m) → elevation, evaluated at cell centres around (LAT0, LON0)."""
    x0 = LON0 - N / 2 * DX
    y0 = LAT0 - N / 2 * DY
    c = np.arange(N) + 0.5
    lon = x0 + c * DX
    lat = y0 + c * DY
    e = (lon - LON0) * zones.M_PER_DEG_LON_EQ * math.cos(math.radians(LAT0))
    n = (lat - LAT0) * zones.M_PER_DEG_LAT
    ee, nn = np.meshgrid(e, n)
    return zones.Grid(fn(ee, nn).astype(np.float32), x0, DX, y0, DY)


def to_m(lat_u, lon_u, scale=100000):
    return ((lon_u / scale - LON0) * zones.M_PER_DEG_LON_EQ * math.cos(math.radians(LAT0)),
            (lat_u / scale - LAT0) * zones.M_PER_DEG_LAT)


def area_m2(ring):
    pts = [to_m(*p) for p in ring]
    return zones._ring_area(pts)


def contains(ring, east, north):
    pts = [to_m(*p) for p in ring]
    inside = False
    for i in range(len(pts)):
        x1, y1 = pts[i]
        x2, y2 = pts[i - 1]
        if (y1 > north) != (y2 > north) and east < (x2 - x1) * (north - y1) / (y2 - y1) + x1:
            inside = not inside
    return inside


def cone(peak=1000.0, slope=0.1, at=(0.0, 0.0)):
    return lambda e, n: peak - slope * np.hypot(e - at[0], n - at[1])


def test_cone_radius_and_summit():
    z = zones.extract(make_grid(cone()), LAT0, LON0, 25)
    assert 'error' not in z
    assert z['flags'] == 0
    assert abs(z['demAlt'] - 1000) <= 3
    assert len(z['rings']) == 1
    a = area_m2(z['rings'][0])
    assert a > 0  # outer ring counter-clockwise
    r = (1000 - z['demAlt'] + 25) / 0.1  # the DEM cell top is a little below the true peak
    assert math.pi * r ** 2 * 0.9 < a < math.pi * r ** 2 * 1.1
    assert contains(z['rings'][0], 0, 0)
    assert contains(z['rings'][0], 200, 0) and not contains(z['rings'][0], 300, 0)


def test_summit_found_from_offset_listed_point():
    g = make_grid(cone(at=(70.0, -50.0)))
    z = zones.extract(g, LAT0, LON0, 25)  # listed ~86 m away from the top
    e, n = to_m(z['sLat'], z['sLon'])
    assert abs(e - 70) < 40 and abs(n + 50) < 40
    assert z['flags'] & codec.FLAG_SEARCH_EDGE == 0


def test_search_edge_flag_when_listed_point_on_a_slope():
    g = make_grid(cone(at=(600.0, 0.0)))  # true top 600 m away: max at the search circle
    z = zones.extract(g, LAT0, LON0, 25)
    assert z['flags'] & codec.FLAG_SEARCH_EDGE


def test_ridge_is_elongated():
    g = make_grid(lambda e, n: 1000.0 - 0.01 * np.abs(e) - 0.2 * np.abs(n))
    z = zones.extract(g, LAT0, LON0, 25)
    pts = [to_m(*p) for p in z['rings'][0]]
    xs, ys = [p[0] for p in pts], [p[1] for p in pts]
    assert z['flags'] & codec.FLAG_CAPPED == 0
    assert (max(xs) - min(xs)) > 10 * (max(ys) - min(ys))
    assert 4600 < max(xs) - min(xs) < 5400  # ±2500 m at 1 % slope


def test_plateau_is_capped():
    g = make_grid(lambda e, n: np.full_like(e, 800.0) + 0.0001 * -np.hypot(e, n))
    z = zones.extract(g, LAT0, LON0, 25, cap_m=1500)
    assert z['flags'] & codec.FLAG_CAPPED
    pts = [to_m(*p) for p in z['rings'][0]]
    assert max(abs(p[0]) for p in pts) < 1700 and max(abs(p[1]) for p in pts) < 1700


def test_two_peaks_only_connected_one_counts():
    # Peak B is as high as A but separated by a deep saddle: not in A's zone.
    g = make_grid(lambda e, n: np.maximum(cone()(e, n), cone(at=(1500.0, 0.0))(e, n)))
    z = zones.extract(g, LAT0, LON0, 25)
    ring = z['rings'][0]
    assert contains(ring, 0, 0)
    assert not contains(ring, 1500, 0)
    assert len(z['rings']) == 1


def test_two_peaks_joined_by_high_saddle_are_one_zone():
    # Saddle only 10 m below: the neighbour peak is within the 25 m zone.
    def f(e, n):
        return 1000.0 - 10.0 * (1 - np.cos(np.clip(e, -800, 800) / 400 * math.pi)) / 2 - 0.2 * np.abs(n) \
            - 0.1 * np.maximum(np.abs(e) - 800, 0)
    z = zones.extract(make_grid(f), LAT0, LON0, 25)
    assert contains(z['rings'][0], 790, 0) and contains(z['rings'][0], -790, 0)


def test_crater_gives_hole():
    # Rim at r = 200 m (1000 m), crater floor 940 m: the inner ~117 m is > 25 m below.
    def f(e, n):
        r = np.hypot(e, n)
        return np.where(r < 200, 1000.0 - 0.3 * (200 - r), 1000.0 - 0.1 * (r - 200))
    z =zones.extract(make_grid(f), LAT0, LON0 + 180 / (zones.M_PER_DEG_LON_EQ * math.cos(math.radians(LAT0))), 25)
    assert len(z['rings']) == 2
    assert area_m2(z['rings'][0]) > 0 and area_m2(z['rings'][1]) < 0  # hole clockwise
    assert contains(z['rings'][1], 0, 0)


def test_nodata_reports_error():
    g = make_grid(cone())
    g.elev[:] = np.nan
    assert zones.extract(g, LAT0, LON0, 25) == {'error': 'nodata'}


def test_deterministic():
    g = make_grid(cone(slope=0.05))
    assert zones.extract(g, LAT0, LON0, 25) == zones.extract(g, LAT0, LON0, 25)


def test_rings_start_at_min_point():
    z = zones.extract(make_grid(cone()), LAT0, LON0, 25)
    for r in z['rings']:
        assert tuple(r[0]) == min(tuple(p) for p in r)


# ── codec ────────────────────────────────────────────────────────────────────

def test_varint_zigzag():
    for v in [0, 1, -1, 63, -64, 64, 300, -300, 2 ** 31, -(2 ** 31), 18000000, -18000000]:
        b = bytearray()
        codec.put_varint(b, codec.zz(v))
        u, pos = codec.get_varint(b, 0)
        assert pos == len(b) and codec.unzz(u) == v


def test_chunk_round_trip_sorted():
    z1 = {'flags': 1, 'demAlt': 2499, 'sLat': 4923194, 'sLon': 1998180,
          'rings': [[(4923100, 1998100), (4923100, 1998300), (4923300, 1998200)]]}
    z2 = {'flags': 0, 'demAlt': -5, 'sLat': -3312345, 'sLon': -17012345,
          'rings': [[(-3312400, -17012400), (-3312400, -17012200), (-3312200, -17012200), (-3312200, -17012400)],
                    [(-3312350, -17012350), (-3312250, -17012350), (-3312300, -17012250)]]}
    data = codec.encode_chunk(100000, {'SP/BZ-002': z2, 'SP/BZ-001': z1})
    scale, dec = codec.decode_chunk(data)
    assert scale == 100000
    assert list(dec) == ['SP/BZ-001', 'SP/BZ-002']
    assert dec['SP/BZ-001'] == z1 and dec['SP/BZ-002'] == z2


def test_chunk_keys():
    assert codec.assoc_key('SP/BZ-001') == 'SP'
    assert codec.region_key('SP/BZ-001') == 'SP/BZ'
    assert codec.assoc_key('CEM-001') == 'CEM'
    assert codec.region_key('CU/CU-FA-00') == 'CU/CU-FA'
    assert codec.assoc_key('ODD') == '_'
    assert codec.escape_key('XE2/DN') == 'XE2_2FDN'
    assert codec.chunk_file('sota', 'SP') == 'sota-SP.bin'
    small = codec.assign_chunks(['SP/BZ-001', 'SP/BZ-002'])
    assert set(small.values()) == {'SP'}
    big = codec.assign_chunks([f'XE2/D{i % 3}-{i:03d}' for i in range(codec.CHUNK_MAX + 1)])
    assert set(big.values()) == {'XE2/D0', 'XE2/D1', 'XE2/D2'}


# ── inputs ───────────────────────────────────────────────────────────────────

def test_vertical_programs_from_rule_table(tmp_path):
    p = tmp_path / 'r.dart'
    p.write_text('''
  PoiCategory.sota: ActivationRule(
    zone: ZoneKind.vertical,
    zoneMeters: 25,
    note: 'x',
  ),
  PoiCategory.pota: ActivationRule(
    zone: ZoneKind.insideArea,
    note: 'y',
  ),
  PoiCategory.hema: ActivationRule(
    zone: ZoneKind.vertical,
    zoneMeters: 30,
    note: 'z',
  ),
''')
    assert make_zones.vertical_programs(str(p)) == {'sota': 25, 'hema': 30}


def test_real_rule_table_has_sota():
    progs = make_zones.vertical_programs()
    assert progs.get('sota') == 25 and 'pota' not in progs


def test_load_refs_normalises_and_dedupes(tmp_path):
    (tmp_path / 'x.tsv').write_text('#qthrefs\t1\tx\n'
                                    'sp/bz-001\tA\t49.5\t19.5\t1725\t1\t0\t\n'
                                    'SP/BZ-001\tdup\t49.5\t19.5\t1725\t1\t0\t\n'
                                    'SP/BZ-002\tB\tbad\t19.5\t0\t1\t0\t\n'
                                    'SP/BZ-003\tC\t49.1\t19.1\t\t1\t0\t\n', encoding='utf-8')
    assert make_zones.load_refs('x', str(tmp_path)) == [('SP/BZ-001', 49.5, 19.5, 1725),
                                                         ('SP/BZ-003', 49.1, 19.1, 0)]


def test_neighbours_needed():
    a = make_zones.parse_args([])
    near_corner = [('sota', 'A', 49.01, 19.99, 25)]
    assert make_zones.neighbours_needed((49, 19), near_corner, a) == {(48, 19), (48, 20), (49, 20)}
    middle = [('sota', 'B', 49.5, 19.5, 25)]
    assert make_zones.neighbours_needed((49, 19), middle, a) == set()
    edge = [('sota', 'C', 0.5, 179.99, 25)]
    assert make_zones.neighbours_needed((0, 179), edge, a) == set()  # no wrap across ±180


def test_validate_rejects_shrink_and_missing_program():
    z = {'flags': 0, 'demAlt': 10, 'sLat': 1, 'sLon': 2, 'rings': [[(0, 0), (0, 5), (5, 5)]]}
    results = {'sota': {'SP/BZ-001': z}}
    files, idx = make_zones.build_files(results, {'sota': 25, 'gma': 25}, 100000)
    assert make_zones.validate(files, idx, results, 100000, None, False, ['sota']) == []
    errs = make_zones.validate(files, idx, results, 100000, None, False, ['sota', 'gma'])
    assert any('gma' in e for e in errs)
    prev = {'programs': {'sota': {'count': 100}}}
    assert any('shrank' in e for e in make_zones.validate(files, idx, results, 100000, prev, False, ['sota']))
    assert make_zones.validate(files, idx, results, 100000, prev, True, ['sota']) == []


def test_dart_fixture_is_current(tmp_path, monkeypatch):
    """testdata/ must be what write_fixture.py writes now (re-run it after a format change)."""
    import write_fixture
    monkeypatch.setattr(write_fixture, 'HERE', str(tmp_path))
    write_fixture.main()
    here = os.path.join(os.path.dirname(os.path.abspath(__file__)), 'testdata')
    for name in ('sota-SP.bin', 'index.json', 'expected.json'):
        with open(os.path.join(here, name), 'rb') as a, open(tmp_path / 'testdata' / name, 'rb') as b:
            assert a.read() == b.read(), name
