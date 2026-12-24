# QTH Dashboard

A high-readability GPS navigation tool for Android, built for outdoor, maritime,
and ham radio use. Optimised for glanceability in direct sunlight, wet conditions,
and one-handed operation. Works fully offline, including a map with a bundled
world basemap and optional offline map files. A companion **web planner** runs
in a PC browser for planning trips across many POIs.

> **Vibe-coded.** Built interactively with an AI assistant. No formal testing,
> safety audit, or regulatory review has been performed. The author provides this
> software as-is, without any warranty — including fitness for navigation, safety,
> or emergency use. **Never rely on this app as your sole means of navigation.**

---

## Features

### Heading display

Two display modes — long-press the arrow/rose to toggle:

**Arrow mode**
- **Primary arrow** (full colour) shows the active source; **secondary arrow** (30 % opacity) shows the other
- Reference ring around the arrow with 4-tick crosshair (N/E/S/W absolute positions)
- POI dots on the ring at absolute compass positions (North = 12 o'clock)
- **Relative dot ring** around every bearing arrow (city, waypoint, MOB) shows where to turn: 12 o'clock = ahead, 3 = right, 9 = left

**Wind-rose mode**
- Compass ring rotates so your heading is always at 12 o'clock
- **North marker**: red arc on ring + inward tick pointer — traditional convention, clearly distinct from waypoint dots
- **Heading cursor**: fixed white triangle at 12 o'clock indicates travel direction
- **Secondary bearing** shown as a prominent dash on the ring
- POI dots rotate with the rose (relative positions)

**Heading sources** — long-press the degree readout to cycle:
- **GPS course** (green `#55DD55`) — used above 5.4 km/h; true-north corrected
- **TRK** (yellow `#DDCC00`) — smoothed track bearing from a spatial point buffer; clearly distinct hue from GPS
- **MAG** (white / dim red) — magnetic compass + WMM declination; primary when stationary

### GPS Coordinates
- Three formats: **DD° MM.MMM'** (default), **DD.DDDDDD°**, **DD° MM' SS.SS"** — long-press to cycle
- **IARU/Maidenhead** locator, 8-character extended format (`JO62mm80`)
- **MGRS** — long-press the locator to switch type
- Tap coordinates or locator to copy to clipboard
- GPS-calibrated clock (UTC or local — long-press to switch), altitude, and accuracy

### Nearby POI (cities, ports, ham-radio references)

The POI section on the dashboard shows the nearest point of interest of the
**current category**. **Long-press** it to cycle through the enabled categories;
**tap** it to copy the coordinates (`lat, lon`, pastes into any map app); the
**ⓘ** button opens the full detail sheet.

| Category | Tag | Dataset |
|----------|-----|---------|
| Cities — large | METRO | Top 5 000 cities (GeoNames) |
| Cities — regional | CITY | Cities ≥ 5 000 pop. |
| Towns — local | TOWN | Cities ≥ 1 000 pop. |
| Ports & marinas | PORT | WPI + GeoNames harbours / marinas |
| SOTA | SOTA | Summits On The Air |
| GMA | GMA | Global Mountain Activity (GMA-only refs; SOTA summits also count) |
| HEMA | HEMA | HuMPs Excluding Marilyns (smaller hills) |
| SBW | SBW | Sächsischer Bergwettbewerb (Saxony summits) |
| POTA | POTA | Parks On The Air |
| WWFF | WWFF | World Wide Flora & Fauna |
| ZLOTA | ZLOTA | New Zealand On The Air: huts, lakes, islands, parks, volcanoes, lighthouses |
| IOTA | IOTA | Islands On The Air (group centre + bounding box) |
| GIA | GIA | GMA German Islands (mostly European inland islands) |
| LLOTA | LLOTA | Lagoons & Lakes On The Air |
| BOTA | BOTA | Worldwide Bunkers On The Air |
| TOTA | TOTA | Towers On The Air (rozhledny.eu) |
| COTA | WCA | World Castles Award (castles with known coordinates) |
| MOTA | MOTA | Mills On The Air (GMA) |
| SiOTA | SIOTA | Silos On The Air (Australia) |
| ARLHS | ARLHS | ARLHS World List of Lights (also shows ILLW / WLOTA cross-refs) |
| WLOTA | WLOTA | World Lighthouses On The Air |

For ham references the section shows the reference code and name (e.g.
`SP/BZ-005 Turbacz`), and compact pictogram chips. The chips show points (and
any seasonal bonus), the activation zone (vertical ±25 m, a radius, inside the
area, or on the island), and the QSOs needed. Near a SOTA/GMA summit (≤ 3 km)
the app also estimates whether you are inside the activation zone from GPS
altitude (MSL). This is approximate, ±10–20 m. Each program's own rules are
authoritative; the detail sheet links to them.

- **Settings & reference data** (waypoints screen → ⋮ menu): turn each
  category, including every city size, on or off. The same screen updates the
  reference lists over the network or reverts them to the built-in copy.
- **Nearby POI list** (waypoints screen → ⋮ menu): pick categories (cities
  too) and see POIs sorted nearest-first. Tap a row to copy its coordinates;
  long-press a row (or tap ⓘ) for details.

Categories with no data (setup scripts not yet run) are skipped automatically.
In **Port mode**, the VHF working channel and radio call sign are shown when
available.

### Waypoints and MOB

**MOB (Man Overboard / emergency marker)**
- Tap **MOB** to drop an emergency waypoint at the current position
- Shows bearing, distance, coordinates (all formats), locator, and timestamp
- **Hold the MOB card for 3 s** to clear — animated progress ring fills the border
- MOB is always visible at the bottom of the screen (landscape and portrait)

**Navigation waypoints**
- Open the **Waypoints screen** (pin icon, top-right) to manage saved waypoints
- Tap a waypoint to activate as navigation target; active waypoint shows bearing and distance
- Tap `+` to add a waypoint by entering coordinates
- **Hold the nav waypoint card for 3 s** to deactivate
- **Drag the handle** to reorder the list — order persists across restarts
- **Long-press** a waypoint to edit name and coordinates
- **Checklist icon** in the AppBar to enter multi-select mode:
  - Tap tiles to toggle selection; select-all / delete selected / export selected
  - Back or × to exit multi-select mode

Both MOB and a navigation waypoint can be active simultaneously.

### Anchor alarm

A drag/anchor-watch alarm for sailing, set up from the Waypoints screen (long-press
guarded, so it can never be triggered from the main display while underway):

- Drop the anchor at the current position with a configurable **radius (10 m –
  1000 m)** and a **warning ring** (default 80 % of radius).
- **Two levels:** a gentle warning (soft ping every 8 s + double vibration), then a
  continuous, deliberately-harsh speaker siren + vibration + flashlight strobe +
  full-screen blink. The alarm sounds **regardless of silent / mute / DND / lock**.
- Also escalates on **genuine GPS loss** (60 s → warning, 180 s → alarm) and on
  **low battery while not charging** — never on a stationary boat with working GPS.
- The alarm **latches**: returning inside the radius does not silence it. Dismiss by
  **holding the mute button for 3 s** (progress bar); a tap won't dismiss it.
- A **test button** plays the siren at 10 % volume from the speaker.
- **Survives** app restart and reboot via a foreground service; the live status
  stays in sync on the main view. Runs at full robustness regardless of charger.

### Floating compass overlay

An always-on-top mini compass shown over other apps (maps, messaging):

- Compass + numeric heading + one coloured line per active POI (city / waypoint /
  MOB / anchor), each with bearing + distance, in the same palette as the dashboard.
- Native rendering (no second Flutter engine) to stay light on memory and battery.
- Draggable; tap to jump back to the dashboard. Enable from the Waypoints screen
  (requires the *"Display over other apps"* permission). Shown only in the
  background — never on top of the full dashboard.

### GPX import / export

- **Export** (upload icon) — generates a valid GPX 1.1 file and shares via Android share sheet (email, cloud storage, OsmAnd, Garmin, etc.)
  - In multi-select mode: exports only selected waypoints
- **Import** (download icon) — opens a system file picker; also works by opening a `.gpx` file from any app
  - Only `<wpt>` waypoints are imported; track points (`<trkpt>`) and route points are ignored
  - Duplicate detection uses **position** (within ~10 m) + **base name** (stripping ` (N)` suffixes):
    - Position + name match → silently skipped; existing point gets an amber **DUPE** badge
    - Name conflict, different position → imported with an auto-incremented suffix; gets a green **NEW** badge
    - Same position, different name → both coexist; imported as **NEW**
  - **Undo** button available for 8 s after every import
  - Highlight badges (NEW / DUPE) persist until leaving the Waypoints screen or starting a new import

### Map

Open the map from the Waypoints screen (**⋮ → Map**). It is built for
planning across many POIs at once.

- **Works offline.** A small world basemap (Natural Earth: land, lakes,
  coastlines, rivers, borders) is bundled in the APK and drawn in palette
  colours, so night mode is pure red.
- **Layers** (top-right button): offline basemap · installed **offline map
  file** · **OpenStreetMap**, **OpenTopoMap** and **Poland – aerial photo
  (GUGiK)** as online layers when connected. Online tiles are loaded only for
  the view on screen, cached (size-capped) and refreshed per HTTP headers; never downloaded in bulk — only the area around what you view is fetched ahead (a 4-tile ring at the viewed zoom, 2 one zoom lower, 1 below that, at all lower zooms; never higher zooms), a few per second. The basemap stays underneath, so a lost
  connection never leaves an empty map. Attribution is always visible.
- **Several POI categories at once** (cities, ports, every ham program),
  clustered only where dense; one painter draws them all, so 100 000+ POIs
  stay smooth.
- Opens on your **current position** with follow-me on; pan to turn it off,
  tap the GPS button to turn it back on.
- **Tap a POI** for the same detail sheet as on the dashboard (points,
  activation zone, QSOs needed, rules, **Reference page** link, your
  activations) and **Navigate here**. Tap a waypoint to navigate to it.
  **Long-press** empty map to add a waypoint.
- Position with heading, waypoints, the active target line, MOB and the
  anchor swing circle are drawn on top.

### Offline maps

Detailed maps for use without network are **raster MBTiles** files.
**Settings → Offline maps…** (also in the map's layer menu):

- **Catalogue** — region maps rendered for this app from OpenStreetMap +
  Copernicus DEM (Polish mountains, Poland, Baltic coast), downloaded from the
  project's GitHub release. A custom catalogue address can be set for your
  own builds.
- **Download from a link** — any `.mbtiles` URL, with an optional SHA-256.
- **Poland aerial photo** — the GUGiK orthophoto of the area shown on the map,
  for small areas (capped at 30 000 tiles, zoom ≤ 17).
- **Import a file** already on the phone.
- Downloads start only when you tap, **resume** after an interruption
  (HTTP Range), and are SHA-256 checked. Several maps can be installed; one
  is shown at a time. In night mode the tiles are recoloured to pure red.

How to render, package and publish map files on a PC (QGIS in Docker,
Windows or Linux), and the phone side in detail: **[docs/offline-maps.md](docs/offline-maps.md)**.
To host the map files (and the web planner) on your own server instead of
GitHub Releases, see **[docs/hosting.md](docs/hosting.md)**; the app takes any
catalogue address.

### Activations

Keep track of the references **you activated, with dates**:

- **Mark activated** (today or a picked day) and the history are in every
  reference's detail sheet.
- One **Show** selector on the map, the Nearby list and the web planner:
  All · Never activated · Not this calendar year · Not in 3 months / 1 year /
  2 years. Hidden POIs are left out of clusters and counts. In *All*,
  activated POIs get a ring.
- **Settings → Activations**: import an **ADIF log** (your own references
  only: `MY_SOTA_REF`, `MY_POTA_REF`, `MY_WWFF_REF`, `MY_IOTA`,
  `MY_SIG`/`MY_SIG_INFO`; UTC dates), import / export a **JSON backup**, clear
  all. Importing only adds dates. Details: **[docs/activations.md](docs/activations.md)**.
- Stored locally on each phone and in each browser; move them with the backup
  file.

### Web planner (PC)

**QTH Planner** is a Flutter web app for planning at a PC, in any current
browser on Windows or Linux. It is a static site (see
[Build the web planner](#build-the-web-planner)).

- The same map, POI clustering, detail sheets and Show filter as the phone,
  with OpenStreetMap / OpenTopoMap / GUGiK aerial photo tiles (online,
  interactive viewing only).
- Category chips (multi-select), search by reference, name, coordinates or
  Maidenhead locator, a legend.
- Waypoints: click to add, edit in the side panel, **open / save GPX** to move
  plans to and from the phone.
- Activations: mark dates, import / export (same ADIF and backup files as the
  phone). Stored in the browser's local storage.
- Reference lists are the ones **bundled at build time** (most program sites
  block browser downloads); rebuild to update them. Reopening restores the
  last map position.
- **Bandplan** and **Program guides** have their own toolbar buttons (and
  stay in the ⋮ menu).
- **Use my location** (optional, **off by default**; ⋮ menu, the palette, or
  the location button on the map). Nothing asks the browser for your position
  until you turn it on. When on, the map shows your position with an accuracy
  circle, and POI details show the bearing and distance from you. The map does
  not follow you: **Go to my location** (the map button or `m`) centres it
  once. The choice is remembered. On a later visit it resumes without asking
  only if the browser already allows location for the site; otherwise it
  waits for a click. Turning it off stops location at once. It needs a secure
  page (https or localhost); on plain http it shows as unavailable. Your
  position stays in this browser: it is never sent anywhere, stored, or put in
  the address bar (the online map tiles for the area you view are loaded as
  usual).
- **Phones and small windows** (decided by the window size, so a narrow
  desktop window gets it too): below 600 px wide the category chips collapse
  into one **Programs (N on)** button that opens a sheet with a 48 dp row per
  program, All / None and a filter field; the toolbar keeps day / night,
  waypoints and ⋮ (bandplan, program guides, open / save GPX, location,
  offline, tile cache, keyboard shortcuts and licences move there); the search
  box spans the map; the waypoint list opens under the map. Below 500 px high
  (landscape phones) the toolbar stays as on a PC and the **Programs** button
  sits beside the search box instead of the chips. The legend shortens to
  "+N more" on a short map, and nothing covers the map attribution.

#### Keyboard shortcuts

Press **`?`** (or the keyboard button in the toolbar) for the full list. Keys
work when no text field has focus; **Esc** leaves a field. Obvious keys and
vim keys both work. One registry (`lib/planner/planner_shortcuts.dart`)
drives the keys, the `?` help (grouped, it lists the screens' and dialogs'
keys too), the palette and the tooltips; a test checks that no key is bound
twice. Everything works without a mouse: with a keyboard in use, the focused
control has a ring and buttons show their key (`[d] Download`); on touch
nothing changes.

| Keys | Action |
|---|---|
| `?` | Keyboard shortcuts (help). Inside: `j k` / `↓ ↑` scroll, `Ctrl+D Ctrl+U` / `PgDn PgUp` half a page, `g G` / `Home End` top / bottom, `Esc` / `q` close |
| `:` or `Ctrl+K` | Command palette: fuzzy search over every action, each program by name or id, `go to 49.5 20.1`, `zoom 12`; vim aliases `:q`, `:w` (save GPX), `:e` (open GPX), `:bandplan`, `:guides`, `:night` / `:day`, `:menu`, `:sota` (toggle SOTA), `:only sota`. Recently used commands come first. Inside: `↑ ↓` / `Ctrl+N Ctrl+P` / `Ctrl+J Ctrl+K` move (the list scrolls with the selection), `Enter` runs, `Esc` closes |
| `Esc` | Closes the topmost thing: dialog, sheet, menu, help, palette, POI details, screen (back through the address). On the plain map: cancels Add mode, else clears the search. A focused control: back to the map |
| `q` | Closes a screen, dialog, sheet or menu (never on the plain map; in lists that filter as you type — the picker, the guides list — `q` is a letter: use `Esc`) |
| `d` / `D` | Night mode (pure red) on / day mode (`Shift+D`). Not a toggle: `d` at night only shows a hint, so a stray key cannot light the screen up. The toolbar button toggles |
| `b` / `g` | Bandplan / Program guides (`b` again: close). Each gets its own address, so Back works |
| `←↓↑→` or `h j k l` | Pan the map (smooth; hold to keep moving). With `Shift` (`H J K L`): a bigger step |
| `+` `=` `i` / `-` `o` | Zoom in / out |
| count + key | Repeat a move or zoom: `3j`, `2+` (the pending count shows in the corner) |
| `1`–`9` | Toggle the first nine pinned chips of the top bar, in bar order (each chip shows its digit; `?` lists the current mapping). A digit followed within 0.4 s by a move or zoom key is a count instead |
| `t` + letter | Toggle any program by its letter: `t s` SOTA, `t p` POTA, `t w` WWFF, `t g` GMA, `t h` HEMA, `t i` IOTA, `t z` ZLOTA, `t l` LLOTA, `t b` BOTA, `t t` TOTA, `t c` WCA, `t m` MOTA, `t a` ARLHS, `t f` WLOTA, `t x` SBW, `t o` SIOTA, `t e` GIA, `t r` ports, `t k` playgrounds; places take two letters: `t u m` / `t u c` / `t u t` large / regional / local. The picker, the Programs sheet and the chip tooltips show each program's letters; the pending keys show in the corner (0.4 s) |
| `T` + letter or `Shift+1`–`9` | Show only that program; the same again brings the previous set back (hopping between "only" keeps the set from before) |
| `0` | All award programs on; again: back to your usual set |
| `p` | Program picker: type to filter at once (no `/`). `↓ ↑` / `Ctrl+N Ctrl+P` / `Ctrl+J Ctrl+K` move (the list scrolls), `Home End` first / last, `Space` toggles, `Ctrl+O` only this, `Ctrl+A` / `Ctrl+D` all listed on / off, `1`–`9` toggle, `Enter` closes, `Esc` clears the filter, then closes. The phone's Programs sheet takes the same keys (a typed letter starts its filter). `Ctrl+B` pins / unpins the highlighted program to the top bar, `Alt+↑ ↓` (or `Shift+↑ ↓`) moves a pinned one along the bar; the mouse has a pin per row and ↑ ↓ buttons |
| Top bar | Choose which programs show as chips and in what order (pins, above). Default: every program, in program order — nothing changes until you pin. Digits `1`–`9` are the first nine pinned chips and change only when you edit the bar (pin, unpin, reorder) — never when programs go on or off. A program turned on another way (`t` + letter, the picker, the palette, `0`, solo, an address) appears after a thin divider with a lighter outline and its `t` letters instead of a digit (`tw WWFF`), in program order, and goes away when turned off. Pinning it (`Ctrl+B` in the picker, or right-click / long-press the chip → Pin) puts it at its program-order place among the pinned ones (WWFF between SOTA and PLAY) and the bar renumbers once; move it with `Alt+↑ ↓`. Right-click / long-press a pinned chip: remove it from the bar. Off the bar is not off the map: `t` + letter, `p` and the palette reach every program. The picker and the phone's Programs sheet list the bar first. Saved in the browser |
| `/` | Search box. `Enter` searches and gives the keyboard to the map; one result opens at once. While results are listed, `↓ ↑` / `Ctrl+N Ctrl+P` (in the box also `Ctrl+J Ctrl+K`) move the highlight (centred) instead of panning, and `Enter` opens it (fly-to + details). In the box, `Enter` on the searched text with a result highlighted opens it; an edited text searches again. Keys typed while a search is still running are kept: `/kraków Enter ↓ Enter` opens the first result as soon as it is in (`Enter Enter` too). `n` / `Shift+N` next / previous result. `Esc`: the highlight first, then (in the box) leaves the field, (on the map) clears the search. After closing a result's details, `↓ Enter` opens the next |
| `a` | Add mode: a cross marks the map centre, `Enter` places the waypoint there (or click the map); `a` again cancels |
| `w` / `W` | Waypoint panel / its list with the keyboard (at once: the next key already moves in it): `j k` / `↓ ↑` move, `Enter` fly to, `f` target, `r` rename, `e` coordinates, `x` / `Del` delete (asks), `J K` reorder, `Esc` back to the map |
| `m` / `F10` / Menu key | The ⋮ menu (`j k` move, `Enter` picks; `Esc` closes); `:menu` in the palette |
| `.` ("here") | Go to my location (when the browser offers location; the map button does the same). Turn it on / off from the ⋮ menu or the palette (`:gps`) |
| `Tab` / `Shift+Tab` | Reach the toolbar, chips and panels; then arrows / `h j k l` move between controls, `Enter` / `Space` press, `Esc` back to the map |
| Bandplan | A list: the first band is highlighted when it opens, `↓ ↑` / `j k` move from band to band (`b ↓ ↓ Enter` opens the third band). `Enter` / `Space` open / close it, `l` / `→` open, `h` / `←` / `Esc` close. In an open band `↓ ↑` scroll its detail first and at its end go on to the next / previous band (which opens: reading on). `Ctrl+D Ctrl+U` half a page, `Home` / `G` / `End` first / last band, `r` next IARU region, `a` all bands, `/` or `f` the frequency field (`Enter` there highlights and opens the band of the typed frequency, the list gets the keyboard back), `s` settings |
| Program guides | List: type to filter at once (tag or name: `wwf`, `parks`, `light`; a visible filter field on the phone, never focused by itself), `↓ ↑` / `Ctrl+N Ctrl+P` (and `j k` outside the field) move, `Enter` / `l` open, `Esc` clears the filter, then closes (`g` while filtering is a letter: close with `Esc`). Guide: `h l` / `← →` previous / next program, `j k` scroll, `a` / `c` activator / chaser |
| Dialogs and sheets | Open with the first sensible control focused; `j k` / arrows / `Tab` move, `Enter` / `Space` press, `Esc` / `q` close and the focus returns. Offline: `d` download, `x` remove, `r` reload. Map cache: `c` clear (asks; Cancel focused). POI details: `a` add as waypoint. Program chooser for a shared link: `1`–`9` |

Browser and system keys (`Ctrl+L`, `Ctrl+T`, `Ctrl+W`, `Ctrl+R`, `F5`, Alt and
Meta combinations) are never taken.

### Day / Night mode
- **Day** — semantic colour palette: green = GPS, yellow = TRK, amber = MGRS/time, cyan = ports, orange = nav waypoints, red = emergency
- **Night** — red-only palette (hue ≈ 0°, varying brightness only); no greens, blues, or ambers; preserves rhodopsin for marine and hiking use
- **Hold the moon / sun icon** to switch — deliberate hold prevents accidental activation
- All UI elements — tooltips, dialogs, snackbars, ripples, tab highlights — follow the palette; no greys in night mode

The entire UI uses a unified colour system: `kD*` day + `kN*` night constants in
`theme/palette.dart`, resolved through a `Palette` semantic resolver so each
role's day/night choice is defined once. The pure-red night rule is enforced by a
test (`test/palette_test.dart`).

### GPS on lock screen
- GPS pauses when the screen turns off by default (saves battery on long hikes)
- **Long-press** `GPS @ lock` to toggle **ON LOCK** — GPS keeps running via a foreground service
- ON LOCK requires the *"Allow all the time"* location permission; prompted on first enable

### Pocket lock
- **Long-press** `phone @ sensor` to toggle proximity-based screen dimming
- Phone in pocket for 5 s → screen dims to black, touch is blocked
- Screen restores immediately when phone is taken out; charger bypasses the feature entirely
- Uses brightness + touch-blocking only — biometric unlock works instantly

### Debug screen
Hold the bug icon (top-left). Four tabs:

| Tab | Contents |
|-----|----------|
| GPS | Fix quality, satellite count per constellation, stale timer |
| Heading | All bearing sources (GPS course, TRK, MAG), declination, track buffer canvas |
| Locators | All coordinate formats, Maidenhead 4/6/8, MGRS, nearest city per mode |
| Sensors | Proximity, environmental (temp, pressure, light, humidity), gravity, linear acceleration, battery |

---

## Project structure

```
qth_helper/
├── lib/
│   ├── main.dart                    # App entry; mode-aware Material theme
│   ├── main_planner.dart            # Web planner entry point
│   ├── config/tuning.dart           # Dart tunables (GPS cadence, display, map, downloads)
│   ├── config/ref_sources.dart      # Download URLs + attribution per ham program
│   ├── config/data_licences.dart    # Data licence notices (licences page)
│   ├── theme/palette.dart           # kD*/kN* colours + Palette semantic resolver
│   ├── settings/display_settings.dart # Persisted display preferences
│   ├── models/
│   │   ├── city.dart
│   │   ├── ham_ref.dart             # Ham reference + normalized TSV codec
│   │   ├── poi_category.dart        # Every POI category (city tiers, port, programs)
│   │   ├── poi_hit.dart             # One nearby result (city or reference)
│   │   ├── waypoint.dart
│   │   ├── activation_log.dart      # Activation dates, Show filter, JSON backup
│   │   ├── activation_import.dart   # ADIF + backup import
│   │   └── map_catalog.dart         # Offline-map catalogue contract
│   ├── refdata/                     # Pure Dart, shared with tool/fetch_refs.dart
│   │   ├── csv.dart                 # Streaming RFC 4180 reader
│   │   ├── parsers.dart             # Upstream format → HamRef, one per program
│   │   ├── fetch.dart               # Download orchestration (single / multi-part)
│   │   ├── ref_table.dart           # Columnar table + 1° grid nearest-K + viewport query
│   │   ├── activation_rules.dart    # Zone / QSO reminders + summit-zone estimate
│   │   ├── poi_cluster.dart         # Viewport clustering for the map
│   │   ├── basemap.dart             # Bundled world basemap codec
│   │   └── ref_links.dart           # Per-reference program web page
│   ├── map/                         # Shared map widget (phone + web): basemap, POI, nav layers
│   ├── planner/                     # Web planner screens (no dart:io, no platform channels)
│   ├── screens/
│   │   ├── home_screen.dart         # Main navigation display
│   │   ├── waypoints_screen.dart    # Waypoint list, GPX import/export, anchor setup
│   │   ├── about_screen.dart        # Legal notices and open-source licences
│   │   ├── settings_screen.dart     # POI switches, reference updates, offline maps, activations
│   │   ├── map_screen.dart          # Phone map
│   │   ├── offline_maps_screen.dart # Offline map downloads / import
│   │   ├── nearby_poi_screen.dart   # Nearest-first POI list with category filter
│   │   └── debug_screen.dart        # 4-tab sensor / GPS / heading debug view
│   ├── services/
│   │   ├── anchor_service.dart      # Anchor-alarm presenter (polls native snapshot)
│   │   ├── city_service.dart        # Spatial grid lookup (cities and ports)
│   │   ├── declination_service.dart
│   │   ├── environment_service.dart # Sensor stream (proximity, env, motion)
│   │   ├── overlay_service.dart     # Floating-compass overlay controller
│   │   ├── poi_service.dart         # Enabled/current POI category, nearest, nearby
│   │   ├── reference_service.dart   # Bundled vs downloaded lists, lazy isolate load
│   │   ├── ref_updater.dart         # On-device reference "Update" (explicit tap)
│   │   ├── waypoint_service.dart    # MOB + nav waypoints, GPX import, undo
│   │   ├── activation_service.dart  # Activation dates + Show filter (phone + web)
│   │   ├── offline_map_service.dart # Installed MBTiles maps (phone)
│   │   ├── map_download_service.dart # Catalogue / link / aerial downloads (phone)
│   │   ├── gugik_tiles.dart         # Polish aerial photo (GUGiK WMTS) layer
│   │   └── data_licence_registry.dart # Registers data notices (both entry points)
│   └── utils/
│       ├── anchor_math.dart         # Pure anchor-alarm level spec (unit-tested)
│       ├── coordinate_utils.dart    # DDM / DD / DMS + Maidenhead
│       ├── formatting.dart          # Speed / distance / altitude / elapsed (unit-tested)
│       ├── geo_utils.dart           # Haversine + bearing
│       ├── gpx_utils.dart           # GPX 1.1 parse + build (xml package)
│       ├── mgrs_utils.dart
│       ├── track_bearing.dart       # Smoothed track bearing estimator
│       └── units.dart               # Barrel: re-exports palette + formatting + settings
├── android/app/src/main/
│   ├── kotlin/…/MainActivity.kt          # Lock-screen flags, pocket lock, file picker, sensors
│   ├── kotlin/…/Tuning.kt                # Native tunables (anchor thresholds, GPS, audio)
│   ├── kotlin/…/AnchorController.kt      # Anchor-alarm authority (latching state machine)
│   ├── kotlin/…/AnchorAlarmManager.kt    # Hardware driver (speaker siren, vibrate, torch)
│   ├── kotlin/…/AnchorMonitorService.kt  # Foreground service: GPS feed + survival
│   ├── kotlin/…/OverlayService.kt        # Floating-overlay host service
│   ├── kotlin/…/OverlayView.kt           # Native compass view for the overlay
│   └── AndroidManifest.xml               # GPS permissions + GPX intent filters
├── test/                            # Unit tests (anchor, geo, gpx, import, palette,
│                                    #   formatting, native↔Dart tuning sync)
├── assets/
│   ├── cities.tsv                   # Top-5 000 cities — committed (CC BY 4.0)
│   ├── cities_precise.tsv           # gitignored — create with fetch_cities.py
│   ├── cities_detailed.tsv          # gitignored — create with fetch_cities.py
│   ├── ports.tsv                    # gitignored — create with fetch_ports.py
│   ├── refs/                        # gitignored *.tsv + manifest — fetch_refs.(ps1|sh)
│   ├── basemap/                     # World basemap (Natural Earth) — fetch_basemap.dart
│   └── icon/                        # App icon PNGs — committed
├── tool/fetch_refs.dart             # Builds assets/refs/ with the app's own parsers
├── tool/fetch_basemap.dart          # Builds assets/basemap/ from Natural Earth
├── tool/build_map_catalog.dart      # Adds a region to the offline-map catalog.json
├── web/                             # Web shell for the planner
├── docs/                            # offline-maps.md, activations.md, hosting.md
├── deploy/                          # Self-hosting: nginx config + deploy scripts (docs/hosting.md)
└── scripts/
    ├── build_web.ps1 / .sh          # Builds the web planner (build/web)
    ├── offline_maps/                # PC offline-map rendering (QGIS in Docker)
    ├── create_stubs.py              # Placeholder assets (no internet needed)
    ├── fetch_refs.ps1 / .sh         # Wrappers for tool/fetch_refs.dart
    ├── fetch_cities.py              # Downloads GeoNames city datasets
    ├── fetch_ports.py               # Downloads NGA WPI + GeoNames + OSM ports
    └── generate_icon.py             # Generates icon via Pillow
```

---

## Building

### Prerequisites

| Tool | Version | Notes |
|------|---------|-------|
| [Flutter SDK](https://docs.flutter.dev/get-started/install) | 3.x stable | Add `flutter/bin` to `PATH` |
| Android SDK | API 21+ | Via Android Studio or `flutter doctor` |
| Python | 3.8+ | `python3` on Linux/macOS; `python` on Windows |
| [Pillow](https://pillow.readthedocs.io/) | any | `pip install Pillow` — icon generation only |

---

### Quick setup

Run the setup script once after cloning. It installs Flutter packages, creates
the required asset placeholders, and generates the app icon. No internet access
is needed for this step.

**Windows (PowerShell):**
```powershell
.\setup.ps1
```

**Linux / macOS:**
```bash
chmod +x setup.sh   # first time only
./setup.sh
```

The app is then ready to build and run with the built-in top-5 000 city dataset.
Full city and port data can be downloaded separately (see below).

---

### Run on device

```bash
flutter run
```

```bash
flutter devices             # list connected devices
flutter run -d DEVICE_ID   # target a specific device
```

---

### Build release APK

```bash
flutter build apk --release --target-platform android-arm,android-arm64
# Output: build/app/outputs/flutter-apk/app-release.apk
```

ARM only (what phones run): leaving out the x86_64 emulator libraries makes
the APK ~23 MB smaller. The release scripts (`scripts/release.ps1`,
`scripts/release.sh`, below) build it this way; for an emulator use
`flutter run` or a plain `flutter build apk --release`.

```bash
flutter install   # transfer and install directly over USB
```

---

### Build the web planner

```powershell
.\scripts\build_web.ps1                  # Windows
.\scripts\build_web.ps1 -BaseHref /qth/  # when served from a sub-path
```
```bash
./scripts/build_web.sh                   # Linux / macOS
./scripts/build_web.sh --base-href /qth/
```

Both run `flutter build web --release -t lib/main_planner.dart` and write a
static site to `build/web`. Try it locally with
`python3 -m http.server -d build/web 8080` and open <http://localhost:8080/>,
or copy `build/web` to any static web host. The reference lists in
`assets/refs/` at build time are the planner's data: run `fetch_refs` first
and rebuild to update them. For development: `flutter run -d chrome -t lib/main_planner.dart`.

**Host it on your own server** (nginx + Let's Encrypt, with the offline-map
packs next to it): `deploy/nginx/qth.conf` and `deploy/build.*` + `deploy/upload.*`
(or `deploy/deploy.*` for both),
step by step in **[docs/hosting.md](docs/hosting.md)**. Everything on the server
lives in one root owned by an unprivileged user, by default `/home/qth` (user
`qth`); another root such as `/var/www/qth` is one setting (hosting.md §1.1).

Deploying is two steps that can run apart, so a passphrase-protected ssh key
is asked for at the start of the upload instead of somewhere after a
minutes-long build:

```powershell
.\deploy\build.ps1                                   # no ssh: bundle in dist\deploy\ (deploy/build.sh)
.\deploy\upload.ps1 -HostName qth@qth.example.org   # ssh only: uploads the latest bundle (deploy/upload.sh --host …)
.\deploy\deploy.ps1 -HostName qth@qth.example.org -Web   # both in one go (deploy/deploy.sh --web)
```

---

### Versioning & releases

The version lives in **one place** — the `version: X.Y.Z+B` line of
`pubspec.yaml`. Everything else derives from it automatically:

- Android `versionName` / `versionCode` (via `flutter.versionName` / `versionCode`).
- The in-app **About** screen and licence page (read at runtime through
  `package_info_plus` → `AppInfo`, so they can never go stale).

`X.Y.Z` is semantic (major.minor.patch); `B` is the Android build number /
`versionCode`, which **must strictly increase** for every installed build.

**Bump the version** (any bump also increments `B`):

```powershell
.\scripts\bump.ps1 patch    # 1.2.3+7 -> 1.2.4+8   (also: major | minor | build)
```
```bash
./scripts/bump.sh patch     # Linux / macOS
```

**Cut a release** — bumps, builds a release APK, and writes a version-stamped
copy to `dist/`:

```powershell
.\scripts\release.ps1 patch   # default part is "build"
# → dist\qth_dashboard-v1.2.4+8.apk
```
```bash
./scripts/release.sh patch    # Linux / macOS
```

The build number is bumped by the explicit `release` command (not automatically
on every `flutter build`), so debug/hot-reload builds never churn the version and
each release gets a unique, monotonically-increasing `versionCode`.

---

### Download full city data (optional, ~10 MB)

The setup script ships with only the top-5 000 cities. For the Precise and
Detailed modes, download the extended datasets:

```bash
# Windows
python scripts\fetch_cities.py

# Linux / macOS
python3 scripts/fetch_cities.py
```

Downloads `cities1000.zip` from GeoNames and writes three files to `assets/`:

| File | Rows | Mode |
|------|------|------|
| `cities.tsv` | 5 000 | Large (always present) |
| `cities_precise.tsv` | ~47 000 | Precise |
| `cities_detailed.tsv` | ~140 000 | Detailed |

---

### Download port data (optional, maritime use)

Port data comes from three sources. NGA blocks automated downloads, so the
WPI file must be saved manually first:

1. Open <https://msi.nga.mil/Publications/WPI> in a browser
2. Under **Download Publication** click **Complete Volume** — saves `UpdatedPub150.csv`
3. Save the file anywhere on your machine

For the GeoNames harbour supplement, register a free account at <https://www.geonames.org/manageaccount>.

**Windows:**
```powershell
python scripts\fetch_ports.py --wpi-file "C:\path\to\UpdatedPub150.csv" --user YOUR_USERNAME
```

**Linux / macOS:**
```bash
python3 scripts/fetch_ports.py --wpi-file "/path/to/UpdatedPub150.csv" --user YOUR_USERNAME
```

---

### Download ham-radio reference lists (recommended, ~35 MB)

```bash
# Windows
.\scripts\fetch_refs.ps1
# Linux / macOS
./scripts/fetch_refs.sh
# A subset, or from a file you downloaded yourself:
./scripts/fetch_refs.sh --only sota,pota
./scripts/fetch_refs.sh --from-file sota=/path/to/summitslist.csv
# Re-clean the existing files after a codec change (no network):
./scripts/fetch_refs.sh --renormalize
```

The script writes `assets/refs/<program>.tsv` and `manifest.json`, which are
bundled into the next build. It uses the same parsers as the in-app updater.
If a program fails, its previous file is kept and the script exits with code 1.
Names are cleaned while writing: some sources (GMA's map service in particular)
serve double-encoded UTF-8 such as `KÄ™pa` for `Kępa`, and HTML entities. The
shared codec repairs these, so downloads made in the app are cleaned the same way.
The release scripts run it automatically before building. Set `SKIP_REFS=1`
to skip it, for example when offline. GMA and WCA are fetched politely, one
region or prefix at a time, about 830 requests in total.

### Regenerate app icon (optional)

Pre-generated icons are committed to the repo. Regenerate only if you change `generate_icon.py`:

```bash
python3 scripts/generate_icon.py   # python on Windows
dart run flutter_launcher_icons
```

---

## Permissions

| Permission | When required | Reason |
|-----------|---------------|--------|
| `ACCESS_FINE_LOCATION` | Always | GPS coordinates and speed |
| `ACCESS_COARSE_LOCATION` | Always | Fallback location |
| `WAKE_LOCK` | Always | Keep screen on |
| `FOREGROUND_SERVICE` | GPS on lock screen / anchor alarm | Android API 28+ |
| `FOREGROUND_SERVICE_LOCATION` | GPS on lock screen / anchor alarm | Android API 34+ |
| `ACCESS_BACKGROUND_LOCATION` | GPS on lock screen | Android 10+; granted via system prompt at runtime |
| `FOREGROUND_SERVICE_SPECIAL_USE` | Floating compass overlay | Android API 34+ |
| `SYSTEM_ALERT_WINDOW` | Floating compass overlay | Granted via system settings on first enable |
| `VIBRATE` / camera flash | Anchor alarm | Vibration + flashlight strobe during alarm |
| `INTERNET` | Only when connected and you use it | Online map layers you pick; reference *Update*; offline-map catalogue and downloads |

The core navigation features work with only the first three permissions. The
anchor alarm and floating overlay request the additional ones when enabled.
The app is fully usable **offline**. It uses the network only when connected
and only for what you choose: the online map layers you select (tiles for the
view on screen, cached (size-capped) and refreshed per HTTP headers; never downloaded in bulk — only the area around what you view is fetched ahead (a 4-tile ring at the viewed zoom, 2 one zoom lower, 1 below that, at all lower zooms; never higher zooms), a few per second), the reference-list *Update*, and offline-map
catalogue and downloads you tap. Nothing is fetched in the background and no
data is sent anywhere. Waypoints and activations stay on the device.

---

## Dependencies

| Package | Purpose |
|---------|---------|
| `geolocator` | GPS position stream + foreground service |
| `flutter_compass` | Magnetic compass heading |
| `get_storage` | Persistent settings and waypoints (pure Dart) |
| `url_launcher` | Open external links in the port detail sheet |
| `share_plus` | Share GPX export via Android share sheet |
| `path_provider` | Temporary directory for GPX file staging |
| `xml` | GPX 1.1 XML parsing and generation |
| `package_info_plus` | App version for the About screen (single source: `pubspec.yaml`) |
| `flutter_map`, `latlong2` | Map widget (phone and web planner) |
| `flutter_map_mbtiles`, `sqlite3` | Offline raster MBTiles maps (phone only) |
| `crypto` | SHA-256 check of downloaded offline maps |
| `file_selector` | Web planner: open / save files in the browser |

---

## Data sources, licences, and attribution

| Asset | In repo | Licence | Source |
|-------|---------|---------|--------|
| `assets/cities.tsv` | Yes (260 KB) | CC BY 4.0 | GeoNames |
| `assets/cities_precise.tsv` | No (gitignored) | CC BY 4.0 | GeoNames via `fetch_cities.py` |
| `assets/cities_detailed.tsv` | No (gitignored) | CC BY 4.0 | GeoNames via `fetch_cities.py` |
| `assets/ports.tsv` | No (gitignored) | PD + CC BY 4.0 + ODbL* | NGA WPI + GeoNames + OSM via `fetch_ports.py` |
| `assets/refs/*.tsv` | No (gitignored) | Program terms — see below | 17 programs via `fetch_refs` (sources in `lib/config/ref_sources.dart`) |
| `assets/refs/playground.tsv` + POI packs `playground-<region>.tsv.gz` | No (gitignored) / release or server | ODbL 1.0 — Derived Database, share-alike | OpenStreetMap via `tool/fetch_playgrounds.dart` — see [docs/playgrounds.md](docs/playgrounds.md) |
| `assets/basemap/*.bin` | Yes | Public domain | Natural Earth via `tool/fetch_basemap.dart` |
| Online map tiles (shown; brief capped HTTP cache, no bulk download) | — | © OpenStreetMap contributors (ODbL); OpenTopoMap CC BY-SA (SRTM) | tile.openstreetmap.org, tile.opentopomap.org |
| Polish aerial photo (online / small-area download) | — | "Źródło: Geoportal.gov.pl (GUGiK)", no access restrictions | GUGiK orthophoto WMTS |
| Offline map files (catalogue) | Release assets | ODbL produced work + Copernicus DEM notice | Rendered by `scripts/offline_maps/` — see [docs/offline-maps.md](docs/offline-maps.md#8-licences-and-attribution) |
| Source code | Yes | MIT | This project |
| App icon | Yes | MIT | This project |

\* `ports.tsv` is an **ODbL Derived Database** when generated with `--countries` (OSM inland marina data).

Ham-radio reference lists are downloaded from each program's official
public list; sources and attributions are in `lib/config/ref_sources.dart` and
on the in-app licences page. **Their redistribution terms have not been
verified.** Check each program's terms before publishing an APK that bundles
them. GMA and WCA come from GMA's public map endpoints, which are not a
documented API and may change; the same service supplies MOTA, GIA, SBW,
ARLHS and WLOTA, and its site footer states CC BY-SA. SiOTA's terms assert
copyright and forbid commercial use without agreement. ARLHS states
"Copyright ARLHS, LLC". HEMA has no export, so its public pages are read
(about 225 requests per update). ZLOTA comes from the ontheair.nz public API.
Beaches On The Air (no public list) and ILLW (no reliable coordinates) are
not included; ARLHS entries show their ILLW numbers.

All data notices (GeoNames, NGA, OpenStreetMap incl. playgrounds, Natural Earth, OpenTopoMap,
GUGiK, Copernicus DEM, every ham program) are on the in-app licences page
(About → Open Source Licences), from `lib/config/data_licences.dart`.

Full licence text: [LICENSE](LICENSE) · Third-party notices: [NOTICES](NOTICES)

---

## Known limitations

- **Magnetic declination** uses Android's `GeomagneticField` (WMM). Accuracy degrades between model update cycles (every 5 years) and at high latitudes.
- **GPS course** is only used above 5.4 km/h. Below that, the magnetic compass is primary and is susceptible to nearby metal or magnetic fields (e.g. a car-mount magnet).
- **TRK** requires ~80 m of movement to stabilise after a direction change, and at least two GPS fixes to initialise.
- **Ham-radio references** are snapshots as of the build or the last in-app update. IOTA positions are group centres, not islands. WCA covers only castles that GMA has coordinates for, a fraction of the full WCA list. Activation-zone chips are reminders, not rule checks.
- **City and port databases** are static snapshots. Port communication data (VHF channels, phone numbers) comes from the NGA WPI; accuracy depends on the publication date.
- **Pocket lock** uses brightness + touch-blocking, not a device lock. The screen dims to black and touch is disabled, but the keyguard remains normal so biometric unlock works immediately when the phone is taken out of the pocket.
- **Offline map downloads** run while the app is open (no background download service). If Android stops the app, tap **Resume**; the download continues from where it stopped.
- **Web planner** reference lists are fixed at build time, and its waypoints and activations live in that browser's local storage. Clearing site data deletes them, so save GPX / export a backup.
