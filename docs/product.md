# macOS Restic Pilot product brief

macOS Restic Pilot is a native macOS 15+ backup and recovery application built on `restic` and Backblaze B2 (or any restic-compatible repository). It gives a Mac owner private, encrypted, versioned backup and recovery without relying on Dropbox or Google Drive.

## Name and logo

- **This project is macOS Restic Pilot**, with the silver icon. Use the full name in titles, the first mention on a page, the GitHub description and releases. "Restic Pilot" is fine after that.
- **The installed app is still called Restic Pilot.** Its menus, file name and saved settings use that name, so instructions about the app use it too.
- **The blue cloud logo belongs to the planned Restic Pilot for Mac and Windows.** Its files stay in `docs/images/` as `restic-pilot-wordmark-light.svg` and `restic-pilot-wordmark-dark.svg`.

## Core user promise

At any moment, Restic Pilot must let the owner answer three questions honestly and fast:

1. **Is this particular file protected?** — Clear distinction between verified snapshot presence, configured inclusion, pending local changes, and exclusions or unreadable paths.
2. **How recent is the copy I can recover?** — Accurate capture timestamps, honest running phases (backup vs. cleanup vs. storage check vs. integrity check), and zero false green status when a refresh or check failed.
3. **Can I recover it if this Mac disappears today?** — Fast file/version/deleted-file browsing, safe non-overwriting restores, resumable large transfers, protected replacement-Mac recovery onboarding, repeatable disaster-recovery drills, and optional secondary encrypted local archive support.

## Non-goals

- Real-time multi-user cloud folder sync or collaborative file editing.
- Replacing `restic`'s on-disk encrypted repository format with a proprietary format.
- Bundling third-party telemetry, accounts, or hosted servers.
