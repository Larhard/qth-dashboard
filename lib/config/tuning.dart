/// Centralized tunable constants for the Dart side of the app.
///
/// This is the ONE place to adjust GPS cadence, display thresholds, and hold
/// durations.  Call sites reference these named constants — never inline a magic
/// number for a tunable value.
///
/// Anchor-alarm *thresholds* (radius limits, GPS-loss timings, battery levels,
/// debounce) live on the native side because the background service must evaluate
/// the alarm with the Flutter engine dead — see `android/.../Tuning.kt`.  Dart and
/// Kotlin cannot share a compile-time constant, so any value that must agree across
/// the boundary is duplicated and called out in both files and in the constitution.
library;

/// GPS acquisition cadence.  Two distinct profiles:
///   • Navigation — economical and charger-aware (power is the priority).
///   • Anchoring  — full robustness; never power-throttled.
abstract final class GpsTuning {
  // Heading-source speed thresholds (metres/second).
  /// At/above this speed the GPS course is the primary heading (≈ 5.4 km/h).
  static const double gpsHeadingMinSpeed = 1.5;
  /// At/above this speed the (smoothed) track bearing / GPS course is usable.
  static const double trkHeadingMinSpeed = 0.5;

  // Navigation stream — charger-aware (see HomeScreen._locationSettings).
  static const int navDistanceFilterChargingM = 2;
  static const int navDistanceFilterBatteryM = 8;
  static const Duration navIntervalCharging = Duration(seconds: 8);
  static const Duration navIntervalBattery = Duration(seconds: 20);

  // Anchoring stream — distanceFilter 0 + short interval force stationary fixes,
  // so the anchor's GPS-loss timer never starves while the boat sits still.
  static const int anchorDistanceFilterM = 0;
  static const Duration anchorInterval = Duration(seconds: 3);

  /// While anchoring: request a one-shot fix if the stream has stalled this long.
  static const int keepAliveFixAfterStaleSec = 20;

  /// Give up a one-shot fix request (resume, anchor keep-alive, MOB refresh)
  /// after this long; only one is ever in flight, so with GPS lost they never
  /// pile up.
  static const Duration immediateFixTimeLimit = Duration(seconds: 15);

  /// Re-check the charger state every N stale-ticks (the timer runs at 1 Hz, so
  /// this is also N seconds) to adapt the navigation power profile mid-session.
  static const int chargerRecheckTicks = 30;

  /// The GPS distance filter + update interval for the current mode.
  ///   • Anchoring → full robustness (distanceFilter 0, short interval), never
  ///     charger-dependent, so a stationary boat keeps delivering fixes.
  ///   • Navigating → power-aware: economical off-charger, responsive when charging.
  /// Pure selection logic, unit-tested in `gps_profile_test.dart`.
  static ({int distanceFilterM, Duration interval}) profile({
    required bool anchoring,
    required bool charging,
  }) {
    if (anchoring) {
      return (distanceFilterM: anchorDistanceFilterM, interval: anchorInterval);
    }
    return charging
        ? (distanceFilterM: navDistanceFilterChargingM, interval: navIntervalCharging)
        : (distanceFilterM: navDistanceFilterBatteryM, interval: navIntervalBattery);
  }
}

/// Display / interaction thresholds that trade responsiveness against battery.
abstract final class DisplayTuning {
  /// Minimum gap between compass-driven redraws (~10 Hz cap).
  /// Floating overlay background opacity (day / night). Night stays close to
  /// opaque: whatever is behind must barely tint the pure-red colours.
  static const double overlayBgAlphaDay = 0.80;
  static const double overlayBgAlphaNight = 0.92;

  static const int compassMinIntervalMs = 100;

  /// Suppress a compass redraw unless the heading moved at least this much —
  /// stops ~10 Hz repaints from sub-degree jitter while standing still.
  static const double compassRedrawMinDeltaDeg = 0.5;

  /// Move at least this far before recomputing the nearest city/port.
  static const double cityRecalcThresholdM = 100.0;

  /// Deliberate-gesture duration for safety-critical actions (clear MOB / nav,
  /// and hold-to-mute on the alarm splash), in milliseconds.  See constitution §5.8.
  static const int holdToClearMs = 3000;
  static const Duration holdToClear = Duration(milliseconds: holdToClearMs);

  /// A MOB dropped from a fix older than this asks for a fresh fix and moves
  /// the point to it; the MOB card shows the position's age until then (§5.4).
  static const int mobStaleFixS = 10;

  /// The floating overlay dims its distances and shows "GPS?" after this long
  /// without a fix (background fixes come ≤ 20 s apart plus a keep-alive
  /// fix: longer means GPS is not delivering, e.g. location refused).
  static const int overlayStaleFixS = 60;
}

/// Nearby points of interest (cities, ports, amateur-radio references).
abstract final class PoiTuning {
  /// Nearby-POI list: nearest entries taken from EACH selected category…
  static const int listPerCategory = 40;
  /// …then merged, sorted by distance, and capped at this many rows.
  static const int listMaxItems = 150;

  /// The reference tables the map / Nearby list loaded stay in memory this
  /// long after they close (app in front only), so reopening does not load
  /// them again (`ScreenDataKeep`).
  static const Duration screenTablesKeep = Duration(minutes: 2);

  /// SOTA activation-zone estimate is shown only this close to the summit — being
  /// "high enough" on a different hill would be meaningless.
  static const double summitZoneMaxDistKm = 3.0;
}

/// Map (lib/map/): clustering, labels, culling and tap targets.
abstract final class MapTuning {
  /// POI clusters are formed on a grid of cells about this many screen pixels.
  /// Small on purpose: the map is for planning across MANY POIs, so nearby
  /// points should stay individual dots as early as possible; only genuinely
  /// dense areas (and world views) collapse into count bubbles.
  static const double clusterCellPx = 20;

  /// Bubble radius (px) for a cluster of 2 points; grows with log10(count)…
  /// (S13: 7 → 9 with the bigger dots; kept under half [clusterCellPx] + a
  /// little so neighbouring bubbles barely touch.)
  static const double clusterMinRadiusPx = 9;
  /// …by this many pixels per decade of points (S13: 2.5 → 3).
  static const double clusterRadiusPerDecadePx = 3;

  /// Radius (px) of a single POI dot. S13: 3.5 → 5 ("dots a bit too small");
  /// the hit radius, picture margins, label offset and favourite-star offset
  /// all derive from it.
  static const double poiDotRadiusPx = 5;

  /// Activated POIs are drawn as hollow rings of this stroke width (px)…
  /// (S13: 2 → 2.5 with the bigger dots.)
  static const double activatedRingStrokePx = 2.5;
  /// …at this opacity when the last activation is older than 12 months.
  static const double activatedOldAlpha = 0.45;

  /// Outer radius (px) of the star drawn beside a favourite POI's dot.
  /// S13: 4.5 → 6.5 (×1.43, same as the dot).
  static const double favouriteStarRadiusPx = 6.5;

  /// POIs rated "avoid" (shown only with the "All" rating filter) are drawn
  /// at this opacity…
  static const double avoidedAlpha = 0.35;
  /// …with a diagonal strike-through line of this stroke width (px) in the
  /// full category colour…
  static const double avoidedStrikeStrokePx = 1.8;
  /// …reaching this far (px) beyond the dot's radius at each end.
  static const double avoidedStrikeOverhangPx = 2;

  /// Single POIs get a text tag (reference / name) from this zoom up, each
  /// one only where it has room: it may not overlap another tag or any dot
  /// (see poi_label_placement.dart).
  static const double poiLabelMinZoom = 10;
  /// Free space (px) kept between a tag and other tags / dots.
  static const double poiLabelGapPx = 2;
  /// Tags are placed at zoom steps of [poiPictureZoomStep]; a placement is
  /// kept while the zoom stays within half a step plus this much of its
  /// step, so a pinch hovering on a step boundary doesn't strobe them.
  static const double poiLabelZoomHysteresis = 0.06;
  /// Safety cap on placed tags per scene (tags fill the free room long
  /// before this on real data; it only bounds text layout work).
  static const int poiMaxLabels = 1500;
  /// POI tags get a dark outline (halo) this wide (px) so they stay readable
  /// on light online tiles (OSM / OpenTopoMap) as well as on the dark basemap.
  static const double poiLabelHaloPx = 3;

  /// Extra touch slop (px) around dots, bubbles and waypoints.
  static const double tapSlopPx = 14;

  /// Tapping a cluster zooms in this many levels (default action).
  static const double clusterTapZoomIn = 2;

  /// Viewport queries (basemap features, POI clusters) cover the visible area
  /// grown by this fraction on every side, so small pans reuse the last result.
  static const double queryPadFraction = 0.5;

  /// The POI layer pads its cluster query less than the basemap: every padded
  /// item is drawn into the scene picture, and 0.5 meant 4× the visible items.
  static const double poiQueryPadFraction = 0.25;

  /// The POI picture (dots, bubbles, counts, labels) is re-recorded when the
  /// zoom moves by more than half this step from the recorded zoom; in between
  /// it is only translated / scaled, so sizes drift by at most 2^(step/2)
  /// (≈ ±9 % at 0.25) during a pinch.
  static const double poiPictureZoomStep = 0.25;

  /// Night mode recolours raster tiles to inverted luminance on the red channel,
  /// scaled by this brightness (0..1): light paper → dim red, dark ink → black-ish
  /// red stays readable without glare.
  static const double nightTileBrightness = 0.6;

  /// Aerial photos (orthophoto) at night: NON-inverted luminance on the red
  /// channel at this low gain — an inverted photo is an unreadable bright
  /// negative. Dark ground stays dark, roofs / roads become dim red.
  static const double nightPhotoBrightness = 0.35;

  /// Default size cap of the persistent online-tile cache (LRU; phone: SQLite
  /// in the app-support directory, web planner: IndexedDB; user-adjustable in
  /// Settings / the planner's menu — see [TileCacheTuning]).
  static const int onlineTileCacheBytes = 100 * 1000 * 1000;

  /// A filtered POI view (activation filter, rating filter, restricted
  /// playgrounds hidden) of at most this many points gets a fresh cluster
  /// index (sorting a few thousand points is cheaper than walking the whole
  /// parent index)…
  static const int clusterFreshIndexMaxRows = 5000;
  /// …a larger one is derived from its parent's index on the UI thread (same
  /// frame) while the parent has at most this many points (SOTA ≈ 170 k:
  /// ~10 ms desktop), else in a background isolate while the last drawn state
  /// stays on screen (the 560 k-row playground table: ~35 ms desktop).
  static const int clusterSyncSubsetMaxRows = 200000;

  /// Stroke widths (px) of basemap lines and nav overlays.
  static const double coastStrokePx = 1.2;
  static const double borderStrokePx = 1.0;
  static const double riverStrokePx = 1.0;
  static const double routeStrokePx = 2.5;
  static const double anchorStrokePx = 2.0;

  /// Fling after a one-finger drag (phone + web planner; lib/map/qth_map.dart):
  /// released faster than [flingMinVelocity] (logical px/s) the map glides
  /// on, decelerating with Android's scroller physics
  /// (ClampingScrollSimulation, [flingFriction]); the glide distance grows
  /// with the release speed (capped at [flingMaxVelocity]).
  static const double flingMinVelocity = 300;
  static const double flingMaxVelocity = 8000;
  static const double flingFriction = 0.015;

  /// Camera limits.
  static const double minZoom = 1;
  static const double maxZoom = 18;
}

/// Web planner (lib/planner/, PC browsers; online tiles allowed).
abstract final class PlannerTuning {
  /// POI cluster grid cell (px) on the desktop planner — coarser than the
  /// phone's [MapTuning.clusterCellPx]: a big window shows far more points,
  /// and fewer drawn items keep pans smooth at low zoom.
  static const double clusterCellPx = 36;

  /// Waypoint side panel width (px). With the panel open the map keeps
  /// ≥ 700 px on a 1024 px wide window.
  static const double panelWidth = 320;

  /// The panel starts collapsed below this window width (px).
  static const double panelAutoCollapseWidth = 900;

  /// Below this window width (px) the toolbar's "Show: …" activation filter
  /// and the map background menu are icon-only (their labels move to the
  /// tooltips) so the toolbar never overflows (with the Bandplan / Program
  /// guides / shortcuts buttons of S30).
  static const double showLabelMinWidth = 1240;

  /// Below this window width (px) the planner uses its phone layout: a short
  /// toolbar (GPX, bandplan, guides in the ⋮ menu), a "Programs (N on)" button
  /// instead of the category chips, a full-width search box and the
  /// waypoint list under the map. Decided by the window, not the platform,
  /// so a narrow desktop window gets it too.
  static const double compactMaxWidth = 600;

  /// Below this window height (px; landscape phones) the category chips give
  /// way to a "Programs (N on)" button beside the search box, so the map
  /// keeps the height; the toolbar stays the wide one.
  static const double shortMaxHeight = 500;

  /// Phone layout, portrait: the open waypoint list takes this share of the
  /// height under the map.
  static const double compactPanelHeightFraction = 0.42;

  /// Search: at most this many results are listed.
  static const int searchMaxResults = 30;

  /// Zoom used when flying to a POI / coordinates found by search or picked
  /// from the waypoint list.
  static const double flyToZoom = 13;

  /// A press that moves less than this (px) and lifts within [clickMaxMs] is a
  /// click (add waypoint in "Add" mode / right-click), not a drag.
  static const double clickSlopPx = 6;
  static const int clickMaxMs = 600;

  /// The map view is saved (restored on the next visit) this long after the
  /// camera stops moving — never per frame.
  static const int cameraSaveDelayMs = 600;

  /// Web only (no isolates there): long data work — reference-table parse,
  /// search-key build — runs in slices of about this many ms, yielding to the
  /// browser in between, so no single task blocks the page long enough to
  /// drop frames or delay input (browser "long task" threshold: 50 ms).
  static const int webWorkSliceMs = 8;

  /// Keyboard pan step (h j k l / arrows) as a fraction of the map's width or
  /// height; Shift (H J K L / Shift+arrows) uses [keyPanBigFraction].
  static const double keyPanFraction = 0.2;
  static const double keyPanBigFraction = 0.6;

  /// Keyboard pans / zooms glide to the new view in this long (one animation,
  /// retargeted by further presses or key repeat — never piled up).
  static const int keyCameraAnimMs = 160;

  /// Key repeat may run the camera target at most this many single steps
  /// ahead of the camera (no runaway after the key is released).
  static const double keyPanMaxLeadSteps = 2;

  /// A vim count (e.g. "12" of "12j") is dropped this long after its last digit.
  static const int keyCountTimeoutMs = 1500;

  /// A single digit is both a count ("3j") and a layer toggle ("3"): with no
  /// move / zoom key within this long, it toggles the layer.
  static const int keyDigitToggleDelayMs = 400;

  /// Counts are capped (two digits; a pan of 99 steps is never meant).
  static const int keyMaxCount = 20;

  /// The command palette lists this many recently used commands first.
  static const int paletteRecentMax = 8;

  /// "Use my location" (browser geolocation, off by default): one
  /// `watchPosition` with high accuracy; a cached fix up to [locationMaxAgeMs]
  /// old is accepted, and the browser reports a timeout after
  /// [locationTimeoutMs] without a fix (the watch keeps trying).
  static const int locationMaxAgeMs = 10000;
  static const int locationTimeoutMs = 30000;

  /// A new fix redraws the marker only when it moved at least this far (m) or
  /// its accuracy changed by at least [locationMinAccuracyChangeM] (m) — a
  /// still laptop reporting jitter does not repaint the map.
  static const double locationMinMoveM = 1;
  static const double locationMinAccuracyChangeM = 1;

  /// "Go to my location" zooms in to at least this level.
  static const double locationGoToZoom = 15;

  /// Start view (central Europe) when nothing is saved.
  static const double startLat = 50;
  static const double startLon = 15;
  static const double startZoom = 5;
}

/// Phone map screen (lib/screens/map_screen.dart).
abstract final class PhoneMapTuning {
  /// Zoom when the map opens on the current position (also used for the first
  /// fix after opening without one, and for the active target).
  static const double initialZoom = 13;

  /// View when there is no position, no saved camera and no target (central Europe).
  static const double noFixLat = 50;
  static const double noFixLon = 15;
  static const double noFixZoom = 4;

  /// Re-centre zooms in to at least this level (keeps the current zoom if deeper).
  static const double recentreMinZoom = 10;

  /// Follow-me moves the camera only when the new fix is at least this many
  /// screen pixels from the current centre — GPS jitter (standing still, at
  /// anchor) then costs no camera move and no map repaint.
  static const double followMinMovePx = 2;
}

/// Offline-map downloads on the phone (lib/services/map_download_service.dart,
/// lib/services/ortho_downloader.dart, lib/screens/offline_maps_screen.dart).
/// Network only on an explicit tap.
abstract final class MapDownloadTuning {
  /// Catalogue used when the build does not set one (GitHub release "offline-maps").
  static const String defaultCatalogUrl =
      'https://github.com/Larhard/qth-dashboard/releases/download/offline-maps/catalog.json';

  /// Build-time override: `--dart-define=QTH_CATALOG_URL=https://…/catalog.json`
  /// (e.g. a self-hosted server, docs/hosting.md). Empty = not set.
  static const String catalogUrlOverride = String.fromEnvironment('QTH_CATALOG_URL');

  /// Default catalogue (contract in .claude/plans/map.md, docs/offline-maps.md):
  /// [catalogUrlOverride] if the build set one, else [defaultCatalogUrl].
  /// The user may still override it with a custom URL in Offline maps.
  static const String catalogUrl = catalogUrlOverride == '' ? defaultCatalogUrl : catalogUrlOverride;

  /// User-Agent of every map download (catalogue, region files, aerial tiles).
  static const String userAgent = 'QTH-Dashboard offline-map downloader (+https://github.com/Larhard/qth-dashboard)';

  /// Connect / idle timeouts (seconds). Idle = no bytes for this long → the
  /// download pauses with an error (resumable).
  static const int connectTimeoutS = 20;
  static const int idleTimeoutS = 60;

  /// Downloads larger than this (bytes) ask "Download N MB? Wi-Fi recommended".
  static const int confirmAboveBytes = 50 * 1000 * 1000;

  /// Kept free on top of what the download needs (bytes).
  static const int freeSpaceMarginBytes = 50 * 1000 * 1000;

  /// Progress is published at most this often (ms) — no timer, checked per chunk.
  static const int progressIntervalMs = 300;

  /// GUGiK aerial photo (orthophoto) offline download: hard cap on tiles per area.
  static const int orthoMaxTiles = 30000;

  /// Deepest zoom the aerial download offers (and its default), and the
  /// shallowest zoom it starts from.
  static const int orthoMaxZoom = 17;
  static const int orthoMinZoom = 8;

  /// Parallel tile requests (workers) and the polite pause after each request (ms).
  static const int orthoParallel = 2;
  static const int orthoDelayMs = 100;

  /// Back-off after a failed tile request: [orthoBackoffBaseMs] × 2^(attempt−1),
  /// capped at [orthoBackoffMaxS]. HTTP 429 / 503 honour `Retry-After` (same
  /// cap) and pause EVERY worker; at most [orthoThrottleRetries] such answers
  /// per tile before the download pauses with an error (resumable).
  static const int orthoBackoffBaseMs = 2000;
  static const int orthoBackoffMaxS = 60;
  static const int orthoThrottleRetries = 6;

  /// Size estimate per aerial tile (JPEG 256 px; measured 6–14 kB at z15–17).
  static const int orthoAvgTileBytes = 12000;

  /// Tiles written per SQLite transaction.
  static const int orthoBatch = 50;

  /// Attempts per tile before the download pauses with an error.
  static const int orthoRetries = 3;

  /// Most entries in the offline-download list (waiting + failed), besides
  /// the active download. Downloads run one at a time, in order.
  static const int maxQueued = 20;
}

/// Playgrounds (OSM leisure=playground): bundled world table, downloadable
/// packs and the explicit online lookup (`services/playground_online.dart`).
abstract final class PlaygroundTuning {
  /// Overpass endpoints for "Find playgrounds around me online", tried in
  /// order: the second only when the first fails (no retry loops). Both send
  /// `Access-Control-Allow-Origin: *`, so the web planner can use them too.
  static const List<String> overpassEndpoints = [
    'https://overpass-api.de/api/interpreter',
    'https://overpass.private.coffee/api/interpreter',
  ];

  /// User-Agent of the online lookup (native; browsers send their own).
  static const String userAgent = 'QTH-Dashboard playground lookup (+https://github.com/Larhard/qth-dashboard)';

  /// Search radius (km) offered by default and the hard cap — keeps the
  /// Overpass query small (a 5 km box is a fraction of a second server-side).
  static const double onlineDefaultRadiusKm = 3;
  static const double onlineMaxRadiusKm = 5;

  /// Server-side `[timeout:]` (s) and the client's total wait per endpoint (s).
  static const int onlineServerTimeoutS = 25;
  static const int onlineClientTimeoutS = 35;

  /// Online results kept on the device (most recent lookups).
  static const int onlineCacheMaxEntries = 20;

  /// A cached lookup younger than this is reused instead of asking again.
  static const Duration onlineCacheFreshAge = Duration(days: 30);

  /// Older than this, a cached lookup is shown as expired (the UI may hide or
  /// grey it). It is never deleted for its age: offline, or when the service
  /// is busy, the newest cached answer is still offered.
  static const Duration onlineCacheExpiredAge = Duration(days: 90);

  /// A cached lookup is reused for a new position within this distance (km)
  /// of its centre, when its radius still covers the requested one.
  static const double onlineCacheReuseKm = 0.5;

  /// "Playgrounds within X m" on a program POI's detail sheet: X when the
  /// program has no point-radius activation zone (then the zone's radius is used).
  static const double nearRadiusM = 500;

  /// Most playgrounds listed by "Playgrounds within X m" / an online lookup.
  static const int nearListMax = 50;
}

/// Estimated activation zone drawn when a program POI is selected
/// (`map/activation_zone.dart`, `map/park_boundary.dart`,
/// `services/activation_zone_service.dart`).
abstract final class ZoneTuning {
  /// Points of a radius-zone circle (one ring; 72 = a vertex every 5°).
  static const int circleSegments = 72;

  /// Fill opacity of the zone (the outline is drawn at full colour). Alpha
  /// only, so night mode stays pure red.
  static const double fillAlpha = 0.16;

  /// Outline width (logical px).
  static const double strokeWidth = 2;

  /// Park boundary lookup (Overpass, only when a park POI is selected and the
  /// device is connected): server-side `[timeout:]` and the client's total
  /// wait per endpoint (s). Short — the user is looking at the sheet.
  static const int parkServerTimeoutS = 15;
  static const int parkClientTimeoutS = 20;

  /// User-Agent of the park lookup (native; browsers send their own).
  static const String userAgent = 'QTH-Dashboard park boundary lookup (+https://github.com/Larhard/qth-dashboard)';

  /// Elements tagged with the reference code are searched within this
  /// distance (m) of the reference point.
  static const int parkTagSearchM = 30000;

  /// A park found by NAME (no reference tag) must contain the reference point
  /// or come within this distance (m) of it.
  static const int parkNameNearM = 1000;

  /// Douglas–Peucker tolerance (m) for drawing a park boundary; doubled until
  /// the shape has at most [parkMaxPoints] points.
  static const double parkSimplifyM = 10;
  static const int parkMaxPoints = 3000;

  /// Boundaries kept on the phone (most recent first) so a park looked up at
  /// home still shows its outline offline in the field.
  static const int parkCacheMaxEntries = 30;

  /// A cached boundary older than this is looked up again when online (the
  /// cached one is kept when that fails).
  static const Duration parkCacheMaxAge = Duration(days: 180);

  /// "No boundary found" answers kept on the phone (most recent first), so
  /// a park without one in OpenStreetMap is not asked again every session;
  /// kept apart from [parkCacheMaxEntries] (they never evict a boundary).
  static const int parkNotFoundMaxEntries = 50;

  /// A saved "not found" older than this is looked up again (OSM gets
  /// edited); the park's Retry always looks up again.
  static const Duration parkNotFoundMaxAge = Duration(days: 30);

  /// Chunk files of the summit-zone data kept parsed (LRU).
  static const int summitChunkCache = 6;

  // ── Pinned zones and their common area (S17) ─────────────────────────────

  /// Most zones that can be pinned at once (the list and the intersection
  /// stay small; the bar says so when the cap is reached).
  static const int maxPinned = 12;

  /// Common area of the pinned zones: stronger fill and outline than a zone.
  static const double commonFillAlpha = 0.42;
  static const double commonStrokeWidth = 3;

  /// Ring around a pinned POI's marker: radius and width (logical px).
  static const double pinRingRadiusPx = 11;
  static const double pinRingStrokePx = 2;

  /// Shapes with more points than this are intersected in a background
  /// isolate on the phone (a 3000-point park ∩ a circle takes ~5 ms on a
  /// PC, several times that on a slow phone).
  static const int backgroundPoints = 800;

  /// "Find overlapping": references whose point is within this distance (m)
  /// of the zone's bounding box are checked.
  static const int overlapSearchM = 5000;

  /// At most this many nearby references are checked (nearest first).
  static const int overlapMaxCandidates = 60;

  /// Park boundaries looked up online per "Find overlapping" tap (nearest
  /// parks first; one Overpass request each unless cached).
  static const int overlapMaxParks = 3;
}

/// Persistent LRU cache of online map tiles (S25 phone, S27 web planner;
/// `lib/map/tile_cache/`, docs/tile-cache.md).
abstract final class TileCacheTuning {
  /// Default size cap (bytes of tile data). Same as
  /// [MapTuning.onlineTileCacheBytes].
  static const int defaultCapBytes = MapTuning.onlineTileCacheBytes;

  /// Caps offered in Settings → Online map cache, in MB (1 MB = 10^6 bytes);
  /// 0 = Off (nothing stored, cache emptied).
  static const List<int> capChoicesMb = [0, 50, 100, 250, 500, 1000, 2000];

  /// Over the cap, least recently used tiles are deleted down to this
  /// fraction of it (one transaction), so eviction does not run per tile.
  static const double trimToFraction = 0.9;

  /// Eviction reads the LRU index in chunks of this many rows.
  static const int trimChunk = 512;

  /// Read times are kept in memory and written in one transaction this long
  /// after the first unwritten read (a one-shot timer in the cache worker,
  /// armed only by tile activity) and when the last map closes.
  static const Duration accessFlushDelay = Duration(seconds: 5);

  /// A stale cached tile is revalidated with the server; when no answer comes
  /// within this time the cached tile is shown instead (offline / weak signal).
  static const Duration revalidateTimeout = Duration(seconds: 4);

  /// Web: how long missing-tile fallbacks are collected for one IndexedDB
  /// read. Offline, the failed requests of a zoom step end in separate
  /// event-loop turns a few ms apart, so a microtask would batch none of
  /// them. One frame; the fallback image is only that much later.
  static const Duration webFallbackWindow = Duration(milliseconds: 16);

  /// How long after going stale a cached tile of these hosts may still be
  /// shown when the server can't be reached (offline, error, timeout); past
  /// that it counts as missing (offline packs / basemap / nothing). Staleness
  /// starts a few days after the fetch (the server's max-age), so this is
  /// ≈ "fetched within the last year". OpenStreetMap's tile policy does not
  /// permit offline use of tile.openstreetmap.org; re-showing tiles the user
  /// viewed is kept bounded (user decision 2026-12-23: a year, as trips are
  /// sometimes planned that far ahead). Hosts not listed: no limit.
  static const Map<String, Duration> staleDisplayLimit = {
    'tile.openstreetmap.org': Duration(days: 365),
  };

  /// Levels of ancestors (lower zooms) of a viewed tile that (a) are marked
  /// "in use" with it (LRU; an ancestor always counts as used a little more
  /// recently than its descendants, so eviction drops deep tiles before the
  /// few, valuable low-zoom ones) and (b) the missing-tile fallback searches
  /// (the highest cached zoom wins). At least the
  /// deepest zoom of any source (≤ 20), i.e. every level down to z0.
  static const int ancestorLevels = 24;

  /// Web: the missing-tile fallback reads the nearest this many ancestor
  /// levels (and the children) in its first IndexedDB transaction; only the
  /// tiles that found nothing there read the rest (down to z0) in a second.
  /// Most misses are served by the first (parents are usually cached), and a
  /// read of every level would fetch the bytes of ~20 tiles per miss.
  static const int webFallbackNearLevels = 4;

  /// A viewed tile whose download has not answered within this time is drawn
  /// from its highest cached ancestor meanwhile (weak signal); the
  /// downloaded tile replaces it when it arrives. Only tiles with nothing to
  /// show do this (no timer work otherwise beyond one timer per loading tile).
  static const Duration pendingFallbackDelay = Duration(milliseconds: 700);

  /// Preload for OpenStreetMap's and OpenTopoMap's tile servers — the
  /// one-line switch. ON by user decision 2026-12-23 (every source): the
  /// area around the view (see [preloadRadius]), throttled and only while
  /// online. The OSM tile usage policy discourages pre-emptive fetching and
  /// OpenTopoMap is a small volunteer server — set false to make both
  /// view-only again. Never a higher zoom than the one viewed, for any source.
  static const bool preloadOsmAndTopo = true;

  /// Preload (lower zooms and a ring around the view) only for these hosts
  /// (and their subdomains): GUGiK's Geoportal (no access restrictions); OSM
  /// / OpenTopoMap per [preloadOsmAndTopo].
  static const Set<String> preloadHosts = {
    'mapy.geoportal.gov.pl',
    if (preloadOsmAndTopo) 'tile.openstreetmap.org',
    if (preloadOsmAndTopo) 'tile.opentopomap.org',
  };

  /// Preload ring at the viewed zoom: the tiles on screen plus this many
  /// tiles around them. Each lower zoom takes the parents of the level above
  /// plus a ring of ceil(previous ring / 2), never less than
  /// [preloadMinRing]: 4 at z, 2 at z−1, 1 at z−2 … z0 (user decision
  /// 2026-12-23; a 3 × 5-tile phone view: 143 tiles at z, ~450 below).
  static const int preloadRadius = 4;

  /// Smallest preload ring at the lower zooms (see [preloadRadius]).
  static const int preloadMinRing = 1;

  /// The preload set is computed this long after the camera stopped moving
  /// (one one-shot timer per settle; nothing while idle).
  static const Duration preloadDebounce = Duration(milliseconds: 400);

  /// Preload requests in flight at once (per map)…
  static const int preloadConcurrency = 2;

  /// …and at least this long between two of them starting (≤ 4 per second),
  /// only while no viewed tile is loading.
  static const Duration preloadInterval = Duration(milliseconds: 250);

  /// After a preload request fails without an answer (offline), preloading
  /// pauses until a viewed tile is downloaded again, or this long has passed
  /// (checked on the next camera move or tile load; no timer).
  static const Duration preloadOfflineRetry = Duration(minutes: 1);

  /// A preloaded, never-viewed tile is stored this much "older" than now in
  /// the LRU order, so eviction drops it before any tile viewed in this
  /// span (an ancestor of a cached tile still counts as used with it).
  /// Viewing it later records it as used normally.
  static const Duration preloadAgeOffset = Duration(days: 365);

  /// Preloading stops when making room for it would evict a tile viewed (or
  /// preloaded) within this span — a small cap does not thrash.
  static const Duration preloadGuardRecent = Duration(minutes: 10);

  /// The cap guard is asked before the first preload request of a view and
  /// again after every this many requests, for this many bytes each time.
  static const int preloadGuardEvery = 16;
  static const int preloadGuardBytes = 16 * 40 * 1000;

  /// Tiles already checked (fresh, fetched or refused) during one map's life
  /// that are not looked up again; cleared when it grows past this.
  static const int preloadCheckedMax = 8192;

  /// Decoded ancestor images kept for the missing-tile fallback (neighbouring
  /// missing tiles usually share an ancestor).
  static const int fallbackImageCacheSize = 8;

  /// Web planner: tile hosts whose tiles go through the IndexedDB cache (and
  /// their subdomains, e.g. a.tile.opentopomap.org). Each was checked to send
  /// `Access-Control-Allow-Origin: *` (fetch() needs it; docs/tile-cache.md).
  /// Any other host loads from the network only, as without a cache.
  static const Set<String> webCacheHosts = {
    'tile.openstreetmap.org',
    'tile.opentopomap.org',
    'mapy.geoportal.gov.pl',
  };

  /// Web planner: the cache stays below this fraction of the browser's free
  /// storage for the site (navigator.storage.estimate: quota − usage, plus
  /// what the cache itself holds), whatever the chosen cap — the offline
  /// planner files share the same quota.
  static const double webQuotaFraction = 0.5;

  /// Web planner: the storage estimate is read again after this many bytes
  /// of tiles were written (and on open / when the dialog opens).
  static const int webQuotaRecheckBytes = 10 * 1000 * 1000;

  /// Web planner: IndexedDB database name.
  static const String webDbName = 'qth_tile_cache';
}

/// "You are in the activation zone" (S24): dashboard badge, map highlight,
/// optional entry alert. Evaluated on GPS fixes only (no timers), from zone
/// shapes already on the device (never a network request).
abstract final class InZoneTuning {
  /// EDGE is shown within max(GPS accuracy, this) of the zone boundary.
  static const double edgeMinM = 25;

  /// Entered (alert) once inside by ≥ the fix's accuracy; left once outside by
  /// ≥ accuracy + this — GPS jitter at the edge does not flap.
  static const double exitExtraM = 10;

  /// Accuracies below this (0 from some devices) count as this.
  static const double minAccuracyM = 5;

  /// A shown status (IN ZONE / EDGE / nothing) changes back only after this
  /// much more movement.
  static const double displayHysteresisM = 5;

  /// Map: highlighted zone outline width (px) and fill alpha.
  static const double mapStrokeWidth = 4;
  static const double mapFillAlpha = 0.10;

  /// Entry alert SnackBar duration.
  static const Duration alertDuration = Duration(seconds: 4);
}

/// Dashboard driving ("glance-and-go") layout, S26. The auto switch runs on the
/// GPS fixes and the existing 1 Hz tick only (no timer of its own).
abstract final class DrivingTuning {
  /// Enter the driving layout at or above this speed…
  static const double enterKmh = 15;

  /// …held for this long (every fix in the span at or above [enterKmh]).
  static const int enterHoldS = 5;

  /// Leave at or below this speed (hysteresis: between the two, no change)…
  static const double exitKmh = 8;

  /// …held for this long, so a red light or a junction does not flip the layout.
  static const int exitHoldS = 20;

  /// No fix for this long counts as stopped: the battery GPS profile has a
  /// distance filter, so a stopped car gets no fixes. Must exceed the battery
  /// profile's fix interval ([GpsTuning.navIntervalBattery]).
  static const int staleAsStoppedS = 60;
}

/// Web planner: cache of built reference tables in the browser's Cache
/// Storage (S22, `lib/services/web_table_cache*.dart`), so a reload restores
/// SOTA / POTA / playgrounds from a binary index instead of re-parsing the
/// TSV. Phone: not used (tables parse in a background isolate).
/// Web planner: big data assets kept in Cache Storage by SHA-256
/// (lib/services/data_assets_web.dart).
abstract final class DataAssetTuning {
  /// Cache Storage name. Bump the suffix to drop every stored file (older
  /// names are deleted by the next prune).
  static const String cacheName = 'qth-data-v2';

  /// The previous store (entries keyed by SHA-256): files found there are
  /// moved over without a download, then it is deleted.
  static const String legacyCacheName = 'qth-data-v1';

  /// Prefix shared by all [cacheName] versions.
  static const String cacheNamePrefix = 'qth-data-';

  /// Path (relative to the page) under which entries are keyed.
  static const String keyPath = 'qth-data/';

  /// After the first file is stored in a visit, entries of other builds are
  /// pruned this much later (off the load's critical path).
  static const Duration pruneDelay = Duration(seconds: 10);
}

abstract final class TableCacheTuning {
  /// Cache Storage name. Bump the suffix to drop every stored table (old
  /// names are deleted on the next write); a change of the binary layout is
  /// covered by `RefTable.binaryFormatVersion` in the entry keys instead.
  static const String cacheName = 'qth-ref-tables-v1';

  /// Prefix shared by all [cacheName] versions (stale ones are deleted).
  static const String cacheNamePrefix = 'qth-ref-tables-';

  /// Path (relative to the page) under which entries are keyed.
  static const String keyPath = 'qth-ref-tables/';

  /// A freshly parsed table is written to the cache this long after its load
  /// finished — not in the load's critical path, and after the cluster index
  /// that follows it (one-shot timer per parsed table, web only).
  static const Duration writeDelay = Duration(seconds: 3);
}

/// Memory budget (2 GB phones, browsers on phones — 2026-12-26).
abstract final class MemoryTuning {
  /// Decoded-image cache (map tiles): Flutter's default is 100 MB / 1000
  /// images, held in native / wasm memory. 48 MB ≈ 190 tiles of 256 px —
  /// several screens of a few layers.
  static const int imageCacheBytes = 48 << 20;
  static const int imageCacheCount = 300;
  // Applied by applyMemoryCaps() (lib/services/memory_caps.dart): this file
  // stays free of Flutter imports (the pure-Dart build tools use it).
}

/// Web planner offline mode (S22 part B: web/qth_sw.js, web/qth_offline.js,
/// `lib/planner/planner_offline.dart`). Phone: not used.
abstract final class WebOfflineTuning {
  /// The download dialog redraws its progress at most this often (the
  /// browser reports every finished file: ~1 100 for the zone group).
  static const Duration progressRepaintInterval = Duration(milliseconds: 100);
}
