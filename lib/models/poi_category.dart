/// Every category of point of interest the dashboard can show as "nearby".
///
/// Pure Dart (no Flutter) — shared with the `tool/fetch_refs.dart` build tool.
/// Colours live in `theme/palette.dart` (the colour source of truth); activation
/// rules in `refdata/activation_rules.dart`; download URLs in
/// `config/ref_sources.dart`.
library;

/// [amenity]: everyday places from a bundled table (playgrounds) — loaded
/// like a program's reference table (ReferenceService / RefTable) but NOT an
/// award program: no activations, no "Update via network", not in
/// [PoiCategory.references].
enum PoiKind { city, port, reference, amenity }

enum PoiCategory {
  // ── Places ─────────────────────────────────────────────────────────────────
  cityLarge('city_large', 'Cities — large', 'METRO', PoiKind.city),
  cityRegional('city_regional', 'Cities — regional', 'CITY', PoiKind.city),
  cityLocal('city_local', 'Towns — local', 'TOWN', PoiKind.city),
  port('port', 'Ports & marinas', 'PORT', PoiKind.port),

  // ── Amateur-radio "on the air" programs ────────────────────────────────────
  sota('sota', 'SOTA — Summits', 'SOTA', PoiKind.reference),
  gma('gma', 'GMA — Global Mountain Activity', 'GMA', PoiKind.reference),
  hema('hema', 'HEMA — Hills (HuMPs)', 'HEMA', PoiKind.reference),
  sbw('sbw', 'SBW — Saxony summits', 'SBW', PoiKind.reference),
  pota('pota', 'POTA — Parks', 'POTA', PoiKind.reference),
  wwff('wwff', 'WWFF — Flora & Fauna', 'WWFF', PoiKind.reference),
  zlota('zlota', 'ZLOTA — New Zealand', 'ZLOTA', PoiKind.reference),
  iota('iota', 'IOTA — Islands', 'IOTA', PoiKind.reference),
  gia('gia', 'GIA — GMA Islands', 'GIA', PoiKind.reference),
  llota('llota', 'LLOTA — Lakes & Lagoons', 'LLOTA', PoiKind.reference),
  bota('bota', 'BOTA — Bunkers', 'BOTA', PoiKind.reference),
  tota('tota', 'TOTA — Towers', 'TOTA', PoiKind.reference),
  wca('wca', 'COTA — Castles (WCA)', 'WCA', PoiKind.reference),
  mota('mota', 'MOTA — Mills', 'MOTA', PoiKind.reference),
  siota('siota', 'SiOTA — Silos (VK)', 'SIOTA', PoiKind.reference),
  arlhs('arlhs', 'ARLHS — Lighthouses', 'ARLHS', PoiKind.reference),
  wlota('wlota', 'WLOTA — Lighthouses', 'WLOTA', PoiKind.reference),

  // ── Everyday places (bundled tables, not award programs) ───────────────────
  /// OpenStreetMap `leisure=playground`. Europe is bundled; the rest of the
  /// world comes as downloadable POI packs merged into the same table
  /// (see `docs/playgrounds.md`).
  playground('playground', 'Playgrounds', 'PLAY', PoiKind.amenity);

  /// Stable id — used for persistence, asset file names, and the build tool.
  final String id;
  final String label;
  /// Short tag shown next to an entry (list view, overlay, dashboard).
  final String tag;
  final PoiKind kind;

  const PoiCategory(this.id, this.label, this.tag, this.kind);

  bool get isReference => kind == PoiKind.reference;

  /// Data comes from a [RefTable] loaded by ReferenceService (programs and
  /// amenities such as playgrounds) rather than the city / port lists.
  bool get hasRefTable => kind == PoiKind.reference || kind == PoiKind.amenity;

  /// The table can be extended by downloadable POI packs (offline-map
  /// catalogue entries of kind "poi"), merged with the bundled file.
  bool get supportsPacks => this == playground;

  /// Data derived from OpenStreetMap (ODbL): shown on a map, the attribution
  /// line credits OpenStreetMap even over a non-OSM basemap.
  bool get isOsmDerived => this == playground;

  static PoiCategory? byId(String id) {
    for (final c in values) {
      if (c.id == id) return c;
    }
    return null;
  }

  static List<PoiCategory> get references =>
      values.where((c) => c.isReference).toList(growable: false);

  /// Every category backed by a reference-format table ([hasRefTable]).
  static List<PoiCategory> get tableBacked =>
      values.where((c) => c.hasRefTable).toList(growable: false);
}
