import Foundation
import Testing
import UserNotifications
@testable import BackupMonitor

/// Build content and exercise click routing without registering with Notification Center.
@Suite struct NotifierTests {
    private func payload(_ query: String) throws -> NotificationPayload {
        let url = try #require(URL(string: "backup-monitor://notify?\(query)"))
        return try #require(NotificationPayload.parse(url))
    }

    @Test func settingsRoutesToTheInlineSection() throws {
        #expect(SidebarItem.allCases.contains(.settings))
        #expect(SidebarItem.settings.slug == "settings")
        #expect(try payload("section=settings&kind=config").section == .settings)
        #expect(NotificationPayload.route(userInfo: ["section": "SETTINGS"]) == .settings)
    }

    @Test func explicitSectionWinsAndRoundTrips() throws {
        for section in SidebarItem.allCases {
            let alert = try payload("subtitle=Check%20%26%20repair&message=a%3Fb%23c%2B&section=\(section.rawValue)&kind=config")
            #expect(alert.subtitle == "Check & repair")
            #expect(alert.message == "a?b#c+")
            #expect(alert.section == section)
            let content = alert.makeContent(quiet: true)
            #expect(content.title == alert.subtitle)
            #expect(content.body == alert.message)
            #expect(content.sound == nil)
            #expect(content.userInfo["section"] as? String == section.slug)
            #expect(NotificationPayload.route(userInfo: content.userInfo) == section)
        }
    }

    @Test func kindsOverrideSubtitle() throws {
        for (kinds, expected) in [(["check", "restore-test", "security"], SidebarItem.security),
                                  (["settings", "schedule", "config"], .schedule),
                                  (["backup", "cleanup", "watchdog", "activity"], .activity)] {
            for kind in kinds {
                #expect(try payload("section=unknown&kind=\(kind)&subtitle=Restore%20test%20failed").section == expected)
            }
        }
    }

    @Test func legacyAlertsAndInvalidRoutes() throws {
        for title in ["Backup check failed", "Restore test failed", "Restore test incomplete"] {
            #expect(try payload("subtitle=\(title)").section == .security)
        }
        #expect(try payload("subtitle=Backup%20settings%20broken").section == .schedule)
        #expect(try payload("subtitle=Backup%20failed").section == .activity)
        #expect(try payload("section=invalid&subtitle=Backup%20check%20failed").section == .activity)
        let unknown = try payload("section=bad&kind=other")
        #expect(unknown.section == .activity)
        #expect(unknown.makeContent(quiet: false).title == "macOS Restic Pilot")
        #expect(NotificationPayload.route(userInfo: [:]) == .activity)
        #expect(NotificationPayload.route(userInfo: ["section": 1]) == .activity)
        for address in ["https://notify?section=security", "backup-monitor://history?section=restore"] {
            let url = try #require(URL(string: address))
            #expect(NotificationPayload.parse(url) == nil)
        }
    }

    @Test @MainActor func clickSelectsSectionBeforeOpeningWindow() async throws {
        let home = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        var config = BackupConfig(values: ["RESTIC_REPOSITORY": "repo"], home: home.path, hostName: "fixture")
        config.found = true
        let model = BackupModel(dependencies: .init(home: home, loadConfig: { config }), startLoop: false)
        let delegate = AppDelegate()
        delegate.configure(model: model)
        let content = try payload("kind=check").makeContent(quiet: true)
        await confirmation("Click opens the main window") { opened in
            let token = NotificationCenter.default.addObserver(forName: .openMainWindow, object: nil, queue: nil) { _ in
                MainActor.assumeIsolated { #expect(model.requestedSection == .security) }
                opened()
            }
            defer { NotificationCenter.default.removeObserver(token) }
            delegate.openSection(NotificationPayload.route(userInfo: content.userInfo))
        }
        #expect(model.requestedSection == .security)
        model.activityDay = .now
        delegate.openSection(NotificationPayload.route(userInfo: [:]))
        #expect(model.requestedSection == .activity)
        #expect(model.activityDay == nil)
    }
}
