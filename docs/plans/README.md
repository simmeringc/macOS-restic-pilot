# Restic Pilot plans and progress

## Current work

**December 15, 2026 · Ready for Autopilot Hop 1 (`M1`).** Follow [the reliability, performance, and recovery goal](../goals/restic-pilot-reliability-and-recovery-goal.md) and execute [audit-upgrades-plan.md](audit-upgrades-plan.md) sequentially across seams `M1` → `M6` (`Gemini 4 Neon · xhigh` Master orchestrating `GPT-6.3 Astra · high` worktree executors and fresh `Gemini 4 Neon · high` reviewers).

[Reliability and recovery goal](../goals/restic-pilot-reliability-and-recovery-goal.md) · [All goals](../goals/README.md) · [Detailed upgrade plan](audit-upgrades-plan.md) · [Agent roles](agent-plan.md)

## Priorities and dependencies

| Milestone & status | Owner & dependency | Exit criteria |
| --- | --- | --- |
| **M1 · Pending (`1A`–`1C`)** | Master (Neon) + Worktree executors (Astra) · starts from baseline | `1A` (`IDL`): scoped daily `stats-cache.json` + decoupled inventory refresh + optional empty-repo `RepoStats` decode + on-demand Recalculate (0 idle stats launches). `1B` (`TTF` + `R5`): remove `rsync --link-dest` `ctime` churn, gate hourly `Brewfile`, add `.restic-pilot-mirror` identity guard + `backup/tests/mirror-test.sh`. `1C` (`R3`/`R4`/`R6`/`R7`/`R11`/`R12` + `d03e0ce` polish): strict `isBackblaze` host check, `restic-data` export check, `install.sh` `keep_copy`/mode checks, strict missing-`excludes`, hardened exit-3 classifier, first-attempt retry log preservation, `INFO` stale-lock recovery event, daily cleanup failure backoff. All pass `make test` + fresh review. |
| **M2 · Pending (`2A`–`2C`)** | Master (Neon) + Worktree executors (Astra) · depends on `M1` | `2A` (`AMP`): decouple daily `restic forget` (`last-forget`) from configurable weekly `restic prune` (`PRUNE_INTERVAL_DAYS=7` default, `1..90`). `2B` (`R1`/`R2` + Setup UX): protected read-only **Recover an existing Mac** onboarding, transactional destination-scoped Keychain updates, Create/Connect on step 1, pattern & subset validation, attempt-scoped setup rerun check. `2C` (`R9`/`R10`/`R13`/`R14`): config-independent watchdog fallback + future-clock grace window, notification delivery truth + incident click routing, origin-pinned `RestoreJob` logging + output validation + generalized exit-11 message. All pass `make test` + fresh review. |
| **M3 · Pending (`3A`–`3C`)** | Master (Neon) + Worktree executors (Astra) · depends on `M2` | `3A`: `current-phase` markers + Menu Bar/Overview real phase states, bounded error banner, distinct failing icon shape + tooltip, fixed `"Next backup"` unavailable wording, snapshot/refresh timestamps, cached `Restic.parseDate`, incremental `status.log` tailing, cached Schedule/Scripts comparisons, heartbeat `unresolved` wiring. `3B`: four-tier Security evidence (*Verified*/*Self-reported*/*Unverified*/*Needs attention*) + cache invalidation + warning-typed incomplete restore test; Storage actual `CHECK_SUBSET`/lifecycle days, repo-agnostic labels, overflow-safe caps, typical+outlier forecast, cached chart hover buckets. `3C`: Activity selected-day filter chip, incident-specific remediation, full-log jump + full unreadable list, redacted Copy details. All pass `make test` + fresh review. |
| **M4 · Pending (`4A`–`4C`)** | Master (Neon) + Worktree executors (Astra) · depends on `M3` | `4A` (`RTR` + Snapshots/Restore UX): Snapshot **Browse** / **Restore this version** / **Restore before deletion**, stale-refresh banner, persistent unavailable selection, `/` root fix, batched multi-snapshot `find` + cancellable `Shell.run`, path-grouped search with deleted priority, explicit expandable Find Versions, shared debounced folder sizing, Recent Restores, Deleted Items filter, path copy, keyboard back/forward. `4B`: 4-state verified Coverage, nested root matching, explicit unreadable folders, ancestor-preserving filters, match prev/next navigation, Important exclusions callout, on-demand timestamp-cached exclusion counting. `4C`: **"What drove storage growth?"** upload attribution separating logical vs. packed bytes and flagging outlier uploads. All pass `make test` + fresh review. |
| **M5 · Pending (`5A`–`5C`)** | Master (Neon) + Worktree executors (Astra) · depends on `M4` | `5A`: private disposable incremental SQLite metadata index (`index/<scope>.sqlite`) + Finder **"Show Backup History"** Quick Action / `backup-monitor://history?path=...` handler. `5B`: durable checkpointed resumable large restore queue (`restore-queue.json`) + repeatable **Disaster Recovery Drill** runner in Security. `5C`: optional independently managed secondary encrypted local archive destination (`secondary-config`, `restic-data-secondary`, `backup/tests/secondary-test.sh`). All pass `make test` + fresh review. |
| **M6 · Pending (`6A`)** | Master (Neon) · depends on `M5` (owner rollout authorized) | Final qualification (`make test`, `swift build -c release`, Markdown link/privacy/README audit), local install (`make install` + `scripts/build-app.sh`), live read-only backup health verification (`restic-data-status`, `install.sh status`, running `Restic Pilot.app`, zero stale locks), tracker archival/update, push to `origin/main`, and plain-English non-jargon summary for the owner. |

## Release decisions

| Decision | Active choice | Notes |
| --- | --- | --- |
| Scope | All audit recommendations (`M1`–`M5`) + local rollout & verification (`M6`) | Authorized by the owner on 2026-12-15. |
| Pruning cadence (`AMP`) | Daily `restic forget` + configurable weekly `restic prune` (`PRUNE_INTERVAL_DAYS=7`, range `1..90`) | Preserves 7d hourly / 90d daily retention while removing ~2h/wk of daily compaction churn; `1` restores daily pruning. |
| Scanner default (`CPU`) | Keep default `restic backup` scanner (do not add `--no-scan`) | DSC probe showed only ~2% elapsed gain while losing total file counts in live progress. |
| Live rollout gate | Single rollout at `M6` after all `M1`–`M5` slices pass tests and independent review | Avoids deploying half-finished seams; never run live `forget`/`prune`/`key`/`unlock --remove-all` or Keychain secret reads. |

## Evidence and risks

- **2026-12-15 · Baseline (`d03e0ce`):** Stale-lock auto-unlock (`restic unlock`, never `--remove-all`) and maintenance failure reason surfacing merged and deployed. Full test suite verified green (`171` Swift tests in `34` suites, `12` installer checks, `15` script checks). Live scheduled backup confirmed healthy.
- **2026-12-15 · Docs & plan bootstrap:** Added template-aligned `AGENTS.md`, `docs/product.md`, `docs/engineering/architecture.md`, `docs/design/interface.md`, `docs/goals/`, and `docs/plans/` (`README.md`, `agent-plan.md`, `audit-upgrades-plan.md`, `archive/README.md`). Ready for Autopilot Hop 1 (`M1`).
- **Known risks to guard during execution:**
  - Never mutate live B2 repositories, live `~/.config/backup-monitor/`, or Login Keychain items during tests.
  - Keep `backup/bin/` scripts POSIX/zsh 5.9 clean on macOS BSD tools (`stat -f`, `date -j -r`, `/usr/bin/jq`, `/usr/bin/rsync`).
  - Keep every `SwiftUI`/`AppKit` view compiling under Swift 6 strict concurrency (`Sendable`, `@MainActor`) with zero warnings where practical.

## Completed work

- **2026-12-15 · Baseline (`d03e0ce`):** Stale-lock recovery and clearer maintenance errors in `backup/bin/restic-data-backup`.

## Plan lifecycle

1. Register multi-step work here at proposal. Link the active goal and detailed plan bidirectionally.
2. Update `Current work`, milestone status, and `Evidence and risks` atomically after each merged slice (Master-only edits during autopilot).
3. Record commit SHAs, verified checks, review verdicts, retired risks, and any explicitly deferred checks. Never drop or weaken acceptance criteria.
4. At close, update owning guides (`README.md`, `architecture.md`, `interface.md`), archive completed one-time plans into `archive/` with a completion date and successor link, and verify all links.
