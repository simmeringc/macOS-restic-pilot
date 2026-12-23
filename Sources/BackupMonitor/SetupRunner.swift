import Foundation

/// Where setup keeps secrets. The backup scripts read them with /usr/bin/security, so setup
/// saves them with it too: an item that `security` created never asks before `security` reads it.
protocol SecretStore: Sendable {
    func exists(_ service: String) async -> Bool
    func read(_ service: String) async -> String?
    /// Insert only. The transaction verifies each insert and owns its rollback.
    func save(_ secret: String, service: String) async throws
    func delete(_ service: String) async throws
}

extension SecretStore {
    // The screenshot renderer has no persistent store.
    func delete(_ service: String) async throws {}
}

struct KeychainStore: SecretStore {
    enum Failure: LocalizedError {
        case notSaved(String), notDeleted(String)
        var errorDescription: String? {
            switch self {
            case .notSaved(let service): "Keychain could not save and verify \(service)."
            case .notDeleted(let service): "Keychain could not confirm removal of \(service)."
            }
        }
    }

    func exists(_ service: String) async -> Bool {
        await Shell.run("/usr/bin/security", ["find-generic-password", "-s", service]).status == 0
    }

    func read(_ service: String) async -> String? {
        let result = await Shell.run("/usr/bin/security", ["find-generic-password", "-s", service, "-w"])
        guard result.status == 0 else { return nil }
        return result.output.hasSuffix("\n") ? String(result.output.dropLast()) : result.output
    }

    /// `security -i` reads the command from stdin, so the secret never appears in a process list.
    func save(_ secret: String, service: String) async throws {
        // A copied credential may predate setup's single-line validation.
        guard !secret.contains(where: \.isNewline), !secret.contains("\0") else { throw Failure.notSaved(service) }
        let command = Self.saveCommand(secret, service: service, account: NSUserName())
        let result = await Shell.run("/usr/bin/security", ["-i"], input: Data(command.utf8))
        let output = (result.output + result.errorOutput).trimmingCharacters(in: .whitespacesAndNewlines)
        // security -i exits 0 even when a command fails; it prints "<command>: returned <code>".
        if result.status != 0 || output.contains("returned") { throw Failure.notSaved(service) }
    }

    func delete(_ service: String) async throws {
        let account = NSUserName()
        let command = Self.deleteCommand(service: service, account: account)
        _ = await Shell.run("/usr/bin/security", ["-i"], input: Data(command.utf8))
        // Interactive security can exit 0 on failure. Require errSecItemNotFound (-25300)
        // from an independent lookup, including when the item was already absent.
        let check = await Shell.run("/usr/bin/security", ["find-generic-password", "-a", account, "-s", service])
        guard check.status == 44 else { throw Failure.notDeleted(service) }
    }

    static func deleteCommand(service: String, account: String) -> String {
        "delete-generic-password -a \(quote(account)) -s \(quote(service))\n"
    }

    /// The line `security -i` runs. Inside double quotes it treats a backslash as an escape.
    static func saveCommand(_ secret: String, service: String, account: String) -> String {
        "add-generic-password -a \(quote(account)) -s \(quote(service)) -w \(quote(secret))\n"
    }

    static func quote(_ text: String) -> String {
        "\"" + text.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }
}

/// What setup acts on. `live` is this Mac; tests point it at a temporary home folder.
struct SetupEnvironment: Sendable {
    var home: URL
    var resticBinary: String?
    /// The installer and examples that ship in the app (Contents/Resources/backup).
    var backupFolder: URL?
    var secrets: any SecretStore
    /// Keep the repository password in this file instead of Keychain.
    var passwordFile: URL?
    /// Load the launchd jobs (which starts the first backup). Off in tests.
    var loadJobs = true
    /// Tests can supply a stand-in for the read-only list of registered jobs.
    var launchctl: String?

    static var live: SetupEnvironment {
        SetupEnvironment(home: Paths.home, resticBinary: findRestic(), backupFolder: Setup.installer?.deletingLastPathComponent(),
                         secrets: KeychainStore())
    }

    /// Homebrew's restic, on Apple silicon or Intel.
    static func findRestic() -> String? {
        ["/opt/homebrew/bin/restic", "/usr/local/bin/restic"].first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    var configDir: URL { home.appending(path: ".config/backup-monitor") }
    /// The settings already there (or the defaults), for the Keychain item names.
    var existingConfig: BackupConfig { BackupConfig.load(from: configDir.appending(path: "config"), home: home) }
    var homePath: String {
        var path = home.path(percentEncoded: false)
        if path.count > 1, path.hasSuffix("/") { path.removeLast() }
        return path
    }
}

/// The tasks setup runs after the last step, in order.
enum SetupTask: Int, CaseIterable, Identifiable, Sendable {
    case restic, repository, secrets, settings, install
    var id: Int { rawValue }

    func title(for choice: SetupAnswers.Choice) -> String {
        switch self {
        case .restic: "Check restic"
        case .repository: choice == .create ? "Create the repository" : "Check read-only access"
        case .secrets: "Check settings and save any new credentials"
        case .settings: "Write the settings"
        case .install: choice == .recover ? "Install tools without scheduled jobs" : "Install the backup scripts and jobs"
        }
    }
}

enum SetupTaskState: Equatable, Sendable { case waiting, running, done, failed }

/// A setup task that failed: what to do about it, and restic's or the installer's own words.
struct SetupFailure: LocalizedError, Equatable, Sendable {
    let task: SetupTask
    let message: String
    var detail = ""
    var errorDescription: String? { message }
}

/// Runs setup: checks the repository (creating it if asked), saves the secrets, writes the
/// settings and installs the scripts and jobs. Each task reports through `progress`; the first
/// failure stops the run and nothing after it is changed.
struct SetupRunner: Sendable {
    let answers: SetupAnswers
    let environment: SetupEnvironment

    typealias Progress = @Sendable (SetupTask, SetupTaskState) async -> Void

    func run(progress: Progress) async throws(SetupFailure) {
        let restic = try await step(.restic, progress) { try await checkRestic() }
        var lock: SettingsLock?
        defer { lock?.release() }
        let (keys, original) = try await step(.repository, progress) {
            let files = SetupFolderFiles(directory: environment.configDir)
            if let problem = files.problems.first ?? answers.allProblems(home: environment.home).first {
                throw SetupFailure(task: .repository, message: problem)
            }
            // Connecting is read-only and may take a while. Only init needs the lock up front.
            if answers.choice == .create { lock = try SettingsLock.acquire(home: environment.home) }
            let original = environment.existingConfig
            let keys = try await openRepository(restic: restic, config: original)
            if lock == nil { lock = try SettingsLock.acquire(home: environment.home) }
            guard environment.existingConfig == original else {
                throw SetupFailure(task: .repository, message: "The settings changed while connecting. Reopen setup to continue.")
            }
            if answers.choice == .recover { try await checkUnscheduled() }
            return (keys, original)
        }
        var written: [String] = []
        do {
            let staged = try await step(.secrets, progress) {
                let inserts = try await secretInserts(keys, original: original)
                let files = try prepareSettings(restic: restic, inserts: inserts)
                try savePasswordFile(keys)
                for item in inserts {
                    try await environment.secrets.save(item.value, service: item.service)
                    written.append(item.service)
                    guard await environment.secrets.read(item.service) == item.value else {
                        throw KeychainStore.Failure.notSaved(item.service)
                    }
                }
                return files
            }
            try await step(.settings, progress) { try staged.apply() }
        } catch {
            var remaining: [String] = []
            for service in written.reversed() {
                do { try await environment.secrets.delete(service) }
                catch { remaining.append(service) }
            }
            if !remaining.isEmpty {
                throw SetupFailure(task: error.task, message: error.message + " Some new Keychain items may remain.",
                                   detail: remaining.joined(separator: ", "))
            }
            throw error
        }
        // The committed settings own the new items now, even if the installer needs a retry.
        try await step(.install, progress) { try await install() }
    }

    private func step<T>(_ task: SetupTask, _ progress: Progress, _ body: () async throws -> T) async throws(SetupFailure) -> T {
        await progress(task, .running)
        do {
            let value = try await body()
            await progress(task, .done)
            return value
        } catch let failure as SetupFailure {
            await progress(task, .failed)
            throw failure
        } catch {
            await progress(task, .failed)
            throw SetupFailure(task: task, message: error.localizedDescription)
        }
    }

    // MARK: - Tasks

    /// --no-load cannot stop jobs already registered or plists that will run at login.
    /// Never redirect such a schedule to the repository being recovered.
    private func checkUnscheduled() async throws {
        let labels = [Paths.backupJob, Paths.watchdogJob]
        let conflict = SetupFailure(task: .repository, message: "This Mac already has scheduled jobs. Use recovery on a Mac without an installed backup schedule.")
        for label in labels {
            let plist = environment.home.appending(path: "Library/LaunchAgents/\(label).plist")
            var info = stat()
            guard lstat(plist.path, &info) != 0, errno == ENOENT else { throw conflict }
        }
        guard environment.loadJobs || environment.launchctl != nil else { return }
        let jobs = await Shell.run(environment.launchctl ?? "/bin/launchctl", ["list"])
        guard jobs.status == 0 else {
            throw SetupFailure(task: .repository, message: "Setup couldn’t verify that scheduled backups are off. Try again before recovering.")
        }
        for line in jobs.output.split(separator: "\n") {
            if let label = line.split(whereSeparator: \.isWhitespace).last, labels.contains(String(label)) { throw conflict }
        }
    }

    private func checkRestic() async throws -> String {
        guard let restic = environment.resticBinary, FileManager.default.isExecutableFile(atPath: restic) else {
            throw SetupFailure(task: .restic, message: "restic is not installed. Install it with Homebrew (brew install restic), then try again.")
        }
        let result = await Shell.run(restic, ["version"], environment: ["HOME": environment.homePath])
        guard result.status == 0 else {
            throw SetupFailure(task: .restic, message: "restic did not start.", detail: result.errorOutput)
        }
        return restic
    }

    struct Keys: Sendable { var keyID: String?; var key: String?; var password: String; var passwordFile: String? }

    /// The secrets to use: what was typed, or what Keychain already holds when a field was left empty.
    private func keys(config: BackupConfig) async throws -> Keys {
        var keys = Keys(password: answers.password)
        if let file = config.passwordFile {
            guard answers.usesPasswordFile, answers.choice != .create, answers.password.isEmpty else {
                throw SetupFailure(task: .repository, message: "This repository uses a password file. Reopen setup to connect with that file.")
            }
            keys.passwordFile = file
        } else if answers.usesPasswordFile {
            throw SetupFailure(task: .repository, message: "The password settings changed. Reopen setup to continue.")
        } else if answers.password.isEmpty, answers.passwordSaved {
            guard let saved = await environment.secrets.read(config.keychainRepoPassword) else {
                throw SetupFailure(task: .repository, message: "The saved repository password could not be read from Keychain. Enter it again.")
            }
            keys.password = saved
        }
        if answers.needsStorageKey {
            keys.keyID = answers.keyID.trimmingCharacters(in: .whitespaces)
            keys.key = answers.key
            if keys.keyID?.isEmpty ?? true, answers.keySaved { keys.keyID = await environment.secrets.read(config.keychainKeyID) }
            if keys.key?.isEmpty ?? true, answers.keySaved { keys.key = await environment.secrets.read(config.keychainKey) }
            guard keys.keyID?.isEmpty == false, keys.key?.isEmpty == false else {
                throw SetupFailure(task: .repository, message: "The saved storage key could not be read from Keychain. Enter the key ID and key again.")
            }
        }
        return keys
    }

    /// restic's environment for the repository, with the secrets passed as variables.
    func resticEnvironment(_ keys: Keys) -> [String: String] {
        var env = ["RESTIC_REPOSITORY": answers.repository, "RESTIC_PASSWORD": keys.password,
                   "RESTIC_PASSWORD_FILE": keys.passwordFile ?? "", "RESTIC_PASSWORD_COMMAND": "", "HOME": environment.homePath]
        let repo = answers.repository
        if repo.hasPrefix("s3:") {
            env["AWS_ACCESS_KEY_ID"] = keys.keyID ?? ""
            env["AWS_SECRET_ACCESS_KEY"] = keys.key ?? ""
        } else if repo.hasPrefix("b2:") {
            env["B2_ACCOUNT_ID"] = keys.keyID ?? ""
            env["B2_ACCOUNT_KEY"] = keys.key ?? ""
        }
        return env
    }

    private func openRepository(restic: String, config: BackupConfig) async throws -> Keys {
        let keys = try await keys(config: config)
        let env = resticEnvironment(keys)
        let arguments = answers.choice == .create ? ["init"] : ["cat", "config", "--no-lock"]
        let result = await Shell.run(restic, arguments, environment: env)
        guard result.status != 0 else { return keys }
        let detail = (result.errorOutput + result.output).trimmingCharacters(in: .whitespacesAndNewlines)
        throw SetupFailure(task: .repository, message: Self.explain(detail, choice: answers.choice), detail: detail)
    }

    /// restic's error in plain words, with what to do next.
    static func explain(_ output: String, choice: SetupAnswers.Choice) -> String {
        let text = output.lowercased()
        func has(_ words: String...) -> Bool { words.contains { text.contains($0) } }
        if has("config file already exists", "repository master key and config already initialized") {
            return "There is already a backup repository at this location. Go back to Welcome and choose Connect or Recover."
        }
        if has("wrong password", "no key found") { return "The password does not open this repository. Check it and try again." }
        if has("nosuchbucket", "bucket does not exist", "specified bucket does not exist") {
            return "The bucket was not found. Check its name and endpoint on the Storage step."
        }
        if has("accessdenied", "access denied", "invalidaccesskeyid", "signaturedoesnotmatch", "unauthorized", "403") {
            return "The storage refused the key. Check the key ID and key, and that the key is allowed to use this bucket."
        }
        if has("no such host", "dial tcp", "i/o timeout", "network is unreachable", "connection refused") {
            return "The storage could not be reached. Check the endpoint and the internet connection."
        }
        if has("is there a repository", "unable to open config file", "does not exist", "no such file or directory") {
            return choice != .create
                ? "No backup repository was found at this location. Check the repository on the Storage step."
                : "The repository could not be created at this location. Check that the folder or bucket exists and can be written."
        }
        return choice == .create ? "restic could not create the repository." : "restic could not open the repository."
    }

    private struct SecretInsert {
        let setting: String
        let service: String
        let value: String
    }

    private func secretInserts(_ keys: Keys, original: BackupConfig) async throws -> [SecretInsert] {
        let target = BackupConfig(values: ["RESTIC_REPOSITORY": answers.repository,
                                           "RESTIC_HOST": answers.host.trimmingCharacters(in: .whitespaces)],
                                  home: environment.homePath)
        let keyChanged = answers.needsStorageKey && (!answers.keyID.isEmpty || !answers.key.isEmpty)
        guard original.scope != target.scope || !answers.password.isEmpty || keyChanged else { return [] }

        let active = [original.keychainRepoPassword, original.keychainKeyID, original.keychainKey]
        func insert(_ setting: String, _ kind: String, _ value: String) async throws -> SecretInsert {
            let base = "restic-data-\(kind)-\(target.scope.prefix(8))"
            var service = base
            // Older generations may still be in Keychain after a prior switch or rotation.
            for _ in 0..<8 {
                if !active.contains(service), !(await environment.secrets.exists(service)) {
                    return SecretInsert(setting: setting, service: service, value: value)
                }
                service = "\(base)-\(UUID().uuidString.prefix(8).lowercased())"
            }
            throw KeychainStore.Failure.notSaved(base)
        }
        var items: [SecretInsert] = []
        if keys.passwordFile == nil && environment.passwordFile == nil {
            items.append(try await insert("KEYCHAIN_REPO_PASSWORD", "repo", keys.password))
        }
        if let id = keys.keyID, let key = keys.key {
            items.append(try await insert("KEYCHAIN_B2_KEY_ID", "b2-id", id))
            items.append(try await insert("KEYCHAIN_B2_KEY", "b2-key", key))
        }
        return items
    }

    private func savePasswordFile(_ keys: Keys) throws {
        if let file = environment.passwordFile, keys.passwordFile == nil {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data((keys.password + "\n").utf8).write(to: file, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path(percentEncoded: false))
        }
    }

    /// config (from the example, or the file already there), backup-paths and excludes.
    private func prepareSettings(restic: String, inserts: [SecretInsert]) throws -> StagedSettings {
        let dir = environment.configDir
        let files = SetupFolderFiles(directory: dir)
        if let problem = files.problems.first { throw SetupFailure(task: .secrets, message: problem) }
        let configURL = dir.appending(path: "config")
        let base = FileManager.default.fileExists(atPath: configURL.path)
            ? try String(contentsOf: configURL, encoding: .utf8)
            : environment.backupFolder.flatMap { try? String(contentsOf: $0.appending(path: "examples/config"), encoding: .utf8) } ?? ""
        var values = answers.configValues(home: environment.homePath, resticBinary: restic,
                                          passwordFile: answers.usesPasswordFile ? nil : environment.passwordFile?.path(percentEncoded: false))
        values += inserts.map { ($0.setting, $0.service) }
        let recovery = answers.choice == .recover
        if recovery || Setup.recoveryOnly(base) { values.append(("RECOVERY_ONLY", recovery ? "yes" : "no")) }
        let text = try ConfigWriter.update(base, with: values, home: environment.homePath)
        // No folders are selected implicitly on a replacement Mac. Existing files, including
        // empty excludes and custom comments, stay byte-for-byte intact.
        let paths = recovery ? (files.paths == nil ? "# Choose folders before enabling backups.\n" : nil) : answers.backupPathsText
        let excludes = recovery && files.excludes != nil ? nil : answers.excludesText
        return try StagedSettings(directory: dir, config: text, paths: paths, excludes: excludes)
    }

    /// The installer's arguments: `--no-load` for tests, `--no-first-run` to load the jobs without
    /// starting a backup at once.
    static func installerArguments(loadJobs: Bool, runFirstBackup: Bool, choice: SetupAnswers.Choice = .connect) -> [String] {
        var arguments = ["install"]
        if !loadJobs || choice == .recover { arguments.append("--no-load") }
        else if !runFirstBackup { arguments.append("--no-first-run") }
        return arguments
    }

    private func install() async throws {
        guard let installer = environment.backupFolder?.appending(path: "install.sh") else {
            throw SetupFailure(task: .install, message: "The installer is missing from the app. Download macOS Restic Pilot again.")
        }
        let arguments = Self.installerArguments(loadJobs: environment.loadJobs, runFirstBackup: answers.runFirstBackup,
                                                choice: answers.choice)
        let result = try await Setup.runInstaller(installer, arguments: arguments, home: environment.home,
                                                  recovery: answers.choice == .recover)
        guard result.status == 0 else {
            let detail = (result.output + "\n" + result.errorOutput).trimmingCharacters(in: .whitespacesAndNewlines)
            let firstError = result.errorOutput.split(separator: "\n").first { $0.contains("error:") }
                .map { $0.replacingOccurrences(of: "error:", with: "").trimmingCharacters(in: .whitespaces) }
            throw SetupFailure(task: .install, message: firstError.map { "The installer stopped: \($0)." } ?? "The installer stopped.", detail: detail)
        }
        if Setup.reloadDeferred(result.output) {
            throw SetupFailure(task: .install, message: Setup.pendingMessage)
        }
    }
}

/// Prepare every change on the same volume before replacing any live settings.
/// The caller holds SettingsLock, so the backup cannot see a partial update.
final class StagedSettings {
    private struct Change {
        let target: URL, staged: URL, previous: URL?
    }
    private let staging: URL
    private var changes: [Change] = []
    private var keepRecoveryCopy = false

    init(directory: URL, config: String?, paths: String?, excludes: String?) throws {
        let fm = FileManager.default
        staging = directory.appending(path: ".settings-\(UUID().uuidString)")
        try fm.createDirectory(at: staging, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        do {
            // Install exclusions before any wider folder selection, then switch the destination last.
            for (name, text) in [("excludes", excludes), ("backup-paths", paths), ("config", config)] {
                guard let text else { continue }
                let target = directory.appending(path: name)
                let staged = staging.appending(path: name)
                let backup = staging.appending(path: name + ".previous")
                let existed = fm.fileExists(atPath: target.path)
                if existed {
                    let attributes = try fm.attributesOfItem(atPath: target.path)
                    guard attributes[.type] as? FileAttributeType == .typeRegular, fm.isWritableFile(atPath: target.path) else {
                        throw CocoaError(.fileWriteNoPermission, userInfo: [NSFilePathErrorKey: target.path])
                    }
                    try fm.copyItem(at: target, to: backup)
                }
                try Data(text.utf8).write(to: staged, options: .withoutOverwriting)
                try fm.setAttributes([.posixPermissions: name == "config" ? 0o600 : 0o644], ofItemAtPath: staged.path)
                changes.append(Change(target: target, staged: staged, previous: existed ? backup : nil))
            }
        } catch {
            try? fm.removeItem(at: staging)
            throw error
        }
    }

    func apply() throws {
        // A file can become unreadable while the Keychain prompts are open.
        let files = SetupFolderFiles(directory: staging.deletingLastPathComponent())
        if let problem = files.problems.first { throw SetupFailure(task: .settings, message: problem) }
        func replace(_ file: URL, _ target: URL) throws {
            if rename(file.path, target.path) != 0 { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        }
        var applied: [Change] = []
        do {
            for change in changes {
                try replace(change.staged, change.target)
                applied.append(change)
            }
        } catch {
            for change in applied.reversed() {
                do {
                    if let previous = change.previous { try replace(previous, change.target) }
                    else { try FileManager.default.removeItem(at: change.target) }
                } catch { keepRecoveryCopy = true }
            }
            if keepRecoveryCopy {
                throw NSError(domain: NSCocoaErrorDomain, code: CocoaError.fileWriteUnknown.rawValue,
                              userInfo: [NSLocalizedDescriptionKey: "Could not restore all settings. Recovery copies remain in \(staging.path)."])
            }
            throw error
        }
    }

    deinit {
        if !keepRecoveryCopy { try? FileManager.default.removeItem(at: staging) }
    }
}
