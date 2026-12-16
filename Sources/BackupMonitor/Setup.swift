import AppKit
import SwiftUI

extension BackupModel {
    var settingsBusy: Bool { isBackingUp || startingBackup || recoveryRunning || restoreJob != nil }
}

/// The installer that ships inside the app (Contents/Resources/backup/install.sh) and what it
/// reports. The app runs the same script a terminal would, so there is one way to install.
enum Setup {
    struct Item: Identifiable, Hashable, Sendable {
        let kind: String, name: String, state: String, detail: String
        var id: String { kind + "/" + name }
        /// States that need the installer (or the settings) to be fixed.
        var needsAttention: Bool { ["missing", "outdated", "edited", "permissions", "not-loaded", "pending", "example", "invalid"].contains(state) }

        var stateText: String {
            switch state {
            case "missing": "Missing"
            case "outdated": "Older version"
            case "permissions": "Wrong permissions"
            case "edited": "Edited by hand"
            case "not-loaded": "Not loaded"
            case "pending": "Reload pending"
            case "example": "Still the example"
            case "invalid": "Does not load"
            default: state
            }
        }
    }

    enum Summary: String, Sendable {
        case installed, outdated, notInstalled = "not-installed", needsConfig = "needs-config", unknown
    }

    struct Report: Sendable {
        var items: [Item] = []
        var summary: Summary = .unknown
        var version = "unknown"
        var installedVersion = "none"
        var recoveryOnly = false
        var reloadPending: Bool { items.contains { $0.kind == "job" && $0.state == "pending" } }
        var unscheduled: Bool {
            let jobs = items.filter { $0.kind == "job" }
            return items.contains { $0.kind == "script" && $0.name == "restic-data" && $0.state != "missing" }
                && jobs.count == 2 && jobs.allSatisfy { $0.state == "not-loaded" }
        }
    }

    static let busyMessage = "Wait for the backup or restore to finish before changing settings."
    static let pendingMessage = "The new schedule is not active yet. After the backup finishes, choose Update in Schedule."

    /// A deferred reload can exit successfully while launchd keeps the previous schedule.
    static func reloadDeferred(_ output: String) -> Bool {
        output.split(separator: "\n").contains { $0.split(whereSeparator: \.isWhitespace).first == "waiting" }
    }

    /// The bundled installer, or nil outside an app bundle (swift run, tests).
    static var installer: URL? {
        guard let url = Bundle.main.resourceURL?.appending(path: "backup/install.sh"),
              FileManager.default.isExecutableFile(atPath: url.path(percentEncoded: false)) else { return nil }
        return url
    }

    /// `install.sh status --porcelain`: kind, name, state, detail per line.
    static func parse(_ output: String) -> Report {
        var report = Report()
        for line in output.split(separator: "\n") {
            let fields = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
            guard fields.count >= 3 else { continue }
            let detail = fields.count > 3 ? fields[3] : ""
            switch fields[0] {
            case "summary": report.summary = Summary(rawValue: fields[2]) ?? .unknown
            case "version": report.version = fields[2]; report.installedVersion = detail
            default: report.items.append(Item(kind: fields[0], name: fields[1], state: fields[2], detail: detail))
            }
        }
        return report
    }

    static func status() async -> Report? {
        guard let installer else { return nil }
        let result = await Shell.run(installer.path(percentEncoded: false), ["status", "--porcelain"])
        var report = parse(result.output)
        if let config = try? String(contentsOf: Paths.configFile, encoding: .utf8) {
            report.recoveryOnly = recoveryOnly(config)
        }
        return report
    }

    static func recoveryOnly(_ config: String) -> Bool {
        BackupConfig.parse(config, home: "")["RECOVERY_ONLY"] == "yes"
    }

    /// --no-load alone leaves RunAtLoad plists in LaunchAgents for the next login.
    /// Stage the installer's output and expose only settings, scripts and its preservation
    /// directory. launchd never sees a job until a separate scheduled setup completes.
    static func runInstaller(_ installer: URL, arguments: [String], home: URL, recovery: Bool) async throws -> Shell.Result {
        let homePath = home.path
        let env = ["HOME": homePath, "BACKUP_MONITOR_CONFIG_DIR": ""]
        let path = installer.path(percentEncoded: false)
        guard recovery else { return await Shell.run(path, arguments, environment: env) }
        let fm = FileManager.default
        let stage = fm.temporaryDirectory.appending(path: "recovery-\(UUID().uuidString)")
        try fm.createDirectory(at: stage, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: stage) }
        let target = stage.appending(path: String(homePath.dropFirst()))
        for folder in [".config/backup-monitor", ".local/bin", "Library/Application Support/Backup Monitor"] {
            let link = target.appending(path: folder)
            let destination = home.appending(path: folder)
            try fm.createDirectory(at: destination, withIntermediateDirectories: true)
            try fm.createDirectory(at: link.deletingLastPathComponent(), withIntermediateDirectories: true)
            try fm.createSymbolicLink(at: link, withDestinationURL: destination)
        }
        return await Shell.run(path, arguments + ["--destdir", stage.path], environment: env)
    }

    /// Edit Settings and repair must preserve recovery mode, even outside the wizard.
    static func install(toolsOnly: Bool = false) async -> Shell.Result? {
        guard let installer else { return nil }
        do {
            let config = try String(contentsOf: Paths.configFile, encoding: .utf8)
            let recovery = toolsOnly || recoveryOnly(config)
            return try await runInstaller(installer, arguments: recovery ? ["install", "--no-load"] : ["install"],
                                          home: Paths.home, recovery: recovery)
        } catch {
            return Shell.Result(status: -1, output: "", errorOutput: error.localizedDescription)
        }
    }
}

/// Schedule's first section: whether the scripts and jobs match this version of the app, and the
/// button that installs, updates or repairs them.
struct SetupSection: View {
    @Environment(BackupModel.self) private var model
    @State private var report: Setup.Report?
    @State private var running = false
    @State private var output: String?
    @State private var showOutput = false
    @State private var editing = false
    @State private var confirmScheduling = false
    @State private var failure: String?

    var body: some View {
        Section {
            if Setup.installer == nil {
                Text("The installer ships inside the app bundle. Build the app with scripts/build-app.sh, or run backup/install.sh from the repository.")
                    .foregroundStyle(.secondary)
            } else if let report {
                LabeledContent("Scripts and jobs") {
                    if report.unscheduled {
                        Label(report.recoveryOnly ? "Recovery only · Backups and cleanup are off" : "Scheduled jobs are not loaded",
                              systemImage: "pause.circle")
                    } else if report.reloadPending {
                        Label("Schedule update pending", systemImage: "clock").foregroundStyle(.orange)
                    } else {
                        summaryLabel(report.summary)
                    }
                }
                ForEach(report.items.filter { $0.needsAttention && !(report.recoveryOnly && report.unscheduled && ["job", "plist"].contains($0.kind)) }) { item in
                    LabeledContent {
                        Text(item.stateText).foregroundStyle(.orange)
                    } label: {
                        Text(item.name).font(.callout.monospaced())
                        Text(item.detail)
                    }
                }
                LabeledContent("Version", value: report.installedVersion == report.version
                               ? report.version : "\(report.version) in this app, \(report.installedVersion) installed")
                HStack(spacing: 12) {
                    Group {
                        if report.summary == .needsConfig {
                            Button("Set Up…") { model.setupActive = true }
                        } else if report.unscheduled {
                            Button("Enable Scheduled Backups…") { confirmScheduling = true }
                            if report.recoveryOnly {
                                Button("Repair Tools") { Task { await install(toolsOnly: true) } }
                            }
                        } else {
                            Button("Edit Backup Settings…") { editing = true }.disabled(!Paths.config.found)
                            Button(actionTitle(report.summary)) { Task { await install() } }
                        }
                        Button("Run Setup Again…") { model.setupActive = true }
                    }
                    .disabled(running || model.settingsBusy)
                    Button("Open Settings Folder") { openSettings() }
                    if running { ProgressView().controlSize(.small) }
                }
                .buttonStyle(.link)
                if let failure {
                    Label(failure, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                } else if report.reloadPending {
                    Text(Setup.pendingMessage).foregroundStyle(.secondary)
                } else if model.settingsBusy && !running {
                    Text(Setup.busyMessage).foregroundStyle(.secondary)
                }
                if let output {
                    DisclosureGroup("Installer output", isExpanded: $showOutput) {
                        ScrollView([.vertical, .horizontal]) {
                            Text(output).font(.caption.monospaced()).textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading).padding(8)
                        }
                        .frame(height: 220)
                        .background(.background.secondary, in: .rect(cornerRadius: 6))
                    }
                }
            } else {
                HStack { ProgressView().controlSize(.small); Text("Checking…").foregroundStyle(.secondary) }
            }
        } header: {
            Text("Setup")
        } footer: {
            Text(report?.unscheduled == true
                 ? "After recovery, choose Enable Scheduled Backups and connect to the existing repository. Review the folders and retention periods before starting backups and automatic cleanup."
                 : "Use Edit Backup Settings to change folders, exclusions, timing, retention and compaction. Run Setup Again tests storage and credentials without rotating the repository password. Install, Update and Repair install scripts and load scheduled jobs. To remove them, run install.sh uninstall from the app’s Resources/backup folder.")
                .font(.caption).foregroundStyle(.secondary)
                .multilineTextAlignment(.leading)
                .frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
        }
        .task { report = await Setup.status() }
        .confirmationDialog("Ready to enable backups and cleanup?", isPresented: $confirmScheduling) {
            Button("Review Backup Settings") { model.setupActive = true }
        } message: {
            Text("Finish restoring first. Choose Connect in setup, then review the Mac name, folders and retention. Set Up starts scheduled backups and can remove older snapshots.")
        }
        .sheet(isPresented: $editing, onDismiss: { failure = nil; Task { report = await Setup.status() } }) {
            SettingsEditor().environment(model)
        }
    }

    private func install(toolsOnly: Bool = false) async {
        guard !running, !model.settingsBusy else { return }
        running = true
        defer { running = false }
        failure = nil
        output = nil
        do {
            let lock = try SettingsLock.acquire(home: Paths.home)
            defer { lock.release() }
            guard let result = await Setup.install(toolsOnly: toolsOnly) else {
                failure = "The installer is missing. Reinstall Restic Pilot to update the jobs."
                return
            }
            output = (result.output + result.errorOutput).trimmingCharacters(in: .whitespacesAndNewlines)
            showOutput = result.status != 0
            if result.status != 0 {
                failure = "The installer stopped. Check the output below and try again."
            } else if Setup.reloadDeferred(result.output) {
                failure = Setup.pendingMessage
            }
        } catch {
            failure = error.localizedDescription
        }
        report = await Setup.status()
        await model.refresh()
    }

    private func openSettings() {
        let config = Paths.configFile
        if FileManager.default.fileExists(atPath: config.path(percentEncoded: false)) {
            NSWorkspace.shared.activateFileViewerSelecting([config])
        } else {
            NSWorkspace.shared.open(Paths.configDir.deletingLastPathComponent())
        }
    }

    private func actionTitle(_ summary: Setup.Summary) -> String {
        switch summary {
        case .notInstalled: "Install"
        case .outdated: "Update"
        case .needsConfig: "Create Settings"
        case .installed, .unknown: "Repair"
        }
    }

    @ViewBuilder private func summaryLabel(_ summary: Setup.Summary) -> some View {
        switch summary {
        case .installed:
            Label("Installed and current", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
        case .outdated:
            Label("Differ from this version", systemImage: "arrow.triangle.2.circlepath").foregroundStyle(.orange)
        case .notInstalled:
            Label("Not installed", systemImage: "xmark.circle.fill").foregroundStyle(.red)
        case .needsConfig:
            Label("Settings need filling in", systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
        case .unknown:
            Label("Unknown", systemImage: "questionmark.circle").foregroundStyle(.secondary)
        }
    }
}
