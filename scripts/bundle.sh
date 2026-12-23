#!/bin/zsh
# Build macOS Restic Pilot in release mode and assemble the app bundle at the given path. Used by
# build-app.sh (install on this Mac) and package.sh (a DMG to share). It does not sign.
#   scripts/bundle.sh <path/to/macOS Restic Pilot.app>
set -euo pipefail
cd "${0:A:h}/.."
APP=${1:?usage: scripts/bundle.sh <path/to/macOS Restic Pilot.app>}

swift build -c release --product BackupMonitor
BIN="$(swift build -c release --show-bin-path)/BackupMonitor"

mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/BackupMonitor"
cp Resources/Info.plist "$APP/Contents/Info.plist"
cp Resources/AppIcon.icns Resources/MenuBarCloud.pdf "$APP/Contents/Resources/"
# The backup scripts, launchd jobs and installer ship inside the app, so setup and Schedule can
# install, update and repair them. VERSION tells the installer which commit they came from.
rm -rf "$APP/Contents/Resources/backup"
cp -R backup "$APP/Contents/Resources/backup"
rm -rf "$APP/Contents/Resources/backup/tests"
git describe --always --dirty > "$APP/Contents/Resources/backup/VERSION" 2>/dev/null || print dev > "$APP/Contents/Resources/backup/VERSION"
