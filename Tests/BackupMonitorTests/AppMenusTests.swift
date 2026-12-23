import AppKit
import Testing
@testable import BackupMonitor

@MainActor
@Suite struct AppMenusTests {
    private func model() -> BackupModel {
        BackupModel(dependencies: .init(home: URL(filePath: "/nonexistent"), loadConfig: { BackupConfig(home: "/nonexistent") }), startLoop: false)
    }

    @Test func everyPageIsInAMenuWithItsOwnShortcut() {
        #expect(Set(AppCommands.pages).union([.settings]) == Set(SidebarItem.allCases))
        #expect(AppCommands.pages.count == SidebarItem.allCases.count - 1)
        let keys = AppCommands.pages.compactMap { AppCommands.shortcut(for: $0)?.character }
        #expect(String(keys) == "12345678")
        #expect(AppCommands.shortcut(for: .settings) == nil)
    }

    @Test func everySidebarSymbolExists() {
        for page in SidebarItem.allCases {
            #expect(NSImage(systemSymbolName: page.symbol, accessibilityDescription: nil) != nil, "\(page.symbol)")
        }
    }

    @Test func menusFollowTheModel() async throws {
        let model = model()
        model.setupActive = true
        let menu = MenuState(model: model)
        #expect(menu.values == .init(setupActive: true, canStartBackup: false))

        model.setupActive = false
        try await settle { menu.values.canStartBackup }
        #expect(menu.values == .init(setupActive: false, canStartBackup: true))

        // The second change proves tracking starts again after the first.
        model.recoveryRunning = true
        try await settle { !menu.values.canStartBackup }
        #expect(menu.values == .init(setupActive: false, canStartBackup: false))
    }

    private func settle(_ done: () -> Bool) async throws {
        for _ in 0..<200 where !done() { try await Task.sleep(for: .milliseconds(5)) }
    }
}
