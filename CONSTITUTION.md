# QTH Dashboard — Project Constitution

> **Vibe-coded.** This project was built interactively with AI assistance.
> No formal testing, safety audit, or regulatory review has been performed.
> Never rely on this app as your sole means of navigation.

---

## 1. Project Vision

QTH Dashboard is a high-reliability Android navigation dashboard for people who
need precise, glanceable positional awareness in demanding conditions — aboard a
vessel at night, on a mountain summit with wet gloves, driving in an emergency,
or operating in the field as the last radio link.

The design philosophy can be summarised in three words: **fast, safe, honest**.

* **Fast** — every critical value is readable in under one second without
  interaction. No menus before the bearing to your MOB waypoint.
* **Safe** — the night mode never emits blue or green light that destroys
  night-adapted vision. The interface is operable one-handed in rough conditions.
  No feature that could cause a driver to look away from the road for more than
  a glance is accessible while driving.
* **Honest** — the heading display shows `---` rather than a plausible-looking
  MAG reading when the user is in GPS/TRK mode and data has not yet arrived.
  Alarms are as loud and disturbing as the hardware permits regardless of
  silent/mute/DND settings.

---

## 2. Use Cases

### 2.1 Ham Radio (SOTA · POTA · IOTA · EMCOM)

| Need | Feature |
|---|---|
| Grid-square for logging | IARU/Maidenhead 8-char display, live |
| Bearing and distance to designated spot | Waypoint navigation card |
| Emergency locator for rescue relay | MOB one-tap, coordinatesinstantly visible |
| Night operating with red-only lighting | Night mode (pure red palette) |
| Battery saving on summit | Screen-off GPS pause; compass/timer halt |
| EMCOM rendezvous at grid | Named waypoints, GPX import/export |

EMCOM deployments often rely on the phone as the only navigation device.
All critical data (coordinates, locator, bearing, distance) must be visible
simultaneously on a single screen without scrolling.

### 2.2 Marine / Sailing

| Need | Feature |
|---|---|
| Night watch — no white light | Night mode: only wavelengths >600 nm |
| Port/VHF data | Port mode city layer with VHF channel |
| Bearing/distance to anchorage | Waypoint card with relative ring |
| Anchor dragging alarm | Anchor alarm with two levels + GPS-loss escalation |
| MOB at sea | Instant MOB button, always visible at bottom |
| Pocket the phone safely | Proximity-based screen dim with charger bypass |
| Wake from lock on alarm | Screen wake-lock + `setShowWhenLocked` |

Night-sailing imposes a hard rule: **no white, green, blue, or amber at any
brightness**. The night palette is a single red hue family varying only in
brightness — exactly as the rod cells at the edge of the retina respond to
long-wavelength light without losing dark adaptation.

**Anchor alarm requirements:**
- Level 1 (Warning): gentle double vibration + audible beep, every ~8 s.
  Sounds at any volume level including silent mode.
- Level 2 (Alarm): maximum-volume dissonant siren, continuous vibration,
  flashlight strobe, full-screen blink. Sounds regardless of mute/DND/lock state.
- GPS loss: 60 s → Level 1, 180 s → Level 2. Stationary GPS keep-alive every 20 s.

### 2.3 Driving (including Emergency Services)

**Prime directive: the driver must never be distracted.**

Rules enforced by the design:
- The anchor alarm setup requires long-press in the Waypoints screen — it cannot
  be triggered while a thumb is resting on the main screen.
- No setup dialogs are surfaced from the primary navigation display.
- MOB tapping is intentional (single tap), but the 3-second clear hold prevents
  accidental clear while driving.
- Font hierarchy ensures heading, speed, and coordinates are readable at a glance
  without head movement.
- Wind-rose and arrow mode both work at a glance without reading a label.

In driving use the heading source auto-switches: GPS at ≥5.4 km/h, TRK while
in motion below that threshold, and — **critically** — shows `---` with TRK
colour before any track data exists, never silently using MAG.

### 2.4 Hiking (battery saving · rugged)

- GPS stream is **cancelled** when the screen turns off (SAVE mode, default).
- Compass, stale timer, city lookups are **paused** on screen-off.
- GPS-on-lock mode allows optional background GPS (foreground service) for
  real-time tracking, with explicit user opt-in.
- Proximity sensor pocket lock prevents accidental button presses when the phone
  is stored without activating the keyguard (biometrics still work instantly).
- 0.5° compass threshold gate: no unnecessary redraws when standing still.
- City lookup threshold: 100 m movement before recalculating.
- All timers resume within one frame of screen-on; no stale data.

---

## 3. Supported Resolutions & Layout Rules

### Mandatory resolutions

| Device | Resolution | Logical pixels (approx) |
|---|---|---|
| Ulefone Armor Mini 20T Pro | 720 × 1600 px | 360 × 800 dp |
| Google Pixel 6a | 1080 × 2400 px | 411 × 914 dp |

Both portrait and landscape orientations must be supported at both resolutions.

### The no-scroll layout contract (CRITICAL)

The main dashboard **never scrolls and never overflows** — it must be fully
glanceable while driving. This is guaranteed by a three-zone structure, used
identically in portrait (vertical Column) and landscape (right column):

```
FIXED top     →  heading + coordinates   (always full size, always visible)
ADAPTIVE mid  →  city + nav + anchor      (shrinks uniformly to fit leftover space)
FIXED bottom  →  MOB                       (always full size, always reachable)
```

- The adaptive middle is wrapped by **`AdaptiveMiddle`** (`lib/widgets/dashboard_layout.dart`) —
  `Expanded → LayoutBuilder → FittedBox(scaleDown) → SizedBox(width) → Column`.
  It renders at natural size when there's room and **shrinks uniformly** (never
  enlarges, never scrolls, never overlaps) when crowded. **Any widget added to
  the middle automatically participates** in shrink-to-fit, so new sections
  cannot break the layout.
- **Below the mandatory sizes** (e.g. 320 × 568 phones) a portrait height under
  `DesignHeightFit.portraitMinHeight` scales the whole dashboard uniformly; the
  mandatory resolutions never reach it.
- **Only the secondary block shrinks.** Heading, coordinates and MOB keep their
  full size in every scenario (product decision — those are the safety-critical,
  glance-while-driving elements).

### Rules

1. **Nothing cropped, nothing scrolled, nothing overlapped** — for ANY content:
   long 2-line city name + VHF + call sign + country + nav waypoint + anchor card
   + MOB, in either orientation, on the smallest mandatory screen.
2. **Fixed sections must fit the smallest viewport.** heading + coordinates + MOB
   + dividers must sum to **less than the usable height of 360 × 800 dp portrait
   and 800 × 360 dp landscape** so the adaptive middle always has ≥ 0 px. Adding
   to a FIXED zone requires re-checking this budget; prefer adding to the middle.
3. **All variable-width text degrades gracefully** — every name/label that can be
   arbitrarily long uses `_fitFontSize()` (width + max-lines) AND/OR `Flexible`/
   `Expanded` + `TextOverflow.ellipsis`. Never place an unconstrained `Text` in a
   `Row`. (The middle's FittedBox is the height backstop; this is the width backstop.)
4. **MOB always at the bottom**, fixed, in both orientations.
5. **Anchor mode priority** — when anchoring, the city collapses to a compact
   one-line row and the nav waypoint to a compact bearing row, leaving the anchor
   card the most prominent secondary element.
6. **Font hierarchy** — heading degrees largest; speed/coords/locator/time
   secondary; labels/metadata tertiary.
7. **Landscape compact sizes** — landscape card/font sizes are stepped down from
   portrait so the left (heading+coords) and right (middle+MOB) columns each fit
   the ~336 dp landscape height.

### How to verify a layout change

Before merging any change touching the dashboard, mentally (or in an emulator)
run the **worst-case matrix** at 360 × 800 dp AND 800 × 360 dp:

| City name | VHF/call sign | Nav waypoint | Anchor | MOB |
|---|---|---|---|---|
| 2-line long | both present | active (long name) | active | active |

If everything is visible (middle may be visibly smaller) with no scroll bar and
no overflow stripe, the change is safe.

---

## 4. Colour System

### Philosophy

The app has **two palettes built on two different principles**, both defined in
`lib/theme/palette.dart`:

- **Night (`kN*`) is a pure-red brightness RAMP.** Every value has green = `0x00`
  and blue = `0x00`; prominence is brightness alone (kN0 brightest … kN4 dimmest).
- **Day (`kD*`) is SEMANTIC.** Hue encodes data type (green = GPS, amber = MGRS,
  cyan = port, red = emergency, orange = nav).

Because the two principles differ, the day→night mapping is **contextual**: the
same day hue maps to whichever ramp brightness fits its prominence in that spot.

**Two rules make this maintainable and safe:**

1. **No raw hex literals outside `lib/theme/palette.dart`.** Enforced by a test
   (`test/palette_test.dart` checks no `Color(0x…)` leaks; `flutter analyze`
   would also flag an undefined constant). All colours are named constants.
2. **Resolve colours through `Palette`, not scattered `dayMode ? .. : ..`.**
   `Palette` (in `palette.dart`) is the SINGLE place the day/night decision for
   each semantic role lives:

   ```dart
   final p = Palette.of(_dayMode);     // const singleton — never allocates
   Text(name, style: TextStyle(color: p.textPrimary));   // role, not a ternary
   color: p.emergency,                  // day kDEmg / night kN0, defined once
   color: p.pick(kDPort, kN2),          // escape hatch for a genuine one-off
   ```

   Every colour a `Palette` returns in night mode is a `kN*` (or `Colors.black` /
   `Colors.transparent`), so the pure-red rule is **enforced by construction** —
   a call site physically cannot pick a non-red night colour through a role, and
   `test/palette_test.dart` asserts every night role has g = 0, b = 0.

This ensures that:
- A single edit to one role propagates to every screen instantly.
- Night mode is provably pure-red (verified by test, not just convention).
- Day mode keeps its semantic meaning.

Painters and small sub-widgets that already receive a `dayMode` flag may resolve
colours inline (`dayMode ? kDx : kNy`) — they are hot, localized, and pass the
flag explicitly; constructing a `Palette` there is unnecessary. Everywhere else,
use a `Palette`.

### Night palette (`kN*`) — STRICT PURE RED

**HARD RULE: every night-mode colour has green = `0x00` and blue = `0x00`.**
All night values lie exactly on the line `#000000` → `#FF0000`; only the red
channel varies. This is non-negotiable — any green or blue light destroys rod
(night-adapted) vision, which is the entire point of night mode for marine and
field use. A night colour of the form `#RRGGBB` is a bug unless `GG == 00` and
`BB == 00`.

| Constant | Value | Semantic role |
|---|---|---|
| `kN0` | `#FF0000` | Emergency / North indicator arc / brightest accent |
| `kN1` | `#CC0000` | Primary text, active icon |
| `kN2` | `#9A0000` | Secondary text, sub-label |
| `kN3` | `#770000` | Metadata, captions |
| `kN4` | `#4A0000` | Hints, disabled, very dim |
| `kNBg` | `#1A0000` | Tile / card background |
| `kNDiv` | `#250000` | Dividers, borders |
| `kNSheet` | `#0A0000` | Modal / bottom-sheet background |
| `kNEmgRing` / `kNEmgRingDim` / `kNEmgArc` | `#2A0000` / `#1A0000` / `#AA0000` | Hold-to-clear ring animation |

**Night mode rules:**
- No white, grey, blue, green, amber, cyan — **and no desaturated red** (no
  `#FFxxyy` with non-zero green/blue). Pure red channel only.
- This applies to EVERYTHING in dark mode: text, icons, borders, backgrounds,
  splashes/highlights, tooltips, snackbars, **slider tracks AND tick marks**,
  tab-bar overlays, progress rings, the strobe overlay, and any `CustomPainter`.
- Widgets with framework default colours (Slider tick marks, ripples, dividers,
  Material surface tints) MUST have their night colours pinned to `kN*` — the
  Material defaults are grey and will leak through otherwise.
- `Colors.black` and `Colors.transparent` are the only non-`kN*` values allowed
  in night mode (both are within the rule).
- Screen strobe during anchor alarm alternates black ↔ `kN4` with `kN0` text in both
  phases — never a full-screen `kN0` fill.
- **No glare: prominence comes from bright text and thin outlines, not lit areas.**
  Never fill a large area (tag, button, banner, selected chip, full screen) with
  `kN0`/`kN1`; use a dim fill (`kNBg`/`kN4`) with a `kN0`/`kN1` outline and text
  (`Palette.emergencyTagFill/Text/Border`, `Palette.actionFill/Text/Border`,
  `paletteActionStyle`). Day keeps the inverted solid styles.
- Verified at pixel level: `test/night_pixels_test.dart` (plus the dashboard, map
  and waypoints harnesses) renders screens on the night theme and asserts every
  pixel has G = B = 0 and < 3 % of the screen is brighter than `kN1`
  (`test/night_pixel_support.dart`); `test/palette_scan_test.dart` rejects colour
  literals, `Colors.*` other than black/transparent, `ThemeData.dark()` and
  DropdownButtons without explicit underline/arrow colours.
- Snackbars: `kNBg` background, `kN2` text. Tooltips: `kNBg` background, `kN1` text.

### Day palette (`kD*`) — semantic colours

| Group | Constants | Semantic role |
|---|---|---|
| Text | `kDFg0–kDFg4` | White → dark-grey scale |
| GPS / heading | `kDGps`, `kDGpsL`, `kDTrk` | Green (GPS), yellow (TRK) |
| Emergency / MOB | `kDEmg`, `kDEmgS`, `kDEmgBg` | Red family |
| Stale / warning | `kDStale` | Orange-red |
| Nav waypoint | `kDNav`, `kDNavL` | Deep orange |
| MGRS / amber | `kDAmb`, `kDAmbs` | Amber-orange family |
| City tiers | `kDCityL`, `kDCityP`, `kDCityD`, `kDCityDS` | Orange → lime |
| Port / cyan | `kDPort`, `kDPortL` | Cyan |
| Ham programs | `kDSota`, `kDGma`, `kDHema`, `kDSbw`, `kDPota`, `kDWwff`, `kDZlota`, `kDIota`, `kDGia`, `kDLlota`, `kDBota`, `kDTota`, `kDWca`, `kDMota`, `kDSiota`, `kDArlhs`, `kDWlota` | One distinct hue per program (via `Palette.poi`/`poiSub`; night → `kN2`/`kN3`) |
| UI chrome | `kDDiv`, `kDBrd`, `kDFoc`, `kDSheetBg`, `kDSnackBg` | Dark surfaces |
| Animation rings | `kDEmgRing`, `kDEmgRingDim`, `kNEmgRing`, `kNEmgRingDim`, `kDEmgArc`, `kNEmgArc` | Hold-to-clear animation |
| Debug precision | `kDGpsM6`, `kDGpsM4` | Maidenhead tier colours |

**Day mode rules:**
- All text must be readable in direct sunlight on a 720×1600 phone.
- Contrast ratio ≥ 4.5:1 for primary text against black background.
- Tooltips: `kDSnackBg` background, `kDFg1` text.

### Theme-level colours (dynamic, in `main.dart`)

`QthHelperApp` is a `StatefulWidget` that listens to `GetStorage('day_mode')`
and rebuilds the `MaterialApp` theme on every day↔night toggle. It resolves theme
colours through a `Palette` like everywhere else. This ensures tooltips, ripples,
and tab bars always use the correct palette regardless of Material 3 surface-tint
defaults.

### Dart and native (Kotlin) colours — one source of truth

Dart and Kotlin cannot share a compile-time colour constant, but they don't need
to: **the native side has no colour palette of its own.** The only place Kotlin
draws coloured pixels is the floating overlay, and it receives every colour as an
ARGB int **pushed from Dart** (resolved from `Palette` — see §9). So `palette.dart`
remains the single source of truth at runtime; the native view is a dumb renderer.

The sole exception is a handful of hard-coded fallback defaults in `OverlayView`
used only in the brief window before Dart has pushed its first frame (or if the
Flutter engine is dead). Those defaults MUST still obey the pure-red night rule.
This is why full Dart↔Kotlin colour "unification" is unnecessary rather than
infeasible: colours flow one way, Dart → native, at runtime.

---

## 5. Coding Practices

### 5.0 Architecture & design patterns (the patterns to maintain)

The codebase follows a small set of deliberate, conventional patterns. New work
should fit one of these rather than invent a new structure:

- **Layered architecture with a one-way dependency rule** (§6). `models → utils →
  services → screens`; `config/theme/settings` are leaf modules everyone may read.
  A lower layer never imports a higher one. This keeps logic testable and the UI
  thin.
- **Pure core, tested in isolation.** Deterministic logic (formatting, geo math,
  GPX dedup, alarm-level spec) is extracted into `utils/` as pure functions/classes
  with no I/O or platform channels, and unit-tested. Prefer extracting a pure
  function over testing through a widget.
- **Service singletons as the data/state layer.** Each `*Service` is a plain Dart
  singleton (no `BuildContext`) owning one concern (waypoints, cities, anchor
  presenter, overlay). Screens are the only layer touching `setState`/`Navigator`.
- **Single authority for hardware & shared state** (§7.1). Exactly one component
  computes a given piece of state and one drives a given piece of hardware, per
  process. The native `AnchorController` is the alarm authority; Dart only presents.
- **Native presenter/authority split for platform features.** Kotlin owns hardware
  and survival (services, `AudioTrack`, wake locks); Dart presents via thin
  `MethodChannel` bridges named `qth_helper/<feature>`. No Android SDK types leak
  into Dart.
- **Semantic resolver for theming** (§4). One `Palette` maps roles → colours for
  the current mode; call sites name a role, not a `dayMode ?` ternary.
- **Centralized tunables, guarded across the boundary** (§5.9, §5.10). Tuning knobs
  in `config/tuning.dart` and `Tuning.kt`; cross-language shared values pinned by a
  test.
- **Opt-in background work only** (§5.5). No sensor/CPU/network cost unless the user
  enabled a feature that needs it.
- **Usable offline; network only when connected and user-chosen.** The phone
  app must be fully usable without network: the bundled world basemap,
  reference lists, cities, installed offline maps and every navigation and
  alarm feature work offline. When the phone is connected, network is allowed
  only for:
  - **online map layers the user picked** (OpenStreetMap, OpenTopoMap, GUGiK
    aerial photo), loaded only for the tiles in view while the map is shown —
    cached per HTTP headers (capped), never downloaded in bulk (tile usage
    policies forbid bulk download). The one exception: around the viewed
    area — a 4-tile ring at the viewed zoom, 2 at one zoom lower, 1 below
    that, all lower zooms — tiles are fetched and cached ahead at low
    priority: throttled (≤ 4/s, 2 at once, only while no viewed tile loads),
    only while online and the map is shown, never re-fetched while fresh,
    stored as least recently used (evicted before viewed tiles), stopped
    rather than evict recently used tiles — so panning a little and zooming
    out work offline (user decision 2026-12-23, every source;
    docs/tile-cache.md). No higher zooms (+N), for any source;
  - **explicit user actions**: reference-list *Update* (`RefUpdater`),
    offline-map catalogue fetch, region / link / aerial-photo / POI-pack
    download (`MapDownloadService`, resumable, one at a time; pack updates
    are only checked when the user refreshes the catalogue), and "Find
    playgrounds around me online" (`PlaygroundOnline`: sends a box around
    the user's position to public Overpass instances — endpoints in
    `PlaygroundTuning` — answers cached on the device).
  There is **no background network**: no sync, telemetry, automatic check or
  download that the user did not start. The built-in basemap is always drawn
  under online tiles, so a lost connection never leaves an empty map.
- **Web planner** (`lib/main_planner.dart`, `lib/planner/`). A PC-browser map
  for planning; it is online (OSM / OpenTopoMap / GUGiK tiles, interactive
  viewing only) but its reference data is **fixed at build time** (the bundled
  lists — most program sites block browser CORS), so it has no in-app update.
  It must stay web-safe: no `dart:io`, no platform channels, no
  `flutter_compass`, no sqlite/MBTiles in its import graph (use conditional
  imports like `services/ref_storage.dart`). Its optional **Use my location**
  (browser geolocation, `planner/planner_my_location.dart`) is off by default:
  no geolocation call or permission prompt until the user turns it on; it
  resumes on a later visit only when the browser already grants it. The
  position stays in the page: never sent, stored, or put in the address.
- **User data stays on the device.** Waypoints and activation dates are stored
  locally per device (GetStorage) or per browser (localStorage on the web).
  They move between devices only through files the user exports and imports
  (GPX, activation backup JSON).
- **One parser for build and device** (`lib/refdata/`). The build tool
  (`tool/fetch_refs.dart`) and the in-app updater use the same pure-Dart
  parsers, so bundled and updated data cannot disagree. `models/`, `refdata/`
  and `config/` must never import Flutter; a test enforces this.
- **Publishing tools fail closed.** Tools that produce data for users
  (reference lists, POI packs, offline maps, catalogues) refuse empty, shrunk
  or unvalidated output and never overwrite a published version with
  different bytes, unless an explicit flag allows it.

Known debt: `home_screen.dart` is a large `StatefulWidget` (a "god widget"). It is
the one place that does not yet fit the above cleanly — see §10 for the planned
extraction. Do not add unrelated concerns to it; new sections belong in their own
widget/file.

### 5.1 General

- **Flutter 3.x / Dart 3.x** for all UI and business logic.
- **Kotlin** for Android-only hardware features (vibration, audio, flashlight,
  wake lock, proximity sensor, GNSS status).
- **Pure Dart** service classes for platform-independent logic (waypoints, cities,
  anchor state). No Android SDK references outside `*.kt` files and MethodChannels.
- All `MethodChannel` / `EventChannel` identifiers follow the format
  `qth_helper/<feature>` (e.g. `qth_helper/anchor_alarm`).

### 5.2 Colours: named constants, resolved through `Palette`

```dart
// ✓ correct — semantic role, day/night rule defined once in palette.dart
color: p.gps,
color: p.pick(kDPort, kN2),   // one-off the named roles don't cover

// ✗ wrong — raw hex literal (breaks the single palette; fails palette_test)
color: const Color(0xFF55DD55),

// ✗ avoid — scattered day/night ternary in widget code (use a Palette role)
color: _dayMode ? kDGps : kN1,
```

`Colors.black` and `Colors.transparent` are the only non-palette colours allowed
(both satisfy the pure-red night rule). Raw hex anywhere but `palette.dart` is a
bug caught by `test/palette_test.dart`.

### 5.3 No unnecessary abstractions

Three similar lines are better than a premature abstraction. Do not extract a
helper unless it is called from ≥ 3 distinct locations or contains non-trivial
logic that would be tested independently.

### 5.4 No silent fallbacks that mislead the user

If GPS/TRK data is unavailable in auto mode, the heading display shows `---`
with the correct source colour. It never silently falls back to MAG and pretends
GPS is active.

### 5.5 Battery budget

When the screen is off:
- GPS stream **cancelled** (SAVE mode) or foreground-service (LIVE mode, explicit opt-in).
- Compass stream **paused**.
- Stale timer **cancelled**.
- City calculations **skipped**.
- No `setState` calls from any background path.

When the screen turns on, all streams resume within one frame.

New features must not add any background CPU, sensor, or network work unless the
user has explicitly opted in (e.g. anchor mode GPS keep-alive is only active when
the anchor is deployed).

### 5.6 Screen-size safety

Every new widget that displays dynamic text must either:
(a) use `_fitFontSize()` to auto-scale, or
(b) use `overflow: TextOverflow.ellipsis`, or
(c) be wrapped in a `Flexible`/`Expanded` that prevents unconstrained growth.

Static layout testing against both mandatory resolutions (360×800 dp and
411×914 dp) in portrait and landscape is required before merging any layout
change.

### 5.7 XML and structured data

Never use regex to parse XML or any structured format. Use the `xml` package
(`XmlDocument.parse()`) for GPX import/export. Entity references, CDATA sections,
comments, and namespaces are handled correctly only by a proper parser.

### 5.8 Anti-misclick for safety-critical actions

Any action that:
- Activates an alarm system (anchor alarm)
- Clears a safety marker (MOB)
- Changes GPS mode

must require a deliberate gesture (long-press or 3-second hold) that cannot
be triggered by casual contact with the screen during driving or sailing.

### 5.9 Tunable constants live in one config per language

Values a developer or field operator might **adjust to tune behaviour** — GPS
cadence, alarm thresholds, debounce windows, audio parameters, display
thresholds — are named constants in a dedicated, feature-namespaced config:

- Dart: `lib/config/tuning.dart` (`GpsTuning`, `DisplayTuning`).
- Kotlin: `Tuning.kt` (`Tuning.Anchor`, `Tuning.Gps`, `Tuning.Audio`).

This is the "design-tokens / app-config" pattern: tuning knobs are *discoverable
and adjustable in one place* instead of buried as magic numbers in logic. The
rule of thumb:

- **Tunable knob an operator/dev would turn** → the config file.
- **Implementation-internal constant** (only meaningful to one class, not a knob)
  → keep it co-located with that class as a `private const` for cohesion.

Never inline a magic number for a tunable value; reference the named constant.

**`config/` vs `settings/` — two different kinds of value, deliberately split:**

| | `lib/config/` | `lib/settings/` |
|---|---|---|
| What | Developer tuning constants | User-facing preferences |
| Who changes it | A developer, in code | The end user, in the app |
| When | Compile time (rebuild to change) | Runtime |
| Persisted? | No — it's source | Yes — via `GetStorage` |
| Example | GPS interval, alarm debounce | speed unit, coordinate format, day/night |

They are separate because they have different audiences, lifecycles, and storage.
Mixing them would put "things only a developer edits" next to "things the user
toggles," which is the low-cohesion grouping the layering rules exist to prevent.
The split also makes adding code intuitive: a new threshold goes to `config/`, a
new user toggle goes to `settings/` — no judgement call. (Unit *types* such as
`SpeedUnit` stay with their domain in `utils/formatting.dart`; `settings/` holds
the user's persisted *choice* of display modes.)

### 5.10 Cross-language constants must be guarded, not trusted

Dart and Kotlin cannot share a compile-time constant. Where a value MUST agree
across the boundary (the anchor GPS-loss timings live in both the Dart spec
`anchor_math.dart` and the native authority `Tuning.kt`), do **not** rely on
humans keeping them in sync — add a **guard test** that reads the other
language's source and asserts equality (`test/tuning_sync_test.dart`). Prefer
designing the duplication away entirely: the native side is the single runtime
authority for the alarm, and Dart reads results from it (the snapshot) rather
than recomputing, so the only shared values are the spec thresholds the guard
test pins.

---

## 6. Module Structure

```
lib/
├── main.dart                    # Phone app root; stateful theme (day/night aware)
├── main_planner.dart            # Web planner entry point ("QTH Planner") → PlannerApp
├── config/
│   ├── tuning.dart              # Dart tunables: GPS cadence, display, map, downloads (§5.9)
│   ├── ref_sources.dart         # Ham program download URLs + attribution (pure Dart)
│   └── data_licences.dart       # Data licence / attribution notices (pure Dart)
├── controllers/
│   └── sensor_lifecycle.dart    # Owns GPS/compass/tick subscriptions + lifecycle (no BuildContext)
├── theme/
│   └── palette.dart             # ALL colour constants (kD*/kN*) + Palette resolver (§4)
├── settings/
│   └── display_settings.dart    # Persisted display prefs (clock, coord/locator/heading modes)
├── models/
│   ├── city.dart                # City + port data model (immutable fields)
│   ├── ham_ref.dart             # Ham reference + normalized TSV codec (pure Dart)
│   ├── poi_category.dart        # Every POI category: city tiers, port, ham programs
│   ├── poi_hit.dart             # One nearby result (city or reference)
│   ├── waypoint.dart            # Waypoint (mutable name/lat/lon, persistent ID)
│   ├── activation_log.dart      # Activation dates per ref + Show filter + JSON backup v1
│   ├── activation_import.dart   # ADIF (activator side) + backup import: scan, preview
│   ├── map_catalog.dart         # Offline-map catalogue.json contract (format 1)
│   └── text_repair.dart         # Mojibake / HTML-entity repair for reference names
├── refdata/                     # PURE DART — shared with tool/ build scripts
│   ├── csv.dart                 # Streaming RFC 4180 reader
│   ├── parsers.dart             # One parser per program → HamRef
│   ├── fetch.dart               # Single / multi-part download orchestration (GET injected)
│   ├── ref_table.dart           # Columnar table + 1° grid nearest-K + viewport query
│   ├── activation_rules.dart    # Zone / QSO reminders + summit-zone estimate
│   ├── poi_cluster.dart         # Grid clustering of large point sets per zoom/viewport
│   ├── basemap.dart             # Compact Natural Earth basemap codec + decoder
│   └── ref_links.dart           # Per-reference program web page ("Reference page")
├── map/                         # Shared map UI (phone + web) — web-safe, never imports services
│   ├── qth_map.dart             # QthMap: flutter_map + basemap / tiles / POI / nav layers
│   ├── basemap_layer.dart       # Bundled vector basemap in Palette colours (LOD by zoom)
│   ├── poi_layer.dart           # Clustered POIs drawn by ONE painter; tap hit-test
│   ├── poi_source.dart          # POI data handed in by the caller (refs / cities)
│   ├── poi_activation.dart      # Activated-POI rings / exclusions, data handed in
│   ├── nav_layers.dart          # Position + heading, waypoints, target line, MOB, anchor circle
│   ├── map_tiles.dart           # Tile source (none / online / injected provider) + night recolour
│   └── map_projection.dart      # Web-Mercator helpers (pure Dart)
├── planner/                     # Web planner (PC browsers) — no dart:io, no channels
│   ├── planner_app.dart         # App shell + theme (same Palette look, strict-red night)
│   ├── planner_screen.dart      # Toolbar, category chips, map, Show filter, waypoint panel
│   ├── planner_controller.dart  # Screen state; waypoint ops delegated to WaypointService
│   ├── planner_data.dart        # POI data interface + real impl over bundled lists
│   ├── planner_search.dart      # Search refs / names / coordinates / locators
│   ├── planner_gpx.dart         # Browser GPX open / download (plans to / from the phone)
│   ├── planner_activations.dart # Activation import / export via browser files
│   ├── planner_widgets.dart     # Chips, legend, search box, side panel, dialogs
│   ├── planner_shortcuts.dart   # Keyboard: ONE command registry (keys, help, palette, tooltips) + dispatcher
│   ├── planner_keys_ui.dart     # `?` help, `:` / Ctrl+K palette, `p` program picker, count hint
│   ├── planner_my_location.dart # Optional "Use my location": controller (off by default) + position layer
│   ├── planner_geo*.dart        # Browser geolocation behind GeoSource (web impl / none off the web)
│   └── poi_details.dart         # The phone's detail sheets in a bottom sheet
├── screens/
│   ├── home_screen.dart         # Primary dashboard (large; see §10 for split plan)
│   ├── settings_screen.dart     # POI switches, reference updates, offline maps, activations
│   ├── map_screen.dart          # Phone map: layers, follow-me, POI / waypoint taps, Show filter
│   ├── offline_maps_screen.dart # Installed maps, catalogue / link / aerial download, import
│   ├── nearby_poi_screen.dart   # Nearest-first POI list (reached via waypoints ⋮ menu)
│   ├── waypoints_screen.dart    # Waypoint list + GPX import/export + anchor setup
│   ├── about_screen.dart        # Legal notices + open-source licences
│   └── debug_screen.dart        # 4-tab sensor/GPS/heading/locator debug view
├── services/
│   ├── anchor_service.dart      # Anchor presenter: config + polled snapshot (see §7.1)
│   ├── city_service.dart        # Spatial grid lookup (city and port datasets)
│   ├── declination_service.dart # WMM magnetic declination via Android GeomagneticField
│   ├── environment_service.dart # EventChannel wrapper for sensor stream
│   ├── overlay_service.dart     # Floating-compass overlay controller (see §9)
│   ├── poi_service.dart         # Enabled/current POI category, nearest, nearby list
│   ├── reference_service.dart   # Bundled vs downloaded ref lists; lazy isolate parse
│   ├── ref_storage.dart         # Conditional import: ref_storage_io (phone) / _web (none)
│   ├── ref_updater.dart         # On-device reference update (explicit tap only)
│   ├── waypoint_service.dart    # MOB + nav waypoints; GPX import with dedup + undo
│   ├── live_position.dart       # Latest foreground GPS fix for the map (no second stream)
│   ├── activation_service.dart  # Activation dates + Show filter (GetStorage; web-safe)
│   ├── activation_transfer.dart # Import stage 2 against the reference tables (web-safe)
│   ├── gugik_tiles.dart         # GUGiK orthophoto WMTS as an XYZ layer (web-safe)
│   ├── data_licence_registry.dart # registerDataLicences(): LicenseRegistry, both entry points
│   ├── offline_map_service.dart # PHONE: installed MBTiles (import, validate, active map)
│   ├── map_download_service.dart # PHONE: catalogue / link / aerial downloads, resume, SHA-256
│   ├── ortho_downloader.dart    # PHONE: capped, polite aerial tile download → MBTiles
│   ├── mbtiles_writer.dart      # PHONE: raster MBTiles writer (sqlite)
│   └── download_http.dart       # PHONE: HTTP GET interface (fake in tests)
├── widgets/                     # Dashboard sections, detail sheets, activation blocks
└── utils/
    ├── anchor_math.dart         # Pure anchor alarm level SPEC (unit-tested; native is authority)
    ├── coordinate_utils.dart    # DDM / DD / DMS + Maidenhead encode/decode
    ├── formatting.dart          # Speed / distance / altitude / elapsed formatting (unit-tested)
    ├── geo_utils.dart           # Haversine distance + bearing
    ├── gpx_utils.dart           # GPX 1.1 parse (xml package) + build (XmlBuilder)
    ├── mgrs_utils.dart          # MGRS encode/decode
    ├── track_bearing.dart       # Smoothed track bearing from spatial point buffer
    ├── units.dart               # Barrel: re-exports palette + formatting + display_settings
    └── waypoint_import.dart     # Pure GPX import dedup/rename planner (unit-tested)

tool/                            # Dart build tools (plain Dart VM; reuse models/refdata/config)
    ├── fetch_refs.dart          # Reference lists → assets/refs/ (same parsers as the app)
    ├── fetch_basemap.dart       # Natural Earth GeoJSON → assets/basemap/*.bin
    └── build_map_catalog.dart   # Region package → catalog.json entry

scripts/
    ├── build_web.ps1 / .sh      # Build the web planner into build/web (static site)
    ├── offline_maps/            # PC offline-map tooling (QGIS/GDAL in Docker): regions.json,
    │                            #   make_region, package_region, render/ (see docs/offline-maps.md)
    └── …                        # fetch_refs, fetch_cities, fetch_ports, bump, release, icon

assets/basemap/                  # Bundled world basemap (Natural Earth, public domain)
web/                             # Flutter web shell for the planner (index.html, manifest)
docs/                            # offline-maps.md (PC tooling + phone), activations.md

android/app/src/main/kotlin/.../
    ├── MainActivity.kt          # Flutter channels (thin bridges)
    ├── Tuning.kt                # Native tunables: anchor thresholds, GPS cadence, audio (§5.9)
    ├── AnchorController.kt      # Single authority: level logic + latching state machine (object)
    ├── AnchorAlarmManager.kt    # Process-singleton hardware driver (MODE_STATIC seamless audio)
    ├── AnchorMonitorService.kt  # Foreground service: GPS feed + notification
    ├── BootReceiver.kt          # Restarts anchor monitor after reboot
    ├── OverlayService.kt        # Foreground service hosting the floating overlay
    └── OverlayView.kt           # Native custom-View compass for the overlay
```

**PHONE-ONLY** services (dart:io, sqlite, channels) must never be imported from
`lib/map/`, `lib/planner/` or anything they import; the web build fails or
pulls sqlite otherwise. `flutter build web -t lib/main_planner.dart` is the
check.

`units.dart` is a backwards-compatible **barrel** — its contents were split by
concern into `theme/palette.dart`, `utils/formatting.dart`, and
`settings/display_settings.dart`. Prefer importing the specific file in new code.

### Module boundaries

| Module | May depend on | Must not depend on |
|---|---|---|
| `config/`, `theme/`, `settings/` | Dart core, `flutter` (Color/GetStorage) | Services, screens, widgets |
| `models/` | Dart core only | Services, screens, widgets |
| `refdata/` | Dart core, `models/`, `config/` | Flutter, `dart:io`, services, screens |
| `utils/` | Dart core, `xml`, `config/`/`theme/`/`settings/` | Services, models, screens |
| `services/` | `models/`, `utils/`, `flutter/services` | Screens, widgets |
| `controllers/` | `config/`/`utils/`, platform plugins | Screens, widgets, `BuildContext` |
| `map/` | `models/`, `refdata/`, `config/`, `theme/`, `flutter_map` | Services, screens, `dart:io`, channels |
| `planner/` | `map/`, web-safe services, widgets, `models/`/`utils/` | `dart:io`, channels, `flutter_compass`, PHONE-ONLY services |
| `screens/` | All of the above | Nothing outside `lib/` |

Services are plain Dart singletons with no Flutter widget dependencies. A
`controller` is instance-scoped (owned by one widget) and may hold platform
subscriptions/timers, but — like a service — has **no `BuildContext`** and does no
layout; the owning screen passes it callbacks. Screens are the only layer that
touches `BuildContext`, `setState`, and `Navigator`.

---

## 7. Alarm & Safety Systems

### 7.1 Single-authority rule (CRITICAL)

There must be exactly **one** component that computes the anchor alarm level and
**one** that drives the hardware, per process.  Field testing exposed a class of
bug — audio "breakup" (rapid start/stop) — caused by two `AnchorAlarmManager`
instances (one in `MainActivity`, one in `AnchorMonitorService`) each requesting
`AUDIOFOCUS_GAIN_TRANSIENT_EXCLUSIVE` and evicting the other.

The architecture that prevents this:

| Component | Role |
|---|---|
| `AnchorAlarmManager` (Kotlin) | **Process singleton** (`getInstance`). The only object that touches `AudioTrack`, the vibrator, the torch, and the wake lock. |
| `AnchorController` (Kotlin `object`) | The single authority for level computation + state. Owns the one alarm manager. Both the service and `MainActivity` delegate here. |
| `AnchorMonitorService` (Kotlin) | Foreground service: GPS feeder + notification owner. Feeds positions/ticks into `AnchorController`. On escalation posts a high-importance ALARM notification with a **full-screen intent** (opens the alarm screen over the lock screen; no mute action on it) and attempts the activity launch. |
| `AnchorService` (Dart) | **Pure presenter.** Holds persisted config and mirrors the snapshot. Never calls alarm hardware directly. |
| `AnchorAlarmHost` (Dart, `MaterialApp.builder`) | The **global** alarm UI above every route, dialog and waiting screen (strobe splash for ALARM, banner for WARNING, hold-to-mute). The WARNING banner sits at the bottom and the whole app is **inset above it** (never covered): MOB and the anchor sheet's actions stay reachable during a warning. It owns the 1 Hz `getAnchorSnapshot` poll — one periodic timer, only while an anchor is active and the app is resumed — so it works even when the dashboard is covered or disposed. |

The Dart side NEVER drives the alarm hardware. If it did, it would be a second
authority and the dual-instance conflict would return.

### 7.2 Anchor alarm guarantee

The alarm must be audible in all of these states:
- silent / muted, Do Not Disturb, screen locked, **screen on with another app
  in focus** (this was the regression), volume at 0.

Implementation in `AnchorAlarmManager`:
- `AudioTrack` (never `ToneGenerator` — it skips when the screen is on or another
  stream holds focus).
- `STREAM_ALARM` forced to max before play; `USAGE_ALARM` bypasses DND priority-only.
- Exclusive audio focus is **held until stop()**; the focus-change listener is a
  no-op so transient focus loss never self-silences the alarm.
- **Speaker only, single source.** Exactly one `AudioTrack`, forced to the
  built-in speaker (`setPreferredDevice(TYPE_BUILTIN_SPEAKER)`). The alarm must
  sound in the physical space regardless of any connected headphones/BT/USB —
  routing it (or a copy) to headphones is pointless and a source of conflicts, so
  we never do. (An earlier dual-output design was removed for this reason.)

### 7.3 Alarm audio design

- **Playback engine: `AudioTrack` in `MODE_STATIC`, pre-loaded and hardware-looped
  (`setLoopPoints`).** The siren is a 2 s buffer rendered ONCE and cached; `play()`
  starts it immediately (no warm-up lag) and there is no feeder thread that could
  underrun (no glitches/break-up). The loop is amplitude-enveloped to zero over its
  first/last 6 ms so the seam is click-free. The one-shot warning ping uses the
  same pre-loaded `MODE_STATIC` path — a `MODE_STREAM` play-then-write dropped the
  short ping to a cold-track warm-up race.
- **Warning:** a single soft 880 Hz ping (250 ms, faded), played ONCE every 8 s —
  a gentle one-shot nudge, not a continuous tone. Audible at volume 0.
- **Alarm:** continuous siren — two tones a **tritone (√2 ≈ 1.414) apart**
  wailing 400 → 1200 → 400 Hz across the loop, summed and hard-clipped. The
  tritone is the most dissonant Western interval; the result is deliberately harsh.
  Max volume, continuous.
- **Test:** the same alarm timbre at 10 % volume from the speaker, toggled on/off
  by the setup-sheet button (auto-stops after 60 s).
- All audio parameters (frequencies, loop length, volumes, intervals) are named
  constants in `Tuning.Audio` — never inline them (§5.9).

### 7.4 Persistence & survival

- Config (lat/lon/radius/warnFrac) is persisted in both GetStorage (Dart) and the
  service's SharedPreferences (Kotlin). On `START_STICKY` restart the service
  restores from prefs and resumes with zero Flutter involvement. A missing or
  corrupt position is refused (never armed at 0,0 — §5.4).
- **The latch and the per-cause mute records are persisted** (`PrefsStore`,
  `commit()`), keyed by the anchor position, and restored when the same anchor is
  started in a fresh process (sticky restart, reboot, relaunch): a latched alarm
  keeps ringing after a kill. A restored mute is only forgotten on *positive
  evidence* that its cause cleared (a GPS fix, a battery reading, a usable fix
  inside the radius) — never because the new process has no data yet. The user's
  alarm-stream volume saved before the siren forced it to max is persisted too.
- **Foreground first.** The service calls `startForeground()` *before* arming the
  controller (which may restore a ringing siren). Android 14+ refuses a `location`
  FGS started from the background without `ACCESS_BACKGROUND_LOCATION` —
  `BOOT_COMPLETED` exempts only the background-start restriction, **not** the
  while-in-use permission check. So the first drop asks for "Allow all the time"
  (with an explanation, after the notification permission), and a refused start is
  caught: nothing is armed by the service, a high-importance "Anchor watch NOT
  running — open the app" notification is posted, the service stops, and the card
  shows "Anchor watch NOT running" (§5.4: never a silent failure).
- On app relaunch, `AnchorService.loadFromStorage()` restores config and the live
  snapshot is re-synced, so an in-progress alarm shows its overlay immediately.
- On alarm escalation while only the background service is alive, the full-screen
  ALARM notification brings the alarm UI up (background activity starts are
  blocked on Android 10+).
- **Lifting is a deliberate hold** (§5.8), like the drop and the re-drop: it
  switches the watch off. A tap only explains. Lift disarms in-process at once,
  then stops the service and cancels its notifications explicitly. A drop that
  waited for a fresh fix is still applied if the user left the screen meanwhile,
  but discarded if the anchor was lifted / re-dropped in between (generation
  token); a fix less accurate than min(radius / 2, 25 m) asks "drop anyway?".

### 7.5 GPS reliability when stationary (CRITICAL — false alarms make it unusable)

The hard requirement: a **stationary boat with a working GPS must never raise a
false "GPS lost" alarm**, while a genuine loss still escalates. The design that
guarantees this:

- **Rule: GPS-loss detection is liveness-based, decoupled from fix accuracy, and
  fed by the GPS receiver only.** *Any* fix **from the GPS receiver**, at *any*
  accuracy, proves it is alive and resets the loss timer. A working GPS keeps
  delivering fixes when stationary (measurement noise alone yields a new fix each
  epoch); it only goes silent when the fix is genuinely lost. So "GPS lost" is
  decided purely by liveness — no GPS fix for a sustained time. (An earlier design
  wrongly required *accurate* fixes for liveness, so an obstructed phone whose
  accuracy drifted looked "lost" while GPS worked — the false-alarm bug. Another
  let fused fixes count: in a cabin with cell coverage, 300–1500 m wifi/cell fixes
  kept "GPS alive" forever while a 200 m drag went unnoticed.)
- **Which fixes count.** Native `GPS_PROVIDER` fixes always feed liveness. Fixes
  forwarded from Flutter (`forwardPosition`, fused geolocator — its provider is
  unknown, may be wifi / cell) update the **distance only**, and only while fresh
  (age ≤ 5 s; a future timestamp only within 2 s of clock skew). They count for
  liveness only if their provider is known to be `gps`.
- **Distance vs. liveness are separate.** Distance updates only from a fix accurate
  to within `max(radius, 50 m)` — lenient so a real drag is never missed, but
  clearly-broken fixes can't move it. Liveness ignores accuracy. The card shows
  "position N s old" instead of a confident distance once the last usable fix is
  ≥ 60 s old (display only, no sound — the GPS-loss alarm is the audible signal).
- **Fix-counted debounce + hysteresis.** A position level escalates only after
  ≥ 3 usable out-of-range fixes spanning the debounce time (warn 4 s, alarm 8 s).
  That time advances only while fixes keep arriving (each fix-to-fix gap counts at
  most 3 s; the 1 Hz tick never re-evaluates a stale distance), so one outside fix
  followed by GPS silence becomes a GPS-loss alarm (the correct cause), never a
  latched DRAG; sparse fixes still escalate, a little later.
- **Two feeds.** The native service runs `GPS_PROVIDER` at 1 Hz / 0 m under a
  `PARTIAL_WAKE_LOCK` (defeats Doze); the foreground forwards fused fixes for the
  distance. No `NETWORK_PROVIDER`. Escalation: 60 s → warning, 180 s → alarm.
- **Can't measure drift (POSITION cause, WARNING only, never an alarm).** When
  GPS fixes keep arriving (no GPS loss) but none has passed the distance gate
  for 5 minutes (`STALE_POSITION_WARN_MS`, counted from the last gated fix or
  the drop), the watch cannot measure drift: a warning "Can't measure drift —
  position too inaccurate (±N m)" is raised with the warning ping. It clears on
  the first gated fix, is never raised while GPS loss is active (no fixes at
  all is the GPS cause), and changes neither liveness nor the drag logic.
- All thresholds are named constants in `Tuning.Anchor` (§5.9).

### 7.5a Latch, per-cause mute and reminders

- **ALARM latches** until the user mutes it with a 3-second hold — returning inside
  the radius does not silence it.
- **Mute is per cause** (DRAG, GPS, BATTERY, POSITION) and covers only what the user saw: the
  UI sends the causes and levels it showed, and only those are muted, at ≤ the
  shown level. The hold restarts whenever the shown level or causes change; a
  cause raised during the hold keeps ringing. The latch is released only when the
  user saw the ALARM.
- A muted cause rings again when it gets **worse**: warning → alarm level; DRAG
  grows by more than min(max(0.5 × radius, 20 m), 50 m) beyond the distance at
  mute; BATTERY reaches the final step (≤ 3 %, and each further 1 % below the level
  it was muted at). A muted **alarm-level** cause still active re-rings after
  15 minutes (reminder); so does a muted POSITION warning (it never escalates on
  its own, so without the reminder an unmeasurable anchor could go unwatched for
  hours). A cleared cause forgets its mute.
- **Same words everywhere.** The banner, the alarm screen and the notifications
  word each cause per level identically ("Near the limit: 58 m of 60 m" at
  warning, "Dragging 63 m (radius 50 m)" at alarm, "GPS lost 75 s", "Battery
  low: 18 %", "Can't measure drift — …").
- **Notifications off.** Android lets the background watch bring the app up only
  through the full-screen notification (a plain `startActivity` from the service
  is a blocked background activity start, except with "Display over other apps"
  on Android 10–14 — still attempted on every escalation). So with notifications
  off the siren sounds with no mute control on screen: the first drop says that
  an alarm can then only be silenced by opening the app, and the card keeps
  saying "Notifications off: open app to mute".
- **Hardware invariant.** On every evaluation the hardware is made to match the
  state; a siren whose audio did not actually start (AudioTrack failure) is retried
  with exponential backoff, at most 5 times, and the alarm screen says so.

### 7.6 The native AnchorController is the single level authority

Level computation lives natively in `AnchorController.kt` (latching state machine
with hysteresis, debounce, liveness-based GPS loss, low-battery escalation). It is
the **only** runtime authority — the Dart side reads the computed level from the
1 Hz snapshot (`getAnchorSnapshot`) and never recomputes.

`lib/utils/anchor_math.dart` (`AnchorMath`) is the pure, unit-tested **spec** of
the core contract (position/GPS/battery → level, highest wins); the native side
implements a superset of it. The only values shared across the language boundary
are the GPS-loss timings, duplicated in `AnchorMath` and `Tuning.Anchor`. They are
kept honest by `test/tuning_sync_test.dart`, which reads `Tuning.kt` and asserts
equality (§5.10) — divergence fails the build, so it can never drift silently.

### 7.7 Battery budget for alarms

- The background service is started **only** when an anchor is deployed and
  stopped the moment it is lifted (or on `START_STICKY` restart when prefs show
  no active anchor → immediate `stopSelf`).
- The persistent status notification is re-posted only when what it shows
  changes, and the distance it shows moves at most every 5 s (a jump of
  ≥ 10 m shows at once) (`NOTIF_DIST_*`) — GPS jitter on a still boat must not re-post it every second.
- Battery monitoring and the GPS keep-alive run **only** inside the
  `if (AnchorService.instance.isActive)` branch of the 1 Hz stale timer; the
  snapshot poll is `AnchorAlarmHost`'s single periodic timer, which exists only
  while an anchor is active and the app is resumed — zero added cost otherwise.
- When not anchoring the app's baseline budget (§5.5) is unchanged.

---

## 8. Testing

Tests should **assert real behaviour and invariants** and give a clear failure
message — not chase a coverage number. The bar: a test should fail loudly if a
change breaks something a user would notice or a safety rule the constitution
sets. Pure, deterministic logic lives in `lib/utils/` (and `theme/`) and is tested
with no I/O, no platform channels, no `GetStorage`. This is why pure logic is
extracted (e.g. `WaypointImporter`, `AnchorMath`, `formatting`).

The test suite (`test/`) MUST stay green before any release build:
- `anchor_math_test.dart` — every alarm threshold + "highest level wins" (safety-critical).
- `geo_utils_test.dart` — haversine + bearing against known values.
- `gpx_utils_test.dart` — track-point exclusion, entity decoding, round-trip.
- `waypoint_import_test.dart` — duplicate/rename rules incl. the worked example.
- `palette_test.dart` — **enforces the pure-red night rule** (every night constant
  and every `Palette` night role has g = 0, b = 0) + `Palette` resolver behaviour.
- `formatting_test.dart` — speed/distance/altitude/elapsed unit conversions & rounding.
- `tuning_sync_test.dart` — guards the Dart↔Kotlin shared thresholds (§5.10).
- `ref_parsers_test.dart` — every program parser against a fixture (a guard fails
  if a parser has none), CSV edge cases, multi-part fetch (dedupe, failed parts).
- `ref_table_test.dart` — nearest-K vs brute force incl. antimeridian/poles, every
  program has activation rules, summit-zone estimate, POI cycling, and the
  "shared ref-data layer stays Flutter-free" guard.

New safety-relevant logic must ship with tests. Prefer extracting a pure function
over testing through a widget or platform channel. When a rule in this document is
machine-checkable (the night palette, the threshold sync), back it with a test so
the rule is enforced, not just documented.

---

## 9. Floating compass overlay

A small always-on-top compass shown over other apps (maps, messaging) so heading
and the nearest city / anchor status stay glanceable without switching back.

**Architecture (native, no second Flutter engine):**
- `OverlayView` (Kotlin custom `View`) draws a compact compass + numeric heading
  + one coloured info line per active POI (city / waypoint / MOB / anchor), each as
  a croppable label plus an always-visible heading+distance value. It is rendered
  natively — a second `FlutterEngine` would cost ~30–50 MB and significant battery,
  which violates §5.5.
- `OverlayService` (foreground service, `specialUse` type) hosts the window via
  `WindowManager` + `TYPE_APPLICATION_OVERLAY`, draggable, tap-to-open-app. The
  FGS keeps the process (and the data-pushing Flutter engine) alive in background.
- `OverlayController` (Dart) handles the `SYSTEM_ALERT_WINDOW` permission flow,
  persists the user's enable intent, and pushes one data frame per update.

**Rules:**
- **The foreground Flutter app is the SINGLE source of overlay data.** There is no
  native compass/sensor fallback: only the app knows the heading-source rules
  (GPS/TRK/MAG, auto vs explicit) and the live nav data, so a sensor-driven fallback
  would show a raw MAG heading that ignores those rules and freeze stale POI data.
  Instead, `OverlayService` runs a **watchdog**: if no frame arrives for ~3 s (the
  app was swiped away / killed) it closes the overlay. Better gone than stale/frozen.
  (The anchor alarm is unaffected — it lives in its own service + notification, not
  the floating overlay.)
- **Colours are pushed as ARGB ints from Dart** — the overlay never hard-codes a
  semantic colour, so the §4 palette (incl. the pure-red night rule) stays the
  single source of truth. The numeric heading uses the *source* colour (GPS green /
  TRK yellow / MAG white), matching the dashboard.
- **Shown only in the background.** The home screen shows it on `paused` and hides
  it on `resumed` — never drawn on top of the full dashboard.
- **Opt-in and battery-bounded.** Sensors are kept alive in the background ONLY
  when the overlay is enabled, an anchor is active, or GPS-on-lock is on
  (`keepAlive` in the lifecycle handler). When none apply, the baseline §5.5
  budget is unchanged (compass paused, GPS cancelled, timer stopped).
- Content adapts: anchor status when anchoring, else nearest city name + bearing
  + distance. Heading honours the in-app arrow/wind-rose mode.

---

## 10. Version history & refactoring direction

The app started as a proof-of-concept GPS heading display and grew iteratively
through field testing into a full maritime/radio/hiking dashboard. The architecture
reflects this history.

**Done:** colours/units/preferences split out of the old `units.dart` god-file
into `theme/palette.dart` + `utils/formatting.dart` + `settings/display_settings.dart`
(barrel kept for compatibility); a `Palette` semantic resolver replaced scattered
`dayMode ?` colour ternaries across the screens; tunables centralized into
`config/tuning.dart` + `Tuning.kt`; the anchor alarm consolidated to a single
native authority with liveness-based GPS-loss and `MODE_STATIC` audio; machine-
checkable rules (night-palette purity, cross-language threshold sync) backed by
tests.

**Decomposing `home_screen.dart` — in progress.** It is still a large
`StatefulWidget` managing a unified state machine for all navigation sensors. The
extraction is deliberately incremental (behind the existing tests, one concern at a
time, never a big-bang):

1. **Pull pure helpers into `utils/` so they can be unit-tested — DONE (first pass).**
   heading-source selection (`utils/heading_source.dart`, `heading_source_test.dart`);
   the `fitFontSize` layout helper (`utils/text_fit.dart`, `text_fit_test.dart`);
   date/time/stale/population formatters (`utils/formatting.dart`,
   `formatting_test.dart`). (Note: `_bearingMarkers` is view-model assembly that
   mixes services + `Palette`, not pure geometry — its math already lives in the
   tested `geo_utils.bearing`, so it stays in the widget.)
2. **Move self-contained classes/widgets to their own files — DONE (first pass).**
   The four `CustomPainter`s → `widgets/compass_painters.dart` (now public); the
   city/port detail bottom sheet → `widgets/city_detail_sheet.dart`
   (`CityDetailSheet`); the full-screen alarm splash → `widgets/anchor_alarm_overlay.dart`
   (`AnchorAlarmOverlay`, parameterised by the two animation controllers + `dayMode`).
   Each took its data via constructor (or the global `AnchorService`), so the moves
   were mechanical and behaviour-preserving. Also extracted the reusable
   `RelBearingArrow` (arrow + relative-direction ring, used by 4 cards) to
   `widgets/rel_bearing_arrow.dart`, and the GPS-cadence selection to a pure tested
   `GpsTuning.profile()` (`gps_profile_test.dart`). `home_screen.dart` shrank ~3360 →
   ~2340 lines; the suite is now 98 tests.

   **Guiding line for what's safe to extract now:** presentational widgets and pure
   functions whose correctness is verifiable by a quick feature check. The lifecycle
   pieces below are deferred precisely because their regressions surface only over a
   long run / real driving, which is expensive to verify.
3. **Extract the sensor lifecycle into a controller — DONE.** `SensorLifecycle`
   (`controllers/sensor_lifecycle.dart`) owns the GPS position stream, compass
   subscription, and 1 Hz tick timer plus their start/stop/pause/resume lifecycle.
   It holds NO sensor state and does NO orchestration — the widget passes its event
   handlers + a `buildSettings` callback, so the data flow and ordering are identical
   to the old inline subscriptions (deliberately the safe form: it moves the
   *plumbing*, not the order-sensitive handler bodies). Verify with the lifecycle
   manual checks (screen-off release, resume, GPS-on-lock, anchor across lifecycle).
4. **Display view-model + per-section widgets — DONE.** Introduced the view-model
   (`widgets/dashboard_vm.dart`): `DashboardVm` is an immutable per-frame snapshot of
   the display state (built by `_buildVm`), and `DashboardActions` bundles the action
   callbacks (built once in `initState`). Every section is now a presentational
   widget taking `(vm, actions)`: `HeadingSection`, `CoordsSection`, `CitySection`,
   `NavWaypointCompact`/`NavWaypointCard`, `MobSection`, and `AnchorCard`. Sections
   derive trivial palette colours from `vm.dayMode`; the VM carries only colours
   needing screen-side logic (heading source, city tier). Sections that show a live
   POI read the global service directly (`WaypointService`, `AnchorService`); the
   hold-to-clear gesture flows through `actions.startClear/cancelClear` +
   `vm.holdTarget/clearProgress`.

`home_screen.dart` is now ~1460 lines, down from ~3360 (−57%). It now does what a
screen should: owns the sensors/lifecycle (via `SensorLifecycle`) and state, builds
the VM + actions each frame, and composes the section widgets into the §3 layout.
Further reduction (e.g. moving the GPS/anchor/overlay orchestration into a real
presenter) is possible but optional — the god-widget smell is resolved.

Do not add unrelated concerns to `home_screen.dart` in the meantime; new sections
belong in their own widget/file, and new pure logic in a tested `utils/` module.
