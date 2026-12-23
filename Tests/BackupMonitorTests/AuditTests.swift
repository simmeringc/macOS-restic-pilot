import Testing
import UserNotifications
@testable import BackupMonitor

/// Backup alerts are notifications: Security must say when macOS would drop them.
@Suite struct NotificationPermission {
    @Test func allowedPasses() {
        #expect(Audit.notificationItem(.authorized).status == .pass)
        #expect(Audit.notificationItem(.provisional).status == .pass)
    }

    @Test func deniedFailsWithTheFix() {
        let item = Audit.notificationItem(.denied)
        #expect(item.status == .fail)
        #expect(item.detail.contains("System Settings > Notifications > macOS Restic Pilot"))
    }

    @Test func notAskedYetWarns() {
        #expect(Audit.notificationItem(.notDetermined).status == .warn)
        #expect(Audit.notificationItem(nil).status == .warn)
    }
}

/// Full Disk Access is proven by a snapshot that had to read Desktop: one listing Desktop itself
/// (folder-list backup) or the whole home folder.
@Suite struct ProtectedFolderProof {
    private let home = URL(filePath: "/Users/me")

    @Test func folderListOrWholeHome() {
        #expect(Audit.readsProtectedFolders(["/Users/me/data", "/Users/me/Desktop"], home: home))
        #expect(Audit.readsProtectedFolders(["/Users/me"], home: URL(filePath: "/Users/me/")))
        #expect(!Audit.readsProtectedFolders(["/Users/me/data"], home: home))
    }
}

/// Alerts only come from this Mac, so Security always warns that nothing off the Mac watches it.
@Suite struct OffMacAlerts {
    @Test func staticWarningWithAFix() {
        let item = Audit.offMacAlerts
        #expect(item.status == .warn && item.title == "No off-Mac alerts")
        #expect(item.detail.contains("asleep") && item.detail.contains("Fix:"))
    }
}

/// The tool access rules check reads a coding tool's settings file. With no such file there is
/// nothing to check, so the item is absent rather than failed.
@Suite struct ToolAccessRules {
    private func settings(_ json: String?) throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appending(path: "bm-tool-rules-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appending(path: "settings.json")
        if let json { try Data(json.utf8).write(to: file) }
        return file
    }

    @Test func noSettingsFileHidesTheCheck() throws {
        #expect(Audit.toolAccessRules(settings: try settings(nil)) == nil)
    }

    @Test func allRulesPresentPasses() throws {
        let file = try settings(#"{"permissions":{"deny":["Bash(restic-data forget*)","Bash(restic-data prune*)","Bash(security find-generic-password*)"]}}"#)
        let item = try #require(Audit.toolAccessRules(settings: file))
        #expect(item.status == .pass)
        #expect(item.title == "Tool access rules")
        #expect(item.detail.contains("keep coding tools from pruning the backups or reading the backup credentials"))
    }

    @Test func missingRulesFailAndNameThem() throws {
        let file = try settings(#"{"permissions":{"deny":["Bash(restic-data forget*)"]}}"#)
        let item = try #require(Audit.toolAccessRules(settings: file))
        #expect(item.status == .fail)
        #expect(item.detail.contains("Bash(security find-generic-password*)"))
        #expect(!item.detail.contains("Bash(restic-data forget*)"))
    }

    @Test func aSettingsFileWithoutPermissionsFails() throws {
        let item = try #require(Audit.toolAccessRules(settings: try settings("{}")))
        #expect(item.status == .fail)
    }
}

/// The audit talks to Backblaze only for Backblaze repositories, and asks Keychain only for the
/// items the repository type needs.
@Suite struct StorageAwareAudit {
    private func config(_ repository: String, extra: [String: String] = [:]) -> BackupConfig {
        BackupConfig(values: ["RESTIC_REPOSITORY": repository].merging(extra) { $1 }, home: "/Users/alex")
    }

    @Test func onlyBackblazeRepositoriesUseTheB2Api() {
        #expect(config("s3:s3.us-west-004.backblazeb2.com/bucket").isBackblaze)
        #expect(config("b2:bucket:path").isBackblaze)
        #expect(!config("s3:s3.amazonaws.com/bucket").isBackblaze)
        #expect(!config("s3:https://backblazeb2.com@storage.example.org/bucket").isBackblaze)
        #expect(!config("s3:storage.example.org/prefix/backblazeb2.com").isBackblaze)
        #expect(config("s3:https://S3.US-WEST-004.BACKBLAZEB2.COM:443/bucket").isBackblaze)
        #expect(!config("s3:https://minio.example.com/bucket").isBackblaze)
        #expect(!config("/Volumes/Backup").isBackblaze)
        #expect(!config("sftp:user@host:/backups").isBackblaze)
    }

    @Test func keychainItemsFollowTheRepository() {
        #expect(config("s3:s3.amazonaws.com/bucket").requiredKeychainItems == ["restic-data-repo", "restic-data-b2-id", "restic-data-b2-key"])
        #expect(config("/Volumes/Backup").requiredKeychainItems == ["restic-data-repo"])
        #expect(config("sftp:user@host:/backups").requiredKeychainItems == ["restic-data-repo"])
        let withFile = config("/Volumes/Backup", extra: ["RESTIC_PASSWORD_FILE": "/Users/alex/pw"])
        #expect(withFile.requiredKeychainItems.isEmpty)
        let cloudWithFile = config("b2:bucket:path", extra: ["RESTIC_PASSWORD_FILE": "/Users/alex/pw"])
        #expect(cloudWithFile.requiredKeychainItems == ["restic-data-b2-id", "restic-data-b2-key"])
    }
}

@Suite struct SecurityEvidence {
    private let stamp = Date(timeIntervalSince1970: 1_800_000_000)
    private let home = URL(filePath: "/fixture/home")

    @Test func fileVaultRequiresAnUnambiguousSuccessfulResponse() {
        let on = Audit.fileVaultItem(output: "FileVault is On.\n", status: 0, checkedAt: stamp)
        #expect(on.status == .pass && on.evidence == .verified && on.checkedAt == stamp)
        let off = Audit.fileVaultItem(output: "FileVault is Off.", status: 0, checkedAt: stamp)
        #expect(off.status == .fail && off.evidence == .needsAttention)
        for (text, code) in [("FileVault is On.", Int32(1)), ("FileVault is Off.", -1),
                             ("FileVault is On.\nEncryption in progress", 0), ("", 0)] {
            let item = Audit.fileVaultItem(output: text, status: code, checkedAt: stamp)
            #expect(item.status == .warn && item.evidence == .unverified)
        }
    }

    @Test func offlineCopiesAndKeyPermissionsUseIndependentEvidence() {
        #expect(Audit.offlineItem(nil) == nil)
        let reported = Audit.offlineItem("Example Vault")
        #expect(reported?.evidence == .selfReported)
        let restricted = Audit.deletionItem(capabilities: ["writeFiles"])
        let unrestricted = Audit.deletionItem(capabilities: ["deleteFiles"])
        #expect(restricted.evidence == .verified && unrestricted.evidence == .needsAttention)
        #expect(SecurityView.deletionText(restricted).contains("did not grant"))
        #expect(SecurityView.deletionText(unrestricted).contains("can delete"))
        #expect(SecurityView.deletionText(reported).contains("unverified"))
        #expect(SecurityView.deletionText(nil).contains("unverified"))
    }

    @Test func verifiedLifecycleIsIndependentOfTheRecommendedMinimum() {
        #expect(Audit.verifiedLifecycleDays(in: []) == nil)
        #expect(Audit.verifiedLifecycleDays(in: [Audit.lifecycleItem(days: nil)]) == nil)
        #expect(Audit.verifiedLifecycleDays(in: [Audit.lifecycleItem(days: 0)]) == nil)
        for days in [14, 120] {
            let item = Audit.lifecycleItem(days: days)
            #expect(Audit.verifiedLifecycleDays(in: [item]) == days)
            #expect(item.status == (days < 90 ? .warn : .pass))
        }
        let stale = AuditItem(id: "lifecycle", title: "", status: .warn, detail: "", lifecycleDays: 30)
        #expect(Audit.verifiedLifecycleDays(in: [stale]) == nil)
    }

    @Test func snapshotEvidenceNamesOnlyTheListedRoots() throws {
        let names = ["Desktop", "Documents", "Downloads", "Pictures"]
        #expect(Audit.protectedRoots(names.map { "/fixture/home/" + $0 }, home: home) == names)
        #expect(Audit.protectedRoots(["/fixture/home", "/fixture/home/Desktop-old"], home: home) == ["the home folder"])
        #expect(Audit.protectedRoots(["/fixture/home/Desktop/sub", "/fixture/other/Desktop"], home: home).isEmpty)
        let snapshot = Snapshot(id: "abc", shortID: "aaaaaaaa", time: stamp, hostname: "test",
                                paths: ["/fixture/home/Desktop/"], tags: nil, summary: nil)
        let backup = try #require(RunRecord.parseLines("2026-10-07 15:03 OK snapshot aaaaaaaa").first)
        let item = Audit.fullDiskAccess(lastBackup: backup, latestSnapshot: snapshot, home: home)
        #expect(item.evidence == .verified && item.detail.contains("Desktop"))
        for name in ["Documents", "Downloads", "Pictures", "Photos"] { #expect(!item.detail.contains(name)) }
        #expect(Audit.fullDiskAccess(lastBackup: backup, latestSnapshot: nil, home: home).evidence == .unverified)
        #expect(Audit.fullDiskAccess(lastBackup: nil, latestSnapshot: snapshot, home: home).evidence == .unverified)
        let blocked = RunRecord(id: "1", date: stamp, outcome: .warn, kind: .backup, detail: "operation not permitted")
        #expect(Audit.fullDiskAccess(lastBackup: blocked, latestSnapshot: snapshot, home: home).evidence == .needsAttention)
    }

    @Test func incompleteRestoreIsDistinctFromFailure() {
        let runs = RunRecord.parseLines("""
            2026-10-07 15:03 WARN restore test "short sample"
            2026-10-07 15:04 FAIL restore test "mismatch"
            2026-10-07 15:05 OK restore test 3 files matched
            """)
        #expect(runs.map(SecurityView.verificationLabel) == ["Incomplete", "Failed", "Identical"])
        #expect(runs.first?.outcome.symbol == "exclamationmark.triangle.fill")
    }

    @Test func fingerprintChangesForEveryAuditInputAndHeartbeatToggle() throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let config = BackupConfig(home: "/fixture/home", hostName: "test")
        let original = Audit.fingerprint(for: config, configDir: dir)
        let items = Audit.stamped([Audit.lifecycleItem(days: 30), Audit.offMacAlerts], fingerprint: original)
        #expect(Audit.currentItems(items, fingerprint: original).count == 2)
        let edits: [(inout BackupConfig) -> Void] = [
            { $0.repository = "/fixture/repo" }, { $0.host = "other" }, { $0.resticBinary = "/fixture/tool" },
            { $0.keychainRepoPassword = "a" }, { $0.keychainKeyID = "b" }, { $0.keychainKey = "c" },
            { $0.passwordFile = "/fixture/file" }, { $0.b2KeyName = "test" }, { $0.passwordManager = "vault" },
            { $0.checkSubset = "10%" }, { $0.restoreTestFiles = 7 }
        ]
        for edit in edits {
            var updated = config
            edit(&updated)
            let fingerprint = Audit.fingerprint(for: updated, configDir: dir)
            #expect(fingerprint != original)
            #expect(Audit.currentItems(items, fingerprint: fingerprint).isEmpty)
        }
        let marker = dir.appending(path: "enable-heartbeat-" + config.scope)
        try Data().write(to: marker)
        #expect(Audit.fingerprint(for: config, configDir: dir) != original)
        try FileManager.default.removeItem(at: marker)
        #expect(Audit.fingerprint(for: config, configDir: dir) == original)
    }
}
