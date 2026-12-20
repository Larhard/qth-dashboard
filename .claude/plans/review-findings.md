# Review findings — feature/map (collected by overlord; verify before fixing)

## offline / network / licences (reviewer-offline)
- O1 med: ortho downloader — 429/503 + Retry-After backoff; consider parallelism 1; cite GUGiK terms (our verification: AccessConstraints "brak ograniczeń", Regulamin silent; WCS tool cap 7 km² is for that tool). Lifetime cap not limited (per job only).
- O2 low: flutter_map NetworkTileProvider caches online tiles on disk (default up to ~1 GB) — docs say "never stored". Decide: explicit small cache + reword, or disable.
- O3 low: GUGiK online layer has no tileBounds → requests outside Poland. Add optional bounds to MapTiles.
- O4 low: OSM attribution not tappable/linked (openstreetmap.org/copyright).
- O5 low: stale comment map_tiles.dart:34 ("phone never uses network for maps"); docs/offline-maps.md:207 release note should carry the full Copernicus notice.
- O6 (outside lane, potentially important): QthMap._tileLayer builds a new TileLayer/NetworkTileProvider per build → HTTP client leak on every GPS rebuild with an online layer. VERIFY.
  → O6 CONFIRMED (overlord): flutter_map 8.4 TileLayer ctor does `tileProvider ?? NetworkTileProvider()` (new RetryClient(Client()) each build); only the last widget's provider is disposed. Fix: hold one provider per online source in QthMap state.

## battery (reviewer-battery)
- B1 high (plausible, mechanism checked): HomeScreen stays mounted under pushed routes; compass events (100 ms) + 1 s stale tick call setState → frames scheduled 1–10/s while the map is open → full-screen re-raster of the map (pictures redrawn each frame). Fix: RouteAware in HomeScreen — while covered, pause compass + skip UI setState (keep GPS stream, anchor forwarding, LivePosition.publish); resume + one setState on didPopNext. GPS stream unchanged.
- B2 low: map close drops tables (retainOnly) → reopen re-parses SOTA (~1 s). Optional grace period / keep until memory pressure.
- B3 low: follow-me moves camera on every fix incl. jitter (anchor profile 3 s) → skip move when within a few px.
- B4 (other aspect): ortho MbtilesWriter.put sqlite writes run on UI isolate → possible jank.

## tests (reviewer-tests) — code bugs CONFIRMED by overlord
- T1 high CONFIRMED: map_download_service.dart:574-582 — link job parts[0].bytes stays 0 (size only stored in job.bytes, line 605) → on Resume after a failed install, runFileJob truncates the finished .mbtiles.tmp to 0 → download lost, misleading error. Fix: persist learned size into the part (or reconcile with job.bytes for single-part). Regression test.
- T2 med CONFIRMED: map_download_service.dart:264-270 — `_running = true` before workDir/createSync/_store.write outside try → exception leaves downloads blocked until restart. Move inside try. Test.
- T3 med: downloadToFile 416 with have<expected and rangeTotal==have returns a short file silently (→ "damaged" loop). Fix + Range edge tests (unexpected 206 start, size mismatch, more data than expected, oversize local file).
- T4 med CONFIRMED data: activation_transfer checkImportAgainstTables exact case-sensitive match vs normalised uppercase refs; llota.tsv has lower-case refs (e.g. llro-0156) → reported unknown. Fix: case-insensitive match (rowsWithRefs on uppercased, or normalise both). Tests for ADIF path (unchecked programs warning, unload only own tables).
- T5 med: tests for pause/cancel/OfflineMapException/paused-guard/corrupt restore in MapDownloadService.
- T6 low: planner view-save test uses real timers → fakeAsync + write counter.
- T7 low: basemap_test.dart:247 wall-clock assert < 2000 ms → drop.
- T8 low: offline_map_service tests: order dependence, prune missing file, NO_SPACE import.
- T9 low: ortho downloader retry/failure/404 tests.
- T10 low: offline maps screen with persisted paused job (restore → Paused, Cancel deletes).

## UI (reviewer-ui)
- U1 med CONFIRMED: main.dart ColorScheme.dark() only sets surface/surfaceTint → M3 primary purple/onSurface white overlays & text selection leak in night mode on new buttons/chips/TextFields. Fix: full app ColorScheme from Palette (like activationPickerTheme) + textSelectionTheme; share a helper with the planner theme (U5).
- U2 med CONFIRMED: night tile filter inverts luminance — right for map paper, wrong for aerial photos (GUGiK online + ortho MBTiles) → bright red negative. Fix: MapTiles `isPhoto` → non-inverted lum, low gain (~0.35); set for GugikOrtho.tiles and ortho-downloaded MBTiles (metadata flag).
- U3 med: floating "Navigate here" button covers sheet's last row / activation date X buttons → accidental navigate+pop. Fix: bottom padding ≥72 dp in sheet when an action floats, or a non-overlapping bottom bar. Same in planner "Add as waypoint".
- U4 med: edge-to-edge map screen ignores bottom system inset (map buttons, attribution, sheet button under 3-button nav bar). Fix: add MediaQuery.paddingOf(context).bottom / SafeArea.
- U5 med: planner ColorScheme error pink, outline white at night. Fix with shared full scheme.
- U6 low: LicensePage grey/white in night (cardColor, textTheme) — planner + phone.
- U7 low: phone Show chip label "Show: X" consistently; check mark for current item (map_screen + nearby duplicate code → shared widget).
- U8 low: waypoint action sheet / add-waypoint dialog not scrollable in landscape → maxLines/SingleChildScrollView.
- U9 (other): offline_maps_screen _run/_remove use context after long awaits without mounted check → snack lost / exception.

## correctness (reviewer-correctness)
- C1 med: ortho download where every tile is skipped (XML errors / sea) installs an empty map and makes it active. Fix: _runOrtho throws when stored == 0; validateMbtiles rejects zero tiles (SELECT 1 FROM tiles LIMIT 1).
- C2 med = T1 (link resume truncation) — two reviewers independently; CONFIRMED.
- C3 med CONFIRMED: MainActivity pickTextFile (now anyType for activation import) reads the whole file on the main thread; a large file → ANR or OutOfMemoryError (not caught by `catch Exception`) → process crash incl. anchor watch. Fix: size check via OpenableColumns.SIZE with cap (e.g. 50 MB → TOO_LARGE), read on background thread.
- C4 low: stale POI scene answers taps after all categories off → clear _poiHolder.scene when poiSources empty.
- C5 low: Cancel/Pause during verify/install ignored → check _cancelRequested before install, or disable buttons in those phases.
- C6 low = T2 (_running before try).
- C7 low: unknown-size link accepted when truncated → check have != total when total known (Content-Range/Content-Length).
- C8 low: orphan map_*.mbtiles / import.tmp after kill → clean up in ensureLoaded.
- C9 low: planner city load failure cached for session; bounded 4 s poll → reset on error, await completion.
- C10 (perf): PoiScene.serves never true when view y0 < 0 at very low zoom on tall screens → scene rebuilt every frame.

## performance (reviewer-performance) — measured on real assets
- P1 high: universal APK carries 3 ABIs (~42 MB never loaded). → release scripts (overlord decides).
- P2 high (web): POI layer issues thousands of draw calls per pan frame → record a ui.Picture per scene, drawPicture under translate/scale (like BasemapScene).
- P3 med-high: count-text cache cap 300 cleared mid-frame → key by clusterCountLabel, cap 2048 / LRU.
- P4 med: src.label(row) evaluated before label-cache lookup every frame → lazy.
- P5 med: filter change rescans table + full ClusterIndex rebuild → cache activatedRows per log revision; derive filtered index from base index (drop rows from Morton perm, rebuild prefix sums).
- P6 med (web): SOTA parse ~1 s → stopgap: time-sliced async RefTable parse (yield every ~8 ms); later binary sidecar.
- P7 med (web): search keys ~3 s, 70 ms slices → time-sliced; build from raw columns (ASCII fast path).
- P8 med (web): planner default cityLarge triggers parse of all 16 MB city/port lists → CityService.loadMode(mode).
- P9 med: ClusterIndex duplicates lat/lon → reuse source coords.
- P10 med: phone map keeps all selected tables; toggle-off frees nothing → drop source + unload (unless dashboard category).
- P11 low-med: BasemapStore keeps 10m/50m forever (+ _yCache) → trim() on map close.
- P12 low: scene padding 0.5 → 4× items (matters less after P2).
- P13 low: label halo doubles paragraph draws → covered by P2 / skip on NoTiles.
- P14 low: MBTiles writer on UI isolate, rollback journal → WAL + synchronous=NORMAL.

# Fix slices (disjoint files) — launched 2026-12-20
- F1 downloads: map_download_service, download_http, ortho_downloader, mbtiles_writer, offline_map_service (except buildTiles photo flag line), offline_maps_screen, MainActivity.kt → T1/C2, T2/C6, T3, C1, C5, C7, C8, U9, O1, C3, P14 + tests T5, T8, T9, T10.
- F2 map core: lib/map/**, lib/refdata/poi_cluster.dart, lib/services/gugik_tiles.dart, basemap_layer, + buildTiles photo flag in offline_map_service → O6, O2, O3, O4, O5(comment), U2, C4, C10, P2, P3, P4, P5, P9, P11(store API), P12, P13, attribution bottom inset (U4 part), T7.
- F3 phone screens + theme: main.dart theme, new lib/theme/material_theme.dart (shared full Palette ColorScheme), planner_app.dart theme only, home_screen.dart, map_screen.dart, nearby_poi_screen.dart, ref_detail_sheet.dart, planner/poi_details.dart → U1, U5, U6, U3, U4, U7, U8, B1, B2/P10, B3, P11 call, docs wording for O2 (docs/offline-maps.md, data_licences.dart, CONSTITUTION, README).
- F4 web data perf: lib/refdata/ref_table.dart, reference_service.dart, city_service.dart, activation_transfer.dart, planner/planner_data.dart, planner_search.dart (+ tests incl. T6) → P6, P7, P8, C9, T4.
- Overlord: P1 (release scripts, ABI split).

## tester (2026-12-20)
- Green: analyze (only the pre-existing flutter_lints include warning), 410 tests ×2 no flakes, APK 81.4 MB (before ARM-only change), web build 98 MB (canvaskit 37.6 MB, assets 58 MB), web-safety import graph clean, browser smoke OK (tiles, chips, clusters, legend, JO90 search).
- X1 → F4: web startup fetches ALL refs TSVs (~37 MB) + all city lists — should fetch only enabled chips.
- X2 low: ActivationJudge sweep test 13.3 s → trim (later).
- X3 low: flutter_lints missing from dev_dependencies (pre-existing on master) — offer to fix.

## Review round 2 (9fa14fa..HEAD: S11, S12a, S12b, H1) — 2026-12-20
### UI (reviewer-ui)
- U2-1 [medium] poi_user_block.dart:190-238 note editor AlertDialog not `scrollable: true` → landscape + keyboard overflow, Save cut off. Fix: scrollable: true, drop inner SingleChildScrollView.
- U2-2 [low] map_screen.dart:725-737, nearby_poi_screen.dart:206-210 filter chips (Show/★/Private) before category chips push categories off-screen at 360 dp. Fix: categories first, filters last (or compact Show).
- U2-3 [low] playground_widgets.dart:450-452 PlaygroundList tap = details vs Nearby tap = copy / long-press = details. Fix: same gesture meaning as Nearby.
- (cross-lane, unverified) offline_maps_screen.dart: Remove enabled while that pack's update downloads → race.
### Tests (reviewer-tests)
- T2-1 [high] reference_service.dart:248-290 pack selection ("never both" bundled + installed Europe) untested; extract pure selectPackSources() in refdata/poi_pack.dart + tests (a)-(f).
- T2-2 [medium] poi_user_data.dart:162-165,262 merged note can exceed maxNoteLength; editor/setNote then silently truncate → text loss. Pick policy + tests.
- T2-3 [medium] ref_storage_io.dart:66-107 installPack/loadMerged untested with real files (gzip, .part rename, bad category leaves old file).
- T2-4 [medium] playground_tool_test.dart:197-202 --min-free-disk skip condition (substring 'df') unreliable; inject QTH_FAKE_FREE_BYTES.
- T2-5 [medium] fetch_playgrounds.dart territory clipping untested; extract clipTerritory + box sanity guard test.
- T2-6 [low] playground_online.dart:174-177 bbox not clamped at ±180 → Overpass 400 near antimeridian.
- T2-7 [low] playground_online timeout / 4xx / 429 branches untested; inject timeout.
- T2-8 [low] playground_bench_test wall-clock + data-dependent asserts in default suite → tag 'bench'.
- T2-9 [low] offline_maps_poi_packs_test fixed real-time poll → await a Completer.
- T2-10 [low] poiPackState 'changed' negative cases.
- T2-11 [low] phone export with favourites only + v2 import widget test.
- T2-12 [low] importResultText / userSummary branches.
- T2-13 [low, uncertain] reference_service.dart:180-186 pack load throwing hides bundled table → fall back to bundled-only.
- (out of lane) deploy scripts: shellcheck + dry-run checks.
### Offline / licences (reviewer-offline)
- O2-1 [medium] fetch_playgrounds.dart:672,695-696 empty (or truncated) Overpass 200 answer cached 80 days and published → phones lose a country's playgrounds. Fix: 0 rows or >50% drop vs previous cache = failed attempt, keep previous; --allow-shrink for manual; CSV count footer.
- O2-2 [low] CONSTITUTION.md:333-347 network whitelist lacks Overpass online lookup + POI pack downloads.
- O2-3 [low] data_licences.dart:104-106 / docs: name all Overpass endpoints receiving the position box (overpass.private.coffee fallback).
- O2-4 [low] README.md:634-666 + NOTICES: playground.tsv + packs ODbL row missing.
- O2-5 [low, uncertain] qth_map.dart:242-276 add "POI © OpenStreetMap contributors" to attribution when an OSM-derived POI layer is visible on non-OSM basemap.
- O2-6 [low] MainActivity.kt:433-434 isOnline should require NET_CAPABILITY_VALIDATED (captive portals).
- (dup of T2-6) antimeridian bbox clamp.
### Correctness (reviewer-correctness)
- C2-1 [medium] fetch_playgrounds.dart:494-512,964-975 version not bumped when rows change (newest-country timestamp unchanged) → same versioned path overwritten in place (breaks immutable parts; phones stay "up to date"). Fix: version = max(stamp, prev+1) when body differs; refuse overwriting a versioned file with different sha.
- C2-2 [low] offline_maps_screen.dart:524 + reference_service.dart:270-280 installed Europe pack caught up by bundled data can't be removed (18 MB stuck). Fix: Remove whenever installed, or clean up at init.
- C2-3 [low] reference_service.dart:139-148,333-338 install/remove during an in-flight load stores a stale table. Fix: per-category generation counter.
- C2-4 [low] playground_widgets.dart:289-295 sheet dispose unloads table the map just started using → duplicate 18 MB load. Fix: ref-count / don't unload on onShowPlaygrounds path.
- C2-5 [low] fetch_playgrounds.dart:845-867,915-938 corrupt resumed .osm.pbf never re-downloaded (416 = complete, no If-Range). Fix: delete on osmium failure; If-Range / size check.
- C2-6 [low] fetch_playgrounds.dart:960,983-992 merge-publish drops unknown catalogue fields/entries. Fix: raw-JSON merge of poiPacks only, validate after.
- C2-7 [low] antimeridian: playground_online.dart:178-182 and playgrounds.dart:440-443 (dup T2-6/O2).
- C2-8 [low] planner_screen.dart:172-175 planner search ignores Private toggle.
### Performance (reviewer-performance; desktop JIT, phone ≈ 2–4×)
- P2-1 [high] ref_detail_sheet.dart:176-198 + playground_widgets.dart:212-218,266-295 every program sheet loads the 18 MB playground table (~1–1.5 s phone CPU, ~70 MB transient) and frees it on close, even with playgrounds disabled (§5.5). Fix: compute only when playground category enabled or on tap; or isolate does load+near and returns hits.
- P2-2 [high] poi_source.dart:200-217 publicPlaygrounds restricted scan (61–70 ms) + copy in build() on UI thread, every map open. Fix: compute restricted rows in the loader isolate with the table.
- P2-3 [medium] poi_source.dart:228-236 / 386-404 ClusterIndex.subset() sync (35 ms desktop) on Private toggle / favourites-only views. Fix: compute() for large subsets keeping _lastReady; tiny fresh index for small "only" views.
- P2-4 [medium] poi_activation.dart:159-166 favourite/activated row scans keyed on global revision → full 560k scan on every filter/chip tap. Fix: data-only revisions (favourites/log) separate from filter counter.
- P2-5 [medium] poi_service.dart:191-200 Nearby `only` rescans every revision. Fix: share cache from P2-4.
- P2-6 [medium] poi_service.dart:134-139 + ref_table.dart:258-283 nearest() sorts all candidates in up to 9 dense cells (20–45 ms phone, background overlay path). Fix: running min / bounded heap.
- P2-7 [medium] memory: subset + full index both kept (~75 MB playgrounds with Private on); pack merge peak ~90 MB (3 copies). Fix: drop the unused one on toggle; chunked parse without concat; read asset in isolate.
- P2-8 [low] planner_search.dart:105-128,230-262 560k playground search keys (25–40 MB JS heap). Fix: skip unnamed amenity rows.
- P2-9 [low] playground_online.dart:70-77,228-234 cache in shared GetStorage box (rewritten on every write). Fix: separate container.
- P2-10 [low] NetworkStatus reuses qth_helper/file_picker channel (naming §5.0).
