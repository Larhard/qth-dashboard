# Retro proposals — map run (2026-12-20)

Status of all: applied 2026-12-20 (user approved all five).

## 1. Checkpoint commits by path, never `git add -A` (overlord SKILL.md)
Problem: `git add -A` mid-parallel-run swept other slices' WIP and a 48 MB cache into commits (55b7858, 9fa14fa); reports were stale about what was committed.
File: .claude/skills/overlord/SKILL.md, "Checkpoints"
```diff
-- Update STATUS.md and **commit** after each verified slice, after fixes, and
-  before any long or risky step. If parallel slices are mid-edit, still commit
-  a checkpoint and say in the message which parts are in progress.
+- Update STATUS.md and **commit** after each verified slice, after fixes, and
+  before any long or risky step. Never `git add -A` / `commit -a`: stage by
+  explicit path from the implementer's touched-file list (`git add -- <paths>`),
+  then check `git diff --cached --stat` (nothing > 1 MB, nothing from another
+  slice). Files of slices still running stay uncommitted; do not commit them.
+- Before trusting a subagent's "already committed" claim, run
+  `git status --short <paths>` yourself.
```
Also add tool caches/outputs to .gitignore before tools run (check the real cache dir names under tool/ and deploy/; e.g. `tool/.cache/`, `deploy/**/work/`, `*.osm.pbf`, `*.mbtiles`).

## 2. File ownership per parallel slice (overlord SKILL.md + implementer.md)
Problem: two parallel implementers were both allowed to edit deploy/refresh/*; ownership reassigned mid-run.
SKILL.md, in the planning/briefing phase:
```diff
+- Parallel slices must have disjoint write sets. In every brief list
+  "You may edit: <paths>" and "Do not edit: <paths>". Before launching two
+  implementers, check the lists do not intersect (shared files -> serialise
+  those slices or give one owner and the other a request-list in its report).
```
implementer.md, How to work:
```diff
+0. Edit only files in your brief's "You may edit" list. If you need a change
+   elsewhere, do not make it; report it under follow-ups.
-## Output
+## Output
+- Exact list of files you touched (paths), so the overlord can stage them.
```

## 3. Performance evidence is part of "done" for data/UI work (implementer.md + brief template)
Problem: round-2 reviewers found an 18 MB table loaded per sheet, UI-thread scans per chip tap, which the implementer's measurements did not cover; the performance reviewer ran only after the fact.
implementer.md, after step 3:
```diff
+3b. For anything that loads a dataset, scans a list or runs on a tap/frame:
+   state in the report (a) the size of the data touched at its largest real
+   input, (b) which isolate/thread it runs on, (c) how often it runs (per tap,
+   per sheet open, per frame). Measure with the full dataset, not a sample;
+   anything > ~8 ms or > a few MB goes off the UI thread/cached once. Add a
+   test or a benchmark-style assertion (e.g. load-count/generation counter)
+   where feasible.
```
Also in reviewer-performance.md: "Ask for/derive the full-size data numbers; trace every user-gesture handler to the work it triggers."

## 4. Per-step output validation for generation pipelines (implementer.md + CONSTITUTION tooling section)
Problem: full-region render yielded tiles without vector layers (sample fine); empty Overpass answer was published; version not bumped on changed rows. These are "published artefact" invariants.
implementer.md:
```diff
+- Tools/pipelines that publish data: before publish, validate output
+  invariants (non-empty, not smaller than previous beyond a threshold, expected
+  layers/columns present, version monotonic and bumped iff content hash
+  changed). Write each as a test with a tiny fixture AND run it once against
+  the full-size real output; include a spot-check result (counts per layer) in
+  the report.
```
CONSTITUTION.md (tool/ section): add one line "Publishing tools must fail closed: refuse empty/shrunk/unvalidated output unless an explicit flag allows it."

## 5. Review round design: seed shared checklists, dedupe by cross-hits (overlord SKILL.md)
Problem: three reviewers independently found the antimeridian bug; round 2 repeated classes of issue round 1 fixed. Cross-hits are good signal but cost triple.
SKILL.md, Review phase:
```diff
+- Keep a living `.claude/plans/review-checklist.md` of bug classes found in
+  earlier rounds (antimeridian/lon wrap, resume/truncation, version bump on
+  change, UI-thread scans, night-mode colour leaks, resource leaks). Pass it
+  to implementers in the brief (so they self-check) and to reviewers (so they
+  verify rather than rediscover). Treat an issue found by >=2 reviewers as
+  confirmed; a single-reviewer finding needs a repro or a failing test before
+  being forwarded to an implementer. Require a regression test per real finding.
```
Expected effect: fewer round-2 findings, less duplicate reviewing, fixes that stay fixed.

## Ranking
1 (cheap, prevents repo pollution) > 3 (largest class of real round-2 bugs) > 2 > 4 > 5.
