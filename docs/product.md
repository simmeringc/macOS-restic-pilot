# macOS Restic Pilot product brief

macOS Restic Pilot is a native macOS 15+ backup and recovery application built on `restic` and Backblaze B2 (or any restic-compatible repository). It gives a Mac owner private, encrypted, versioned backup and recovery without relying on Dropbox or Google Drive.

## Name and logo

This project and its app are **macOS Restic Pilot**, with the silver icon. Always use the full name: Restic Pilot, with the white `rp` on near-black, is a separate app for Mac and Windows, and both can be installed at once.

Settings, logs, scheduled jobs and the app's identity keep their original `backup-monitor` and `restic-data` names, so renaming the app never disturbs a working backup. Another app must not reuse them.

## Core user promise

At any moment, macOS Restic Pilot must let the owner answer three questions honestly and fast:

1. **Is this particular file protected?** — Clear distinction between verified snapshot presence, configured inclusion, pending local changes, and exclusions or unreadable paths.
2. **How recent is the copy I can recover?** — Accurate capture timestamps, honest running phases (backup vs. cleanup vs. storage check vs. integrity check), and zero false green status when a refresh or check failed.
3. **Can I recover it if this Mac disappears today?** — Fast file/version/deleted-file browsing, safe non-overwriting restores, resumable large transfers, protected replacement-Mac recovery onboarding, repeatable disaster-recovery drills, and optional secondary encrypted local archive support.

## Non-goals

- Real-time multi-user cloud folder sync or collaborative file editing.
- Replacing `restic`'s on-disk encrypted repository format with a proprietary format.
- Bundling third-party telemetry, accounts, or hosted servers.
