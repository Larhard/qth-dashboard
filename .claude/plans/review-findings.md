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
