# Restic Pilot plans and progress

## Current work

**December 15, 2026 · Autopilot Hop 2 (`M2`) in progress.** Seam `M1` (`1A`, `1B`, `1C`) is complete (`62857e3`), and Slice `2A` (`AMP` decoupled daily `forget` + configurable weekly `prune`) is merged to `main` (`9c84594`) and verified (`254` automated checks passing). Slices `2B` and `2C` are completing `M2` next. Follow [the reliability, performance, and recovery goal](../goals/restic-pilot-reliability-and-recovery-goal.md) and continue [audit-upgrades-plan.md](audit-upgrades-plan.md) sequentially across seams `M2` → `M6` (`Gemini 4 Neon · xhigh` Master orchestrating `GPT-6.3 Astra · high` worktree executors and fresh `Gemini 4 Neon · high` reviewers).

[Reliability and recovery goal](../goals/restic-pilot-reliability-and-recovery-goal.md) · [All goals](../goals/README.md) · [Detailed upgrade plan](audit-upgrades-plan.md) · [Agent roles](agent-plan.md)

## Priorities and dependencies

| Milestone & status | Owner & dependency | Exit criteria |
| --- | --- | --- |
| **M1 · Done (`1A`–`1C`)** | Master (Neon) + Worktree executors (Astra) · merged `62857e3` | `1A` (`IDL`, `a479e30`): scoped daily `stats-cache.json` + decoupled inventory refresh + optional empty-repo `RepoStats` decode + on-demand Recalculate (0 idle stats launches). `1B` (`TTF` + `R5`, `08b8e76` + `492a86a`): removed `rsync --link-dest` + openrsync unchanged-file `ctime` churn, gated hourly `Brewfile`, added `.restic-pilot-mirror` identity guard + `backup/tests/mirror-test.sh`. `1C` (`R3`/`R4`/`R6`/`R7`/`R11`/`R12` + `d03e0ce` polish, `c1159fb` + `bb2b5e4`): strict `isBackblaze` host check, `restic-data` export check, `install.sh` `keep_copy`/mode/config-safety checks, strict missing-`excludes`, hardened exit-3 classifier, attempt-1 retry log preservation, `INFO` stale-lock recovery event, daily cleanup failure backoff. All passed `make test` + fresh reviews. |
| **M2 · In progress (`2A` done; `2B`–`2C` active)** | Master (Neon) + Worktree executors (Astra) · unblocked (`M1` complete) | `2A` (`AMP`, merged `9c84594`, review PASS): decoupled daily `restic forget` (`last-forget`) from configurable weekly `restic prune` (`PRUNE_INTERVAL_DAYS=7` default, `1..90`), tightened `CHECK_SUBSET` bounds & unreadable-settings guards in `SettingsEditor`/`install.sh`, parsed `forget`/`prune`/`forget+prune` in `RunRecord.swift`, and validated `stats-cache.json` + leading-dot B2 hosts. `2B` (`R1`/`R2` + Setup UX): protected read-only **Recover an existing Mac** onboarding, transactional destination-scoped Keychain updates, Create/Connect on step 1, pattern & subset validation, attempt-scoped setup rerun check. `2C` (`R9`/`R10`/`R13`/`R14`): config-independent watchdog fallback + future-clock grace window, notification delivery truth + incident click routing, origin-pinned `RestoreJob` logging + output validation + generalized exit-11 message. All pass `make test` + fresh review. |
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
- **2026-12-15 · Docs & plan bootstrap (`6b95235`):** Added template-aligned `AGENTS.md`, `docs/product.md`, `docs/engineering/architecture.md`, `docs/design/interface.md`, `docs/goals/`, and `docs/plans/` (`README.md`, `agent-plan.md`, `audit-upgrades-plan.md`, `archive/README.md`).
- **2026-12-15 · Seam `M1` integrated (`62857e3`):** Merged `1A` (`a479e30`, review PASS), `1B` (`08b8e76` + `492a86a`, fresh re-review PASS after fixing Intel symlinked Homebrew prefix & non-executable `BREW_BIN` fallback), and `1C` (`c1159fb` + `bb2b5e4`, review PASS). Combined `make test` green on `main`: `185` Swift tests in `35` suites, `16` installer checks, `23` script checks, `14` mirror checks (`238` total); `zsh -n` clean across all modified scripts; `0` secrets/privacy findings.
- **2026-12-15 · Slice `2A` integrated (`9c84594`):** Decoupled daily `restic forget` (`last-forget`) from configurable weekly `restic prune` (`PRUNE_INTERVAL_DAYS=7` default, `1..90`), tightened `CHECK_SUBSET` bounds in `install.sh`/`Config.swift`/`SettingsEditor.swift`, added unreadable-settings refusal in `SettingsEditor.swift`, validated `stats-cache.json` before logging `OK repository size`, rejected leading-dot `s3:.backblazeb2.com`, and added `forget`/`prune` parsing in `RunRecord.swift`. Fresh review PASS (`0` Blocker, `0` Major, `0` Minor); combined `make test` green on `main`: `189` Swift tests in `35` suites, `18` installer checks, `33` script checks, `14` mirror checks (`254` total); `zsh -n` clean; `0` secrets/privacy findings.
- **Deferred minor cross-slice follow-ups logged for later seams:**
  - `3B` (`StorageHistory.swift:90`): plot `model.stats?.totalSize` using `model.statsMeasuredAt` (when `model.statsSource != .statusLog`) rather than `model.repositoryLoadedAt`.
  - Optional minor polish (non-blocking): clear stale `statsError` when a strictly newer scheduled `stats-cache.json` loads and truncate in-memory manual `statsMeasuredAt` to whole seconds (`1A` review minors).
- **Known risks to guard during execution:**
  - Never mutate live B2 repositories, live `~/.config/backup-monitor/`, or Login Keychain items during tests.
  - Keep `backup/bin/` scripts POSIX/zsh 5.9 clean on macOS BSD tools (`stat -f`, `date -j -r`, `/usr/bin/jq`, `/usr/bin/rsync`).
  - Keep every `SwiftUI`/`AppKit` view compiling under Swift 6 strict concurrency (`Sendable`, `@MainActor`) with zero warnings where practical.

## Completed work

- **2026-12-15 · Seam `M1` (`62857e3`):** Performance core & shell safety — decoupled daily `stats-cache.json` & on-demand recalculation (`1A`), zero-churn config mirror with openrsync metadata preservation, gated `Brewfile`, and `.restic-pilot-mirror` destination guard (`1B`), and shell/config/installer/exit-3/stale-lock safety hardening (`1C`).
- **2026-12-15 · Baseline (`d03e0ce`):** Stale-lock recovery and clearer maintenance errors in `backup/bin/restic-data-backup`.

## Plan lifecycle

1. Register multi-step work here at proposal. Link the active goal and detailed plan bidirectionally.
2. Update `Current work`, milestone status, and `Evidence and risks` atomically after each merged slice (Master-only edits during autopilot).
3. Record commit SHAs, verified checks, review verdicts, retired risks, and any explicitly deferred checks. Never drop or weaken acceptance criteria.
4. At close, update owning guides (`README.md`, `architecture.md`, `interface.md`), archive completed one-time plans into `archive/` with a completion date and successor link, and verify all links.
