# Agent-team retro log

Appended by the `retro` agent after each overlord run. Each entry: date, task,
went well, didn't, proposals (status: proposed → applied / rejected).


## 2026-12-20 — observations for the map run retro (overlord notes)
- Checkpoint commits with `git add -A` while parallel slices run sweep other slices' WIP into commits with misleading
  messages (55b7858) and once committed a 48 MB tool cache (9fa14fa). Idea: commit only the finished slice's files
  by path; ask implementers to list touched files; add tool caches to .gitignore before tools run.
- Two usage-limit interruptions: resuming agents via SendMessage worked; checkpoint commits + STATUS.md made it cheap.
- Reviewers found real bugs that slice tests missed (download resume truncation, TileProvider leak, night-mode leaks,
  offstage HomeScreen redraws); two reviewers independently hit the same bug → good signal.
- Full region render produced tiles without vector layers while the 10 km sample was fine → pipelines need
  per-step output validation (layer counts) and a cheap visual spot-check before declaring done.
