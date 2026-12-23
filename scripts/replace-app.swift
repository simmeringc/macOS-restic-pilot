import AppKit
import Darwin

// Used only by build-app.sh, after it has verified the staged signature.
guard CommandLine.arguments.count == 3 else { exit(64) }
let target = URL(fileURLWithPath: CommandLine.arguments[1])
let staged = URL(fileURLWithPath: CommandLine.arguments[2])
let files = FileManager.default
if !files.fileExists(atPath: target.path) {
    try files.moveItem(at: staged, to: target)
    exit(0)
}

let original = target.appendingPathComponent("Contents")
let replacement = staged.appendingPathComponent("Contents")
let volumes = try [original, replacement].map { try files.attributesOfFileSystem(forPath: $0.path)[.systemNumber] as? NSNumber }
guard let first = volumes[0], first == volumes[1] else {
    fputs("The app and staging folder must be on the same volume.\n", stderr)
    exit(1)
}

// Quit only the installed copy. Never kill a test build or another user's app.
for app in NSRunningApplication.runningApplications(withBundleIdentifier: "com.simmeringc.backup-monitor")
    where app.bundleURL?.resolvingSymlinksInPath().path == target.resolvingSymlinksInPath().path {
    // A restore and a recovery test are children of this app. Scheduled jobs
    // belong to launchd and are independent of it.
    let children = Process()
    children.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
    children.arguments = ["-P", String(app.processIdentifier), "."]
    children.standardOutput = FileHandle.nullDevice
    try children.run()
    children.waitUntilExit()
    guard children.terminationStatus == 1 else {
        fputs("macOS Restic Pilot has work in progress. Wait for it to finish, then retry.\n", stderr)
        exit(1)
    }
    guard app.terminate() else { exit(1) }
    let deadline = Date.now.addingTimeInterval(10)
    while !app.isTerminated && Date.now < deadline {
        RunLoop.current.run(until: Date.now.addingTimeInterval(0.1))
    }
    guard app.isTerminated else {
        fputs("macOS Restic Pilot is still running. The app was not replaced.\n", stderr)
        exit(1)
    }
    try Data().write(to: staged.deletingLastPathComponent().appendingPathComponent("was-running"))
}

guard renamex_np(original.path, replacement.path, UInt32(RENAME_SWAP)) == 0 else {
    perror("Cannot exchange app contents")
    exit(1)
}
