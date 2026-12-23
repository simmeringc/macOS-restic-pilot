# Releasing

`make dmg` (or `scripts/package.sh`) builds a release copy of the app and a disk image:

```
dist/macOS Restic Pilot.app
dist/macOS-Restic-Pilot-<version>.dmg
```

The version comes from `CFBundleShortVersionString` in `Resources/Info.plist`. Raise it, and
`CFBundleVersion`, before each release.

The disk image opens to the app and a link to Applications, so installing is one drag. The
app inside carries the backup scripts, the launchd jobs and the installer, so a new Mac needs
nothing else: on first launch the setup window installs them.

## Signing today: ad hoc

The app is signed ad hoc (`codesign --sign -`). That is enough to run it on the Mac that built
it. On any other Mac, Gatekeeper blocks the first launch because the app is not from an
identified developer. To open it there:

1. Drag macOS Restic Pilot to Applications and open it. macOS says it cannot verify the developer.
2. Open System Settings > Privacy & Security, scroll to Security, and click Open Anyway.
3. Confirm with Touch ID or your password.

macOS remembers the choice for that copy of the app.

## Signing and notarizing for everyone

A Developer ID signature plus Apple's notarization lets the app open on any Mac with no
warning. It needs a paid Apple Developer account.

### One-time setup

1. In the Apple Developer portal, create a **Developer ID Application** certificate and install
   it in your login keychain. Check that it is there:

   ```sh
   security find-identity -p codesigning -v
   ```

2. Create an app-specific password for your Apple ID at appleid.apple.com, then store the
   notarization credentials in Keychain under a profile name:

   ```sh
   xcrun notarytool store-credentials backup-monitor \
     --apple-id you@example.com --team-id TEAMID1234
   ```

### Each release

The steps below replace the ad hoc signature in `scripts/package.sh`. Notarization requires the
hardened runtime (`--options runtime`) and a secure timestamp.

```sh
IDENTITY="Developer ID Application: Your Name (TEAMID1234)"
APP="dist/macOS Restic Pilot.app"
DMG="dist/macOS-Restic-Pilot-<version>.dmg"

# Sign the app, then build the disk image from the signed app, then sign the image.
codesign --force --options runtime --timestamp --sign "$IDENTITY" "$APP"
codesign --verify --strict --verbose=2 "$APP"
# (rebuild the DMG from "$APP" the way package.sh does)
codesign --force --timestamp --sign "$IDENTITY" "$DMG"

# Send the image to Apple and wait for the result (usually a few minutes).
xcrun notarytool submit "$DMG" --keychain-profile backup-monitor --wait

# Attach the ticket so the image verifies offline, then check what Gatekeeper will decide.
xcrun stapler staple "$DMG"
spctl --assess --type open --context context:primary-signature --verbose "$DMG"
```

If `notarytool` reports `Invalid`, read the log it points to:

```sh
xcrun notarytool log <submission-id> --keychain-profile backup-monitor
```

The usual causes are a missing `--options runtime`, a missing `--timestamp`, or a file inside the
bundle that was not signed.

### What stays the same

The backup scripts the app installs run under launchd, outside the app, and are not affected by
the app's signature. restic still needs Full Disk Access on each Mac; setup walks through it.
