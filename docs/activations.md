# Activations, ratings and notes — mark, filter, import, export

The app keeps a list of the program references (SOTA summits, POTA parks,
WWFF areas, …) **you activated, with the dates**. It uses the list to show
which POIs you already have and to hide them on the map and in the Nearby
list. Any POI (references, cities, ports, playgrounds) can also be rated a
**favourite** or **avoid** (verified not attractive or not accessible) and
carry a free-text **note**.

The list is stored **locally**: in the app's storage on the phone, and in the
browser's local storage for the web planner (per browser and per site
address). Nothing is uploaded or synced. To move it between devices, export a
backup on one and import it on the other.

## Marking an activation

Open a reference's detail sheet (tap a POI on the map, the ⓘ button on the
dashboard, or an entry in the Nearby list). The **Your activations** block
shows the last activation and how long ago it was.

- **Mark activated** adds today. Long-press it, or use the calendar button, to
  pick another past day.
- The newest dates are listed, each with a button to remove it.

## Show filter

One **Show** selector on the phone map, the Nearby list and the web planner
chooses which references are shown:

| Choice | Shows |
|---|---|
| All | every reference; activated ones are drawn with a ring (faded when the last activation is older than 12 months) |
| Never activated | references without any date |
| Not this calendar year | no activation since 1 January |
| Not in 3 months / 1 year / 2 years | no activation in that rolling window |

Hidden references are left out of the clusters and counts too. The choice is
remembered.

## Ratings: favourite / avoid

Every POI has one of three levels: **default** (not rated), **favourite**
or **avoid** — for POIs you checked and found not worth it or not
accessible. The header of every detail sheet (references, cities, ports,
playgrounds; phone and web planner) has two buttons: **⊘ Avoid** and the
**☆ star**. Tapping one sets that level and clears the other; tapping the
lit one returns to default. No confirmation (nothing is deleted; a note
stays). Ratings have no date.

- On the map a favourite gets a small **star** beside its dot, in the
  category colour (pure red at night). It can carry the activation ring too.
- In the Nearby list a favourite row shows a star.
- Avoided POIs are hidden by default. When shown (filter **All**) they are
  drawn **dimmed and struck through** on the map, and dimmed with a ⊘ in the
  Nearby list.

### Rating filter

The rating chip next to **Show** (phone map, Nearby list) and the matching
button next to **Show** in the web planner open a menu with three modes:

| Mode | Shows |
|---|---|
| All | every POI; avoided ones dimmed and struck through |
| Default *(initial setting)* | every POI except avoided ones |
| Favourites | only favourites |

It combines with the Show filter — e.g. Favourites + "Not this calendar
year" lists the favourites you have not activated this year. Hidden POIs
leave the clusters and counts (the planner legend counts them as hidden). In
Favourites mode the Nearby list takes favourites however far away. The
dashboard's nearest POI follows the mode too (Default skips avoided POIs;
Favourites shows the nearest favourite of the category, or nothing), and
"Playgrounds within X m" and the online playground lookup leave avoided
playgrounds out unless the mode is All. The choice is remembered (one
setting per phone / browser). An older "★ favourites only" setting carries
over as Favourites.

## Notes

Every detail sheet has a **Note** section: **Add note** / **Edit** opens a
multi-line editor (up to 2000 characters), **Delete** asks first. Clearing
the text and saving also asks before deleting. In the web planner the search
box also finds text in your notes (the result shows a snippet).

## How POIs are identified

- References by their code, **ignoring letter case** (`llro-0156` in the
  LLOTA list and an imported `LLRO-0156` are the same reference). Stored in
  upper case; older entries in another case are merged on start-up.
- Cities, ports and other places without a code by **name and position**:
  `NAME@lat,lon`, the coordinates rounded to 4 decimals (about 11 m), e.g.
  `GDANSK@54.3520,18.6466` (ASCII letters upper case). All city lists (large,
  regional, local) share their ratings and notes (category `city`).

## Importing an ADIF log

Phone: **Settings → Activations → Import (ADIF / backup)…**, then pick an
ADIF (`.adi`) file exported from your logger. The app reads the file,
shows a preview ("N activation days on M references, …, K unknown
references") and imports only after you confirm. The web planner's
activation import takes the same files.

Only **your own** references (the activator side) count. These ADIF fields
are read:

| Field | Program |
|---|---|
| `MY_SOTA_REF` | SOTA |
| `MY_POTA_REF` | POTA |
| `MY_WWFF_REF` | WWFF |
| `MY_IOTA` | IOTA (`EU5` / `EU 5` become `EU-005`) |
| `MY_SIG` + `MY_SIG_INFO` | the program named in `MY_SIG` (POTA, WWFF, GMA, HEMA, COTA/WCA, BOTA, LLOTA, SiOTA, ZLOTA, MOTA, TOTA, …) |

- The other station's fields (`SIG`, `SIG_INFO`, `SOTA_REF`, `POTA_REF`,
  `WWFF_REF`, `IOTA`) are **never** read. A chaser QSO is not an activation.
- Two-fers in one field are split on `,` or `;`. A POTA location suffix
  (`US-0001@US-CA`) is dropped.
- The date is `QSO_DATE` as logged, which is **UTC**. It is stored as that
  calendar day, so an evening activation west of Greenwich may show the next
  day. QSOs dated in the future are skipped.
- References not found in the installed reference lists are not imported.
  The preview lists them. Update the lists in Settings and import again if
  needed.
- QSOs on one reference on one day make one activation date. The number of
  QSOs is not checked: the app does not decide whether an activation was
  valid.

## Backup (JSON)

**Settings → Activations → Export backup…** shares a JSON file with every
stored date, rating and note. Import it on another phone with the same
Import button, or in the web planner. Format (version 3):

```json
{"format": 3,
 "activations": [{"program": "sota", "ref": "SP/BT-001", "dates": ["2025-07-14"]}],
 "favourites": [{"category": "sota", "id": "SP/BT-001"},
                {"category": "port", "id": "HEL@54.6000,18.8000"}],
 "avoid": [{"category": "playground", "id": "N123456"}],
 "notes": [{"category": "city", "id": "GDYNIA@54.5189,18.5305", "text": "Marina"}]}
```

`program` / `category` is the app's category id (`city` for every city
list), `ref` / `id` as described above, dates are `yyyy-mm-dd`. Unknown
categories and invalid entries are skipped. Version 2 files (no `avoid`)
and version 1 files (activations only) still import. A file with a newer `format` is refused ("update the
app").

**Importing never deletes anything.** It only adds dates and ratings that
are not stored yet, and notes for POIs without one, so importing the same
file twice changes nothing. When a POI already has a **different** note, the
two are kept together: the imported text is added below yours after a `---`
line (if one text already contains the other, the longer one is kept). A POI
you already rated keeps **your** rating when the file rates it the other way
(favourite here, avoid there); the preview counts such conflicts. Unrated
POIs take the file's rating. The preview says how many favourites and
avoided POIs are new and how many notes would be added or change. To start over, use
**Clear all activations…** (export a backup first: it cannot be undone).
