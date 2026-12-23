import CryptoKit
import Foundation
import UserNotifications

/// One line of the Security audit: a claim about the setup and whether it held when checked.
struct AuditItem: Identifiable, Sendable {
    enum Status: Sendable { case pass, fail, warn }
    enum EvidenceKind: String, Equatable, Sendable {
        case verified = "Verified"
        case selfReported = "Self-reported"
        case unverified = "Unverified"
        case needsAttention = "Needs attention"
    }
    let id: String
    let title: String
    let status: Status
    let detail: String
    let evidence: EvidenceKind
    let checkedAt: Date
    let lifecycleDays: Int?
    fileprivate(set) var configurationFingerprint: String?

    init(id: String, title: String, status: Status, detail: String, evidence: EvidenceKind? = nil,
         checkedAt: Date = .now, lifecycleDays: Int? = nil) {
        self.id = id
        self.title = title
        self.status = status
        self.detail = detail
        self.evidence = evidence ?? (status == .pass ? .verified : status == .fail ? .needsAttention : .unverified)
        self.checkedAt = checkedAt
        self.lifecycleDays = lifecycleDays
    }
}

/// Live checks of the protections around the backups.
/// Nothing here changes anything; secrets are read only to ask B2 what the key may do.
enum Audit {
    /// Only configuration references participate. Never read credentials to invalidate the cache.
    static func fingerprint(for config: BackupConfig, configDir: URL = Paths.configDir) -> String {
        let fields: [String?] = [
            config.scope, config.resticBinary, config.keychainRepoPassword, config.keychainKeyID, config.keychainKey,
            config.passwordFile, config.b2KeyName, config.passwordManager, config.checkSubset,
            String(config.restoreTestFiles), String(heartbeatEnabled(config, configDir: configDir))
        ]
        let encoded = fields.map { field in field.map { "\($0.utf8.count):\($0)" } ?? "-" }.joined()
        return Data(SHA256.hash(data: Data(encoded.utf8))).base64EncodedString()
    }

    private static func heartbeatEnabled(_ config: BackupConfig, configDir: URL) -> Bool {
        FileManager.default.fileExists(atPath: configDir.appending(path: "enable-heartbeat-" + config.scope).path(percentEncoded: false))
    }

    static func run(lastBackup: RunRecord?, latestSnapshot: Snapshot?) async -> [AuditItem] {
        let config = Paths.config
        let fingerprint = fingerprint(for: config)
        async let key = b2Checks(config: config)
        async let vault = Shell.run("/usr/bin/fdesetup", ["status"])
        // Homebrew's brew sits next to the restic it installed.
        let brew = URL(filePath: config.resticBinary).deletingLastPathComponent().appending(path: "brew").path(percentEncoded: false)
        async let pinned = Shell.run(brew, ["list", "--pinned"])
        async let version = Restic.version()
        async let keychain = keychainCheck(config: config)
        async let notifications = notificationCheck()
        var items = await key
        items.append(fullDiskAccess(lastBackup: lastBackup, latestSnapshot: latestSnapshot))
        let result = await vault
        items.append(fileVaultItem(output: result.output, status: result.status, checkedAt: .now))
        if let offline = offlineItem(config.passwordManager) { items.append(offline) }
        let pinResult = await pinned
        let isPinned = pinResult.status == 0 && pinResult.output.split(separator: "\n").contains("restic")
        let resticVersion = await version
        items.append(AuditItem(id: "pinned", title: "Homebrew version pin",
                               status: isPinned ? .pass : .warn,
                               detail: pinResult.status != 0 ? "Could not read pinned packages from Homebrew." : isPinned
                                   ? "restic \(resticVersion). Upgrades are deliberate: wait 14 days, re-grant Full Disk Access."
                                   : "restic \(resticVersion) can be upgraded by a plain `brew upgrade`. Run `brew pin restic`."))
        if let rules = toolAccessRules() { items.append(rules) }
        items.append(await keychain)
        items.append(await notifications)
        if heartbeatEnabled(config, configDir: Paths.configDir) {
            items.append(AuditItem(id: "offmac", title: "External check-ins enabled", status: .warn,
                                   detail: "Confirm delivery in Activity and verify the missed check-in policy with your provider."))
        } else { items.append(offMacAlerts) }
        guard !Task.isCancelled, fingerprint == Self.fingerprint(for: Paths.config) else { return [] }
        return stamped(items, fingerprint: fingerprint)
    }

    static func stamped(_ items: [AuditItem], fingerprint: String) -> [AuditItem] {
        items.map { item in
            var result = item
            result.configurationFingerprint = fingerprint
            return result
        }
    }

    /// Keep old checks out of both screens while an edit or a new audit is in flight.
    static func currentItems(_ items: [AuditItem], fingerprint: String) -> [AuditItem] {
        items.filter { $0.configurationFingerprint == fingerprint }
    }

    static func offlineItem(_ name: String?) -> AuditItem? {
        guard let name else { return nil }
        return AuditItem(id: "offline", title: "Offline recovery copy", status: .warn,
                         detail: "Settings name \(name). Confirm you can access the recovery details from another device.",
                         evidence: .selfReported)
    }

    static func fileVaultItem(output: String, status: Int32, checkedAt: Date) -> AuditItem {
        let state = status == 0 ? output.trimmingCharacters(in: .whitespacesAndNewlines) : ""
        let result: AuditItem.Status = switch state {
        case "FileVault is On.": .pass
        case "FileVault is Off.": .fail
        default: .warn
        }
        return AuditItem(id: "filevault", title: "FileVault", status: result,
                         detail: result == .warn ? "Could not confirm disk encryption on this Mac." : state,
                         checkedAt: checkedAt)
    }

    // MARK: B2 key and bucket

    private struct Authorization: Decodable {
        struct API: Decodable { let storageApi: Storage }
        struct Storage: Decodable { let apiUrl: String; let allowed: Allowed }
        struct Allowed: Decodable { let capabilities: [String]; let buckets: [Bucket]? }
        struct Bucket: Decodable { let id: String; let name: String? }
        let accountId: String
        let authorizationToken: String
        let apiInfo: API
    }

    private struct BucketList: Decodable {
        struct Bucket: Decodable { let bucketName: String; let bucketType: String; let lifecycleRules: [Rule] }
        struct Rule: Decodable { let daysFromHidingToDeleting: Int?; let fileNamePrefix: String }
        let buckets: [Bucket]
    }

    private static func b2Checks(config: BackupConfig) async -> [AuditItem] {
        // The B2 API is only for Backblaze repositories. For any other storage the key in Keychain
        // belongs to another provider and must never be sent to Backblaze.
        guard config.isBackblaze else { return [] }
        guard let keyID = await keychainSecret(config.keychainKeyID),
              let key = await keychainSecret(config.keychainKey) else {
            return [AuditItem(id: "b2", title: "Backup key", status: .fail, detail: "Could not read the B2 key from Keychain.")]
        }
        do {
            var request = URLRequest(url: URL(string: "https://api.backblazeb2.com/b2api/v4/b2_authorize_account")!)
            request.setValue("Basic " + Data("\(keyID):\(key)".utf8).base64EncodedString(), forHTTPHeaderField: "Authorization")
            let (data, _) = try await URLSession.shared.data(for: request)
            let auth = try JSONDecoder().decode(Authorization.self, from: data)
            let caps = Set(auth.apiInfo.storageApi.allowed.capabilities)
            let buckets = auth.apiInfo.storageApi.allowed.buckets
            let limited = buckets?.count == 1 && buckets?.first?.name != nil && buckets?.first?.name == config.bucket
            var items = [
                deletionItem(capabilities: caps),
                AuditItem(id: "scope", title: "Backup key scope", status: limited ? .pass : .fail,
                          detail: limited ? "Limited to this bucket." : "Could not confirm a restriction to this bucket alone.")
            ]
            items += await lifecycleCheck(auth: auth, bucketName: config.bucket)
            return items
        } catch {
            return [AuditItem(id: "b2", title: "Backup key", status: .warn, detail: "Could not reach B2: \(error.localizedDescription)")]
        }
    }

    static func deletionItem(capabilities: Set<String>) -> AuditItem {
        let canDelete = capabilities.contains("deleteFiles")
        return AuditItem(id: "nodelete", title: "File deletion permission", status: canDelete ? .fail : .pass,
                         detail: canDelete ? "The B2 key has permission to delete file versions."
                             : "B2 did not grant this key permission to delete file versions. It may still hide files.")
    }

    static func verifiedLifecycleDays(in items: [AuditItem]) -> Int? {
        items.first { $0.id == "lifecycle" && $0.evidence == .verified }?.lifecycleDays
    }

    private static func lifecycleCheck(auth: Authorization, bucketName: String?) async -> [AuditItem] {
        let unavailable = AuditItem(id: "lifecycle", title: "Hidden data retention", status: .warn,
                                    detail: "Could not read this bucket’s settings.")
        guard let bucketName, let url = URL(string: auth.apiInfo.storageApi.apiUrl + "/b2api/v4/b2_list_buckets") else {
            return [unavailable]
        }
        do {
            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.setValue(auth.authorizationToken, forHTTPHeaderField: "Authorization")
            request.httpBody = try JSONSerialization.data(withJSONObject: ["accountId": auth.accountId, "bucketName": bucketName])
            let (data, _) = try await URLSession.shared.data(for: request)
            let list = try JSONDecoder().decode(BucketList.self, from: data)
            guard let bucket = list.buckets.first(where: { $0.bucketName == bucketName }) else { return [unavailable] }
            let privacy = AuditItem(id: "privacy", title: "Bucket privacy",
                                    status: bucket.bucketType == "allPrivate" ? .pass : .fail,
                                    detail: "B2 reported \(bucket.bucketType).")
            // Prefix-specific rules can override a default. Don't promise one period in that case.
            let rule = bucket.lifecycleRules.count == 1 ? bucket.lifecycleRules.first : nil
            return [privacy, lifecycleItem(days: rule?.fileNamePrefix == "" ? rule?.daysFromHidingToDeleting : nil)]
        } catch {
            return [unavailable]
        }
    }

    static func lifecycleItem(days: Int?) -> AuditItem {
        let title = "Hidden data retention"
        guard let days, days > 0 else {
            return AuditItem(id: "lifecycle", title: title, status: .warn,
                             detail: "No single retention period could be confirmed for the whole bucket.")
        }
        let short = days < 90
        let period = "\(days) day\(days == 1 ? "" : "s")"
        return AuditItem(id: "lifecycle", title: title, status: short ? .warn : .pass,
                         detail: "B2 schedules hidden versions for deletion after \(period)."
                             + (short ? " Review this short recovery window." : ""),
                         evidence: .verified, lifecycleDays: days)
    }

    // MARK: Local checks

    static func fullDiskAccess(lastBackup: RunRecord?, latestSnapshot: Snapshot?, home: URL = Paths.home) -> AuditItem {
        let title = "Protected folders in the snapshot"
        if let run = lastBackup, blockedByPrivacy(run) || run.detail.lowercased().contains("operation not permitted")
            || run.detail == "exit 3" || run.detail.hasPrefix("exit 3 ") {
            return AuditItem(id: "fda", title: title, status: .fail,
                             detail: "The last backup reported a read problem. Check Activity and Full Disk Access for restic.")
        }
        guard let snapshot = latestSnapshot, let run = lastBackup, run.snapshot == snapshot.shortID,
              run.outcome == .ok || run.onlyVanishedFiles else {
            return AuditItem(id: "fda", title: title, status: .warn,
                             detail: "No matching successful backup and snapshot to check. Review Full Disk Access in System Settings.")
        }
        let names = protectedRoots(snapshot.paths, home: home)
        guard !names.isEmpty else {
            return AuditItem(id: "fda", title: title, status: .warn,
                             detail: "Snapshot \(snapshot.shortID) lists no protected folder roots.")
        }
        return AuditItem(id: "fda", title: title, status: .pass,
                         detail: "Snapshot \(snapshot.shortID) lists \(names.formatted(.list(type: .and))). This confirms the roots only. Full Disk Access and individual files are unverified.")
    }

    static var offMacAlerts: AuditItem {
        AuditItem(id: "offmac", title: "No off-Mac alerts", status: .warn,
                  detail: "This Mac cannot report missed backups while asleep or offline. "
                      + "Fix: enable external check-ins and set up missed check-in alerts with your provider.",
                  evidence: .needsAttention)
    }

    /// A saved-but-incomplete backup that Full Disk Access might explain: a macOS privacy block
    /// ("operation not permitted") or no logged reason. The backup script logs a privacy error as
    /// the first reason whenever the run had one, so any other named reason (a mode-000 "permission
    /// denied", an I/O error, files that vanished mid-read) rules Full Disk Access out.
    static func blockedByPrivacy(_ run: RunRecord) -> Bool {
        guard run.outcome == .warn, !run.onlyVanishedFiles else { return false }
        let detail = run.detail.lowercased()
        if detail.contains("operation not permitted") { return true }
        guard let named = detail.range(of: "unreadable: ") else { return true }
        return detail[named.upperBound...].hasPrefix("see ")   // "see <log>": no reason was captured
    }

    /// A listed home folder does not establish which children were included.
    static func protectedRoots(_ paths: [String], home: URL) -> [String] {
        func normalize(_ path: String) -> String { path.hasSuffix("/") ? String(path.dropLast()) : path }
        let root = normalize(home.path(percentEncoded: false))
        let listed = Set(paths.map(normalize))
        var names = listed.contains(root) ? ["the home folder"] : []
        names += ["Desktop", "Documents", "Downloads", "Pictures"].filter { listed.contains(root + "/" + $0) }
        return names
    }

    static func readsProtectedFolders(_ paths: [String], home: URL = Paths.home) -> Bool {
        !protectedRoots(paths, home: home).isEmpty
    }

    /// The deny rules that keep a coding tool from pruning the backups or reading the backup
    /// credentials. The check appears only when the tool's settings file exists; a Mac without
    /// one has nothing to check, so it is not shown as a failure.
    static func toolAccessRules(settings: URL = Paths.home.appending(path: ".claude/settings.json")) -> AuditItem? {
        guard let data = try? Data(contentsOf: settings) else { return nil }
        let deny = ((try? JSONSerialization.jsonObject(with: data)) as? [String: Any])
            .flatMap { $0["permissions"] as? [String: Any] }
            .flatMap { $0["deny"] as? [String] } ?? []
        let required = ["Bash(restic-data forget*)", "Bash(restic-data prune*)", "Bash(security find-generic-password*)"]
        let missing = required.filter { !deny.contains($0) }
        return AuditItem(id: "tool-rules", title: "Tool access rules",
                         status: missing.isEmpty ? .pass : .fail,
                         detail: missing.isEmpty
                            ? "Deny rules in ~/.claude/settings.json keep coding tools from pruning the backups or reading the backup credentials."
                            : "~/.claude/settings.json is missing deny rules that keep coding tools from pruning the backups or reading the backup credentials: \(missing.joined(separator: ", ")).")
    }

    private static func keychainCheck(config: BackupConfig) async -> AuditItem {
        var missing: [String] = []
        if let file = config.passwordFile, !FileManager.default.isReadableFile(atPath: file) { missing.append(file) }
        for name in config.requiredKeychainItems {
            // Without -w, `security` reports whether the item exists but not its value.
            if await Shell.run("/usr/bin/security", ["find-generic-password", "-s", name]).status != 0 { missing.append(name) }
        }
        let sources = [config.passwordFile == nil ? nil : "a readable password file",
                       config.requiredKeychainItems.isEmpty ? nil : "the configured Keychain entries"].compactMap { $0 }
        return AuditItem(id: "keychain", title: "Configured credentials",
                         status: missing.isEmpty ? .pass : .fail,
                         detail: missing.isEmpty ? "Found \(sources.formatted(.list(type: .and)))."
                             : "Missing or unreadable credentials include \(missing.joined(separator: ", ")).")
    }

    /// Every backup alert is a macOS notification: if macOS Restic Pilot may not post them, a failing
    /// backup goes unnoticed.
    private static func notificationCheck() async -> AuditItem {
        // Outside an app bundle (swift run, test runners) asking the notification center raises.
        guard Bundle.main.bundleURL.pathExtension == "app" else { return notificationItem(nil) }
        let status = await withCheckedContinuation { (done: CheckedContinuation<UNAuthorizationStatus, Never>) in
            UNUserNotificationCenter.current().getNotificationSettings { done.resume(returning: $0.authorizationStatus) }
        }
        return notificationItem(status)
    }

    static func notificationItem(_ status: UNAuthorizationStatus?) -> AuditItem {
        let title = "Notification permission"
        let settings = "System Settings > Notifications > macOS Restic Pilot"
        switch status {
        case .authorized:
            return AuditItem(id: "notifications", title: title, status: .pass,
                             detail: "Notifications are allowed, so failed, late or incomplete backups show an alert.")
        case .provisional:
            return AuditItem(id: "notifications", title: title, status: .pass,
                             detail: "Alerts are delivered quietly to Notification Center. For banners, turn on Allow Notifications in \(settings).")
        case .denied:
            return AuditItem(id: "notifications", title: title, status: .fail,
                             detail: "Notifications are turned off, so backup alerts are dropped silently. Turn on Allow Notifications in \(settings).")
        case .notDetermined:
            return AuditItem(id: "notifications", title: title, status: .warn,
                             detail: "macOS hasn't asked yet. Quit and reopen macOS Restic Pilot to get the prompt, or allow it in \(settings).")
        default:
            return AuditItem(id: "notifications", title: title, status: .warn,
                             detail: "Could not read the notification setting. Check \(settings).")
        }
    }

    private static func keychainSecret(_ name: String) async -> String? {
        let result = await Shell.run("/usr/bin/security", ["find-generic-password", "-s", name, "-w"])
        guard result.status == 0 else { return nil }
        let value = result.output.trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }
}
