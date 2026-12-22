# Coordinating development

> **Finished work, kept as history.** Commands, permissions and results here may be out of date. The current state is in the [plan index](../README.md).

Use **Gemini 4 Neon** (`xhigh`) as Master orchestrator, architect, integrator, and coordinator. Delegate bounded vertical implementation slices to **GPT-6.3 Astra** (`codex`, `high`, isolated worktrees) and run fresh-context independent reviews with **Gemini 4 Neon** (`antigravity`, `high`) on every slice before merging. These are development workflow conventions — Restic Pilot itself uses no AI service.

## Assignments

| Role | Owner | Scope & handoff |
| --- | --- | --- |
| **Master / Lead** | Gemini 4 Neon (`xhigh`) | Gate 0 alignment, seam sizing, frozen contracts, [plan index](../README.md) (Master-only), worktree dispatch, review triage, localized fixes, serial merges, verification, Git publishing, and automatic baton relays. |
| **Implementation slices** | GPT-6.3 Astra (`high`, isolated worktree) | Strictly disjoint vertical slices per the active plan in [README.md](../README.md) (e.g., `1A`–`5C` in archived [2026-12-16-audit-upgrades-plan.md](2026-12-16-audit-upgrades-plan.md)), verified with isolated `make test` / targeted tests and zero live B2 or Keychain touches. |
| **Fresh-context reviewer** | Gemini 4 Neon (`high`, fresh `delegate_task`) | Independent read-only review of `<base-sha>..<slice-head-sha>` checking correctness, safety boundaries, contracts, claimed test verification, and secrets/privacy scan across every commit in range. |

## Execution loop

1. **Gate 0 & seam claim:** Master verifies clean `main`, matching `HEAD`, `0` stray worktrees, and claims one seam (`M1`..`M6`) from [README.md](../README.md#now).
2. **Disjoint worktrees:** Run up to 3 parallel executors **only** when their owned files are strictly disjoint; serialize any slice sharing a chokepoint file (`Makefile`, `backup/tests/script-test.sh`, `BackupModel.swift`).
3. **Fresh review & serial merge:** Run a brand-new Reviewer on each completed slice, resolve any `Blocker`/`Major` findings with mandatory fresh re-review, sync and merge one slice at a time into `main`, and re-run `make test` on combined `main`.
4. **Tracker, push & cleanup:** Update [README.md](../README.md) atomically, scan outgoing diffs for secrets/private paths/personal names, push fast-forward to `origin/main`, safely remove merged worktrees and branches (`git worktree remove`, `git branch -d`), and auto-relay to the next Master hop until `M6` reaches the finish line.
