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
