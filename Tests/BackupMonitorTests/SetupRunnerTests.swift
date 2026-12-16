import Foundation
import Testing
@testable import BackupMonitor

/// Secrets kept in memory, so no test reads or writes the real Keychain.
actor MemorySecrets: SecretStore {
    var items: [String: String]
    var attempted: [String] = []
    var deleted: [String] = []
    let failAt: Int?
    let failVerification: Bool

    init(_ items: [String: String] = [:], failAt: Int? = nil, failVerification: Bool = false) {
        self.items = items
        self.failAt = failAt
        self.failVerification = failVerification
    }

    func exists(_ service: String) async -> Bool { items[service] != nil }
    func read(_ service: String) async -> String? { failVerification && attempted.contains(service) ? nil : items[service] }
    func save(_ secret: String, service: String) async throws {
        attempted.append(service)
        guard attempted.count != failAt, items[service] == nil else { throw KeychainStore.Failure.notSaved(service) }
        items[service] = secret
    }
    func delete(_ service: String) async throws {
        deleted.append(service)
        items.removeValue(forKey: service)
    }
}

actor TaskLog {
    var events: [String] = []
    func add(_ task: SetupTask, _ state: SetupTaskState) { events.append("\(task) \(state)") }
}

/// Setup from start to finish against a throwaway local restic repository, in a temporary home
/// folder. The installer runs with HOME pointed there and --no-load, so the real settings,
/// scripts, launchd jobs and Keychain are never touched. Skipped when restic is not installed.
@Suite(.serialized) struct SetupEndToEnd {
    static let repoRoot = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    struct Sandbox {
        let root: URL
        var home: URL { root.appending(path: "home") }
        var repository: URL { root.appending(path: "repository") }
        var bin: URL { home.appending(path: ".local/bin") }
        var env: [String: String] { ["HOME": home.path(percentEncoded: false), "BACKUP_MONITOR_CONFIG_DIR": ""] }

        init() throws {
            root = FileManager.default.temporaryDirectory.appending(path: "bm-setup-\(UUID().uuidString)")
            let fm = FileManager.default
            try fm.createDirectory(at: home.appending(path: "Documents"), withIntermediateDirectories: true)
            try fm.createDirectory(at: home.appending(path: ".config"), withIntermediateDirectories: true)
            try "hello\n".write(to: home.appending(path: "Documents/note.txt"), atomically: true, encoding: .utf8)
            try "skip me\n".write(to: home.appending(path: "Documents/scratch.tmp"), atomically: true, encoding: .utf8)
            // The monthly restore test, which runs after the first backup, compares files of 1 KB or
            // more that are older than the snapshot.
            for index in 1...3 {
                let settings = home.appending(path: ".config/app-\(index).conf")
                try String(repeating: "setting=\(index)\n", count: 400).write(to: settings, atomically: true, encoding: .utf8)
                try fm.setAttributes([.modificationDate: Date.now.addingTimeInterval(-86_400)], ofItemAtPath: settings.path(percentEncoded: false))
            }
        }

        func environment(secrets: MemorySecrets, restic: String) -> SetupEnvironment {
            SetupEnvironment(home: home, resticBinary: restic, backupFolder: SetupEndToEnd.repoRoot.appending(path: "backup"),
                             secrets: secrets, passwordFile: home.appending(path: ".config/backup-monitor/repository-password"),
                             loadJobs: false)
        }

        func answers(_ choice: SetupAnswers.Choice, password: String) -> SetupAnswers {
            var answers = SetupAnswers(host: "test-mac", excludes: "# test rules\n*.tmp\n")
            answers.storage = .other
            answers.otherRepository = repository.path(percentEncoded: false)
            answers.choice = choice
            answers.password = password
            answers.confirmation = password
            return answers
        }

        func remove() { try? FileManager.default.removeItem(at: root) }

        func executable(_ name: String, _ body: String) throws -> URL {
            let file = root.appending(path: name)
            try ("#!/bin/zsh\n" + body + "\n").write(to: file, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path)
            return file
        }
    }

    @Test func setsUpInstallsAndBacksUp() async throws {
        guard let restic = SetupEnvironment.findRestic() else { return }
        let box = try Sandbox()
        defer { box.remove() }
        let secrets = MemorySecrets()
        let log = TaskLog()
        let password = "correct horse battery staple"

        try await SetupRunner(answers: box.answers(.create, password: password), environment: box.environment(secrets: secrets, restic: restic))
            .run { task, state in await log.add(task, state) }
        #expect(await log.events == SetupTask.allCases.flatMap { ["\($0) running", "\($0) done"] })

        // The settings, written from the example config.
        let configDir = box.home.appending(path: ".config/backup-monitor")
        let config = BackupConfig.load(from: configDir.appending(path: "config"), home: box.home)
        #expect(config.repository == box.repository.path(percentEncoded: false))
        #expect(config.host == "test-mac")
        #expect(config.passwordFile == configDir.appending(path: "repository-password").path(percentEncoded: false))
        let configText = try String(contentsOf: configDir.appending(path: "config"), encoding: .utf8)
        #expect(configText.contains("# Retention:"), "the example's comments should be kept")
        #expect(try String(contentsOf: configDir.appending(path: "excludes"), encoding: .utf8) == "# test rules\n*.tmp\n")
        let mode = try FileManager.default.attributesOfItem(atPath: configDir.appending(path: "config").path(percentEncoded: false))[.posixPermissions] as? Int
        #expect(mode == 0o600)
        #expect(await secrets.items.isEmpty, "a password file setup saves nothing in Keychain")

        // The scripts and jobs, installed into the temporary home.
        for name in ["restic-data", "restic-data-backup", "restic-data-config", "restic-data-watchdog"] {
            #expect(FileManager.default.isExecutableFile(atPath: box.bin.appending(path: name).path(percentEncoded: false)))
        }
        let plist = box.home.appending(path: "Library/LaunchAgents/com.simmeringc.restic-data-backup.plist")
        let job = try PropertyListSerialization.propertyList(from: Data(contentsOf: plist), format: nil) as? [String: Any]
        #expect(job?["StartInterval"] as? Int == 3600)

        // A real backup through the installed script, with alerts kept out of the real app.
        let notify = box.bin.appending(path: "restic-data-notify")
        try "#!/bin/zsh\nprint -r -- \"$*\" >> \"$HOME/alerts\"\n".write(to: notify, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: notify.path(percentEncoded: false))
        let backup = await Shell.run(box.bin.appending(path: "restic-data-backup").path(percentEncoded: false), [], environment: box.env)
        let status = try String(contentsOf: box.home.appending(path: "Library/Logs/restic-data/\(config.scope)/status.log"), encoding: .utf8)
        #expect(backup.status == 0, "\(status)\n\(backup.errorOutput)")
        #expect(status.contains("START backup home"))
        #expect(status.contains("OK   snapshot "))
        #expect(status.contains("OK   restore test  3 files matched"), "\(status)")
        let alerts = try? String(contentsOf: box.home.appending(path: "alerts"), encoding: .utf8)
        #expect(alerts == nil, "no alert should go out: \(alerts ?? "")")

        let snapshots = await Shell.run(box.bin.appending(path: "restic-data").path(percentEncoded: false),
                                        ["snapshots", "--json", "--no-lock"], environment: box.env)
        #expect(snapshots.status == 0)
        let archive = LocalArchive(folder: box.repository, passwordFile: configDir.appending(path: "repository-password"), binary: restic)
        let history = try await Restic.snapshots(source: archive)
        let newest = try #require(history.first)
        #expect(newest.source == archive)
        let root = newest.browserRoot(home: box.home.path(percentEncoded: false))
        let listing = try await Restic.list(newest, directory: root)
        #expect(listing.exists)
        #expect(!listing.children.isEmpty)
        let found = try await Restic.find("backup-paths", in: newest)
        #expect(found.contains { $0.hasSuffix("/backup-paths") })
        #expect(try await Restic.find("no-such-test-file-112358", in: newest).isEmpty)
        #expect(snapshots.output.contains("\"hostname\":\"test-mac\""))
        let files = await Shell.run(box.bin.appending(path: "restic-data").path(percentEncoded: false),
                                    ["ls", "latest", "--no-lock"], environment: box.env)
        #expect(files.output.contains("Documents/note.txt"))
        #expect(!files.output.contains("scratch.tmp"), "the skip rules should apply")
    }

    @Test func refusesTheWrongPasswordAndChangesNothing() async throws {
        guard let restic = SetupEnvironment.findRestic() else { return }
        let box = try Sandbox()
        defer { box.remove() }
        let init_ = await Shell.run(restic, ["init"], environment: ["RESTIC_REPOSITORY": box.repository.path(percentEncoded: false),
                                                                    "RESTIC_PASSWORD": "the real password", "HOME": box.home.path(percentEncoded: false)])
        #expect(init_.status == 0)
        let environment = box.environment(secrets: MemorySecrets(), restic: restic)

        do {
            try await SetupRunner(answers: box.answers(.connect, password: "not the password"), environment: environment).run { _, _ in }
            Issue.record("the wrong password was accepted")
        } catch {
            #expect(error.task == .repository)
            #expect(error.message.contains("password does not open"))
        }
        do {
            try await SetupRunner(answers: box.answers(.create, password: "another long password"), environment: environment).run { _, _ in }
            Issue.record("a second repository was created over the first")
        } catch {
            #expect(error.task == .repository)
            #expect(error.message.contains("already a backup repository"))
        }
        #expect(!FileManager.default.fileExists(atPath: box.home.appending(path: ".config/backup-monitor").path(percentEncoded: false)))
        #expect(!FileManager.default.fileExists(atPath: box.bin.path(percentEncoded: false)))

        try await SetupRunner(answers: box.answers(.connect, password: "the real password"), environment: environment).run { _, _ in }
        #expect(FileManager.default.fileExists(atPath: box.bin.appending(path: "restic-data-backup").path(percentEncoded: false)))
    }

    @Test func keychainSetupSavesTheSecretsInTheStore() async throws {
        guard let restic = SetupEnvironment.findRestic() else { return }
        let box = try Sandbox()
        defer { box.remove() }
        let secrets = MemorySecrets()
        var environment = box.environment(secrets: secrets, restic: restic)
        environment.passwordFile = nil
        // The real installer checks Keychain item presence for this mode, even with --no-load.
        let installer = box.root.appending(path: "install.sh")
        try "#!/bin/zsh\nexit 0\n".write(to: installer, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: installer.path)
        environment.backupFolder = box.root
        try await SetupRunner(answers: box.answers(.create, password: "a keychain password"), environment: environment).run { _, _ in }
        let config = BackupConfig.load(from: box.home.appending(path: ".config/backup-monitor/config"), home: box.home)
        #expect(config.keychainRepoPassword == "restic-data-repo-\(config.scope.prefix(8))")
        #expect(await secrets.items == [config.keychainRepoPassword: "a keychain password"])
        #expect(config.passwordFile == nil)
    }

    @Test func recoveryConnectsReadOnlyAndLeavesNoJobsForLogin() async throws {
        let restic = try #require(SetupEnvironment.findRestic())
        let box = try Sandbox()
        defer { box.remove() }
        let password = SetupAnswers.suggestedPassword()
        let env = box.env.merging(["RESTIC_REPOSITORY": box.repository.path, "RESTIC_PASSWORD": password]) { $1 }
        let initialized = await Shell.run(restic, ["init"], environment: env)
        try #require(initialized.status == 0)
        let saved = await Shell.run(restic, ["backup", "--host", "previous-mac", box.home.appending(path: "Documents").path],
                                    environment: env)
        try #require(saved.status == 0)
        let before = await Shell.run(restic, ["snapshots", "--json", "--no-lock"], environment: env)
        try #require(before.status == 0)
        let tool = try box.executable("restic", """
            print -r -- "$*" >> "$HOME/calls"
            [[ "$*" == version || "$*" == "cat config --no-lock" || "$*" == "snapshots --json --no-lock" ]] || exit 10
            exec "\(restic)" "$@"
            """)
        let stub = try box.executable("launchctl", "touch \"$HOME/job-attempt\"\nexit 1")
        let installer = Self.repoRoot.appending(path: "backup/install.sh")
        _ = try box.executable("install.sh", """
            [[ "$1" == install && "$2" == --no-load ]] || exit 9
            export BACKUP_MONITOR_LAUNCHCTL="\(stub.path)"
            exec "\(installer.path)" "$@"
            """)
        let secrets = MemorySecrets()
        var environment = box.environment(secrets: secrets, restic: tool.path)
        environment.backupFolder = box.root
        var answers = box.answers(.recover, password: password)
        answers.host = "previous-mac"
        answers.wholeHome = false
        let log = TaskLog()
        try await SetupRunner(answers: answers, environment: environment).run { task, state in await log.add(task, state) }
        #expect(await log.events == SetupTask.allCases.flatMap { ["\($0) running", "\($0) done"] })
        let config = environment.existingConfig
        #expect(config.repository == box.repository.path && config.host == answers.host)
        #expect(config.passwordFile == environment.passwordFile?.path)
        let dir = environment.configDir
        let text = try String(contentsOf: dir.appending(path: "config"), encoding: .utf8)
        #expect(Setup.recoveryOnly(text) && !text.contains(password))
        let files = SetupFolderFiles(directory: dir)
        #expect(files.problems.isEmpty && files.excludes == answers.excludesText)
        #expect(files.paths?.hasPrefix("#") == true)
        #expect(!FileManager.default.fileExists(atPath: box.home.appending(path: "Library/LaunchAgents").path))
        #expect(!FileManager.default.fileExists(atPath: box.home.appending(path: "job-attempt").path))
        #expect(!FileManager.default.fileExists(atPath: Paths.Scoped(home: box.home, scope: config.scope).logDir.path))
        let cli = box.bin.appending(path: "restic-data")
        try #require(FileManager.default.isExecutableFile(atPath: cli.path))
        let after = await Shell.run(cli.path, ["snapshots", "--json", "--no-lock"], environment: box.env)
        #expect(after.status == 0 && after.output == before.output)
        #expect(after.output.contains("previous-mac"))
        let calls = try String(contentsOf: box.home.appending(path: "calls"), encoding: .utf8)
        #expect(calls == "version\ncat config --no-lock\nsnapshots --json --no-lock\n")
        #expect(await secrets.items.isEmpty)

        // A second recovery uses the password file and leaves existing selections untouched.
        let paths = "# selected\nDocuments"
        try paths.write(to: dir.appending(path: "backup-paths"), atomically: true, encoding: .utf8)
        try Data().write(to: dir.appending(path: "excludes"))
        answers.usesPasswordFile = true
        answers.password = ""
        try await SetupRunner(answers: answers, environment: environment).run { _, _ in }
        let kept = SetupFolderFiles(directory: dir)
        #expect(kept.paths == paths && kept.excludes == "")
        #expect(!FileManager.default.fileExists(atPath: box.home.appending(path: "Library/LaunchAgents").path))
    }

    @Test func recoveryDoesNotRedirectAnExistingLoginJob() async throws {
        let box = try Sandbox()
        defer { box.remove() }
        let agents = box.home.appending(path: "Library/LaunchAgents")
        try FileManager.default.createDirectory(at: agents, withIntermediateDirectories: true)
        try Data().write(to: agents.appending(path: "\(Paths.backupJob).plist"))
        let secrets = MemorySecrets()
        let environment = box.environment(secrets: secrets, restic: "/usr/bin/true")
        do {
            try await SetupRunner(answers: box.answers(.recover, password: SetupAnswers.suggestedPassword()),
                                  environment: environment).run { _, _ in }
            Issue.record("Recovery redirected an existing schedule")
        } catch {
            #expect(error.task == .repository && error.message.contains("scheduled jobs"))
        }
        #expect(!environment.existingConfig.found)
        #expect(await secrets.items.isEmpty)
    }

    @Test(arguments: ["exit 1", "print -- '- 0 \(Paths.watchdogJob)'"])
    func recoveryRequiresConfirmedInactiveJobs(_ response: String) async throws {
        let box = try Sandbox()
        defer { box.remove() }
        let secrets = MemorySecrets()
        var environment = box.environment(secrets: secrets, restic: "/usr/bin/true")
        environment.launchctl = try box.executable("launchctl", "[[ $1 == list ]] || exit 9\n" + response).path
        do {
            try await SetupRunner(answers: box.answers(.recover, password: SetupAnswers.suggestedPassword()),
                                  environment: environment).run { _, _ in }
            Issue.record("Setup proceeded without confirming that jobs were off")
        } catch {
            #expect(error.task == .repository && error.message.contains("scheduled"))
        }
        #expect(!environment.existingConfig.found)
        #expect(await secrets.attempted.isEmpty)
    }

    @MainActor @Test(arguments: ["backup-paths", "excludes"])
    func unreadableSettingsBlockRerunAndDirectSave(_ name: String) async throws {
        let box = try Sandbox()
        defer { box.remove() }
        let secrets = MemorySecrets()
        let environment = box.environment(secrets: secrets, restic: "/usr/bin/true")
        let dir = environment.configDir
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appending(path: name)
        let invalid = Data([0xff, 0xfe, 0xff])
        try invalid.write(to: url)
        let flow = SetupFlow(environment: environment, rerun: true)
        flow.step = .folders
        #expect(flow.problems.contains { $0.contains(name) })
        #expect(!flow.answers.wholeHome)
        for choice in [SetupAnswers.Choice.connect, .recover] {
            let answers = box.answers(choice, password: SetupAnswers.suggestedPassword())
            do {
                try await SetupRunner(answers: answers, environment: environment).run { _, _ in }
                Issue.record("Setup overwrote \(name)")
            } catch {
                #expect(error.task == .repository && error.message.contains(name))
            }
        }
        #expect(try Data(contentsOf: url) == invalid)
        #expect(!environment.existingConfig.found)
        #expect(await secrets.attempted.isEmpty)
        try Data().write(to: url)
        let repaired = SetupFlow(environment: environment, rerun: true)
        #expect(repaired.answers.fileProblems.isEmpty)
        if name == "excludes" {
            #expect(repaired.answers.excludes.isEmpty)
            #expect(repaired.answers.problems(for: .folders, home: box.home).isEmpty)
        }
    }

    @Test func reportsAMissingRestic() async throws {
        let box = try Sandbox()
        defer { box.remove() }
        var environment = box.environment(secrets: MemorySecrets(), restic: "/nonexistent/restic")
        environment.resticBinary = nil
        do {
            try await SetupRunner(answers: box.answers(.create, password: "long enough password"), environment: environment).run { _, _ in }
            Issue.record("setup ran without restic")
        } catch {
            #expect(error.task == .restic)
            #expect(error.message.contains("brew install restic"))
        }
    }

    @Test func setupLockStopsChangesBeforeOpeningARepository() async throws {
        let box = try Sandbox()
        defer { box.remove() }
        let secrets = MemorySecrets()
        let environment = box.environment(secrets: secrets, restic: "/usr/bin/true")
        let lock = try SettingsLock.acquire(home: box.home)
        defer { lock.release() }
        do {
            try await SetupRunner(answers: box.answers(.create, password: "test password"), environment: environment).run { _, _ in }
            Issue.record("setup continued despite the busy settings lock")
        } catch {
            #expect(error.task == .repository)
            #expect(error.message == SettingsLock.Failure.busy.localizedDescription)
        }
        #expect(await secrets.items.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: environment.configDir.path))
    }

    @Test func aFailedConfigWriteRollsBackPathsAndExcludes() throws {
        let box = try Sandbox()
        defer { box.remove() }
        let dir = box.home.appending(path: ".config")
        let paths = dir.appending(path: "backup-paths")
        let excludes = dir.appending(path: "excludes")
        try "Documents\n".write(to: paths, atomically: true, encoding: .utf8)
        try "original\n".write(to: excludes, atomically: true, encoding: .utf8)
        let staged = try StagedSettings(directory: dir, config: "new", paths: ".\n", excludes: "changed\n")
        // A directory in place of the final file makes the third rename fail.
        try FileManager.default.createDirectory(at: dir.appending(path: "config"), withIntermediateDirectories: false)
        #expect(throws: (any Error).self) { try staged.apply() }
        #expect(try String(contentsOf: paths, encoding: .utf8) == "Documents\n")
        #expect(try String(contentsOf: excludes, encoding: .utf8) == "original\n")
    }

    @Test func aReadOnlyConnectionCannotCommitOverNewSettings() async throws {
        let box = try Sandbox()
        defer { box.remove() }
        let secrets = MemorySecrets()
        let restic = box.root.appending(path: "restic")
        try """
            #!/bin/zsh
            [[ $1 == version ]] && exit 0
            print 'RESTIC_HOST=changed' > "$HOME/.config/backup-monitor/config"
            """.write(to: restic, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: restic.path)
        let environment = box.environment(secrets: secrets, restic: restic.path)
        try FileManager.default.createDirectory(at: environment.configDir, withIntermediateDirectories: true)
        do {
            try await SetupRunner(answers: box.answers(.connect, password: "test password"), environment: environment).run { _, _ in }
            Issue.record("setup overwrote the changed configuration")
        } catch {
            #expect(error.task == .repository)
            #expect(error.message.contains("changed while connecting"))
        }
        #expect(environment.existingConfig.host == "changed")
        #expect(await secrets.items.isEmpty)
    }

    @Test func setupReusesAConfiguredPasswordFileAndReportsDeferredInstall() async throws {
        let box = try Sandbox()
        defer { box.remove() }
        let secrets = MemorySecrets()
        // Stub both executables. No keychain, launchd or real repository is involved.
        let restic = box.root.appending(path: "restic")
        let installer = box.root.appending(path: "install.sh")
        try """
            #!/bin/zsh
            [[ $1 == version ]] && exit 0
            [[ $1 == cat && $RESTIC_PASSWORD_FILE == "$HOME/test-file" && -z $RESTIC_PASSWORD ]]
            """.write(to: restic, atomically: true, encoding: .utf8)
        try "#!/bin/zsh\nprint '  waiting  backup: a backup is running'\n".write(to: installer, atomically: true, encoding: .utf8)
        for tool in [restic, installer] {
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: tool.path)
        }
        let environment = SetupEnvironment(home: box.home, resticBinary: restic.path, backupFolder: box.root,
                                           secrets: secrets, loadJobs: false)
        try FileManager.default.createDirectory(at: environment.configDir, withIntermediateDirectories: true)
        let file = box.home.appending(path: "test-file")
        try "test fixture".write(to: file, atomically: true, encoding: .utf8)
        let config = "RESTIC_PASSWORD_FILE=\"$HOME/test-file\"\nRESTIC_REPOSITORY=\"/Volumes/Test\"\n"
        try config.write(to: environment.configDir.appending(path: "config"), atomically: true, encoding: .utf8)
        var answers = SetupAnswers.from(config: environment.existingConfig, paths: ".\n", excludes: "")
        #expect(answers.problems(for: .password, home: box.home).isEmpty)
        answers.password = "different test value"
        #expect(!answers.problems(for: .password, home: box.home).isEmpty)
        answers.password = ""
        do {
            try await SetupRunner(answers: answers, environment: environment).run { _, _ in }
            Issue.record("the deferred installation claimed success")
        } catch {
            #expect(error.task == .install)
            #expect(error.message == Setup.pendingMessage)
        }
        #expect(await secrets.items.isEmpty)
        #expect(try String(contentsOf: file, encoding: .utf8) == "test fixture")
        #expect(environment.existingConfig.passwordFile == file.path)
        try SettingsLock.acquire(home: box.home).release()
    }
}

/// No network, Keychain or launchd. Start with a working destination whose three services
/// already use the bare scope so same-destination changes exercise generation collisions.
@Suite struct SetupTransactions {
    struct Fixture {
        let box: SetupEndToEnd.Sandbox
        let environment: SetupEnvironment
        let secrets: MemorySecrets
        let original: [String: String]
        let configText: String
        let answers: SetupAnswers

        init(failAt: Int? = nil, failVerification: Bool = false) throws {
            let box = try SetupEndToEnd.Sandbox()
            self.box = box
            _ = try box.executable("install.sh", "[[ $1 == install && $2 == --no-load ]]")
            let repo = "s3:storage.invalid/my-backup-bucket"
            let config = BackupConfig(values: ["RESTIC_REPOSITORY": repo, "RESTIC_HOST": "my-mac"], home: box.home.path)
            let scope = config.scope.prefix(8)
            original = ["restic-data-repo-\(scope)": SetupAnswers.suggestedPassword(),
                        "restic-data-b2-id-\(scope)": "fixture-id",
                        "restic-data-b2-key-\(scope)": SetupAnswers.suggestedPassword()]
            secrets = MemorySecrets(original, failAt: failAt, failVerification: failVerification)
            environment = SetupEnvironment(home: box.home, resticBinary: "/usr/bin/true", backupFolder: box.root,
                                           secrets: secrets, loadJobs: false)
            configText = """
                # Existing destination
                RESTIC_REPOSITORY="\(repo)"
                RESTIC_HOST="my-mac"
                KEYCHAIN_REPO_PASSWORD="restic-data-repo-\(scope)"
                KEYCHAIN_B2_KEY_ID="restic-data-b2-id-\(scope)"
                KEYCHAIN_B2_KEY="restic-data-b2-key-\(scope)"

                """
            let dir = environment.configDir
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try configText.write(to: dir.appending(path: "config"), atomically: true, encoding: .utf8)
            try "Documents\n".write(to: dir.appending(path: "backup-paths"), atomically: true, encoding: .utf8)
            try Data().write(to: dir.appending(path: "excludes"))
            answers = SetupAnswers.from(config: environment.existingConfig, paths: "Documents\n", excludes: "")
        }

        func expectUnchanged() async throws {
            let dir = environment.configDir
            #expect(try String(contentsOf: dir.appending(path: "config"), encoding: .utf8) == configText)
            let files = SetupFolderFiles(directory: dir)
            #expect(files.paths == "Documents\n" && files.excludes == "")
            #expect(await secrets.items == original)
            #expect(await secrets.attempted.allSatisfy { original[$0] == nil })
        }
    }

    @Test func switchingDestinationsCopiesAllKeptSecretsAndReconnectIsANoOp() async throws {
        let fixture = try Fixture()
        defer { fixture.box.remove() }
        let environment = fixture.environment
        let previous = environment.existingConfig
        var answers = fixture.answers
        answers.otherRepository += "/second"
        answers.host = " other-mac "
        try await SetupRunner(answers: answers, environment: environment).run { _, _ in }
        let current = environment.existingConfig
        #expect(current.repository == answers.repository && current.host == "other-mac")
        let names = ["repo", "b2-id", "b2-key"].map { "restic-data-\($0)-\(current.scope.prefix(8))" }
        #expect(current.requiredKeychainItems == names)
        let after = await fixture.secrets.items
        for (old, new) in zip(previous.requiredKeychainItems, names) {
            #expect(after[old] == fixture.original[old] && after[new] == after[old])
        }
        let text = try String(contentsOf: environment.configDir.appending(path: "config"), encoding: .utf8)
        #expect(!after.values.contains { text.contains($0) })
        try await SetupRunner(answers: answers, environment: environment).run { _, _ in }
        #expect(environment.existingConfig == current)
        #expect(await fixture.secrets.attempted == names)
        #expect(await fixture.secrets.deleted.isEmpty)
    }

    @Test func recoveryKeepsItsProtectionUntilASeparateScheduledSetup() async throws {
        let fixture = try Fixture()
        defer { fixture.box.remove() }
        let environment = fixture.environment
        let file = environment.configDir.appending(path: "config")
        var answers = fixture.answers
        answers.choice = .recover
        answers.host = "previous-mac"
        try await SetupRunner(answers: answers, environment: environment).run { _, _ in }
        let protected = try String(contentsOf: file, encoding: .utf8)
        #expect(Setup.recoveryOnly(protected))
        let services = environment.existingConfig.requiredKeychainItems
        #expect(await fixture.secrets.attempted == services)
        #expect(SetupFolderFiles(directory: environment.configDir).paths == "Documents\n")
        answers.choice = .connect
        try await SetupRunner(answers: answers, environment: environment).run { _, _ in }
        #expect(!Setup.recoveryOnly(try String(contentsOf: file, encoding: .utf8)))
        #expect(await fixture.secrets.attempted == services)
    }

    @Test func rotateOnlyTheApplicationKeyAndKeepPreviousGeneration() async throws {
        let fixture = try Fixture()
        defer { fixture.box.remove() }
        var answers = fixture.answers
        answers.key = SetupAnswers.suggestedPassword()
        let previous = fixture.environment.existingConfig
        try await SetupRunner(answers: answers, environment: fixture.environment).run { _, _ in }
        let current = fixture.environment.existingConfig
        let items = await fixture.secrets.items
        for (old, new) in zip(previous.requiredKeychainItems, current.requiredKeychainItems) {
            #expect(new.hasPrefix(old + "-") && new.wholeMatch(of: /[A-Za-z0-9._-]+/) != nil)
            #expect(items[old] == fixture.original[old])
            #expect(items[new] == (old == previous.keychainKey ? answers.key : items[old]))
        }
    }

    @Test(arguments: [1, 2, 3], [true, false])
    func rollsBackEveryPartialWrite(_ failure: Int, _ sameDestination: Bool) async throws {
        let fixture = try Fixture(failAt: failure)
        defer { fixture.box.remove() }
        var answers = fixture.answers
        if !sameDestination { answers.host = "another-mac" }
        answers.key = SetupAnswers.suggestedPassword()
        do {
            try await SetupRunner(answers: answers, environment: fixture.environment).run { _, _ in }
            Issue.record("Setup committed partial credentials")
        } catch {
            #expect(error.task == .secrets)
        }
        try await fixture.expectUnchanged()
        let attempted = await fixture.secrets.attempted
        #expect(attempted.count == failure)
        #expect(await fixture.secrets.deleted == Array(attempted.dropLast().reversed()))
    }

    @Test func rollsBackTheInsertWhoseReadBackFailed() async throws {
        let fixture = try Fixture(failVerification: true)
        defer { fixture.box.remove() }
        var answers = fixture.answers
        answers.host = "other-mac"
        do {
            try await SetupRunner(answers: answers, environment: fixture.environment).run { _, _ in }
            Issue.record("Setup committed unverified credentials")
        } catch {
            #expect(error.task == .secrets)
        }
        try await fixture.expectUnchanged()
        #expect(await fixture.secrets.deleted.count == 1)
    }

    @Test func failedConfigRenameRestoresFilesAndDeletesAllNewItems() async throws {
        let fixture = try Fixture()
        defer { fixture.box.remove() }
        var answers = fixture.answers
        answers.password = SetupAnswers.suggestedPassword()
        answers.excludes = "*.tmp"
        answers.wholeHome = true
        let dir = fixture.environment.configDir
        do {
            try await SetupRunner(answers: answers, environment: fixture.environment).run { task, state in
                guard task == .settings && state == .running else { return }
                // Remove only the staged replacement so the final rename fails after both
                // folder files have changed. The original config stays in place throughout.
                do {
                    let children = try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
                    let stage = try #require(children.first { $0.lastPathComponent.hasPrefix(".settings-") })
                    try FileManager.default.removeItem(at: stage.appending(path: "config"))
                } catch { Issue.record(error) }
            }
            Issue.record("The damaged staged config was committed")
        } catch {
            #expect(error.task == .settings)
        }
        try await fixture.expectUnchanged()
        #expect(await fixture.secrets.deleted.count == 3)
    }
}

/// "Run the first backup now": on by default, and only a load-time choice, never a setting on disk.
@Suite struct FirstBackupChoice {
    @Test func onByDefault() {
        #expect(SetupAnswers(host: "mac").runFirstBackup)
    }

    @Test func installerArgumentsFollowTheChoice() {
        #expect(SetupRunner.installerArguments(loadJobs: true, runFirstBackup: true) == ["install"])
        #expect(SetupRunner.installerArguments(loadJobs: true, runFirstBackup: false) == ["install", "--no-first-run"])
        // Tests and the screenshot renderer load nothing, so the choice has nothing to skip.
        #expect(SetupRunner.installerArguments(loadJobs: false, runFirstBackup: true) == ["install", "--no-load"])
        #expect(SetupRunner.installerArguments(loadJobs: false, runFirstBackup: false) == ["install", "--no-load"])
        for first in [true, false] {
            #expect(SetupRunner.installerArguments(loadJobs: true, runFirstBackup: first, choice: .recover) == ["install", "--no-load"])
        }
    }

    @Test func notWrittenToTheConfig() {
        var answers = SetupAnswers(host: "mac")
        answers.runFirstBackup = false
        let keys = answers.configValues(home: "/Users/alex", resticBinary: "/opt/homebrew/bin/restic", passwordFile: nil).map(\.0)
        #expect(!keys.contains { $0.localizedCaseInsensitiveContains("FIRST") })
    }
}
