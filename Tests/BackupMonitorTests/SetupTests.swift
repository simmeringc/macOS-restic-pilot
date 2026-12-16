import Foundation
import Testing
@testable import BackupMonitor

/// The installer's status report, as the Schedule tab reads it.
@Suite struct InstallerStatus {
    @Test func parsesPorcelainOutput() {
        let report = Setup.parse("""
            config\tconfig\tok\t~/.config/backup-monitor/config
            script\trestic-data-backup\toutdated\t~/.local/bin/restic-data-backup
            plist\tcom.simmeringc.restic-data-backup.plist\tcurrent\t~/Library/LaunchAgents/com.simmeringc.restic-data-backup.plist
            job\tcom.simmeringc.restic-data-watchdog\tnot-loaded\t
            version\tsource\tabc1234\tnone
            summary\tstate\toutdated\t
            """)
        #expect(report.summary == .outdated)
        #expect(report.version == "abc1234" && report.installedVersion == "none")
        #expect(report.items.count == 4)
        #expect(report.items.filter(\.needsAttention).map(\.name) == ["restic-data-backup", "com.simmeringc.restic-data-watchdog"])
    }

    @Test func wrongPermissionsNeedAttention() throws {
        let report = Setup.parse("script\trestic-data\tpermissions\tmode 644, expected 700\nsummary\tstate\toutdated\n")
        let item = try #require(report.items.first)
        #expect(item.needsAttention)
        #expect(item.stateText == "Wrong permissions")
        #expect(item.detail == "mode 644, expected 700")
    }

    @Test func unknownSummaryWhenTheOutputIsEmpty() {
        #expect(Setup.parse("").summary == .unknown)
    }

    @Test func pendingJobIsVisibleEvenWhenFilesAreCurrent() {
        let report = Setup.parse("job\tbackup\tpending\t\nsummary\tstate\toutdated\t\n")
        #expect(report.reloadPending)
        #expect(report.items.filter(\.needsAttention).map(\.name) == ["backup"])
        #expect(Setup.reloadDeferred("  waiting  backup: a backup is running\nDone."))
        #expect(!Setup.reloadDeferred("  loaded  backup\nDone."))
    }
}
