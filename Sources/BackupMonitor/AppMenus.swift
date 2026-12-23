import AppKit
import SwiftUI

/// What the menus need from the model. SwiftUI rebuilds menus when the App observes an
/// `ObservableObject`. Menus that read an `@Observable` model directly can go stale, so an item
/// could stay disabled after the reason for it has passed.
@MainActor
final class MenuState: ObservableObject {
    struct Values: Equatable {
        var setupActive = false
        var canStartBackup = false
    }

    @Published private(set) var values = Values()
    private let model: BackupModel

    init(model: BackupModel) {
        self.model = model
        track()
    }

    private func track() {
        let latest = withObservationTracking {
            Values(setupActive: model.setupActive, canStartBackup: model.canStartBackup)
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in self?.track() }
        }
        if latest != values { values = latest }
    }
}

struct AppCommands: Commands {
    /// The pages in sidebar order, on ⌘1 onward. Settings has its own place in the app menu.
    static let pages: [SidebarItem] = [.overview, .activity, .storage, .snapshots, .restore, .coverage, .schedule, .security]
    static let help = URL(string: "https://github.com/simmeringc/macOS-restic-pilot#readme")!

    let state: MenuState.Values
    let model: BackupModel
    let delegate: AppDelegate

    static func shortcut(for page: SidebarItem) -> KeyEquivalent? {
        pages.firstIndex(of: page).map { KeyEquivalent(Character(String($0 + 1))) }
    }

    var body: some Commands {
        CommandGroup(replacing: .appSettings) {
            Button("Settings…") { show(.settings) }
                .keyboardShortcut(",", modifiers: .command)
                .disabled(state.setupActive)
        }
        SidebarCommands()
        CommandMenu("Go") {
            ForEach(Self.pages) { page in
                Button(page.rawValue) { show(page) }
                    .keyboardShortcut(Self.shortcut(for: page) ?? "1", modifiers: .command)
            }
            .disabled(state.setupActive)
        }
        CommandMenu("Backup") {
            Button("Back Up Now") { Task { await model.backUpNow() } }
                .keyboardShortcut("b", modifiers: [.command, .shift])
                .disabled(!state.canStartBackup)
            Divider()
            Button("Restore Files…") { show(.restore) }
                .disabled(state.setupActive)
            Button("Show Backup History…") {
                guard !blockedBySheet() else { return }
                model.showingBackupHistory = true
                NotificationCenter.default.post(name: .openMainWindow, object: nil)
            }
            .keyboardShortcut("y", modifiers: .command)
            .disabled(state.setupActive)
        }
        CommandGroup(replacing: .help) {
            Link("macOS Restic Pilot Help", destination: Self.help)
        }
    }

    private func show(_ page: SidebarItem) {
        guard !blockedBySheet() else { return }
        delegate.openSection(page)
    }

    /// An open sheet blocks the sidebar, so it blocks the menus that do the same thing.
    private func blockedBySheet() -> Bool {
        guard MainWindowPresence.window?.attachedSheet != nil else { return false }
        NSSound.beep()
        return true
    }
}

/// macOS Restic Pilot lives in the menu bar. While its main window is open it also behaves like any
/// other app, with menus, a Dock icon and a place in ⌘Tab, and goes back afterwards.
@MainActor
enum MainWindowPresence {
    static let id = "main"

    static var window: NSWindow? { NSApp.windows.first { isMain($0) } }

    static func isMain(_ window: NSWindow) -> Bool { window.identifier?.rawValue == id }

    /// Every way of opening the main window goes through here.
    static func open(_ openWindow: () -> Void) {
        let wasMenuBarOnly = NSApp.activationPolicy() != .regular
        if wasMenuBarOnly { NSApp.setActivationPolicy(.regular) }
        openWindow()
        guard wasMenuBarOnly, let dock = NSRunningApplication
            .runningApplications(withBundleIdentifier: "com.apple.dock").first else {
            NSApp.activate()
            return
        }
        // An app that is already active when it becomes a regular one keeps the previous app's
        // menus on screen, and activating it again changes nothing. Passing focus to the Dock and
        // back makes macOS switch the menus. Checked on macOS 27.
        dock.activate()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { NSApp.activate(ignoringOtherApps: true) }
    }

    static func didClose() {
        if NSApp.activationPolicy() != .accessory { NSApp.setActivationPolicy(.accessory) }
    }
}
