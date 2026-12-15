import AppKit
import OSLog
import ServiceManagement
import UserNotifications

extension Notification.Name {
    /// Asks the menu bar controller to open the main window.
    static let openMainWindow = Notification.Name("BackupMonitor.openMainWindow")
}

/// Receives alerts from the backup scripts and shows them as macOS notifications.
/// The scripts call `restic-data-notify`, which opens
///   backup-monitor://notify?subtitle=<title>&message=<body>
/// Clicking a notification opens the Restic Pilot window.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate {
    private var model: BackupModel?
    private var menuBar: MenuBarController?
    private var didFinishLaunching = false

    func configure(model: BackupModel) {
        self.model = model
        if didFinishLaunching && menuBar == nil && SnapshotRunner.outputDirectory == nil {
            menuBar = MenuBarController(model: model)
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        didFinishLaunching = true
        guard SnapshotRunner.outputDirectory == nil else { return }
        if let model, menuBar == nil {
            menuBar = MenuBarController(model: model)
        }
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        center.requestAuthorization(options: [.alert, .sound]) { granted, error in
            // Security checks the setting live; this leaves a trace in Console for the first ask.
            let log = Logger(subsystem: "com.simmeringc.backup-monitor", category: "notifications")
            if let error {
                log.error("Notification permission request failed: \(error.localizedDescription, privacy: .public)")
            } else if !granted {
                log.notice("Notifications are not allowed; backup alerts will not show")
            }
        }
        enableOpenAtLoginOnFirstRun()
        // A Mac with no settings yet opens straight into setup. The menu bar label, which opens
        // the window, is in place a moment after launch.
        if !Paths.config.found, SnapshotRunner.outputDirectory == nil {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                NotificationCenter.default.post(name: .openMainWindow, object: nil)
            }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        menuBar?.close()
        RestoreJob.current?.stopForQuit()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    /// Open at login is on by default: switched on once, on the first run, so turning it off
    /// later in Schedule is respected.
    private func enableOpenAtLoginOnFirstRun() {
        let key = "didEnableOpenAtLogin"
        guard SnapshotRunner.outputDirectory == nil, !UserDefaults.standard.bool(forKey: key) else { return }
        if SMAppService.mainApp.status != .enabled { try? SMAppService.mainApp.register() }
        UserDefaults.standard.set(true, forKey: key)
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls where url.scheme == "backup-monitor" && url.host() == "notify" {
            let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            let value = { (name: String) in items.first { $0.name == name }?.value ?? "" }
            Self.post(title: value("subtitle"), body: value("message"))
        }
    }

    static func post(title: String, body: String) {
        let content = UNMutableNotificationContent()
        content.title = title.isEmpty ? "Restic Pilot" : title
        content.body = body
        if !UserDefaults.standard.bool(forKey: "quietAlerts") { content.sound = .default }
        let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request)
    }

    // Show alerts even while the Restic Pilot window is in front.
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                            willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        [.banner, .list, .sound]
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                            didReceive response: UNNotificationResponse) async {
        await MainActor.run { NotificationCenter.default.post(name: .openMainWindow, object: nil) }
    }
}
