import CryptoKit
import Darwin
import Foundation
import Observation

struct SecondaryArchiveConfig: Equatable, Sendable {
    enum MountState: Equatable, Sendable {
        case notConfigured, available, disconnected, invalid(String)
    }

    var enabled = false
    var repository = ""
    var mountPath = ""
    var host = ""
    var passwordFile = ""
    var keychainRepoPassword = "restic-data-secondary-repo"
    var resticBinary = ""
    var pathsFile = ""
    var excludes = ""

    var scope: String {
        SHA256.hash(data: Data((repository + "\0" + host).utf8)).map { String(format: "%02x", $0) }.joined()
    }

    static func directory(_ home: URL) -> URL { home.appending(path: ".config/backup-monitor") }

    private static func safeFile(_ path: String, forbidden: mode_t) -> Bool {
        var info = stat()
        return stat(path, &info) == 0 && info.st_mode & S_IFMT == S_IFREG && info.st_uid == getuid()
            && info.st_mode & forbidden == 0 && access(path, R_OK) == 0
    }

    private static func settings(_ url: URL, home: URL) throws -> [String: String] {
        var info = stat()
        if lstat(url.path, &info) != 0 && errno == ENOENT { return [:] }
        guard safeFile(url.path, forbidden: 0o022) else {
            throw Restic.Failure.command("Check ownership and permissions on \(url.lastPathComponent). Use mode 0600.")
        }
        let text = try String(contentsOf: url, encoding: .utf8)
        var values: [String: String] = [:]
        for line in text.split(whereSeparator: \.isNewline) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed.hasPrefix("#") { continue }
            guard let assignment = BackupConfig.parse(trimmed, home: home.path).first else {
                throw Restic.Failure.command("Expected plain assignments in \(url.lastPathComponent).")
            }
            values[assignment.key] = assignment.value
        }
        return values
    }

    static func primary(home: URL) throws -> BackupConfig {
        let values = try settings(directory(home).appending(path: "config"), home: home)
        return BackupConfig(values: values, home: home.path)
    }

    static func load(home: URL, primary: BackupConfig) throws -> Self {
        let values = try settings(directory(home).appending(path: "secondary-config"), home: home)
        func value(_ key: String, _ fallback: String = "") -> String {
            guard let value = values["SECONDARY_" + key], !value.isEmpty else { return fallback }
            return value
        }
        guard values.keys.allSatisfy({ $0.hasPrefix("SECONDARY_") }) else {
            throw Restic.Failure.command("Unexpected setting in secondary-config.")
        }
        guard ["yes", "no"].contains(value("ENABLED", "no")) else {
            throw Restic.Failure.command("Set SECONDARY_ENABLED to yes or no.")
        }
        return Self(enabled: value("ENABLED") == "yes", repository: value("REPOSITORY"),
                    mountPath: value("MOUNT_PATH"), host: value("HOST", primary.host),
                    passwordFile: value("PASSWORD_FILE"),
                    keychainRepoPassword: value("KEYCHAIN_REPO_PASSWORD", "restic-data-secondary-repo"),
                    resticBinary: value("RESTIC_BIN", primary.resticBinary),
                    pathsFile: value("PATHS_FILE"), excludes: value("EXCLUDES"))
    }

    func save(home: URL, primary: BackupConfig) throws {
        try validate(primary: primary)
        let file = Self.directory(home).appending(path: "secondary-config")
        let existing = try BackupConfig.settingsText(at: file) ?? ""
        let fields = [
            ("SECONDARY_ENABLED", enabled ? "yes" : "no"), ("SECONDARY_REPOSITORY", repository),
            ("SECONDARY_MOUNT_PATH", mountPath), ("SECONDARY_HOST", host),
            ("SECONDARY_PASSWORD_FILE", passwordFile), ("SECONDARY_KEYCHAIN_REPO_PASSWORD", keychainRepoPassword),
            ("SECONDARY_RESTIC_BIN", resticBinary), ("SECONDARY_PATHS_FILE", pathsFile), ("SECONDARY_EXCLUDES", excludes)
        ]
        let text = try ConfigWriter.update(existing, with: fields, home: home.path)
        try FileManager.default.createDirectory(at: Self.directory(home), withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let staged = Self.directory(home).appending(path: ".secondary-\(UUID().uuidString)")
        try Self.writePrivate(text, to: staged)
        guard rename(staged.path, file.path) == 0 else {
            try? FileManager.default.removeItem(at: staged)
            throw CocoaError(.fileWriteUnknown)
        }
    }

    /// Create with private permissions from the first byte. Never replace an existing password.
    private static func writePrivate(_ text: String, to file: URL) throws {
        let fd = open(file.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard fd >= 0 else {
            if errno == EEXIST { throw CocoaError(.fileWriteFileExists) }
            throw CocoaError(.fileWriteUnknown)
        }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        do {
            try handle.write(contentsOf: Data(text.utf8))
            try handle.close()
        } catch {
            try? FileManager.default.removeItem(at: file)
            throw error
        }
    }

    func generatePassword(at file: URL) throws {
        try checkPasswordLocation(file.path)
        try Self.writePrivate(SetupAnswers.suggestedPassword() + "\n", to: file)
    }

    private func checkPasswordLocation(_ path: String) throws {
        guard !repository.isEmpty else { return }
        let folder = URL(filePath: repository).resolvingSymlinksInPath().path
        if URL(filePath: path).resolvingSymlinksInPath().path.hasPrefix(folder + "/") {
            throw Restic.Failure.command("Keep the password file outside the archive.")
        }
    }

    private func sameFile(_ a: String, _ b: String) -> Bool {
        guard !b.isEmpty else { return false }
        if URL(filePath: a).resolvingSymlinksInPath().path == URL(filePath: b).resolvingSymlinksInPath().path { return true }
        var left = stat(), right = stat()
        return stat(a, &left) == 0 && stat(b, &right) == 0 && left.st_dev == right.st_dev && left.st_ino == right.st_ino
    }

    func validate(primary: BackupConfig) throws {
        guard repository.hasPrefix("/"), [mountPath, passwordFile, resticBinary, pathsFile, excludes]
            .allSatisfy({ $0.isEmpty || $0.hasPrefix("/") }) else {
            throw Restic.Failure.command("Choose a local repository and use absolute file paths.")
        }
        let other = primary.repository
        guard !sameFile(repository, other.hasPrefix("local:") ? String(other.dropFirst(6)) : other) else {
            throw Restic.Failure.command("Choose a different folder from the scheduled repository.")
        }
        if passwordFile.isEmpty {
            guard keychainRepoPassword.wholeMatch(of: /[a-zA-Z0-9_.-]+/) != nil,
                  ![primary.keychainRepoPassword, primary.keychainKey, primary.keychainKeyID].contains(keychainRepoPassword) else {
                throw Restic.Failure.command("Use a separate Keychain item for the local archive.")
            }
        } else {
            try checkPasswordLocation(passwordFile)
            if sameFile(passwordFile, primary.passwordFile ?? "") {
                throw Restic.Failure.command("Use a separate password file for the local archive.")
            }
        }
    }

    var passwordProblem: String? {
        if passwordFile.isEmpty || Self.safeFile(passwordFile, forbidden: 0o077) { return nil }
        return "Choose a readable password file you own with mode 0600."
    }

    private static func volumeRoot(_ url: URL) -> String? {
        let parts = url.pathComponents
        guard parts.count >= 3, parts[1] == "Volumes" else { return nil }
        return "/Volumes/" + parts[2]
    }

    private var inferredMount: String {
        let folder = URL(filePath: repository).resolvingSymlinksInPath()
        return Self.volumeRoot(folder) ?? folder.deletingLastPathComponent().path
    }

    var effectiveMountPath: String { mountPath.isEmpty ? inferredMount : mountPath }

    private func accessible(_ path: String) -> Bool {
        var info = stat()
        guard stat(path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
              access(path, R_OK | W_OK | X_OK) == 0 else { return false }
        guard let volume = Self.volumeRoot(URL(filePath: path).resolvingSymlinksInPath()) else { return true }
        var parent = stat()
        return stat(volume, &info) == 0 && stat("/Volumes", &parent) == 0 && info.st_dev != parent.st_dev
    }

    func mountState(primary: BackupConfig) -> MountState {
        guard enabled else { return .notConfigured }
        do { try validate(primary: primary) } catch { return .invalid(error.localizedDescription) }
        guard accessible(inferredMount), mountPath.isEmpty || accessible(mountPath) else { return .disconnected }
        if let passwordProblem { return .invalid(passwordProblem) }
        return .available
    }

    struct History: Sendable {
        var latest: RunRecord?
        var lastSuccess: Date?
    }

    func history(home: URL) -> History {
        let paths = Paths.Scoped(home: home, scope: "secondary-" + scope)
        let marker = try? String(contentsOf: paths.lastSuccess, encoding: .utf8)
        let time = marker.flatMap { TimeInterval($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
        let events = try? String(contentsOf: paths.statusLog, encoding: .utf8)
        let last = events?.split(separator: "\n").last.map(String.init) ?? ""
        return History(latest: RunRecord.parseLines(last).last, lastSuccess: time.map(Date.init(timeIntervalSince1970:)))
    }
}

@MainActor @Observable
final class SecondaryArchiveRunner {
    typealias Command = @MainActor (String, [String], [String: String]) async -> Shell.Result
    typealias Inventory = @MainActor (LocalArchive) async throws -> [Snapshot]

    enum Action {
        case initialize, backup, dryRun
        var arguments: [String] {
            switch self {
            case .initialize: ["init"]
            case .backup: ["backup"]
            case .dryRun: ["backup", "--dry-run"]
            }
        }
    }

    private let home: URL
    private let resources: URL?
    private let run: Command
    private let inventory: Inventory
    private(set) var config = SecondaryArchiveConfig()
    private(set) var mount: SecondaryArchiveConfig.MountState = .notConfigured
    private(set) var initialized = false
    private(set) var history = SecondaryArchiveConfig.History()
    private(set) var busy = false
    private(set) var externalRun = false
    private(set) var message: String?
    private(set) var problem: String?
    private var revision = 0

    init(home: URL = Paths.home, resources: URL? = Bundle.main.resourceURL,
         run: @escaping Command = { await Shell.run($0, $1, environment: $2) },
         inventory: @escaping Inventory = { try await Restic.snapshots(source: $0) }) {
        self.home = home
        self.resources = resources
        self.run = run
        self.inventory = inventory
    }

    private struct Report: Sendable {
        let config: SecondaryArchiveConfig
        let mount: SecondaryArchiveConfig.MountState
        let initialized: Bool
        let history: SecondaryArchiveConfig.History
        let running: Bool

        init(home: URL) throws {
            let primary = try SecondaryArchiveConfig.primary(home: home)
            config = try SecondaryArchiveConfig.load(home: home, primary: primary)
            mount = config.mountState(primary: primary)
            initialized = mount == .available && FileManager.default.fileExists(atPath: config.repository + "/config")
            history = config.repository.isEmpty ? .init() : config.history(home: home)
            let lock = home.appending(path: "Library/Logs/restic-data/.running-secondary")
            let fd = open(lock.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
            defer { if fd >= 0 { close(fd) } }
            running = fd >= 0 && lockf(fd, F_TEST, 0) != 0 && (errno == EAGAIN || errno == EACCES)
        }
    }

    private func apply(_ report: Report) {
        if config != report.config || mount != report.mount { message = nil; problem = nil }
        config = report.config
        mount = report.mount
        initialized = report.initialized
        history = report.history
        externalRun = report.running
    }

    /// An ejected or slow drive must not stall window updates.
    func checkMount(manual: Bool = false) async {
        guard !busy else { return }
        revision += 1
        let request = revision
        let result = await Task.detached { [home] in Result { try Report(home: home) } }.value
        guard request == revision, !busy else { return }
        if manual { message = nil; problem = nil }
        switch result {
        case .success(let report):
            apply(report)
            if manual && mount == .available { message = "Drive connected." }
        case .failure(let error):
            mount = .invalid(error.localizedDescription)
            initialized = false
            externalRun = false
            message = nil
        }
    }

    func save(_ draft: SecondaryArchiveConfig) async throws {
        guard !busy, !externalRun else { throw SettingsLock.Failure.busy }
        busy = true
        revision += 1
        defer { busy = false }
        let report = try await Task.detached { [home, config] in
            let current = try Report(home: home)
            guard !current.running else { throw SettingsLock.Failure.busy }
            guard current.config == config else { throw Restic.Failure.command("Settings changed. Reopen Configure and try again.") }
            let primary = try SecondaryArchiveConfig.primary(home: home)
            if draft.enabled, let issue = draft.passwordProblem { throw Restic.Failure.command(issue) }
            try draft.save(home: home, primary: primary)
            return try Report(home: home)
        }.value
        apply(report)
        message = nil
        problem = nil
    }

    private func perform(_ operation: (SecondaryArchiveConfig) async throws -> Void) async {
        guard !busy, !externalRun else { return }
        busy = true
        revision += 1
        message = nil
        problem = nil
        var failure: String?
        do {
            let report = try await Task.detached { [home] in try Report(home: home) }.value
            guard !report.running else { throw SettingsLock.Failure.busy }
            guard report.config == config else { throw Restic.Failure.command("Settings changed. Check the destination again.") }
            apply(report)
            switch report.mount {
            case .available: break
            case .disconnected: throw Restic.Failure.command("Drive disconnected. Reconnect the local archive.")
            case .notConfigured: throw Restic.Failure.command("Configure and enable the local archive first.")
            case .invalid(let error): throw Restic.Failure.command(error)
            }
            try Task.checkCancellation()
            try await operation(report.config)
        } catch { failure = error.localizedDescription }
        busy = false
        let refresh = revision + 1
        await checkMount()
        if revision == refresh { problem = failure }
    }

    func execute(_ action: Action) async {
        await perform { config in
            let installed = home.appending(path: ".local/bin/restic-data-secondary")
            let bundled = resources?.appending(path: "backup/bin/restic-data-secondary")
            guard let script = [installed, bundled].compactMap({ $0 }).first(where: {
                FileManager.default.isExecutableFile(atPath: $0.path)
            }) else { throw Restic.Failure.command("Install or update the backup scripts in Schedule.") }
            let environment = ["HOME": home.path, "BACKUP_MONITOR_CONFIG_DIR": SecondaryArchiveConfig.directory(home).path,
                               "BM_EXPECTED_SECONDARY_SCOPE": config.scope]
            let result = await run(script.path, action.arguments, environment)
            try Task.checkCancellation()
            guard result.status == 0 else {
                throw Restic.Failure.command(result.errorOutput.split(separator: "\n").last.map(String.init)
                                             ?? "Local archive command exited \(result.status).")
            }
            message = result.output.split(separator: "\n").last.map(String.init)
        }
    }

    func browse(in model: BackupModel) async {
        guard model.restoreJob == nil else { return }
        let originalScope = model.restoreScope
        await perform { config in
            guard !config.passwordFile.isEmpty else {
                throw Restic.Failure.command("Browsing requires a password file. Choose one in Configure.")
            }
            guard initialized else { throw Restic.Failure.command("Initialize the repository in Configure first.") }
            let source = LocalArchive(folder: URL(filePath: config.repository),
                                      passwordFile: URL(filePath: config.passwordFile), binary: config.resticBinary)
            let list = try await inventory(source)
            let latest = try await Task.detached { [home] in try Report(home: home) }.value
            try Task.checkCancellation()
            guard let first = list.first else { throw Restic.Failure.command("No snapshots yet. Run a local backup first.") }
            guard latest.config == config, latest.initialized else {
                throw Restic.Failure.command("Archive settings or drive changed. Check the mount again.")
            }
            guard originalScope == model.restoreScope, model.restoreJob == nil else { return }
            model.extraSnapshots = list
            model.archive = source
            model.hostOverride = list.contains { $0.hostname == config.host } ? config.host : first.hostname
            model.requestedSnapshotID = nil
            model.revealPath = nil
            model.requestedSection = .restore
        }
    }
}
