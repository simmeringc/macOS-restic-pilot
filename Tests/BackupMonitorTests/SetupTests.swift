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

    @Test func unscheduledRequiresInstalledToolsAndBothJobsOff() {
        let scripts = "script\trestic-data\tcurrent\n"
        let jobs = "job\tbackup\tnot-loaded\njob\twatchdog\tnot-loaded\n"
        #expect(Setup.parse(scripts + jobs).unscheduled)
        #expect(!Setup.parse(jobs).unscheduled)
        #expect(!Setup.parse(scripts).unscheduled)
        #expect(!Setup.parse(scripts + "job\tbackup\tloaded\njob\twatchdog\tnot-loaded\n").unscheduled)
    }

    @Test func pendingJobIsVisibleEvenWhenFilesAreCurrent() {
        let report = Setup.parse("job\tbackup\tpending\t\nsummary\tstate\toutdated\t\n")
        #expect(report.reloadPending)
        #expect(report.items.filter(\.needsAttention).map(\.name) == ["backup"])
        #expect(Setup.reloadDeferred("  waiting  backup: a backup is running\nDone."))
        #expect(!Setup.reloadDeferred("  loaded  backup\nDone."))
    }
}

@Suite struct SetupNavigation {
    @MainActor @Test func recoveryOnlyVisitsConnectionStepsInBothDirections() throws {
        let box = try SetupEndToEnd.Sandbox()
        defer { box.remove() }
        let flow = SetupFlow(environment: box.environment(secrets: MemorySecrets(), restic: "/usr/bin/true"))
        flow.answers = box.answers(.create, password: SetupAnswers.suggestedPassword())
        flow.choose(.recover)
        #expect(flow.answers.host.isEmpty && flow.answers.password.isEmpty)
        #expect(flow.visibleSteps == [.welcome, .storage, .password, .mac, .finish])
        flow.goForward()
        #expect(flow.step == .storage)
        flow.goForward()
        flow.goForward()
        #expect(flow.step == .password && flow.showProblems)
        flow.answers.password = SetupAnswers.suggestedPassword()
        flow.goForward()
        flow.goForward()
        #expect(flow.step == .mac && flow.showProblems)
        flow.answers.host = "previous-mac"
        flow.goForward()
        #expect(flow.step == .finish)
        #expect(!flow.canOpen(.schedule) && !flow.canOpen(.folders) && !flow.canOpen(.access))
        #expect(flow.canOpen(.password))
        for previous in [SetupStep.mac, .password, .storage, .welcome] {
            flow.goBack()
            #expect(flow.step == previous)
        }
        flow.choose(.connect)
        #expect(flow.visibleSteps == SetupStep.allCases)
        #expect(!flow.canOpen(.finish))
    }

    @Test func completedBackupMustBelongToThisAttempt() {
        let start = Date.now
        for last in [nil, start.addingTimeInterval(-1), start] {
            #expect(!SetupFlow.backupFinishedSince(start, lastSuccess: last, isBackingUp: false))
        }
        let new = start.addingTimeInterval(1)
        #expect(SetupFlow.backupFinishedSince(start, lastSuccess: new, isBackingUp: false))
        #expect(!SetupFlow.backupFinishedSince(start, lastSuccess: new, isBackingUp: true))
        #expect(SetupFlow.backupFinishedSince(nil, lastSuccess: start, isBackingUp: false))
    }
}
