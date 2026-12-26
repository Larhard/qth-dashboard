import 'package:flutter/material.dart' show Color, Colors;
import '../models/poi_category.dart';

/// The app's single colour source of truth.
///
/// Two palettes, two different design principles:
///   • NIGHT (`kN*`) is a pure-red BRIGHTNESS RAMP — every value has green = 0x00
///     and blue = 0x00 (it lies on #000000 → #FF0000).  This is non-negotiable:
///     any green/blue light destroys night-adapted (rod) vision.  Prominence is
///     expressed by brightness alone (kN0 brightest … kN4 dimmest).
///   • DAY (`kD*`) is SEMANTIC — hue encodes data type (green = GPS, amber = MGRS,
///     cyan = port, red = emergency, orange = nav …).
///
/// Because the two principles differ, the day→night mapping is CONTEXTUAL: the
/// same day hue maps to whichever ramp brightness fits its prominence in that
/// spot.  [Palette] centralizes those decisions as named semantic roles so the
/// rules live in ONE place instead of scattered `dayMode ? kD.. : kN..` ternaries.
///
/// RULES:
///   • No raw `Color(0x…)` literals anywhere outside this file.
///   • Resolve colours through a [Palette] (`Palette.of(dayMode).textPrimary`).
///     Use [Palette.pick] only for a genuine one-off the named roles don't cover.
///   • Every value a [Palette] returns in night mode is a `kN*` (or Colors.black /
///     Colors.transparent) — so night-vision safety is enforced by construction.

// ── Night-mode palette (STRICT pure red — G=00, B=00) ───────────────────────
const kN0     = Color(0xFFFF0000); // brightest  — emergency / destructive / north
const kN1     = Color(0xFFCC0000); // primary    — main text, active icons
const kN2     = Color(0xFF9A0000); // secondary  — labels, sub-icons
const kN3     = Color(0xFF770000); // tertiary   — metadata, captions
const kN4     = Color(0xFF4A0000); // very dim   — hints, disabled
const kNBg    = Color(0xFF1A0000); // tile / card background
const kNDiv   = Color(0xFF250000); // dividers, borders
const kNSheet = Color(0xFF0A0000); // modal / bottom-sheet background

// ── Day-mode palette (semantic — hue = data type) ───────────────────────────
// Neutral text hierarchy (on dark panel surfaces)
const kDFg0 = Color(0xFFFFFFFF); // primary   — headings, primary values
const kDFg1 = Color(0xFFEEEEEE); // secondary — sub-values
const kDFg2 = Color(0xFFCCCCCC); // tertiary  — speed, altitude, accuracy
const kDFg3 = Color(0xFF888888); // dim       — labels, inactive icons
const kDFg4 = Color(0xFF666666); // very dim  — hints, disabled text

// Heading / GPS — green family (also: IARU locator, UTC clock, north marker)
const kDGps  = Color(0xFF55DD55); // GPS heading · IARU locator · UTC time
const kDGpsL = Color(0xFF3DBF3D); // GPS / locator sub-label

// TRK (smoothed track bearing) — clear golden yellow, distinct from GPS green
const kDTrk  = Color(0xFFDDCC00);

// Emergency / MOB — red family
const kDEmg  = Color(0xFFFF3333); // MOB name, arrow, highlight
const kDEmgS = Color(0xFFDD3333); // MOB coordinates (softer red)
const kDEmgBg= Color(0xFFB71C1C); // MOB card background

// Stale / warning indicator — orange-red
const kDStale= Color(0xFFFF7043);

// Navigation waypoint — deep-orange family
const kDNav  = Color(0xFFFF6E40); // nav waypoint name / arrow
const kDNavL = Color(0xFFFF8F00); // nav waypoint sub-text / label

// MGRS · local time · amber accents — orange-amber family
const kDAmb  = Color(0xFFFFA726); // MGRS value, local time, save-lock
const kDAmbs = Color(0xFFE65100); // MGRS label, local-time label, large-city sub

// City location tiers
const kDCityL = Color(0xFFFF9800); // large city — orange
const kDCityP = Color(0xFFFFD740); // precise city — amber (also: warnings)
const kDCityD = Color(0xFFC6FF00); // detailed city — lime
const kDCityDS= Color(0xFFAEEA00); // detailed city sub — lime-dark

// Port / water features — cyan family
const kDPort  = Color(0xFF00E5FF); // port name, live-lock badge
const kDPortL = Color(0xFF00ACC1); // port sub-text, live-lock label

// UI chrome (on the app's dark-panel surface)
const kDDiv    = Color(0xFF1A1A1A); // dividers, separators
const kDBrd    = Color(0xFF333333); // input / tile borders
const kDFoc    = Color(0xFF555555); // focused input border
const kDSheetBg= Color(0xFF111111); // modal / bottom-sheet background
const kDSnackBg= Color(0xFF1C1C1C); // floating snackbar background

// Amateur-radio "on the air" programs and everyday places (reworked
// 2026-12-26). Families share a hue range so related programs look related:
// summits violet/magenta, water cyan/blue, nature green, structures stone and
// earth, lighthouses beacon cream/gold; settlements keep orange-amber-lime.
// Picked by CIEDE2000: every pair >= 12 apart (>= 14 across families), all
// light enough for the black cluster count (>= 6:1) and visible on light
// tiles; test/palette_test.dart guards the distances.
const kDSota  = Color(0xFFA978DF); // violet          — summits (summit family)
const kDGma   = Color(0xFFFC20F1); // magenta         — GMA mountains (summit family)
const kDPota  = Color(0xFF2EB86B); // green           — parks (nature family)
const kDWwff  = Color(0xFF93E28C); // light green     — flora & fauna (nature family)
const kDIota  = Color(0xFF92B0F4); // light blue      — islands (water family)
const kDLlota = Color(0xFF11B1F1); // azure           — lakes & lagoons (water family)
const kDBota  = Color(0xFFBAB797); // concrete khaki  — bunkers (structure family)
const kDTota  = Color(0xFFA1AEB2); // steel grey      — towers (structure family)
const kDWca   = Color(0xFFB77E52); // castle brown    — castles (structure family)
const kDHema  = Color(0xFFD4A9F1); // lavender        — hills (summit family)
const kDSbw   = Color(0xFFF6CBE8); // pale orchid     — Saxony summits (summit family)
const kDZlota = Color(0xFFA2F1DC); // mint            — New Zealand (nature family)
const kDGia   = Color(0xFF5686FF); // island blue     — GMA islands (water family, IOTA's pair)
const kDMota  = Color(0xFFE4AE93); // brick pink      — mills (structure family)
const kDSiota = Color(0xFFA09261); // grain olive     — silos (structure family)
const kDArlhs = Color(0xFFFEFEBE); // beacon cream    — lighthouses (ARLHS)
const kDWlota = Color(0xFFC99E1D); // beacon gold     — lighthouses (WLOTA)
// Everyday places
const kDPlay  = Color(0xFFFB5695); // playful pink    — playgrounds (OSM)

// Shelter-quality "good" tier — mid green between kDGps and kDTrk (port info)
const kDShelterGood = Color(0xFF9CCC65);

// Debug-screen surfaces (4-tab sensor view only)
const kDDebugPanel  = Color(0xFF0A0A0A); // near-black tab panel background
const kDDebugDotOld = Color(0xFF2A3A2A); // faded "old" track dot

// Day-only tinted form surfaces (waypoint editor)
const kDFormBg = Color(0xFF1A2A1A); // green-tinted text-field background
const kDSaveBg = Color(0xFF1A3A1A); // green-tinted save-button background

// Maidenhead locator precision tiers (debug / locator display only)
const kDGpsM6  = Color(0xFF69F0AE); // 6-char Maidenhead (~12 km)
const kDGpsM4  = Color(0xFF80CBC4); // 4-char Maidenhead (field)

// Emergency card border ring — shown during hold-to-clear animation
const kDEmgRing    = Color(0xFF4A1515); // day: active progress ring
const kDEmgRingDim = Color(0xFF3D1212); // day: idle ring
const kNEmgRing    = Color(0xFF2A0000); // night: active progress ring (pure red)
const kNEmgRingDim = Color(0xFF1A0000); // night: idle ring (pure red)
const kDEmgArc     = Color(0xFFFF6666); // day: arc animation end colour
// Day anchor-alarm strobe: kDEmg at 90 %, its 55 % hint, and white-38 % hint on it.
const kDEmgAlarmBg     = Color(0xE6FF3333);
const kDEmgAlarmHint   = Color(0x8CFF3333);
const kDAlarmHintOnRed = Color(0x62FFFFFF);
const kNEmgArc     = Color(0xFFAA0000); // night: arc animation end colour (pure red)

// Map (lib/map/) — a dark chart in day mode so it sits with the rest of the UI;
// night mode uses only the kN* ramp (plus black) like everything else.
const kDMapWater  = Color(0xFF0B1E33); // sea / background (also lakes)
const kDMapLand   = Color(0xFF1E2A1C); // land fill — dark olive
const kDMapRiver  = Color(0xFF3A78B5); // rivers
const kDMapCoast  = Color(0xFF6A9CCB); // coastline stroke
const kDMapBorder = Color(0xFF9E7B5A); // country borders
const kDMapAccuracy = Color(0x3355DD55); // GPS accuracy disc (translucent kDGps)
const kNMapAccuracy = Color(0x40CC0000); // night accuracy disc (translucent kN1 — still pure red)

/// Resolves a semantic colour role to a concrete colour for the current mode.
///
/// Construct cheaply per build: `final p = Palette.of(_dayMode);`.  Each getter
/// is the SINGLE definition of that role's day and night colour — change it here
/// and every screen follows.  Night values are always `kN*` (or black), so the
/// pure-red rule cannot be violated by a call site.
// Band-plan segment types (lib/widgets/bandplan_screen.dart). Night mode uses
// the red ramp and tells the types apart by brightness + hatching instead.
const kDBandCw  = Color(0xFF4FC3F7); // CW
const kDBandNb  = Color(0xFF4DB6AC); // narrow digital
const kDBandDig = Color(0xFF9575CD); // digital / unattended
const kDBandAll = Color(0xFF81C784); // all modes (SSB)
const kDBandFm  = Color(0xFFFFB74D); // FM simplex
const kDBandRep = Color(0xFFFF8A65); // repeaters
const kDBandBcn = Color(0xFFFFF176); // beacons
const kDBandSat = Color(0xFFF06292); // satellites
const kDBandX   = Color(0xFF90A4AE); // special (guard band, ATV, links)

class Palette {
  final bool day;
  const Palette(this.day);

  // Two const singletons → resolving a Palette never allocates, so it is free to
  // call `Palette.of(dayMode)` (or a `_pal` getter) anywhere, including per build.
  static const _day = Palette(true);
  static const _night = Palette(false);
  factory Palette.of(bool day) => day ? _day : _night;

  /// Escape hatch for a genuine one-off the named roles don't cover.  The night
  /// colour MUST be a `kN*`/black/transparent value (pure-red rule).  Prefer a
  /// named role; reach for this only when a role would be arbitrary.
  Color pick(Color dayColor, Color nightColor) => day ? dayColor : nightColor;

  // Neutral text hierarchy
  Color get textPrimary   => day ? kDFg0 : kN1;
  Color get textSecondary => day ? kDFg1 : kN2;
  Color get textTertiary  => day ? kDFg2 : kN2;
  Color get textDim       => day ? kDFg3 : kN3;
  Color get textFaint     => day ? kDFg4 : kN4;

  // Semantic data colours (day = hue, night = position on the red brightness ramp)
  Color get gps        => day ? kDGps   : kN1;
  Color get gpsLabel   => day ? kDGpsL  : kN3;
  Color get trk        => day ? kDTrk   : kN2;
  Color get emergency  => day ? kDEmg   : kN0;
  Color get nav        => day ? kDNav   : kN1;
  Color get navLabel   => day ? kDNavL  : kN2; // night: kN3 read as disabled (2026-12-26)
  Color get stale      => day ? kDStale : kN1;
  Color get amber      => day ? kDAmb   : kN2;
  Color get amberLabel => day ? kDAmbs  : kN3;
  Color get port       => day ? kDPort  : kN1;
  Color get portLabel  => day ? kDPortL : kN2;

  // Surfaces & chrome
  Color get tileBg  => day ? Colors.black : kNBg;
  Color get cardBg  => day ? kDSheetBg : kNBg;
  Color get sheetBg => day ? kDSheetBg : kNSheet;
  Color get snackBg => day ? kDSnackBg : kNBg;
  Color get divider => day ? kDDiv : kNDiv;
  Color get border  => day ? kDBrd : kNDiv;
  Color get focus   => day ? kDFoc : kN4;

  // Ink ripple / tap highlight (kept subtle; night stays on the red ramp)
  Color get rippleMuted => day ? kDFg3 : kN2;

  // NIGHT BRIGHTNESS RULE: prominence comes from bright TEXT and thin OUTLINES,
  // never from large areas lit with kN0 / kN1 — a solid bright block is the
  // brightest thing on a black screen and glares (test/night_pixels_test.dart).

  // Emergency tag (bandplan EMCOM centres, `[[x]]` in notes). Day: inverted
  // solid tag (black on the emergency red). Night: kN0 text + kN0 outline on
  // the dim card fill — still the most prominent item, without a lit block.
  Color get emergencyTagFill   => day ? kDEmg : kNBg;
  Color get emergencyTagText   => day ? Colors.black : kN0;
  Color get emergencyTagBorder => day ? kDEmg : kN0;

  // Primary action button ("Navigate here", "Navigate"). Day: solid nav fill
  // with black text. Night: dim fill + kN2 outline, kN1 text.
  Color get actionFill   => day ? kDNav : kNBg;
  Color get actionText   => day ? Colors.black : kN1;
  Color get actionBorder => day ? kDNav : kN2;

  // Anchor ALARM strobe, two phases ([lit] = the phase showing the bright
  // emergency text). Night: black ↔ kN4 (never a full-screen kN0 fill) with kN0
  // text in both phases; the siren and the blinking fill carry the alarm.
  Color alarmBg(bool lit) => lit ? (day ? kDFg0 : Colors.black) : (day ? kDEmgAlarmBg : kN4);
  Color alarmFg(bool lit) => lit ? emergency : (day ? kDFg0 : kN0);
  Color alarmHint(bool lit) => lit ? (day ? kDEmgAlarmHint : kN3) : (day ? kDAlarmHintOnRed : kN2);

  // Nearby-POI categories (cities, ports, ham-radio programs). Night collapses to
  // the red ramp like every other role; the category tag carries the identity.
  Color poi(PoiCategory c) => day ? _poiDay(c) : kN2;
  Color poiSub(PoiCategory c) => day ? _poiSubDay(c) : kN3;

  static Color _poiDay(PoiCategory c) => switch (c) {
        PoiCategory.cityLarge    => kDCityL,
        PoiCategory.cityRegional => kDCityP,
        PoiCategory.cityLocal    => kDCityD,
        PoiCategory.port         => kDPort,
        PoiCategory.sota         => kDSota,
        PoiCategory.gma          => kDGma,
        PoiCategory.pota         => kDPota,
        PoiCategory.wwff         => kDWwff,
        PoiCategory.iota         => kDIota,
        PoiCategory.llota        => kDLlota,
        PoiCategory.bota         => kDBota,
        PoiCategory.tota         => kDTota,
        PoiCategory.wca          => kDWca,
        PoiCategory.hema         => kDHema,
        PoiCategory.sbw          => kDSbw,
        PoiCategory.zlota        => kDZlota,
        PoiCategory.gia          => kDGia,
        PoiCategory.mota         => kDMota,
        PoiCategory.siota        => kDSiota,
        PoiCategory.arlhs        => kDArlhs,
        PoiCategory.wlota        => kDWlota,
        PoiCategory.playground   => kDPlay,
      };

  // Sub-text keeps each city tier's established companion colour; ham programs
  // use a dimmed version of their hue.
  static Color _poiSubDay(PoiCategory c) => switch (c) {
        PoiCategory.cityLarge    => kDAmbs,
        PoiCategory.cityRegional => kDAmb,
        PoiCategory.cityLocal    => kDCityDS,
        PoiCategory.port         => kDPortL,
        _                        => _poiDay(c).withValues(alpha: 0.75),
      };

  // Map (lib/map/). Basemap fills/lines, then overlays drawn on top of it.
  Color get mapWater    => day ? kDMapWater : Colors.black;
  Color get mapLand     => day ? kDMapLand : kNBg;
  Color get mapLake     => day ? kDMapWater : Colors.black;
  Color get mapRiver    => day ? kDMapRiver : kN4;
  Color get mapCoast    => day ? kDMapCoast : kN3;
  Color get mapBorder   => day ? kDMapBorder : kN4;
  Color get mapPosition => day ? kDGps : kN0;        // own position + heading arrow
  Color get mapAccuracy => day ? kDMapAccuracy : kNMapAccuracy;
  Color get mapRoute    => day ? kDNav : kN1;        // line to the active target
  // Every map waypoint, MOB included, is the MOB marker in the emergency red
  // (user decision 2026-12-26); the name tells them apart.
  Color get mapWaypoint => emergency;
  Color get mapAnchor   => day ? kDAmb : kN2;        // anchor swing circle
  Color get mapLabel    => day ? kDFg1 : kN2;        // waypoint / POI tags
  Color get mapLabelHalo => Colors.black;            // outline under POI tags (readable on light tiles)
  Color get mapClusterText => Colors.black;          // count inside a POI bubble
  Color get mapAttributionBg => day ? kDSheetBg : kNSheet;
  Color get mapAttributionText => day ? kDFg2 : kN3;
  Color get mapZoneCommon => day ? kDCityP : kN0;    // common area of pinned zones
  Color get mapZonePin    => day ? kDFg0 : kN1;      // ring around a pinned POI
  Color get mapZoneInside => day ? kDGps : kN0;      // zone you are in (S24): map outline
  Color get inZoneOnBadge => Colors.black;           // text on the filled IN ZONE badge

  // Band-plan segment fill by type (cw, nb, dig, all, fm, rep, bcn, sat, x).
  Color bandSegment(String type) => switch (type) {
        'cw'  => day ? kDBandCw  : kN1,
        'nb'  => day ? kDBandNb  : kN2,
        'dig' => day ? kDBandDig : kN3,
        'all' => day ? kDBandAll : kN2,
        'fm'  => day ? kDBandFm  : kN1,
        'rep' => day ? kDBandRep : kN3,
        'bcn' => day ? kDBandBcn : kN0,
        'sat' => day ? kDBandSat : kN2,
        _     => day ? kDBandX   : kN4,
      };

  // Hold-to-clear / progress ring animation endpoints
  Color get ringIdle   => day ? kDEmgRingDim : kNEmgRingDim;
  Color get ringActive => day ? kDEmgRing : kNEmgRing;
  Color get ringArc    => day ? kDEmgArc : kNEmgArc;

  // Compass dial (S26): ring/ticks/E-S-W letters and the N marker.
  Color get dialRing => day ? kDFg1 : kN2;
  Color get dialNorth => day ? kDEmg : kN0;
}
