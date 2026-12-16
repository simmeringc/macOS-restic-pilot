import SwiftUI

/// Edit Settings: the choices from setup that can change without a new connection test. The
/// storage and password are changed by running setup again, which tests them first.
struct SettingsEditor: View {
    @Environment(BackupModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var answers: SetupAnswers
    @State private var original: SetupAnswers
    @State private var loadProblem: String?
    @State private var pruneIntervalDays: Int
    @State private var checkSubset: String
    @State private var restoreFiles: Int
    @State private var saving = false
    @State private var failure: String?
    @State private var showProblems = false
    let recommended: String
    /// Open with the skip rules unfolded (the Exclusions section's "Edit…").
    let expandSkipRules: Bool

    init(expandSkipRules: Bool = false) {
        self.expandSkipRules = expandSkipRules
        let config = Paths.config
        var unreadable: [String] = []
        func read(_ url: URL) -> String? {
            do { return try BackupConfig.settingsText(at: url) }
            catch { unreadable.append(url.lastPathComponent); return nil }
        }
        let loaded = SetupAnswers.from(config: config,
                                       paths: read(Paths.backupPathsFile), excludes: read(Paths.excludesFile))
        _loadProblem = State(initialValue: unreadable.isEmpty ? nil :
            "Couldn’t read \(unreadable.joined(separator: " and ")). Check the file contents and permissions, then reopen Edit Settings.")
        _answers = State(initialValue: loaded)
        _original = State(initialValue: loaded)
        _pruneIntervalDays = State(initialValue: config.pruneIntervalDays)
        _checkSubset = State(initialValue: config.checkSubset)
        _restoreFiles = State(initialValue: config.restoreTestFiles)
        recommended = Setup.installer.flatMap {
            try? String(contentsOf: $0.deletingLastPathComponent().appending(path: "examples/excludes"), encoding: .utf8)
        } ?? ""
    }

    private var problems: [String] {
        var list = [SetupStep.mac, .folders, .schedule].flatMap { answers.problems(for: $0) }
        if let problem = BackupConfig.checkSubsetProblem(checkSubset) { list.append(problem) }
        return list
    }

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Edit Settings").font(.title2.weight(.semibold))
                Text("Changes apply from the next backup.").foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 20)
            .padding(.top, 18)
            Form {
                Section {
                    LabeledContent("Storage", value: Paths.config.destination)
                    LabeledContent("restic location") {
                        Text(Paths.config.repository).font(.callout.monospaced()).textSelection(.enabled).lineLimit(1).truncationMode(.middle)
                    }
                    Button("Change Storage or Password…") {
                        guard !saving, !model.settingsBusy else { return }
                        dismiss()
                        model.setupActive = true
                    }
                    .buttonStyle(.link)
                    .disabled(model.settingsBusy)
                } header: {
                    Text("Repository")
                } footer: {
                    SectionNote("Moving to other storage or a new password runs setup again, which tests the connection before anything is saved.")
                }
                HostFields(answers: $answers)
                if answers.host != original.host {
                    Section {
                        Label("Snapshots made under \(original.host) stay in the repository, but cleanup and the restore test will only look at snapshots named \(answers.host).",
                              systemImage: "exclamationmark.triangle.fill")
                            .symbolRenderingMode(.multicolor).fixedSize(horizontal: false, vertical: true)
                    }
                }
                if loadProblem == nil {
                    FolderFields(answers: $answers, home: Paths.home, recommended: recommended, expandSkipRules: expandSkipRules)
                }
                ScheduleFields(answers: $answers)
                Section {
                    LabeledContent("Compact repository") {
                        Stepper(value: $pruneIntervalDays, in: 1...90) {
                            Text(pruneIntervalDays == 1 ? "Daily" : "Every \(pruneIntervalDays) days").monospacedDigit()
                        }
                    }
                } header: {
                    Text("Cleanup")
                } footer: {
                    SectionNote("Retention removes old snapshots daily. Compaction reclaims the space they used on this schedule.")
                }
                Section {
                    TextField("Data check", text: $checkSubset, prompt: Text("5%"))
                    Stepper(value: $restoreFiles, in: 1...100) {
                        LabeledContent("Restore test", value: "\(restoreFiles) random file\(restoreFiles == 1 ? "" : "s")")
                    }
                } header: {
                    Text("Monthly checks")
                } footer: {
                    SectionNote("Once a month restic downloads this share of the backup and verifies it, then restores a few files and compares them with the originals. Downloads can cost money, so keep the share small.")
                }
                if showProblems && !problems.isEmpty {
                    Section {
                        ProblemList(problems: problems)
                    }
                }
            }
            .formStyle(.grouped)
            .disabled(saving || loadProblem != nil)
            Divider()
            if let failure = loadProblem ?? failure {
                Label(failure, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true).padding(.horizontal, 16).padding(.top, 12)
            } else if model.settingsBusy && !saving {
                Text(Setup.busyMessage).foregroundStyle(.secondary).padding(.top, 12)
            }
            HStack {
                if saving { ProgressView().controlSize(.small); Text("Saving and updating the jobs…").foregroundStyle(.secondary) }
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction).disabled(saving)
                Button("Save") { Task { await save() } }
                    .keyboardShortcut(.defaultAction).buttonStyle(.borderedProminent)
                    .disabled(saving || model.settingsBusy || loadProblem != nil)
            }
            .controlSize(.large)
            .padding(16)
        }
        .frame(width: 620, height: 720)
        .interactiveDismissDisabled(saving)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private func save() async {
        guard !saving, !model.settingsBusy, loadProblem == nil else { return }
        guard problems.isEmpty else { showProblems = true; return }
        guard Setup.installer != nil else {
            failure = "The installer is missing. Open the installed app to save your settings."
            return
        }
        saving = true
        failure = nil
        defer { saving = false }
        do {
            let lock = try SettingsLock.acquire(home: Paths.home)
            defer { lock.release() }
            let home = Paths.home.path(percentEncoded: false).replacingOccurrences(of: "/$", with: "", options: .regularExpression)
            let text = try String(contentsOf: Paths.configFile, encoding: .utf8)
            var values: [(String, String)] = [("RESTIC_HOST", answers.host.trimmingCharacters(in: .whitespaces)),
                                              ("BACKUP_INTERVAL_MINUTES", "\(answers.intervalMinutes)"),
                                              ("WATCHDOG_HOURS", "\(answers.watchdogHours)"),
                                              ("PRUNE_INTERVAL_DAYS", "\(pruneIntervalDays)"),
                                              ("CHECK_SUBSET", checkSubset),
                                              ("RESTORE_TEST_FILES", "\(restoreFiles)")]
            // Retention is written only when changed, so a value such as 1y6m is not rewritten in days.
            if answers.keepAllDays != original.keepAllDays { values.append(("KEEP_HOURLY", "\(answers.keepAllDays)d")) }
            if answers.keepDailyDays != original.keepDailyDays { values.append(("KEEP_DAILY", "\(answers.keepDailyDays)d")) }
            let updated = try ConfigWriter.update(text, with: values, home: home)
            let foldersChanged = answers.wholeHome != original.wholeHome || answers.folders != original.folders
            try StagedSettings(directory: Paths.configDir, config: updated == text ? nil : updated,
                               paths: foldersChanged ? answers.backupPathsText : nil,
                               excludes: answers.excludes == original.excludes ? nil : answers.excludesText).apply()
            // The schedule lives in launchd. Keep the lock until the installer reloads the job.
            guard let result = await Setup.install() else {
                failure = "Settings were saved, but the installer is missing. Reinstall Restic Pilot to update the jobs."
                return
            }
            if result.status != 0 {
                let reason = result.errorOutput.split(separator: "\n").first.map(String.init) ?? "exit \(result.status)"
                failure = "Settings were saved, but the jobs were not updated. \(reason)"
                return
            }
            if Setup.reloadDeferred(result.output) {
                failure = Setup.pendingMessage
                return
            }
        } catch {
            failure = "The settings could not be saved: \(error.localizedDescription)"
            return
        }
        await model.refresh()
        dismiss()
    }

}
