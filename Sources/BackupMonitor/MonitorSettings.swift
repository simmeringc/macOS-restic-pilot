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
    @State private var editing = false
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
        Form {
            Section("Restic Pilot") {
                Toggle("Open at login", isOn: Binding(
                    get: { openAtLogin },
                    set: { enabled in
                        do { enabled ? try SMAppService.mainApp.register() : try SMAppService.mainApp.unregister() }
                        catch { loginError = error.localizedDescription }
                        openAtLogin = SMAppService.mainApp.status == .enabled
                    }))
                if let loginError { Text(loginError).font(.caption).foregroundStyle(.red) }
            }
            Section {
                HStack {
                    Button("Edit Backup Settings…") { editing = true }
                        .disabled(!Paths.config.found || model.settingsBusy)
                    Spacer()
                    Button("View Schedule") { model.requestedSection = .schedule }
                }
                if model.settingsBusy { Text(Setup.busyMessage).foregroundStyle(.secondary) }
            } header: {
                Text("Backup configuration")
            } footer: {
                Text("Choose folders and exclusions, set the backup interval, and adjust retention and compaction.")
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
        }
        .formStyle(.grouped)
        .navigationTitle("Settings")
        .sheet(isPresented: $editing) { SettingsEditor().environment(model) }
        .onAppear { refresh() }
        .task {
            // ConfigStore isn't observable. Settings can stay open across a destination switch.
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2))
                if displayed != destination { refresh() }
            }
        }
    }

    private func refresh() {
        let current = destination
        displayed = current
        enabled = current.enabled
        error = nil
    }
}
