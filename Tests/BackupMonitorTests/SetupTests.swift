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

@Suite @MainActor struct InlineBackupSettings {
    private func settings(in home: URL) throws -> BackupSettingsDraft {
        let directory = home.appending(path: ".config/backup-monitor")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try StagedSettings(directory: directory, config: "RESTIC_HOST=my-mac\nKEEP_DAILY=1y6m\n",
                           paths: "Documents\n", excludes: "*.tmp\n").apply()
        return BackupSettingsDraft(home: home)
    }

    @Test func everyEditableFieldMarksTheDraftDirtyAndReverts() throws {
        let box = try SetupEndToEnd.Sandbox()
        defer { box.remove() }
        let draft = try settings(in: box.home)
        let original = draft.answers
        let edits: [(BackupSettingsDraft) -> Void] = [
            { $0.answers.host = "new-mac" },
            { $0.answers.wholeHome = true },
            { $0.answers.folders.append(".config") },
            { $0.answers.excludes = "" },
            { $0.answers.intervalMinutes = 30 },
            { $0.answers.keepAllDays = 14 },
            { $0.answers.keepDailyDays = 180 },
            { $0.answers.watchdogHours = 4 },
            { $0.pruneIntervalDays = 90 },
            { $0.answers.checkSubset = "1/10" },
            { $0.restoreFiles = 100 }
        ]
        #expect(!draft.hasUnsavedChanges)
        for edit in edits {
            edit(draft)
            #expect(draft.hasUnsavedChanges)
            #expect(draft.problems.isEmpty)
            draft.revert()
            #expect(!draft.hasUnsavedChanges)
            #expect(draft.answers == original)
            #expect(draft.pruneIntervalDays == 7 && draft.restoreFiles == 3)
        }
    }

    @Test func invalidChangesBlockSaving() throws {
        let box = try SetupEndToEnd.Sandbox()
        defer { box.remove() }
        let draft = try settings(in: box.home)
        let edits: [(BackupSettingsDraft) -> Void] = [
            { $0.answers.host = "bad host" },
            { $0.answers.folders = [] },
            { $0.answers.folders = ["../outside"] },
            { $0.answers.excludes = "[broken" },
            { $0.answers.intervalMinutes = 4 },
            { $0.answers.keepAllDays = 0 },
            { $0.answers.keepDailyDays = 2 },
            { $0.answers.watchdogHours = 1 },
            { $0.pruneIntervalDays = 0 },
            { $0.pruneIntervalDays = 91 },
            { $0.answers.checkSubset = "101%" },
            { $0.restoreFiles = 0 },
            { $0.restoreFiles = 101 }
        ]
        for edit in edits {
            edit(draft)
            #expect(!draft.problems.isEmpty)
            draft.revert()
            #expect(draft.problems.isEmpty)
        }
    }

    @Test func externalEditsReloadOnlyWhenClean() throws {
        let box = try SetupEndToEnd.Sandbox()
        defer { box.remove() }
        let draft = try settings(in: box.home)
        let directory = box.home.appending(path: ".config/backup-monitor")
        try StagedSettings(directory: directory, config: "RESTIC_HOST=other-mac\nPRUNE_INTERVAL_DAYS=1\n",
                           paths: ".\n", excludes: "").apply()
        draft.reloadIfClean()
        #expect(draft.answers.host == "other-mac" && draft.pruneIntervalDays == 1)
        #expect(draft.answers.wholeHome && draft.answers.excludes.isEmpty)
        #expect(!draft.hasUnsavedChanges)
        draft.answers.excludes = "*.log"
        try StagedSettings(directory: directory, config: nil, paths: nil, excludes: "*.cache\n").apply()
        draft.reloadIfClean()
        #expect(draft.answers.excludes == "*.log" && draft.original.excludes.isEmpty)
        draft.revert()
        #expect(draft.answers.excludes == "*.cache\n" && !draft.hasUnsavedChanges)
        try Data([0xff]).write(to: directory.appending(path: "excludes"))
        draft.reloadIfClean()
        #expect(draft.loadProblem != nil)
        try Data().write(to: directory.appending(path: "excludes"))
        draft.reloadIfClean()
        #expect(draft.loadProblem == nil && draft.answers.excludes.isEmpty)
    }

    @Test func saveRefreshesTheHostAndPreservesDeferredJobWarnings() async throws {
        let box = try SetupEndToEnd.Sandbox()
        defer { box.remove() }
        let draft = try settings(in: box.home)
        let directory = box.home.appending(path: ".config/backup-monitor")
        let config = directory.appending(path: "config")
        let model = BackupModel(dependencies: .init(
            home: box.home, loadConfig: { BackupConfig.load(from: config, home: box.home) },
            job: { _ in JobState() }, snapshots: { _ in [] }), startLoop: false)
        let previous = CheckInDestination(directory: directory, scope: model.restoreScope)
        draft.answers.host = "new-mac"
        draft.answers.excludes = "*.log"
        draft.pruneIntervalDays = 14
        await draft.save(model: model) {
            #expect(draft.saving)
            #expect(throws: SettingsLock.Failure.self) { try SettingsLock.acquire(home: box.home) }
            return Shell.Result(status: 0, output: "", errorOutput: "")
        }
        #expect(!draft.hasUnsavedChanges && !draft.saving && draft.failure == nil)
        #expect(draft.original.host == "new-mac" && draft.original.excludes == "*.log\n")
        #expect(draft.config.keepDaily == "1y6m" && draft.config.pruneIntervalDays == 14)
        #expect(model.restoreScope == draft.config.scope)
        #expect(previous.service != CheckInDestination(directory: directory, scope: model.restoreScope).service)

        draft.answers.intervalMinutes = 30
        await draft.save(model: model) {
            Shell.Result(status: 0, output: "waiting backup", errorOutput: "")
        }
        #expect(!draft.hasUnsavedChanges && draft.failure == Setup.pendingMessage)
        #expect(draft.original.intervalMinutes == 30)

        draft.answers.host = "local-edit"
        try "RESTIC_HOST=external-edit\n".write(to: config, atomically: true, encoding: .utf8)
        await draft.save(model: model) {
            Issue.record("A stale draft must not reach the installer")
            return nil
        }
        #expect(draft.hasUnsavedChanges && draft.failure != nil)
        #expect(draft.answers.host == "local-edit")
        draft.revert()
        #expect(draft.answers.host == "external-edit" && draft.failure == nil)
    }
}
