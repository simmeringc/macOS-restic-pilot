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
        #expect(item.detail.contains("System Settings > Notifications > Restic Pilot"))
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
