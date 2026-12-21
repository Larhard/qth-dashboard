# Program guides

Per-program checklists for activators and chasers: what to prepare, do on
site, prove and send afterwards, and how logging works (who uploads where,
whether both sides must log, how QSOs are matched). They are reminders, not
the full rules: every item names the official page it comes from, and the
screen links to the rules.

## Where they open

- **A reference's details** (phone detail sheet, web planner POI details): tap
  the rule summary under *Activation* (it ends with "Checklist ›"). The guide
  opens for that reference and its items can be ticked.
- **Settings → Programs → Program guides…** (phone) and the planner's **⋮ →
  Program guides** (web): every program, read-only (no ticks).

In a guide: *Activator* / *Chaser* switch; activator sections *Before you go*,
*On site*, *Proof*, *After*; then *Logging*, *Multiple references*, *Links*
and *Sources*. Items not confirmed on an official page show "unverified —
check rules". Tap an item to tick it (with a reference) or to see its source
(read-only); long-press always shows the source. ZLOTA shows the zone and
minimum of the reference's asset type (all types from the list).

## Ticks

Stored per reference (`program_guide_ticks` in GetStorage: app storage on the
phone, localStorage on the web) as item ids plus the time of the first tick.
They stay until **Reset** (confirmed). Ticks are never cleared by themselves —
the *After* steps (uploading the log) are usually ticked after the activation
is logged — but once the reference is logged as activated on or after the
day of the first tick, the guide offers a reset for the next trip.

## Data

`assets/guides/program_guides.json` (format 1, ~100 KB), curated from the
research in `.claude/research/program-guides-*.json`. Loaded on the first
guide opened and kept for the session; parsed by
`lib/refdata/program_guides.dart` (pure Dart).

Item ids (`b1` before, `o1` on site, `p1` proof, `a1` after, `c1` chaser,
`hut1` … ZLOTA asset types) are stable: ticks are stored by id. When editing,
keep an item's id if it is the same step reworded; give a new step a new id;
never reuse an id. Keep items at most 120 characters, give each a `src` that is
one of the program's `sources`, set `verified: false` when an official page
does not confirm it, and bump `version`. `test/program_guides_test.dart`
checks these rules.
