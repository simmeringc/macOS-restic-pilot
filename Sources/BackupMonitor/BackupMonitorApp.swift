import SwiftUI

@main
struct BackupMonitorApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var menu: MenuState
    private let model: BackupModel

    init() {
        let model = BackupModel()
        self.model = model
        _menu = StateObject(wrappedValue: MenuState(model: model))
        if let directory = SnapshotRunner.outputDirectory {
            Task { @MainActor in await SnapshotRunner.run(model: model, into: directory) }
        } else {
            appDelegate.configure(model: model)
        }
    }

    var body: some Scene {
        Window("macOS Restic Pilot", id: MainWindowPresence.id) {
            MainWindow().environment(model)
                .frame(minWidth: 760, minHeight: 480)
        }
        .defaultSize(width: 980, height: 660)
        .defaultLaunchBehavior(.suppressed)
        .commands { AppCommands(state: menu.values, model: model, delegate: appDelegate) }
    }
}
