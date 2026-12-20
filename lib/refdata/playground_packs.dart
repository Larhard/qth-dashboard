/// Which countries make up each playground data pack. Pure Dart — used by
/// `tool/fetch_playgrounds.dart` (and its tests) to build the packs.
///
/// * `world` is BUNDLED in the app (assets/refs/playground.tsv): the union of
///   every regional pack below ([worldPlaygroundPack]).
/// * `world` is ALSO published as a pack (same bytes, id "playground-world")
///   so the built-in data can be updated without an app release.
/// * The regional packs ([playgroundPacks]: europe, north-america, …) are
///   still built and may be published as downloadable POI packs (catalogue
///   entries of kind "poi", see `models/map_catalog.dart` and
///   `docs/playgrounds.md`), but a phone with the world table never uses
///   them: the world table already contains their rows (see
///   `selectPackSources` in `poi_pack.dart`).
///
/// Each country belongs to exactly one regional pack (guarded by a test), so
/// regional packs don't overlap except for the odd playground straddling a
/// border. Codes are ISO 3166-1 alpha-2 (OSM `ISO3166-1` on the country
/// boundary; "XK" = Kosovo as tagged in OSM).
library;

class PlaygroundPack {
  final String id;
  final String name;
  final List<String> countries;

  /// Rough size estimate (rows) from the 2026-12 OSM totals — for planning
  /// and the docs; the real numbers come from the build.
  final int estimatedRows;

  const PlaygroundPack(this.id, this.name, this.countries, this.estimatedRows);

  bool get bundled => id == bundledPlaygroundPack;
}

/// The pack shipped inside the app.
const bundledPlaygroundPack = 'world';

/// The bundled pack: every country of every regional pack, built by one
/// streaming merge of the cached per-country files (no extra download).
final worldPlaygroundPack = PlaygroundPack(
  bundledPlaygroundPack,
  'World',
  [for (final p in playgroundPacks) ...p.countries],
  playgroundPacks.fold(0, (s, p) => s + p.estimatedRows),
);

/// "Europe": EU 27 + EEA (IS, LI, NO) + CH + UK + the
/// Western Balkans + UA, MD, BY, the microstates and the Crown dependencies /
/// Faroe / Gibraltar / Åland. Russia, Turkey and the Caucasus are in other
/// packs (they would add most of their size outside Europe).
const playgroundPacks = <PlaygroundPack>[
  PlaygroundPack('europe', 'Europe', [
    // EU 27
    'AT', 'BE', 'BG', 'HR', 'CY', 'CZ', 'DK', 'EE', 'FI', 'FR', 'DE', 'GR', 'HU', 'IE',
    'IT', 'LV', 'LT', 'LU', 'MT', 'NL', 'PL', 'PT', 'RO', 'SK', 'SI', 'ES', 'SE',
    // EEA / EFTA, UK
    'IS', 'LI', 'NO', 'CH', 'GB',
    // Western Balkans
    'AL', 'BA', 'ME', 'MK', 'RS', 'XK',
    // Eastern Europe
    'UA', 'MD', 'BY',
    // Microstates, dependencies
    'AD', 'MC', 'SM', 'VA', 'FO', 'GI', 'IM', 'JE', 'GG', 'AX',
  ], 620000),
  PlaygroundPack('north-america', 'North America', ['US', 'CA', 'GL', 'BM', 'PM'], 120000),
  PlaygroundPack('latin-america', 'Latin America & Caribbean', [
    'MX', 'GT', 'BZ', 'SV', 'HN', 'NI', 'CR', 'PA',
    'CU', 'JM', 'HT', 'DO', 'PR', 'BS', 'TT', 'BB', 'AG', 'DM', 'GD', 'KN', 'LC', 'VC',
    'AW', 'CW', 'BQ', 'SX', 'KY', 'TC', 'VG', 'VI', 'AI', 'MS', 'GP', 'MQ', 'BL', 'MF',
    'AR', 'BO', 'BR', 'CL', 'CO', 'EC', 'GY', 'PY', 'PE', 'SR', 'UY', 'VE', 'GF', 'FK',
  ], 45000),
  PlaygroundPack('russia-central-asia', 'Russia, Caucasus & Central Asia', [
    'RU', 'GE', 'AM', 'AZ', 'KZ', 'UZ', 'KG', 'TJ', 'TM', 'MN',
  ], 110000),
  PlaygroundPack('middle-east-south-asia', 'Middle East & South Asia', [
    'TR', 'IL', 'PS', 'LB', 'SY', 'JO', 'IQ', 'IR', 'SA', 'AE', 'QA', 'BH', 'KW', 'OM', 'YE',
    'AF', 'PK', 'IN', 'NP', 'BT', 'BD', 'LK', 'MV',
  ], 30000),
  PlaygroundPack('east-asia', 'East Asia', ['CN', 'JP', 'KR', 'KP', 'TW', 'HK', 'MO'], 60000),
  PlaygroundPack('southeast-asia', 'Southeast Asia', [
    'VN', 'LA', 'KH', 'TH', 'MM', 'MY', 'SG', 'ID', 'PH', 'BN', 'TL',
  ], 12000),
  PlaygroundPack('africa', 'Africa', [
    'DZ', 'AO', 'BJ', 'BW', 'BF', 'BI', 'CV', 'CM', 'CF', 'TD', 'KM', 'CG', 'CD', 'CI', 'DJ',
    'EG', 'GQ', 'ER', 'SZ', 'ET', 'GA', 'GM', 'GH', 'GN', 'GW', 'KE', 'LS', 'LR', 'LY', 'MG',
    'MW', 'ML', 'MR', 'MU', 'MA', 'MZ', 'NA', 'NE', 'NG', 'RW', 'ST', 'SN', 'SC', 'SL', 'SO',
    'ZA', 'SS', 'SD', 'TZ', 'TG', 'TN', 'UG', 'EH', 'ZM', 'ZW', 'RE', 'YT', 'SH',
  ], 15000),
  PlaygroundPack('oceania', 'Australia & Oceania', [
    'AU', 'NZ', 'PG', 'FJ', 'SB', 'VU', 'NC', 'PF', 'WS', 'TO', 'KI', 'FM', 'MH', 'PW', 'NR',
    'TV', 'CK', 'NU', 'GU', 'MP', 'AS', 'WF', 'NF', 'TK', 'PN',
  ], 35000),
];

/// The pack with [id]: `world` ([worldPlaygroundPack]) or a regional one.
PlaygroundPack? playgroundPack(String id) {
  if (id == bundledPlaygroundPack) return worldPlaygroundPack;
  for (final p in playgroundPacks) {
    if (p.id == id) return p;
  }
  return null;
}

/// File name of the bundled table in `assets/refs/`.
const bundledPlaygroundAsset = 'playground.tsv';

/// File name of a published pack (also the world pack's, identical to the
/// bundled table, so phones can update it between app releases).
String playgroundPackFileName(String packId) => 'playground-$packId.tsv.gz';
