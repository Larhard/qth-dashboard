"""Summit activation-zone asset format (writer + reader). Pure Python.

Mirrored by lib/refdata/summit_zones.dart; the cross-language fixture in
testdata/ (written by write_fixture.py) is decoded by test/summit_zones_test.dart.
Format description: docs/summit-zones.md.

Chunk file (`<program>-<escaped key>.bin`), all integers LEB128 varints,
signed ones zigzag-encoded:

    magic  b'QSZ1'
    varint scale            quantisation units per degree (e.g. 100000)
    varint count
    count × entry, sorted by ref (UTF-8 bytes):
        varint refLen, ref bytes (upper-case UTF-8)
        varint bodyLen          (lets a reader skip the body)
        body:
          varint flags          bit0 capped, bit1 summit at search edge
          zigzag demAlt         DEM summit elevation, metres
          zigzag sLat, sLon     DEM summit point (absolute units)
          varint ringCount      ring 0 = outer (CCW), others holes (CW)
          per ring: varint n, then n × (zigzag dLat, zigzag dLon) — each point
          relative to the previous one; the very first point is relative to the
          summit point. Rings are open (closing point not repeated).
"""

import hashlib

MAGIC = b'QSZ1'
FLAG_CAPPED = 1
FLAG_SEARCH_EDGE = 2

# An association with more references than this is split into one chunk per
# region (the part before the last '-'), so one lookup never loads a huge chunk.
CHUNK_MAX = 1500


def zz(n):
    return (n << 1) if n >= 0 else ((-n << 1) - 1)


def unzz(u):
    return (u >> 1) if (u & 1) == 0 else -((u + 1) >> 1)


def put_varint(out, u):
    if u < 0:
        raise ValueError(f'negative varint {u}')
    while True:
        b = u & 0x7F
        u >>= 7
        if u:
            out.append(b | 0x80)
        else:
            out.append(b)
            return


def get_varint(buf, pos):
    shift = 0
    val = 0
    while True:
        b = buf[pos]
        pos += 1
        val |= (b & 0x7F) << shift
        if b < 0x80:
            return val, pos
        shift += 7


# ── reference → chunk key ────────────────────────────────────────────────────

def norm_ref(ref):
    return ref.strip().upper()


def assoc_key(ref):
    if '/' in ref:
        return ref[:ref.index('/')]
    if '-' in ref:
        return ref[:ref.rindex('-')]
    return '_'


def region_key(ref):
    if '-' in ref:
        return ref[:ref.rindex('-')]
    return assoc_key(ref)


def escape_key(key):
    out = []
    for ch in key:
        if ('A' <= ch <= 'Z') or ('0' <= ch <= '9'):
            out.append(ch)
        else:
            out.extend(f'_{b:02X}' for b in ch.encode('utf-8'))
    return ''.join(out)


def chunk_file(program, key):
    return f'{program}-{escape_key(key)}.bin'


def assign_chunks(refs):
    """refs: iterable of normalised refs → {ref: key}. Deterministic."""
    by_assoc = {}
    for r in refs:
        by_assoc.setdefault(assoc_key(r), []).append(r)
    out = {}
    for a, rs in by_assoc.items():
        split = len(rs) > CHUNK_MAX
        for r in rs:
            out[r] = region_key(r) if split else a
    # A region key must never shadow another association's key (the reader
    # tries the region key first). Fall back to the association if it would.
    assocs = set(by_assoc)
    for r, k in out.items():
        a = assoc_key(r)
        if k != a and k in assocs:
            raise ValueError(f'region key {k} of {r} collides with an association key')
    return out


# ── encode / decode ──────────────────────────────────────────────────────────

def encode_body(z):
    """z: dict with flags, demAlt, sLat, sLon (ints, units), rings [[(lat, lon), ...]]."""
    b = bytearray()
    put_varint(b, z['flags'])
    put_varint(b, zz(z['demAlt']))
    put_varint(b, zz(z['sLat']))
    put_varint(b, zz(z['sLon']))
    put_varint(b, len(z['rings']))
    plat, plon = z['sLat'], z['sLon']
    for ring in z['rings']:
        put_varint(b, len(ring))
        for lat, lon in ring:
            put_varint(b, zz(lat - plat))
            put_varint(b, zz(lon - plon))
            plat, plon = lat, lon
    return bytes(b)


def encode_chunk(scale, entries):
    """entries: {ref: zone dict}. Returns bytes (sorted by ref bytes)."""
    out = bytearray(MAGIC)
    put_varint(out, scale)
    put_varint(out, len(entries))
    for ref in sorted(entries, key=lambda r: r.encode('utf-8')):
        rb = ref.encode('utf-8')
        body = encode_body(entries[ref])
        put_varint(out, len(rb))
        out += rb
        put_varint(out, len(body))
        out += body
    return bytes(out)


def decode_chunk(buf):
    if bytes(buf[:4]) != MAGIC:
        raise ValueError('bad magic')
    pos = 4
    scale, pos = get_varint(buf, pos)
    n, pos = get_varint(buf, pos)
    out = {}
    for _ in range(n):
        ln, pos = get_varint(buf, pos)
        ref = bytes(buf[pos:pos + ln]).decode('utf-8')
        pos += ln
        bl, pos = get_varint(buf, pos)
        end = pos + bl
        z = {}
        z['flags'], pos = get_varint(buf, pos)
        v, pos = get_varint(buf, pos)
        z['demAlt'] = unzz(v)
        v, pos = get_varint(buf, pos)
        z['sLat'] = unzz(v)
        v, pos = get_varint(buf, pos)
        z['sLon'] = unzz(v)
        rc, pos = get_varint(buf, pos)
        plat, plon = z['sLat'], z['sLon']
        rings = []
        for _ in range(rc):
            k, pos = get_varint(buf, pos)
            ring = []
            for _ in range(k):
                v, pos = get_varint(buf, pos)
                plat += unzz(v)
                v, pos = get_varint(buf, pos)
                plon += unzz(v)
                ring.append((plat, plon))
            rings.append(ring)
        z['rings'] = rings
        if pos != end:
            raise ValueError(f'body length mismatch for {ref}')
        out[ref] = z
    if pos != len(buf):
        raise ValueError('trailing bytes')
    return scale, out


def content_hash(files):
    """files: {name: bytes} → sha256 hex over sorted (name, bytes)."""
    h = hashlib.sha256()
    for name in sorted(files):
        h.update(name.encode('utf-8'))
        h.update(len(files[name]).to_bytes(8, 'little'))
        h.update(files[name])
    return h.hexdigest()
