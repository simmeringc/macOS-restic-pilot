<p align="center">
  <a href="docs/images/macos-restic-pilot-wordmark-light.svg">
    <picture>
      <source media="(prefers-color-scheme: dark)" srcset="docs/images/macos-restic-pilot-wordmark-dark.svg">
      <img src="docs/images/macos-restic-pilot-wordmark-light.svg" alt="macOS Restic Pilot" height="120">
    </picture>
  </a>
</p>

<h1 align="center">macOS Backup &amp; Recovery with restic and Backblaze&nbsp;B2</h1>

<p align="center">
  Hourly, encrypted backups of your Mac that you fully control, with a native app to watch over them and restore from them.
</p>

<p align="center">
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-MIT-blue.svg" alt="License: MIT"></a>
  <a href="Package.swift"><img src="https://img.shields.io/badge/Swift-6-F05138.svg" alt="Swift 6"></a>
  <a href="Package.swift"><img src="https://img.shields.io/badge/macOS-15%2B-000000.svg" alt="macOS 15+"></a>
  <a href="https://restic.net/"><img src="https://img.shields.io/badge/restic-0.19%2B-2F6EB5.svg" alt="restic 0.19+"></a>
</p>

macOS Restic Pilot is a native Mac app for [restic](https://restic.net/) backups. Independent `launchd` jobs back up your home folder or selected folders to [Backblaze B2](https://www.backblaze.com/cloud-storage), a local drive, SFTP, or a restic server, and the app shows their health from the menu bar. Deleted files and earlier versions restore into a new folder, so your current work is never overwritten.

<a href="docs/images/overview-light.png">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/images/overview-dark.png">
    <img src="docs/images/overview-light.png" alt="macOS Restic Pilot Overview showing 30-day backup health calendar, recovery readiness, and storage summary">
  </picture>
</a>

*Overview with sample data.*

## Contents

1. [Why macOS Restic Pilot](#why-macos-restic-pilot)
2. [Getting started](#getting-started)
3. [Inside the app](#inside-the-app)
4. [Menu bar and schedule](#menu-bar-and-schedule)
5. [Architecture and files](#architecture-and-files)
6. [Commands and troubleshooting](#commands-and-troubleshooting)
7. [Disaster recovery](#disaster-recovery)
8. [Development](#development)
9. [Trademarks](#trademarks)

## Why macOS Restic Pilot

If you want full control over how your Mac is backed up, restic is hard to beat. You decide exactly which folders go into each snapshot, what gets skipped, when backups run, and how much history to keep, such as every hourly snapshot for a week and one a day for 90 days. Your data is [encrypted on your Mac](https://restic.readthedocs.io/en/stable/100_references.html) before it leaves, and the repository can live on a local drive, an SFTP server, or usage-billed storage like Backblaze B2, where you [pay only for what you store](https://www.backblaze.com/cloud-storage/pricing).

The catch is that restic is a command-line tool with no interface of its own. Nothing tells you whether the last backup finished, whether a folder you care about is actually included, or which snapshot still holds a file you deleted last week. Answering those questions means reading logs and typing commands, whether you do it yourself or ask an agent to.

macOS Restic Pilot is that missing interface. It answers those questions at a glance and turns a restore into a few clicks, while restic keeps doing the real work underneath. Settings stay in plain text files and every run is logged, so an agent can check on your backups as easily as you can.

## Getting started

Requires macOS 15+, [restic](https://restic.readthedocs.io/en/stable/020_installation.html) 0.19+ via [Homebrew](https://brew.sh/) (`brew install restic`), [Xcode](https://developer.apple.com/xcode/) (Swift 6) to build from source, and a backup destination.

```sh
git clone https://github.com/simmeringc/macOS-restic-pilot.git restic-pilot
cd restic-pilot
make app
```

1. **Choose a mode and destination.** Create a new backup, connect to an existing repository, or recover an existing Mac in read-only mode. Then enter your B2 bucket and key, or a local, SFTP, or restic server path.
2. **Set credentials and Mac name.** Save the generated repository password (or enter your existing one). Read-only recovery stages tools without starting scheduled jobs so you can restore first and enable backups later.
3. **Pick folders and schedule.** Protect your home folder or selected subfolders, review [what is skipped](#what-is-skipped), and choose your backup interval, retention, and monthly check size.
4. **Grant Full Disk Access** to restic using the path shown in setup, then click **Set Up**.

Adjust folders, skip rules, timing, retention, or compaction anytime in Settings.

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

The menu bar shows backup status at all times. The main window covers everything else:

| Section | What it's for |
| --- | --- |
| Overview | See at a glance whether backups are healthy, with a 30- or 90-day calendar |
| Activity | Review each run, see what went wrong, and jump to where you can fix it |
| Storage | Track how large the repository is, how fast it grows, and why |
| Snapshots | Compare snapshots and restore any changed or deleted file from them |
| Restore | Browse or search past snapshots and restore files into a new folder |
| Coverage | Check which folders are backed up, which are skipped, and by which rule |
| Schedule | Confirm the background jobs are installed and running, and read their logs |
| Security | See what has actually been verified, and run byte-for-byte recovery drills |
| Settings | Change folders, skip rules, schedule, retention, and alerts in one place |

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
| At login, then `BACKUP_INTERVAL_MINUTES` (default `60`) after the last run ends | Optional zero-churn config mirror (`Brewfile` gated to daily or Homebrew changes), then incremental `restic backup`. |
| First backup each day | Optional PostgreSQL export (`DATABASE_DIR`), before the files are backed up. A failure alerts once a day, keeps the previous export and never stops the backup. |
| First clean backup each day | Snapshot expiration (`restic forget`: 7d hourly, 90d daily by default) and daily size cache (`stats-cache.json`). Failed cleanup backs off to next day. |
| Every `PRUNE_INTERVAL_DAYS` (default `7`) | Repository compaction (`restic prune`, configurable `1`–`90` days) to reclaim unreferenced blocks. |
| First clean backup each month | Integrity check (`restic check --read-data-subset=CHECK_SUBSET`) and random-sample byte-for-byte restore test. |
| Every hour | Independent watchdog alerting after `WATCHDOG_HOURS` without a clean backup (or if settings break or the clock jumps). |

So backups start a little more than an interval apart: with the default of 60 minutes, a run that takes 15 minutes makes it 75.

While its window is open, macOS Restic Pilot also has a Dock icon and full menus: `⌘1` to `⌘8` open each page, `⇧⌘B` backs up now and `⌘Y` shows backup history. Close the window and it goes back to the menu bar only.

Clicking a notification opens the relevant section in macOS Restic Pilot. Optional **Secondary local archive** backups (`restic-data-secondary`) run strictly on demand and never alter primary jobs or retention.

## Architecture and files

Backups and monitoring share plain configuration files and scope-isolated logs (`<scope>` = `SHA-256(RESTIC_REPOSITORY + "\0" + RESTIC_HOST)`), so switching destinations never mixes histories. See [docs/engineering/architecture.md](docs/engineering/architecture.md) and [docs/design/interface.md](docs/design/interface.md) for full contracts.

- **Settings:** `~/.config/backup-monitor/` (`config`, `backup-paths`, `excludes`, `mirror-rules`, optional `secondary-config`; documented in [`backup/examples/config`](backup/examples/config))
- **Scripts and jobs:** `~/.local/bin/restic-data*` and `~/Library/LaunchAgents/com.simmeringc.restic-data-{backup,watchdog}.plist`
- **Scoped logs and state:** `~/Library/Logs/restic-data/<scope>/` (`status.log`, `restic-YYYY-MM.log`, `current-phase`, `current-run.jsonl`, `stats-cache.json`, `last-*`) and `secondary-<scope>/` for local archives
- **Private app state:** `~/Library/Application Support/Backup Monitor/` (`index/<scope>.sqlite`, `restore-queue.json`, `drills/<scope>.json`, `install-manifest`, `replaced/`)

### Databases

PostgreSQL from Homebrew keeps its live files in `/opt/homebrew/var`, outside the home folder, and a copy of them taken while the server runs may not open. Set `DATABASE_DIR` in `config` to a folder of its own inside the backup, such as `$HOME/database-backups`, and `restic-data-databases` exports every database there once a day: one `<database>.dump` each, plus `roles.sql` (logins, with password hashes). Only you can read the folder. It holds the latest set; older sets are in the snapshots. Changes made since the last export are not in the backup.

To bring databases back, restore the folder, start a PostgreSQL server at least as new as the old one, then:

```sh
cd <DATABASE_DIR>/postgresql
psql -d postgres -f roles.sql                                  # "already exists" for your own login is fine
pg_restore --create --exit-on-error -d postgres <database>.dump   # once per database
```

To look at an old copy beside the live one, run `createdb <new-name>` and `pg_restore -d <new-name> <database>.dump`.

### What is skipped

When backing up your home folder, default rules in [`backup/examples/excludes`](backup/examples/excludes) skip caches (`CACHEDIR.TAG` via `--exclude-caches`, `node_modules`, `.venv` outside installed apps/extensions), logs, Trash, sockets, temporary files, rebuildable app/system indexes, online-only iCloud files (`--exclude-cloud-files`), and `~/Library/Containers` (macOS sandbox churn). **Check Coverage** for any app whose only data lives in a skipped folder. Scheduled backups fail closed (`exit 2`) if `excludes` is missing or unreadable so excluded data is never uploaded silently.

## Commands and troubleshooting

`restic-data` wraps `restic` with your configured repository and Keychain secrets:

```sh
restic-data-status                              # last backup, recent runs, latest snapshots
restic-data snapshots                           # list all snapshots
restic-data-config show                         # print active settings (never prints secrets)
restic-data-databases                           # export the databases now (needs DATABASE_DIR)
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

- **Easiest path (in the app):** Install macOS Restic Pilot (`make app` or disk image), choose **Recover an existing Mac (read-only)** on step 1, enter your credentials and old Mac name, click **Browse &amp; Restore Files**, recover your data first, and enable scheduled backups afterward.
- **Terminal path:**
  1. Install restic (`brew install restic`) and raise your B2 daily download cap if needed.
  2. Export `RESTIC_REPOSITORY`, `AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY`, and `RESTIC_PASSWORD` (`read -s`), then verify with `restic snapshots`.
  3. Restore `~/.config/backup-monitor` and your folders (`restic restore latest:/Users/<name>/Documents --target ~/Documents`; re-running resumes cleanly). With config mirror enabled, reinstall apps via `brew bundle --file <mirror>/Brewfile && brew pin restic` and restore leading dots on `<mirror>/home/*`. With the database export enabled, [rebuild the databases](#databases).
  4. Create a non-deleting B2 backup key (`listBuckets,listFiles,readFiles,writeFiles`), save it in Keychain, `unset` the master key variables, run `make install` and `make app`, and grant restic Full Disk Access.

## Development

```sh
make test                 # swift test + install, script, mirror, database, and secondary archive tests
scripts/build-app.sh      # build, sign ("Backup Monitor Local Signing" if present), install, launch
make dmg                  # release app and drag-to-Applications DMG in dist/ (see docs/releasing.md)
```

All automated tests run in isolated temporary directories with synthetic fixtures and throwaway local restic repositories. They never write real settings, load real jobs, or touch live cloud storage. See [docs/releasing.md](docs/releasing.md) for Developer ID signing and notarization.

## Trademarks

Backblaze and B2 are trademarks of Backblaze, Inc. restic is an independent open source project. Apple, Mac, macOS, iCloud, and Keychain are trademarks of Apple Inc. macOS Restic Pilot is an independent project and is not affiliated with, sponsored by, or endorsed by Backblaze, restic, or Apple.
