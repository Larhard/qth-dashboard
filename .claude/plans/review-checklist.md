# Review checklist — bug classes found in earlier rounds

Give this to implementers (self-check) and reviewers (verify, don't rediscover).
Add every new class of real finding. Each real finding gets a regression test.

## Data and geometry
- Longitude wrap at ±180 (bounding boxes, grid lookups, online queries); latitude clamp at the poles.
- Case-sensitive ids (reference codes like `llro-0156`): normalise on store and lookup.

## Downloads and publishing
- Resume/truncation: Range resume against a changed file (use If-Range/validators), 416 treated as done, size not checked.
- Partially written outputs reused from cache after an interruption; "done" markers surviving a failed step.
- Empty, shrunk or truncated upstream answers accepted as good data.
- Version not bumped when content changed; published files overwritten in place.
- Merges that drop fields or entries they do not understand.
- Errors reported as warnings with exit code 0.

## Phone performance and battery
- UI-thread work over ~8 ms: parsing, scanning or sorting large tables in build(), on taps or on chip toggles.
- Large tables loaded per sheet/screen open and freed on close (load/unload churn).
- Caches keyed on a global revision so filter taps trigger full rescans.
- Work continuing while a screen is covered or the feature is off (sensors, timers, redraws).

## Resources
- Providers/clients/controllers created per build and never disposed.
- Old and new copies of large data resident at the same time.

## UI
- Night mode must be pure red: colours from Palette only, including photos/tiles via filters.
- Dialogs with text fields in landscape + keyboard: `scrollable: true`.
- Same gesture meaning across similar lists; destructive actions confirmed.

## Shared settings
- A screen that caches a value derived from a shared setting (e.g. the dashboard's nearest playground vs the Private toggle) must re-query when the setting changes elsewhere.

## Hosting
- Test server configs on the OLDEST supported distro packages (nginx 1.18: Ubuntu 22.04 / Debian 11), not only the latest image — e.g. its mime.types lacks .wasm.
- PowerShell: an if/else that yields a one-item array is unrolled to a string; splatting it (`@x`) then passes characters. Wrap in `@(...)` and test both branches.
