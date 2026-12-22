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

    nonisolated static func compactionCadence(days: Int) -> String {
        switch days {
        case 1: "daily"
        case 7: "weekly"
        default: "every \(days) days"
        }
    }

    struct MirrorInfo: Sendable { let files: Int; let updated: Date?; let brewEntries: Int }

    var body: some View {
        Form {
            SetupSection()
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
                LabeledContent("Compaction", value: Self.compactionCadence(days: Paths.config.pruneIntervalDays))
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
            if let folder = Paths.config.databaseDirectory {
                let latest = model.runs.first { $0.kind == .databases }
                let saved = model.runs.first { $0.kind == .databases && $0.outcome == .ok }
                Section("Database export") {
                    LabeledContent("Location") {
                        Button("Show in Finder") {
                            NSWorkspace.shared.activateFileViewerSelecting([URL(filePath: folder, directoryHint: .isDirectory)])
                        }
                        .buttonStyle(.link)
                    }
                    LabeledContent("Databases", value: saved?.count.map { $0.formatted() } ?? "—")
                    LabeledContent("Updated", value: Format.relative(saved?.date))
                    if let latest, latest.outcome == .fail {
                        LabeledContent("Last attempt", value: latest.summary)
                    }
                }
            }
            SecondaryArchiveSection()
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

private struct SecondaryArchiveSection: View {
    @Environment(BackupModel.self) private var model
    @State private var runner = SecondaryArchiveRunner()
    @State private var configuring = false

    private var running: Bool { runner.busy || runner.externalRun }
    private var ready: Bool { !running && runner.mount == .available && runner.initialized }

    @ViewBuilder private var status: some View {
        if running {
            Label("Running", systemImage: "arrow.triangle.2.circlepath")
        } else {
            switch runner.mount {
            case .notConfigured:
                Text(runner.config.repository.isEmpty ? "Not configured" : "Disabled")
            case .available:
                if runner.initialized {
                    Label("Ready", systemImage: "externaldrive.fill")
                } else {
                    Label("Initialize in Configure", systemImage: "externaldrive.badge.plus")
                }
            case .disconnected:
                Label("Drive disconnected", systemImage: "externaldrive.badge.xmark")
            case .invalid(let problem):
                Label(problem, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
            }
        }
    }

    var body: some View {
        Section {
            LabeledContent { status } label: {
                Text("Local archive")
                if !runner.config.repository.isEmpty {
                    Text(runner.config.repository).font(.caption).foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.middle).help(runner.config.repository)
                }
            }
            if runner.config.enabled {
                LabeledContent("Last successful backup", value: Format.relative(runner.history.lastSuccess))
                    .help(Format.clock(runner.history.lastSuccess))
                if let event = runner.history.latest {
                    LabeledContent("Last event", value: "\(event.outcome.rawValue)  \(event.detail)")
                        .font(.caption).help(Format.clock(event.date))
                }
            }
            HStack {
                Button("Configure…") { configuring = true }.disabled(running)
                Button("Check Mount") { Task { await runner.checkMount(manual: true) } }
                    .disabled(running || !runner.config.enabled)
            }
            if runner.config.enabled {
                HStack {
                    Button("Back Up to Local Archive Now") { Task { await runner.execute(.backup) } }
                    Button("Dry Run") { Task { await runner.execute(.dryRun) } }
                }.disabled(!ready)
                Button("Browse Local Archive") { Task { await runner.browse(in: model) } }
                    .disabled(!ready || model.restoreJob != nil)
            }
            if let issue = runner.problem {
                Label(issue, systemImage: "exclamationmark.triangle").foregroundStyle(.orange).textSelection(.enabled)
            } else if let message = runner.message {
                Text(message).foregroundStyle(.secondary)
            }
        } header: {
            Text("Secondary local archive")
        } footer: {
            Text("Create encrypted snapshots on demand. Scheduled backups and cleanup only apply to the primary repository.")
                .font(.caption).foregroundStyle(.secondary)
        }
        .task(id: model.refreshedAt) {
            if !configuring { await runner.checkMount() }
        }
        .sheet(isPresented: $configuring) { SecondaryArchiveEditor(runner: runner) }
    }
}

private struct SecondaryArchiveEditor: View {
    @Environment(\.dismiss) private var dismiss
    let runner: SecondaryArchiveRunner
    @State private var draft: SecondaryArchiveConfig
    @State private var error: String?

    init(runner: SecondaryArchiveRunner) {
        self.runner = runner
        _draft = State(initialValue: runner.config)
    }

    private func picker(_ title: String, _ path: Binding<String>, folder: Bool = true) -> some View {
        HStack {
            Text(title).fixedSize()
            TextField(title, text: path).labelsHidden().textFieldStyle(.roundedBorder)
                .help(path.wrappedValue)
            Button("Choose…") {
                let panel = NSOpenPanel()
                panel.canChooseDirectories = folder
                panel.canChooseFiles = !folder
                panel.canCreateDirectories = folder
                panel.message = title
                if panel.runModal() == .OK, let url = panel.url { path.wrappedValue = url.path }
            }.fixedSize().accessibilityLabel("Choose \(title)")
        }
    }

    private func generatePassword() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "secondary-password"
        panel.message = "Save a new password file outside the archive. Existing files will be kept."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try draft.generatePassword(at: url)
            draft.passwordFile = url.path
            error = nil
        } catch { self.error = error.localizedDescription }
    }

    private func save(initialize: Bool) {
        error = nil
        Task {
            do {
                try await runner.save(draft)
                if initialize {
                    await runner.execute(.initialize)
                    if let problem = runner.problem {
                        error = "Settings saved. \(problem)"
                        return
                    }
                }
                dismiss()
            } catch { self.error = error.localizedDescription }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Secondary local archive").font(.title2.bold())
            Form {
                Section {
                    Toggle("Enable local archive", isOn: $draft.enabled)
                    picker("Repository folder", $draft.repository)
                    picker("Mount path (optional)", $draft.mountPath)
                    TextField("Host name", text: $draft.host)
                } footer: {
                    Text("Leave the mount path blank to check the volume or the enclosing folder automatically.")
                }
                Section {
                    picker("Password file", $draft.passwordFile, folder: false)
                    Button("Generate Password File…") { generatePassword() }
                    if draft.passwordFile.isEmpty {
                        TextField("Keychain service", text: $draft.keychainRepoPassword)
                    }
                } footer: {
                    Text("Use an existing password file for recovery. Generate one only for a new archive and keep a separate offline copy. Keychain alone supports backup but cannot open the archive in Restore.")
                }
            }.formStyle(.grouped)
            if let error {
                Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.orange).textSelection(.enabled)
            }
            HStack {
                if runner.config.enabled {
                    Button("Disable") {
                        draft = runner.config
                        draft.enabled = false
                        save(initialize: false)
                    }
                }
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save & Initialize Repository") { save(initialize: true) }
                    .disabled(!draft.enabled || draft.repository.isEmpty ||
                              (runner.initialized && runner.config.repository == draft.repository))
                Button("Save") { save(initialize: false) }.keyboardShortcut(.defaultAction)
                    .disabled(draft.repository.isEmpty)
            }
        }
        .padding(20)
        .frame(width: 570, height: 550)
        .disabled(runner.busy)
        .interactiveDismissDisabled(runner.busy)
    }
}
