import Foundation
import CryptoKit

extension BackupConfig {
    var scope: String {
        SHA256.hash(data: Data((repository + "\0" + host).utf8)).map { String(format: "%02x", $0) }.joined()
    }
}

/// macOS Restic Pilot's settings: ~/.config/backup-monitor/config, the file the restic-data scripts
/// load too. The file is zsh, but the app reads it without a shell, so it understands only plain
/// `KEY="value"` lines (double, single or no quotes) with `$HOME`, `${HOME}` or a leading `~` in
/// values. Unknown keys and lines it cannot read are ignored. The defaults match
/// restic-data-config, so the app and the scripts agree on anything the file leaves out.
struct BackupConfig: Equatable, Sendable {
    var repository = ""
    var host: String
    var resticBinary = "/opt/homebrew/bin/restic"
    var keychainRepoPassword = "restic-data-repo"
    var keychainKeyID = "restic-data-b2-id"
    var keychainKey = "restic-data-b2-key"
    var passwordFile: String?
    var b2KeyName: String?
    var passwordManager: String?
    var keepHourly = "7d"
    var keepDaily = "90d"
    var pruneIntervalDays = 7
    var checkSubset = "5%"
    var restoreTestDirectory: String
    var restoreTestFiles = 3
    var watchdogHours = 3
    /// How often launchd starts a backup, counted from when the last run finished.
    var backupIntervalMinutes = 60
    var mirrorDirectory: String?
    var mirrorKeep: [String] = []
    /// Where the daily PostgreSQL export goes; nil when it is off.
    var databaseDirectory: String?
    /// Whether the settings file was there to read.
    var found = false

    init(values: [String: String] = [:], home: String, hostName: String = ProcessInfo.processInfo.hostName) {
        func value(_ key: String) -> String? { values[key].flatMap { $0.isEmpty ? nil : $0 } }
        host = value("RESTIC_HOST") ?? String(hostName.split(separator: ".").first ?? "")
        restoreTestDirectory = value("RESTORE_TEST_DIR") ?? home + "/.config"
        repository = value("RESTIC_REPOSITORY") ?? ""
        resticBinary = value("RESTIC_BIN") ?? resticBinary
        keychainRepoPassword = value("KEYCHAIN_REPO_PASSWORD") ?? keychainRepoPassword
        keychainKeyID = value("KEYCHAIN_B2_KEY_ID") ?? keychainKeyID
        keychainKey = value("KEYCHAIN_B2_KEY") ?? keychainKey
        passwordFile = value("RESTIC_PASSWORD_FILE")
        b2KeyName = value("B2_KEY_NAME")
        passwordManager = value("PASSWORD_MANAGER")
        keepHourly = value("KEEP_HOURLY") ?? keepHourly
        keepDaily = value("KEEP_DAILY") ?? keepDaily
        if let raw = value("PRUNE_INTERVAL_DAYS"), raw.wholeMatch(of: /[0-9]+/) != nil,
           let days = Int(raw), (1...90).contains(days) {
            pruneIntervalDays = days
        }
        checkSubset = value("CHECK_SUBSET") ?? checkSubset
        restoreTestFiles = value("RESTORE_TEST_FILES").flatMap(Int.init) ?? restoreTestFiles
        watchdogHours = value("WATCHDOG_HOURS").flatMap(Int.init) ?? watchdogHours
        backupIntervalMinutes = value("BACKUP_INTERVAL_MINUTES").flatMap(Int.init).flatMap { (5...1440).contains($0) ? $0 : nil }
            ?? backupIntervalMinutes
        mirrorDirectory = value("MIRROR_DIR")
        databaseDirectory = value("DATABASE_DIR")
        mirrorKeep = (value("MIRROR_KEEP") ?? "").split(separator: " ").map(String.init)
    }

    /// Match valid_check_subset in install.sh without rounding near either percentage bound.
    static func checkSubsetProblem(_ value: String) -> String? {
        if value.wholeMatch(of: /0*(0\.[1-9][0-9]*|[1-9][0-9]?(\.[0-9]+)?|100(\.0+)?)%/) != nil ||
            value.wholeMatch(of: /[1-9][0-9]*[KMGT]?/) != nil { return nil }
        if let fraction = value.wholeMatch(of: /0*([1-9][0-9]*)\/0*([1-9][0-9]*)/) {
            let part = fraction.1, total = fraction.2
            if part.count < total.count || (part.count == total.count && part <= total) { return nil }
        }
        return "For the monthly check, enter 0.1% to 100%, a positive fraction up to 1 (1/10), or a positive size (500M)."
    }

    enum ExcludesState: Equatable, Sendable { case readable, missing, unreadable }

    static func excludesState(at url: URL) -> ExcludesState {
        let path = url.path(percentEncoded: false)
        var info = stat()
        guard stat(path, &info) == 0 else { return errno == ENOENT ? .missing : .unreadable }
        return (info.st_mode & S_IFMT) == S_IFREG && access(path, R_OK) == 0 ? .readable : .unreadable
    }

    /// Only absent files may use setup defaults. A dangling link, directory or
    /// invalid UTF-8 file must not be replaced with a default on save.
    static func settingsText(at url: URL) throws -> String? {
        switch excludesState(at: url) {
        case .readable:
            return try String(contentsOf: url, encoding: .utf8)
        case .missing:
            var info = stat()
            if lstat(url.path(percentEncoded: false), &info) != 0 && errno == ENOENT { return nil }
        case .unreadable:
            break
        }
        throw CocoaError(.fileReadUnknown)
    }

    static func load(from url: URL, home: URL) -> BackupConfig {
        var homePath = home.path(percentEncoded: false)
        if homePath.count > 1, homePath.hasSuffix("/") { homePath.removeLast() }
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return BackupConfig(home: homePath) }
        var config = BackupConfig(values: parse(text, home: homePath), home: homePath)
        config.found = true
        return config
    }

    /// The plain assignments in a config file, with $HOME and ~ expanded.
    static func parse(_ text: String, home: String) -> [String: String] {
        var values: [String: String] = [:]
        for raw in text.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard !line.hasPrefix("#"), let equals = line.firstIndex(of: "=") else { continue }
            let key = String(line[..<equals])
            guard let first = key.first, first == "_" || first.isUppercase,
                  key.allSatisfy({ $0 == "_" || $0.isUppercase || $0.isNumber }) else { continue }
            var rest = line[line.index(after: equals)...]
            var value: String
            if let quote = rest.first, quote == "\"" || quote == "'" {
                rest = rest.dropFirst()
                guard let close = rest.firstIndex(of: quote) else { continue }
                value = String(rest[..<close])
                let after = rest[rest.index(after: close)...].trimmingCharacters(in: .whitespaces)
                guard after.isEmpty || after.hasPrefix("#") else { continue }
                if quote == "'" { values[key] = value; continue }   // single quotes expand nothing
            } else {
                value = String(rest.prefix { !$0.isWhitespace })
                let after = rest.dropFirst(value.count).trimmingCharacters(in: .whitespaces)
                guard after.isEmpty || after.hasPrefix("#"), !value.contains("\""), !value.contains("'") else { continue }
            }
            value = value.replacingOccurrences(of: "${HOME}", with: home).replacingOccurrences(of: "$HOME", with: home)
            if value == "~" || value.hasPrefix("~/") { value = home + value.dropFirst() }
            values[key] = value
        }
        return values
    }

    /// The B2 bucket, from an `s3:<endpoint>/<bucket>[/path]` or `b2:<bucket>[:path]` repository.
    var bucket: String? {
        if repository.hasPrefix("b2:") {
            return repository.dropFirst(3).split(separator: ":").first.map(String.init)
        }
        guard repository.hasPrefix("s3:") else { return nil }
        var location = repository.dropFirst(3)
        if let scheme = location.range(of: "://") { location = location[scheme.upperBound...] }
        let parts = location.split(separator: "/")
        return parts.count >= 2 ? String(parts[1]) : nil
    }

    /// s3: and b2: repositories need a storage key from Keychain; a local folder, sftp: or rest:
    /// server does not.
    var needsStorageKey: Bool { BackupConfig.needsStorageKey(repository) }
    /// The repository is in Backblaze B2 (native or through its S3 endpoint), so the B2 API applies.
    var isBackblaze: Bool {
        let location = repository.lowercased()
        if location.hasPrefix("b2:") { return true }
        guard location.hasPrefix("s3:") else { return false }
        var endpoint = location.dropFirst(3)
        if endpoint.hasPrefix("https://") { endpoint = endpoint.dropFirst(8) }
        else if endpoint.hasPrefix("http://") { endpoint = endpoint.dropFirst(7) }
        // Only parse the authority. The bucket and prefix may contain arbitrary text.
        let authority = endpoint.prefix { !"/?#".contains($0) }
        guard let host = URLComponents(string: "https://" + authority, encodingInvalidCharacters: false)?.host,
              !host.hasPrefix("."), !host.contains("..") else { return false }
        return host == "backblazeb2.com" || host.hasSuffix(".backblazeb2.com")
    }
    /// Keychain items the backup needs for this repository: the password (unless a password file
    /// is used) and, for cloud storage, the storage key.
    var requiredKeychainItems: [String] {
        (passwordFile == nil ? [keychainRepoPassword] : []) + (needsStorageKey ? [keychainKeyID, keychainKey] : [])
    }
    static func needsStorageKey(_ repository: String) -> Bool { repository.hasPrefix("s3:") || repository.hasPrefix("b2:") }

    /// Where the backup goes, in a few words: "Backblaze B2 · my-bucket", or the repository itself.
    var destination: String {
        if isBackblaze, let bucket { return "Backblaze B2 · \(bucket)" }
        if repository.hasPrefix("s3:"), let bucket { return "S3 · \(bucket)" }
        if repository.hasPrefix("/") {
            let name = URL(filePath: repository).lastPathComponent
            return name.isEmpty ? repository : "Folder · \(name)"
        }
        return repository.isEmpty ? "Not set up" : repository
    }

    /// Where the backup lives, for a sentence: "Backblaze B2", "S3", "the repository folder", or
    /// "your repository" for sftp: and rest: servers.
    var place: String {
        if isBackblaze { return "Backblaze B2" }
        if repository.hasPrefix("s3:") { return "S3" }
        if repository.hasPrefix("/") { return "the repository folder" }
        return "your repository"
    }

    /// "every hour", from BACKUP_INTERVAL_MINUTES.
    var schedule: String { BackupConfig.describeInterval(backupIntervalMinutes) }

    /// "every backup for 7 days, one a day for 90 days".
    var retention: String {
        "every backup for \(BackupConfig.describe(keepHourly)), one a day for \(BackupConfig.describe(keepDaily))"
    }

    /// "every hour", "every 30 minutes", "every 4 hours", "once a day".
    static func describeInterval(_ minutes: Int) -> String {
        switch minutes {
        case 60: "every hour"
        case 1440: "once a day"
        case let m where m % 60 == 0: "every \(m / 60) hours"
        default: "every \(minutes) minutes"
        }
    }

    /// "an hour", "30 minutes", "4 hours", "a day": the time between backups.
    static func intervalLength(_ minutes: Int) -> String {
        switch minutes {
        case 60: "an hour"
        case 1440: "a day"
        case let m where m % 60 == 0: "\(m / 60) hours"
        default: "\(minutes) minutes"
        }
    }

    /// "7d" as "7 days", "1y" as "1 year": restic's duration letters, for display.
    static func describe(_ duration: String) -> String {
        let units: [Character: String] = ["h": "hour", "d": "day", "w": "week", "m": "month", "y": "year"]
        var words: [String] = []
        var number = ""
        for character in duration {
            if character.isNumber { number.append(character); continue }
            guard let unit = units[character], let count = Int(number) else { return duration }
            words.append("\(count) \(unit)\(count == 1 ? "" : "s")")
            number = ""
        }
        return number.isEmpty && !words.isEmpty ? words.joined(separator: " ") : duration
    }
}

/// The settings as last read. The app rereads the file on every refresh, so an edit shows up
/// without a restart.
final class ConfigStore: @unchecked Sendable {
    static let shared = ConfigStore()
    private let lock = NSLock()
    private var cached: BackupConfig

    private init() { cached = BackupConfig.load(from: Paths.configFile, home: Paths.home) }

    var current: BackupConfig { lock.withLock { cached } }

    func reload() {
        let fresh = BackupConfig.load(from: Paths.configFile, home: Paths.home)
        lock.withLock { cached = fresh }
    }
}
