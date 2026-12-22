# Map — estimated activation zone of a selected POI

When a program POI is selected (its detail sheet is open on the phone map, or
it is selected in the web planner), the map draws its **estimated activation
zone**: a translucent fill and an outline in the category colour (night mode:
pure red, alpha only), above the tiles and under the POI markers. It goes away
when the sheet closes / the selection clears. The detail sheet says what is
drawn in an "On the map" row next to the zone rule.

| Rule (`lib/refdata/activation_rules.dart`) | Drawn | Source / label |
|---|---|---|
| `ZoneKind.radius`, measured from the point (BOTA, TOTA, WCA, MOTA, SiOTA, ARLHS, ZLOTA huts) | circle of `zoneMeters` | exact; "N m around the point" |
| `ZoneKind.radius`, not from the point (LLOTA, ZLOTA lakes: "from the water's edge") | nothing | we have no shoreline; a circle would be wrong |
| `ZoneKind.vertical` (SOTA, GMA, HEMA) | bundled precomputed polygon (`assets/zones/`, see [summit-zones.md](summit-zones.md)) | "from elevation data, approximate (±30 m)"; + "zone extends beyond the drawn area" (capped), "listed position may be off" (summit at search edge). No zone bundled → nothing drawn, the text rule stays. |
| `ZoneKind.insideArea` (POTA, WWFF, ZLOTA parks) | park boundary from OpenStreetMap, online | "OSM boundary" ("(saved)" from the phone cache); offline / busy / not found → a short "Boundary unavailable — …" line, no dialog |
| `ZoneKind.onIsland`, `unknown` | nothing | — |

## Park boundaries (online)

`lib/map/park_boundary.dart` (pure Dart: query, parser, matching,
simplification) + `lib/services/activation_zone_service.dart`
(`ParkBoundaryOnline`: request + caches).

- **When:** only when the user selects a park POI. Never on a timer or in the
  background. On the phone a one-shot connectivity check comes first; when
  offline no request is made.
- **Request:** one Overpass query (`[timeout:15]`, client wait 20 s) to the
  playground lookup's endpoints (`PlaygroundTuning.overpassEndpoints`; the
  second only if the first fails, no retries), with the app's User-Agent on
  the phone. It asks for protected areas / parks (`boundary=protected_area|national_park`,
  `leisure=nature_reserve|park`) containing the point (`is_in`) or within
  1 km, and — for POTA / WWFF — everything tagged
  `communication:amateur_radio:pota` / `communication:amateur_radio:wwff`
  with the reference within 30 km (the only such keys in use per taginfo,
  2026-12), with full geometry.
- **Matching:** elements tagged with the reference (all of them); else one
  element whose name (`name`, `name:en`, `official_name`, …) matches the
  reference name and contains the point; else the nearest such element within
  1 km. Several containing matches = ambiguous → nothing drawn.
- **Geometry:** multipolygon relations are assembled from outer/inner member
  ways (holes drawn as holes); Douglas–Peucker at 10 m, coarser until ≤ 3000
  points. Answers over 100 kB are parsed in a background isolate on the phone.
- **Caches:** in memory for the session (found and not found; failures are
  retried on the next selection); on the phone also a GetStorage container
  `park_boundaries` (30 most recent boundaries, 180 days, then re-fetched when
  online, the old one kept on failure), so a park looked up at home shows its
  outline offline in the field. The web planner caches in memory only.
- Licence: OSM data (ODbL); the map's attribution line shows
  "© OpenStreetMap contributors" while a park boundary is drawn.

Tunables: `ZoneTuning` in `lib/config/tuning.dart`.

## Pinned zones and their common area (phone map and web planner)

A reference's detail sheet (phone map) / details (planner) has **Pin zone**
and **Find overlapping** under the zone rule (`lib/widgets/pinned_zones_ui.dart`).

- **Pin zone** keeps the zone on the map after the sheet closes. Only for
  references whose rule gives a drawable zone (see the table above); otherwise
  the button is replaced by the reason ("No zone shape — measured from the
  water's edge", "… the zone is the island", …). A summit without bundled zone
  data cannot be pinned. At most **12** zones (`ZoneTuning.maxPinned`); at the
  cap the button is disabled with a note. A pinned POI gets a ring around its
  marker; the selected POI's zone is not drawn a second time when it is pinned.
- **Persistence:** GetStorage key `pinned_zones` (phone: app storage; web:
  localStorage) — category, code, name, position per pin, so a zone reloads
  without a table scan; `pinned_zones_visible` for hide / show all. Zones load
  when a map opens: circles at once, summits from the bundled chunks, parks
  from the saved boundaries. **The phone makes no request by itself:** a pinned
  park without a saved boundary is listed as "Boundary unavailable — not saved
  on this device" (not drawn) with a **Retry** (a tap: may go online). The web
  planner looks boundaries up online on reload.
- **Zones bar** (over the map, top left; one line, the text ellipsizes):
  pin count, the common area or state, hide / show all, centre. Tap → the list:
  the common area (phone: **Navigate to common area** — the same flow as
  "Navigate here", to a point inside its largest part; both: **Show on map**),
  each pin (tap: show it; unpin; Retry), Hide / Show all, **Clear all**
  (confirmed).
- **Common area:** with two or more zones shown, their intersection is drawn
  on top of the zones (stronger fill and outline, `Palette.mapZoneCommon`;
  night: pure red) and the bar says "Common area ≈ 0.42 km² (estimated) ·
  1.2 km from you" (phone: distance from the GPS fix, 0 → "you are inside";
  the planner has no own position and omits it). "(estimated)" whenever a
  summit or park zone is involved. No overlap: "These zones don't overlap ·
  gap ≈ 120 m" (gap only for exactly two zones). Pins whose zone is
  unavailable are left out and the list says so.
- **Find overlapping** (on the tap only): the references of the categories
  loaded on the map whose point lies within 5 km of the zone's bounding box
  (grid lookup, no table scan; nearest 60), checked against the zone —
  circles and bundled summit zones offline; parks from saved boundaries, and
  only when online up to 3 nearest parks are looked up (one Overpass request
  each, cached). Results: program, code, name, "Overlaps" / "Overlaps
  (estimated)", distance, one-tap pin; parks that could not be checked are
  listed as "not checked".

### Geometry (`lib/map/zone_geometry.dart`)

Pure Dart (web-safe, runs in an isolate). Own implementation — the pub.dev
packages were a heavy full JTS port (dart_jts), unmaintained polybool ports,
or FFI (Clipper, not web-safe), and only intersection is needed. Zones are
projected into a local metric plane (equirectangular around the zones' common
box, longitudes unwrapped — the ±180° meridian works), snapped to 1 mm, all
edges noded against the other operand (crossings, T-junctions, collinear
overlaps), and an edge is kept iff the point just left of it is inside both
zones (non-zero winding) and the point just right is not. That one rule
handles holes, multipart parks (overlapping parts are merged first),
identical and touching zones; the kept edges are linked into rings, slivers
under 1 m² dropped. N zones are intersected one after another.

Performance (PC, JIT; `test/zone_geometry_test.dart`): 3000-point park ∩
circle ≈ 4 ms, park ∩ summit ∩ 2 circles ≈ 8 ms, park(3000) ∩ park(3000) ≈
18 ms; a pathological zig-zag 3000 ∩ 3000 ≈ 220 ms. On the phone shapes over
800 points are intersected in a background isolate (`ZoneTuning.backgroundPoints`);
the common area is recomputed only when the set of shown zones changes (once
after a reload, not per zone).

## In the activation zone (phone dashboard + map, S24)

"You are in the zone" for the **dashboard POI** (the nearest reference shown on
the dashboard) and the **pinned zones**.

- **Evaluation** (`lib/map/in_zone.dart`, pure Dart; wired by
  `lib/services/in_zone_service.dart`): on each foreground GPS fix only (screen
  on; no timers, nothing while the screen is off). Each zone is prepared once
  (local metric projection around its bounding box, longitudes unwrapped, so
  ±180° works); a fix costs a bounding-box check and, near the zone, one pass
  over its vertices: even-odd point-in-polygon (holes, multipart parks) +
  distance to the nearest boundary segment; circles exactly (great-circle
  distance). Summit zones: the precomputed horizontal polygon only — the GPS
  altitude never blocks anything. Measured (PC, JIT, `test/in_zone_test.dart`):
  ≈ 40 µs per fix for 12 zones including a 1000-vertex park.
- **Offline only:** circles, bundled summit zones and park boundaries saved
  earlier (`parkCacheOnly`) — the dashboard never makes a request. A zone not on
  the device (e.g. a park never looked up) shows nothing.
- **Status:** IN ZONE / EDGE (within max(accuracy, 25 m) of the boundary) /
  nothing; a status changes back only after 5 m more. **Entered** (for the
  alert) once inside by ≥ the fix's accuracy (at least 5 m), **left** once
  outside by ≥ accuracy + 10 m, so jitter at the edge does not flap. A zone
  you are already in when it appears (app start, pinned, becomes the
  dashboard POI) is not "entered". Tunables: `InZoneTuning`.
- **Dashboard:** one small badge in the POI section's first row, next to the
  code (no extra row; it scales down when the row is tight): filled
  "IN ZONE" / outlined "EDGE" for the dashboard POI; otherwise a pin icon +
  the code of a pinned zone you are in ("SP/BZ-001 +1" for more); both:
  "IN ZONE" + pin "+N". Category colour (night: pure red). Tap: the
  reference's details (like ⓘ). The dashboard rebuilds only when a status
  changes, not per fix.
- **Map:** the zone(s) you are in are drawn on top with a thicker outline and
  a light fill (`Palette.mapZoneInside`; night: pure red) — a pinned zone
  while pins are shown, the dashboard POI's zone always.
- **Entry alert** (Settings › Amateur radio › "Activation-zone alert", default
  **off**): a light haptic + a short SnackBar ("In activation zone: SP/BZ-001")
  on the dashboard, only while it is in front. No Android notification, no
  background service.

## Search (phone map and web planner)

One pure-Dart search, `lib/refdata/poi_search.dart` (web-safe; the planner's
`lib/planner/planner_search.dart` re-exports it, `plannerSearch` = `poiSearch`).

- **What:** reference code (exact, then prefix), name (prefix, then
  substring; accent-insensitive), the user's notes (snippet in the result),
  decimal / DDM / DMS coordinates and 2–8 character Maidenhead locators.
  Over the categories **shown and loaded** on the map: the unfiltered tables —
  the Show (activation) and rating chips do not hide results; restricted
  playgrounds only with the "Private" toggle on; playgrounds by name only.
  At most 30 results, ranked; a single result opens at once.
- **When:** on Enter / the keyboard's Search action only, never per
  keystroke. Fully offline.
- **Cost:** the first search over a table builds its search keys (cached on the
  table, freed with it); the phone map runs both the key build and the scan in
  ~8 ms slices (`poiSearchSliced`), showing "Searching…", so frames keep
  coming. Measured on the build PC (debug VM, `test/map_search_bench_test.dart`,
  bench tag): playground table (1.03 M rows → 96 k named keys) 0.2–0.3 s to
  build, SOTA (172 k) ~0.1 s, POTA (99 k) ~0.2 s; with all three shown a cold
  first search ≈ 0.7 s in ~80 slices, later searches ≈ 90 ms in ~11 slices of
  ≤ 8 ms (key-build slices occasionally 16–27 ms: GC / JIT).
- **Phone UI** (`lib/screens/map_screen.dart`, `lib/widgets/map_search_panel.dart`):
  search icon in the map's app bar → the field replaces the title, keyboard up.
  Results under the app bar: kind icon, title, program · coordinates (or the
  note snippet), distance from the GPS fix when there is one (shown only; the
  order is the shared ranking, as on the web). Pick → the search closes, the
  map moves to the result at the planner's fly-to zoom (13; locators by
  precision: 4 / 8 / 12 / 15) and follow-me turns off; a POI opens the same
  sheet as tapping its marker (zone, pin, guide, Navigate here); coordinates /
  locators drop a marker (until the next search) and open a small sheet with
  **Navigate here** and **Add waypoint** (the long-press name dialog). Back
  (or ✕) closes the search before leaving the map; the last query is kept,
  selected, when the search reopens.

## Online map tiles (phone cache)

Online layers on the phone go through a persistent LRU tile cache (stale tiles
shown offline, missing tiles drawn from cached lower / higher zooms, size set in
Settings): see [tile-cache.md](tile-cache.md).
