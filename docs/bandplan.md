# Bandplan quick reference

A band-plan reference for portable operation, on the phone and in the web
planner. Offline: the plans are bundled; nothing is downloaded.

## Where to open it

- Phone: Waypoints screen ⋮ → **Bandplan**; the map's app bar (antenna icon);
  Settings → **Bandplan…** / **Bandplan settings…**.
- Web planner: ⋮ menu → **Bandplan** (region from the map centre).
- The gear icon on the bandplan screen opens its settings.

The dashboard itself is unchanged (no-scroll contract).

## What it shows

- **Frequency lookup** at the top: type `14.074`, `7074`, `145.500`,
  `10.368 G`, `14074 kHz`. A bare number below 1000 is read as MHz, then kHz,
  then GHz; from 1000 as kHz, then MHz (the first reading that falls in a band
  wins; others are listed as "Also could be"). The result: band, segment and
  its modes, your licence sub-band (US classes), a verdict ("OK for you: …" or
  "Not for you: not in your licence / none of your modes") with power, and the
  nearest centres.
- **Your bands**: one line per available band with up to five centres for
  your modes — calling / QRP first, then FT8 / FT4, then other centres, then
  customary (unverified) ones — plus the emergency (EMCOM) centres in a
  warning style. Tap a band for its detail: range, power, licence sub-bands,
  a segment bar, the segment list (dimmed when none of your modes fits),
  all centres for your modes (EMCOM always) and notes.
- **Show all bands**: bands outside your licence.
- Notes, disclaimer and sources of the plan.

Night mode stays pure red: segment types differ by brightness and hatching;
emergency marks are black on the brightest red.

## Settings (persisted, per device / per browser)

| Setting | Values | Default |
|---|---|---|
| Region | Automatic (ITU region of the GPS position, the map position or — without one — the last region used), Region 1, 2, 3 | Automatic (Region 1 until a position is known) |
| Licence (per plan) | the plan's presets, All bands, Custom | Region 1: Poland category 1; Regions 2 and 3: All bands |
| Available bands | chips; tapping one switches to Custom | from the licence |
| Your modes | CW, SSB, AM, FM, Digital, Wide data, SSTV, DV, ATV, Satellite, Beacons | CW, SSB, AM, FM, Digital, SSTV, DV |

Presets: Region 1 — Poland category 1 (500 W, every band; lower limits where
the plan says so) and category 3 (100 W on 160–10 m, 2 m, 70 cm, 3 cm).
Region 2 — US Amateur Extra, General, Technician (sub-bands and modes per
class from 47 CFR part 97). Region 3 — no presets.

The automatic region uses ITU lines A, B and C (47 CFR 2.104(b)) and
hand-digitised outlines of the former USSR / Mongolia / Turkey and Iran: it
can be wrong by tens of km near those borders; pick the region by hand there.

## Data

`assets/bandplan/index.json` lists the plans (id, name, region, file,
licence presets); one file per plan (`iaru_r1.json`, `iaru_r2.json`,
`iaru_r3.json`, format 1, described in `lib/refdata/bandplan.dart`).

- **Region 1**: IARU R1 HF plan (16 Oct 2020) and VHF Handbook v10.03 with
  Polish allocations (KTPC, licence regulation), translated from the Polish
  pocket-calendar YAML by `tool/bandplan/convert.dart`
  (`dart run tool/bandplan/convert.dart <ham_hf.yaml> <ham_vhf.yaml>`).
  Kept: every band 2200 m–23 cm with segments and centres, the microwave
  table (13 cm–1.2 mm, NB centres), QO-100 notes, EMCOM and NCDXF notes.
  Left out: the local repeater table and one local repeater centre.
- **Regions 2 and 3**: IARU R2 plan (Sep 2020), IARU R3 R3-004 Rev.2
  (Nov 2024), WSJT-X frequency list, 47 CFR part 97, ncdxf.org — from a
  research digest by `tool/bandplan/convert_regions.dart`. Source caveats are
  kept in the band notes (R2 80 m overlap split at 3625 kHz, R2 6 m repeater
  offset read as 500 kHz, R3 30 m 10100–10110 kHz CW assumed, R3 10 m
  boundary at 29590 kHz, US 60 m rule 91 FR 1430 with an unchecked effective
  date). Not covered: R2 33 cm and above 23 cm, R3 microwaves.
- **Unverified** centres (marked in the app): customary SOTA / POTA CW
  frequencies (7032, 14062 kHz), Japanese and Australian FM calling channels,
  R3 23 cm SSB calling.

Both converters validate their output with the app's own parser
(`Bandplan.validate()`: ordered, non-overlapping segments inside the band,
centres inside, known types, declared presets) and fail on Polish leftovers.
`test/bandplan_test.dart` checks the bundled files the same way.

Band plans are voluntary IARU recommendations: your licence and national
regulations decide what you may transmit.
