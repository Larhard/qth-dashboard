# Summit activation zones — build, format, licence

For vertical-zone programs (every `ZoneKind.vertical` entry of
`lib/refdata/activation_rules.dart`: today SOTA, GMA and HEMA, 25 m), the app
can draw the **estimated activation zone** of a selected summit: the area
within `zoneMeters` vertically below the summit. The shapes are precomputed on
the PC from the Copernicus GLO-30 elevation model and **built into the app**
(phone and web) under `assets/zones/`. Nothing is downloaded on the phone.

```
assets/refs/{sota,gma,hema}.tsv ─┐
activation_rules.dart (vertical) ┼─ make_zones.py (Docker: GDAL, numpy, scipy) ─► assets/zones/index.json
Copernicus GLO-30 1°×1° tiles ───┘   per DEM tile: download → extract → delete       assets/zones/<program>-<key>.bin
```

## 1. Run

Uses the offline-maps Docker image `qth-offline-maps:1` (built on first use;
see [offline-maps.md](offline-maps.md)) and its cache volume
`qth-offline-maps-cache`.

```powershell
.\tool\summit_zones\make_zones.ps1 test                                # Python tests
.\tool\summit_zones\make_zones.ps1 --bbox 14.07,49.0,24.15,54.84       # one country (Poland)
.\tool\summit_zones\make_zones.ps1 --estimate                          # world: tiles + GB, nothing downloaded
.\tool\summit_zones\make_zones.ps1 --downloads 6                       # world
```
(`make_zones.sh` takes the same arguments in bash / Git Bash.)

Long runs are best started detached, so they survive a closed terminal:
```bash
docker run -d --name qth-summit-zones -e HOME=/tmp -v "$(pwd -W):/repo" \
  -v qth-offline-maps-cache:/cache -w /repo qth-offline-maps:1 \
  sh -c "python3 /repo/tool/summit_zones/make_zones.py --downloads 6 2>&1 | tee -a /cache/zones/world.log"
docker logs -f qth-summit-zones          # progress, ETA, GB downloaded
```
(Git Bash: prefix with `MSYS_NO_PATHCONV=1`; PowerShell: `-v "${PWD}:/repo"`.)

**Resume:** run the same command again (`docker rm qth-summit-zones` first).
Every finished DEM tile has a result file `/cache/zones/results/<tile>.json`
keyed by the algorithm version, the parameters and the tile's references;
matching tiles are skipped, so only missing or changed tiles are processed.
After a refs update only the tiles whose references changed are redone.

Options: `--programs sota,gma`, `--workers N` (default CPUs − 1),
`--downloads N` (parallel DEM downloads, default 3), `--keep-dem` (do not
delete downloaded DEM tiles), `--cap-m` (3000), `--search-m` (150),
`--tol-m` (12), `--scale` (100000), `--no-pack` (process only),
`--allow-shrink`, `--limit-tiles N` (debug).

**Disk.** DEM tiles already in the offline-maps cache (`/cache/dem`) are
reused and never deleted. Others are downloaded to `/cache/zones/dem` and
deleted as soon as no queued tile needs them; peak use is about one row of
tiles (≈1–3 GB). Results are small (≈50–100 MB for the world).
`/cache/zones/report.json` lists the run's numbers and every failed reference.

## 2. Method

For each reference with a listed point in a 1°×1° DEM tile (the tile plus the
neighbours it comes within 3.5 km of are read as one grid):
1. **DEM summit:** the highest cell within 150 m of the listed point (listed
   coordinates are often tens of metres off). If that cell is at the edge of
   the 150 m circle, the zone gets the flag *summit at search edge* (the
   listed point is probably on a slope or wrong).
2. **Zone:** the 4-connected region of cells with elevation ≥ summit −
   zoneMeters that contains the summit, searched in a window growing from
   600 m up to the cap (3 km). A region still touching the window at the cap
   is cut there and flagged *capped* (plateaus, low hills in flat country).
3. **Outline:** the region's neighbourhood is resampled 3× (bilinear; other
   regions clamped below the level so they cannot join), re-selected,
   polygonised with GDAL, simplified in local metres with GEOS
   (SimplifyPreserveTopology, 12 m, rising to 3 % of the zone's size and at
   most 48 m for large zones) and quantised to 1e-5° (≈1 m). Holes smaller
   than 2000 m² (or 0.2 % of the zone) are dropped.
4. Deterministic: the same inputs give byte-identical output.

References whose tile has no DEM (open sea) or whose summit cell is void are
skipped and listed in the report.

**It is an estimate.** GLO-30 is a 30 m *surface* model (trees and buildings
included), and its summit can be a few metres off the true one. The app
labels the zone as approximate.

## 3. Asset format (format 1)

`assets/zones/` is flat (Flutter assets are not recursive):
add `- assets/zones/` to `pubspec.yaml` `flutter: assets:`.

### `index.json`
```json
{
 "format": 1, "version": 3, "generated": "2026-12-20", "scale": 100000, "algo": 2,
 "contentSha256": "…", "scope": "world", "params": {"searchM": 150, "capM": 3000, "simplifyM": 12},
 "source": "Copernicus DEM GLO-30 (AWS open data)", "attribution": "Activation zones produced using …",
 "programs": {"sota": {"zoneMeters": 25, "count": 170000,
                       "chunks": {"SP": {"f": "sota-SP.bin", "n": 578, "b": 43829}, "XE2/DN": {…}}}}
}
```
- `format` is the major version; the reader ignores data of a newer format.
- `version` increases by one exactly when `contentSha256` (over the chunk
  names and bytes) changes; an unchanged rerun rewrites nothing.
- **Chunk of a reference** (upper-cased): look up the *region key* (text
  before the last `-`, e.g. `XE2/DN`) in `chunks`, then the *association key*
  (before the first `/`; with no `/`, before the last `-`; else `_`).
  Associations with more than 1500 references are split per region.
- File names escape every character outside `A–Z0–9` as `_XX` (UTF-8 hex):
  `XE2/DN` → `sota-XE2_2FDN.bin`.

### Chunk `<program>-<key>.bin`
Little-endian LEB128 varints; signed values zigzag-encoded.
```
"QSZ1"                    magic
varint scale              units per degree (100000)
varint count
count × (sorted by ref, UTF-8 bytes):
  varint len, ref         upper-case UTF-8
  varint bodyLen          lets a reader index the chunk without decoding bodies
  varint flags            bit0 capped, bit1 summit at search edge
  zigzag demAlt           metres
  zigzag sLat, sLon       DEM summit (absolute units)
  varint rings            ring 0 outer (counter-clockwise), then holes (clockwise)
  per ring: varint n, n × (zigzag dLat, zigzag dLon)
                          each point relative to the previous one; the first
                          point of the first ring relative to the summit.
                          Rings are open; each starts at its smallest (lat, lon).
```

Writer: `tool/summit_zones/codec.py`. Reader: `lib/refdata/summit_zones.dart`
(`SummitZones(loader).polygonFor('sota', 'SP/BZ-001')`; pure Dart, web-safe;
the loader returns a file's bytes, e.g. via `rootBundle.load('assets/zones/$name')`).
The cross-language fixture `tool/summit_zones/testdata/` (from
`write_fixture.py`) is decoded by `test/summit_zones_test.dart`, which also
checks the bundled index against the rule table.

**Before publishing** the tool validates: every chunk decodes to exactly what
was encoded; every vertical program in scope has zones; the total did not
shrink by more than 10 % against the previous `index.json` (`--allow-shrink`
to accept); the version is bumped iff the content changed. Chunk files are
written before `index.json`, and chunks no longer listed are removed.

## 4. Licence

Copernicus DEM GLO-30, ESA licence for the general public (free use,
including commercial, with the notice). The zones are derived from it, so
the "produced using" form applies; it is in `index.json` `attribution` and
must be shown wherever the zones are (the app's licences page):

> Activation zones produced using Copernicus WorldDEM-30 © DLR e.V. 2010-2014
> and © Airbus Defence and Space GmbH 2014-2018 provided under COPERNICUS by
> the European Union and ESA; all rights reserved

Reference coordinates come from the program lists in `assets/refs/` (see
their own notices).
