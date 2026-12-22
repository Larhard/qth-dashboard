# Map feature — plan (overlord run 1, 2026-12-19)

## Decisions (user)
- **Phone (Android): fully offline.** A small world basemap is bundled in the APK
  (Natural Earth, public domain: coastlines, land/lakes, country borders, rivers),
  drawn as vectors with Palette colours (so night mode is pure red). Optionally the
  user imports a detailed **raster MBTiles** file they obtained themselves
  (Settings → "Import offline map"); shown under our overlays, recoloured with a
  ColorFilter in night mode.
- **Phone network (user, 2026-12-19, supersedes "no network for the map"):** the phone
  must be USABLE offline, but MAY use online maps when connected (OSM / OpenTopoMap
  viewing, bundled basemap underneath so gaps still show land). No bulk/prefetch of
  OSM tiles. Preferred: download offline maps FROM THE APP (slice S6, after research),
  plus a PC procedure/scripts to produce and import MBTiles.
- **PC: Flutter web app** ("planner") that must work on Windows and Linux browsers.
  Online allowed: OpenStreetMap standard raster tiles and OpenTopoMap (interactive
  viewing only — no prefetch/bulk download; visible attribution). Reference data =
  the bundled lists as of the build (most program sites block browser CORS), so
  no in-app reference update on web. Static build, servable from anywhere.

- **The map is for PLANNING across many POIs** (user, 2026-12-19): several categories
  visible at once (multi-select, persisted), individual dots as early as possible —
  clusters only where genuinely dense. Not a "locate one POI" view.

## Research conclusions (verified by researchers)
- Map widget: **flutter_map 8.4.0** (Android, Windows, Linux, web; BSD-3; pure Dart).
- Raster MBTiles: **flutter_map_mbtiles 1.1.0** (MIT; needs Flutter ≥3.44 — installed
  is 3.44.0; not on web, which is fine: phone only). Must be imported only from
  phone code so the web build doesn't pull sqlite.
- Vector tile renderers for flutter_map (vector_map_tiles) are DISCONTINUED — don't use.
- 100k+ POIs: never one widget per POI. Viewport query + grid clustering at low zoom,
  drawn by one custom painter/layer.
- Web: `dart:io` must not be in the planner's import graph (reference_service,
  ref_updater, waypoints_screen use it); `flutter_compass` and Android
  MethodChannels must not be imported either. `compute()` runs on the main thread
  on web.
- OSM tile policy: no offline/bulk use; attribution "© OpenStreetMap contributors"
  visible; browsers send Referer automatically.

## Architecture
```
lib/refdata/ref_table.dart      + inBounds(viewport) query (pure Dart)
lib/refdata/poi_cluster.dart    NEW grid clustering of points for a zoom/viewport (pure Dart)
lib/refdata/basemap.dart        NEW compact basemap codec + decoder (pure Dart)
tool/fetch_basemap.dart         NEW build tool: Natural Earth GeoJSON → assets/basemap/*.bin
assets/basemap/                 NEW bundled basemap (target ≤ 5 MB total)
lib/map/                        NEW shared map UI (Flutter, web-safe — no dart:io, no channels)
  qth_map.dart                  QthMap widget: flutter_map + layers, Palette-aware
  basemap_layer.dart            draws the bundled basemap (polygons/polylines, LOD by zoom)
  poi_layer.dart                clustered POIs (one painter), tap → hit
  nav_layers.dart               position+heading, waypoints, active target line, MOB, anchor circle
  map_tiles.dart                tile-source description (none / mbtiles via injected provider / online)
lib/screens/map_screen.dart     NEW phone map screen (opened from Waypoints ⋮ menu)
lib/services/offline_map_service.dart  NEW phone: import/remove MBTiles (copy to app support dir)
lib/main_planner.dart           NEW web entry point → PlannerApp
lib/planner/                    NEW planner screens (map + waypoint panel + GPX open/save)
web/                            NEW (flutter create --platforms=web)
scripts/build_web.ps1|.sh       NEW build + local serve instructions
```

## Slices (implementers) and order
1. **S1 POI spatial query + clustering** (pure Dart) — ref_table.dart, poi_cluster.dart, tests.
2. **S2 Basemap data** — tool/fetch_basemap.dart, lib/refdata/basemap.dart, assets/basemap/, pubspec asset entry, tests. (parallel with S1)
3. **S3 Shared map widget** — lib/map/*, Palette map roles (+palette test), pubspec deps (flutter_map, latlong2, flutter_map_mbtiles), tests. Uses S1/S2 APIs.
4. **S4 Phone integration** — map_screen.dart, offline_map_service.dart, Waypoints menu entry, Settings import entry, Android file-picker reuse. (parallel with S5)
5. **S5 Web planner** — web/, main_planner.dart, lib/planner/*, web-safe split of reference_service (conditional import), GPX via browser file open/download, build scripts.
6. Docs (README, CONSTITUTION module tree + network policy + licences in main.dart LicenseRegistry).

## Interaction rules
- Phone map: tap POI/waypoint → bottom sheet (existing detail sheets) with "Navigate here"
  (WaypointService.navigateTo). Long-press empty map → add waypoint (dialog). Follow-me
  toggle. No continuous animations; redraw only on GPS fix / gesture.
- Day/night from the existing setting; night = pure red everywhere including tiles.
- Attribution always visible when tiles/data need it.

## S2 delivered (API + notes for S3)
- `package:qth_dashboard/refdata/basemap.dart`: `Basemap.decode(Uint8List)`, `Basemap.merge`,
  `basemap.layersFor(zoom)` (sorted by `Basemap.drawOrder`: land, lake, river, coastline, border),
  `layer.featuresIn(BasemapBounds(w,s,e,n), zoom)`; `BasemapFeature{west,south,east,north,minZoom,coords(Float32 lon,lat interleaved),partStarts, part(i)}`;
  polygon kinds: part 0 outer ring, others holes; `parseBasemapManifest(json)`.
- Assets: assets/basemap/world_110m.bin (z<4, 59 KB), world_50m.bin (z4–7, 635 KB), world_10m.bin (z≥7, 4.26 MB) + manifest.json.
- Fill land/lake polygons WITHOUT outline (50m/10m are grid-clipped → outlines show cut lines); draw shores from the `coastline` layer.
- Load world_10m.bin lazily on first zoom ≥ 7, off the UI thread on Android (~75 ms native decode, ~9 MB Float32).
- Call featuresIn on viewport change, not per frame; cache LatLng conversions per feature.

## S1 delivered (API + notes for S3)
- `RefTable.indicesInBounds(south, west, north, east, {limit = 5000})` (antimeridian: west > east; unwrapped lons OK).
- `package:qth_dashboard/refdata/poi_cluster.dart`: `ClusterIndex(Float64List lats, Float64List lons)` (keeps arrays; build ~50 ms native SOTA — build once per table, off the UI thread on phones);
  `query({south, west, north, east, zoom, cellPx = 48}) → List<PointCluster>`; `PointCluster{lat, lon, count, index, isSingle}`; `ClusterIndex.levelFor(zoom)`.
- Pass the REAL visible bounds (whole-world box at high zoom = tens of thousands of clusters). Tap single → `table.row(index)`; tap cluster → zoom in ~2 levels on it.
- Cities: convert city lists to Float64List arrays and use the same ClusterIndex.

## S3 delivered — see lib/map/*.dart doc comments for the API
- `QthMap(dayMode, controller, initialCenter, initialZoom, tiles: NoTiles|OnlineTiles.osm/openTopoMap|ProviderTiles(provider, attribution), showBasemap, poiSources: [RefPoiSource(cat, table) | CityPoiSource(cat, cities)], nav: NavOverlay(position, headingDeg, accuracyM, waypoints, target, anchor: AnchorCircle(center, radiusM)), onTapPoi(PoiHit), onTapWaypoint(Waypoint), onLongPress(LatLng), onTapCluster, onPositionChanged(camera, hasGesture), children)`.
- flutter_map disposes an injected tile provider when the map goes away → create the MBTiles provider once per map screen.
- POI sources are cheap; equal when wrapping the same object (reuse table / list instances).
- Overlord added `CityService.instance.allForMode(CityMode)` → stable flat `List<City>` (web-safe).
- `web/` exists (flutter create --platforms=web). Deps already in pubspec: flutter_map, latlong2, flutter_map_mbtiles (phone-only imports!), file_selector.

## S4 / S5 file ownership (they run in parallel — do not touch the other's files)
- S4 (phone): lib/screens/map_screen.dart, lib/services/offline_map_service.dart, lib/screens/waypoints_screen.dart (menu entry only), lib/screens/settings_screen.dart (offline-map section), android/** if needed, test/map_screen_*/offline_map_* tests.
- S5 (web): web/**, lib/main_planner.dart, lib/planner/**, lib/services/reference_service.dart internals + new conditional-import storage files (public API unchanged!), scripts/build_web.*, test/planner_* tests.
- Nobody edits pubspec.yaml, lib/map/**, palette, tuning (except new constants in their own section — coordinate: S4 may append to tuning.dart `MapTuning`? NO: put new constants in a new class at the END of tuning.dart: S4 → `PhoneMapTuning`, S5 → `PlannerTuning`).

## Offline-map downloads (user, 2026-12-19)
- Phone downloads offline maps three ways: (1) **catalogue** of region files we generate and host on
  GitHub Releases of Larhard/qth-dashboard, (2) **download from any .mbtiles link**, (3) **Polish national
  open-data maps** (GUGiK Geoportal) IF their terms allow offline/bulk use (researcher verifying).
  Plus the manual import from S4. Downloads only on explicit tap; resumable (HTTP Range); SHA-256 verified.
- First published regions: Polish mountains incl. Tatras (Tatras, Beskids, Sudetes, z≤15),
  whole Poland (z≤13), Baltic coast (Polish coast + Gdańsk Bay, z≤15 or ≤14 if too big).
- Research: no free provider allows in-app bulk tile download (OSM forbids; OpenTopoMap/MapTiler/
  Thunderforest/Esri not on free terms). FMTC is GPL-3 → rejected (app is MIT). GitHub Releases:
  < 2 GiB per asset (split bigger files into parts), no bandwidth cap stated.
- PC tooling runs QGIS/GDAL (or a MapLibre renderer) in **Docker** (installed here; QGIS/GDAL are not)
  so the same scripts work on Windows and Linux.

### Catalogue contract (S6 app ⇄ S7 tooling) — `catalog.json`, format version 1
Hosted as a release asset under the fixed tag `offline-maps`:
`https://github.com/Larhard/qth-dashboard/releases/download/offline-maps/catalog.json`
(URL is a tunable; the app also accepts a custom catalogue URL in settings).
```json
{
  "format": 1,
  "generated": "2026-12-20",
  "regions": [{
    "id": "pl-mountains",
    "name": "Polish mountains (Tatras, Beskids, Sudetes)",
    "description": "Topographic, zoom 6–15",
    "bounds": [14.8, 49.0, 23.0, 51.0],          // west, south, east, north (EPSG:4326)
    "minZoom": 6, "maxZoom": 15,
    "format": "jpg",                              // raster MBTiles tile format
    "attribution": "© OpenStreetMap contributors · DEM: …",
    "license": "Map data ODbL 1.0 (OpenStreetMap)…",
    "updated": "2026-12-20",
    "bytes": 812345678,                           // total of all parts
    "sha256": "…",                                // of the reassembled .mbtiles
    "parts": [ { "url": "https://…/pl-mountains.mbtiles.part1", "bytes": 2000000000, "sha256": "…" } ]
  }]
}
```
- A single-file region has one part whose url is the .mbtiles itself. Parts are concatenated in order.
- Unknown fields are ignored; unknown `format` major version → app shows "update the app".

### Polish national maps — verified 2026-12-19
- GUGiK TOPO / G2_MOBILE_500 WMTS: AccessConstraints exclude automatic downloading/collecting of images
  ("harvesting") → NO in-app downloader (also EPSG:2180/4326 only). Usable data (BDOT10k, NMT) only as
  INPUT to our PC rendering (derived products allowed).
- GUGiK **orthophoto** WMTS `https://mapy.geoportal.gov.pl/wss/service/PZGIK/ORTO/WMTS/StandardResolution`:
  AccessConstraints "brak ograniczeń", EPSG:3857 matrix (levels 0–19), JPEG; site Regulamin silent on
  automated access, only requires citing the source. → S6 offers it as (a) an online layer on phone + web
  ("Poland – aerial photo (GUGiK)") and (b) an in-app offline download for SMALL areas only: cap the
  request (tunable, e.g. ≤ 30k tiles, max zoom 17), 2 parallel requests, unique User-Agent, polite delay,
  resumable, into raster MBTiles. Attribution: "Źródło: Geoportal.gov.pl (GUGiK)".
  The implementer must read the WMTS GetCapabilities to get the exact layer id, TileMatrixSet id and
  KVP/REST URL template for the 3857 matrix (it is WMTS, not plain XYZ — map z/x/y to TileMatrix/TileRow/TileCol).
- Suggest to the user (not required by the terms): notify GUGiK (sigservicedesk@geoportal.gov.pl) before shipping.

## POI details on the map (user, 2026-12-19) — slice S8
- Tapping a POI on the map (phone AND web) shows the SAME help as the Android detail sheet (points,
  activation zone, QSOs needed, rules, program site) — reuse `RefDetailSheet` / `CityDetailSheet`, never a copy.
- Plus a "Reference page" button: the program's page for THAT reference (`lib/refdata/ref_links.dart`,
  patterns verified by fetching examples; null when no ref-addressable page exists).
- Sheets must compile for web (no `geo:` on web → OSM link).

## Start position (user, 2026-12-19)
- Web planner: reopening restores the previous map centre + zoom (persisted on camera settle, not per frame).
- Phone: map opens centred on the CURRENT location (follow-me on, ~z13); no fix yet → last known
  position, re-centre on first fix unless the user panned; no position at all → last camera/default.

## Activated POIs (user, 2026-12-19) — slice S9 (+ wiring after S4/S5/S8)
- Users mark POIs as activated; a switch shows **All** or **Not activated only**. On phone AND web.
- Persistent: GetStorage (phone storage; localStorage per browser on web — no database).
- Contract (web-safe service, `lib/services/activation_service.dart`):
  `ActivationService.instance` · `bool isActivated(PoiCategory c, String ref)` ·
  `Future<void> setActivated(PoiCategory c, String ref, bool on)` · `Set<String> refsFor(PoiCategory c)` ·
  `bool get hideActivated` / `Future<void> setHideActivated(bool)` (persisted) ·
  `ValueListenable<int> revision` (bumps on any change). Storage key `activated_refs` = list of "<categoryId>|<ref>".
- Map: activated POIs drawn distinctly when shown (e.g. hollow dot / check mark, same category colour);
  when hidden they are excluded from clusters and counts (not just undrawn).
- Phase 2 (after S4/S5/S8 land): "Mark as activated" toggle in RefDetailSheet; the All / Not-activated
  switch on the phone map screen, the Nearby POI list, and the web planner.
- Follow-ups to offer: import activations from program logs (e.g. SOTA/POTA CSV exports); export/import
  the activated list to move it between phone and browser.

### Activation dates, age filter, import/export (user, 2026-12-19) — supersedes the flag-only contract above
- Store all activation DATES per ref (local yyyy-mm-dd); last = max. Detail sheet: "Last activated: <date> (<n> ago)",
  "Mark activated" (today, editable date), short history with remove.
- Filter (one "Show" selector, not a slider — mixes calendar-year and rolling windows):
  All · Never activated · Not this calendar year · Not in last 3 months · Not in last year · Not in last 2 years.
  Persisted. Hidden POIs excluded from clusters/counts. In All mode: ring = activated ≤12 months, faded ring = older.
- Pure-Dart core `lib/models/activation_log.dart` (dates, filter, JSON v1
  `{"format":1,"activations":[{"program","ref","dates":[...]}]}`).
- **S10 import/export** (after S4/S5 land; phone + web): export/import JSON (merge, never delete on import);
  import program logs (SOTA activator CSV, POTA activations export, WWFF/GMA if feasible — formats to be verified
  by a researcher from real samples/docs); preview "N activations for M references, K unknown refs" before applying.
- Import research (2026-12-19): no program's export columns could be verified. Build **ADIF import first**
  (activator side only): MY_SOTA_REF→SOTA, MY_POTA_REF / MY_SIG=POTA+MY_SIG_INFO→POTA (comma two-fers, strip
  "@US-CA"), MY_WWFF_REF / MY_SIG=WWFF→WWFF, MY_IOTA→IOTA, other MY_SIG/MY_SIG_INFO generic; date = QSO_DATE
  (UTC, YYYYMMDD, stated in preview); drop future dates; never use SIG/SIG_INFO/SOTA_REF/POTA_REF (other station).
  Tolerant header-sniffing CSV readers for SOTA activator log and POTA stats CSV ONLY after a real sample file
  is provided (POTA stats may have counts but no dates → "activated, date unknown" or user picks a date).

## New requests (user, 2026-12-20) — after fix slices F2/F4 land
### Favourites (slice S11)
- Mark any program POI as favourite (no date). Filter: a separate "★ Favourites only" toggle next to the
  "Show: …" activation filter (they combine: e.g. favourites not activated this year). Phone map, Nearby, planner.
- Map: favourites drawn with a star/marker distinct from the activation ring; hidden POIs excluded from clusters (reuse the activation filtering path).
- Stored with activations (same per-device store), included in the JSON backup/export (format bump, backward compatible).
### Notes (slice S11)
- Free-text note per POI (program refs + cities/ports + playgrounds), edited in the detail sheet; shown in sheet;
  notes indicator on the map optional; searchable in the planner search; included in backup JSON.
### Playgrounds (research first, then slice S12)
- New POI category "Playgrounds" (OSM leisure=playground) to find one near you, ideally inside an activation zone.
- Detail sheet of a program POI: "Playgrounds within the activation zone / nearby: n (nearest X m)".
- Open: data size/coverage/delivery (bundled vs downloadable pack vs on-demand) — researcher.
- Playground research (2026-12-20): OSM leisure=playground; Poland 45,076 (Overpass), only 2.8% named,
  11.6% access=private/no/customers; world ~1.03 M (79% areas → point-on-surface). Poland TSV ≈1–2 MB
  (gz ≈1 MB); Europe est. 14–30 MB. Pipeline: osmium tags-filter nwr/leisure=playground → export with
  ST_PointOnSurface → TSV (lat, lon, flags, optional name/access/ages/fee/wheelchair), in our Docker image.
  ODbL: TSV likely a derivative database → publish it under ODbL (share-alike), credit "© OpenStreetMap contributors".
  Overpass public instances discourage app backends (fair use ~10k req/day); CORS * works. Labels: "Playground"
  + distance (+ age hints), name only if tagged. "Within X m" wording (no vertical zone logic).
- **User decisions (2026-12-20):** playgrounds for **all of Europe built in** (APK + web planner; accept
  ~+14–30 MB, keep it compact); **private hidden by default with a toggle** (shown marked "restricted");
  **online fallback button** "Find playgrounds around me online" (Overpass, explicit tap, small bbox,
  unique User-Agent, no retry loops, results cached locally, friendly error when busy).
  Build-time extraction: no single download > 5 GB without asking the user (europe-latest.osm.pbf is ~30 GB);
  prefer per-country Overpass `out center` queries with polite pacing in a tool (like tool/fetch_refs.dart)
  or per-country Geofabrik extracts via osmium in Docker — implementer measures and chooses.
- **User (2026-12-20): worldwide playgrounds must also be deliverable** → rest of the world as downloadable
  POI packs (≤ ~10–15 MB each; continents or large countries) via the offline-map catalogue (new entry kind
  "poi", same parts/sha256/resume pipeline); bundled Europe + installed packs merged for the category.
  S12a: tool + pack format + catalogue kind + loading API; S12b: download UI + map/sheet/filters + online button.
  Building the whole world is a long polite-paced background job; publishing needs the user's OK.

## Self-hosting (user, 2026-12-20) — slice H1
- User has a VPS: nginx serves the web planner (/) and the pack store (/maps/: catalog.json + map/POI pack parts,
  Range, CORS *, no-cache catalog, immutable versioned parts). deploy/ scripts (ssh/scp/rsync, no stored creds).
- Catalogue URL: user-editable in the app (exists); default becomes a build-time `--dart-define QTH_CATALOG_URL`
  (fallback: GitHub Releases URL). Relative part URLs (relative to catalog.json) wanted so pack sets can be mirrored.
- **Updates for POI data (decided 2026-12-20):** packs + catalogue entries carry `updated`/version (also inside the file);
  bundled Europe = baseline refreshed by release scripts; a newer installed pack for the same coverage replaces the
  bundled table; update check only when the user refreshes the catalogue → "Update available (date)" → verified,
  resumable, atomic replace; online-fallback cache shows age, expires for display after ~90 days; build tool does
  incremental per-country refresh (one command, suggested quarterly). Ham references keep their existing in-app
  "Update" (per-program sources, explicit tap).
- **Refresh on VPS cron (user, 2026-12-20):** POI pack refresh = deterministic (byte-identical output for same data;
  data date from source, no wall-clock), headless, idempotent, lock file, exit codes, plain Dart (no Flutter) or Docker;
  atomic catalog.json publish, previous versions kept N days. deploy/: systemd timer + cron line (H1).
  Offline map renders stay a PC job by default (heavy); optional VPS instructions if ≥ 8 GB RAM.
- **VPS limits (user, 2026-12-20):** 4 GB RAM, ≤ 10 GB disk, shared with other services. → Mixed hosting: VPS serves
  planner + catalogue + POI packs; offline map files default to GitHub Releases (absolute URLs). Renders PC-only.
  Refresh capped (MemoryMax 768M, CPUQuota 50%), plain Dart runner, disk budget + min-free checks, bounded retention.
- **Settings → Playgrounds → Update (S13, 2026-12-20):** explicit tap fetches the catalogue; updates only the built-in pack id (playground-europe) and installed packs via the existing POI download path; other regions from Offline maps → POI packs.
- **VPS layout (user, 2026-12-20):** root directory is ONE setting (default `/home/qth`, user `qth`; e.g. `/var/www/qth` must be a one-variable change — convention there is one user/home per project). Everything under the root (web, releases, maps, deploy helper, refresh clone). Slice H2 adapts deploy/ + docs.
- **Worldwide playgrounds on the web (user, 2026-12-20):** the planner must show all packs, not only Europe. S14: packs copied into the web build as static files (not APK assets), loaded lazily per viewport when the playground layer is on.
- **SUPERSEDES the two entries above (user, 2026-12-20):** ALL playgrounds built in, phone and web: bundled asset = whole world (pack id `playground-world`, ~1.03 M rows, est. APK +14 MB total, ~63 MB RAM when on). Catalogue update channel = `playground-world` pack; regional packs optional. Installed `playground-europe` from older versions is superseded.
- **Three-level POI rating (user, 2026-12-20):** default / favourite / avoid (verified not attractive or accessible). Filter modes All / Default (hides avoided; the default) / Favourites, replacing "favourites only". S15.
- **Activation zone on selection (user, 2026-12-20):** radius programs → circle (rule.zoneMeters); summit programs (vertical) → precomputed 25 m zone polygons from Copernicus GLO-30, built into app + web (S16b data/tool, S16a drawing after S15); parks (POTA/WWFF) → boundary fetched from OSM on tap when online, nothing offline. Worldwide summit run needs the user's OK after the Poland proof (download volume).
- **Pinned zones + common area (user, 2026-12-21), S17:** "Pin zone" in POI sheet keeps zones after closing (persisted, phone+web); zones bar (list/remove/hide/clear); with ≥2 pinned, the intersection is drawn with area, distance, navigate; "Find overlapping" lists nearby refs whose zones overlap (offline circles+summits, parks online on tap).
- **Park zones precomputed (user, 2026-12-21):** public Overpass unreliable (502/504, 2 days) → POTA/WWFF/insideArea boundaries precomputed on the PC from OSM (tag match, then name match), served per park from the VPS (phone + web) and as downloadable region packs (Offline maps) for offline phone use; live Overpass only as last resort (longer timeouts, mail.ru mirror). S18a data/tool (running), S18b app/VPS/packs after S17.
- **Program guides (user, 2026-12-21), S19:** per-program activator/chaser CHECKLIST (before / on site / proof / after / chaser / logging / links), short sourced items with verified flag + checked date, as a data file (not code). Opened by tapping the rule summary in the POI sheet (no clutter); research by 3 researchers running; UI after S17.
- **Bandplan reference (user, 2026-12-22), S21:** quick configurable bandplan on phone + web from calendar_generator/pocketcal data (IARU R1 HF+VHF, PL licence categories), translated to English; config: licence preset (PL kat1/kat3/custom), available bands, supported modes; frequency lookup; EMCOM highlighted.
- **Web: faster reload + offline web app (user, 2026-12-22), S22:** phase 1 measuring (cold/reload, per phase); then cache prepared POI tables client-side + "Make available offline" (own service worker, versioned, explicit download with size/progress; no bulk tile caching).
- **Queue offline map downloads (user, 2026-12-22), S23:** persisted FIFO, sequential, retry/remove, duplicates, free-space warning.
- **Battery review (user, 2026-12-22):** dashboard battery must not increase vs 5362da8 (pre-POI); reviewer running.
- **In-zone indicator (user, 2026-12-22), S24 (after S21):** show when the current position is inside the activation zone of a pinned zone or the dashboard's current POI (dashboard marker + map), point-in-polygon per fix, cheap, no notifications spam.
