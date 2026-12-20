# Playgrounds — data, packs, updates, publishing

The **Playgrounds** POI category shows OpenStreetMap `leisure=playground`
objects. **The whole world is built into the app** (phone and web planner,
since S14); newer data comes as the downloadable **POI pack**
`playground-world` listed in the offline-map catalogue; and a
**"Find playgrounds around me online"** button asks OpenStreetMap's Overpass
service directly (explicit tap only). Code:

| piece | file |
|---|---|
| row model, file format, parsers (Overpass CSV/JSON, osmium GeoJSON) | `lib/refdata/playgrounds.dart` |
| pack list (countries per pack) | `lib/refdata/playground_packs.dart` |
| installed packs, merge, versions, update state | `lib/refdata/poi_pack.dart` |
| catalogue entries of kind `poi` | `lib/models/map_catalog.dart` (`MapCatalogPoiPack`) |
| loading bundled + packs into one table | `lib/services/reference_service.dart`, `ref_storage_io.dart` |
| online lookup + cache | `lib/services/playground_online.dart` |
| build / publish tool | `tool/fetch_playgrounds.dart` (+ `tool/src/digest.dart`) |
| server refresh wrapper | `deploy/refresh/qth-refresh.sh` (see [hosting.md](hosting.md) §9) |

## 1. Data and file format

One row per playground, in the app's normalized reference format (header
`#qthrefs 1 playground <data-date> <count>`, then a `#pack` line):

```
#qthrefs	1	playground	2026-12-19	5121
#pack	id=playground-singapore	version=2026121921	coverage=singapore
n1234567		1.30412	103.83172
w98765	Tiong Bahru Park playground	1.28611	103.82602
r4242		1.35	103.9				R,a3-12
```

- `ref` = OSM type + id (`n`/`w`/`r`): the detail sheet links to
  `https://www.openstreetmap.org/node|way|relation/<id>`.
- name only when tagged (about 3 % are); coordinates 5 decimals, trailing
  zeros dropped; areas use their bounding-box centre (like Overpass `out center`).
- flags (8th column, written only when present): `R` restricted access
  (`access=private|no|customers|members|residents|permit|students|pupils`
  — about 12 %; the app hides these by default, `Playground.isRestricted`),
  `a<min>-<max>` ages, `F` fee, `W`/`Wl`/`Wn` wheelchair yes/limited/no.
- No activation rules: playgrounds are not an award program
  (`PoiKind.amenity`, not in `PoiCategory.references`, no "Update via network").

Licence: the files are a Derived Database of OpenStreetMap, published under
the **ODbL 1.0** ("Contains data © OpenStreetMap contributors"), see
`lib/config/data_licences.dart`. Keep that line in release notes and on any
server that hosts the packs.

## 2. Packs

| pack | countries | est. rows | est. `.tsv.gz` |
|---|---|---|---|
| **`world` (bundled + published)** | every country below | ≈ 1 M (est.) | ≈ 13 MB (≈ 32 MB raw) (est.) |
| `europe` | EU 27, IS LI NO CH GB, AL BA ME MK RS XK, UA MD BY, AD MC SM VA FO GI IM JE GG AX | 560 k (measured) | 7.6 MB (18.3 MB raw) |
| `north-america` | US CA GL BM PM | ~120 k | ~1.6 MB |
| `latin-america` | Mexico, Central America, Caribbean, South America | ~45 k | ~0.6 MB |
| `russia-central-asia` | RU GE AM AZ KZ UZ KG TJ TM MN | ~110 k | ~1.4 MB |
| `middle-east-south-asia` | TR, Middle East, AF PK IN NP BT BD LK MV | ~30 k | ~0.4 MB |
| `east-asia` | CN JP KR KP TW HK MO | ~60 k | ~0.8 MB |
| `southeast-asia` | VN LA KH TH MM MY SG ID PH BN TL | ~12 k | ~0.2 MB |
| `africa` | all of Africa | ~15 k | ~0.2 MB |
| `oceania` | AU NZ and the Pacific | ~35 k | ~0.5 MB |

Estimates use the measured 13.6 bytes per row gzip (32.7 bytes raw, Europe);
the regional packs together ≈ 13 MB gzip — the size of the `world` pack, which
is their union (bundled since S14: the APK grows by about its gzip size, the
web planner fetches it raw/gzip-encoded only when PLAY is switched on). The
regional packs are still built and can be published, but an app with the
world table never uses them (see §6). `dart tool/fetch_playgrounds.dart --list`
prints the authoritative list. Each country is in exactly one regional pack
(test); `world` = all of them (`worldPlaygroundPack`).
With the Geofabrik source a country's extract is not clipped to its border
(e.g. Singapore comes from `malaysia-singapore-brunei`), so a pack can contain
some rows of its neighbours; rows are de-duplicated inside a pack, and the
few duplicates between packs are harmless (same point twice). Territories the
Geofabrik index doesn't tag (XK, JE, GG, VA, AX) use the extract that contains
them (`kosovo`, `guernsey-jersey`, `italy`, `finland`), clipped to the
territory's box; these are only used when Overpass can't serve them.

## 3. Building

Needs only the Dart SDK — no Flutter, no `pub get` (relative imports of the
pure-Dart app code; SHA-256 and gzip in `tool/src/digest.dart`).

```bash
dart tool/fetch_playgrounds.dart                         # world → assets/refs/playground.tsv + manifest, dist/poi-packs/
dart tool/fetch_playgrounds.dart --cache-only            # world from the per-country cache only (no network, any age)
dart tool/fetch_playgrounds.dart --pack north-america    # → dist/poi-packs/playground-north-america.tsv.gz + .package.json
dart tool/fetch_playgrounds.dart --pack all-downloadable # every regional pack (hours, polite pacing)
dart tool/fetch_playgrounds.dart --countries SG --id singapore --name Singapore   # ad-hoc pack
# Without a local Dart SDK:
docker run --rm -v "$PWD:/src" -w /src dart:stable dart tool/fetch_playgrounds.dart --pack africa --source overpass
```

Options (`--help`): `--source auto|overpass|geofabrik`, `--cache DIR`
(`.playgrounds_cache`, git-ignored), `--max-age-days N` (default 60),
`--refresh`, `--cache-only`, `--out-dir`, `--assets/--no-assets`, `--publish-dir`,
`--base-url`, `--keep-days`, `--endpoint` (repeatable), `--pause-s`,
`--osmium auto|local|docker`, `--docker-image`, `--keep-pbf`, `--allow-shrink`, `--mirror URL`,
`--min-free-disk SIZE` (default `1G`), `--log FILE`,
`--list`, `--help`.

**Sources** (per country; each finished country is cached, so an interrupted
run resumes and an incremental refresh only re-fetches countries older than
`--max-age-days`):

- *Overpass* — one `out center` CSV query per country (kilobytes to a few MB),
  sequential with a pause and exponential back-off. Measured 2026-12-20: the
  public instances were often at capacity (`overpass-api.de` HTTP 502 "the
  request queue is full… for automated use run a local instance";
  `overpass.private.coffee` returned a runtime error page with HTTP 200), so
  it can't be the only source for a bulk build.
- *Geofabrik + osmium* — the country `.osm.pbf` (never a file over 5 GB:
  bigger countries such as France use their Geofabrik sub-regions), filtered
  with `osmium tags-filter` + `osmium export` (local `osmium` or the
  `qth-offline-maps:1` Docker image). Reliable, but heavy: Europe's extracts
  total ≈ 36 GB, measured ≈ 2.2–2.7 MB/s (several hours).
  Extracts are fetched from the openstreetmap.fr mirror first
  (`--mirror`, same paths as Geofabrik; measured ≈ 8 MB/s vs 1–2.8 MB/s) and
  from Geofabrik when the mirror lacks the file.
- *Completeness:* the Overpass query ends with `out count;` and a `::count`
  CSV column, so the answer's last line is a `count` pseudo-row with the
  object total (Overpass QL wiki, "CSV output mode"); an answer without that
  footer, or whose total differs from the rows, is truncated and retried.
- *Shrink guard:* a country answer with 0 rows, or less than half the count
  of its previous cache file, is a FAILED attempt: the previous cache is kept,
  the country (and so its pack) fails — exit 1 / 2, the previously published
  pack stays. Accept a genuine drop with `--allow-shrink` on a manual run.
- Extract downloads resume with `Range` + `If-Range` (the ETag /
  Last-Modified saved when the partial file was started) and are checked
  against the server's size; when osmium fails on an extract it is deleted
  (with any partial download) so the next run fetches it afresh.
- `auto` (default) tries Overpass 3 times per country, then the extracts;
  after two countries in a row that Overpass wouldn't serve it skips Overpass
  for the next six (then probes again). Without osmium (e.g. the plain Dart
  Docker image) it uses Overpass only, 8 tries.

**Deterministic output.** Rows are sorted by OSM type and id with a fixed
number format; the header date and the pack `version` (`yyyymmddHH`) come from
the *source* data time (Overpass `/api/timestamp`, the extract's replication
timestamp), not the clock; gzip uses a fixed header (mtime 0, OS "unknown").
If a rebuild produces the same rows as the previous output, the previous file
is kept byte for byte — the sha256 and the catalogue entry change only when
the data changes, so phones only see "Update available" for real changes.
When the rows DO change, the version is `max(stamp(data time), previous + 1)`
— the previous output is the out-dir file, or the published file when that is
gone — so a changed file never reuses a published versioned path.

**Resources** (designed for a small shared VPS: 4 GB RAM, ≤ 10 GB disk):

- *Memory:* countries are fetched one at a time and cached; a pack is built
  by a streaming merge of the sorted, gzip'd country files (no per-row
  objects), so memory is bounded by the biggest pack's bytes, not the world.
  Peak RSS measured 2026-12-20 (`ProcessInfo.maxRss`, printed on the last log
  line): fresh Germany via Overpass 122 MB; Europe pack (51 countries, 560 k
  rows) from cache 170 MB as a compiled executable, 356–379 MB with
  `dart tool/fetch_playgrounds.dart` (the source compiler runs in-process).
  Both fit a 512 MB budget / 768 MB systemd cap; to stay lean compile once:
  `dart compile exe tool/fetch_playgrounds.dart -o /tmp/fetch_playgrounds`.
- *Disk:* the per-country cache is gzip'd (`<cache>/countries/<CC>.tsv.gz`;
  Europe 7.2 MB, the world ≈ 13 MB) plus the 0.5 MB Geofabrik index; the
  published packs are ≈ 13 MB, up to ≈ 26 MB while superseded versions are
  kept for `--keep-days`. With `--source overpass` nothing else is written.
  The Geofabrik source downloads extracts temporarily (up to 5 GB each,
  deleted after filtering unless `--keep-pbf`) — don't use it on a small VPS.
- `--min-free-disk` (default 1 GB) is checked before every extract download
  and before publishing: if the file system would drop below it, that step is
  aborted and the previous files and catalogue stay as they were (exit 2 when
  nothing could be published). Uses `df`; skipped where `df` is missing.
  The environment variable `QTH_FAKE_FREE_BYTES` (bytes, or `unknown`)
  overrides the probe — used by the tests.

**Exit codes:** `0` every pack built (and published) · `1` partial: some packs
failed, the others were written/published and the failed ones keep their
previous files and catalogue entries · `2` failed: nothing built, publishing
failed, or bad options · `75` another run holds the lock
(`<cache>/fetch_playgrounds.lock`; a lock older than 2 days is taken over).

## 4. The bundled world table and app releases

`assets/refs/playground.tsv` is generated like the ham reference lists
(git-ignored, `assets/refs/*.tsv`) and listed in `assets/refs/manifest.json`
with its `pack` id (`playground-world`) and `version`. It is the `world` pack:
a streaming merge of every cached country (the k-way merge uses a heap:
~250 country files), border duplicates dropped, deterministic like every pack.
To refresh it at release time the release scripts run, after the `fetch_refs`
step:

```bash
# scripts/release.sh
dart tool/fetch_playgrounds.dart --pack world --max-age-days 80 || echo "WARNING: playground data not refreshed — previous file kept." >&2
```
```powershell
# scripts/release.ps1
dart tool/fetch_playgrounds.dart --pack world --max-age-days 80; if ($LASTEXITCODE -ne 0) { Write-Warning 'Playground data not refreshed - previous file kept.' }
```

Thanks to the per-country cache this is instant when the data is younger than
80 days (else only the older countries are re-fetched). For a release without
any network use `--cache-only` (every country from the cache, whatever its
age; a country missing from the cache fails the run and the previous file is
kept). Without the file the build still works (the category then has no
bundled data).

## 5. Publishing packs

**Own server** (see [hosting.md](hosting.md) §9; unattended, from cron or a
systemd timer):

```bash
dart tool/fetch_playgrounds.dart --pack all --publish-dir /home/qth/maps --max-age-days 80 --keep-days 14
```

For every pack it writes `v/<data-date>/playground-<id>-<version>.tsv.gz`
(written as `.part`, sha256 verified, renamed; an existing versioned file with
other bytes is never overwritten — the run fails with exit 2 instead), then
MERGES the entries into `catalog.json` at the raw-JSON level: only the
`poiPacks` items with the built ids are replaced, every other key, region and
pack (even kinds this tool version can't parse) is kept verbatim; the result is
validated with the app's parser (temp file + atomic rename; part URLs relative
to `catalog.json`, or prefixed with `--base-url`).
Files no longer referenced are deleted `--keep-days` after they were
superseded (`.superseded.json`), so a phone in the middle of a download can
finish. Only `v/*/playground-*.tsv.gz` files are ever deleted.

**GitHub release** (needs the repository owner's OK before uploading):

```bash
dart tool/fetch_playgrounds.dart --pack all-downloadable
dart tool/build_map_catalog.dart --poi-pack dist/poi-packs/playground-north-america.package.json \
    --catalog dist/offline-maps/release/catalog.json     # once per pack; absolute GitHub URLs by default
    # (also copies playground-north-america.tsv.gz next to catalog.json, sha256 checked)
gh release upload offline-maps --repo Larhard/qth-dashboard --clobber dist/offline-maps/release/playground-*.tsv.gz   # packs first
gh release upload offline-maps --repo Larhard/qth-dashboard --clobber dist/offline-maps/release/catalog.json  # catalogue last
```

`build_map_catalog.dart --base-url` also accepts a relative prefix (e.g.
`v/2026-12-20`) and `--check` validates catalogues with relative URLs.
On GitHub the file names are not versioned: re-uploading replaces the file,
so prefer the server layout for frequent refreshes.

**Catalogue entries** live under a top-level `"poiPacks"` list (catalogue
format stays 1; older apps ignore the key; entries with an unknown `kind` or
`format` are skipped):

```json
{"id": "playground-singapore", "kind": "poi", "category": "playground",
 "name": "Playgrounds — Singapore", "format": "tsv.gz", "bounds": [99.66, 1.21, 118.32, 6.71],
 "count": 5121, "version": 2026121921, "updated": "2026-12-19",
 "attribution": "© OpenStreetMap contributors", "license": "ODbL 1.0 (…)",
 "bytes": 65309, "sha256": "…", "parts": [{"url": "v/2026-12-19/playground-singapore-2026121921.tsv.gz", "bytes": 65309, "sha256": "…"}]}
```

The same mechanism serves future POI kinds: a new `category` with its own
table and file format, same entry kind `poi`.

## 6. Updates on the phone

- **Bundled baseline:** the world ships in the app; every app release
  refreshes it (§4).
- **Checking** happens only when the user opens / refreshes the catalogue
  or taps **Settings → Reference data → Playgrounds → Update** (explicit
  network; never in the background). For each pack entry
  `poiPackState(...)` (`lib/refdata/poi_pack.dart`) compares the entry's
  `version`/`updated`/`sha256` with the installed pack and, for
  `playground-world`, the bundled table: `notInstalled` · `upToDate` · `updateAvailable` (show
  "Update available (<updated>)") · `builtIn`.
- **Updating** re-downloads through the verified, resumable offline-map
  pipeline and calls `ReferenceService.installPack(...)` with the same id: the
  old file stays in use until the new one is verified and validated, then it
  is replaced atomically and the merged table rebuilt.
- **World:** an installed `playground-world` newer than the bundled table
  REPLACES it (never both); once an app update brings newer bundled data, the
  old download is ignored (and deleted at start-up).
- **Regional packs** (`selectPackSources`, `isWorldPack` in
  `lib/refdata/poi_pack.dart`): while a world table is in use (the bundled
  one or an installed `playground-world`), regional packs are never merged —
  they would only duplicate its rows — and are deleted at start-up like any
  unused pack. **Migration:** a `playground-europe` installed by app versions
  that bundled only Europe is removed this way on the first start of a world
  build (no duplicate Europe rows, no double counting). Offline maps shows
  regional catalogue entries as "Included in the worldwide data — no download
  needed" (`poiPackCoveredByWorld`), and Settings → Update never offers them.
  The code still merges regional packs for a build WITHOUT world data
  (bundled Europe or nothing).
- **Online lookups** are cached on the device with their fetch time: reused
  for 30 days, shown as expired after 90 days but still offered offline or when
  the service is busy (`PlaygroundTuning`).
- **Suggested cadence:** refresh the packs quarterly (`--max-age-days 80` on a
  monthly timer re-fetches each country about every three months); OSM
  playground data changes slowly.

## 7. In the app (S12b)

- **Map** (phone + planner): category chip `PLAY` like the programs (clustered,
  Palette colour, pure red at night). Restricted playgrounds are hidden by
  default; the **Private** toggle (phone chip / planner lock button, persisted
  in `ActivationService.showRestricted`) shows them. The planner fetches the
  world table (one file, the same as the phone's) only when its `PLAY` chip is
  switched on (startup fetch unchanged, 26.85 MB measured 2026-12-20).
- **Nearby list**: playgrounds as a category (private toggle and ★ filter
  apply); the app-bar action **Find playgrounds around me online** (explicit tap;
  enabled when connected or a saved answer exists) shows the Overpass answer
  with its age, saved for offline use.
- **Program POI sheet**: "Playgrounds within X m: n (nearest d)" — X is the
  activation zone radius for point-radius programs (BOTA, TOTA, WCA…), else
  `PlaygroundTuning.nearRadiusM` (500 m). Tap: the map zooms there with the
  layer on (map, planner) or a list opens (Nearby, dashboard).
- **Playground sheet**: name (else "Playground"), access, ages, fee,
  wheelchair, coordinates, OpenStreetMap link, ★ + note, Navigate here.
- **Settings → Nearby POI categories**: with Playgrounds on, a **Private
  playgrounds** switch — the same persisted setting as the map / Nearby chip
  and the planner lock; the dashboard's nearest playground follows it (it
  re-queries when the setting changes).
- **Settings → Reference data → Playgrounds** (`PlaygroundDataTile`, S13): the
  data in use ("560,030 places · built in 2026-12-20 · + 1 pack"; "updated"
  when a downloaded world copy replaces the built-in one). **Update** fetches
  the catalogue and installs newer copies of the packs this phone uses (the
  built-in `playground-world` pack and every installed pack — `planPackUpdates` in
  `lib/services/poi_pack_updater.dart`) through the same verified, resumable
  POI-pack download as Offline maps; otherwise "up to date (data …)".
  Packs for other regions are not offered there: the globe button opens
  Offline maps scrolled to **POI packs**. Offline / no catalogue: a message.
- **Offline maps → POI packs**: catalogue entries of kind `poi` with size and
  data date; Download / "Update available (date)" / Remove (disabled while
  that pack's own download runs); the world shows "Built into the app" until a
  newer download replaces it; regional packs show "Included in the worldwide
  data".

## 8. Measured (2026-12-20)

`.playgrounds_cache/report-<pack>.json` has the numbers of the last build.

**Europe** (data 2026-12-20, version 2026122012): 560,030 playgrounds
(926 duplicates across country borders dropped), 18.3 MB raw
(`assets/refs/playground.tsv`), 7.6 MB gzip (`playground-europe.tsv.gz`).
Release APK (arm + arm64): 62,802,083 → 70,519,253 bytes (+7.7 MB; the
asset is stored compressed; the baseline predates other slices too).

Per country: DE 137432, GB 49965, FR 47188, PL 47025, ES 37798, NL 34259,
IT 24539, SE 21183, UA 17746, CZ 15626, CH 14688, FI 13212, AT 12037,
NO 12014, DK 10008, BE 7868, HU 6371, BY 6215, SK 5790, PT 5368, BG 3928,
RO 3827, GR 3544, HR 3290, LV 2442, EE 2392, LT 2251, IE 2043, RS 1894,
MD 1740, LU 1500, SI 1498, IS 1142, CY 892, BA 661, AL 277, MK 259, ME 221,
MT 201, XK 122, FO 92, IM 78, LI 73, AX 71, AD 53, JE 42, GI 36, GG 21,
MC 16, SM 9, VA 9.

Cross-check: Germany via Overpass 137,234 vs via the Geofabrik extract
137,432 (same day). Singapore proof pack (Geofabrik
`malaysia-singapore-brunei`, so it includes MY/BN): 5,121 rows, 170 kB raw,
65 kB gzip. Sources: ~half the countries came from Overpass, the rest from
extracts after the public Overpass instances returned 502 / runtime errors.
