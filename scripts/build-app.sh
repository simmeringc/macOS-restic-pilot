#!/bin/zsh
# Build macOS Restic Pilot and install it as ~/Applications/macOS Restic Pilot.app.
#   scripts/build-app.sh          build, install, relaunch
#   scripts/build-app.sh --no-run build and install only
set -euo pipefail
cd "${0:A:h}/.."

APP="$HOME/Applications/macOS Restic Pilot.app"
ID=com.simmeringc.backup-monitor
bundle_id() { /usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$1/Contents/Info.plist" 2>/dev/null; }
if [[ -L "$APP" || ( -e "$APP" && "$(bundle_id "$APP")" != "$ID" ) ]]; then
  echo "Cannot replace an unrecognized app at $APP" >&2
  exit 1
fi
# This app's earlier names. The rename keeps its bundle identity and signing certificate, so its
# permissions carry over. An app with the same name and another identity, such as the Restic Pilot
# for Mac and Windows, is a different app and is left alone.
LEGACY=
for name in "Restic Pilot" "Backup Monitor"; do
  candidate="$HOME/Applications/$name.app"
  [[ -d "$candidate" && ! -L "$candidate" && "$(bundle_id "$candidate")" == "$ID" ]] || continue
  if [[ -n "$LEGACY" || -d "$APP" ]]; then
    echo "More than one copy of this app is installed in ~/Applications. Keep one before rebuilding." >&2
    exit 1
  fi
  LEGACY=$candidate
done

# Stage the entire replacement on the same volume. Keep the previous Contents
# outside a .app so Spotlight and login items see only one copy of the app.
mkdir -p "$HOME/Applications"
ROOT="$HOME/Library/Application Support/Backup Monitor/replaced"
mkdir -p "$ROOT"
STAGE=$(mktemp -d "$ROOT/app.XXXXXX")
NEW="$STAGE/macOS Restic Pilot.app"
scripts/bundle.sh "$NEW"
# Sign with the local certificate when it is in the keychain: macOS ties privacy permissions
# (Downloads access, notifications) to the signer, so they survive rebuilds. The certificate is
# self-signed and need not be trusted; it is found by name and used by its hash. Without it,
# sign ad hoc, and macOS may ask for permissions again after each build.
IDENTITY=$(security find-identity -p codesigning 2>/dev/null \
  | awk -F'"' '/"Backup Monitor Local Signing"/ { split($1, f, " "); print f[2]; exit }')
codesign --force --sign "${IDENTITY:--}" "$NEW" >/dev/null
codesign --verify --strict "$NEW"
swiftc scripts/replace-app.swift -o "$STAGE/replace-app"

reopen_previous() {
  if [[ -e "$STAGE/was-running" ]] && codesign --verify --strict "$previous"; then
    open "$previous"
  fi
}

# Exchange the Contents directories in one filesystem operation. A build,
# packaging or signing failure above cannot quit or modify the installed app.
previous="$APP"
[[ ! -d "$LEGACY" ]] || previous="$LEGACY"
had_app=0
[[ ! -d "$previous" ]] || had_app=1
if ! "$STAGE/replace-app" "$previous" "$NEW"; then
  reopen_previous
  exit 1
fi
if [[ "$previous" != "$APP" ]]; then
  mv -n "$previous" "$APP"
  [[ ! -e "$previous" ]] || exit 1
fi
if ! codesign --verify --strict "$APP" || { [[ "${1:-}" != "--no-run" ]] && ! open "$APP"; }; then
  if (( had_app )); then
    "$STAGE/replace-app" "$APP" "$NEW"
    [[ "$previous" == "$APP" ]] || mv -n "$APP" "$previous"
    echo "Update failed. Restored $previous." >&2
    reopen_previous
  fi
  exit 1
fi
if (( had_app )); then
  mv "$NEW/Contents" "$STAGE/Contents"
  rmdir "$NEW"
  echo "previous contents: $STAGE/Contents"
fi
rm -f "$STAGE/replace-app" "$STAGE/was-running"
if (( ! had_app )); then rmdir "$STAGE"; fi
lsregister=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
[[ "$previous" == "$APP" ]] || "$lsregister" -u "$previous" 2>/dev/null || true
"$lsregister" -f "$APP"
if [[ -n "$IDENTITY" ]]; then signer="Backup Monitor Local Signing"; else signer="ad hoc"; fi
echo "installed: $APP (signed: $signer)"
