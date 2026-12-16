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
  <img src="https://img.shields.io/badge/Swift-6-F05138.svg" alt="Swift 6">
  <img src="https://img.shields.io/badge/macOS-15%2B-000000.svg" alt="macOS 15+">
  <img src="https://img.shields.io/badge/restic-0.19%2B-2F6EB5.svg" alt="restic 0.19+">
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

1. **Choose storage.** Enter your B2 endpoint, bucket and application key, or choose a local folder, SFTP or a restic server.
2. **Create or reconnect.** Save the suggested password for a new repository or enter your existing password. Check the Mac name, especially when moving to a new Mac.
3. **Pick folders.** Select your home folder or individual folders. Review [what gets skipped](#what-is-skipped) before your first run.
4. **Set a schedule.** Back up hourly by default. Choose how long to keep older versions and when to warn you about a missed backup.
5. **Grant Full Disk Access** to restic using the path shown in setup.
6. **Select Set Up.** Follow the first backup in Overview. To wait until the next interval, clear **Run the first backup now** before you finish.

After the first run, open **Coverage** and try restoring a file. Change folders or timing under
**Schedule → Setup → Edit Settings**. Use **Run Setup Again** to change storage or the repository password.

## Features

- **Schedule** runs backups periodically even when the window is closed. Adjust the interval, retention and monthly checks, or repair a missing job.
- **Overview** shows file processing progress, recovery test results and 30 or 90 days of backup history. The menu bar flags a late, incomplete or failed backup. [See what each icon means](#menu-bar-status).
- **Coverage** shows which folders are included and why others are skipped. Select an exclusion to highlight affected files or drop a file onto the checker to verify its path.
- **Snapshots and Restore** show what changed between backups. Search for deleted files, preview versions and restore into a new dated folder. [Check a file and recover it](#check-a-file-and-recover-it).
- **Storage** tracks uploads and stored size and projects the next 30 days. For B2, see estimated monthly cost and compare usage with the daily caps you enter.
- **Activity** lets you filter past backups, interruptions, checks, alerts and restores by date. Select **Unresolved** to see recurring tasks that still need attention.
- **Security** checks Full Disk Access, Keychain, notifications and B2 permissions. Review monthly checks, run a recovery test or complete the offline checklist.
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

`make install` calls `backup/install.sh`, which you can also run directly.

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

- **Backup scripts:** `backup/bin/restic-data*` in this repository, installed to `~/.local/bin` (described in Schedule)
- **Settings:** `~/.config/backup-monitor/config`, read by every script (through `restic-data-config`) and by the app. It holds the repository, host name, restic path, Keychain item names, schedule (`BACKUP_INTERVAL_MINUTES`, rendered into the backup job's plist), retention, monthly checks, watchdog limit and config mirror. `backup/examples/config` documents every key. Setup and Edit Settings change only the lines they own and keep the rest, comments included
- **Config mirror:** Optional (`MIRROR_DIR`). `restic-data-configs` copies the hidden files listed in `~/.config/backup-monitor/mirror-rules` into `MIRROR_DIR/home`, dropping the leading dot of each top-level name (`~/.zshrc` is `home/zshrc`). It never touches the names in `MIRROR_KEEP`
- **Restore test:** `restic-data-restore-test` restores a random sample each month and compares each file with the original, byte for byte. [How the sample is chosen](#scheduled-jobs)
- **Folders backed up:** `~/.config/backup-monitor/backup-paths`, read by the backup script and by Coverage: folders relative to home, or `.` for the whole home folder. Backups use `--group-by host`, so a changed list still finds the previous snapshot and skips unchanged files
- **What is skipped:** See [What is skipped](#what-is-skipped) below
- **Scheduled jobs:** `~/Library/LaunchAgents/com.simmeringc.restic-data-{backup,watchdog}.plist`
- **Logs the app reads:** `~/Library/Logs/restic-data/<scope>/` (`status.log`, `last-*`, `current-run.jsonl`)
- **Repository queries:** `restic-data <command> --json --no-lock`, which never blocks a running backup. Restores take restic's shared lock
- **Secrets:** Login Keychain, under the item names set in the settings. The app reads the B2 key only to ask B2 what the key may do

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
patterns in `~/.config/backup-monitor/excludes` (`backup/examples/excludes` is a starting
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

1. In **Coverage**, drop a file or folder onto **Check in Snapshot**. The tree shows what the
   settings include. The checker looks up the exact path in this Mac's latest snapshot. A folder
   match confirms the folder itself. Files inside it may have their own exclusions.
2. Choose **Reveal in Latest Snapshot** to browse or **Restore** to choose a destination.
   For a deleted file, open **Restore**, choose **Find in Snapshots** and search **All snapshots**.
   Results stop at 250 matches. Narrow the name to see fewer results.
3. Select a file and press Space for Quick Look (up to 50 MB). **Find Versions** groups files
   by modification time and size. Two files with the same values can have different contents.
   **Compare with Local File** checks free space before making a temporary copy. Choose **Stop**
   to cancel the transfer or comparison.
4. Review the file size and free space, then confirm the restore. Restic Pilot creates a new
   folder under Downloads by default. If that folder already exists, choose another one.
   The restore skips any file that appears there while it runs.

**Snapshots** and **Restore** share a Mac selector and a repository menu. **Open Local Repository**
asks for a restic folder and its password file for this session. Choose **Scheduled repository**
to switch back. Opening a second repository leaves the scheduled destination, health and cleanup
jobs alone. Only one repository is scheduled at a time.

In **Security**, choose **Run Recovery Test** to repeat the random sample test. The offline
checklist records your own confirmations on this Mac. Keep a copy of the
[disaster recovery steps](#disaster-recovery) somewhere you can reach if the Mac is lost.

The storage forecast uses the change since the oldest size sample in the last 30 days and
requires at least a week of history. It projects that daily rate forward 30 days. The B2 price
estimate covers storage at the projected size. The download estimate includes restores,
previews, comparisons and verification checks on this Mac. Restores from a local archive
are excluded when the log identifies the source. Check B2 for actual usage and charges.

### Menu bar status

| Icon | Meaning |
|---|---|
| No dot | Healthy: last backup succeeded |
| Blue dot | Backup running |
| Orange triangle | Warning |
| Yellow clock | Late |
| Red dot | Failing |
| Gray dot | No backups yet |

The orange triangle can mean unreadable or vanished files, a missing job or a repository
refresh problem. The clock appears after one and a half backup intervals (90 minutes by
default). A failed backup turns the dot red, as does a gap longer than the greater of two
intervals or the watchdog limit. An integrity check or restore test failure keeps the dot
red until that same check passes again.

Click the icon to see the destination, backup schedule and latest restore test.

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
- the watchdog finds no successful backup for `WATCHDOG_HOURS` (`No backup in N hours`), which
  also catches a backup job that stopped running

An alert is a notification, and an `ALERT` line in `status.log` that Activity shows. Files that
vanish while being read (a download finishing, an app saving) are normal. The backup counts as a
success and shows as a warning, with no alert.

Local alerts cannot tell you that a powered-off Mac has missed a backup. To use your own
external monitor, configure a missed check-in rule with the provider. In Keychain Access,
save its HTTPS check-in URL as a generic password with the service name shown in **Settings**.
Enable **Send check-ins** for that destination and confirm receipt with your provider.

This is off by default. After a clean backup the script sends an empty HTTPS GET request.
The provider sees the request time, URL and source IP address. The script sends no filenames,
logs or backup contents. Delivery failures appear in Activity. Turn off the toggle to stop.

### Scheduled jobs

| When | What runs |
| --- | --- |
| At login and every 60 minutes by default | Copy optional configuration files, then back up the selected folders. Set the interval with `BACKUP_INTERVAL_MINUTES`. |
| First successful backup each day | Apply retention and record storage size. By default, keep one snapshot per hour for seven days and one per day for 90 days. |
| First successful backup each month | Check a sample of stored data and test a restore when configured. |
| Every hour | A separate watchdog checks for missed backups even if the backup job stops. |

The restore test uses `RESTORE_TEST_DIR` (normally `~/.config`). If you selected folders
that leave out the default directory, the test samples those folders instead. It skips
Desktop, Documents and Downloads during that search because the comparison script may
lack access. A custom test directory always takes precedence.

Every requested file must match. Candidates must be readable, unchanged since the snapshot
and between 1 KB and 50 MB. An incomplete sample triggers a warning and leaves any previous
mismatch unresolved. The next successful backup on a later day retries the test.

Backup jobs run one at a time. Full restic output goes to
`~/Library/Logs/restic-data/<scope>/restic-YYYY-MM.log`. Logs older than about six months are deleted.

### File locations

- **Settings, folder list, skip rules:** `~/.config/backup-monitor/` (`config`, `backup-paths`, `excludes`, `mirror-rules`)
- **Scripts:** `~/.local/bin/restic-data*`
- **Jobs:** `~/Library/LaunchAgents/com.simmeringc.restic-data-{backup,watchdog}.plist`
- **Logs and state:** `~/Library/Logs/restic-data/<scope>/` (`status.log`, `restic-YYYY-MM.log`, `last-success`, `current-run.jsonl`)
- **Secrets:** Login keychain, under the item names in `config`
- **Files the installer replaced:** `~/Library/Application Support/Backup Monitor/replaced/`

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
- **Backup incomplete:** Check Activity for the unreadable files. If the error says `operation not permitted`, check Full Disk Access for restic. Add the path the installer printed (`/opt/homebrew/Cellar/restic/<version>/bin/restic`) in System Settings > Privacy & Security > Full Disk Access. A Homebrew upgrade installs a new path, which is why the app checks that restic is pinned (`brew pin restic`)
- **`SKIP previous run still going` for many hours:** A run is stuck or a lock is held. Look for a restic process. If there is none, run `restic-data unlock` and kick the job
- **`repository is already locked`:** Another active restic run (such as a restore or another Mac's backup) holds the lock. Stale locks left by an interrupted or offline run are cleared automatically (`restic unlock`, never `--remove-all`) before daily cleanup, monthly checks and when a backup hits exit 11. Daily cleanup waits up to 15 minutes and the monthly check waits up to 60 minutes for an active lock to clear. If a live lock is still held, the run fails with the lock details and the next run catches up
- **The icon has a yellow clock (late):** The Mac was asleep or off. The next run catches up. If it stays late, check that both jobs are loaded (Schedule)
- **Schedule says Older version, Missing or Not loaded:** Click Update or Repair, or run `backup/install.sh`
- **No alerts arrive:** Notifications for Restic Pilot are off in System Settings, or the app is not running. Security checks the permission
- **A backup fails with a quota or cap message:** The storage provider's daily cap is lower than the run needs. Raise it, or wait for the next day
- **Restore fails or stops partway:** Check the free space on the destination and the provider's download cap, then run the restore again. A retry goes to a new folder and downloads the files again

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
# swift test, then the installer and script tests (temporary folders only)
make test

# release app and drag-to-Applications disk image in dist/
make dmg
```

`make test` includes a full setup run against a throwaway local restic repository in a
temporary home folder. It installs the scripts there, runs a real backup and restore test, and
checks the results. The tests use temporary folders and a stand-in for launchd, so they write no
real settings and load no real job. A few read-only Keychain lookups (whether an item exists,
never its value) still run against your login keychain.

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

Steps 6 and 7 can also be done in the app instead of the terminal: install it (`make app`, or
from the disk image), and in setup choose **Connect to an existing repository**, enter the key
from step 5 and the repository password, and give the Mac the old host name so cleanup and the
restore test carry on with the same history. Setup saves both in Keychain, so the `security`
commands in step 5 can be skipped.

## Trademarks

Backblaze and B2 are trademarks of Backblaze, Inc. restic is an independent open source
project. Apple, Mac, macOS, iCloud and Keychain are trademarks of Apple Inc. Restic Pilot is
an independent project: it is not affiliated with, sponsored by or endorsed by Backblaze, the
restic project or Apple, and it uses those names only to say what it works with.
