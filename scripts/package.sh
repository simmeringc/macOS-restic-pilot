#!/bin/zsh
# Build a release copy of macOS Restic Pilot and a drag-to-Applications disk image in dist/.
#   scripts/package.sh
# The app is signed ad hoc: it runs on the Mac that built it, and on another Mac after the user
# allows it in System Settings > Privacy & Security. docs/releasing.md explains how to sign it
# with a Developer ID and notarize it instead.
set -euo pipefail
cd "${0:A:h}/.."

VERSION=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' Resources/Info.plist)
DIST=dist
STAGE=$(mktemp -d "${TMPDIR:-/tmp}/backup-monitor-dmg.XXXXXX")
trap 'rm -rf -- "$STAGE"' EXIT
APP="$STAGE/macOS Restic Pilot.app"
DMG="$DIST/macOS-Restic-Pilot-$VERSION.dmg"

scripts/bundle.sh "$APP"
codesign --force --sign - --timestamp=none "$APP"
codesign --verify --strict "$APP"

# The disk image: the app and a link to Applications, so installing is one drag.
ln -s /Applications "$STAGE/Applications"
mkdir -p "$DIST"
rm -f "$DMG"
hdiutil create -quiet -volname "macOS Restic Pilot" -srcfolder "$STAGE" -fs HFS+ -format UDZO -ov "$DMG"
hdiutil verify -quiet "$DMG"
rm -rf "$DIST/macOS Restic Pilot.app"
ditto "$APP" "$DIST/macOS Restic Pilot.app"

print -r -- "app: $DIST/macOS Restic Pilot.app"
print -r -- "dmg: $DMG ($(du -h "$DMG" | cut -f1 | tr -d ' '), signed ad hoc, not notarized)"
