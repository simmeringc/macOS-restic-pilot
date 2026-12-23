# Architecture

## System overview

macOS Restic Pilot separates background backup execution from interactive monitoring and recovery:

1. **Scheduled backup & local archive layer (`backup/bin/restic-data*`, `backup/launchd/*.plist`, `backup/install.sh`):**
   - Installed into `~/.local/bin/` and `~/Library/LaunchAgents/` atomically without overwriting user settings. `backup/install.sh status` verifies file hashes, executable modes (`700`/`644`), `config` safety (owner-owned, no group/other write; written `0600`), restic binary presence, and loaded LaunchAgents.
   - `com.simmeringc.restic-data-backup` runs `restic-data-backup` on `StartInterval` (`BACKUP_INTERVAL_MINUTES`, default 60m) and at login (`RunAtLoad`).
   - `com.simmeringc.restic-data-watchdog` runs `restic-data-watchdog` hourly, independent of the backup job, alerting after `WATCHDOG_HOURS` without a clean backup, falling back to `~/Library/Logs/restic-data/status.log` if `config` cannot be loaded, and handling future-clock anomalies with a bounded grace window.
   - `restic-data` wraps `restic` with Keychain credentials (or `RESTIC_PASSWORD_FILE`), checks Keychain command exit status before exporting, and enforces caller-pinned `BM_EXPECTED_SCOPE` via `restic-data-config` so a mid-run settings edit can never redirect maintenance to another repository or host.
   - `restic-data-secondary` provides an independent, on-demand encrypted local archive runner (`backup [--dry-run] | status | init | snapshots`) with assignment-only config parsing, `/Volumes/*` mount verification, its own `secondary-<scope>` log folder and `.running-secondary` lock, and zero scheduled jobs or primary retention mutations.
2. **Native macOS application (`Sources/BackupMonitor/`):**
   - Swift 6 (`SwiftUI` + `AppKit`), macOS 15+, menu bar status item (`MenuBarController` + `MenuPanel`) and full window (`MainWindow`). Zero external SwiftPM dependencies (uses system `SQLite3` C library for the optional local metadata index).
   - Reads shared settings (`Config.swift`), scoped logs (`BackupModel.swift`, `RunRecord.swift`, `LiveProgress.swift`), and runs cancellable `--no-lock` read-only queries (`Shell.swift`, `Restic.swift`, `UploadAttribution.swift`) plus shared-lock restores (`Restore.swift`, `RestoreQueue.swift`, `RecoveryDrill.swift`).
   - Idle repository refreshes (`BackupModel.loadRepository()`) fetch snapshots only and read cached daily raw-data stats from `stats-cache.json` (falling back to the latest `status.log` `repository size` line), eliminating idle background `restic stats` loops; full stats recalculation and upload attribution run strictly on demand.
   - Coordinates configuration edits with running jobs via POSIX `flock` (`SettingsLock.swift` <-> `~/Library/Logs/restic-data/.settings-lock`).
   - Registers macOS Services (`NSServices`: **Show Backup History in macOS Restic Pilot**) and the `backup-monitor://` URL scheme (`notify`, `history`) via `Resources/Info.plist`, `FinderService.swift`, and `Notifier.swift`.
   - Bundles `backup/` (excluding `backup/tests/`) inside `macOS Restic Pilot.app/Contents/Resources/backup/` so Setup and Schedule can install, update, and repair scripts.

## Frozen contracts and file locations

### Configuration (`~/.config/backup-monitor/`)

- `config` (mode `0600`): plain `KEY="value"` assignments read by both `backup/bin/restic-data-config` and `Config.swift`. Secrets never live here.
  - Core keys: `RESTIC_REPOSITORY`, `RESTIC_HOST`, `RESTIC_BIN`, `KEYCHAIN_REPO_PASSWORD`, `KEYCHAIN_B2_KEY_ID`, `KEYCHAIN_B2_KEY`, `RESTIC_PASSWORD_FILE`, `B2_KEY_NAME`, `PASSWORD_MANAGER`, `BACKUP_INTERVAL_MINUTES`, `KEEP_HOURLY`, `KEEP_DAILY`, `PRUNE_INTERVAL_DAYS` (default `7`, integer `1..90`; `1` = daily prune), `CHECK_SUBSET`, `RESTORE_TEST_DIR`, `RESTORE_TEST_FILES`, `WATCHDOG_HOURS`, `MIRROR_DIR`, `MIRROR_KEEP`, `BREWFILE`, `DATABASE_DIR` (empty = off), `POSTGRES_BIN` (default `/opt/homebrew/bin`).
  - Provider detection (`BackupConfig.isBackblaze`): parse scheme and endpoint host strictly (`b2:` or `s3:` with host equal to `backblazeb2.com` or matching `*.backblazeb2.com`); never use an unanchored substring check across the full string.
- `backup-paths`: one relative folder per line (`.` = whole home folder).
- `excludes`: restic exclude patterns. Missing or unreadable `excludes` must fail closed (an intentionally empty 0-byte file is valid).
- `mirror-rules`: rsync include/exclude rules for optional config mirroring into `MIRROR_DIR`.
- `secondary-config` (optional, mode `0600`): independent assignment-only configuration for a secondary local encrypted archive destination (`SECONDARY_ENABLED`, `SECONDARY_REPOSITORY`, `SECONDARY_MOUNT_PATH`, `SECONDARY_HOST`, `SECONDARY_RESTIC_BIN`, `SECONDARY_PASSWORD_FILE`, `SECONDARY_KEYCHAIN_REPO_PASSWORD`, `SECONDARY_PATHS_FILE`, `SECONDARY_EXCLUDES`), strictly isolated from primary `config`, primary Keychain items, and primary retention.

### Scoped logs and state (`~/Library/Logs/restic-data/<scope>/`)

`<scope>` is `SHA-256(RESTIC_REPOSITORY + "\0" + RESTIC_HOST)` (lowercase hex, computed identically in `restic-data-config` and `Config.swift`). Unscoped fallback markers (`.settings-lock`, `.running`, `.running-secondary`, `watchdog-config-broken-alert`, and fallback `status.log` when `config` fails to load) live directly in `~/Library/Logs/restic-data/`; secondary archive logs live under `~/Library/Logs/restic-data/secondary-<scope>/`.

- `status.log`: append-only event stream (`YYYY-MM-DD HH:MM <OUTCOME> <detail>`), contract shared by scripts and `RunRecord.swift` (incrementally append-parsed by `BackupModel` when bytes grow, full re-parse on rotation/truncation).
  - Outcomes: `START`, `OK`, `WARN`, `FAIL`, `SKIP`, `ALERT`, `INFO` (informational recovery events such as stale-lock cleanup).
- `restic-YYYY-MM.log`: full command output, retained ~6 months (including attempt-1 diagnostics before exit-11 stale-lock retries and full unreadable-file lists inspected by Activity's **Open in log**).
- `current-run.jsonl` / `current-errors.jsonl`: live progress and error output for the active backup run.
- `current-phase`: single-line JSON `{"phase":"<mirror|databases|backup|forget|prune|stats|check|restore-test>","startedAt":<epoch>}` written atomically at phase transitions and cleared in the `EXIT` trap so the app shows the exact active phase instead of generic "Finishing backup…".
- `stats-cache.json`: scoped JSON snapshot of daily repository raw-data statistics written atomically by `restic-data-backup` and optionally refreshed on demand by `BackupModel.refreshStats()`:
  ```json
  {
    "measuredAt": "2026-12-15T01:50:00Z",
    "source": "scheduled",
    "totalSize": 2002183905514,
    "totalUncompressedSize": 2450000000000,
    "compressionSpaceSaving": 18.28,
    "totalBlobCount": 1234567,
    "snapshotsCount": 183
  }
  ```
  All numeric fields decode with safe `0` defaults so empty repositories (`restic stats` omitting zero fields) never fail decoding.
- `last-start`, `last-finish`, `last-success`: Unix epoch markers.
- `watchdog-first-seen`, `watchdog-clock-anomaly`: watchdog grace markers for fresh installs and future `last-success` clock anomalies.
- `last-forget`: `YYYY-MM-DD` marker for daily retention (`restic forget`).
- `last-prune`: `YYYY-MM-DD` marker for physical compaction (`restic prune`), running when elapsed UTC calendar days since `last-prune` >= `PRUNE_INTERVAL_DAYS` (or when `last-prune` is absent).
- `last-cleanup-attempt`: `YYYY-MM-DD` marker bounding failed cleanup alerts/retries to once per day while clearing on success.
- `last-database-export`: `YYYY-MM-DD` of the last complete database export. `database-export-alert`: the last day a failure was reported; failures retry every run but alert once a day. `.database-lock` keeps a manual and a scheduled export apart.
- `last-check`, `check-attempt`, `last-restore-test`, `restore-test-attempt`: monthly check and restore-test markers.

### App Support state (`~/Library/Application Support/Backup Monitor/`)

- `install-manifest` & `replaced/`: installer manifest and backups of replaced files/app bundles.
- `index/<scope>.sqlite` (plus `CACHEDIR.TAG`, mode `0700`/`0600`, `flock`-coordinated): private, disposable incremental SQLite metadata index (`MetadataIndex.swift`) for instant local file/version/deleted-file lookup and Finder **Show Backup History in macOS Restic Pilot**; rebuildable or purgeable at any time and never authoritative over the repository.
- `restore-queue.json` (mode `0600`, atomic staged write): durable checkpointed state for resumable large/multi-item restores (`RestoreQueue.swift`), tracking reserved destination inodes so pause, restart recovery, and partial cleanup on cancel stay safe.
- `drills/<scope>.json` (mode `0600`, atomic staged write, up to 50 records per scope): dated SHA-256 disaster-recovery drill results (`RecoveryDrill.swift`).

### Mirror destination contract (`MIRROR_DIR`)

- Owned mirror marker file `.restic-pilot-mirror` inside `MIRROR_DIR` (created on first mirror into an empty or newly created directory; existing legacy mirrors containing only known `home/` + optional `Brewfile`/`.DS_Store` are adopted only after canonical-path validation; unrecognized non-empty directories are refused before any `rsync --delete`).
- Staging must never hard-link originals from `$HOME` (`--link-dest="$HOME"` is prohibited because link-count changes bump `ctime` on every mirrored dotfile and copy, causing restic to re-hash thousands of unchanged files every hour), and copy-into-place avoids macOS `openrsync` metadata churn on unchanged files.
- `Brewfile` export runs with `HOMEBREW_NO_AUTO_UPDATE=1 HOMEBREW_NO_ENV_HINTS=1` only when missing, >= 24h old, or Homebrew Cellar/Caskroom mtime changed, replacing `$DEST/Brewfile` only when content differs (`cmp -s`).

### Database export contract (`DATABASE_DIR`)

- `restic-data-databases` owns `DATABASE_DIR/postgresql/` and replaces the whole folder, so it refuses one that holds anything but `*.dump`, `roles.sql` and `.DS_Store`, and any `DATABASE_DIR` outside the home folder or `backup-paths`.
- Exports, never the server's own files: a copy of a running server's files may not open, and Homebrew keeps them outside the home folder. Moving the data folder into the backup would not fix the first problem.
- A new set is built beside the old one, every dump is read back in full, and only then are they swapped; an interrupted swap is finished by the next run. A database that fails keeps its previous dump.
- Dumps are uncompressed so restic, which compresses, can reuse unchanged parts. This costs local disk space equal to the data.
- Once a day, so up to a day of database changes can be lost with the Mac. Software that cannot accept that needs its own protection.

## Security and isolation invariants

- Secrets stay in macOS Login Keychain (or owner-readable `RESTIC_PASSWORD_FILE`). Credential updates during setup use destination-scoped Keychain service names and commit transactionally with rollback so a partial failure never breaks an already working destination. Setup's **Recover an existing Mac (read-only)** mode stages tools without loading LaunchAgents or running retention.
- Automated backups use plain `restic unlock` only (never `--remove-all`), clearing stale locks before exclusive maintenance and once on backup exit `11` when at least one stale lock was actually removed (`INFO unlock removed <n> stale lock(s)`). Because restic considers a lock stale only when its locking process on the same host has exited or its refresh window (~30 minutes) has elapsed, active restores and other Macs' runs remain protected while interrupted locks clear automatically once stale.
- Restores create owner-only, non-overwriting destination folders, check free disk space, validate restored output beyond exit status, and pin their origin `scope` + `status.log` path at start. Subprocesses invoked via `Shell.run` and `Shell.stream` terminate cleanly on Swift task cancellation.

## Change control

Record durable architectural decisions below as seams land:

- **2026-12-15 · Baseline (`d03e0ce`):** Scoped log directories, `SettingsLock` flock coordination, atomic script/app replacement, and safe plain `restic unlock` stale-lock recovery with maintenance error surfacing.
- **2026-12-15 · Seam `M1` (`62857e3`):** Eliminated idle `restic stats` polling via daily `stats-cache.json` + on-demand `refreshStats()` (`IDL`); removed config-mirror hard-link/`openrsync` `ctime` churn, gated `Brewfile` dumps, and added `.restic-pilot-mirror` destination guard (`TTF`, `R5`); hardened `isBackblaze` host parsing, Keychain export & `keep_copy`/`chmod`/`config` safety, strict missing-`excludes` fail-closed, exit-3 vanished classifier, attempt-1 retry log preservation, `INFO unlock` records, and daily cleanup failure backoff.
- **2026-12-15 · Seam `M2` (`b397c94`):** Decoupled daily `restic forget` (`last-forget`) from configurable weekly `restic prune` (`PRUNE_INTERVAL_DAYS=7`, range `1..90`) (`AMP`); added step-1 read-only replacement-Mac recovery onboarding, transactional destination-scoped Keychain updates with rollback, and setup validation hardening (`R1`, `R2`); added config-independent watchdog fallback, future-clock grace window, notification delivery truth/section click routing, and origin-pinned validated restores (`R9`, `R10`, `R13`, `R14`).
- **2026-12-15 · Seam `M3` (`932310d`):** Added atomic scoped `current-phase` markers across all 7 backup/maintenance phases, distinct menu bar shapes (failing red cross, unknown hollow ring) + tooltips + bounded error panels, cached `Restic.parseDate` & incremental `status.log` parsing, four-tier Security evidence with live FileVault checks, honest Storage `CHECK_SUBSET`/lifecycle/outlier forecasts, and Activity incident remediation + async log jumps + redacted details.
- **2026-12-15 · Seam `M4` (`cc1b8bf`):** Added cancellable `Shell.run`, batched multi-snapshot `restic find` with path grouping & deleted-file priority (`RTR`), direct Snapshot-to-Restore actions (**Browse**, **Restore this version**, **Restore before deletion**), `/` root listing fix, four-state verified Coverage with nested roots, explicit unreadable directories & on-demand cached exclusion counting, and on-demand **"What drove storage growth?"** upload attribution.
- **2026-12-15 · Seam `M5` (`7e1cec1`):** Added private disposable SQLite metadata index (`index/<scope>.sqlite`, system `SQLite3`) + Finder **Show Backup History in Restic Pilot** (`NSServices`, `backup-monitor://history?path=...`), durable checkpointed `RestoreQueue` (`restore-queue.json`) + repeatable SHA-256 **Disaster Recovery Drills** (`drills/<scope>.json`), and optional independently managed secondary encrypted local archive (`secondary-config`, `backup/bin/restic-data-secondary`, `ScheduleView`).
- **2026-12-22 · Database export:** Added `restic-data-databases`, a daily PostgreSQL export ahead of the first backup of the day, with its own phase, Activity records and Schedule section ([contract](#database-export-contract-database_dir)).
- **2026-12-23 · Menus and version 1.0:** Added full menus, a Dock menu and regular-app behavior while the main window is open (`AppMenus.swift`, [contract](../design/interface.md#menu-bar-and-overview)), following [BAMA](https://github.com/daveebbelaar/bama)'s rules for menu bar apps. Kept Settings inside the main window with Save and Revert, where BAMA prefers a separate window that applies changes at once, because these settings change what gets backed up and deleted.
- **2026-12-23 · Renamed to macOS Restic Pilot, version 1.1:** The app file, menus, notifications and Finder service use the full name, so the app can sit beside the separate Restic Pilot for Mac and Windows. `scripts/build-app.sh` moves an earlier copy to the new name and leaves an app with another bundle ID alone. The bundle ID, `backup-monitor://` links, settings folder, logs, Keychain items and jobs did not change.
