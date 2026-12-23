# Work status — read this first when resuming

Updated by the overlord (main session) after every milestone and before every commit.
Plan and decisions: `.claude/plans/map.md`. Team: `.claude/agents/`, playbook: `.claude/skills/overlord/SKILL.md`.
Branch: `feature/map`.

## How to resume after an interruption
1. `git status` / `git log --oneline -5` on `feature/map` — the last commit message lists slice states.
2. Read this file, then `.claude/plans/map.md` (decisions are final unless the user changes them).
3. Slices marked **in progress** may be half-written: run `flutter analyze` + `flutter test`; finish or redo the
   slice with an `implementer` agent using its brief in map.md (+ the notes below). Don't redo **done** slices.
4. Continue with the next steps below, following the overlord playbook (test → reviewers → fix → bump → retro).

## Current state — 2026-12-20
Version in pubspec: 1.4.2+22 (not yet bumped for the map work).
Note 2026-12-20: S5, S6, S7, S9 were interrupted by a usage limit; partial work committed (51cc2a2), agents resumed.

| Slice | What | State |
|---|---|---|
| — | POI references feature, encoding repair, nearby list, navigate-to-POI (pre-map work) | done, verified (1.4.2+22 built) |
| S1 | POI viewport query + ClusterIndex (`lib/refdata/poi_cluster.dart`) | done, verified |
| S2 | Bundled Natural Earth basemap (`tool/fetch_basemap.dart`, `lib/refdata/basemap.dart`, `assets/basemap/`) | done, verified |
| S3 | Shared map widget `lib/map/` (QthMap, basemap/POI/nav layers, night red) | done, verified |
| S4 | Phone map screen, MBTiles import, online tile sources, start at current location | done (implementer report; full-suite re-run pending) |
| S8 | Per-reference program links + web-safe detail sheet (`lib/refdata/ref_links.dart`) | done (implementer report) |
| S5 | Web planner (`lib/main_planner.dart`, `lib/planner/`, web/, reference_service web split, camera restore) | done, verified (36 planner tests; web + APK build per report) |
| S7 | PC tooling for offline map files (QGIS-in-Docker; `scripts/offline_maps/`, `tool/build_map_catalog.dart`, `lib/models/map_catalog.dart`, docs/offline-maps.md) | done, verified (12 tests; Kasprowy sample looked at) |
| R1 | Render regions | done, verified by sample tiles: pl-mountains 1,458 MB (101k tiles), pl-country z≤13 847 MB (68k tiles, 25 min), pl-baltic 1,119 MB (160k tiles, 18 min). Packaged: dist/offline-maps/release/ (3 regions + playground-europe, catalog.json, all sha256 verified). Publish only with user OK. Tooling gap: --poi-pack doesn't copy the .tsv.gz into release/ (copied by hand) |
| S9 | Activations phase 1: dates + filter service, map/nearby filtering (`lib/services/activation_service.dart`, `lib/models/activation_log.dart`) | done, verified (47 tests) |
| S9b | Activations phase 2 (sheet date UI, planner filter + init) + planner cluster density (36 px) / label halo | done, verified (58 tests); desktop cell size not tuned by eye yet |
| S6 | In-app offline map downloads (catalogue, link, GUGiK orthophoto; several maps, one active) | done, verified (51 tests; APK 81.2 MB per report) |
| S10 | Activations import/export (phone: Settings; ADIF + JSON) + phone map Show filter | done, verified |
| P2 | Planner: GUGiK aerial layer + activation import/export + licences page | done, verified |
| T/R | Tester + 6 reviewers on master..feature/map | done — findings in .claude/plans/review-findings.md |
| F1 | Download fixes | done, verified (73 tests) |
| F3 | Screens/theme/battery fixes | done (waits on F2 for O4 onAttributionTap + P11 BasemapStore.trim call; map_screen MapBounds import to recheck after F2) |
| F4 | Web data perf + import matching | done, verified (SOTA web load 1.8–2.5 s → 0.36–0.57 s; startup fetch 42.9 → 26.8 MB; first search 3.9 s → 0.6 s) |
| F2 | Map core fixes | done, verified (full suite 480 pass, analyze clean) |
| S11 | Favourites + notes, backup v2, normalised ids (+ O4 attribution link, P11 trim, case-insensitive lookups) | done, verified (full suite 572 per report). Note: commit 55b7858's message is misleading — it also captured S11/S12a WIP. |
| S12a | Playground data: Europe bundled (560,030 rows, 18.3 MB raw / 7.6 MB gz, deterministic), POI pack format + catalogue kind poi, update model, plain-Dart cron-safe tool (streaming, gz cache, --min-free-disk, exit codes 0/1/2/75), relative part URLs, online Overpass service | done, verified (110 slice tests, full suite 580 per report, analyze clean). APK +7.7 MB |
| S12b | Playground UI: POI packs in Offline maps (install/update/supersede bundled), map/Nearby/planner layer + private toggle, 'Playgrounds within X m' line, online lookup on Nearby, detail sheet; ACCESS_NETWORK_STATE permission | done, verified (92 slice tests; full suite 630 per report; web startup fetch unchanged 26.85 MB; APK +0.44 MB). Review round 2: ui/tests/offline/correctness in review-findings.md; all 5 reviews in. G1 done (49f6376), G2 done (full suite 697 pass, analyze clean), docs done (b4c170b). Open minor: Remove during same pack's download race; no user message when pack load falls back to bundled |
| H1 | VPS hosting (small shared VPS: mixed hosting, capped refresh, disk guard, prune-maps, catalog-only deploy) | done, verified (nginx -t, systemd verify, sshd container). real refresh command set; catalogue race (catalog-only vs refresh) documented |
| D1 | Docs: README, CONSTITUTION, docs/offline-maps.md §6, docs/activations.md, shared `registerDataLicences()` | done, verified (planner wiring in P2) |

## Next steps (in order)
1. Wait for S5, S6, S7, S9; verify each (analyze, tests, spot-check claims); commit after each.
2. S9 phase 2: "Mark activated" + dates in RefDetailSheet; Show-filter on phone map, Nearby list, web planner.
3. S10: activations import/export (JSON both ways; ADIF import; SOTA/POTA CSV only with real sample files from the user).
4. Planner (after S9b): GUGiK orthophoto online layer (`GugikOrtho.tiles` in lib/services/gugik_tiles.dart) + activation import/export buttons.
5. Docs slice: README, CONSTITUTION (network policy now "usable offline; online allowed when connected"),
   LicenseRegistry entries (Natural Earth, OSM tiles, OpenTopoMap, GUGiK, Copernicus/SRTM).
6. Tester: full suite + `flutter build apk --release` + `flutter build web -t lib/main_planner.dart`.
7. Reviewers in parallel: correctness, tests, battery, performance, ui, offline. Verify findings, fix.
8. Bump version (feature → minor: 1.5.0), build, report. Generate the three map regions (long, background);
   publishing to GitHub Releases needs the user's explicit OK.
9. Retro agent → proposals to the user.

## Known issues to fix (from slice reports)
- Planner: SOTA parse blocks the page ~0.9–1.0 s once (options: chunked assets; raw-row accessor on RefTable for search keys).
- Planner cluster cell 36 px + label halo done (S9b) — check by eye at z5–z9.
- map_download_service.dart:127 deprecated BytesBuilder export (S6).

## Open items needing the user
- Real SOTA/POTA activation export files (for CSV importers), personal data stripped.
- OK before publishing map files to GitHub Releases (public, user's account).
- Optional: notify GUGiK before shipping orthophoto downloads.
- Before merging feature/map: commit 9fa14fa accidentally added .playgrounds_cache (48 MB, removed in f70f478) — squash/rewrite the branch history before merging (needs user OK) so the blobs don't land on master.

## 2026-12-20 build
- 1.5.0+23 (3065b9b): release APK arm+arm64 71.0 MB (67.7 MiB), web build 116 MB (local CanvasKit). Retro running. Pending user: publish offline-maps release (3.4 GB), merge/history cleanup.
- 2026-12-20: retro proposals applied (user approved all); feature/map history cleaned (48 MB .playgrounds_cache removed; backup branch backup/feature-map-before-cleanup); merged to master locally (fast-forward, not pushed); APK published dist/qth_dashboard-v1.5.0+23.apk. Offline maps upload: in progress.
- S13 done (715 tests pass): bigger map dots (3.5 → ~5 px), Private playgrounds toggle on dashboard POI selection, Settings 'Update' for playgrounds via catalogue pack, Remove disabled during own download. Work on feature/map (fast-forwarded to master).
- H2 done (verified nginx -t default + /var/www/qth render, systemd run, sshd deploys): move hosting from /var/www/qth + user deploy + /opt/qth to user qth, home /home/qth (deploy/, docs/hosting.md etc.). 1.6.0+24 released to dist/.
- 2026-12-20: building all downloadable playground packs (8 packs, --source overpass, log dist/poi-packs/world-build.log); then add to dist/offline-maps/release/catalog.json via build_map_catalog --poi-pack. Local only.
- S14 done (41acf91, 735 tests): world bundled. NEXT when world fetch (task boerv66ls) ends: re-run failed countries, `dart tool/fetch_playgrounds.dart --pack world --cache-only`, check .playgrounds_cache/report-world.json + manifest pack playground-world, release (minor) with PLAYGROUNDS_CACHE_ONLY=1, measure APK/web.
- S15 done (80b2e42). S16b code done (2ebd824); worldwide zone run in Docker container qth-summit-zones (docker logs --tail 5 qth-summit-zones; resume cmd in docs/summit-zones.md) → assets/zones (commit when done, ~20 MB; pubspec line added, uncommitted). Running: S16a (zone drawing), H3 (fewer ssh prompts), playground geofabrik fetch (dist/poi-packs/world-build2.out).
- 2026-12-21: S16a (9c02208) and H3 (f5e4952) committed. Waiting: summit zones run (container qth-summit-zones) → commit assets/zones + pubspec line together; playground geofabrik fetch → re-run tiny territories via overpass, --pack world --cache-only, release (minor).
- 2026-12-21: 1.8.0+27 released (dist/qth_dashboard-v1.8.0+27.apk, 89.9 MB): world playgrounds 1,026,393, avoid rating, activation zones. release.ps1 splat bug fixed. Next: web build/deploy (user), offline-maps + playground-world upload (needs gh), merge feature/map → master only with user OK.
- 2026-12-21 USER ORDER: S17 pinned zones -> release -> S19 program guides -> release -> S18 boundaries (parks+lakes; S18a builder running, S18b app/VPS/packs) -> release. Release after each so interruptions leave a shipped state. Research for guides: .claude/research/program-guides-{1,2,3}.json (+ rule corrections listed in reports).
- 2026-12-21: S18 PAUSED by user (credits). Partial S18a work in `git stash` "S18a WIP: park/lake zone builder" (park_match.dart, park_zones.dart, tests, tool/park_zones). Resume: `git stash list`, `git stash apply stash^{/S18a}`. Order now: S17 -> release -> S19 -> release.
- 2026-12-21: 1.9.0+28 (pinned zones) and 1.10.0+29 (program guides) released to dist/. Next: S18 (paused, stash). feature/map not merged to master.
- 2026-12-22: master fast-forwarded to feature/map (user OK; not pushed). 1.11.0+30 (phone map search) released. In progress: S21 bandplan (+ region R1/R2/R3 with Auto from GPS, quick portable view; R2/R3 research running), S18a RESUMED by user (stash applied, implementer finishing builder + Poland proof, then world run), then S18b app integration after S21. Queued fix: newly installed/selected offline map shows automatically + "Offline map file" always in the layers menu.
- 2026-12-22: S21 bandplan committed (c98829b), S23 download queue committed (93fc4ca, correctness review running), S18a builder committed (stash dropped; world run in background: .park_zones_cache/world.log, rerun make_park_zones.ps1 to resume; ~6-7 h). Running: S24 in-zone indicator + battery tweaks, S25 persistent LRU tile cache (+ ancestors, fallback). Waiting for user: S22 web A (table cache) / B (offline SW). Next: release 1.12.0 after S23 review; S18b app integration after world output.
- 2026-12-22/23: S28 bookmarkable URLs (d3ac5b6), icon W tick (d8bc433), 1.13.0+32 released (d4ac97e), S29 web tile batch reads, OSM 1-year stale display (57b1c06), S30 planner keyboard shortcuts (22dcdad).
- 2026-12-23 AUDIT (user: perf/correctness/battery tests, UX review, benchmarks, fix weak spots) — DONE on feature/map (not pushed): A data loading 1f9a1d5, B1 battery/dashboard 7279fda, B2 UX 649ac92 (Menu rename etc., user-approved), C web feb4d8f, D web slicing ec4a623, E search/ref code/attribution fef4f42, overflow 72d4140 + 0e8aa26, tile StateError 55dd409.
  Before/after (57b1c06 → 708df8d, emulator): cold start 10.2 → 3–4 s; dashboard CPU 57% → 4%, 8 fps → 1 fps; anchor screen-off CPU 25–28% → 0.8% (no compass); PSS 161 → 140 MB; web first search 8.5–40 s → 0.2–0.6 s; web 22-category frames 0.2–1 s → ≤ 0.18 s p90.
- 2026-12-23 ANCHOR ALARM (user: extensive emulator testing): 5e7faba, 3d30afa, 708df8d, 6b8d2ff. Two emulator rounds + independent review; all scenarios pass on emulator. User-approved: liveness = GPS-receiver fixes only; POSITION warning (never alarm) after 5 min with no fix accurate enough. Kotlin tests: from android/, `JAVA_HOME="C:/Program Files/Android/Android Studio/jbr" ./gradlew.bat :app:testDebugUnitTest -Ptarget-platform=android-x64` (59 tests). NEEDS REAL PHONE: loudness/BT routing, OEM battery killers, background-location dialog, Doze drag detection.
  Follow-ups: move Dart anchor tunables (AnchorService freshFixMaxAge, dropMaxAccuracyM, …) and PlannerSearchBoxState.progressRefreshMs to lib/config/tuning.dart; BootReceiver swallows startForegroundService exception; LivePosition received-time for freshness; status notification still 1/s during GPS loss (counter text); .qcel copies (~72 MB) not cleaned for disabled categories; main_planner.dart:12 stale flutter_compass comment; Nearby widget test; web startup table-cache hash/read 0.2–0.6 s.
  Next: release 1.14.0 when the user asks; S18 world park-zone run still pending.
