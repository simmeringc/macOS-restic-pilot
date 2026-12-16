import Foundation
import Testing
@testable import BackupMonitor

@Suite @MainActor struct SecondaryArchiveTests {
    private final class Fixture {
        let home = FileManager.default.temporaryDirectory.appending(path: "secondary-\(UUID().uuidString)")
        var directory: URL { SecondaryArchiveConfig.directory(home) }
        var settings: URL { directory.appending(path: "secondary-config") }
        var file: URL { home.appending(path: "password") }
        var drive: URL { home.appending(path: "local drive") }
        var repo: URL { drive.appending(path: "archive") }
        let primary: BackupConfig

        init() throws {
            try FileManager.default.createDirectory(at: SecondaryArchiveConfig.directory(home), withIntermediateDirectories: true)
            let text = """
                RESTIC_HOST="primary-host"
                RESTIC_REPOSITORY="$HOME/scheduled"
                KEYCHAIN_REPO_PASSWORD="scheduled-service"
                RESTIC_PASSWORD_FILE="$HOME/primary-password"
                """
            try text.write(to: SecondaryArchiveConfig.directory(home).appending(path: "config"), atomically: true, encoding: .utf8)
            primary = try SecondaryArchiveConfig.primary(home: home)
            try SecondaryArchiveConfig().generatePassword(at: file)
        }

        deinit { try? FileManager.default.removeItem(at: home) }

        func config() -> SecondaryArchiveConfig {
            .init(enabled: true, repository: repo.path, host: "local-host", passwordFile: file.path,
                  resticBinary: primary.resticBinary)
        }

        func prepare() throws {
            try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
            try Data().write(to: repo.appending(path: "config"))
            try config().save(home: home, primary: primary)
        }

        @MainActor func model() -> BackupModel {
            BackupModel(dependencies: .init(home: home, loadConfig: { [primary] in primary }), startLoop: false)
        }
    }

    @Test func privateSettingsAndPassword() throws {
        let f = try Fixture()
        let primary = f.directory.appending(path: "config")
        let original = try Data(contentsOf: primary)
        let defaults = try SecondaryArchiveConfig.load(home: f.home, primary: f.primary)
        #expect(!defaults.enabled)
        #expect(defaults.host == "primary-host")
        #expect(defaults.resticBinary == f.primary.resticBinary)
        #expect(defaults.keychainRepoPassword == "restic-data-secondary-repo")
        var config = f.config()
        config.pathsFile = f.home.appending(path: "custom roots").path
        config.excludes = f.home.appending(path: "custom excludes").path
        try config.save(home: f.home, primary: f.primary)
        #expect(try SecondaryArchiveConfig.load(home: f.home, primary: f.primary) == config)
        #expect(try String(contentsOf: f.settings, encoding: .utf8).contains("$HOME/local drive/archive"))
        for file in [f.settings, f.file] {
            let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
            #expect(attributes[.posixPermissions] as? Int == 0o600)
        }
        let generated = try Data(contentsOf: f.file)
        #expect(!generated.isEmpty)
        #expect(throws: (any Error).self) { try config.generatePassword(at: f.file) }
        #expect(try Data(contentsOf: f.file) == generated)
        config.enabled = false
        try config.save(home: f.home, primary: f.primary)
        #expect(try SecondaryArchiveConfig.load(home: f.home, primary: f.primary) == config)
        #expect(try Data(contentsOf: primary) == original)
    }

    @Test func shellScopeAndHomeExpansion() async throws {
        let f = try Fixture()
        try """
            SECONDARY_ENABLED="yes"
            SECONDARY_REPOSITORY="~/local drive/archive"
            SECONDARY_PASSWORD_FILE="${HOME}/password"
            """.write(to: f.settings, atomically: true, encoding: .utf8)
        let config = try SecondaryArchiveConfig.load(home: f.home, primary: f.primary)
        #expect(config.repository == f.repo.path)
        #expect(config.passwordFile == f.file.path)
        let hash = await Shell.run("/usr/bin/shasum", ["-a", "256"], input: Data((f.repo.path + "\0primary-host").utf8))
        #expect(hash.status == 0)
        #expect(config.scope == String(hash.output.prefix(64)))
    }

    @Test func isolatedDestinationAndCredentials() throws {
        let f = try Fixture()
        var config = f.config()
        let alias = f.home.appending(path: "alias")
        try FileManager.default.createDirectory(atPath: f.primary.repository, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: alias.path, withDestinationPath: f.primary.repository)
        for invalid in ["", "relative", "b2:example", "sftp:example", "rest:example", "s3:example",
                        f.primary.repository, alias.path, f.home.path + "/other/../scheduled"] {
            config.repository = invalid
            #expect(throws: (any Error).self) { try config.validate(primary: f.primary) }
        }
        config = f.config()
        config.passwordFile = f.primary.passwordFile!
        #expect(throws: (any Error).self) { try config.validate(primary: f.primary) }
        config.passwordFile = ""
        for name in [f.primary.keychainRepoPassword, f.primary.keychainKey, f.primary.keychainKeyID] {
            config.keychainRepoPassword = name
            #expect(throws: (any Error).self) { try config.validate(primary: f.primary) }
        }
        config = f.config()
        config.host = "unsafe\nvalue"
        #expect(throws: (any Error).self) { try config.save(home: f.home, primary: f.primary) }
        #expect(!FileManager.default.fileExists(atPath: f.settings.path))
    }

    @Test func mountStatesAndPermissions() throws {
        let f = try Fixture()
        var config = f.config()
        #expect(SecondaryArchiveConfig().mountState(primary: f.primary) == .notConfigured)
        config.repository = "/Volumes/Example Disk/folder/archive"
        #expect(config.effectiveMountPath == "/Volumes/Example Disk")
        config = f.config()
        #expect(config.effectiveMountPath == f.drive.resolvingSymlinksInPath().path)
        #expect(config.mountState(primary: f.primary) == .disconnected)
        try f.prepare()
        #expect(config.mountState(primary: f.primary) == .available)
        let unsafe = f.repo.appending(path: "password")
        #expect(throws: (any Error).self) { try config.generatePassword(at: unsafe) }
        #expect(!FileManager.default.fileExists(atPath: unsafe.path))
        config.mountPath = f.home.appending(path: "missing").path
        #expect(config.mountState(primary: f.primary) == .disconnected)
        config.mountPath = f.drive.path
        #expect(config.mountState(primary: f.primary) == .available)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: f.file.path)
        if case .invalid(let reason) = config.mountState(primary: f.primary) {
            #expect(reason.contains("0600"))
        } else { Issue.record("Unsafe password file accepted") }
        try FileManager.default.setAttributes([.posixPermissions: 0o666], ofItemAtPath: f.settings.path)
        #expect(throws: (any Error).self) { try SecondaryArchiveConfig.load(home: f.home, primary: f.primary) }
    }

    @Test func scopedEvidence() throws {
        let f = try Fixture()
        var config = f.config()
        let paths = Paths.Scoped(home: f.home, scope: "secondary-" + config.scope)
        try FileManager.default.createDirectory(at: paths.logDir, withIntermediateDirectories: true)
        try "12345\n".write(to: paths.lastSuccess, atomically: true, encoding: .utf8)
        try "2026-01-01 00:00 START secondary backup\n2026-01-01 00:01 OK snapshot abc123ef\n"
            .write(to: paths.statusLog, atomically: true, encoding: .utf8)
        let history = config.history(home: f.home)
        #expect(history.latest?.detail == "snapshot abc123ef")
        #expect(history.lastSuccess == Date(timeIntervalSince1970: 12345))
        config.host = "another-host"
        #expect(config.history(home: f.home).latest == nil)
        #expect(config.history(home: f.home).lastSuccess == nil)
    }

    @Test func commandsPinScopeAndPreferInstalledTool() async throws {
        let f = try Fixture()
        try f.prepare()
        let installed = f.home.appending(path: ".local/bin/restic-data-secondary")
        let bundled = f.home.appending(path: "backup/bin/restic-data-secondary")
        func stub(_ url: URL) throws {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data().write(to: url)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
        }
        try stub(bundled)
        var commands: [[String]] = []
        let runner = SecondaryArchiveRunner(home: f.home, resources: f.home, run: { executable, arguments, environment in
            #expect(environment["HOME"] == f.home.path)
            #expect(environment["BACKUP_MONITOR_CONFIG_DIR"] == f.directory.path)
            #expect(environment["BM_EXPECTED_SECONDARY_SCOPE"] == f.config().scope)
            commands.append([executable] + arguments)
            return .init(status: 0, output: "Done", errorOutput: "")
        })
        await runner.checkMount()
        await runner.execute(.dryRun)
        try stub(installed)
        await runner.execute(.backup)
        #expect(commands == [[bundled.path, "backup", "--dry-run"], [installed.path, "backup"]])
        #expect(runner.message == "Done" && !runner.busy)
        var disabled = runner.config
        disabled.enabled = false
        try await runner.save(disabled)
        await runner.execute(.backup)
        #expect(commands.count == 2 && runner.problem != nil)
    }

    @Test(.enabled(if: SetupEnvironment.findRestic() != nil))
    func bundledScriptThroughRestore() async throws {
        let f = try Fixture()
        let binary = try #require(SetupEnvironment.findRestic())
        let wrapper = f.home.appending(path: "test-restic")
        // Keep the browser's restic cache in the same sandbox as the CLI's.
        try """
            #!/bin/zsh -f
            export HOME="${0:A:h}" RESTIC_CACHE_DIR="${0:A:h}/cache"
            unset RESTIC_PASSWORD RESTIC_PASSWORD_COMMAND RESTIC_REPOSITORY_FILE
            exec "\(binary)" "$@"
            """.write(to: wrapper, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: wrapper.path)
        try FileManager.default.createDirectory(at: f.drive, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: f.home.appending(path: "files"), withIntermediateDirectories: true)
        try Data("sample".utf8).write(to: f.home.appending(path: "files/document"))
        try Data("files\n".utf8).write(to: f.directory.appending(path: "backup-paths"))
        try Data().write(to: f.directory.appending(path: "excludes"))
        var draft = f.config()
        draft.resticBinary = wrapper.path
        let root = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let runner = SecondaryArchiveRunner(home: f.home, resources: root)
        await runner.checkMount()
        try await runner.save(draft)
        await runner.execute(.initialize)
        try #require(runner.initialized && runner.problem == nil)
        await runner.execute(.dryRun)
        #expect(runner.history.lastSuccess == nil && runner.problem == nil)
        await runner.execute(.backup)
        try #require(runner.history.lastSuccess != nil && runner.problem == nil)
        let model = f.model()
        await runner.browse(in: model)
        #expect(model.requestedSection == .restore && model.snapshots.count == 1)
        #expect(model.snapshots.first?.source?.folder.path == f.repo.path)
        #expect(model.snapshots.first?.hostname == draft.host)
    }

    @Test func browsePreservesPrimaryAndRoutesToRestore() async throws {
        let f = try Fixture()
        try f.prepare()
        let model = f.model()
        let original = model.restoreScope
        let runner = SecondaryArchiveRunner(home: f.home, inventory: { source in
            #expect(source.folder.path == f.repo.path)
            #expect(source.passwordFile.path == f.file.path)
            #expect(source.binary == f.primary.resticBinary)
            return ["other", "local-host"].map {
                Snapshot(source: source, id: $0, shortID: $0, time: .now, hostname: $0, paths: ["/"], tags: nil, summary: nil)
            }
        })
        await runner.checkMount()
        await runner.browse(in: model)
        #expect(model.requestedSection == .restore)
        #expect(model.archive?.folder.path == f.repo.path)
        #expect(model.extraSnapshots.count == 2 && model.hostOverride == "local-host")
        #expect(model.snapshots.first?.source == model.archive)
        #expect(model.restoreScope == original && model.inventory.isEmpty)
        model.usePrimary()
        #expect(model.archive == nil && model.host == "primary-host")
    }

    @Test func browseFailuresLeaveRecoverySourceAlone() async throws {
        let f = try Fixture()
        try f.config().save(home: f.home, primary: f.primary)
        let model = f.model()
        var calls = 0
        let runner = SecondaryArchiveRunner(home: f.home, inventory: { _ in calls += 1; return [] })
        await runner.checkMount()
        await runner.browse(in: model)
        #expect(runner.problem?.contains("disconnected") == true)
        try FileManager.default.createDirectory(at: f.drive, withIntermediateDirectories: true)
        await runner.checkMount()
        await runner.browse(in: model)
        #expect(runner.problem?.contains("Initialize") == true)
        try f.prepare()
        await runner.checkMount()
        await runner.browse(in: model)
        #expect(runner.problem?.contains("No snapshots") == true)
        var keychain = f.config()
        keychain.passwordFile = ""
        try await runner.save(keychain)
        await runner.browse(in: model)
        #expect(runner.problem?.contains("password file") == true)
        #expect(calls == 1 && model.archive == nil && model.requestedSection == nil)
    }

    @Test func changedDestinationDoesNotRedirectRestore() async throws {
        let f = try Fixture()
        try f.prepare()
        let model = f.model()
        let runner = SecondaryArchiveRunner(home: f.home, inventory: { source in
            var changed = f.config()
            changed.host = "different-host"
            try changed.save(home: f.home, primary: f.primary)
            return [Snapshot(source: source, id: "sample", shortID: "sample", time: .now, hostname: "local-host",
                             paths: ["/"], tags: nil, summary: nil)]
        })
        await runner.checkMount()
        await runner.browse(in: model)
        #expect(model.archive == nil && model.requestedSection == nil)
        #expect(runner.config.host == "different-host" && !runner.busy)
        #expect(runner.problem?.contains("changed") == true)
    }
}
