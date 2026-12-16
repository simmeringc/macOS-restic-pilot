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
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-MIT-blue.svg" alt="License: MIT"></a>
  <a href="Package.swift"><img src="https://img.shields.io/badge/Swift-6-F05138.svg" alt="Swift 6"></a>
  <a href="Package.swift"><img src="https://img.shields.io/badge/macOS-15%2B-000000.svg" alt="macOS 15+"></a>
  <a href="https://restic.net/"><img src="https://img.shields.io/badge/restic-0.19%2B-2F6EB5.svg" alt="restic 0.19+"></a>
</p>

Choose which folders to protect and how often to back them up. Restic Pilot uses
[restic](https://restic.net/) to save encrypted snapshots to
[Backblaze B2](https://www.backblaze.com/cloud-storage) or another restic repository.

The menu bar shows when your last backup succeeded and flags late or failed runs.
Check which folders were skipped, compare versions and restore a deleted file or an
earlier draft to a separate folder without overwriting your current work.

<a href="https://raw.githubusercontent.com/simmeringc/macOS-restic-pilot/main/docs/images/overview-light.png">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/images/overview-dark.png">
    <img src="docs/images/overview-light.png" alt="Restic Pilot Overview with 30 days of backup history, including warnings, failures and days with no recorded backup">
  </picture>
</a>

Overview with sample data · [Light](https://raw.githubusercontent.com/simmeringc/macOS-restic-pilot/main/docs/images/overview-light.png) · [Dark](https://raw.githubusercontent.com/simmeringc/macOS-restic-pilot/main/docs/images/overview-dark.png)

## Contents

1. [Why use this for backup?](#why-use-this-for-backup)
2. [Getting started](#getting-started)
3. [Features](#features)
4. [Screenshots](#screenshots)
5. [Advanced setup](#advanced-setup)
6. [Architecture](#architecture)
7. [Usage](#usage)
8. [Development](#development)
9. [Disaster recovery](#disaster-recovery)
10. [Trademarks](#trademarks)

## Why use this for backup?

[Dropbox](https://www.dropbox.com/plans) and [Google Drive](https://workspace.google.com/products/drive/)
make it easy to share a working folder and edit files together. If you mainly want to recover
your own files, you can choose storage and backup history separately.

- **Pay for what you store.** [B2 bills by usage](https://www.backblaze.com/cloud-storage/pricing).
  That can cost less than a fixed subscription. Compare your stored history and expected downloads with your current plan.
- **Spend less time uploading.** After the first backup, [restic reuses data it already has](https://restic.readthedocs.io/en/stable/040_backup.html).
  Small edits can make repeat backups much quicker than uploading the whole folder again.
- **Keep control of the password.** [restic encrypts your data](https://restic.readthedocs.io/en/stable/100_references.html)
  before it leaves your Mac. Keep a copy of the repository password somewhere you can reach if you lose the Mac.
- **Recover yesterday’s work.** Each backup gives you a snapshot, a browsable view of your files at that time.
  If you overwrite a document, restore the earlier copy alongside the current one.

## Getting started

You need macOS 15 or later, [restic](https://restic.readthedocs.io/en/stable/020_installation.html) 0.19 or later
installed through [Homebrew](https://brew.sh/) with `brew install restic`, and a backup destination. To build and open the app from a clone, install [Xcode](https://developer.apple.com/xcode/)
with Swift 6 and run `make app`. If you already have the app, open **Restic Pilot**.

1. **Choose a mode and storage.** Start by choosing **Create a new backup**, **Connect to an existing repository**, or **Recover an existing Mac (read-only)**. Enter your B2 endpoint, bucket and application key, or choose a local folder, SFTP or a restic server.
2. **Create, reconnect or recover.** Save the suggested password for a new repository or enter your existing password. Check the Mac name, especially when moving to a new Mac. In **Recover an existing Mac (read-only)** mode, Restic Pilot stages the tools without loading scheduled jobs or retention so you can restore files first and enable scheduled backups afterward.
3. **Pick folders.** Select your home folder or individual folders. Review [what gets skipped](#what-is-skipped) before your first run.
4. **Set a schedule.** Back up hourly by default. Choose how long to keep older versions, when to warn you about a missed backup and how much data to check each month.
5. **Grant Full Disk Access** to restic using the path shown in setup.
6. **Select Set Up.** Follow the first backup in Overview. To wait until the next interval, clear **Run the first backup now** before you finish.

After the first run, open **Coverage** and try restoring a file. Change folders, timing or repository compaction frequency (weekly by default) under
**Schedule → Setup → Edit Settings**. Use **Run Setup Again** to change storage or reconnect credentials; credential updates use destination-scoped Keychain items and roll back cleanly if a step fails (setup does not rotate an existing repository encryption password).

## Features

- **Schedule** runs backups periodically even when the window is closed. Adjust the interval, retention, compaction frequency (`PRUNE_INTERVAL_DAYS`) and monthly checks, repair a missing job, or configure an optional **Secondary local archive** on a local or external drive.
- **Overview** shows the active job phase (mirroring, checking files, cleanup, compaction, storage measurement, integrity check or restore test), latest snapshot ID with capture and refresh times, recovery test results and 30 or 90 days of backup history. The menu bar flags a late, incomplete or failed backup with distinct shapes. [See what each icon means](#menu-bar-status).
- **Coverage** distinguishes four plain-language states (**Verified in snapshot**, **Included by settings**, **Changes pending** and **Excluded or unverified**), surfaces unreadable folders explicitly and highlights important broad exclusions. Select an exclusion to jump between matches, run an on-demand cached exclusion count or drop a file onto the checker to verify its path.
- **Snapshots and Restore** let you browse any snapshot directly, **Restore this version** or **Restore before deletion** from a diff, run fast batched searches across snapshots with deleted-item priority, preview versions and restore into a new dated folder. Large or multi-item restores can use the resumable **Restore Queue**, and Finder's **Services → Show Backup History in Restic Pilot** opens a private, disposable local index for instant version and deleted-file lookup. [Check a file and recover it](#check-a-file-and-recover-it).
- **Storage** shows cached daily repository size without idle background scans (with on-demand **Recalculate storage**), projects a typical rate alongside outlier uploads and a forecast range, and includes an on-demand **What drove storage growth?** breakdown separating logical file changes from compressed repository uploads. For B2, compare estimated usage with the daily caps you enter.
- **Activity** lets you filter past backups, interruptions, checks, alerts and restores by date with a clearable filter chip (kept separate from **Unresolved**), routes remediation to the matching section, jumps directly to the matching section of `restic-YYYY-MM.log` (including all unreadable files) and copies redacted details.
- **Security** labels every check explicitly as **Verified**, **Self-reported**, **Unverified** or **Needs attention** with timestamps—covering Full Disk Access, FileVault, Keychain, notifications and B2 permissions. Review monthly checks, run a repeatable SHA-256 **Disaster Recovery Drill** or complete the offline checklist.
- **Settings** controls startup, notification sounds and optional [external check-ins](#alerts).

## Screenshots

### Choose a backup destination

<a href="https://raw.githubusercontent.com/simmeringc/macOS-restic-pilot/main/docs/images/setup-storage-light.png">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/images/setup-storage-dark.png">
    <img src="docs/images/setup-storage-light.png" alt="Setup asks where to store backups">
  </picture>
</a>

Full size · [Light](https://raw.githubusercontent.com/simmeringc/macOS-restic-pilot/main/docs/images/setup-storage-light.png) · [Dark](https://raw.githubusercontent.com/simmeringc/macOS-restic-pilot/main/docs/images/setup-storage-dark.png)

### Check backup status from the menu bar

<a href="https://raw.githubusercontent.com/simmeringc/macOS-restic-pilot/main/docs/images/menubar-states-light.png">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/images/menubar-states-dark.png">
    <img src="docs/images/menubar-states-light.png" alt="Healthy, running, warning, late, failing and unknown icons">
  </picture>
</a>

Full size · [Light](https://raw.githubusercontent.com/simmeringc/macOS-restic-pilot/main/docs/images/menubar-states-light.png) · [Dark](https://raw.githubusercontent.com/simmeringc/macOS-restic-pilot/main/docs/images/menubar-states-dark.png)

In this example, restic has checked 54,000 of 160,200 files. The 524.3 MB upload
belongs to the previous backup.

<a href="https://raw.githubusercontent.com/simmeringc/macOS-restic-pilot/main/docs/images/menu-files-light.png">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/images/menu-files-dark.png">
    <img src="docs/images/menu-files-light.png" alt="Restic Pilot checking 54,000 of 160,200 files, with a separate last upload of 524.3 MB">
  </picture>
</a>

Full size · [Light](https://raw.githubusercontent.com/simmeringc/macOS-restic-pilot/main/docs/images/menu-files-light.png) · [Dark](https://raw.githubusercontent.com/simmeringc/macOS-restic-pilot/main/docs/images/menu-files-dark.png)

### See which folders are covered

<a href="https://raw.githubusercontent.com/simmeringc/macOS-restic-pilot/main/docs/images/coverage-light.png">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/images/coverage-dark.png">
    <img src="docs/images/coverage-light.png" alt="The folder tree explains which files are included or skipped">
  </picture>
</a>

Full size · [Light](https://raw.githubusercontent.com/simmeringc/macOS-restic-pilot/main/docs/images/coverage-light.png) · [Dark](https://raw.githubusercontent.com/simmeringc/macOS-restic-pilot/main/docs/images/coverage-dark.png)

### Restore a file from an earlier backup

<a href="https://raw.githubusercontent.com/simmeringc/macOS-restic-pilot/main/docs/images/restore-light.png">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/images/restore-dark.png">
    <img src="docs/images/restore-light.png" alt="Restore lets you browse a saved version of a folder">
  </picture>
</a>

Full size · [Light](https://raw.githubusercontent.com/simmeringc/macOS-restic-pilot/main/docs/images/restore-light.png) · [Dark](https://raw.githubusercontent.com/simmeringc/macOS-restic-pilot/main/docs/images/restore-dark.png)

## Advanced setup

The app handles installation during setup. Use the command line if you want to manage the background jobs yourself.

### Command-line install

Run this command from a clone to install the [backup tools and scheduled jobs](backup/).

```sh
make install
```

`make install` calls [`backup/install.sh`](backup/install.sh), which you can also run directly.

The first run creates `~/.config/backup-monitor/` from the examples in `backup/examples/` and
stops. Fill in `config` (at least `RESTIC_REPOSITORY` and `RESTIC_HOST`), store the secrets in
Keychain, and run the installer again. Each `security` command asks for its value:

```sh
# Repository password
security add-generic-password -s restic-data-repo -a "$USER" -w

# B2 key ID
security add-generic-password -s restic-data-b2-id -a "$USER" -w

# B2 application key
security add-generic-password -s restic-data-b2-key -a "$USER" -w
```

Then run `make install` again.

Only `s3:` and `b2:` repositories need the two key items. The installer checks the settings
first and names any key that is wrong.

It puts the scripts in `~/.local/bin` and the jobs in `~/Library/LaunchAgents`, then loads the
jobs. It changes only what differs, so the same command installs, updates and repairs. It never
overwrites your settings. Scripts are replaced atomically, so a running backup finishes with the
copy it started with. A job whose plist changed is reloaded only when no backup is running. A
file it replaces that it did not install, or that you edited by hand, is kept in
`~/Library/Application Support/Backup Monitor/replaced/`.

```sh
# what is installed and whether it matches this copy
backup/install.sh status

# what an install would change, changing nothing
backup/install.sh --dry-run

# load the jobs without starting a backup now (the next one is one interval away)
backup/install.sh --no-first-run

# unload the jobs, remove scripts and plists (--purge: settings and logs too)
backup/install.sh uninstall
```

Schedule shows the same status and runs the bundled installer with one click. The repository
password and storage key stay in Keychain (or `RESTIC_PASSWORD_FILE`, if you set it), and the
settings file holds no secrets. `restic-data` hands them to restic as environment variables for
each run, and Security reads the B2 key to ask Backblaze what it may do.

## Architecture

- **Backup scripts:** `backup/bin/restic-data*` in this repository (including the optional on-demand `restic-data-secondary` local archive runner), installed to `~/.local/bin` (described in Schedule)
- **Settings:** `~/.config/backup-monitor/config`, read by every script (through `restic-data-config`) and by the app. It holds the repository, host name, restic path, Keychain item names, schedule (`BACKUP_INTERVAL_MINUTES`, rendered into the backup job's plist), retention (`KEEP_HOURLY`, `KEEP_DAILY`), compaction interval (`PRUNE_INTERVAL_DAYS`, default `7` days), monthly checks (`CHECK_SUBSET`), watchdog limit and config mirror. [`backup/examples/config`](backup/examples/config) documents every key. Setup and Edit Settings change only the lines they own and keep the rest, comments included. Optional secondary local archive settings live separately in `~/.config/backup-monitor/secondary-config`
- **Config mirror:** Optional (`MIRROR_DIR`). `restic-data-configs` copies the hidden files listed in `~/.config/backup-monitor/mirror-rules` into `MIRROR_DIR/home`, dropping the leading dot of each top-level name (`~/.zshrc` is `home/zshrc`). It stages independent copies (avoiding hard-link `ctime` churn on originals), guards the destination with a `.restic-pilot-mirror` marker before `rsync --delete`, never touches `MIRROR_KEEP`, and refreshes `Brewfile` only when missing, older than 24 hours, or when Homebrew's Cellar/Caskroom changes
- **Restore test & DR drills:** `restic-data-restore-test` restores a random sample each month and compares each file with the original, byte for byte. [How the sample is chosen](#scheduled-jobs). Security also offers repeatable on-demand **Disaster Recovery Drills** (SHA-256 byte-for-byte comparison on sampled or chosen files, recorded under `~/Library/Application Support/Backup Monitor/drills/<scope>.json`)
- **Folders backed up:** `~/.config/backup-monitor/backup-paths`, read by the backup script and by Coverage: folders relative to home, or `.` for the whole home folder. Backups use `--group-by host`, so a changed list still finds the previous snapshot and skips unchanged files
- **What is skipped:** See [What is skipped](#what-is-skipped) below (a missing or unreadable `excludes` file fails the backup closed rather than running unexcluded)
- **Scheduled jobs:** `~/Library/LaunchAgents/com.simmeringc.restic-data-{backup,watchdog}.plist`
- **Logs and app state:** `~/Library/Logs/restic-data/<scope>/` (`status.log`, `last-*`, `current-phase`, `current-run.jsonl`, `stats-cache.json`) and private App Support state under `~/Library/Application Support/Backup Monitor/` (`index/<scope>.sqlite`, `restore-queue.json`, `drills/<scope>.json`, `install-manifest`, `replaced/`)
- **Repository queries:** `restic-data <command> --json --no-lock`, which never blocks a running backup. Idle app refreshes read cached daily stats from `stats-cache.json` instead of launching `restic stats` loops; full recalculation and upload attribution run on demand. Restores take restic's shared lock
- **Secrets:** Login Keychain, under the item names set in `config` (updated transactionally under destination-scoped service names during setup changes). The app reads the B2 key only to ask B2 what the key may do, and only when the repository uses `b2:` or an `s3:` host under `backblazeb2.com`

### What is skipped

When you select your home folder, the default rules include much of `~/Library`.
**Check Coverage for files you cannot replace.** Some apps keep their only copy of your data
in excluded folders, especially `~/Library/Containers`.

- **Caches and noise:** caches (including rebuildable tool output such as `node_modules`), logs
  (including crash dumps), Trash, sockets, temporary files and system indexes (Spotlight, Biome).
- **Indexes an app rebuilds:** Mail's Envelope Index and remote-content cache, Shortcuts' ToolKit,
  Chrome's Safe Browsing lists and segmentation_platform metrics, the Photos library's search
  index and media analysis, the iMessage lookup cache and the System Settings cache.
- **macOS prediction and usage data:** DuetExpertCenter, Knowledge, PersonalizationPortrait, the
  MicroLocation daemon's database, Daemon Containers ActionTranscript and every Saved
  Application State window-restore folder.
- **Files that fail every run:** two macOS system files no app may read, and a desktop app's VM
  disk image, which the app rebuilds and rewrites every run.
- **App sandboxes:** all of `~/Library/Containers`. It is mostly temp files and caches, and a macOS
  attribute on each sandbox folder made restic re-upload about 300 MB every hour. App data that
  lives only there, such as a clipboard manager's history, is not backed up. Shared
  `Group Containers` still are.
- **Online-only iCloud files:** skipped with `--exclude-cloud-files`, so they are never downloaded.
- **Login files:** files tied to this Mac.

Folders marked with `CACHEDIR.TAG` are skipped too (`--exclude-caches`), along with the restic
patterns in `~/.config/backup-monitor/excludes` ([`backup/examples/excludes`](backup/examples/excludes) is a starting
point). Coverage reads them the way restic does (`$HOME`, `**`, later `!` lines put things
back) and shows the `# Skipped: <reason>` comment above each block. Rebuildable names such as
`node_modules` and `.venv` never apply inside `~/Applications` or `~/.vscode/extensions`, where
apps and extensions carry them as part of the install.

## Usage

In **Overview**, each block represents one day. A failed backup marks the day red even if
a later retry succeeds. Orange means at least one warning and no failures. Green means
all recorded backups succeeded. Gray means there was no recorded result.

Select a day to see its runs in **Activity**. Use **Reset** to clear a date or search.

### Check a file and recover it

1. In **Coverage**, drop a file or folder onto **Check in Snapshot**. The tree distinguishes **Verified in snapshot**, **Included by settings**, **Changes pending** and **Excluded or unverified**, and surfaces unreadable folders explicitly. The checker looks up the exact path in this Mac's latest snapshot. A folder match confirms the folder itself; files inside it may have their own exclusions.
2. Choose **Reveal in Latest Snapshot** to browse or **Restore** to choose a destination. From **Snapshots**, select any changed file to **Browse this snapshot**, **Restore this version** or **Restore before deletion** (which opens the parent snapshot automatically). For a deleted file, open **Restore**, choose **Find in Snapshots** (which batches multi-snapshot searches and prioritizes deleted items), toggle **Deleted Items**, or right-click a file in Finder and choose **Services → Show Backup History in Restic Pilot** to query the private local SQLite index (**Sync Index**, **Rebuild Index** or **Purge Index…** at any time; only the repository is authoritative).
3. Select a file and press Space for Quick Look (up to 50 MB). **Find Versions** groups files by modification time and size and expands to every matching snapshot. **Compare with Local File** checks free space before making a temporary copy. Use `Cmd+[` and `Cmd+]` to move back and forward across folders, copy full paths, or review **Recent Restores**. Choose **Stop** to cancel a search, transfer or comparison immediately.
4. Review the file size and free space, then confirm the restore. Restic Pilot creates a new folder under Downloads by default and verifies restored output before reporting success. If that folder already exists, choose another one. For large or multi-item recoveries, queue items in the durable **Restore Queue**, which supports pausing, resuming after an app restart, and cleaning up partial files safely on cancel.

**Snapshots** and **Restore** share a Mac selector and a repository menu. **Open Local Repository**
asks for a restic folder and its password file for this session. Choose **Scheduled repository**
to switch back. You can also configure an optional **Secondary local archive** under **Schedule**
(stored in `~/.config/backup-monitor/secondary-config`, separate from your primary destination and
Keychain items) to check drive mount status, run on-demand encrypted local backups or dry runs, and
open the local archive directly in Restore. Only the primary repository has scheduled backups and
automated cleanup.

In **Security**, choose **Run Recovery Test** to repeat the random sample test, or run an on-demand
SHA-256 **Disaster Recovery Drill** (**Run Sample Drill…** or **Choose Files for Drill…**) that
restores into an isolated temporary folder, checks byte-for-byte digests, cleans up and logs dated
drill history. The offline checklist records your own self-reported confirmations on this Mac. Keep
a copy of the [disaster recovery steps](#disaster-recovery) somewhere you can reach if the Mac is lost.

**Storage** loads the latest daily measurement from `stats-cache.json` immediately and refreshes on
demand via **Recalculate storage**. The forecast requires at least a week of history, reports the
typical daily upload rate alongside significant outlier snapshots and shows a projected range. Use
**What drove storage growth?** to inspect recent snapshot diffs by folder while keeping logical file
changes separate from compressed repository uploads. The B2 price estimate covers storage at the
projected size; the download estimate uses your configured `CHECK_SUBSET` plus restores, previews,
comparisons and verification checks on this Mac (excluding local archives when identified). Check B2
for actual usage and charges.

### Menu bar status

| Icon | Meaning |
|---|---|
| Plain cloud | Healthy: last backup succeeded |
| Blue dot | Backup or maintenance running |
| Orange triangle | Warning |
| Yellow clock | Late |
| Red cross (`×`) | Failing |
| Gray hollow ring | No backups yet |

Every non-healthy state uses its own shape and hover tooltip so status never relies on color alone.
The orange triangle can mean unreadable or vanished files, a missing job or a repository
refresh problem. The clock appears after one and a half backup intervals (90 minutes by
default). A failed backup turns the icon to a red cross, as does a gap longer than the greater of two
intervals or the watchdog limit. An integrity check or restore test failure keeps the failing state
until that same check passes again.

Click the icon to see the destination, active phase (such as **Checking files**, **Snapshot saved · Cleaning up**, **Snapshot saved · Compressing repository** or **Checking repository integrity**) with elapsed time, backup schedule, latest snapshot capture time and latest restore test. Long failure messages stay compact in the menu panel with expandable details and an **Activity** link so actions stay reachable.

- **Files checked** shows how many files restic has processed. The total can grow as
  restic discovers files. A small document and a large virtual disk each count as one
  file, even though the disk can take much longer to check.
- **Overview** also shows logical file sizes. These include unchanged files and the
  full capacity of sparse disks, even when they occupy less space on your Mac.
- **Last upload** shows the compressed data added to the repository by the last saved
  backup. Restic reuses data already in the repository and reports the new amount when
  the backup finishes.

If some files were unreadable, **Last success** keeps the previous successful backup time.
**Partial upload** shows what the incomplete snapshot added. The watchdog keeps counting
from the last success, and cleanup waits for a successful run.

**Back Up Now** starts a backup. During a run, **View Activity** opens the log instead.
**Restore Files…** opens Restore.

### Alerts

These events trigger a notification on your Mac.

- a backup fails (`Backup failed`), or is saved with unreadable files (`Backup incomplete`)
- the config mirror fails (`Config copy failed`)
- the daily cleanup fails (`Cleanup failed`), the monthly integrity check fails (`Backup check
  failed`) or the monthly restore test finds a difference (`Restore test failed`)
- too few files are available to complete the sample (`Restore test incomplete`)
- the watchdog finds no successful backup for `WATCHDOG_HOURS` (`No backup in N hours`), detects a broken settings file (`Backup settings broken`, throttled daily), or detects a future `last-success` clock anomaly (monitoring a bounded grace period instead of suppressing alerts indefinitely)

An alert is a notification (clicking it opens the matching section in Restic Pilot—Activity,
Security or Schedule), and an `ALERT` line in `status.log` that Activity shows. Informational
recovery events such as stale-lock removal appear as `INFO` lines. Files that vanish while being
read (a download finishing, an app saving) are normal when no other errors or plain-text warnings
occur: the backup counts as a success and shows as a warning, with no alert.

Local alerts cannot tell you that a powered-off Mac has missed a backup. To use your own
external monitor, configure a missed check-in rule with the provider. In Keychain Access,
save its HTTPS check-in URL as a generic password with the service name shown in **Settings**.
Enable **Send check-ins** for that destination and confirm receipt with your provider.

This is off by default. After a clean backup the script sends an empty HTTPS GET request.
The provider sees the request time, URL and source IP address. The script sends no filenames,
logs or backup contents. Delivery failures appear in Activity under **Problems** and **Unresolved**.
Turn off the toggle to stop.

### Scheduled jobs

| When | What runs |
| --- | --- |
| At login and every 60 minutes by default | Copy optional configuration files (gating `Brewfile` updates to once a day or when Homebrew changes), then back up the selected folders. Set the interval with `BACKUP_INTERVAL_MINUTES`. |
| First successful backup each day | Apply snapshot retention (`restic forget`) and record daily storage size (`stats-cache.json` + `status.log`). By default, keep one snapshot per hour for seven days and one per day for 90 days. Failed cleanup backs off until the next day. |
| Every `PRUNE_INTERVAL_DAYS` days (default `7`) | Compact the repository (`restic prune`) to reclaim unreferenced data blocks. Set `PRUNE_INTERVAL_DAYS="1"` for daily compaction (`1`–`90` days supported). |
| First successful backup each month | Check a sample of stored data (`CHECK_SUBSET`) and test a restore when configured. |
| Every hour | A separate watchdog checks for missed backups even if the backup job stops or settings cannot be loaded. |

An optional **Secondary local archive** (`restic-data-secondary`) runs on demand from **Schedule**
or the terminal and never installs a scheduled job or touches primary retention.

The restore test uses `RESTORE_TEST_DIR` (normally `~/.config`). If you selected folders
that leave out the default directory, the test samples those folders instead. It skips
Desktop, Documents and Downloads during that search because the comparison script may
lack access. A custom test directory always takes precedence.

Every requested file must match. Candidates must be readable, unchanged since the snapshot
and between 1 KB and 50 MB. An incomplete sample triggers a warning (shown as a warning in
Overview and Security, not a hard failure) and leaves any previous mismatch unresolved. The next
successful backup on a later day retries the test.

Backup jobs run one at a time. Full restic output goes to
`~/Library/Logs/restic-data/<scope>/restic-YYYY-MM.log`. Logs older than about six months are deleted.

### File locations

- **Settings, folder list, skip rules:** `~/.config/backup-monitor/` (`config`, `backup-paths`, `excludes`, `mirror-rules`, optional `secondary-config`)
- **Scripts:** `~/.local/bin/restic-data*` (including `restic-data-secondary`)
- **Jobs:** `~/Library/LaunchAgents/com.simmeringc.restic-data-{backup,watchdog}.plist`
- **Logs and state:** `~/Library/Logs/restic-data/<scope>/` (`status.log`, `restic-YYYY-MM.log`, `last-success`, `last-forget`, `last-prune`, `last-cleanup-attempt`, `current-phase`, `current-run.jsonl`, `stats-cache.json`) and `~/Library/Logs/restic-data/secondary-<scope>/` when the secondary local archive is used
- **Private app state & backups:** `~/Library/Application Support/Backup Monitor/` (`index/<scope>.sqlite`, `restore-queue.json`, `drills/<scope>.json`, `install-manifest`, `replaced/`)
- **Secrets:** Login keychain, under the item names in `config` (and separate Keychain item or password file for `secondary-config`)

### Commands

`restic-data` is restic pointed at your repository with the secrets supplied, so any restic
command works through it. Put `~/.local/bin` on your `PATH`, or give the full path.

```sh
# last success, recent runs, latest snapshots
restic-data-status

# every snapshot
restic-data snapshots

# verify part of the repository now
restic-data check --read-data-subset=1%

# the settings in effect
restic-data-config show

# check or dry-run the optional secondary local archive
restic-data-secondary status
restic-data-secondary backup --dry-run

# run a backup now
launchctl kickstart "gui/$(id -u)/com.simmeringc.restic-data-backup"

# the backup job's state, run count and last exit
launchctl print "gui/$(id -u)/com.simmeringc.restic-data-backup" | grep -E 'state|runs|last exit'
```

### Configuration

Use **Schedule > Setup > Edit Settings** for the folders, skip rules, schedule, history, host
name and monthly checks. It writes only the lines it owns, keeps the rest of the file, and
updates the jobs. Wait for backups, restores and recovery tests to finish before changing
settings. Each backup uses the same repository and Mac name through cleanup.

When editing `backup-paths` by hand, enter one folder per line relative to your home folder.
A leading `#` marks a comment. The app flags folder names that would be read as comments.

After changing `~/.config/backup-monitor/config` by hand, run `backup/install.sh`. If
**Schedule update pending** appears, the previous interval is still in use. Choose
**Update** in Schedule after the current backup finishes.

Use **Run Setup Again** to change storage or reconnect. If you configured
`RESTIC_PASSWORD_FILE`, setup reuses that file. Keep `RESTIC_HOST` the same for the
life of a repository so cleanup and the restore test see the same history.

### Updating

Update the app and scripts together between backups. Each repository address and host name
now gets its own log folder. The folder name is a SHA-256 digest of those two settings.
Run `restic-data-config show` to find it. The old logs stay in `~/Library/Logs/restic-data/`.
The first backup starts a fresh health history and can run daily and monthly maintenance.
Existing snapshots remain available. Reusing the same address and host reuses that history.

Pull the new version, then:

```sh
# scripts and jobs: only what changed
make install

# the app
scripts/build-app.sh
```

Schedule > Setup shows **Older version** when the installed scripts differ from the ones in the
app. Choose **Update** to bring them into sync.

The build script signs and verifies the new app before quitting the installed copy. It swaps
the app contents in one step and prints the location of the previous version under
`~/Library/Application Support/Backup Monitor/replaced/`.

### Uninstalling

```sh
# unload both jobs, remove the scripts and plists
backup/install.sh uninstall

# also remove the settings and the logs
backup/install.sh uninstall --purge
```

Then delete the app. Neither step touches the repository or your files. The Keychain items stay
until you remove them (`security delete-generic-password -s restic-data-repo`, and the same for
the two key items). To delete the backup itself, remove the repository from the storage side.

### Troubleshooting

- **`FAIL exit 1 ... Fatal: unable to open repository` or a key error:** The repository, the storage key or the password is wrong or expired. Run `restic-data-config show`, then `restic-data snapshots` for the exact error. Make a new key and update the Keychain item
- **`excludes file missing or unreadable` (`exit 2`):** Scheduled backups fail closed if `~/.config/backup-monitor/excludes` is missing or unreadable so they never upload excluded files by accident. Restore the file (or create an empty file if you intentionally want no exclusions)
- **Backup incomplete:** Check Activity (**Open in log** shows the full unreadable-file list for that run). If the error says `operation not permitted`, check Full Disk Access for restic. Add the path the installer printed (`/opt/homebrew/Cellar/restic/<version>/bin/restic`) in System Settings > Privacy & Security > Full Disk Access. A Homebrew upgrade installs a new path, which is why the app checks that restic is pinned (`brew pin restic`)
- **`SKIP previous run still going` for many hours:** A run is stuck or a lock is held. Look for a restic process. If there is none, run `restic-data unlock` and kick the job
- **`repository is already locked`:** Another active restic run (such as a restore or another Mac's backup) holds the lock. Stale locks left by an interrupted or offline run are cleared automatically (`restic unlock`, never `--remove-all`) before daily cleanup, monthly checks and when a backup hits exit 11, logging an `INFO unlock` line when removed. Note that restic only treats a lock as stale once its process is gone on the same host or its refresh window (~30 minutes) has expired, so a freshly interrupted lock from another host will clear on a subsequent run rather than immediately. Daily cleanup waits up to 15 minutes and the monthly check waits up to 60 minutes for an active lock to clear. If a live lock is still held, the run fails with the lock details and the next run catches up
- **The icon has a yellow clock (late):** The Mac was asleep or off. The next run catches up. If it stays late, check that both jobs are loaded (Schedule)
- **Schedule says Older version, Missing, Wrong permissions or Not loaded:** Click Update or Repair, or run `backup/install.sh`
- **No alerts arrive:** Notifications for Restic Pilot are off in System Settings, or the app is not running. Security checks the permission
- **A backup fails with a quota or cap message:** The storage provider's daily cap is lower than the run needs. Raise it, or wait for the next day
- **Restore fails or stops partway:** Check the free space on the destination and the provider's download cap, then retry. Single restores go to a new folder; multi-item or large recoveries queued in **Restore Queue** can pause and resume across app restarts, and cancelling a queued item safely removes its partial folder

## Development

```sh
git clone https://github.com/simmeringc/macOS-restic-pilot.git restic-pilot
cd restic-pilot
```

If you installed Backup Monitor with `make app`, the next build with `make app` renames
the existing app to Restic Pilot. Settings stay in `~/.config/backup-monitor/`.
The bundle identifier, signing certificate name and scheduled jobs stay the same.

```sh
# build, install to ~/Applications/Restic Pilot.app, launch
scripts/build-app.sh

# build and install only
scripts/build-app.sh --no-run
```

Requires Xcode (Swift 6) and macOS 15 or later.

The build signs with a self-signed "Backup Monitor Local Signing" code-signing certificate from
the login keychain when it exists (Keychain Access > Certificate Assistant > Create a
Certificate, type Code Signing), so macOS keeps the app's permissions across rebuilds.
Without it the app is signed ad hoc.

```sh
# swift test plus installer, backup script, mirror and secondary archive tests (temp dirs only)
make test

# release app and drag-to-Applications disk image in dist/
make dmg
```

`make test` runs the Swift unit/integration suites (`swift test`) plus four isolated shell suites
(`backup/tests/install-test.sh`, `backup/tests/script-test.sh`, `backup/tests/mirror-test.sh` and
`backup/tests/secondary-test.sh`), including a full setup run against a throwaway local restic
repository in a temporary home folder. It installs the scripts there, runs real backups, mirror
checks, secondary local archive checks and restore tests, and verifies the results. The tests use
temporary folders and a stand-in for launchd, so they write no real settings, touch no live cloud
repository and load no real job. A few read-only Keychain lookups (whether an item exists, never
its value) still run against your login keychain.

`make dmg` signs the app ad hoc. [docs/releasing.md](docs/releasing.md) covers opening it on
another Mac and how to sign with a Developer ID and notarize it.

### Generate screenshots for development

To update the images in README.md, render the app in light and dark mode. No Screen Recording permission is needed.
The app reads the live repository, so point it at a demo home folder with `CFFIXED_USER_HOME` before
you publish the images:

```sh
"$HOME/Applications/Restic Pilot.app/Contents/MacOS/BackupMonitor" --snapshot <folder>
```

Add `--portfolio` for the README.md views with simulated loaded jobs and no live audit.
Add `--setup` to render every setup step instead, with sample answers and nothing saved. Add
`--scale-test` to render Storage, Activity and every history range from two years of synthetic
hourly history, and to time parsing it (`scale-test.txt`).

## Disaster recovery

Everything you need is in B2 and your offline copy of the secrets (a password manager). Nothing
in this repository is secret. Restore the backup first, then reinstall the scripts and jobs.

From the offline copy you need the **restic repository password**, the **B2 master application
key** (key ID and key) and the Backblaze account login.

1. **Install restic:** Install [Homebrew](https://brew.sh/), then run `brew install restic`. Any restic from 0.19 on
   reads the repository.
2. **Allow the download:** In the B2 console, under Caps & Alerts, set the daily download cap
   above what you will restore. A cap stops a restore partway.
3. **Connect to the repository:** In a terminal, using the master key for now:

   ```sh
   export RESTIC_REPOSITORY="s3:s3.<region>.backblazeb2.com/<bucket>"
   export AWS_ACCESS_KEY_ID="<master key ID>"
   read -s AWS_SECRET_ACCESS_KEY && export AWS_SECRET_ACCESS_KEY
   read -s RESTIC_PASSWORD && export RESTIC_PASSWORD
   restic snapshots
   ```

4. **Restore the home folder:** Snapshots store full paths (`/Users/<name>/...`), so restore
   each folder into place. It resumes if interrupted; run it again with the same command.

   ```sh
   restic restore latest:/Users/<name>/Documents --target ~/Documents
   ```

   Restore `~/.config/backup-monitor` the same way first: it holds the settings. Restore the
   rest now or later from Restic Pilot. restic does not keep macOS created dates; modified
   dates are kept. With the config mirror on, `<mirror>/Brewfile` reinstalls the apps
   (`brew bundle --file <mirror>/Brewfile`, then `brew pin restic`), and top-level names in
   `<mirror>/home` have no leading dot: put it back when restoring (`home/zshrc` is
   `~/.zshrc`, `home/config` is `~/.config`; `home/Library` is `~/Library`).
5. **Make a new backup key:** One that cannot delete. Store it with the password in Keychain
   (each `security` command asks for the value):

   ```sh
   # Authorize with the master key ID and key
   b2 account authorize

   # Create the new key
   b2 key create --bucket <bucket> <new key name> listBuckets,listFiles,readFiles,writeFiles

   # Store the repository password and the new key
   security add-generic-password -s restic-data-repo -a "$USER" -w
   security add-generic-password -s restic-data-b2-id -a "$USER" -w
   security add-generic-password -s restic-data-b2-key -a "$USER" -w
   ```

   Then `unset AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY RESTIC_PASSWORD` so the master key
   leaves the shell, save the new key with your offline copy, and put its name in
   `B2_KEY_NAME`.
6. **Start the backup:** Clone this repository and run `make install`: it installs the scripts
   and loads the jobs with the restored settings. Then give restic (the path the installer
   prints) Full Disk Access in System Settings. The first backup finds the restored files
   already in B2 and uploads almost nothing.
7. **Reinstall Restic Pilot:** From the same clone, run `make app`.

Steps 4 through 7 can also be done safely in the app instead of the terminal: install it (`make app`,
or from the disk image), and on step 1 of setup choose **Recover an existing Mac (read-only)**.
Enter the repository details, key and password, and choose the old Mac name. Recovery mode installs
the tools without loading scheduled backup jobs or running retention, offers **Browse & Restore Files**
to open **Restore** directly so you can recover your files first, and lets you enable scheduled backups
separately once recovery is complete. Setup saves credentials in Keychain, so the `security` commands
in step 5 can be skipped.

## Trademarks

Backblaze and B2 are trademarks of Backblaze, Inc. restic is an independent open source
project. Apple, Mac, macOS, iCloud and Keychain are trademarks of Apple Inc. Restic Pilot is
an independent project: it is not affiliated with, sponsored by or endorsed by Backblaze, the
restic project or Apple, and it uses those names only to say what it works with.
