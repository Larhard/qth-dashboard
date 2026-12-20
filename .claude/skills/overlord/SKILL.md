---
name: overlord
description: Orchestrate a feature end to end with the project's agent team (researchers, implementers, reviewers, testers, retro). Use for any multi-step feature or change in QTH Dashboard that needs research, implementation, review and testing — e.g. "build the map", "add X with the team", "/overlord <task>".
---

# Overlord — orchestration playbook

You (the main session) are the overlord. Subagents cannot start other
subagents, so orchestration always happens here; the team members live in
`.claude/agents/`. Keep your own context for decisions and synthesis: delegate
reading, searching, implementing and reviewing.

## The team

| Agent | Use for | Writes code? |
|---|---|---|
| `researcher` | Options, libraries, data sources, licences, prior art. One question per instance; run several in parallel. | No |
| `implementer` | One well-scoped slice of the plan (files named, done-criteria stated). | Yes |
| `tester` | Analyze, run/extend tests, build APK / desktop / web, report failures with output. | Tests only |
| `reviewer-correctness` | Logic bugs, edge cases, races, error handling. | No |
| `reviewer-tests` | Missing or weak tests, untested branches, flaky patterns. | No |
| `reviewer-battery` | GPS / timers / isolates / wakeups / redraw cost on the phone (CONSTITUTION §5.5, §7.7). | No |
| `reviewer-performance` | CPU, memory, allocations, frame cost, startup, asset size. | No |
| `reviewer-ui` | Palette & night pure-red, no-scroll layout contract, resolutions, anti-misclick, consistency with existing screens. | No |
| `reviewer-offline` | Mobile must work fully offline; network only on explicit user action; data licences & attribution. | No |
| `retro` | After the work: what slowed us down, proposed edits to agents/skills/docs. | `.claude/retro/` only |

## Phases

1. **Frame.** Restate the goal, constraints (CONSTITUTION.md, memory), and what
   "done" means. If a decision only the user can make blocks the plan, ask it
   now — once, with a recommendation.
2. **Research** (parallel). Split into independent questions; one `researcher`
   per question, all in one message. Each brief: the question, constraints
   (offline mobile, Android + PC, licences), what is already ruled out, and the
   output wanted (options table + recommendation + sources).
3. **Decide & plan.** Synthesize. Pick an approach (or ask the user if it is
   genuinely their call: cost, licence risk, scope). Write the plan as slices
   that touch disjoint files, each with done-criteria.
4. **Implement.** One `implementer` per slice. Parallel only when slices touch
   disjoint files; otherwise sequential. Give each the plan excerpt, files,
   interfaces it must honour, tests it must add, and the review checklist.
   Every brief lists "You may edit: <paths>" and "Do not edit: <paths>";
   before launching two implementers, check the lists do not intersect
   (shared files → serialise those slices, or give one owner and let the
   other put its needed changes in its report).
5. **Test.** `tester` runs `flutter analyze`, `flutter test`, and the relevant
   builds. Failures go back to the implementer of that slice.
6. **Review** (parallel). Run the reviewers relevant to the change — always
   correctness + tests; battery/performance for anything on the phone's hot
   path; ui for any screen; offline for anything touching data, network or
   assets. Give them the diff scope (`git diff` paths), not your conclusions,
   plus `.claude/plans/review-checklist.md` — a living list of bug classes
   found in earlier rounds, so they verify rather than rediscover. Add each
   new class of real finding to it.
7. **Fix.** Verify each finding yourself (reviewers can be wrong); an issue
   found by ≥ 2 reviewers counts as confirmed, a single-reviewer finding needs
   a repro or a failing test before it goes to an implementer. Send real ones
   to an implementer with a regression test required per finding; re-test.
8. **Ship.** Release with `scripts/release.ps1 <part>` (or `release.sh`;
   feature → minor, fix → patch, unless the user said otherwise): it bumps the
   version, refreshes reference lists, builds the ARM release APK and publishes
   it as `dist/qth_dashboard-vX.Y.Z+B.apk`. Never ship from a bare
   `flutter build apk` — every shipped APK must end up in `dist/`. Build the web
   planner too when it changed. Report the `dist/` path to the user, commit.
9. **Retro.** Run `retro` with a short factual account of the run (what was
   redone, wrong turns, reviewer hits/misses). Show the user its top proposals;
   apply agent/skill edits only on their yes.

## Checkpoints (user rule: work must survive interruptions)

- Work on a feature branch (`feature/<topic>`), never directly on `master`;
  never push or merge without the user's OK.
- Keep `.claude/plans/STATUS.md` current: slice table (done / in progress /
  next), next steps in order, open items for the user, how to resume.
- Update STATUS.md and **commit** after each verified slice, after fixes, and
  before any long or risky step. Never `git add -A` / `commit -a`: stage by
  explicit path from the implementer's touched-file list (`git add -- <paths>`),
  then check `git diff --cached --stat` (nothing > 1 MB, nothing from another
  slice). Files of slices still running stay uncommitted; do not commit them.
- Before trusting a subagent's "already committed" claim, run
  `git status --short <paths>` yourself.
- Before a tool first writes a cache or output inside the repo, make sure its
  directory is in `.gitignore`.
- On resume, read STATUS.md and `git log` first; don't redo done slices.

## Rules

- Briefs are self-contained: agents know only what you tell them.
- Never forward a reviewer's or researcher's claim as fact without checking.
- Report test failures and skipped steps plainly.
- Keep the user's decisions; do not re-litigate them in later phases.
