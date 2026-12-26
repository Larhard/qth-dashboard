# Data structures and algorithms

How the app and the web planner store, index, search and draw their data, why
each structure was chosen, and what was measured. Written 2026-12-26 after
a study of spatial-index options (kd-tree, per-zoom cluster pyramids,
supercluster/kdbush, flatbush, S2/H3) against the real data files.

Sizes for scale: playgrounds 1.03 M rows, all POI programs about 2 M rows,
search keys 466 k (14 M characters), detailed towns about 150 k.

Timings were measured on a desktop PC: "AOT" is the compiled Dart VM, which
behaves like the phone; "JS" is `dart compile js` run under Node, which
behaves like the browser. A mid-range phone is roughly 3–5× slower than the
PC.

## 1. Layers at a glance

```
assets / downloads (TSV)  ──parse──►  RefTable  (rows + coordinates + 1° grid)
                                      │
           derived binary files ◄─────┤  QRBT (table), QCEL (cells), QDRV,
           (phone: app cache;          │  QCIX (cluster index); web: Cache
            web: Cache Storage,        │  Storage keyed by SHA-256 of the input)
            keyed by input hash)       │
                                      ├──► ClusterIndex  (Morton order: map dots)
                                      ├──► SearchKeyIndex (one key blob: search)
                                      └──► nearestK      (dashboard, Nearby list)
CityService (towns, ports): 3° grid ──► nearest town / Nearby
Zones (SOTA/park polygons): chunk files ──► LRU of 6 chunks
Tiles: SQLite (phone) / IndexedDB (web), LRU by bytes
```

Rules that apply throughout:

- **Columns, not objects.** Rows are kept as one byte buffer plus `Int32List`
  offsets and `Float64List` coordinates. Nothing allocates per row until a row
  is actually shown. The million-row tables fit in tens of MB, not hundreds.
- **Derive once, then load the binary.** Anything slow to build (the parsed
  table, the cluster index, the city lists) is written once as a derived
  binary file, keyed by a hash of its input. Later starts read it back instead
  of rebuilding it.
- **Time before memory** (user decision): memory is saved only where no
  measured operation gets slower.

## 2. RefTable: the POI tables

`lib/refdata/ref_table.dart`

| Part | Structure | Cost |
|---|---|---|
| Rows | raw TSV bytes + `Int32List` row offsets (sized exactly by `rowCapacity`) | O(1) row access, decoded lazily |
| Coordinates | `Float64List` lats and lons | 16 B per row |
| Spatial grid | 1° cells → `Int32List` of row indices (`Map<int, Int32List>`) | build O(n); a cell lookup is O(1) |
| Nearest k | rings of cells around the point; a bounded max-heap of the best k; a latitude cut before the haversine; stop once the box bound proves the answer | about 6 µs median near data |
| Fallback | exact scan of all rows, with the same latitude cut | only used in empty regions |

The proof: once k candidates are held, no cell outside the visited box can
hold anything closer than the true distance to the box edge. The result
always equals a brute-force search, ties included (ordered by row).

**Fixed 2026-12-26:** the fallback (open sea, more than 60 rings out) used to
run the haversine on every row. It now uses a latitude cut, so most rows cost
one subtraction. The cut starts from the k-th distance the rings found, or,
if they found too few, from a sample of every 64th row. It tightens as the
scan goes.

Measured on playgrounds, south Indian Ocean (−60°, 60°): 87–114 ms before,
10–13 ms after. Points near data are unchanged (0.03–1.5 ms).

## 3. ClusterIndex: map dots and clusters

`lib/refdata/poi_cluster.dart`

- **Build:** each point gets a level-24 Morton (Z-order) code. An LSD radix
  sort orders the points by code, and per-level prefix counts are kept.
  - Playground build: 498 ms AOT / 686 ms JS. SOTA: 42 / 55 ms.
  - Loading the binary (QCIX) instead: 69 / 107 ms for the 12 MB playground index.
- **Query:** for a viewport and zoom, pick the grid level whose cell is about
  `clusterCellPx` on screen. Walk the visible cells; each cell is a
  contiguous run of the sorted codes, found by binary search. The result is
  one cluster per non-empty cell, with its count, centroid and a
  representative row.
  - This is an implicit quadtree: the Morton order holds every level at once,
    so no per-zoom data is stored.
  - Cost: visible cells × log n, 0.01–0.03 ms AOT (0.05–0.1 ms JS) for the
    whole playground table.
- **Merge of overlapping bubbles (2026-12-26):** grid clustering draws each
  cell's group at its centroid. So points on both sides of a cell edge gave
  two bubbles almost on top of each other, which read as one dot with
  several numbers.
  - `mergeOverlapping` takes the bubbles biggest first and folds each one
    into an already-kept bubble it would overlap on screen. Counts add up, the
    position becomes the count-weighted mean, and two single dots are never
    merged.
  - It uses a uniform screen grid, so the cost is O(k log k) for k visible
    bubbles (hundreds), not for all the points.
  - The result is drawn smallest first, so a big bubble is always on top.

**Why not supercluster or a per-zoom pyramid:** they precompute clusters for
every zoom level. That costs extra memory and build time (or a rebuild per
filter) to speed up a query that already takes under 0.1 ms. The overlap
merge fixes the visual problem that real distance-based clustering would
solve, at query time and on only the visible bubbles.

## 4. PoiScene and the drawing

`lib/map/poi_layer.dart`, `lib/map/poi_label_placement.dart`

- A scene is parallel typed arrays (lat, lon, x, y, count, source, row,
  mark, rating) for a padded viewport at one cluster level. It is reused
  while the view stays inside the padding and the level is unchanged.
- **Drawing:** the scene is recorded once into a `ui.Picture` per
  0.25-zoom bucket. Pans and frames between buckets only replay it, so there
  is no per-frame work per dot.
- **Labels:** a greedy placement with a box grid (uniform buckets of placed
  label rectangles). A label is shown only if its box hits nothing already
  placed, at O(1) average per label.
- **Taps:** the hit test picks the nearest item within its radius plus slop,
  including world copies.

## 5. Search

`lib/refdata/poi_search.dart`

- Each table gets a key per row: `normalised code \t normalised name`
  (lower case, diacritics folded). The keys of a table are stored as **one
  string** (`KeyBlob`: the keys joined by `\n`, plus an `Int32List` of start
  offsets) instead of 466 k separate strings. That is less memory and fewer
  objects for the garbage collector.
- **Scan (2026-12-26):** find the needle in the blob, map the hit to its key
  by binary search on the starts, rank the key (exact code, code prefix,
  name prefix, name substring), then continue from the next key.
  - **Web:** the browser's native `indexOf` over one long string. 5–20×
    faster than testing keys one by one.
  - **Phone (Dart VM):** `indexOf` is a plain loop there, so a
    Boyer–Moore–Horspool search is used instead. It skips up to the needle's
    length per step and is 2–4× faster than the per-key scan.

    | Query | Per key (ms, AOT) | Horspool (ms, AOT) |
    |---|---|---|
    | babia | 104 | 31 |
    | park | 117 | 55 |
    | qqzz (no hit) | 153 | 37 |
    | ka | 102 | 69 |
    | sp/bz | 92 | 42 |
    | gora | 129 | 37 |

  - Results, ranking order and caps are identical to the old scan (a test
    checks this). The search runs in time slices, checking the clock every
    64 hits, so typing stays smooth.
- **Notes, favourites and user places:** rows are matched to stored place ids
  by `rowsWithPlaceIds`. It buckets the ids by rounded latitude, so only the
  rows near a stored id are checked in full. The result is memoised per
  (list, id set).

## 6. Towns and ports: CityService

`lib/services/city_service.dart`

- Lists are parsed in an isolate (on the web, in time slices). Repeated
  strings are interned, and a town without port data is a plain `City`
  (`PortCity` only where a field is set), which saves memory with no lookup
  cost. Parsing towns got faster: 346–366 ms, from 392–466 ms.
- 3° grid. The nearest town and the k nearest use rings of cells, stopped by
  an exact box bound.
- **Fixed 2026-12-26:**
  - The bound used 55 km per degree, which is wrong above about 60° latitude
    (Svalbard, northern Norway, Alaska). It is now the true distance to the
    box: the latitude gap, or the great-circle distance to the edge meridian,
    asin(cos φ · sin Δλ) · R.
  - Grid columns wrap at ±180°, so Fiji and Chukotka find neighbours across
    the antimeridian.
  - When the rings can't prove the answer (open sea), an exact scan with a
    latitude cut replaces the old unproven result. All three cases are
    tested against brute force.

## 7. Caches and memory

| Cache | Structure | Policy |
|---|---|---|
| Map tiles | SQLite (phone), IndexedDB (web) | LRU by bytes; preload of 4-2-1-1… ring, no zooms above the current one |
| Web input tables | Cache Storage keyed by the SHA-256 of the source | re-derived only if the source changes |
| Phone derived files | app cache directory | can be dropped by the OS; rebuilt on demand |
| Zone polygons | chunk files + a `LinkedHashMap` LRU of 6 chunks | bounded |
| Screen data (`ScreenDataKeep`) | tables a screen holds | freed 2 minutes after leaving, or at once on pause or memory pressure |
| Planner prefetch | queue | at most `prefetchAhead` (3) tables held ahead of the one loading |
| Image cache | Flutter `imageCache` | capped at 48 MB / 300 images (`applyMemoryCaps`) |

Dashboard: the nearest-POI lookup reruns only after 100 m of movement.

## 8. Options studied and not taken

| Option | Verdict | Reason |
|---|---|---|
| kd-tree (nearest) | not needed | Would improve only the worst case (0.4–0.75 ms, against 10–13 ms now). That is not worth it: the dashboard reruns its lookup at most every 100 m. A kd-tree also costs 0.8 s AOT / 1.5 s JS to build, plus 16 B per point. |
| Per-zoom cluster pyramid (supercluster) | not needed | Queries are already under 0.1 ms. A pyramid adds memory and a rebuild per filter. Overlaps are fixed by the at-query merge. |
| kdbush / flatbush | no gain | Same job as the Morton-sorted index, which already exists and is persisted. |
| S2 / H3 cells | no gain | A heavier library for what Morton codes already give. |
| Best-first kNN over the Morton order | possible later | Needs no extra memory. Not needed now that the fallback is cheap. |

Still open (small, optional):

- Persist the cluster index on the phone, as the web planner already does.
  This would save a 0.5 s isolate build the first time the map opens per start.
- Let the dashboard skip a lookup while the movement is under half the gap
  between the best and second-best distance.
