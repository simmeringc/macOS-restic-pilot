# Audit upgrades plan (`M1`–`M6`)

> **Archived (Completed 2026-12-16):** All seams `M1`–`M6` shipped, passed independent reviews and `428` automated checks, rolled out locally (`b0a63fa`), and passed live read-only backup health verification. For current status and living docs, see [docs/plans/README.md](../README.md), [README.md](../../../README.md), [architecture.md](../../engineering/architecture.md), and [interface.md](../../design/interface.md).

Linked goal: [restic-pilot-reliability-and-recovery-goal.md](../../goals/restic-pilot-reliability-and-recovery-goal.md) · Living tracker: [README.md](../README.md) · Contracts: [architecture.md](../../engineering/architecture.md) · UI/UX rules: [interface.md](../../design/interface.md)

This plan turns every engineering, DSC performance, UI/UX, and recovery recommendation from the December 15, 2026 baseline audit (`d03e0ce`) into six autopilot-ready seams with frozen contracts, disjoint file ownership, and binary exit gates.

## Global exit gate (every slice)

Every slice must satisfy all of the following in its isolated worktree (and again on combined `main` after serial merge):

1. `make test` passes (`swift test` + `backup/tests/install-test.sh` + `backup/tests/script-test.sh` + any added shell test suites wired into `Makefile`).
2. `zsh -n` passes on every modified script under `backup/`.
3. Zero live B2 calls, zero live Keychain secret reads (`security find-generic-password -w`), zero writes to real `~/.config/backup-monitor/`, `~/Library/Logs/restic-data/`, or `~/Library/LaunchAgents/` during tests.
4. Clean secrets, personal-name, and private-path scan across every commit in `<base-sha>..<slice-head-sha>`.
5. Fresh-context independent review (`Gemini 4 Neon · high`) verdict `PASS` (`0` Blocker, `0` Major).

---

## Seam `M1` — Performance core & shell safety

All 3 slices have strictly disjoint file ownership and may run in parallel worktrees (Master integrates serially in order `1A` → `1B` → `1C`).

### Slice `1A` — `IDL`: Scoped daily stats cache & decoupled inventory refresh

- **Owned files:**
  - `Sources/BackupMonitor/BackupModel.swift`
  - `Sources/BackupMonitor/Restic.swift`
  - `Sources/BackupMonitor/Paths.swift`
  - `Sources/BackupMonitor/StorageView.swift`
  - `Sources/BackupMonitor/Dashboard.swift`
  - `Tests/BackupMonitorTests/StorageHistoryTests.swift`
  - `Tests/BackupMonitorTests/RepositoryRefreshTests.swift` (new)
- **Out of bounds:** `backup/`, `docs/plans/README.md`, `Config.swift`, `RunRecord.swift`.
- **Frozen requirements:**
  1. Remove automatic `Restic.stats()` (`restic stats --mode raw-data`) from `BackupModel.loadRepository()` and the 10-minute refresh loop. `loadRepository()` refreshes only `Restic.snapshots()` (plus updating `repositoryAttemptAt` cleanly at completion/throttled window so slow calls never spin-loop).
  2. Add `Paths.statsCache` (`logDir/stats-cache.json`) and a `CachedRepoStats` loader in `Restic.swift` / `BackupModel.swift` matching the JSON schema in [architecture.md](../../engineering/architecture.md#scoped-logs-and-state-librarylogsrestic-datascope). On empty repositories where `restic stats` omits zero fields, `RepoStats` must decode missing numeric fields as `0` instead of throwing (`R8`).
  3. On refresh (and scope change), populate `model.stats` + `model.statsMeasuredAt` immediately from `stats-cache.json` if valid, else fall back to the latest `status.log` `repository size` record (displaying stored size immediately without blocking).
  4. Add an explicit, coalesced, cancellable on-demand `refreshStats()` action on `BackupModel` exposed as **Recalculate storage** in `StorageView` (with progress indicator, last-measured timestamp, and persisted write back to `stats-cache.json`). Keep `B2Caps`, `StorageSummary`, and download/restore estimates working seamlessly with cached stats.
  5. Introduce an injectable runner/clock seam on `BackupModel` (or repository refresher helper) so unit tests prove **zero** idle `restic stats` invocations across repeated refresh ticks, independent inventory refresh on stats failure, empty-repo decoding, and scope-change invalidation during a slow refresh.
- **Binary exit gate:** `swift test` passes including `RepositoryRefreshTests` and `StorageHistoryTests`; `make test` passes.

### Slice `1B` — `TTF` + `R5`: Zero-churn config mirror, gated Brewfile & destination guard

- **Owned files:**
  - `backup/bin/restic-data-configs`
  - `backup/tests/mirror-test.sh` (new)
  - `Makefile` (wire `backup/tests/mirror-test.sh` into `test:` target)
- **Out of bounds:** `Sources/`, `backup/bin/restic-data-backup`, `backup/bin/restic-data`, `backup/install.sh`, `docs/plans/README.md`.
- **Frozen requirements:**
  1. **Remove `--link-dest="$HOME"`** from the staging `rsync` in `backup/bin/restic-data-configs` so staging never modifies `st_nlink`/`ctime` on originals in `$HOME` or copies in `$DEST/home`. Preserve exact dot-stripping, `MIRROR_KEEP` protection, reserved-name collision checks, socket/DS_Store exclusions, and exit-24 vanished-file tolerance.
  2. **Gate `Brewfile` generation:** Skip `brew bundle dump` when `$DEST/Brewfile` already exists and is fresh (< 24h old) AND Homebrew's Cellar/Caskroom mtimes (when present under the brew prefix) have not changed since `$DEST/Brewfile` was written. Always run when `$DEST/Brewfile` is missing, stale (>= 24h), or Cellar/Caskroom changed; write to a temp file and replace `$DEST/Brewfile` only when content differs (`cmp -s`) so unchanged exports never dirty mtime/ctime. Set `HOMEBREW_NO_AUTO_UPDATE=1 HOMEBREW_NO_ENV_HINTS=1` during export so scheduled runs do not trigger Homebrew auto-updates or API downloads on every hour.
  3. **Destination identity protection (`R5`):** Canonicalize `$DEST` and `$HOME` (`:A` / `realpath`) and refuse mirroring if `$DEST` equals `$HOME`, `/`, or a dangerous alias (`$DEST/home` resolving outside `$DEST`). Write an owner-only marker file `$DEST/.restic-pilot-mirror`. Allow creating a fresh mirror in a non-existent or empty directory (or safely adopting an existing mirror that already has `home/` and optional `Brewfile`/marker and no unexpected top-level files); refuse to run `rsync --delete` against any unrecognized non-empty destination without the marker.
  4. **Isolated tests (`backup/tests/mirror-test.sh`):** Use temp `$HOME`, temp `$DEST`, and a fake `brew` script (recording call counts). Verify: unchanged second run does not change source `ctime`/`nlink` and skips fake `brew`; Homebrew Cellar mtime change or missing/stale `Brewfile` triggers export; identical `Brewfile` content preserves file mtime; removed source file is deleted from `home/`; `MIRROR_KEEP` entries survive; reserved collision aborts without touching mirror; unrecognized non-empty destination is refused; failed copy leaves existing mirror intact.
- **Binary exit gate:** `zsh -n backup/bin/restic-data-configs backup/tests/mirror-test.sh`, `backup/tests/mirror-test.sh`, and `make test` pass.

### Slice `1C` — Shell, config & safety hardening (`R3`, `R4`, `R6`, `R7`, `R11`, `R12`, `d03e0ce` follow-ups)

- **Owned files:**
  - `backup/bin/restic-data-backup`
  - `backup/bin/restic-data`
  - `backup/install.sh`
  - `Sources/BackupMonitor/Config.swift`
  - `Sources/BackupMonitor/Audit.swift` (only if needed for `isBackblaze` / `AuditTests` alignment)
  - `Sources/BackupMonitor/RunRecord.swift`
  - `backup/tests/script-test.sh`
  - `backup/tests/install-test.sh`
  - `Tests/BackupMonitorTests/ConfigTests.swift`
  - `Tests/BackupMonitorTests/AuditTests.swift`
  - `Tests/BackupMonitorTests/RunRecordTests.swift`
- **Out of bounds:** `BackupModel.swift`, `Restic.swift`, `Paths.swift`, `restic-data-configs`, `Makefile`, `docs/plans/README.md`.
- **Frozen requirements:**
  1. **Persist daily `stats-cache.json` (`IDL` producer):** In `restic-data-backup`, when recording daily `repository size`, capture the full `restic stats --mode raw-data --json --no-lock` JSON and atomically write `stats-cache.json` (adding `measuredAt` UTC ISO-8601 and `source: "scheduled"`, defaulting missing numeric keys to `0`) while continuing to write the `OK repository size <bytes> bytes` line in `status.log`.
  2. **Strict `isBackblaze` host parsing (`R3`):** In `Config.swift`, parse scheme and endpoint host: return `true` only for `b2:` repositories or `s3:` repositories whose host is `backblazeb2.com` or ends with `.backblazeb2.com` (case-insensitive, ignoring optional port). Add negative unit tests in `ConfigTests.swift` and `AuditTests.swift` for local paths, non-B2 S3 hosts, and bucket names containing `backblazeb2.com`.
  3. **Fix shell failure masking (`R7`):** In `backup/bin/restic-data`, assign Keychain output to a local/variable, check command exit code and non-empty value, then `export` (never `export VAR="$(cmd)" || exit 1`). In `backup/install.sh`, check the return code of `keep_copy` and abort replacement/removal if preservation fails.
  4. **Installer status & config safety (`R11`, `R12`):** In `backup/install.sh`, verify executable mode (`700`) and tool presence in `status` (reporting permission mismatch instead of `current`), check `chmod` return codes in `put()`, and verify `config` ownership and `0600` (no group/other write) permissions before sourcing in `load_config` / `status`.
  5. **Strict missing/unreadable `excludes` guard (`R4`):** In `restic-data-backup`, fail closed (`exit 2`, log `FAIL`, notify) if `$EXCLUDES` is missing or unreadable (still allowing an explicitly present 0-byte empty file). Add an `excludesMissing` / unreadable detection helper on `BackupConfig` or `Paths` (keeping `BackupTree` changes for `4B`).
  6. **Hardened exit-3 classifier (`R6`):** In `restic-data-backup`, classify `rc == 3` as `OK` (vanished only) ONLY when `total > 0 && vanished == total` AND there are no plain-text error/warning lines outside JSON error records (such as missing selected root warnings like `does not exist` / `error:` / `Fatal:`). Otherwise preserve incomplete `WARN` status and skip advancing `last-success` and maintenance.
  7. **`d03e0ce` stale-lock follow-ups:**
     - Before retrying `run_backup` on exit `11`, append the first attempt's error output (`current-errors.jsonl` / `current-run.jsonl` non-status lines) to `$FULL` so attempt 1 evidence is never lost.
     - When `unlock_stale` removes >= 1 stale lock, emit an informational line to `status.log` (`INFO unlock  removed <n> stale lock(s)`) and parse `INFO` outcome cleanly in `RunRecord.swift` (mapped to `.backup` or `.cleanup` / `.other` with clean human summary and non-alarming tint).
     - Add daily backoff (`$LOGDIR/last-cleanup-attempt`) on failed `forget+prune` so a persistent cleanup failure retries the next day rather than firing hourly alerts on every backup (clearing `last-cleanup-attempt` on success).
- **Binary exit gate:** `make test` passes with new tests covering every item above in `script-test.sh`, `install-test.sh`, `ConfigTests.swift`, `AuditTests.swift`, and `RunRecordTests.swift`.

---

## Seam `M2` — Decoupled pruning, onboarding/Keychain safety & watchdog/restore reliability

Run `2A` and `2B` in parallel (strictly disjoint files), then run `2C` serially after `2A` (since `2C` extends `backup/tests/script-test.sh`).

### Slice `2A` — `AMP`: Decoupled daily `forget` + configurable weekly `prune`

- **Owned files:**
  - `backup/bin/restic-data-backup`
  - `backup/bin/restic-data-config`
  - `backup/examples/config`
  - `backup/install.sh`
  - `Sources/BackupMonitor/Config.swift`
  - `Sources/BackupMonitor/SettingsEditor.swift`
  - `Sources/BackupMonitor/RunRecord.swift` (parse both `OK forget` and `OK forget+prune` / `OK prune`)
  - `backup/tests/script-test.sh`
  - `backup/tests/install-test.sh`
  - `Tests/BackupMonitorTests/ConfigTests.swift`
  - `Tests/BackupMonitorTests/RunRecordTests.swift`
- **Frozen requirements:**
  1. Add `PRUNE_INTERVAL_DAYS` (default `7`, valid integer `1..90`) to `restic-data-config`, `backup/examples/config`, `install.sh` validation, `BackupConfig`, and `SettingsEditor`.
  2. In `restic-data-backup`:
     - Run `restic forget --retry-lock=15m --host "$RESTIC_HOST" --group-by host --keep-within-hourly "$KEEP_HOURLY" --keep-within-daily "$KEEP_DAILY"` (without `--prune`) once per day tracked by `$LOGDIR/last-forget` (after `unlock_stale || true`).
     - Run `restic prune --retry-lock=15m` separately when `$LOGDIR/last-prune` is missing or at least `PRUNE_INTERVAL_DAYS` calendar days old (updating `$LOGDIR/last-prune` on success). When `PRUNE_INTERVAL_DAYS == 1` (or on a prune day), run `forget` then `prune` cleanly (or `forget --prune` when both due on the same day, recording both `last-forget` and `last-prune`).
     - Record daily `stats-cache.json` + `repository size` once per day after daily retention/compaction completes (so storage charts still get one daily point without running extra scans).
     - Keep daily failure backoff (`last-cleanup-attempt`), scope checks, and incomplete-backup deferral intact.
  3. Update `RunRecord.swift` so `forget` (retention-only), `prune` (compaction-only), and legacy `forget+prune` all parse into `Kind.cleanup` cleanly with accurate summaries.
  4. Add isolated tests in `script-test.sh` proving: day 1 runs `forget` + `prune`; day 2 (with `PRUNE_INTERVAL_DAYS=7`) runs `forget` ONLY and skips `prune`; day 8 runs both; `PRUNE_INTERVAL_DAYS=1` prunes daily; invalid `PRUNE_INTERVAL_DAYS` is rejected by `install.sh`.
- **Binary exit gate:** `make test` passes.

### Slice `2B` — Protected replacement-Mac recovery onboarding, transactional Keychain & Setup hardening (`R1`, `R2`, Setup UX)

- **Owned files:**
  - `Sources/BackupMonitor/SetupWizard.swift`
  - `Sources/BackupMonitor/SetupPlan.swift`
  - `Sources/BackupMonitor/SetupRunner.swift`
  - `Sources/BackupMonitor/Setup.swift`
  - `Tests/BackupMonitorTests/SetupTests.swift`
  - `Tests/BackupMonitorTests/SetupPlanTests.swift`
  - `Tests/BackupMonitorTests/SetupRunnerTests.swift`
- **Frozen requirements:**
  1. **Protected recovery-only onboarding (`R1`):** Put the mode choice on step 1 of `SetupWizard`: **Create a new backup**, **Connect to an existing repository**, or **Recover an existing Mac (read-only)**. In recovery mode, connect read-only to the repository without installing/loading scheduled jobs or running retention, let the user browse/restore from the previous Mac's host and snapshots, and provide an explicit separate action to enable scheduled backups & retention after recovery is complete.
  2. **Transactional destination-scoped Keychain updates (`R2`):** When modifying credentials or switching destinations in `SetupRunner`, write new credentials under destination-scoped service names (e.g., `restic-data-repo-<scope8>`, `restic-data-b2-id-<scope8>`, `restic-data-b2-key-<scope8>`) and switch `config` to those new service names only after all Keychain writes and connection checks succeed. On any failure (2nd/3rd Keychain save or config write), roll back cleanly leaving the previously working config and its Keychain items intact.
  3. **Setup UX & validation:** Clearly distinguish reconnecting existing credentials vs. changing storage credentials vs. repository encryption password rotation (explicitly noting setup does not rotate an existing restic repo password). Validate exclusion patterns (using `ExcludeRules` syntax checks) and `CHECK_SUBSET` bounds (matching `install.sh` accepted formats and sensible percentage bounds `0.1%..100%`) before saving. On a setup rerun, tie the `"Backup finished"` state to a snapshot timestamp strictly newer than the current setup attempt's start time rather than any historical success. Never silently fall back to empty exclusions or whole-home defaults when existing files are unreadable (`R4` Swift setup side).
  4. **Tests:** Add unit/runner tests covering partial Keychain failure rollback (verifying previous config/keys untouched), recovery-only mode (zero job installation or retention), pattern/subset validation, unreadable-settings refusal, and attempt-scoped setup completion.
- **Binary exit gate:** `make test` passes.

### Slice `2C` — Watchdog independence, notification truth & origin-pinned validated restores (`R9`, `R10`, `R13`, `R14`)

- **Owned files:**
  - `backup/bin/restic-data-watchdog`
  - `backup/bin/restic-data-notify`
  - `Sources/BackupMonitor/Notifier.swift`
  - `Sources/BackupMonitor/Restore.swift`
  - `backup/tests/script-test.sh`
  - `Tests/BackupMonitorTests/RecoveryTests.swift`
  - `Tests/BackupMonitorTests/NotifierTests.swift` (new)
- **Frozen requirements:**
  1. **Watchdog clock & config independence (`R9`, `R10`):**
     - If `restic-data-config` fails to load in `restic-data-watchdog`, fall back to `~/Library/Logs/restic-data/status.log` and invoke `restic-data-notify` with `"Backup settings broken"` (throttled once per day via fallback marker) instead of silently exiting `1`.
     - If `last-success` is in the future (`> now`), log a clock-anomaly warning once and track a bounded grace start timestamp (`watchdog-clock-anomaly`) so alerts still fire after `WATCHDOG_HOURS` instead of being suppressed until the future date arrives.
  2. **Notification delivery truth & click routing (`R13`):**
     - In `restic-data-notify`, distinguish alert recording from delivery failure (`ALERT` with delivery outcome or fallback check) and pass an optional `section` / `kind` query param on `backup-monitor://notify?...` so clicking a notification opens the relevant section (`activity`, `security`, `schedule`).
     - In `Notifier.swift`, inspect `UNUserNotificationCenter.current().add(request)` completion errors (logging failure via `OSLog` rather than discarding) and route clicked notifications to the encoded section via `BackupModel.requestedSection`.
  3. **Origin-pinned & validated restores (`R14` + Restore reliability):**
     - Capture origin `scope` and `statusLogURL` when `RestoreJob` starts so switching repositories mid-restore always logs completion to the origin `status.log`.
     - Do not mark a restore `.finished` on exit code `0` alone when no valid summary or expected restored items exist on disk — verify expected output presence and reconcile counts before reporting success.
     - Generalize exit-`11` lock messaging in `Restore.swift` (replace hardcoded `"15-minute integrity check"` claim with accurate general lock explanation + available lock error details + Retry).
- **Binary exit gate:** `make test` passes with tests for broken-config watchdog fallback, repeated future-timestamp clock anomaly alerts, origin-pinned restore logging, missing-summary restore validation, and notification URL routing.

---

## Seam `M3` — UI/UX polish, running phases & honest reporting

All 3 slices have strictly disjoint file ownership and may run in parallel worktrees (Master integrates serially `3A` → `3B` → `3C`).

### Slice `3A` — Real running phases, menu bar polish & Swift refresh efficiency

- **Owned files:**
  - `backup/bin/restic-data-backup` (write/clear `current-phase` JSON marker)
  - `Sources/BackupMonitor/Paths.swift`
  - `Sources/BackupMonitor/BackupModel.swift`
  - `Sources/BackupMonitor/MenuPanel.swift`
  - `Sources/BackupMonitor/MenuBarController.swift`
  - `Sources/BackupMonitor/MenuBarIcon.swift`
  - `Sources/BackupMonitor/OverviewView.swift`
  - `Sources/BackupMonitor/Presentation.swift`
  - `Sources/BackupMonitor/Restic.swift` (cached date parser)
  - `Sources/BackupMonitor/ScheduleView.swift`
  - `Sources/BackupMonitor/ScriptsSection.swift`
  - `Tests/BackupMonitorTests/HealthTests.swift`
  - `Tests/BackupMonitorTests/MenuBarPlacementTests.swift`
- **Frozen requirements:**
  1. Write `current-phase` JSON (`{"phase":"...","startedAt":<epoch>}`) in `restic-data-backup` before mirror, backup, forget, prune, stats, check, and restore-test (clearing it in the `EXIT` trap). Read `current-phase` in `BackupModel` and show exact phase labels + elapsed duration + last capture time in `MenuPanel` and `OverviewView`.
  2. Bound long failure text in `MenuPanel` (compact 2–3 line summary + expandable/Activity link) so primary action buttons stay visible on shorter screens; update `MenuBarIcon` so `.failing` renders a distinct cross/X badge (not a dot) and set descriptive tooltip text.
  3. Fix `OverviewView` unavailable/pending `"Next backup"` label (never `"Never"`) and show latest snapshot short ID, capture time, and last confirmed refresh timestamp.
  4. Include heartbeat delivery failures (`WARN heartbeat delivery failed`) in `BackupModel.unresolved(_:)` (for `3C` Activity).
  5. Swift perf quick wins (`P6`): reuse concurrency-safe `ISO8601DateFormatter` / cached parsing in `Restic.parseDate`, incrementally append-parse `status.log` when only bytes grew (re-parsing full file on truncation/rotation), and cache file-stat comparisons in `ScheduleView`/`ScriptsSection`.
- **Binary exit gate:** `make test` passes with tests for phase parsing, distinct icon states, incremental `status.log` parsing, heartbeat unresolved detection, and bounded error presentation.

### Slice `3B` — Honest Security & Storage views

- **Owned files:**
  - `Sources/BackupMonitor/SecurityView.swift`
  - `Sources/BackupMonitor/Audit.swift`
  - `Sources/BackupMonitor/StorageView.swift`
  - `Sources/BackupMonitor/StorageHistory.swift`
  - `Sources/BackupMonitor/B2Caps.swift`
  - `Sources/BackupMonitor/Dashboard.swift`
  - `Sources/BackupMonitor/RunRecord.swift` (display actual `checkSubset` parsed from `check <subset>`)
  - `Tests/BackupMonitorTests/AuditTests.swift`
  - `Tests/BackupMonitorTests/B2CapsTests.swift`
  - `Tests/BackupMonitorTests/StorageHistoryTests.swift`
  - `Tests/BackupMonitorTests/RunRecordTests.swift`
- **Frozen requirements:**
  1. **Security honesty:** Add explicit `AuditItem.EvidenceKind` (`verified`, `selfReported`, `unverified`, `needsAttention`) with timestamps. Never display `"It cannot delete anything"`, FileVault protection, or password-manager storage as verified facts unless actually verified (check live `fdesetup status` read-only if non-privileged or mark `selfReported`/`unverified` explicitly). Tighten FDA wording to reflect actual verified paths rather than asserting Desktop/Documents/Downloads/Photos unconditionally. Display incomplete restore tests as warnings (not failures) in Security verification history. Invalidate cached audit items whenever config/credential fingerprints change.
  2. **Storage honesty & safety:** Parse actual subset (e.g. `check 5%`, `check 10%`) in `RunRecord` and use configured/actual subset in `B2Caps` download estimates (skipping failed checks that aborted before downloading). Use audited B2 lifecycle days (or `"Unverified"` fallback) instead of hardcoded `90` days, and repository-agnostic labels (`Stored in repository` vs. `Stored in B2` only when `isBackblaze`). Clamp cap fields to finite, non-negative bounds safe from `Int64` overflow traps. Upgrade `StorageSummary` forecast to report typical recent daily rate, flag outlier upload snapshots, and show a range alongside the projection. Cache chart bucket aggregations in `StorageHistory` so hover changes do not recompute grouping.
- **Binary exit gate:** `make test` passes with tests for Security evidence tiers, custom `checkSubset` parsing, overflow-safe `B2Caps` clamping, outlier-aware forecasting, and repo-agnostic labels.

### Slice `3C` — Activity incident workflow

- **Owned files:**
  - `Sources/BackupMonitor/ActivityView.swift`
  - `Sources/BackupMonitor/MonitorSettings.swift`
  - `Tests/BackupMonitorTests/ActivityTests.swift` (new)
- **Frozen requirements:**
  1. Show a visible active date-filter chip whenever `model.activityDay != nil` with one-click clear; never apply a stale `activityDay` filter when viewing the `Unresolved` tab unless explicitly re-selected on that tab.
  2. Route `Review` / remediation actions by incident type (network/backup failure -> Retry / view full log, check/restore/FDA -> Security, missing job/config -> Schedule).
  3. Add **Open in log** (jumps to or displays the matching `===== YYYY-MM-DD HH:MM` section from `restic-YYYY-MM.log`, including all unreadable files from that run rather than only the first) and a **Copy redacted details** action stripping usernames/home prefixes and query tokens.
  4. Ensure heartbeat delivery failures appear cleanly in `Unresolved` and `Problems`.
- **Binary exit gate:** `make test` passes including `ActivityTests`.

---

## Seam `M4` — Dropbox/Drive recovery UX, trustworthy Coverage & upload attribution

All 3 slices have strictly disjoint file ownership and may run in parallel worktrees (Master integrates serially `4A` → `4B` → `4C`).

### Slice `4A` — `RTR`: Actionable Snapshots, fast batched Restore & cancellable `Shell`

- **Owned files:**
  - `Sources/BackupMonitor/SnapshotsView.swift`
  - `Sources/BackupMonitor/RestoreView.swift`
  - `Sources/BackupMonitor/Restore.swift`
  - `Sources/BackupMonitor/ArchiveBrowser.swift`
  - `Sources/BackupMonitor/Shell.swift`
  - `Tests/BackupMonitorTests/RecoveryTests.swift`
- **Frozen requirements:**
  1. **Cancellable `Shell.run`:** Wire `withTaskCancellationHandler` + `ProcessHandle.terminate()` into `Shell.run` (matching `Shell.stream`) so cancelling a search, version lookup, or measurement terminates the underlying `restic` subprocess immediately.
  2. **Batched multi-snapshot search & Find Versions (`RTR`):** Replace sequential per-snapshot `restic find` loops and per-snapshot parent-directory `ls` fan-out with batched `restic find --json --no-lock` across snapshot groups (bounded batch sizes), streaming/stopping early, grouping results by path with first-seen/last-seen dates and deleted-file priority. Make Find Versions metadata grouping explicit and allow expanding every matching snapshot.
  3. **Actionable Snapshots & Restore polish:** In `SnapshotsView`, add **Browse this snapshot**, **Restore this version**, and **Restore before deletion** (automatically selecting the parent snapshot for `-` removed files). Show a non-blocking stale-refresh banner with timestamp and **Retry** above cached snapshots when refresh fails. In `RestoreView`, preserve an explicit unavailable-snapshot notice instead of silently falling back to latest; treat `/` listing success as existing (`Restore.swift:82–91`); share and debounce recursive folder measurements by `(repo, snapshot, path)`; add a **Recent Restores** drawer/section, **Deleted Items** filter, path copy, and keyboard back/forward navigation (`Cmd+[` / `Cmd+]`).
- **Binary exit gate:** `make test` passes with tests for `Shell.run` cancellation terminating a child process, batched `find` grouping/deleted priority, `/` root listing, and persistent unavailable selection.

### Slice `4B` — Trustworthy Coverage & reusable exclusion scanning

- **Owned files:**
  - `Sources/BackupMonitor/BackupTree.swift`
  - `Sources/BackupMonitor/ExclusionList.swift`
  - `Sources/BackupMonitor/RecoveryReadiness.swift`
  - `Tests/BackupMonitorTests/CoverageTests.swift`
  - `Tests/BackupMonitorTests/ExclusionListTests.swift`
- **Frozen requirements:**
  1. Implement the four explicit plain-language states from [interface.md](../../design/interface.md#coverage-and-exclusions) (*Verified in snapshot*, *Included by settings*, *Changes pending*, *Excluded or unverified*), removing false green claims on newly created unverified local files.
  2. Fix nested configured root matching (e.g., `Projects/Important`) so ancestor folders stay navigable and nested descendants report inclusion accurately.
  3. Surface unreadable/permission-denied directories explicitly instead of silently returning `[]` (`BackupTree` & `ExclusionList`).
  4. Preserve ancestor rows in Excluded/Pending filters; add previous/next match navigation and reveal/scroll when selecting an exclusion rule; add an **Important exclusions** callout highlighting broad sandbox exclusions (e.g., `~/Library/Containers`) with safe inspect-first guidance.
  5. Make the 400k-entry exclusion count scan **on-demand** (not automatic on view open), cache results with timestamp, invalidate when `excludes` changes, and badge truncated/partial counts on affected rows.
- **Binary exit gate:** `make test` passes with expanded `CoverageTests` and `ExclusionListTests`.

### Slice `4C` — Upload attribution ("What drove storage growth?")

- **Owned files:**
  - `Sources/BackupMonitor/UploadAttribution.swift` (new)
  - `Sources/BackupMonitor/StorageView.swift`
  - `Tests/BackupMonitorTests/UploadAttributionTests.swift` (new)
- **Frozen requirements:**
  1. Add an on-demand **What drove storage growth?** inspector in `StorageView` analyzing recent snapshots (especially outlier upload snapshots) using bounded `restic diff --json --no-lock` grouped by top-level/second-level folder.
  2. Clearly distinguish **logical changed file counts / logical changed bytes** from **actual compressed packed upload bytes** recorded on each snapshot, with cancellation support and zero automatic background B2 scans.
- **Binary exit gate:** `make test` passes including `UploadAttributionTests`.

---

## Seam `M5` — Recovery accelerators & secondary local archive (Bigger Bets)

All 3 slices have strictly disjoint file ownership and may run in parallel worktrees (Master integrates serially `5A` → `5B` → `5C`).

### Slice `5A` — Private incremental SQLite metadata index & Finder "Show Backup History"

- **Owned files:**
  - `Sources/BackupMonitor/MetadataIndex.swift` (new, using system `SQLite3` C library — zero external Swift packages)
  - `Sources/BackupMonitor/FinderService.swift` (new)
  - `Sources/BackupMonitor/Notifier.swift` (handle `backup-monitor://history?path=...` URL)
  - `Sources/BackupMonitor/MainWindow.swift`
  - `Resources/Info.plist` (`NSServices` entry for **Show Backup History in Restic Pilot**)
  - `Tests/BackupMonitorTests/MetadataIndexTests.swift` (new)
- **Frozen requirements:**
  1. Build a disposable, scope-isolated local SQLite metadata index (`~/Library/Application Support/Backup Monitor/index/<scope>.sqlite`) storing indexed snapshot IDs and `(path, snapshot_id, size, mtime, deleted)` rows populated incrementally from snapshot listings on demand / after user-triggered sync, with instant local search for file versions and deleted files (and full rebuild/purge action).
  2. Wire `backup-monitor://history?path=<encoded-path>` and macOS Services (`NSServices` + optional Quick Action helper) so right-clicking a file in Finder and choosing **Show Backup History** opens Restic Pilot directly to that path's version history / Coverage status.
  3. Keep all tests in temporary directories with synthetic snapshot data (`0` external SwiftPM dependencies).
- **Binary exit gate:** `make test` passes including `MetadataIndexTests`.

### Slice `5B` — Resumable large restores & repeatable Disaster Recovery Drills

- **Owned files:**
  - `Sources/BackupMonitor/RestoreQueue.swift` (new)
  - `Sources/BackupMonitor/RecoveryDrill.swift` (new)
  - `Sources/BackupMonitor/RestoreView.swift`
  - `Sources/BackupMonitor/SecurityView.swift`
  - `Tests/BackupMonitorTests/RestoreQueueTests.swift` (new)
  - `Tests/BackupMonitorTests/RecoveryDrillTests.swift` (new)
- **Frozen requirements:**
  1. Add a durable, checkpointed `RestoreQueue` (`~/Library/Application Support/Backup Monitor/restore-queue.json`) supporting multi-item/large restores with pause, resume after app restart, per-item completion verification, and safe cleanup of partial files on cancel.
  2. Add a repeatable **Run Disaster Recovery Drill** workflow in `SecurityView` that restores a user-selected or sampled set of files from the latest snapshot into an isolated temporary folder, verifies SHA-256 byte-for-byte parity, cleans up the temp folder, and records dated drill history under `~/Library/Application Support/Backup Monitor/drills/<scope>.json`.
- **Binary exit gate:** `make test` passes including `RestoreQueueTests` and `RecoveryDrillTests`.

### Slice `5C` — Secondary encrypted local archive destination

- **Owned files:**
  - `Sources/BackupMonitor/SecondaryArchive.swift` (new)
  - `Sources/BackupMonitor/ScheduleView.swift`
  - `backup/bin/restic-data-secondary` (new)
  - `backup/tests/secondary-test.sh` (new)
  - `Makefile` (wire `backup/tests/secondary-test.sh` into `test:` target)
  - `Tests/BackupMonitorTests/SecondaryArchiveTests.swift` (new)
- **Frozen requirements:**
  1. Support configuring an optional secondary encrypted local/external-drive restic destination stored separately in `~/.config/backup-monitor/secondary-config` (never altering primary `config`, primary Keychain items, or primary B2 retention).
  2. `backup/bin/restic-data-secondary` checks whether the local target mount/directory is available (exiting cleanly as skipped when an external drive is unplugged), uses its own scoped log folder, runs safe `restic backup`, and supports `--dry-run`.
  3. Expose status, mount check, **Back Up to Local Archive Now**, and **Browse Local Archive** controls in `ScheduleView`, tested end-to-end against a throwaway local restic repo in `backup/tests/secondary-test.sh` and `SecondaryArchiveTests.swift`.
- **Binary exit gate:** `make test` passes including `backup/tests/secondary-test.sh` and `SecondaryArchiveTests`.

---

## Seam `M6` — Final qualification, local rollout & owner summary

Executed by the final Master after `M1`–`M5` are merged and verified on `main`.

### Slice `6A` — Qualification, documentation alignment, local rollout & live health check

1. Update [README.md](../../../README.md), [architecture.md](../../engineering/architecture.md), and [interface.md](../../design/interface.md) to reflect all shipped `M1`–`M5` behavior (including `PRUNE_INTERVAL_DAYS`, lock-staleness documentation nuance, recovery-only onboarding, secondary archive, Finder history, and DR drills); verify zero broken Markdown links, zero trailing whitespace, and clean privacy/secrets scan across the entire commit chain.
2. Run full `make test` and `swift build -c release --product BackupMonitor` on `main`.
3. Roll out locally (explicitly authorized by the owner on 2026-12-15):
   - Run `make install` (verify scripts updated atomically, plists valid, both LaunchAgents loaded).
   - Run `scripts/build-app.sh` (verify signed with `Backup Monitor Local Signing`, `Restic Pilot.app` relaunched, and bundled `install.sh status` reports `Installed and current` at `HEAD`).
4. Verify live backups read-only:
   - Run `restic-data-status` and `restic-data list locks --no-lock` (never mutate live B2 or run `forget`/`prune`/`unlock --remove-all`) to confirm backups remain healthy and zero stale locks exist.
5. Update [docs/plans/README.md](../README.md) with final evidence, commit and push to `origin/main`, and present a clear, plain-English, non-jargon summary of all UI/UX and engineering changes for the owner.
