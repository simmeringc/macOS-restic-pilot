import AppKit
import OSLog
import ServiceManagement
import UserNotifications

extension Notification.Name {
    /// Asks the menu bar controller to open the main window.
    static let openMainWindow = Notification.Name("BackupMonitor.openMainWindow")
}

/// Keep older two-field alert URLs working when the app is updated before the scripts.
struct NotificationPayload {
    let subtitle: String
    let message: String
    let section: SidebarItem

    private static func section(for slug: String?) -> SidebarItem? {
        guard let slug else { return nil }
        return SidebarItem.allCases.first { $0.slug == slug.lowercased() }
    }

    static func parse(_ url: URL) -> Self? {
        guard url.scheme == "backup-monitor", url.host() == "notify",
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        let items = components.queryItems ?? []
        func value(_ name: String) -> String? { items.first { $0.name == name }?.value }
        let subtitle = value("subtitle") ?? ""
        let target = resolveSection(slug: value("section"), kind: value("kind"), subtitle: subtitle)
        return Self(subtitle: subtitle, message: value("message") ?? "", section: target)
    }

    private static func resolveSection(slug: String?, kind: String?, subtitle: String) -> SidebarItem {
        if let target = section(for: slug) { return target }
        switch kind?.lowercased() {
        case "check", "restore-test", "security": return .security
        case "settings", "schedule", "config": return .schedule
        case "backup", "cleanup", "watchdog", "activity": return .activity
        case nil where slug == nil: break
        default: return .activity
        }
        switch subtitle {
        case "Backup check failed", "Restore test failed", "Restore test incomplete": return .security
        case "Backup settings broken": return .schedule
        default: return .activity
        }
    }

    func makeContent(quiet: Bool) -> UNMutableNotificationContent {
        let content = UNMutableNotificationContent()
        content.title = subtitle.isEmpty ? "macOS Restic Pilot" : subtitle
        content.body = message
        content.userInfo = ["section": section.slug]
        if !quiet { content.sound = .default }
        return content
    }

    static func route(userInfo: [AnyHashable: Any]) -> SidebarItem {
        section(for: userInfo["section"] as? String) ?? .activity
    }
}

/// Receives alerts from the backup scripts and shows them as macOS notifications.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate {
    nonisolated private static let log = Logger(subsystem: "com.simmeringc.backup-monitor", category: "notifications")
    private var model: BackupModel?
    private var menuBar: MenuBarController?
    private var didFinishLaunching = false

    func configure(model: BackupModel) {
        self.model = model
        if didFinishLaunching && SnapshotRunner.outputDirectory == nil { installMenuBar() }
    }

    private func installMenuBar() {
        guard let model, menuBar == nil else { return }
        menuBar = MenuBarController(model: model)
        // Launch Services can deliver the URL before this observer exists.
        if FinderService.shared.requestedPath != nil {
            DispatchQueue.main.async { NotificationCenter.default.post(name: .openMainWindow, object: nil) }
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        didFinishLaunching = true
        NotificationCenter.default.addObserver(self, selector: #selector(windowWillClose(_:)),
                                               name: NSWindow.willCloseNotification, object: nil)
        guard SnapshotRunner.outputDirectory == nil else { return }
        NSApp.servicesProvider = FinderService.shared
        installMenuBar()
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        center.requestAuthorization(options: [.alert, .sound]) { granted, error in
            // Security checks the setting live; this leaves a trace in Console for the first ask.
            if let error {
                Self.log.error("Notification permission request failed: \(error.localizedDescription, privacy: .public)")
            } else if !granted {
                Self.log.notice("Notifications are not allowed; backup alerts will not show")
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

    @objc private func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow, MainWindowPresence.isMain(window) else { return }
        MainWindowPresence.didClose()
    }

    /// Opening the app again from Spotlight, Finder or the Dock shows the main window. Login
    /// starts it quietly, because that is a launch and not a reopen.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        if let window = MainWindowPresence.window, window.isVisible || window.isMiniaturized { return true }
        NotificationCenter.default.post(name: .openMainWindow, object: nil)
        return false
    }

    /// The Dock icon shows only while the main window is open. Its menu offers what is useful
    /// from another app.
    func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        guard let model, !model.setupActive else { return nil }
        let menu = NSMenu()
        menu.autoenablesItems = false
        let backUp = menu.addItem(withTitle: "Back Up Now", action: #selector(backUpFromDock), keyEquivalent: "")
        backUp.isEnabled = model.canStartBackup
        menu.addItem(withTitle: "Restore Files…", action: #selector(restoreFromDock), keyEquivalent: "")
        for item in menu.items { item.target = self }
        return menu
    }

    @objc private func backUpFromDock() {
        Task { await model?.backUpNow() }
    }

    @objc private func restoreFromDock() { openSection(.restore) }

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
        for url in urls {
            if let payload = NotificationPayload.parse(url) {
                Self.post(payload)
            } else if let path = FinderService.parseHistoryURL(url), SnapshotRunner.outputDirectory == nil {
                FinderService.shared.openHistory(forPath: path)
            }
        }
    }

    private static func post(_ payload: NotificationPayload) {
        let content = payload.makeContent(quiet: UserDefaults.standard.bool(forKey: "quietAlerts"))
        let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request) { error in
            if let error { Self.log.error("Notification delivery failed: \(error.localizedDescription)") }
        }
    }

    // Show alerts even while the macOS Restic Pilot window is in front.
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                            willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        [.banner, .list, .sound]
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                            didReceive response: UNNotificationResponse) async {
        let section = NotificationPayload.route(userInfo: response.notification.request.content.userInfo)
        await openSection(section)
    }

    func openSection(_ section: SidebarItem) {
        if section == .activity { model?.activityDay = nil }
        model?.requestedSection = section
        NotificationCenter.default.post(name: .openMainWindow, object: nil)
    }
}
