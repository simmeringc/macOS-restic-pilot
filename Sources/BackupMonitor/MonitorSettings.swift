import SwiftUI
import ServiceManagement

struct CheckInDestination: Equatable {
    let directory: URL
    let scope: String
    var service: String { "backup-monitor-ping-" + scope }
    var marker: URL { directory.appending(path: "enable-heartbeat-" + scope) }
    var enabled: Bool { (try? marker.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true }

    func setEnabled(_ value: Bool) throws {
        guard enabled != value else { return }
        if value {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try Data().write(to: marker, options: .withoutOverwriting)
        } else {
            try FileManager.default.removeItem(at: marker)
        }
    }
}

struct MonitorSettings: View {
    @Environment(BackupModel.self) private var model
    private var draft: BackupSettingsDraft { model.backupSettings }
    @State private var expandSkipRules = false
    private static let recommended = Setup.installer.flatMap {
        try? String(contentsOf: $0.deletingLastPathComponent().appending(path: "examples/excludes"), encoding: .utf8)
    } ?? ""
    @State private var openAtLogin = SMAppService.mainApp.status == .enabled
    @State private var loginError: String?
    private var destination: CheckInDestination {
        CheckInDestination(directory: Paths.configDir, scope: Paths.config.scope)
    }
    @State private var displayed: CheckInDestination?
    @State private var enabled = false
    @State private var error: String?
    @AppStorage("quietAlerts") private var quiet = false

    var body: some View {
        ScrollViewReader { proxy in
            form
                .onChange(of: model.expandSkipRules, initial: true) { _, requested in
                    guard requested else { return }
                    expandSkipRules = true
                    model.expandSkipRules = false
                }
                .task(id: expandSkipRules) {
                    guard expandSkipRules else { return }
                    await Task.yield()
                    if !Task.isCancelled { proxy.scrollTo(true, anchor: .top) }
                }
        }
        .navigationTitle("Settings")
        .safeAreaInset(edge: .bottom, spacing: 0) { saveBar }
        .onChange(of: model.refreshedAt, initial: true) {
            draft.reloadIfClean()
            if displayed != destination { refresh() }
        }
    }

    private var form: some View {
        Form {
            Section("macOS Restic Pilot") {
                Toggle("Open at login", isOn: Binding(
                    get: { openAtLogin },
                    set: { enabled in
                        do { enabled ? try SMAppService.mainApp.register() : try SMAppService.mainApp.unregister() }
                        catch { loginError = error.localizedDescription }
                        openAtLogin = SMAppService.mainApp.status == .enabled
                    }))
                if let loginError { Text(loginError).font(.caption).foregroundStyle(.red) }
            }
            Section("Alerts") {
                Toggle("Deliver notifications without sound", isOn: $quiet)
                Link("Notification settings", destination: URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension")!)
            }
            Section("External monitoring") {
                Text("After a clean backup, send an empty HTTPS request to your monitor. Your provider sees the time and IP address. Set up missed check-in alerts with them.")
                Text("Save the HTTPS check-in URL in Keychain under this service name, then enable check-ins.").foregroundStyle(.secondary)
                if let displayed {
                    HStack {
                        Text(displayed.service).font(.caption.monospaced()).textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                        Button("Copy") {
                            guard displayed == destination else { refresh(); return }
                            copyToPasteboard(displayed.service)
                        }.help("Copy Keychain service name")
                    }
                    Toggle("Send check-ins", isOn: Binding(get: { enabled }, set: { value in
                        guard displayed == destination else { refresh(); return }
                        do {
                            try displayed.setEnabled(value)
                            error = nil
                        } catch { self.error = error.localizedDescription }
                        enabled = displayed.enabled
                    }))
                }
                if let error { Text(error).foregroundStyle(.red) }
                Text("Failed check-ins appear in Activity under **Unresolved** and **Problems**.").foregroundStyle(.secondary)
            }
            if draft.config.found {
                backupSections
                    .disabled(draft.saving || draft.loadProblem != nil)
            }
        }
        .formStyle(.grouped)
    }

    @ViewBuilder private var backupSections: some View {
        @Bindable var draft = draft
        Section {
            LabeledContent("Storage", value: draft.config.destination)
            LabeledContent("restic location") {
                Text(draft.config.repository).font(.callout.monospaced()).textSelection(.enabled).lineLimit(1).truncationMode(.middle)
            }
            Button("Change Storage or Password…") {
                guard !draft.saving, !model.settingsBusy else { return }
                model.setupActive = true
            }
            .buttonStyle(.link)
            .disabled(draft.saving || model.settingsBusy)
        } header: {
            Text("Repository")
        } footer: {
            SectionNote("Moving to other storage or a new password runs setup again, which tests the connection before anything is saved.")
        }
        HostFields(answers: $draft.answers)
        if draft.answers.host != draft.original.host {
            Section {
                Label("Snapshots made under \(draft.original.host) stay in the repository, but cleanup and the restore test will only look at snapshots named \(draft.answers.host).",
                      systemImage: "exclamationmark.triangle.fill")
                    .symbolRenderingMode(.multicolor).fixedSize(horizontal: false, vertical: true)
            }
        }
        if draft.loadProblem == nil {
            FolderFields(answers: $draft.answers, home: Paths.home, recommended: Self.recommended, expandSkipRules: expandSkipRules)
                .id(expandSkipRules)
        }
        ScheduleFields(answers: $draft.answers)
        Section {
            LabeledContent("Compact repository") {
                Stepper(value: $draft.pruneIntervalDays, in: 1...90) {
                    Text(draft.pruneIntervalDays == 1 ? "Daily" : "Every \(draft.pruneIntervalDays) days").monospacedDigit()
                }
            }
        } header: {
            Text("Cleanup")
        } footer: {
            SectionNote("Retention removes old snapshots daily. Compaction reclaims the space they used on this schedule.")
        }
        Section {
            TextField("Data check", text: $draft.answers.checkSubset, prompt: Text("5%"))
            Stepper(value: $draft.restoreFiles, in: 1...100) {
                LabeledContent("Restore test", value: "\(draft.restoreFiles) random file\(draft.restoreFiles == 1 ? "" : "s")")
            }
        } header: {
            Text("Monthly checks")
        } footer: {
            SectionNote("Once a month restic downloads this share of the backup and verifies it, then restores a few files and compares them with the originals. Downloads can cost money, so keep the share small.")
        }
    }

    @ViewBuilder private var saveBar: some View {
        let problems = draft.showProblems ? draft.problems : []
        let dirty = draft.hasUnsavedChanges
        if dirty || draft.saving || draft.loadProblem != nil || draft.failure != nil || !problems.isEmpty {
            VStack(spacing: 0) {
                Divider()
                HStack(spacing: 12) {
                    if draft.saving {
                        ProgressView().controlSize(.small)
                        Text("Saving and updating the jobs…").foregroundStyle(.secondary)
                    } else if let message = draft.loadProblem ?? draft.failure ?? problems.first {
                        Label(message, systemImage: "exclamationmark.triangle")
                            .foregroundStyle(.orange).lineLimit(3).help(message).textSelection(.enabled)
                    } else {
                        Text(model.settingsBusy ? Setup.busyMessage : "Changes apply from the next backup.")
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                    Button("Revert") { draft.revert() }
                        .disabled(draft.saving)
                    Button("Save Changes") {
                        Task {
                            await draft.save(model: model)
                            refresh()
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(!dirty || draft.saving || model.settingsBusy || draft.loadProblem != nil)
                }
                .padding(.horizontal, 16).padding(.vertical, 12)
            }
            .background(.bar)
        }
    }

    private func refresh() {
        let current = destination
        displayed = current
        enabled = current.enabled
        error = nil
    }
}
