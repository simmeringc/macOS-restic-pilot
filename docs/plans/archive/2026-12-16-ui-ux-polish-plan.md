# UI/UX polish & design-pattern convergence plan (`U1`)

> **Archived (Completed 2026-12-16):** All slices `U1A` (`9988f62`), `U1B` (`4fa94c5`), and `U1C` (`4417119`) passed fresh independent reviews (`PASS`), merged to `main` (`2da1291`), and passed `442` automated checks + release build. See [docs/plans/README.md](../README.md), [README.md](../../../README.md), and [interface.md](../../design/interface.md) for current living docs.

Linked tracker: [README.md](../README.md) · UI/UX rules: [interface.md](../../design/interface.md) · Architecture: [architecture.md](../../engineering/architecture.md)

This plan resolves four live UI/UX regressions and design inconsistencies identified during hands-on review of the `b3d2969` build: duplicate/unlabeled toolbar icons and scroll/hover jitter, muted menu bar pop-down controls and translucent cloud arrow cutout, cluttered Coverage hierarchy, and fragmented pop-out vs. sidebar Settings navigation.

## Global exit gate (every slice)

1. `make test` passes in the isolated worktree (and again on combined `main` after serial merge).
2. `swift build -c release --product BackupMonitor` compiles with zero errors and zero new warnings.
3. Zero live B2 calls, zero Keychain secret reads (`security find-generic-password -w`), zero writes to real `~/.config/backup-monitor/`, `~/Library/Logs/restic-data/`, `~/Library/LaunchAgents/`, or `~/Applications/Restic Pilot.app` during tests.
4. Clean secrets, personal-name, and private-path scan across `<base-sha>..<slice-head-sha>`.
5. Fresh-context independent review (`Gemini 4 Neon · high`) verdict `PASS` (`0` Blocker, `0` Major).

---

## Seam `U1` — UI/UX polish, clarity & design-pattern convergence

All 3 slices (`U1A`, `U1B`, `U1C`) have strictly disjoint file ownership and run in parallel isolated worktrees (`codex / gpt-6.3-astra · high`), integrated serially by Master.

### Slice `U1A` — Menu bar pop-down button contrast & `StatusCloud` white arrow

- **Owned files:**
  - `Sources/BackupMonitor/Presentation.swift`
  - `Sources/BackupMonitor/MenuPanel.swift`
  - `Sources/BackupMonitor/MenuBarController.swift`
  - `Tests/BackupMonitorTests/MenuBarPlacementTests.swift`
- **Out of bounds:** `MainWindow.swift`, `RestoreView.swift`, `BackupTree.swift`, `ScheduleView.swift`, `MonitorSettings.swift`, `docs/plans/README.md`.
- **Frozen requirements:**
  1. **Solid cloud with crisp white up-arrow (`StatusCloud` in `Presentation.swift`):** Replace the transparent cutout template rendering of `MenuBarCloud.pdf` in `StatusCloud` with two exact SwiftUI `Shape` layers matching `Resources/MenuBarCloud.pdf`'s `18×18` geometry (`CloudShape` filled with `health.tint` and `UpArrowShape` filled with `.white` on top) so the arrow inside the cloud is crisp solid white in both `MenuPanel` and `OverviewView` across light mode, dark mode, and translucent popovers. Keep `MenuBarIcon` (system menu bar icon) unchanged.
  2. **Clearly enabled secondary buttons in `MenuPanel`:** Replace the default `.bordered` styling on `Back Up Now` / `View Activity` and `Restore Files…` (which renders dark-gray and disabled-looking inside the `.nonactivatingPanel` popover over vibrant material) with a dedicated, clean native `MenuPanelSecondaryButtonStyle` using a high-contrast light/dark adaptive control surface (e.g., `Color(nsColor: .controlBackgroundColor)` / subtle hairline border, clear hover highlight, press feedback, comfortable `.controlSize(.large)` or `32pt` visual balance with `Open Restic Pilot`), dimming visibly ONLY when `@Environment(\.isEnabled)` is `false`.
  3. **Clean `MenuBarController` hygiene:** Avoid mutating `accessibilityDescription` on cached `MenuBarIcon` images returned from `MenuBarIcon.image(for:)` (rely on `button.setAccessibilityLabel(description)` and `button.toolTip = description`, or copy if needed).
  4. **Tests:** Add unit tests in `MenuBarPlacementTests.swift` verifying `StatusCloud` vector shape bounds/aspect ratio (non-empty cloud & arrow paths contained inside the cloud bounds) and `MenuBarController` tooltip/accessibility helpers.
- **Binary exit gate:** `swift test` and `make test` pass.

### Slice `U1B` — Converged inline Settings, labeled toolbars (zero duplicates) & smooth Restore perf

- **Owned files:**
  - `Sources/BackupMonitor/BackupMonitorApp.swift`
  - `Sources/BackupMonitor/MainWindow.swift`
  - `Sources/BackupMonitor/MonitorSettings.swift`
  - `Sources/BackupMonitor/ScheduleView.swift`
  - `Sources/BackupMonitor/Setup.swift`
  - `Sources/BackupMonitor/ActivityView.swift`
  - `Sources/BackupMonitor/RestoreView.swift`
  - `Sources/BackupMonitor/ArchiveBrowser.swift`
  - `Sources/BackupMonitor/SnapshotsView.swift`
  - `Sources/BackupMonitor/BackupModel.swift`
  - `Sources/BackupMonitor/Notifier.swift`
  - `Tests/BackupMonitorTests/NotifierTests.swift`
  - `Tests/BackupMonitorTests/RecoveryTests.swift`
- **Out of bounds:** `Presentation.swift`, `MenuPanel.swift`, `MenuBarController.swift`, `BackupTree.swift`, `RecoveryReadiness.swift`, `ExclusionList.swift`, `docs/plans/README.md`.
- **Frozen requirements:**
  1. **Converge Settings onto ONE inline design pattern:**
     - Add `case settings = "Settings"` (`symbol: "gear"`) to `SidebarItem` in `MainWindow.swift` under **System** so clicking **Settings** displays `MonitorSettings` inline inside the main window detail pane (removing `SettingsLink` from the sidebar).
     - Remove the stray `SettingsLink { Text("Open Settings…") }` from `ScheduleView.swift`.
     - Update `MonitorSettings.swift`: remove the fixed `.frame(width: 490, height: 570)` pop-out sizing, add `.navigationTitle("Settings")`, keep **Restic Pilot**, **Alerts**, and **External monitoring** sections in clean `.formStyle(.grouped)`, and add a concise **Backup configuration** section with an **Edit Backup Settings…** action (opening `SettingsEditor`) and a **View Schedule** shortcut so users looking in Settings for folders, schedule, retention, compaction, or exclusions find them in one click.
     - Update `BackupMonitorApp.swift` so macOS `Cmd+,` (`CommandGroup(replacing: .appSettings)`) opens/activates the `"main"` window and selects `SidebarItem.settings` (removing the competing floating `Settings` scene so there is strictly ONE Settings UX across sidebar, menu bar, and `Cmd+,`).
     - Update `ActivityView.swift` (`case .settings`) to route inline via `model.requestedSection = .settings` (no pop-out window).
     - In `Setup.swift`, clarify the backup configuration action label to **Edit Backup Settings…** (preserving `SettingsEditor` functionality).
     - In `ScheduleView.swift`, add a **Compaction** row in the **Retention** section showing the active `PRUNE_INTERVAL_DAYS` cadence (e.g., `daily`, `weekly`, or `every N days`).
  2. **Eliminate duplicate toolbar icons, label powerful features clearly, and stop hover/scroll shakiness:**
     - Add `var showingBackupHistory = false` on `BackupModel` so any recovery view can open `MainWindow`'s `BackupHistorySheet` cleanly.
     - Remove the duplicate global `Backup History` (`doc.text.magnifyingglass`) icon from `MainWindow`'s outer toolbar. Keep the window toolbar calm and explicitly labeled (`Back Up Now` with `.labelStyle(.titleAndIcon)`).
     - In `RestoreView.swift`: keep the window titlebar toolbar minimal and stable (`Back`, `Forward`, `Enclosing Folder` navigation + `HostPicker` + `SnapshotMenu` + `.searchable`). Place a clean, fixed-height, non-scrolling **Recovery Action Bar** directly above the `Table` (`.background(.bar)` + `Divider()`) with distinct icons AND visible plain-English text labels (`.labelStyle(.titleAndIcon)`):
       - **Find in Snapshots** (`magnifyingglass`)
       - **Local Index** (`cylinder.split.1x2` — opens `BackupHistorySheet`)
       - **Recent Restores** (`clock.badge.checkmark` — popover)
       - **Restore Queue** (`tray.and.arrow.down` — shows pending count pill when `> 0`, opens queue sheet)
       - Trailing: **ArchivePicker** (labeled `Repository` or archive name with `externaldrive` icon)
       Never render two identical icons anywhere on the same screen!
     - In `SnapshotsView.swift`: use a clean labeled **Local Index** button (`cylinder.split.1x2`, `.labelStyle(.titleAndIcon)`) alongside `HostPicker` and `RepositoryRefreshButton` so Local Index is also one click away from Snapshots without duplicating icons.
     - **Smooth Restore scrolling & hover performance:** Cache filtered/sorted `rows` in `RestoreView` (`@State` updated only when `loadedKey`, `listingNodes`, `search`, or `sortOrder` change — not recomputed on every body evaluation/hover/10-second `BackupModel` tick) and cache `NSWorkspace` file icons in a `@MainActor` cache keyed by `(isDirectory, extension)` instead of querying `NSWorkspace.shared.icon(for:)` inside every table row render!
  3. **Tests:** Update `NotifierTests.swift` to verify `.settings` routing (slug `"settings"`, `SidebarItem.allCases` round-trip) and add unit tests in `RecoveryTests.swift` for `RestoreView` row sorting/filtering helper & icon cache keying and `ScheduleView` compaction cadence description.
- **Binary exit gate:** `swift test`, `swift build -c release --product BackupMonitor`, and `make test` pass.

### Slice `U1C` — Coverage UI/UX overhaul (Two-Pane Tree + Exclusions Inspector)

- **Owned files:**
  - `Sources/BackupMonitor/BackupTree.swift`
  - `Sources/BackupMonitor/RecoveryReadiness.swift`
  - `Sources/BackupMonitor/ExclusionList.swift` (only if needed)
  - `Tests/BackupMonitorTests/CoverageTests.swift`
  - `Tests/BackupMonitorTests/ExclusionListTests.swift`
- **Out of bounds:** `MainWindow.swift`, `BackupModel.swift`, `RestoreView.swift`, `ScheduleView.swift`, `MonitorSettings.swift`, `Presentation.swift`, `MenuPanel.swift`, `docs/plans/README.md`.
- **Frozen requirements:**
  1. **Two-pane macOS layout congruent with Snapshots & Restore:**
     - Move the Exclusions panel out of the bottom of the folder `List` into a dedicated right-hand `.inspector(isPresented: $showingExclusions)` column (`inspectorColumnWidth(min: 280, ideal: 330, max: 420)`, open by default, toggleable via a clearly labeled toolbar button `Exclusions` with `line.3.horizontal.decrease.circle` / `.labelStyle(.titleAndIcon)`).
     - Selecting an exclusion rule on the right highlights matching folders in the left tree side-by-side and shows the `Previous match` / `Next match` / `Clear` bar above the tree with zero vertical hunting.
  2. **High-signal header, interactive filter chips & tactile dropzone:**
     - Above the folder tree (outside the scrolling rows, or in a crisp fixed header strip):
       - Latest snapshot freshness line (`Latest snapshot <id> · <time>`) + interactive clickable **status summary filter pills** (`All`, `Included (N)`, `Pending (N)`, `Excluded (N)`, plus `Verified (N)` when paths have been verified) replacing the faint gray summary text wall and unlabeled toolbar dropdown.
       - Proper tactile **Check in Snapshot** dropzone card (`CoverageCheck` in `RecoveryReadiness.swift`): rounded surface with subtle dashed border that highlights on drag-over (`isTargeted`), clear icon (`folder.badge.questionmark`), concise copy, **Choose File…** button, and clean inline verification badge with **Reveal in Latest Snapshot** / **Restore…** buttons.
       - Compact, scannable **Important exclusions** amber callout strip (concise summary of broad sandbox exclusions like `~/Library/Containers`, an **Inspect** button that opens the Exclusions inspector and selects/highlights the matching rule, and a disclosure/dismiss toggle so it never crowds the tree).
  3. **Calm visual hierarchy in the Folder Tree:**
     - Keep all four exact `interface.md` coverage state names (**Verified in snapshot**, **Included by settings**, **Changes pending**, **Excluded or unverified**), while giving actionable states higher visual prominence:
       - **Verified in snapshot:** crisp green badge capsule with checkmark icon.
       - **Changes pending:** crisp amber/orange badge capsule.
       - **Excluded or unverified:** clear muted pill/icon (unreadable folders clearly badged with warning triangle).
       - **Included by settings:** calm, low-noise muted secondary text (eliminating the loud repetitive blue text wall on every normal folder).
     - Add a row context menu on items with a local URL: **Check in Snapshot**, **Reveal in Finder**, **Copy Path**.
  4. **Clear, readable Exclusions Inspector (zero cryptic `⊙` icons):**
     - Header with **Exclusions** title, **Edit Rules…** button, **Count Excluded Items** / **Recount** button, last-counted timestamp, and unreadable/truncated notices.
     - Quick search filter inside the inspector for filtering exclusion groups by reason or pattern.
     - Each exclusion group displays a concise bold short title (`ExcludeRules.shortReason`), item count pill when counted, an unmistakable labeled **Highlight** / **Highlighting** pill button (with `scope` icon + text, replacing the cryptic `smallcircle.filled.circle` / `⊙` icon), and expandable full description + monospace pattern rows.
  5. **Tests:** Keep all existing `CoverageTests` and `ExclusionListTests` passing and add tests for top-level status filter counts, important-exclusion matching group lookup, and exclusion group search filtering.
- **Binary exit gate:** `swift test`, `swift build -c release --product BackupMonitor`, and `make test` pass.
