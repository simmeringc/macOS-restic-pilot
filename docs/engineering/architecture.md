# Architecture

## System overview

Restic Pilot separates background backup execution from interactive monitoring and recovery:

1. **Scheduled backup layer (`backup/bin/restic-data*`, `backup/launchd/*.plist`, `backup/install.sh`):**
   - Installed into `~/.local/bin/` and `~/Library/LaunchAgents/` atomically without overwriting user settings.
   - `com.simmeringc.restic-data-backup` runs `restic-data-backup` on `StartInterval` (`BACKUP_INTERVAL_MINUTES`, default 60m) and at login (`RunAtLoad`).
   - `com.simmeringc.restic-data-watchdog` runs `restic-data-watchdog` hourly, independent of the backup job, alerting after `WATCHDOG_HOURS` without a clean backup.
   - `restic-data` wraps `restic` with Keychain credentials (or `RESTIC_PASSWORD_FILE`) and pins `BM_EXPECTED_SCOPE` so a mid-run settings edit can never redirect maintenance to another repository or host.
2. **Native macOS application (`Sources/BackupMonitor/`):**
   - Swift 6 (`SwiftUI` + `AppKit`), macOS 15+, menu bar status item (`MenuBarController` + `MenuPanel`) and full window (`MainWindow`).
   - Reads shared settings (`Config.swift`), scoped logs (`BackupModel.swift`, `RunRecord.swift`, `LiveProgress.swift`), and runs `--no-lock` read-only queries (`Restic.swift`) plus shared-lock restores (`Restore.swift`).
   - Coordinates configuration edits with running jobs via POSIX `flock` (`SettingsLock.swift` <-> `~/Library/Logs/restic-data/.settings-lock`).
   - Bundles `backup/` inside `Restic Pilot.app/Contents/Resources/backup/` so Setup and Schedule can install, update, and repair scripts.

## Frozen contracts and file locations

### Configuration (`~/.config/backup-monitor/`)

- `config` (mode `0600`): plain `KEY="value"` assignments read by both `backup/bin/restic-data-config` and `Config.swift`. Secrets never live here.
  - Core keys: `RESTIC_REPOSITORY`, `RESTIC_HOST`, `RESTIC_BIN`, `KEYCHAIN_REPO_PASSWORD`, `KEYCHAIN_B2_KEY_ID`, `KEYCHAIN_B2_KEY`, `RESTIC_PASSWORD_FILE`, `B2_KEY_NAME`, `PASSWORD_MANAGER`, `BACKUP_INTERVAL_MINUTES`, `KEEP_HOURLY`, `KEEP_DAILY`, `PRUNE_INTERVAL_DAYS` (default `7`, integer `1..90`; `1` = daily prune), `CHECK_SUBSET`, `RESTORE_TEST_DIR`, `RESTORE_TEST_FILES`, `WATCHDOG_HOURS`, `MIRROR_DIR`, `MIRROR_KEEP`, `BREWFILE`.
  - Provider detection (`BackupConfig.isBackblaze`): parse scheme and endpoint host strictly (`b2:` or `s3:` with host equal to `backblazeb2.com` or matching `*.backblazeb2.com`); never use an unanchored substring check across the full string.
- `backup-paths`: one relative folder per line (`.` = whole home folder).
- `excludes`: restic exclude patterns. Missing or unreadable `excludes` must fail closed (an intentionally empty 0-byte file is valid).
- `mirror-rules`: rsync include/exclude rules for optional config mirroring into `MIRROR_DIR`.
- `secondary-config` (optional, Seam M5): independent configuration for a secondary local encrypted archive destination, isolated from primary B2 scope and retention.

### Scoped logs and state (`~/Library/Logs/restic-data/<scope>/`)

`<scope>` is `SHA-256(RESTIC_REPOSITORY + "\0" + RESTIC_HOST)` (lowercase hex, computed identically in `restic-data-config` and `Config.swift`).

- `status.log`: append-only event stream (`YYYY-MM-DD HH:MM <OUTCOME> <detail>`), contract shared by scripts and `RunRecord.swift`.
  - Outcomes: `START`, `OK`, `WARN`, `FAIL`, `SKIP`, `ALERT`, `INFO` (added in M1 for informational recovery events such as stale-lock cleanup).
- `restic-YYYY-MM.log`: full command output, retained ~6 months.
- `current-run.jsonl` / `current-errors.jsonl`: live progress and error output for the active backup run.
- `current-phase` (added in M3): single-line JSON `{"phase":"<mirror|backup|forget|prune|stats|check|restore-test>","startedAt":<epoch>}` written at phase transitions and removed on script exit so the app shows the exact active phase instead of generic "Finishing backup…".
- `stats-cache.json` (added in M1): scoped JSON snapshot of daily repository raw-data statistics written by `restic-data-backup` and optionally refreshed on demand by the app:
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
- `last-forget` (added in M2): `YYYY-MM-DD` marker for daily retention (`restic forget`).
- `last-prune`: `YYYY-MM-DD` marker for physical compaction (`restic prune`), running when elapsed days since `last-prune` >= `PRUNE_INTERVAL_DAYS` (or when `last-prune` is absent).
- `last-cleanup-attempt` (added in M1): `YYYY-MM-DD` marker bounding failed cleanup alerts/retries to avoid hourly spam while allowing next-day retry (or immediate retry after manual fix).
- `last-check`, `check-attempt`, `last-restore-test`, `restore-test-attempt`: monthly check and restore-test markers.

### App Support state (`~/Library/Application Support/Backup Monitor/`)

- `install-manifest` & `replaced/`: installer manifest and backups of replaced files.
- `index/<scope>.sqlite` (added in M5): private, disposable incremental SQLite metadata index for instant file/version/deleted-file lookup; rebuildable from snapshots at any time and never authoritative over the repository.
- `restore-queue.json` (added in M5): durable checkpointed state for resumable large restores.
- `drills/<scope>.json` (added in M5): recorded disaster-recovery drill results.

### Mirror destination contract (`MIRROR_DIR`)

- Owned mirror marker file `.restic-pilot-mirror` inside `MIRROR_DIR` (created on first mirror into an empty or newly created directory; existing legacy mirrors containing only known `home/` + optional `Brewfile` can be explicitly adopted only after canonical-path validation; unrecognized non-empty directories are refused before any `rsync --delete`).
- Staging must never hard-link originals from `$HOME` (`--link-dest="$HOME"` is prohibited because link-count changes bump `ctime` on every mirrored dotfile and copy, causing restic to re-hash thousands of unchanged files every hour).

## Security and isolation invariants

- Secrets stay in macOS Login Keychain (or owner-readable `RESTIC_PASSWORD_FILE`). Credential updates during setup use destination-scoped Keychain service names and commit atomically so a partial failure never breaks an already working destination.
- Automated backups use plain `restic unlock` only (never `--remove-all`), clearing stale locks before exclusive maintenance and once on backup exit `11` when a stale lock was actually removed.
- Restores create owner-only, non-overwriting destination folders, check free disk space, validate restored output beyond exit status, and pin their origin `scope` + `status.log` path at start.

## Change control

Record durable architectural decisions below as seams land:

- **2026-12-15 · Baseline (`d03e0ce`):** Scoped log directories, `SettingsLock` flock coordination, atomic script/app replacement, and safe plain `restic unlock` stale-lock recovery with maintenance error surfacing.
- **2026-12-15 · Audit upgrades architecture (planned M1–M5):** Decouple `BackupModel` inventory refresh from `restic stats` via `stats-cache.json` (IDL); remove `rsync --link-dest` ctime churn and gate hourly Brewfile generation (TTF); decouple daily `forget` from configurable weekly `prune` via `PRUNE_INTERVAL_DAYS` (AMP); batch multi-snapshot `find` with cancellable `Shell.run` (RTR); add protected read-only replacement-Mac recovery onboarding, transactional destination-scoped Keychain updates, mirror identity marker, explicit running phase markers, verified Coverage/Security/Storage states, upload attribution, private SQLite metadata index + Finder Quick Action, resumable restore queue + DR drills, and optional secondary local encrypted archive.
