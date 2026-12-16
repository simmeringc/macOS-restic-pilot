# Interface and UX contract

Restic Pilot uses restrained, native macOS 15+ SwiftUI and AppKit chrome. Every indicator and claim must be grounded in actual evidence — never overstate protection, freshness, or verification.

## Menu bar and Overview

- **Menu bar icon shapes (`MenuBarIcon`):** Every non-healthy state must remain distinguishable without relying on color alone:
  - Healthy: plain cloud (template).
  - Running: cloud with blue activity dot.
  - Warning: cloud with orange triangle.
  - Late: cloud with yellow clock.
  - Failing: cloud with red cross/X badge (distinct from running/unknown dots).
  - Unknown: cloud with gray hollow ring or neutral dot.
  - Expose descriptive hover tooltip (`toolTip`) matching the current health and phase.
- **Bounded error banners (`MenuPanel`, `MenuBarController`):** Long failure messages (such as S3/B2 URLs) must truncate cleanly to a compact summary with an expandable detail view or Activity link so the panel never overflows or pushes primary actions off-screen on shorter displays.
- **Running phases (`MenuPanel`, `OverviewView`):** Read `current-phase` while the backup job is running and display the real phase (`Mirroring configs`, `Checking files`, `Snapshot saved · Cleaning up`, `Snapshot saved · Compressing repository`, `Measuring storage`, `Checking repository integrity`, `Running restore test`) plus elapsed phase duration and last capture time.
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

- Nested configured roots (e.g., `Projects/Important`) must mark their ancestor navigation path and included descendants accurately.
- Directory enumeration failures must surface as unreadable rather than silently appearing empty.
- Excluded/Pending filters must preserve ancestor hierarchy so collapsed matches remain reachable.
- Selecting an exclusion rule must offer previous/next match navigation and reveal/scroll to matches.
- Surface an **Important exclusions** review callout for high-risk broad exclusions (such as `~/Library/Containers`).
- Make the 400k-entry exclusion count scan on-demand, cached with a timestamp, invalidated on rule edits, and mark truncated counts on affected rows.

## Snapshots and Restore

- **Actionable snapshots (`SnapshotsView`):** Every changed file row offers **Browse this snapshot**, **Restore this version**, and (for removed files) **Restore before deletion** (opening the parent snapshot automatically).
- **Stale cache visibility:** When a repository refresh fails while cached snapshots exist, show a non-blocking stale-data banner with timestamp and **Retry** above the retained table.
- **Persistent selection:** If a selected snapshot disappears after retention or refresh, keep an explicit unavailable notice rather than silently switching to the latest snapshot.
- **Root browsing:** Treat `/` as existing whenever listing succeeds (restic emits no node for `/`).
- **Search & versions:** Group multi-snapshot search results by path with first/last-seen dates and deleted-file priority; make Find Versions metadata grouping explicit and expandable to every matching snapshot; add a Recent Restores list, Deleted Items filter, path copy, and keyboard back/forward navigation.

## Storage

- Display actual configured `CHECK_SUBSET` and audited B2 lifecycle days (never hardcode `5%` or `90` days), and use repository-agnostic labels (`Stored in repository` vs. `Stored in B2` only when `isBackblaze`).
- Validate and clamp B2 daily cap inputs to finite, non-negative, overflow-safe bounds.
- Show both typical daily upload rate and significant outlier upload events alongside a forecast range, plus a **What drove storage growth?** attribution breakdown separating logical changed bytes from compressed repository additions.
- Cache chart hover aggregations so pointer movement never recomputes grouping or axis ranges.

## Activity

- Render a visible date-filter chip when filtered from Overview with one-click reset; never let a stale Overview date silently filter `Unresolved`.
- Route remediation buttons to the relevant incident target (e.g., Activity/Retry for network errors, Security for check/restore/FDA, Schedule for job/config issues).
- Offer a jump to the matching section of `restic-YYYY-MM.log`, full unreadable-file list inspection when multiple errors exist, and a redacted **Copy details** action.
- Track heartbeat delivery failures in `Unresolved`.

## Security and Setup

- Categorize every Security item explicitly as **Verified**, **Self-reported**, **Unverified**, or **Needs attention** with verification timestamp; invalidate audit cache on credential/settings edits. Never claim key non-deletion, FileVault, or full FDA unconditionally. Display incomplete restore tests as warnings consistently with Overview.
- In Setup, place Create vs. Connect on step 1, provide an explicit read-only **Recover an existing Mac** path that defers backup/retention until recovery completes, clearly distinguish reconnect vs. credential edit vs. password rotation, validate exclusion patterns and check subset bounds before saving, and tie "Backup finished" on reruns strictly to the current attempt.
