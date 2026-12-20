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
