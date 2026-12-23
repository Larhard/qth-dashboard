# Offline maps — generate, package, publish, install

Detailed offline maps for the phone are **raster MBTiles files we render
ourselves from open data**. No free map provider allows apps to bulk-download
its tiles: OpenStreetMap's tile servers forbid it, and OpenTopoMap, MapTiler,
Thunderforest and Esri don't allow it on free terms. So the tooling below
renders tiles from OpenStreetMap data plus an open elevation model. It runs
entirely in Docker on Windows or Linux.

```
Geofabrik OSM extract ─┐                         ┌─ hillshade ─┐
Copernicus GLO-30 DEM ─┼─ osmium / GDAL (clip) ──┼─ contours ──┼─ QGIS style ─► MBTiles (256 px JPEG, TMS rows)
OSM water polygons ────┘                         └─ GeoPackage ┘        │
                                                                        ▼
                     package_region: split > 1.9 GiB, SHA-256, catalog.json
                                                                        ▼
                     GitHub release "offline-maps"  ──►  phone: catalogue / link / file import
```

## Contents
1. [Prerequisites](#1-prerequisites)
2. [Generate a region](#2-generate-a-region)
3. [Check the result](#3-check-the-result)
4. [Package](#4-package)
5. [Publish](#5-publish)
6. [On the phone](#6-on-the-phone)
7. [Sizes and times](#7-sizes-and-times-measured)
8. [Licences and attribution](#8-licences-and-attribution)
9. [Add a new region / change the style](#9-add-a-new-region--change-the-style)
10. [Design decision: why QGIS in Docker](#10-design-decision-why-qgis-in-docker)
11. [Troubleshooting](#11-troubleshooting)

## 1. Prerequisites

- **Docker** (Docker Desktop on Windows, or Docker Engine on Linux). The
  pl-mountains run with 8 render workers peaked at about 5 GB of RAM. Lower
  `--threads` on smaller machines.
- **Disk space:** about 3 GB for the image, plus downloads (Poland about 2.1 GB,
  water polygons about 0.9 GB, DEM about 40 MB per 1°×1° tile), plus a work
  area of roughly 1–3× the OSM extract per region.
- **Shell:** PowerShell 5.1 or later (`*.ps1`), or bash (`*.sh`). On Windows,
  Git Bash works too.
- **Optional:** `dart` (from the Flutter SDK). The package step uses it if it
  is on the PATH; otherwise it runs `dart:3.14.4-sdk` in Docker.

The first run builds the image `qth-offline-maps:1`. It is pinned to
`qgis/qgis:3.44.16-noble` (QGIS 3.44 LTR, GDAL 3.8) with `osmium-tool` added;
see `scripts/offline_maps/Dockerfile`. To rebuild it after changing the
Dockerfile, set `QTH_MAPS_REBUILD=1`.

**Cache:** downloads and intermediate files live in the Docker volume
`qth-offline-maps-cache` and survive between runs. Every step is skipped when
its output is up to date, so re-running after a style change only re-renders.
Useful commands:
- Pass `--refresh` to re-download the OSM and DEM data, for example for a
  monthly update.
- Run `docker volume rm qth-offline-maps-cache` to free the space.
- Set `QTH_MAPS_CACHE=/some/dir` to keep the cache in a host directory instead.
  This is fine on Linux. On Windows bind mounts, SQLite is about 50× slower.

## 2. Generate a region

The regions are defined in `scripts/offline_maps/regions.json`:

| id | area | zoom | sources |
|---|---|---|---|
| `pl-mountains` | Tatras + Beskids + Bieszczady (18.70–23.00 E, 49.05–49.90 N) and Sudetes (15.00–17.40 E, 50.10–51.00 N) | 6–15 | OSM Poland + Slovakia + Czechia, DEM |
| `pl-country` | whole Poland (14.05–24.20 E, 49.00–54.90 N) | 5–13 | OSM Poland, DEM (60 m), sea |
| `pl-baltic` | coast from the Szczecin Lagoon to the Vistula Spit, Gdańsk Bay (14.10–19.70 E, 53.40–54.90 N) | 6–15 | OSM Poland, DEM, sea |
| `sample-kasprowy`, `sample-hel` | ~10×10 km test areas (not published) | 10–15 / 9–14 | small Geofabrik extracts |

```powershell
# Windows PowerShell (from the repo root)
.\scripts\offline_maps\make_region.ps1 pl-mountains
.\scripts\offline_maps\make_region.ps1 pl-country --estimate        # tile count only, nothing rendered
.\scripts\offline_maps\make_region.ps1 19.90,49.20,20.04,49.29 --id my-area --minzoom 10 --maxzoom 15 `
    --extracts europe/poland/malopolskie,europe/slovakia
```
```bash
# Linux / Git Bash
./scripts/offline_maps/make_region.sh pl-mountains
./scripts/offline_maps/make_region.sh 18.60,54.55,18.85,54.70 --id hel --sea --extracts europe/poland/pomorskie
```

Options:
- `--minzoom N` and `--maxzoom N` override the zoom range.
- `--format jpg|png`. JPEG (quality 80) is the default and is about 3× smaller
  for the hillshaded map.
- `--out dist/offline-maps/x.mbtiles` sets the output file. By default it is
  `dist/offline-maps/<id>.mbtiles`.
- `--threads N` sets the number of render workers. The default is all CPUs.
- `--refresh` re-downloads the source data.
- `--sea` renders the sea for a `--bbox` area.
- `--estimate` prints the tile count only.

What it does:
1. **Download.** Fetches the Geofabrik `.osm.pbf` extracts (md5-verified) and
   the Copernicus GLO-30 1°×1° DEM tiles from the AWS open-data bucket. Sea
   tiles with no DEM are skipped. If the region has `"sea": true`, it also
   fetches the OSM water polygons (`water-polygons-split-3857.zip`).
2. **Clip.** Runs `osmium extract` per bbox (buffered by 0.05°; the "smart"
   strategy keeps multipolygons and boundaries complete). Then
   `osmium tags-filter` drops everything the style does not use, including
   buildings when `maxZoom` < 14.
3. **Convert vectors.** Runs `ogr2ogr` into a GeoPackage in EPSG:3857, using
   `render/osmconf.ini` to decide which OSM tags become columns.
4. **Build terrain.** Warps the DEM to EPSG:3857, shades it multidirectionally
   from a 2× upsampled grid, and draws contours with `gdal_contour` from a
   2× smoothed grid. The interval comes from `contourInterval`, and every
   fifth contour is an index line.
5. **Style.** `render/style.py` builds a QGIS project (`project.qgz` in the
   work dir; open it in QGIS desktop to tweak the style).
6. **Render.** Runs `native:tilesxyzmbtiles` in N parallel worker processes.
   Each job renders one zoom level over a vertical strip whose edges lie on
   that zoom's 4×4 metatile grid. Labels are placed per metatile, so they stay
   consistent across tiles, and no metatile is cut, which would drop labels
   near the cut.
7. **Finish.** Merges the job outputs, writes the MBTiles `metadata` table (`name`,
   `format`, `bounds`, `center`, `minzoom`, `maxzoom`, `attribution`,
   `description`, `type=baselayer`, `version`=date, `scheme=tms`, `id`), runs
   `VACUUM`, and reports tiles and size per zoom.

## 3. Check the result

```bash
docker run --rm -v "$PWD:/repo" qth-offline-maps:1 python3 \
  /repo/scripts/offline_maps/render/inspect_mbtiles.py /repo/dist/offline-maps/pl-mountains.mbtiles \
  --at 49.2318,19.9818 --zooms 12,15
```
(In PowerShell, use `-v "${PWD}:/repo"`. In Git Bash, prefix the command with
`MSYS_NO_PATHCONV=1` and use `-v "$(pwd -W):/repo"`.)

The script does four things:
- prints the metadata and the tile count and size per zoom;
- checks that the tile rows use the MBTiles **TMS** scheme;
- writes the 3×3 tiles around the point as `z_x_y.jpg`;
- writes a stitched `mosaic_z<z>.png` per zoom to
  `dist/offline-maps/<id>_preview/`. Missing tiles show as magenta.

You can also open the `.mbtiles` directly in QGIS desktop (drag and drop) or
in any MBTiles viewer.

Before publishing, check the following:
- **Night legibility.** The phone shows tiles recoloured to pure red at night
  (luminance → red). View a mosaic in greyscale: land, forest, water,
  contours, roads, trails and labels must still be told apart.
- **No missing areas at the region edges** at the zooms you care about. Low
  zoom tiles at the edge only show data up to the 0.05° buffer.

## 4. Package

```powershell
.\scripts\offline_maps\package_region.ps1 pl-mountains
```
```bash
./scripts/offline_maps/package_region.sh pl-mountains   # or a path: dist/offline-maps/my-area.mbtiles
```

Everything lands in `dist/offline-maps/release/`, ready to upload:
- **The map file.** `<id>.mbtiles` if it is ≤ 1.9 GiB. Larger files are split
  into `<id>.mbtiles.part1`, `.part2`, … because GitHub release assets must be
  < 2 GiB. The phone concatenates the parts in order.
- **`<id>.package.json`**, which lists the size and SHA-256 of each part and
  of the whole file.
- **`catalog.json`**, created or updated with this region by
  `tool/build_map_catalog.dart`. The tool uses
  `lib/models/map_catalog.dart`, the same parser the phone uses, and re-parses
  its own output, so a catalogue that passes here also parses on the phone.
  Names, descriptions, attribution and licence come from `regions.json`. Zoom,
  bounds, format, sizes and hashes come from the actual file.

More options and checks:
- `--base-url URL` changes where the parts are expected. The default is
  `https://github.com/Larhard/qth-dashboard/releases/download/offline-maps`.
- `--part-size BYTES` changes the split size. It is mainly for testing.
- To check an existing catalogue, run
  `dart tool/build_map_catalog.dart --check dist/offline-maps/release/catalog.json`.
- Running package again for the same id replaces that region's entry and its
  old parts. Other regions in `catalog.json` are kept. To start from the
  published catalogue, download it into `dist/offline-maps/release/` first.

### Catalogue contract (`catalog.json`, format 1)

The model lives in `lib/models/map_catalog.dart` (`MapCatalog`,
`MapCatalogRegion`, `MapCatalogPart`, `MapBounds`).
- `format` is an integer major version. A newer major version makes the app
  say "update the app".
- Unknown fields are ignored.
- `bounds` is `[west, south, east, north]` in EPSG:4326.
- `bytes` and `sha256` describe the reassembled `.mbtiles`. Each part has its
  own `url`, `bytes` and `sha256`.
- A region with a single part points straight at the `.mbtiles` file.

## 5. Publish

Upload the files to the GitHub release with the fixed tag **`offline-maps`**
on `Larhard/qth-dashboard`. The app reads
`https://github.com/Larhard/qth-dashboard/releases/download/offline-maps/catalog.json`.
**Upload the map files first and `catalog.json` last**, so the catalogue never
points at files that are not there yet.

With the GitHub CLI (`gh`, logged in with write access):
```bash
cd dist/offline-maps/release
gh release view offline-maps --repo Larhard/qth-dashboard >/dev/null 2>&1 || \
  gh release create offline-maps --repo Larhard/qth-dashboard --title "Offline maps" \
     --notes "Offline map files for QTH Dashboard. Map data © OpenStreetMap contributors (ODbL); relief: Copernicus DEM. See docs/offline-maps.md."
gh release upload offline-maps --repo Larhard/qth-dashboard --clobber pl-mountains.mbtiles*   # map files first
gh release upload offline-maps --repo Larhard/qth-dashboard --clobber catalog.json            # then the catalogue
```

Without `gh`, use the web UI:
1. Open github.com/Larhard/qth-dashboard → **Releases**.
2. Open the `offline-maps` release (or **Draft a new release** with the tag
   `offline-maps`; mark it "not latest" so it doesn't shadow app releases).
3. Click **Edit**, then drag in the `.mbtiles` or `.partN` files and wait for
   the uploads to finish.
4. Delete the old `catalog.json` asset and upload the new one.
5. Click **Update release**.

Notes:
- To replace an asset with the same name, delete the old one first. `gh`
  does this for you with `--clobber`.
- After a region is replaced, delete its old `.partN` assets that are no
  longer listed. For example, a region that used to have 3 parts and now has 2
  leaves an orphan `.part3`.
- Keep the release notes' attribution line. The ODbL requires the
  attribution, and the Copernicus licence requires its notice.

### Publish on your own server (or a fork's GitHub releases)

The catalogue address is not fixed: the phone takes any `catalog.json` URL
(Offline maps → pencil next to the catalogue), and a build can change the
default with `--dart-define=QTH_CATALOG_URL=https://…/catalog.json`.
- **Own server (VPS).** Package with
  `--base-url https://qth.example.org/maps/v/<date>`, then upload with
  `deploy/deploy.ps1 -Maps -Subdir v/<date> -Verify` (or `deploy/deploy.sh
  --maps --subdir v/<date> --verify`). It uploads the map files first and
  `catalog.json` last. nginx config, server setup and checks:
  **[hosting.md](hosting.md)**.
- **Another GitHub repository.** Package with
  `--base-url https://github.com/<owner>/<repo>/releases/download/<tag>` and
  upload as above to that release. The catalogue address is then
  `…/releases/download/<tag>/catalog.json`.
- **Mixed.** The catalogue can live on your server while the files stay on
  GitHub (or the other way round): every part `url` in `catalog.json` is a
  full URL, so each one can point anywhere that supports HTTP Range.

## 6. On the phone

Open **Settings → Offline maps…**, or on the map the **layers** button →
**Offline maps…**. The screen lists the installed maps, the download in
progress, and four ways to add a map. Every download starts only when you tap
it, and nothing is fetched in the background. Downloaded and imported files go
to the app's private storage and then work without network.

1. **Catalogue.** Tap **Load catalogue** (later **Refresh**). The list comes
   from `catalog.json`, by default
   `https://github.com/Larhard/qth-dashboard/releases/download/offline-maps/catalog.json`.
   The edit (pencil) button next to it sets **your own catalogue address** (empty =
   default), for maps you build and host yourself. Pick a region and confirm
   its size. Each part is downloaded with resume (HTTP Range), checked against
   its SHA-256 and appended to the map, then the whole file is checked against
   the region's SHA-256.
2. **From a link.** **Download from link…** takes any http(s) link to a raster
   `.mbtiles` file and an **optional SHA-256**. With a hash the file is checked
   like a catalogue region; without one only the MBTiles metadata is
   validated.
3. **Poland aerial photo (GUGiK).** Move the map to a small area in Poland,
   then open **Offline maps…** from the map's layer menu: the screen downloads
   the orthophoto of the area you were looking at, from zoom 8 up to the
   chosen **Max zoom** (12–17). The tile count and estimated size are shown
   before you confirm. Areas over the cap (30 000 tiles, `MapDownloadTuning`
   in `lib/config/tuning.dart`) are refused: zoom in or lower the max zoom.
   The tiles are fetched politely (2 at a time, with a short pause) and
   written into a raster MBTiles file. The source is cited as
   "Źródło: Geoportal.gov.pl (GUGiK)".
4. **Import a file.** Copy a `.mbtiles` file to the phone (USB, cloud drive,
   etc.) and tap **Import…**. Vector (pbf) MBTiles are not supported.

**Queue.** One download runs at a time; while it runs (or is paused) the
download buttons say **Queue** and new jobs wait in the **Downloads** list in
the order you queued them (up to 20, `MapDownloadTuning.maxQueued`). When a
map is installed the next one starts by itself, so maps are installed in
completion order and the last one installed becomes the shown map. A region,
POI pack, link or aerial area (same area and zoom) that is already in the
list is not added twice; one that is already installed asks "Download it
again?" (a newer catalogue version of a region counts as an update, not a
duplicate). If a download fails while others wait, it stays in the list as
**Failed** with **Retry** (continues from the data already on disk) and
**Remove** (deletes its partial data), and the next one starts (**Retry all**
when several failed). A lost connection (no signal, timeout, server busy —
HTTP 429 / 5xx) is not the download's fault: the list then waits, like a
pause, and **Retry** continues it and the rest, so one dropped signal never
fails the whole list. A newer catalogue version of a region or POI pack
replaces an older one still in the list. **Pause**
stops the whole queue until **Resume**. The list is saved: after the app was
closed or killed, nothing starts by itself — the screen shows the interrupted
(or first waiting) download as paused, and **Resume** continues it and then
the rest of the list. When you queue more than the free storage holds, the
screen warns you; each download still checks free storage when it starts.

**Resume.** **Pause** keeps the data already downloaded. If the transfer
breaks (no signal, app closed or killed), the job is saved after every
finished part and the screen offers **Resume**, which continues from the
bytes on disk. Aerial downloads resume by skipping the tiles already stored.
**Cancel** deletes the partial data (and, if the download was running, the
next one in the list starts). Keep the app open while large downloads run:
there is no background download service. Downloads keep running when you
leave the Offline maps screen for another screen of the app (the dashboard
keeps the screen on); when the app goes to the background Android may slow
or stop the network or kill the app, and the download then pauses with an
error and resumes later from the data on disk. The app checks free storage
before each download starts.

**Several maps, one shown.** You can install several maps. The selected one
(radio button in the list) is the map's **Offline map file** layer. The
others stay installed until you remove them. Removing a map never touches the
built-in world basemap.

The map draws the MBTiles under the waypoints, POIs and position. When the
zoom goes past the file's `maxzoom`, the last level is scaled up. In night
mode, tiles are recoloured to pure red. The file's attribution (from its
metadata) is shown on the map.

The same layer menu also offers **online** layers (OpenStreetMap,
OpenTopoMap, Poland aerial photo). They are loaded only while you look at
the map and only when the phone is connected — only the tiles in view,
cached (size-capped) and refreshed per HTTP headers; never downloaded in bulk — only the area around what you view is fetched ahead (a 4-tile ring at the viewed zoom, 2 one zoom lower, 1 below that, at all lower zooms; never higher zooms), a few per second. They are not an offline map: use Offline maps for that. The built-in basemap is always drawn underneath, so the map
stays usable without network.

## 7. Sizes and times (measured)

**Machine:** 8 vCPU, 20 GB RAM for Docker Desktop (WSL2) on Windows 11, with
the cache in the Docker volume. All runs are z10–15 JPEG q80 unless noted.

| run | area | zoom | tiles | file | data prep (cached downloads) | render (8 workers) |
|---|---|---|---|---|---|---|
| `sample-kasprowy` | 10×10 km, Kasprowy Wierch | 10–15 | 287 | 5.5 MB | ~1.5 min (osmium + ogr2ogr + terrain) | 23 s (start-up dominates) |
| `bench-tatras` | 36×33 km, Zakopane + Tatras | 10–15 | 2 692 | 43.9 MB | 1 min 55 s | 95 s = **28 tiles/s** (an earlier run: 34 tiles/s) |
| `sample-hel` | 16×17 km, Hel peninsula, mostly sea | 9–14 | 229 | 0.9 MB | 5 min (mostly the 937 MB water-polygon download) | 13 s |

Downloads on this line ran at about 1.5–6 MB/s, so the first run also
spends a few minutes downloading. Average tile sizes:
- mountains: about 14 kB at z15, 19 kB at z14, 22–26 kB at z12–13;
- sea or flat coast: about 3–4 kB.

**First full region: `pl-mountains` (z6–15, two boxes; Poland + Slovakia +
Czechia), same machine:**
- **File:** 101,373 tiles, **1,458 MB** in one file (under the 1.9 GiB split
  limit). Average tile size: 12 kB at z15, 17 kB at z14, 20–25 kB at z12–13.
- **Data prep:** 15 min. osmium extract and tags-filter over the three
  countries took about 11 min; ogr2ogr took about 3.5 min and produced 0.64 M
  points, 1.73 M lines, 4.24 M areas and 3,659 trail relations.
- **Render:** 19.5–28 min with 8 workers, about **61–87 tiles/s** (two runs).
  Peak memory was about 5 GB.
- **Downloads (first run only):** 3.4 GB of OSM extracts. These took 45+ min
  at the speeds seen here.

Rendering is **CPU-bound and scales with workers**. The other regions below
are **extrapolated** from the pl-mountains run. Tile counts come from
`--estimate`.

| region | tiles | estimated file | estimated render (8 workers) | estimated data prep |
|---|---|---|---|---|
| `pl-mountains` z6–15 | 101,373 | **measured 1.46 GB** | **measured 20–28 min** | measured 15 min |
| `pl-country` z5–13 | 68,137 (51 k at z13) | **0.9–1.4 GB** | **0.5–1.5 h** (each low-zoom tile draws a whole country of features) | 20–40 min (all of Poland without buildings) |
| `pl-baltic` z6–15 | 159,805 (≈60% sea) | **0.9–1.4 GB** | **35–60 min** | 15–25 min + 0.9 GB water polygons on first run |
| `pl-baltic` z6–14 (fallback) | 40,231 | 0.3–0.5 GB | 10–20 min | same |

Every step is resumable: if a run is interrupted, re-running redoes only the
steps whose output is missing or out of date. Partial outputs are written
under temporary names and only renamed into place after they validate (see
§11).

## 8. Licences and attribution

| source | licence | where the attribution goes |
|---|---|---|
| OpenStreetMap (Geofabrik extracts; osmdata.openstreetmap.de water polygons) | **ODbL 1.0**. Tiles are a "produced work": attribution is required. The underlying database is not redistributed. | "© OpenStreetMap contributors" in the MBTiles `attribution`, `catalog.json`, the app's map attribution, and the release notes |
| Copernicus DEM GLO-30 (AWS open data, `copernicus-dem-30m`) | ESA licence for the general public: free use, including commercial, with the required notice. Because we derive hillshade and contours from it, the "produced using" form applies. | "Relief produced using Copernicus WorldDEM-30 © DLR e.V. 2010-2014 and © Airbus Defence and Space GmbH 2014-2018 provided under COPERNICUS by the European Union and ESA; all rights reserved" |
| QGIS, GDAL, osmium | GPL/MIT. These are build tools only and are not distributed with the app. | — |

The exact strings are in `scripts/offline_maps/regions.json` (`defaults`).
They are copied into every file's metadata and into the catalogue.

The PC tooling never fetches tiles from `tile.openstreetmap.org`, OpenTopoMap
or commercial providers. Everything is rendered from raw open data. (The app
shows OSM and OpenTopoMap tiles only as online layers while the map is viewed,
cached (size-capped) and refreshed per HTTP headers; never downloaded in bulk — only the area around what you view is fetched ahead (a 4-tile ring at the viewed zoom, 2 one zoom lower, 1 below that, at all lower zooms; never higher zooms), a few per second.)

The in-app aerial photo download (section 6) uses the GUGiK orthophoto WMTS,
whose access constraints are "brak ograniczeń" (none). The Geoportal
regulations require citing the source: "Źródło: Geoportal.gov.pl (GUGiK)",
which is written into the file's metadata and shown on the map. All these
notices are also on the app's licences page (About → Open Source Licences), from
`lib/config/data_licences.dart`.

**Polish national data (GUGiK), option for v2.** Since 2020, GUGiK's open data
has been free for any use, including derived products. Credit it as
"Źródło: GUGiK". It is usable as **input** for this pipeline, but it is not a
tile download source: the TOPO WMTS service forbids harvesting. Two datasets
would help:
- **NMT** (1 m / 5 m DTM, from Geoportal "Pobierz dane" or WCS). It would give
  far better hillshade and contours than GLO-30, which is a 30 m surface model
  that includes trees.
- **BDOT10k** (per-county GML/GPKG) for land cover, water and roads.

To use them, download into the cache, add the grids to the DEM VRT (or the
layers to `style.py`), and add the credit to the attribution. This is not done
in v1 because the downloads are per sheet or county and need a scripted
fetcher. Copernicus + OSM is the accepted v1.

## 9. Add a new region / change the style

**To add a region:**
1. Add an entry to `scripts/offline_maps/regions.json` with these fields:
   - `id` (kebab-case, used in file names) and `name`;
   - `description`;
   - `bboxes`, one or more `[W,S,E,N]` boxes;
   - `minZoom` and `maxZoom`;
   - `extracts`: Geofabrik paths covering the boxes, for example
     `europe/germany/sachsen`. Use the smallest extract that covers the area;
     Geofabrik has sub-regions for most countries.
   - `sea` (true for coasts);
   - `contourInterval` (10 m in mountains, 20–50 m for overviews) and
     `demResolution` (30, or 60 for big low-zoom files);
   - optionally `"publish": false` for test areas.
2. Check the size with `make_region … --estimate`. At z15, 10 000 tiles are
   roughly 150 MB. Each extra zoom level multiplies the count by 4.
3. Generate a small `--bbox` sample of the area first and check it (section 3).
4. Generate, package and publish (sections 2–5).

`test/map_catalog_test.dart` checks that every region in `regions.json` forms a
valid catalogue entry. Run `flutter test test/map_catalog_test.dart` after
editing.

**To change the style:** edit `scripts/offline_maps/render/style.py`. Colours
are at the top, and zoom ranges are given per rule as `(symbol, zmin, zmax,
filter)`. Keep the luminance rule (see the module docstring), then re-run
`make_region` on `sample-kasprowy`, which takes about 30 s with everything
cached, and look at the mosaics. If you need another OSM tag, add it to
`render/osmconf.ini` (and to `TAG_FILTERS` in `make_region.py` if it is a new
kind of object). The vector step re-runs automatically because the ini file
is newer than the GeoPackage. Changes to the terrain processing need a bump
of `TERRAIN_VERSION`.

## 10. Design decision: why QGIS in Docker

This was a time-boxed spike that compared three pipelines.

| option | headless Win+Linux | quality | speed | maintainability | verdict |
|---|---|---|---|---|---|
| **QGIS 3.44 LTR (`qgis/qgis` image) + PyQGIS style + `native:tilesxyzmbtiles`** | yes (offscreen Qt) | Good cartography: hillshade blend, curved labels, label collision, trail colour bands | ~35 tiles/s on 8 workers (z10–15 mountains) | One image with QGIS, GDAL and osmium. The style is ~400 lines of Python and opens in QGIS desktop for tweaking. Writes MBTiles natively. | **chosen** |
| planetiler/tilemaker → vector tiles → headless MapLibre (tileserver-gl) render loop → MBTiles | yes | Very good, but the OpenMapTiles schema has no hiking route relations or sac_scale without a custom profile. Hillshade and contours need extra pipelines (terrain-RGB, contour tiles). The OpenMapTiles style/schema adds CC-BY attribution. | fast | Three images, a custom Java/Lua profile, a JSON style, and a render-loop script | rejected: more moving parts for the same output |
| Mapnik + osm2pgsql/PostGIS | yes | very good (osm-carto lineage) | fast | Needs a PostGIS database per run, and the carto CSS toolchain | rejected: heavy |

Known trade-offs of the chosen route:
- The image is about 2.6 GB.
- Each worker pays about 5–10 s of QGIS start-up, so tiny areas don't benefit
  from many workers.
- Labels are consistent within 4×4 metatiles. At metatile edges, a label can
  be repeated or dropped (rarely visible).

## 11. Troubleshooting

- **`unable to open database file` from QGIS.** QGIS turns on WAL mode for
  GeoPackages it opens, and inside Docker further connections then fail. The
  scripts turn this off with `qgis/walForSqlite3=false`, in `style.configure_qgis()`
  for every process. Keep that call if you write your own scripts.
- **The map shows only hillshade, contours and peaks (no roads, forests,
  water or trails).** This happened in the first `pl-mountains` run. The
  Poland, Slovakia and Czechia extracts were downloaded on different days, so
  they held different versions of the same border objects. `osmium merge`
  kept both versions, GDAL stopped with "Non increasing node id", and the
  error was swallowed. The pipeline now handles this:
  - It removes duplicate versions after merging (`osmium time-filter`) and
    checks that none remain.
  - It treats any `ERROR` from ogr2ogr as fatal.
  - It checks the feature count of every vector layer, including for cached
    files, before rendering. The run stops if `points`, `lines` or
    `multipolygons` is empty, or if contours or sea are empty when expected.
  - The log prints `layers: points …, lines …, multipolygons …,
    multilinestrings …`. Check it.
  - `style.py` also refuses to build the project when a style rule refers to a
    column the layer doesn't have. QGIS would silently treat such a column as
    NULL. This happened with `osmc:symbol`: OGR renames the column to
    `osmc_symbol`, and every Czech and Slovak trail was drawn in the fallback
    purple.
- **`attribution` shows `�` instead of `©`.** The stored value is valid UTF-8
  (`C2 A9`). The Windows console is decoding it in the wrong code page. Check
  with `SELECT hex(value) FROM metadata WHERE name='attribution'`.
- **Very slow on Windows.** Keep the cache in the Docker volume (the default),
  not in a bind-mounted folder.
- **Docker isn't running.** Start Docker Desktop. On Linux, add your user to
  the `docker` group.
- **Linux: output files owned by root.** The `.sh` scripts run the container
  with `--user $(id -u):$(id -g)`. With PowerShell 7 on Linux, `$IsLinux` does
  the same.
- **Geofabrik md5 mismatch.** The extract was updated while it was
  downloading. Re-run the command.
- **Out of memory.** Lower `--threads`.
