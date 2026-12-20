# Review findings — feature/map (collected by overlord; verify before fixing)

## offline / network / licences (reviewer-offline)
- O1 med: ortho downloader — 429/503 + Retry-After backoff; consider parallelism 1; cite GUGiK terms (our verification: AccessConstraints "brak ograniczeń", Regulamin silent; WCS tool cap 7 km² is for that tool). Lifetime cap not limited (per job only).
- O2 low: flutter_map NetworkTileProvider caches online tiles on disk (default up to ~1 GB) — docs say "never stored". Decide: explicit small cache + reword, or disable.
- O3 low: GUGiK online layer has no tileBounds → requests outside Poland. Add optional bounds to MapTiles.
- O4 low: OSM attribution not tappable/linked (openstreetmap.org/copyright).
- O5 low: stale comment map_tiles.dart:34 ("phone never uses network for maps"); docs/offline-maps.md:207 release note should carry the full Copernicus notice.
- O6 (outside lane, potentially important): QthMap._tileLayer builds a new TileLayer/NetworkTileProvider per build → HTTP client leak on every GPS rebuild with an online layer. VERIFY.
