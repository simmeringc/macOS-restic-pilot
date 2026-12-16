import SwiftUI

@main
struct BackupMonitorApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    private let model: BackupModel

    init() {
        let model = BackupModel()
        self.model = model
        if let directory = SnapshotRunner.outputDirectory {
            Task { @MainActor in await SnapshotRunner.run(model: model, into: directory) }
        } else {
            appDelegate.configure(model: model)
        }
    }

    var body: some Scene {
        Window("Restic Pilot", id: "main") {
            MainWindow().environment(model)
                .frame(minWidth: 760, minHeight: 480)
        }
        .defaultSize(width: 980, height: 660)
        .defaultLaunchBehavior(.suppressed)
        .commands {
            CommandGroup(replacing: .appSettings) {
                Button("Settings…") {
                    model.requestedSection = .settings
                    NotificationCenter.default.post(name: .openMainWindow, object: nil)
                }
                .keyboardShortcut(",", modifiers: .command)
                .disabled(model.setupActive)
            }
        }
    }
}
