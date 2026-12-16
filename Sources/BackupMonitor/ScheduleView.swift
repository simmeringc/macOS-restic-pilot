import AppKit
import ServiceManagement
import SwiftUI

/// The moving parts: setup, launchd jobs, what gets backed up, retention, and the config mirror.
struct ScheduleView: View {
    @Environment(BackupModel.self) private var model
    @State private var scriptCache = ScriptFileCache()
    @State private var mirrorCache = MirrorCache()
    @State private var mirror: MirrorInfo?
    @State private var files: [String: ScriptFile] = [:]
    @State private var expanded: Set<String>

    /// `expanded` opens job rows at start; the screenshot renderer uses it.
    init(expanded: Set<String> = []) { _expanded = State(initialValue: expanded) }

    private func isOpen(_ id: String) -> Binding<Bool> {
        Binding(get: { expanded.contains(id) },
                set: { open in if open { expanded.insert(id) } else { expanded.remove(id) } })
    }

    struct MirrorInfo: Sendable { let files: Int; let updated: Date?; let brewEntries: Int }

    var body: some View {
        Form {
            SetupSection()
            SettingsLink { Text("Open Settings…") }
            Section {
                DisclosureGroup(isExpanded: isOpen("backup")) {
                    JobFiles(scripts: BackupScript.backupJob, files: files)
                } label: {
                    JobRow(title: "Backup", detail: model.schedulePending
                           ? "The new schedule is waiting to load. Choose Update after the current backup finishes."
                           : "Configured to run \(Paths.config.schedule) and at login, with daily cleanup and monthly checks and restore tests.",
                           label: Paths.backupJob, state: model.backupJob, scripts: BackupScript.backupJob, files: files)
                }
                DisclosureGroup(isExpanded: isOpen("watchdog")) {
                    JobFiles(scripts: BackupScript.watchdogJob, files: files)
                } label: {
                    JobRow(title: "Watchdog", detail: "Alerts when no backup has succeeded for \(Paths.config.watchdogHours) hour\(Paths.config.watchdogHours == 1 ? "" : "s")",
                           label: Paths.watchdogJob, state: model.watchdogJob, scripts: BackupScript.watchdogJob, files: files)
                }
                DisclosureGroup(isExpanded: isOpen("hand")) {
                    JobFiles(scripts: BackupScript.byHand, files: files)
                } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Run by hand")
                        Text("Terminal tools no job runs").font(.caption).foregroundStyle(.secondary)
                        FilesBadge(scripts: BackupScript.byHand, files: files).font(.caption)
                    }
                }
            } header: {
                Text("Jobs and scripts")
            } footer: {
                Text("Open a job to see its launchd plist, the scripts it runs (in ~/.local/bin) and the settings it reads (in ~/.config/backup-monitor)." + (Paths.configMirror == nil ? "" : " \"Backed up\" means the config mirror holds the same file, ready for the next backup."))
                    .font(.caption).foregroundStyle(.secondary)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Section("Retention") {
                LabeledContent("One per hour", value: "kept \(BackupConfig.describe(Paths.config.keepHourly))")
                LabeledContent("One a day", value: "kept \(BackupConfig.describe(Paths.config.keepDaily))")
                LabeledContent("After that", value: "hidden in B2 for the bucket's lifecycle period, then deleted")
                LabeledContent("Data check", value: "monthly, \(Paths.config.checkSubset) re-downloaded")
                LabeledContent("Restore test", value: "monthly, \(Paths.config.restoreTestFiles) random files compared")
            }
            if let mirrorURL = Paths.configMirror {
                Section("Config mirror") {
                    LabeledContent("Location") {
                        Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([mirrorURL]) }
                            .buttonStyle(.link)
                    }
                    LabeledContent("Files", value: mirror.map { $0.files.formatted() } ?? "—")
                    LabeledContent("Updated", value: Format.relative(mirror?.updated))
                    LabeledContent("Brewfile entries", value: mirror.map { "\($0.brewEntries)" } ?? "—")
                }
            }
            Section("Logs") {
                Button("Open log folder") { NSWorkspace.shared.open(Paths.logDir) }.buttonStyle(.link)
            }
        }
        .formStyle(.grouped)
        .task(id: model.refreshedAt) {
            let directory = Paths.configMirror
            let scope = Paths.config.scope
            let lastMirror = model.runs.first { $0.kind == .configs }
            let updated = await scriptCache.readAll(BackupScript.all, home: Paths.home, mirror: directory)
            guard !Task.isCancelled else { return }
            files = updated
            let info = await mirrorCache.readMirror(directory, scope: scope, lastMirror: lastMirror)
            guard !Task.isCancelled else { return }
            mirror = info
        }
        .navigationTitle("Schedule")
    }

    actor MirrorCache {
        private struct Key: Equatable {
            let scope: String
            let directory: URL
            let root: FileStamp?
            let home: FileStamp?
            let brewfile: FileStamp?
            // A nested sync can preserve directory mtimes. Refresh once on its result.
            let lastMirror: RunRecord?
        }
        private var cached: (Key, MirrorInfo)?
        private(set) var scans = 0

        func readMirror(_ directory: URL?, scope: String, lastMirror: RunRecord?) -> MirrorInfo? {
            guard let directory else { cached = nil; return nil }
            let home = directory.appending(path: "home")
            let brewfile = directory.appending(path: "Brewfile")
            let key = Key(scope: scope, directory: directory, root: FileStamp(directory), home: FileStamp(home),
                          brewfile: FileStamp(brewfile), lastMirror: lastMirror)
            if let cached, cached.0 == key { return cached.1 }
            scans += 1
            var count = 0
            let walker = FileManager.default.enumerator(at: home, includingPropertiesForKeys: [.isRegularFileKey])
            while let url = walker?.nextObject() as? URL {
                if (try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true { count += 1 }
            }
            let entries = ((try? String(contentsOf: brewfile, encoding: .utf8)) ?? "")
                .split(separator: "\n").filter { !$0.hasPrefix("#") && !$0.isEmpty }.count
            let info = MirrorInfo(files: count, updated: key.brewfile?.modified, brewEntries: entries)
            cached = (key, info)
            return info
        }
    }
}

private struct JobRow: View {
    let title: String
    let detail: String
    let label: String
    let state: JobState
    let scripts: [BackupScript]
    let files: [String: ScriptFile]

    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                Text(detail).font(.caption).foregroundStyle(.secondary)
                FilesBadge(scripts: scripts, files: files).font(.caption)
            }
            Spacer()
            VStack(alignment: .trailing, spacing: 2) {
                if !state.loaded {
                    Label("Not loaded", systemImage: "xmark.circle.fill").foregroundStyle(.red)
                } else if state.running {
                    Label("Running", systemImage: "arrow.triangle.2.circlepath").foregroundStyle(.blue)
                } else if label == Paths.backupJob, state.lastExit == 3 {
                    Label("Last backup incomplete", systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                } else if let exit = state.lastExit, exit != 0 {
                    Label("Last run failed (\(exit))", systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                } else {
                    Label("Scheduled", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                }
                Text("\(state.runs) runs since login").font(.caption).foregroundStyle(.secondary)
            }
        }
        .help(label)
    }
}
