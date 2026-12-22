# Park and lake activation zones — build, format, hosting, licence

For park programs (every `ZoneKind.insideArea` entry of
`lib/refdata/activation_rules.dart`: POTA, WWFF, ZLOTA parks) the activation
zone is the **park boundary**; for lake programs whose zone is "within N m of
the water's edge" (`ZoneKind.radius` with `zoneFromPoint: false`: LLOTA 200 m,
ZLOTA lakes 500 m) it is the **water body plus that band**. Both come from
OpenStreetMap and are precomputed on the PC, because the live Overpass lookup
(`lib/map/park_boundary.dart`) is too unreliable to depend on (502/504,
35–60 s queries). The output is too big for the APK: the app fetches it per
chunk from the VPS and as downloadable region packs for offline use (S18b);
live Overpass stays only as a last resort.

```
assets/refs/{pota,wwff,llota,zlota}.tsv ─┐
activation_rules.dart (insideArea, lakes)┼─ build_park_zones.dart (Docker: Dart, osmium, GDAL/GEOS)
planet-latest.osm.pbf (or an extract) ───┘    1 download  2 osmium filter+export  3 scan, match, buffer, simplify
                                                  ─► dist/park-zones/index.json + <program>-<group>.bin
```

## 1. Run

The tool runs in the Docker image `qth-park-zones:1` = the offline-maps image
`qth-offline-maps:1` (osmium, python3 + GDAL/OGR; see
[offline-maps.md](offline-maps.md)) plus a Dart SDK
(`tool/park_zones/Dockerfile`); both are built on first use.

```powershell
# Proof run on one country (Geofabrik extract, copied into the cache volume first, see below)
.\tool\park_zones\make_park_zones.ps1 --pbf /cache/poland-latest.osm.pbf --countries PL --out dist/park-zones-pl --log .park_zones_cache/pl.log
# World, in the background (survives a closed terminal)
.\tool\park_zones\make_park_zones.ps1 -Detach --connections 8 --index-type sparse_file_array,/cache/node-locations.idx --log .park_zones_cache/world.log
Get-Content .park_zones_cache\world.log -Wait     # progress, ETA
```

Mounts: the repo at `/repo`, the work cache at `/cache` — by default the
Docker volume `qth-park-zones-cache` (osmium intermediates; set
`QTH_PARK_ZONES_CACHE` to a host directory to use that instead).
`.park_zones_cache/` (gitignored) holds logs, the planet and small files.

**World runs download the planet on the host.** On this PC, Docker
Desktop's container networking managed 0.3–3 MB/s against 11+ MB/s per
connection on the host, so without `--pbf` / `--features` the wrapper first
runs the same builder with the host's Dart (`--download-only --keep-pbf
--work .park_zones_cache`), then starts the container with
`--pbf /repo/.park_zones_cache/planet-<date>.osm.pbf` (read through the bind
mount, ~25 MB/s: osmium's passes over the 96.5 GB planet are the slow part).
`-Detach` relaunches the wrapper hidden (output in
`.park_zones_cache/make_park_zones.out`); `-DownloadInContainer` downloads in
the container instead (Linux hosts). For the world use the file-backed node
index (`sparse_file_array`): the in-memory one may not fit Docker's memory.
To use an extract in the fast volume:
`docker run --rm -v "${PWD}:/repo" -v qth-park-zones-cache:/cache qth-park-zones:1 cp /repo/.park_zones_cache/poland-latest.osm.pbf /cache/`.

Options (header of `build_park_zones.dart`): `--refs DIR`, `--pbf FILE`,
`--planet-url URL`, `--connections N` (parallel planet download, 6),
`--keep-pbf`, `--features FILE` (skip stages 1–2), `--index-type`
(osmium node index, `sparse_mem_array`), `--countries CC,..` and
`--programs a,b` (proof runs; the scope is recorded), `--out DIR`
(`dist/park-zones`), `--report FILE` (`<out>-report.json`),
`--allow-shrink`, `--download-only`, `--extract-only`, `--log FILE`.
`tool/park_zones/inspect_park_zones.dart DIR program:REF …` prints what the
output holds for a reference (match, OSM ids, parts, points, area, bbox).

**Resume.** Run the same command again; every stage is resumable:
1. *download* (on the host for world runs, see above) — the planet is
   fetched in 1 GiB parts over N connections;
   each part resumes from its length (`If-Range` on the ETag, so a file that
   changed upstream is never spliced); the joined file is md5-checked
   (`md5sum`, or `certutil` on Windows) and the parts deleted. A stalled connection fails after 2 min and is retried.
2. *extract* — `osmium tags-filter` (marker `<name>-parks.osm.pbf.done.json`)
   then `osmium export` to GeoJSON lines (marker
   `<name>-parks.geojsonseq.done.json`); a step whose marker matches the
   source and filter is skipped. The planet is deleted after extraction
   (`--keep-pbf` keeps it); a later rerun on the same planet uses the
   extraction directly.
3. *build* — minutes; always redone.

**Build stage only, from a cached extraction** (after a matcher change,
e.g. S18c). Pass the same source as `--pbf`: its extract markers match, so
stages 1–2 are skipped and only the build runs (the planet given with
`--pbf` is never deleted by the tool; delete it by hand when done). For the
world run of 2026-12-22 (planet-261214), once its container has finished:
```powershell
.\tool\park_zones\make_park_zones.ps1 --pbf /repo/.park_zones_cache/planet-261214.osm.pbf --index-type sparse_file_array,/cache/node-locations.idx --log .park_zones_cache/world.log
```
It must log `extract: up to date (/cache/planet-261214-parks.geojsonseq …)`
— if it starts `osmium tags-filter` instead, the extract inputs differ
(stop it and compare `/cache/planet-261214-parks.geojsonseq.done.json`).
For Poland: the proof-run command of above. Should a program lose more
than 10 % of its matched zones the publish is refused; check the report
and add `--allow-shrink` if the loss is intended.

**Expected duration (world, this PC):** download ≈ 2.5 h at ~11 MB/s,
md5 ≈ 10 min, osmium filter + export ≈ 3–4 h (bind-mount reads), scan +
match + lake buffer + publish ≈ 30 min: about 6–7 h in all.

**Poland proof run** (Geofabrik `poland-latest`, OSM data of 2026-12-21;
`--countries PL`, 7367 references): extract 5 min (tags-filter 3.5 min →
55 MB → 272 MB of GeoJSON lines), scan 14 s, lake buffer 13 s (979 lakes),
whole build from the cached extract 64 s. Output 14 chunks, 1.5 MB
(largest 294 kB).

| program | refs | tag | name | contains | none | ambiguous | matched |
|---|---|---|---|---|---|---|---|
| POTA (PL) | 3031 | 1 | 1732 | – | 1298 | 0 | 57 % |
| WWFF (SP) | 3348 | 0 | 1862 | – | 1485 | 1 | 56 % |
| LLOTA (PL) | 988 | 0 | 802 | 177 | 9 | 0 | 99 % |

**S18c rerun** (bays + protection tags; the Poland extract redone with
`natural=bay` in the filter, 4 min; build from it 93 s while the world
extract was running on the same disk):

| program | refs | tag | name | contains | none | ambiguous | matched | before |
|---|---|---|---|---|---|---|---|---|
| POTA (PL) | 3031 | 1 | 1722 | – | 1308 | 0 | 56.8 % | 57.2 % |
| WWFF (SP) | 3348 | 0 | 1851 | – | 1496 | 1 | 55.3 % | 55.6 % |
| LLOTA (PL) | 988 | 0 | 805 | 177 | 6 | 0 | 99.4 % | 99.1 % |

30 references changed, every one checked: LLOTA gained Zatoka Pucka
(relation 8277360, 416 km² with the band), Zatoka Pucka Zewnętrzna
("Zewnętrzna Zatoka Pucka") and Zalew Kamieński (all `natural=bay`);
POTA/WWFF gained 3 (Las Bielański ×2 — the reserve is tagged "Nature
Reserve & Natura 2000"; Łęgi Czarnej Strugi — the reserve carries
`ref:natura2000`) and lost 24 that were wrong: protected-landscape-area or
nature-and-landscape-complex references that had taken the Natura 2000
site of the same name (Dolina Noteci, Puszcza Notecka, Biedrusko, Góry
Bardzkie, Wzgórza Strzelińskie, Dolina Zwoleńki — each of these was drawn
for both the PLA and the Natura 2000 reference before; the Natura 2000
references keep it), Natura 2000 references that had taken a nature
reserve of the same name (Źródliska Wisłoki, Lubogoszcz, Mechowiska
Zęblewskie / Sulęczyńskie, Świdwie) or a protected landscape area (Dolina
Pilicy), and "Ostoja Nowodworska Nature Reserve", which is the Natura 2000
site PLH140043 in OSM. A first version that let `protect_class=5` override
the element's name was caught by this rerun (SPFF-0014 Poleski National
Park went to Poleski *Park Krajobrazowy*; PLA references took landscape
parks) and is a test now. Natura 2000 matching by tags gained nothing new
in Poland (only ~115 Natura 2000 areas are mapped in OSM here, and the
references to them already matched by name). Still none: Zalew Wiślany
and Zatoka Gdańska — both are `natural=bay` multipolygons (relations
8140878, 8259509) that cross into Russian waters, so the Geofabrik
Poland clip leaves them incomplete and osmium cannot build the polygon;
the planet has them whole, so the world run should match them.

Checked against reality: PL-0910 Tatrzański PN 210.4 km² (official 211.6),
PL-1110 / SPFF-0001 Babiogórski PN 33.7 km² (33.9), SPFF-0002 Białowieski PN
104.4 km² (105.2), SPFF-0016 Słowiński PN 320.9 km², SPFF-0060 Łomżyński PK
73.5 km²; lakes: Wigry 21.6 km² of water → 32.9 km² with the 200 m band
(GEOS on the raw OSM outline: 33.4), Śniardwy 100.7 → 112.6 (113.6), Hańcza,
Zalew Szczeciński, Zalew Soliński (by containment) as expected. The POTA /
WWFF misses are almost all Natura 2000 sites and protected landscape areas
that are not mapped in OSM in Poland (e.g. "Puszcza Goleniowska" exists
only as a forest, "Beskid Mały" only as a mountain range — correctly not
matched); LLOTA misses were bays and lagoons (`natural=bay`, not water;
counted as lakes since S18c, below).

## 2. Method

**References in scope.** From `assets/refs/<program>.tsv`, the rows whose
rule (`ruleFor`) is `insideArea` (→ park) or a "from the water's edge" radius
(→ lake, with its band width). Country: the POTA location column; other
programs take the country of the nearest POTA reference (≤ 500 km). The
country picks the download region (§4).

**OSM candidates** (stage 2 filter + stage 3 scan). Ways and relations with
`boundary` or `leisure` = `protected_area`, `national_park`,
`nature_reserve`, `park`; with lakes in scope also `natural=water`,
`natural=bay`, `landuse=reservoir`, `waterway=riverbank`, `water=*`; and every element
carrying a program's code key `communication:amateur_radio:<program>`
(e.g. `communication:amateur_radio:pota=PL-0910`). The scanner decodes only
the properties of each line, reads the bounding box straight from the
coordinate bytes, looks up references nearby in a grid and decodes the
geometry only when some reference can use the element.

**Matching** (`lib/refdata/park_match.dart`, shared with the live lookup
in `lib/map/park_boundary.dart`; anything unclear yields no zone):
1. **tag** — elements tagged with the exact reference code (also inside a
   `;` list, any case) within 30 km (`ZoneTuning.parkTagSearchM`): all of
   them (a park mapped in pieces).
2. **name** — elements whose name matches and that contain the reference
   point; the best-named one wins. Names: `name`, `name:*`,
   `official_name(:*)`, `alt_name`, `short_name`, `int_name`, `loc_name`,
   compared lower-case with Latin diacritics folded. Score
   (`parkNameScore`), best first: the same name; the same *distinctive*
   words once generic ones ("National Park", "Park Narodowy", "Natura 2000",
   "Lake", "Jezioro", …) are ignored ("Tatrzański National Park" =
   "Tatrzański Park Narodowy"; a word of ≥ 5 letters needed, or ≥ 4 letters
   in all when both names state the same designation); one name inside the
   other as whole words; the distinctive words of one a subset of the
   other's. Plus a bonus when both names state the same **designation**
   (national park, landscape park, protected landscape area, nature reserve,
   Natura 2000, nature-and-landscape complex; several languages), and **no
   match at all when they state different ones** ("Poleski Protected
   Landscape Area" is not "Poleski Park Narodowy"; "… Natura 2000" is not
   the "Park Krajobrazowy …" around it). **Protection tags**
   (`parkTagDesignations`, since S18c): *stated* — `protection_title`,
   `designation` and `site` read as phrases ("Obszar Natura 2000",
   "specjalny obszar ochrony siedlisk", "Special Area of Conservation",
   "Rezerwat przyrody", `landscape_park`, `site=natura2000`, …) and any
   `natura2000*` / `ref:natura2000` key — count as if the element's name
   stated them too; *by class* — `boundary=national_park` and
   `protect_class` (2 national park; 1, 1a, 1b, 4 reserve; 5 protected
   landscape: landscape park, protected landscape area,
   nature-and-landscape complex, or a national park as in the UK; 97
   Natura 2000) — are broad and count only when neither the name nor a
   stated tag says anything (a "Poleski Park Krajobrazowy" of class 5 stays
   a landscape park, not a possible national park). Other classes and
   `leisure=nature_reserve` say nothing (in Poland ~7400 ecological sites
   are `leisure=nature_reserve` + `protect_class=19`). So a reference
   stating a designation never takes an element whose tags say only others
   ("Dolina Noteci Protected Landscape Area" ≠ the Natura 2000 site "Dolina
   Noteci", `protection_title=Natura 2000`; "Źródliska Wisłoki Natura 2000"
   ≠ the reserve "Źródliska Wisłoki", `protection_title=Rezerwat
   przyrody`), tag agreement earns the bonus (and the 4-letter relaxation)
   like name agreement, and a Natura 2000 reference (its name says "Natura
   2000", "specjalny obszar ochrony", a site code such as `PLH020041`, …)
   compared with an element tagged Natura 2000 also ignores the words
   naming the kind of site ("specjalny obszar ochrony", "Special Area of
   Conservation" …: "Natura 2000 Gaja specjalny obszar ochrony" = "Gaja").
   "Ostoja", "Puszcza", "ptasi" are *not* ignored: they tell the habitat
   site from the bird site of one area ("Ostoja Napiwodzko-Ramucka"
   PLH280052 ≠ "Puszcza Napiwodzko-Ramucka" PLB280007). The live lookup
   uses the same rules. Several equally good candidates
   are *ambiguous* unless they are one area mapped twice — the same outline
   (areas within 2 %, bounding boxes within max(30 m, 1 %)) or the same name
   with a strictly better-ranked element (protected area / national park >
   nature reserve > park; relation > way) — then that one is taken.
3. **contains** (lakes only) — the one water body that contains the point,
   whatever its name; rivers and canals (`water=river|canal|…`,
   `waterway=riverbank`) never match this way. A bay (`natural=bay`) counts
   only when no other water body contains the point (a harbour basin or
   lagoon inside it wins).
4. **name, nearest** — else the best-named element nearest to the point
   within 1 km (`ZoneTuning.parkNameNearM`); two within 1 m of each other
   → *ambiguous* (unless one area mapped twice).

Verdicts `none` / `ambiguous` are stored too (so the app knows not to look
further), with the reason in the run report.

**Bays and lagoons** count as lakes for LLOTA and ZLOTA lakes (decision of
2026-12-22: the Poland misses were Zalew Wiślany, Zatoka Pucka … mapped as
`natural=bay`; lagoons are `natural=water` + `water=lagoon`, water anyway).
A bay is matched by name like a lake and by containment (rule 3) only as an
area: osmium exports only closed ways and multipolygons as polygons, so an
unclosed bay way (a line along the coast) never reaches the matcher. Bay
names are compared with "Zatoka", "Bay", "Bucht", "Baie", "Bahía", "Zaliv"
as generic water words. *Approximation:* the band is grown around the bay's
whole outline, i.e. the coast **and** the closing line OSM draws across the
open sea (or across the mouth of the lagoon); the zone therefore also
reaches N m out to sea beyond that line. It never cuts land that is within
N m of the real shore, so it only errs on the generous side, over water.

**Lake band.** The matched water polygons are pre-simplified (5 m) and grown
by the band width with GEOS (`tool/park_zones/buffer_zones.py`, GDAL/OGR, in
a local azimuthal-equidistant projection, 8 segments per quarter circle):
the zone is water ∪ the land within N m of the shore; islands farther than N
from the shore stay holes.

**Geometry.** Douglas–Peucker in local metres at 15 m, or 0.05 % of the
extent (bbox diagonal) up to 60 m for big parks; raised ×1.5 until the zone
has ≤ 5000 points (flag *coarse* when above the 15 m base). Holes smaller
than 2000 m² (or 0.2 % of their part) and parts smaller than 1000 m² (the
largest part always stays) are dropped (flag *parts dropped*). Quantised to
1e-5° (≈ 1 m), duplicate points removed, outer rings counter-clockwise,
holes clockwise, each ring starting at its smallest (lat, lon).
Deterministic: the same input gives byte-identical output.

## 3. Output format (format 1)

`dist/park-zones/` is flat: `index.json` plus chunk files.

### `index.json`
```json
{
 "format": 1, "version": 4, "generated": "2026-12-22", "contentSha256": "…",
 "scale": 100000, "algo": 1, "scope": "world",
 "source": "OpenStreetMap (planet-261214.osm.pbf)", "osmTimestamp": "2026-12-14T23:59:59Z",
 "attribution": "© OpenStreetMap contributors, ODbL 1.0 (https://www.openstreetmap.org/copyright)",
 "licence": "ODbL-1.0", "params": {"baseTolM": 15, "maxPoints": 5000, …},
 "programs": {"pota": {"osmKey": "communication:amateur_radio:pota", "count": 98000, "matched": 61000,
                       "tag": 3000, "name": 58000, "contains": 0, "none": 36000, "ambiguous": 1000,
                       "groups": {"PL": [{"from": "PL-0001", "f": "pota-PL-1.bin", "n": 1500, "b": 290000},
                                         {"from": "PL-1500", "f": "pota-PL-2.bin", …}]}}},
 "regions": {"PL": {"name": "Poland", "kind": "country", "group": "europe",
                    "files": ["llota-LLPL.bin", "pota-PL-1.bin", …], "bytes": 1800000, "refs": 7367, "zones": 5000},
             "europe": {"name": "Europe", "kind": "group", "files": […], …}}
}
```
- `format` is the major version; readers ignore data of a newer format.
- `version` increases by one exactly when `contentSha256` changes (SHA-256
  over every chunk's name + SHA-256 and the canonical JSON of algo, programs
  and regions); an unchanged rerun writes nothing at all.
- **Chunk of a reference** (upper-cased): its *group* is the text before the
  last `-` (`PL-0910` → `PL`, `ZLP/WK-0118` → `ZLP/WK`), else before the
  first `/` (`ZLL/1068` → `ZLL`), else `_`. A group's chunks hold sorted ref
  ranges (≤ 1500 refs and ≤ 300 kB each): the chunk is the last one whose
  `from` ≤ the ref.
- File names: `<program>-<group>[-<n>].bin`, every character outside
  `A–Z a–z 0–9` escaped as `_XX` (UTF-8 hex): `ZLP/WK` → `zlota-ZLP_2FWK.bin`.
- `regions`: each chunk belongs to the country most of its references are in
  (`XX` when unknown); countries are grouped as the playground packs are
  (`lib/refdata/playground_packs.dart`; `other` for the rest). A region pack
  for offline use is `index.json` + the region's `files`.

### Chunk `<program>-<group>.bin`
Unsigned LEB128 varints; signed values zigzag-encoded.
```
"QPZ1"                     magic
varint scale               units per degree (100000)
varint count
count × (sorted by ref, UTF-8 bytes):
  varint len, ref          upper-case UTF-8
  varint bodyLen           lets a reader index the chunk without decoding bodies
  body:
  varint match             0 none, 1 tag, 2 name, 3 ambiguous, 4 contains (water)
  varint flags             1 multipart, 2 holes, 4 coarse, 8 several elements,
                           16 parts dropped, 32 lake band
  varint toleranceM        simplification tolerance used
  varint zoneMeters        lake band width, 0 for parks
  varint nIds, nIds × varint (osmId × 4 + type)   type 0 node, 1 way, 2 relation
  varint len, osmName      UTF-8 `name` of the (first) matched element
  varint parts
  per part: varint rings   ring 0 outer (counter-clockwise), then holes (clockwise)
    per ring: varint n, n × (zigzag dLat, zigzag dLon)
                           each point relative to the previous one (the first
                           point of an entry relative to 0,0); rings are open
```
Writer and reader share one codec: `lib/refdata/park_zones.dart`
(`encodeParkZoneChunk`; `ParkZones(loader).lookup('pota', 'PL-0910')`,
`polygonFor(...)`; pure Dart, web-safe; the loader returns a file's bytes by
bare name). Tests: `test/park_zones_test.dart` (reader),
`test/park_zones_tool_test.dart` (builder; the lake-band test runs GEOS in the
`qth-offline-maps:1` image and is skipped without Docker).

**Before publishing** the tool checks: every chunk decodes to exactly what was
encoded; no chunk name twice; every program with ≥ 50 references in scope
has matched zones, and at least one zone matched overall; against the
previous `index.json` of the same scope, no program lost more than 10 % of
its matched zones (`--allow-shrink` to accept). Chunks are written first
(temp file + rename), `index.json` last; chunks no longer listed are removed.
`<out>-report.json` has the numbers per program (refs, tag / name /
contains / none / ambiguous, points), the reasons for no zone, the coarse
zones, every reference without a zone, the regions and the timing.

## 4. Hosting (intended layout, S18b)

On the VPS, next to the maps (see [hosting.md](hosting.md); same root, same
publish-then-switch idea), served over HTTPS:
```
<root>/zones/                               served at https://<domain>/zones/
├── parks/index.json                        current index (no-cache)
├── parks/v/<version>/<program>-<group>.bin chunk files of one publication, never changed, cached forever
└── parks/packs/<version>/<region>.zip      region packs for offline use: index.json + the region's files
```
- The app reads `parks/index.json` (short cache), then only the one chunk of
  the selected reference (≤ 300 kB, usually far less) from
  `parks/v/<version>/`; region packs are downloaded only on an explicit user
  action (Offline maps) and then used offline.
- A publication uploads the new `v/<version>/` (and packs) first and swaps
  `index.json` last; the previous version is kept until clients had time to
  move (the same rule as the map catalogue).
- Size: the world set is a few hundred MB at most (see the run report), well
  inside the VPS disk budget; nothing is computed on the VPS.

## 5. Licence

OpenStreetMap data, © OpenStreetMap contributors, under the Open Database
Licence 1.0. The zones are a derived database: they are published under the
ODbL too, `index.json` carries `attribution` and `licence`, and the app must
show "© OpenStreetMap contributors" wherever a park or lake zone is drawn
(as it already does for the live Overpass boundary) and on its licences page,
with a link to https://www.openstreetmap.org/copyright. The tool and the
format are part of this repository.
