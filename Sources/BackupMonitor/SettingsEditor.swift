import Foundation
import Observation

/// The editable backup settings only. Startup, alerts and check-ins take effect immediately.
@MainActor @Observable
final class BackupSettingsDraft {
    private struct Source: Equatable {
        let config: BackupConfig
        let paths: String?
        let excludes: String?
        let loadProblem: String?

        init(home: URL) {
            let directory = home.appending(path: ".config/backup-monitor")
            config = BackupConfig.load(from: directory.appending(path: "config"), home: home)
            var unreadable: [String] = []
            func read(_ name: String) -> String? {
                do { return try BackupConfig.settingsText(at: directory.appending(path: name)) }
                catch { unreadable.append(name); return nil }
            }
            paths = read("backup-paths")
            excludes = read("excludes")
            loadProblem = unreadable.isEmpty ? nil :
                "Couldn’t read \(unreadable.joined(separator: " and ")). Check the file contents and permissions."
        }

        var answers: SetupAnswers { .from(config: config, paths: paths, excludes: excludes) }
    }

    private let home: URL
    private var source: Source
    private(set) var original: SetupAnswers
    var answers: SetupAnswers
    var pruneIntervalDays: Int
    var restoreFiles: Int
    private(set) var saving = false
    private(set) var failure: String?
    private(set) var showProblems = false

    var config: BackupConfig { source.config }
    var loadProblem: String? { source.loadProblem }
    var hasUnsavedChanges: Bool {
        answers != original || pruneIntervalDays != config.pruneIntervalDays || restoreFiles != config.restoreTestFiles
    }

    var problems: [String] {
        var list = [SetupStep.mac, .folders, .schedule].flatMap { answers.problems(for: $0, home: home) }
        if !(1...90).contains(pruneIntervalDays) { list.append("Choose a compaction interval of 1 to 90 days.") }
        if let problem = BackupConfig.checkSubsetProblem(answers.checkSubset) { list.append(problem) }
        if !(1...100).contains(restoreFiles) { list.append("Choose 1 to 100 files for the restore test.") }
        return list
    }

    init(home: URL) {
        let source = Source(home: home)
        self.home = home
        self.source = source
        let loaded = source.answers
        original = loaded
        answers = loaded
        pruneIntervalDays = source.config.pruneIntervalDays
        restoreFiles = source.config.restoreTestFiles
    }

    func reloadIfClean() {
        guard !saving, !hasUnsavedChanges else { return }
        let current = Source(home: home)
        if current != source { reset(to: current) }
    }

    func revert() {
        guard !saving else { return }
        reset(to: Source(home: home))
    }

    private func reset(to current: Source) {
        source = current
        original = current.answers
        answers = original
        pruneIntervalDays = config.pruneIntervalDays
        restoreFiles = config.restoreTestFiles
        showProblems = false
        failure = nil
    }

    typealias Installer = @MainActor () async -> Shell.Result?

    private static var bundledInstaller: Installer? {
        guard Setup.installer != nil else { return nil }
        return { await Setup.install() }
    }

    func save(model: BackupModel, install: Installer? = BackupSettingsDraft.bundledInstaller) async {
        guard !saving, !model.settingsBusy, hasUnsavedChanges, config.found, loadProblem == nil else { return }
        failure = nil
        guard problems.isEmpty else { showProblems = true; return }
        guard let install else {
            failure = "The installer is missing. Open the installed app to save your settings."
            return
        }
        saving = true
        defer { saving = false }
        let result: Shell.Result?
        do {
            let lock = try SettingsLock.acquire(home: home)
            defer { lock.release() }
            // A long-lived draft must never overwrite a new destination or externally edited rules.
            guard Source(home: home) == source else {
                failure = "Backup settings changed on disk. Copy any edits you want to keep, then choose Revert to reload."
                return
            }
            try applyChanges()
            // Keep the lock until the installer reloads the job.
            result = await install()
        } catch {
            failure = "The settings could not be saved. \(error.localizedDescription)"
            return
        }
        // Files have committed even if launchd needs a later retry.
        let warning = Self.installWarning(result)
        await model.refresh()
        reset(to: Source(home: home))
        failure = warning
    }

    private static func installWarning(_ result: Shell.Result?) -> String? {
        guard let result else {
            return "Settings were saved, but the installer is missing. Reinstall macOS Restic Pilot to update the jobs."
        }
        if result.status != 0 {
            let reason = result.errorOutput.split(separator: "\n").first.map(String.init) ?? "exit \(result.status)"
            return "Settings were saved, but the jobs were not updated. \(reason)"
        }
        return Setup.reloadDeferred(result.output) ? Setup.pendingMessage : nil
    }

    private func applyChanges() throws {
        let directory = home.appending(path: ".config/backup-monitor")
        let text = try String(contentsOf: directory.appending(path: "config"), encoding: .utf8)
        var values: [(String, String)] = [("RESTIC_HOST", answers.host.trimmingCharacters(in: .whitespaces)),
                                          ("BACKUP_INTERVAL_MINUTES", "\(answers.intervalMinutes)"),
                                          ("WATCHDOG_HOURS", "\(answers.watchdogHours)"),
                                          ("PRUNE_INTERVAL_DAYS", "\(pruneIntervalDays)"),
                                          ("CHECK_SUBSET", answers.checkSubset),
                                          ("RESTORE_TEST_FILES", "\(restoreFiles)")]
        // Preserve custom retention units unless that control changed.
        if answers.keepAllDays != original.keepAllDays { values.append(("KEEP_HOURLY", answers.hourlyRetention)) }
        if answers.keepDailyDays != original.keepDailyDays { values.append(("KEEP_DAILY", answers.dailyRetention)) }
        let updated = try ConfigWriter.update(text, with: values, home: home.path)
        let foldersChanged = answers.wholeHome != original.wholeHome || answers.folders != original.folders
        try StagedSettings(directory: directory, config: updated == text ? nil : updated,
                           paths: foldersChanged ? answers.backupPathsText : nil,
                           excludes: answers.excludes == original.excludes ? nil : answers.excludesText).apply()
    }
}
