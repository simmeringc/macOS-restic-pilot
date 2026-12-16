<p align="center">
  <a href="docs/images/restic-pilot-wordmark-light.svg">
    <picture>
      <source media="(prefers-color-scheme: dark)" srcset="docs/images/restic-pilot-wordmark-dark.svg">
      <img src="docs/images/restic-pilot-wordmark-light.svg" alt="Restic Pilot" height="120">
    </picture>
  </a>
</p>

<h1 align="center">macOS Backup &amp; Recovery with restic and Backblaze&nbsp;B2</h1>

<p align="center">
  Private, encrypted, hourly Mac backups with native status monitoring, coverage verification, and non-destructive recovery—without a cloud sync subscription.
</p>

<p align="center">
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-MIT-blue.svg" alt="License: MIT"></a>
  <a href="Package.swift"><img src="https://img.shields.io/badge/Swift-6-F05138.svg" alt="Swift 6"></a>
  <a href="Package.swift"><img src="https://img.shields.io/badge/macOS-15%2B-000000.svg" alt="macOS 15+"></a>
  <a href="https://restic.net/"><img src="https://img.shields.io/badge/restic-0.19%2B-2F6EB5.svg" alt="restic 0.19+"></a>
</p>

Restic Pilot pairs a native SwiftUI menu-bar app with independent `launchd` jobs built on [restic](https://restic.net/). Back up selected folders or your entire home folder to [Backblaze B2](https://www.backblaze.com/cloud-storage), a local drive, SFTP, or a restic server—and recover any deleted file or earlier version into a fresh folder without overwriting current work.

<a href="docs/images/overview-light.png">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/images/overview-dark.png">
    <img src="docs/images/overview-light.png" alt="Restic Pilot Overview showing 30-day backup health calendar, recovery readiness, and storage summary">
  </picture>
</a>

*Overview with sample data.*

## Contents

1. [Why Restic Pilot](#why-restic-pilot)
2. [Getting started](#getting-started)
3. [Inside the app](#inside-the-app)
4. [Menu bar and schedule](#menu-bar-and-schedule)
5. [Architecture and files](#architecture-and-files)
6. [Commands and troubleshooting](#commands-and-troubleshooting)
7. [Disaster recovery](#disaster-recovery)
8. [Development](#development)
9. [Trademarks](#trademarks)

## Why Restic Pilot

[Dropbox](https://www.dropbox.com/plans) and [Google Drive](https://workspace.google.com/products/drive/) are built for live collaboration. When your goal is fast, private recovery of your own Mac, separating storage from backup history gives you better control:

- **Pay only for what you store.** [Backblaze B2 bills by usage](https://www.backblaze.com/cloud-storage/pricing) rather than fixed subscription tiers.
- **Fast, deduplicated backups.** After the first run, [restic uploads only changed chunks](https://restic.readthedocs.io/en/stable/040_backup.html) and skips unchanged files.
- **You own the encryption key.** [restic encrypts every byte locally](https://restic.readthedocs.io/en/stable/100_references.html) before upload. Keep an offline copy of your repository password in case you lose the Mac.
- **Honest recovery confidence.** Verify exact file presence in snapshots, compare versions, run SHA-256 disaster-recovery drills, and restore safely alongside current files.

## Getting started

Requires macOS 15+, [restic](https://restic.readthedocs.io/en/stable/020_installation.html) 0.19+ via [Homebrew](https://brew.sh/) (`brew install restic`), [Xcode](https://developer.apple.com/xcode/) (Swift 6) to build from source, and a backup destination.

```sh
git clone https://github.com/simmeringc/macOS-restic-pilot.git restic-pilot
cd restic-pilot
make app
```

1. **Choose a mode and destination.** Pick **Create a new backup**, **Connect to an existing repository**, or **Recover an existing Mac (read-only)**, then enter your B2 bucket/key or a local, SFTP, or restic server path.
2. **Set credentials and Mac name.** Save the generated repository password (or reconnect an existing one). In read-only recovery mode, Restic Pilot stages tools without loading scheduled jobs or retention so you can restore first and enable backups later.
3. **Pick folders and schedule.** Protect your home folder or chosen subfolders, review [what is skipped](#what-is-skipped), and choose backup interval, retention, watchdog threshold, and monthly check size.
4. **Grant Full Disk Access** to restic using the path shown in setup, then click **Set Up**.

Adjust folders, skip rules, timing, retention, or weekly compaction (`PRUNE_INTERVAL_DAYS`) anytime in **Settings**.

### Command-line install

To manage the background scripts directly without running setup in the app, run `make install` (which wraps [`backup/install.sh`](backup/install.sh)). The first run seeds `~/.config/backup-monitor/` from [`backup/examples/`](backup/examples/) and exits so you can fill in `config` and store secrets in Login Keychain:

```sh
security add-generic-password -s restic-data-repo -a "$USER" -w
security add-generic-password -s restic-data-b2-id -a "$USER" -w    # s3: and b2: only
security add-generic-password -s restic-data-b2-key -a "$USER" -w   # s3: and b2: only
make install
```

Useful installer flags: `backup/install.sh status`, `--dry-run`, `--no-first-run`, and `uninstall` (`--purge` removes settings and logs). Secrets stay in Login Keychain (or `RESTIC_PASSWORD_FILE`); `~/.config/backup-monitor/config` stores no secrets.

## Inside the app

- **Overview:** Active running phase with elapsed time, latest snapshot ID and capture/refresh timestamps, recovery test status, and a 30- or 90-day health calendar.
- **Activity:** Date-filtered run log with a clearable date chip (kept independent of **Unresolved**), incident-specific remediation buttons, **Open in log** (matching `restic-YYYY-MM.log` section and full unreadable-file list), and **Copy redacted details**.
- **Storage:** Opens immediately from daily cached stats (`stats-cache.json`) with on-demand **Recalculate storage**, outlier-aware 30-day projections, B2 cap estimates, and **What drove storage growth?** folder attribution separating logical changes from compressed uploads.
- **Snapshots and Restore:** Browse any snapshot, **Restore this version**, or **Restore before deletion** directly from snapshot diffs; run fast, cancellable batched searches with deleted-item priority; Quick Look files; queue large multi-item recoveries in the resumable **Restore Queue**; or open the private local SQLite **Local Index** (also available from Finder via **Services → Show Backup History in Restic Pilot**).
- **Coverage:** Two-pane layout pairing the folder tree with a searchable, toggleable **Exclusions** inspector, four plain-language states (**Verified in snapshot**, **Included by settings**, **Changes pending**, **Excluded or unverified**), a drag-and-drop **Check in Snapshot** dropzone, an **Important exclusions** callout, and one-click **Highlight** scanning with prev/next match jump (**Edit Rules…** opens Skip rules inline in **Settings**).
- **Schedule:** Live `launchd` job status, script/permission health, retention and compaction summary, config mirror status, optional on-demand **Secondary local archive** (`secondary-config`), and logs.
- **Security:** Every check explicitly badged **Verified**, **Self-reported**, **Unverified**, or **Needs attention** with timestamps (Full Disk Access, FileVault, Keychain, notifications, B2 key scope), monthly verification history, and repeatable SHA-256 **Disaster Recovery Drills**.
- **Settings:** All app and backup settings inline on one page—**Open at login**, alerts, optional HTTPS external check-ins, repository link, Mac name, folders and skip rules, backup schedule, weekly compaction (`PRUNE_INTERVAL_DAYS`), and monthly check settings—with sticky **Save Changes** and **Revert** controls.

### Setup and menu bar

<a href="docs/images/setup-storage-light.png">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/images/setup-storage-dark.png">
    <img src="docs/images/setup-storage-light.png" alt="Setup destination configuration screen">
  </picture>
</a>

<a href="docs/images/menubar-states-light.png">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/images/menubar-states-dark.png">
    <img src="docs/images/menubar-states-light.png" alt="Menu bar cloud icons for healthy, running, warning, late, failing, and unknown states">
  </picture>
</a>

<a href="docs/images/menu-files-light.png">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/images/menu-files-dark.png">
    <img src="docs/images/menu-files-light.png" alt="Menu bar popover showing backup status, last upload, next scheduled run, and quick actions">
  </picture>
</a>

### Coverage and restore

<a href="docs/images/coverage-light.png">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/images/coverage-dark.png">
    <img src="docs/images/coverage-light.png" alt="Coverage folder tree and exclusion rules">
  </picture>
</a>

<a href="docs/images/restore-light.png">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/images/restore-dark.png">
    <img src="docs/images/restore-light.png" alt="Restore snapshot browser and file inspector">
  </picture>
</a>

## Menu bar and schedule

Every non-healthy menu bar state has its own shape and hover tooltip so status never depends on color alone:

| Icon | State | Meaning |
| --- | --- | --- |
| Plain cloud | Healthy | Last backup succeeded |
| Blue dot | Running | Backup or maintenance in progress (hover or click for exact phase) |
| Orange triangle | Warning | Unreadable/vanished files, missing job, or repository refresh issue |
| Yellow clock | Late | Over 1.5 backup intervals since last success (90 min default) |
| Red cross (`×`) | Failing | Backup/check/restore test failed, or gap exceeds watchdog threshold |
| Gray hollow ring | Unknown | No backups recorded yet |

Backups continue via `launchd` even when the app is closed:

| Cadence | What runs |
| --- | --- |
| Login and every `BACKUP_INTERVAL_MINUTES` (default `60`) | Optional zero-churn config mirror (`Brewfile` gated to daily or Homebrew changes), then incremental `restic backup`. |
| First clean backup each day | Snapshot expiration (`restic forget`: 7d hourly, 90d daily by default) and daily size cache (`stats-cache.json`). Failed cleanup backs off to next day. |
| Every `PRUNE_INTERVAL_DAYS` (default `7`) | Repository compaction (`restic prune`, configurable `1`–`90` days) to reclaim unreferenced blocks. |
| First clean backup each month | Integrity check (`restic check --read-data-subset=CHECK_SUBSET`) and random-sample byte-for-byte restore test. |
| Every hour | Independent watchdog alerting after `WATCHDOG_HOURS` without a clean backup (or if settings break or the clock jumps). |

Clicking a notification opens the relevant section in Restic Pilot. Optional **Secondary local archive** backups (`restic-data-secondary`) run strictly on demand and never alter primary jobs or retention.

## Architecture and files

Backups and monitoring share plain configuration files and scope-isolated logs (`<scope>` = `SHA-256(RESTIC_REPOSITORY + "\0" + RESTIC_HOST)`), so switching destinations never mixes histories. See [docs/engineering/architecture.md](docs/engineering/architecture.md) and [docs/design/interface.md](docs/design/interface.md) for full contracts.

- **Settings:** `~/.config/backup-monitor/` (`config`, `backup-paths`, `excludes`, `mirror-rules`, optional `secondary-config`; documented in [`backup/examples/config`](backup/examples/config))
- **Scripts and jobs:** `~/.local/bin/restic-data*` and `~/Library/LaunchAgents/com.simmeringc.restic-data-{backup,watchdog}.plist`
- **Scoped logs and state:** `~/Library/Logs/restic-data/<scope>/` (`status.log`, `restic-YYYY-MM.log`, `current-phase`, `current-run.jsonl`, `stats-cache.json`, `last-*`) and `secondary-<scope>/` for local archives
- **Private app state:** `~/Library/Application Support/Backup Monitor/` (`index/<scope>.sqlite`, `restore-queue.json`, `drills/<scope>.json`, `install-manifest`, `replaced/`)

### What is skipped

When backing up your home folder, default rules in [`backup/examples/excludes`](backup/examples/excludes) skip caches (`CACHEDIR.TAG` via `--exclude-caches`, `node_modules`, `.venv` outside installed apps/extensions), logs, Trash, sockets, temporary files, rebuildable app/system indexes, online-only iCloud files (`--exclude-cloud-files`), and `~/Library/Containers` (macOS sandbox churn). **Check Coverage** for any app whose only data lives in a skipped folder. Scheduled backups fail closed (`exit 2`) if `excludes` is missing or unreadable so excluded data is never uploaded silently.

## Commands and troubleshooting

`restic-data` wraps `restic` with your configured repository and Keychain secrets:

```sh
restic-data-status                              # last backup, recent runs, latest snapshots
restic-data snapshots                           # list all snapshots
restic-data-config show                         # print active settings (never prints secrets)
restic-data check --read-data-subset=1%         # verify a subset on demand
restic-data-secondary status                    # check optional local archive mount & status
launchctl kickstart "gui/$(id -u)/com.simmeringc.restic-data-backup"   # trigger a backup now
```

- **Auth or repository error (`FAIL exit 1`):** Run `restic-data-config show`, then `restic-data snapshots` for the exact error and update the Keychain item if the key expired.
- **Unreadable files (`Backup incomplete`):** Open **Activity → Open in log** for the full file list. For `operation not permitted`, re-add the Homebrew restic Cellar path in **System Settings → Privacy &amp; Security → Full Disk Access** (`brew pin restic` prevents unexpected path changes).
- **Repository locked:** Plain `restic unlock` (never `--remove-all`) clears stale locks automatically before maintenance and once on backup exit `11` (`INFO unlock` in `status.log`). Active restores and freshly interrupted runs from another Mac remain protected until restic's ~30-minute lock timeout expires.
- **Updating or uninstalling:** Pull updates and run `make install && scripts/build-app.sh` (or click **Update** in Schedule). To remove scripts and jobs without touching your repository or Keychain, run `backup/install.sh uninstall` (add `--purge` to remove settings and logs).

## Disaster recovery

Everything required to recover lives in your repository and your offline copy of the **repository password**, **B2 master key**, and Backblaze login.

- **Easiest path (in the app):** Install Restic Pilot (`make app` or disk image), choose **Recover an existing Mac (read-only)** on step 1, enter your credentials and old Mac name, click **Browse &amp; Restore Files**, recover your data first, and enable scheduled backups afterward.
- **Terminal path:**
  1. Install restic (`brew install restic`) and raise your B2 daily download cap if needed.
  2. Export `RESTIC_REPOSITORY`, `AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY`, and `RESTIC_PASSWORD` (`read -s`), then verify with `restic snapshots`.
  3. Restore `~/.config/backup-monitor` and your folders (`restic restore latest:/Users/<name>/Documents --target ~/Documents`; re-running resumes cleanly). With config mirror enabled, reinstall apps via `brew bundle --file <mirror>/Brewfile && brew pin restic` and restore leading dots on `<mirror>/home/*`.
  4. Create a non-deleting B2 backup key (`listBuckets,listFiles,readFiles,writeFiles`), save it in Keychain, `unset` the master key variables, run `make install` and `make app`, and grant restic Full Disk Access.

## Development

```sh
make test                 # swift test + install, script, mirror, and secondary archive tests
scripts/build-app.sh      # build, sign ("Backup Monitor Local Signing" if present), install, launch
make dmg                  # release app and drag-to-Applications DMG in dist/ (see docs/releasing.md)
```

All automated tests run in isolated temporary directories with synthetic fixtures and throwaway local restic repositories—never writing real settings, loading real jobs, or touching live cloud storage. See [docs/releasing.md](docs/releasing.md) for Developer ID signing and notarization.

## Trademarks

Backblaze and B2 are trademarks of Backblaze, Inc. restic is an independent open source project. Apple, Mac, macOS, iCloud, and Keychain are trademarks of Apple Inc. Restic Pilot is an independent project and is not affiliated with, sponsored by, or endorsed by Backblaze, restic, or Apple.
