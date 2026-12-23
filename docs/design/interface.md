# Interface and UX contract

macOS Restic Pilot uses restrained, native macOS 15+ SwiftUI and AppKit chrome. Every indicator and claim must be grounded in actual evidence — never overstate protection, freshness, or verification.

## Menu bar and Overview

- **Menu bar icon shapes (`MenuBarIcon`):** Every non-healthy state must remain distinguishable without relying on color alone:
  - Healthy: plain cloud (template).
  - Running: cloud with blue activity dot.
  - Warning: cloud with orange triangle.
  - Late: cloud with yellow clock.
  - Failing: cloud with red cross/X badge (distinct from running/unknown marks).
  - Unknown: cloud with gray hollow ring.
  - Expose descriptive hover tooltip (`toolTip`) matching the current health and phase.
- **Menu bar panel contrast & `StatusCloud` (`MenuPanel`, `MenuBarController`, `Presentation`):** Render the menu bar panel on a solid adaptive `windowBackgroundColor` surface (preventing dark-window behind-window blur bleed-through and compositing lag) sized natively without an initial height bounce. Render `StatusCloud` as a solid health-tinted cloud with a crisp solid white upward arrow (matching `MenuBarCloud.pdf` geometry). Render secondary panel actions (**Back Up Now** / **View Activity**, **Restore Files…**) with a clear, high-contrast adaptive button surface inside the `.nonactivatingPanel` popover so enabled buttons never appear grayed out, dimming only when genuinely disabled.
- **Menus and Dock (`AppMenus`, `Notifier`):** Run as a menu bar app, and as a regular app with menus, a Dock icon and a place in `⌘Tab` while the main window is open. Opening the running app again from Spotlight or Finder shows that window. Every page is in **Go** (`⌘1`–`⌘8`, sidebar order) and Settings stays on `⌘,`. **Backup** holds **Back Up Now** (`⇧⌘B`), **Restore Files…** and **Show Backup History…** (`⌘Y`). Items that don't apply stay visible and disabled. Menus read `MenuState`, never the model directly, because SwiftUI does not refresh them from an `@Observable` model. A new page needs a place in `AppCommands.pages`.
- **Bounded error banners (`MenuPanel`, `MenuBarController`):** Long failure messages (such as S3/B2 URLs) must truncate cleanly to a compact summary with an expandable detail view or Activity link so the panel never overflows or pushes primary actions off-screen on shorter displays.
- **Running phases (`MenuPanel`, `OverviewView`):** Read `current-phase` while the backup job is running and display the real phase (`Mirroring configs`, `Exporting databases`, `Checking files`, `Snapshot saved · Cleaning up`, `Snapshot saved · Compressing repository`, `Measuring storage`, `Checking repository integrity`, `Running restore test`) plus elapsed phase duration and last capture time.
- **Scheduling clarity (`OverviewView`):** Never show `"Next backup · Never"` when scheduling is unavailable or pending; match `MenuPanel` terminology (`Unavailable`, `Pending`, `Update pending`).
- **Recovery age:** Show the latest successful snapshot short ID, capture time, and last confirmed repository refresh timestamp prominently.

## Coverage and Exclusions

Use four explicit plain-language states throughout Coverage (`BackupTree`, `RecoveryReadiness`):

| State | Meaning |
| --- | --- |
| **Verified in snapshot** | Exact path confirmed in a named snapshot. |
| **Included by settings** | Eligible under `backup-paths` and `excludes`, not yet individually verified in a snapshot. |
| **Changes pending** | Local modification is newer than the latest confirmed snapshot. |
| **Excluded or unverified** | Excluded by rule, inaccessible/unreadable, or repository unavailable. |

- Use a two-pane macOS layout congruent with **Snapshots** and **Restore**: Folder Tree on the left and a toggleable **Exclusions** inspector panel on the right, with a crisp header strip (latest snapshot freshness, interactive status filter pills, tactile drag-and-drop **Check in Snapshot** card, and a compact **Important exclusions** callout linking straight to the matching rule).
- Keep actionable tree badges (**Verified in snapshot**, **Changes pending**, **Excluded or unverified**, unreadable folders) visually prominent while rendering routine **Included by settings** rows in calm, low-noise secondary styling.
- Nested configured roots (e.g., `Projects/Important`) must mark their ancestor navigation path and included descendants accurately.
- Directory enumeration failures must surface as unreadable rather than silently appearing empty.
- Excluded/Pending filters must preserve ancestor hierarchy so collapsed matches remain reachable.
- Selecting an exclusion rule uses a clearly labeled **Highlight** toggle (no cryptic unlabeled icons), starts a cancellable focused search (with its own 100k-entry budget alongside the on-demand 400k breadth-first count, while keeping Coverage zero-scan on open), highlights matches side-by-side in the tree, and retries reveal/scroll until the virtualized row appears. When a rule has no highlightable matches (empty on disk, shadowed by a broader rule or `CACHEDIR.TAG`, negated by `!`, symlink/socket/spelling obstacle, scan-limited, or path unavailable), show a clear dismissible in-list banner explaining why. Clicking **Edit Rules…** opens **Settings** inline with **Skip rules** expanded (no pop-out editor sheet).
- Make the 400k-entry exclusion count scan on-demand, cached with a timestamp, invalidated on rule edits, and mark truncated counts on affected rows.

## Snapshots and Restore

- **Discoverable, non-duplicate controls & smooth scrolling (`RestoreView`, `SnapshotsView`, `MainWindow`):** Never render duplicate icons or clusters of unlabeled icon-only buttons for major recovery features. Keep the window titlebar toolbar minimal and stable; present **Find in Snapshots**, **Local Index**, **Recent Restores**, **Restore Queue**, and **Repository** with distinct icons and visible text labels in a calm, fixed-height Recovery Action Bar. Cache sorted/filtered table rows and file-type icons so hovering and scrolling stay smooth.

- **Actionable snapshots (`SnapshotsView`):** Every changed file row offers **Browse this snapshot**, **Restore this version**, and (for removed files) **Restore before deletion** (opening the parent snapshot automatically).
- **Stale cache visibility:** When a repository refresh fails while cached snapshots exist, show a non-blocking stale-data banner with timestamp and **Retry** above the retained table.
- **Persistent selection:** If a selected snapshot disappears after retention or refresh, keep an explicit unavailable notice rather than silently switching to the latest snapshot.
- **Root browsing:** Treat `/` as existing whenever listing succeeds (restic emits no node for `/`).
- **Search & versions:** Group multi-snapshot search results by path with first/last-seen dates and deleted-file priority; make Find Versions metadata grouping explicit and expandable to every matching snapshot; add a **Recent Restores** list, **Deleted Items** filter, path copy, and keyboard back/forward navigation (`Cmd+[` / `Cmd+]`).
- **Resumable Restore Queue:** Provide a durable queue sheet (`restore-queue.json`) for large or multi-item restores supporting pause, resume across app restarts, per-item progress and completion verification, Reveal in Finder, and guarded partial-folder cleanup on cancel.
- **Backup History & Local Index:** Expose **Show Backup History in macOS Restic Pilot** via macOS Services (`NSServices`) and `backup-monitor://history?path=...`, opening a private, disposable local SQLite index sheet with instant version/deleted-file lookup, Coverage link, **Reveal in Restore**, **Restore Version…**, and explicit **Sync Index**, **Rebuild Index**, and **Purge Index…** controls (clearly stating the cache is disposable and only the repository confirms restorability).

## Storage

- Populate storage size immediately from daily `stats-cache.json` (falling back to `status.log`) with last-measured timestamp and an explicit on-demand **Recalculate storage** action (zero automatic background `restic stats` polling).
- Display actual configured `CHECK_SUBSET` and audited B2 lifecycle days (never hardcode `5%` or `90` days), and use repository-agnostic labels (`Stored in repository` vs. `Stored in B2` only when `isBackblaze`).
- Validate and clamp B2 daily cap inputs to finite, non-negative, overflow-safe bounds.
- Show both typical daily upload rate and significant outlier upload events alongside a forecast range, plus an on-demand **What drove storage growth?** attribution breakdown separating logical changed bytes from compressed repository additions.
- Cache chart hover aggregations so pointer movement never recomputes grouping or axis ranges.

## Activity

- Render a visible date-filter chip when filtered from Overview with one-click reset; never let a stale Overview date silently filter `Unresolved`.
- Route remediation buttons to the relevant incident target (e.g., Activity/Retry for network errors, Security for check/restore/FDA, Schedule for job/config issues).
- Offer a jump to the matching section of `restic-YYYY-MM.log` (**Open in log**), full unreadable-file list inspection when multiple errors exist, and **Copy redacted details** (plus **Copy redacted log** in the log sheet).
- Track heartbeat delivery failures in `Unresolved` and `Problems`.

## Security, Setup, Schedule, and Settings

- **Security:** Categorize every Security item explicitly as **Verified**, **Self-reported**, **Unverified**, or **Needs attention** with verification timestamp; invalidate audit cache on credential/settings edits. Never claim key non-deletion, FileVault, or full FDA unconditionally. Display incomplete restore tests as warnings consistently with Overview. Provide repeatable on-demand **Disaster Recovery Drills** (**Run Sample Drill…** / **Choose Files for Drill…**) with SHA-256 byte-for-byte parity verification and dated drill history.
- **Setup:** Place Create vs. Connect vs. **Recover an existing Mac (read-only)** on step 1; keep recovery mode strictly read-only without loading scheduled jobs or running retention until the user enables backups afterward; clearly distinguish reconnect vs. credential edit vs. password rotation; validate exclusion patterns and `CHECK_SUBSET` bounds before saving; refuse silent fallback when existing settings files are unreadable; and tie "Backup finished" on reruns strictly to the current setup attempt.
- **Schedule:** Strictly operational — displays cached script/permission/job status (`Install`/`Update`/`Repair`, `Run Setup Again…`), read-only retention and compaction cadence (`PRUNE_INTERVAL_DAYS`), config mirror info, database export info (when `DATABASE_DIR` is set), the optional **Secondary local archive** section (**Configure…**, **Check Mount**, **Back Up to Local Archive Now**, **Dry Run**, **Browse Local Archive**), and logs. Do not place duplicate Settings links or backup-settings pop-out modals under Schedule.
- **Settings (single converged inline page):** Present **Settings** inline as a first-class sidebar destination inside `MainWindow` (also targeted by Activity's Settings link, Coverage's **Edit Rules…**, and `Cmd+,` when not in setup; zero pop-out windows or modal editor sheets). Hold all app and backup settings directly inline (**macOS Restic Pilot** startup, **Alerts**, **External monitoring**, **Repository**, **This Mac**, **Folders & Skip rules**, **Schedule**, **Cleanup / Compaction**, and **Monthly checks**) with a sticky **Save Changes** / **Revert** bar when backup settings have unsaved edits.
