import AppKit
import SwiftUI

/// One file a job depends on: a script in ~/.local/bin, a launchd plist or a settings file,
/// described in plain words.
struct BackupScript: Identifiable, Sendable {
    let name: String
    /// Relative to home, e.g. ".local/bin/restic-data-backup".
    let relativePath: String
    let summary: String
    /// When it runs inside its job: launchd starts the backup job on the schedule in the settings
    /// (hourly by default) and the watchdog hourly; the backup script itself runs
    /// the daily and monthly tasks on the first run that finds them due.
    let cadence: String
    /// The status.log event this file's work records, used for "Last activity".
    let activity: @Sendable (RunRecord) -> Bool
    var id: String { relativePath }
    var url: URL { Paths.home.appending(path: relativePath) }
    /// The copy the config mirror keeps, which the backup carries to B2; nil when the mirror is off.
    var mirrorURL: URL? { Paths.configMirror.map { Paths.mirrorURL(forHomeRelative: relativePath, in: $0) } }

    private static func script(_ name: String, _ cadence: String, _ summary: String,
                               activity: @escaping @Sendable (RunRecord) -> Bool = { _ in false }) -> BackupScript {
        BackupScript(name: name, relativePath: ".local/bin/\(name)", summary: summary, cadence: cadence, activity: activity)
    }

    private static func setting(_ name: String, _ summary: String) -> BackupScript {
        BackupScript(name: name, relativePath: ".config/backup-monitor/\(name)", summary: summary,
                     cadence: "Read by every run", activity: { _ in false })
    }

    private static func plist(_ label: String, _ cadence: String, _ summary: String) -> BackupScript {
        BackupScript(name: "\(label).plist", relativePath: "Library/LaunchAgents/\(label).plist", summary: summary,
                     cadence: cadence, activity: { _ in false })
    }

    static let wrapper = script("restic-data", "Every restic call",
        "Runs restic against the repository in the settings. Reads the backup password and storage key from Keychain, so nothing secret is in a file. Every script and this app go through it.")
    static let loader = script("restic-data-config", "Every script",
        "Loads the settings for every other script. Run it in a terminal to print the settings in effect; it never prints a secret.")
    static let settings = setting("config", "The settings: repository, host name, restic, Keychain item names, retention, the monthly checks, the watchdog limit, the config mirror and the database export. Read by every script and by this app.")
    static let notify = script("restic-data-notify", "When something fails",
        "Records an alert in status.log and shows it as a macOS Restic Pilot notification, or a plain macOS notification if the app is missing.",
        activity: { $0.kind == .alert })

    /// The backup job, in the order it runs things.
    static var backupJob: [BackupScript] { [
        plist(Paths.backupJob, Paths.config.schedule.capitalizedFirst, "Tells launchd to run restic-data-backup \(Paths.config.schedule) and at login."),
        script("restic-data-backup", Paths.config.schedule.capitalizedFirst,
               "Mirrors config files (when the config mirror is on), exports databases once a day (when that is on) and backs up the folders in backup-paths (or the whole home folder), skipping what the excludes file lists. On the first run of the day it also removes old snapshots and records the repository size; on the first run of the month it runs the data check and the restore test. Writes every result to status.log.",
               activity: { $0.kind == .backup && $0.outcome != .start }),
        setting("backup-paths", "The folders the backup includes, one per line; \".\" is the whole home folder. Coverage reads it too."),
        setting("excludes", "What the backup skips, in restic's pattern format, each block headed by the reason Coverage shows. Folders marked with CACHEDIR.TAG by their build tool are skipped as well."),
        script("restic-data-configs", Paths.config.schedule.capitalizedFirst,
               "Before each backup, when the config mirror is on: copies the config files mirror-rules lists into the mirror folder so the backup carries them, and writes a Brewfile.",
               activity: { $0.kind == .configs }),
        script("restic-data-databases", "Daily",
               "Before the first backup of the day, when DATABASE_DIR is set: exports every PostgreSQL database on this Mac into that folder, reads each export back, and keeps the previous one if anything fails.",
               activity: { $0.kind == .databases }),
        setting("mirror-rules", "What the config mirror copies: one rsync rule per line, \"+\" to copy and \"-\" to leave out."),
        script("restic-data-restore-test", "Monthly",
               "On the first run of the month, after the data check: restores a few random unchanged files from the restore test folder and compares them byte for byte with the originals.",
               activity: { $0.kind == .restoreTest }),
        settings,
        loader,
        wrapper,
        notify,
    ] }

    static let watchdogJob: [BackupScript] = [
        plist(Paths.watchdogJob, "Every hour", "Tells launchd to run restic-data-watchdog every hour."),
        script("restic-data-watchdog", "Every hour",
               "Alerts when no backup has succeeded for the watchdog limit in the settings. Stays quiet while a backup or check is still running, unless it has run for over 12 hours.",
               activity: { $0.kind == .watchdog }),
        settings,
        loader,
        notify,
    ]

    static let byHand: [BackupScript] = [
        script("restic-data-status", "By hand",
               "Prints a one-screen status in a terminal: last success, whether a run is going, recent log lines and snapshots."),
    ]

    static var all: [BackupScript] {
        var seen = Set<String>()
        return (backupJob + watchdogJob + byHand).filter { seen.insert($0.id).inserted }
    }
}

/// What the app knows about each file on disk, read off the main thread.
struct ScriptFile: Sendable {
    let modified: Date?
    let lines: Int
    let source: String
    let executable: Bool
    /// Whether the config mirror holds the same bytes; nil when the mirror is off.
    let mirrored: Bool?
}

/// Follow symlinks just as the content read does. Include the inode and change time
/// so atomic replacements, mode changes and copies preserving mtime invalidate the cache.
struct FileStamp: Equatable, Sendable {
    let url: URL
    let modified: Date
    let size: off_t
    let inode: ino_t
    let changeSeconds: time_t
    let changeNanoseconds: Int
    let executable: Bool

    init?(_ url: URL) {
        let path = url.path(percentEncoded: false)
        var info = stat()
        guard stat(path, &info) == 0 else { return nil }
        self.url = url
        modified = Date(timeIntervalSince1970: Double(info.st_mtimespec.tv_sec) + Double(info.st_mtimespec.tv_nsec) / 1e9)
        size = info.st_size
        inode = info.st_ino
        changeSeconds = info.st_ctimespec.tv_sec
        changeNanoseconds = info.st_ctimespec.tv_nsec
        executable = FileManager.default.isExecutableFile(atPath: path)
    }
}

/// Owned by the Schedule view. Keep the previous pair of bytes for each row so
/// changing just one side never requires opening the other file.
actor ScriptFileCache {
    private struct Entry {
        let original: FileStamp
        let mirror: FileStamp?
        let enabled: Bool
        let data: Data
        let copy: Data?
        let file: ScriptFile
    }
    private var entries: [String: Entry] = [:]
    private(set) var contentReads = 0

    private func read(_ stamp: FileStamp) -> Data? {
        contentReads += 1
        return try? Data(contentsOf: stamp.url)
    }

    func readAll(_ scripts: [BackupScript], home: URL, mirror: URL?) -> [String: ScriptFile] {
        var result: [String: ScriptFile] = [:]
        for script in scripts {
            let id = script.relativePath
            guard let original = FileStamp(home.appending(path: id)) else {
                entries[id] = nil
                continue
            }
            let mirrored = mirror.flatMap { FileStamp(Paths.mirrorURL(forHomeRelative: id, in: $0)) }
            let old = entries[id]
            if let old, old.original == original, old.mirror == mirrored, old.enabled == (mirror != nil) {
                result[id] = old.file
                continue
            }
            guard let data = old?.original == original ? old?.data : read(original) else {
                entries[id] = nil
                continue
            }
            let copy = old?.mirror == mirrored ? old?.copy : mirrored.flatMap(read)
            let source = String(decoding: data, as: UTF8.self)
            let file = ScriptFile(
                modified: original.modified,
                lines: source.split(separator: "\n", omittingEmptySubsequences: false).count,
                source: source,
                executable: !id.hasPrefix(".local/bin/") || original.executable,
                mirrored: mirror == nil ? nil : copy == data)
            // Retry a transient read error even if metadata does not change.
            entries[id] = mirrored != nil && copy == nil ? nil : Entry(
                original: original, mirror: mirrored, enabled: mirror != nil, data: data, copy: copy, file: file)
            result[id] = file
        }
        return result
    }
}

/// The files behind one job, shown when its row is expanded.
struct JobFiles: View {
    @Environment(BackupModel.self) private var model
    let scripts: [BackupScript]
    let files: [String: ScriptFile]

    var body: some View {
        ForEach(scripts) { script in
            ScriptRow(script: script, file: files[script.id], lastActivity: model.runs.first(where: script.activity))
        }
    }
}

/// A job's summary line; a short count of its files sits beside the status.
struct FilesBadge: View {
    let scripts: [BackupScript]
    let files: [String: ScriptFile]

    /// Missing or not executable: the job will fail.
    private var broken: Int { scripts.filter { files[$0.id].map { !$0.executable } ?? true }.count }
    /// Edited since the config mirror last ran: fine, backed up with the next run.
    private var pending: Int { scripts.filter { files[$0.id].map { $0.executable && $0.mirrored == false } ?? false }.count }
    private var count: String { "\(scripts.count) file\(scripts.count == 1 ? "" : "s")" }

    var body: some View {
        if broken > 0 {
            Text("\(count) · \(broken) missing or not executable").foregroundStyle(.orange)
        } else if pending > 0 {
            Text("\(count) · \(pending) changed since the last backup").foregroundStyle(.secondary)
        } else {
            Text("\(count), " + (Paths.configMirror == nil ? "all in place" : "all backed up")).foregroundStyle(.secondary)
        }
    }
}

private struct ScriptRow: View {
    let script: BackupScript
    let file: ScriptFile?
    let lastActivity: RunRecord?
    @State private var showSource = false

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .firstTextBaseline) {
                Image(systemName: script.relativePath.hasSuffix(".plist") ? "clock"
                      : script.relativePath.hasPrefix(".config/") ? "doc.text" : "terminal")
                    .foregroundStyle(.secondary).frame(width: 16)
                Text(script.name).font(.callout.monospaced().weight(.medium))
                Text(script.cadence)
                    .font(.caption2.weight(.medium))
                    .padding(.horizontal, 6).padding(.vertical, 2)
                    .background(.quaternary.opacity(0.7), in: .capsule)
                Spacer()
                status
            }
            VStack(alignment: .leading, spacing: 4) {
                Text(script.summary).font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Text(details).font(.caption).foregroundStyle(.tertiary).lineLimit(1)
                HStack(spacing: 14) {
                    Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([script.url]) }
                    Button(showSource ? "Hide Source" : "View Source") { showSource.toggle() }
                        .disabled(file == nil)
                }
                .buttonStyle(.link)
                .font(.caption)
                if showSource, let file {
                    ScrollView([.vertical, .horizontal]) {
                        Text(file.source)
                            .font(.caption.monospaced())
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(8)
                    }
                    .frame(height: 300)
                    .background(.background.secondary, in: .rect(cornerRadius: 6))
                }
            }
            .padding(.leading, 24)
        }
        .padding(.vertical, 3)
    }

    private var details: String {
        var parts: [String] = []
        if let lastActivity { parts.append("Last activity \(Format.relative(lastActivity.date).lowercased()): \(lastActivity.summary)") }
        if let file { parts.append("changed \(Format.relative(file.modified).lowercased()), \(file.lines) lines") }
        return parts.joined(separator: " · ")
    }

    @ViewBuilder private var status: some View {
        Group {
            if file == nil {
                Label("Missing", systemImage: "xmark.circle.fill").foregroundStyle(.red)
            } else if file?.executable == false {
                Label("Not executable", systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            } else if file?.mirrored == false {
                Label("Changed since the last backup", systemImage: "clock.arrow.circlepath").foregroundStyle(.secondary)
                    .help("The config mirror copies it before the next backup.")
            } else if file?.mirrored == nil {
                Label("In place", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
            } else {
                Label("Backed up", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
            }
        }
        .font(.caption)
    }
}
