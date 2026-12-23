import Foundation

/// The steps of first-run setup, in order.
enum SetupStep: Int, CaseIterable, Identifiable, Sendable {
    case welcome, storage, password, mac, folders, schedule, access, finish
    var id: Int { rawValue }

    var title: String {
        switch self {
        case .welcome: "Welcome"
        case .storage: "Storage"
        case .password: "Password"
        case .mac: "This Mac"
        case .folders: "Folders"
        case .schedule: "Schedule"
        case .access: "Full Disk Access"
        case .finish: "Finish"
        }
    }

    var symbol: String {
        switch self {
        case .welcome: "hand.wave"
        case .storage: "externaldrive.badge.icloud"
        case .password: "key"
        case .mac: "desktopcomputer"
        case .folders: "folder"
        case .schedule: "calendar.badge.clock"
        case .access: "lock.shield"
        case .finish: "checkmark.seal"
        }
    }
}

/// Everything setup asks for. The same answers drive Edit Settings later, so both write the
/// settings the same way.
struct SetupAnswers: Equatable, Sendable {
    enum Storage: String, CaseIterable, Identifiable, Sendable {
        case b2, other
        var id: String { rawValue }
        var title: String { self == .b2 ? "Backblaze B2" : "Other" }
    }

    enum Choice: String, CaseIterable, Identifiable, Sendable {
        case create, connect, recover
        var id: String { rawValue }
        var title: String {
            switch self {
            case .create: "Create a new backup"
            case .connect: "Connect to an existing repository"
            case .recover: "Recover an existing Mac (read-only)"
            }
        }

        var steps: [SetupStep] {
            self == .recover ? [.welcome, .storage, .password, .mac, .finish] : SetupStep.allCases
        }
    }

    var storage: Storage = .b2
    /// The bucket's S3 endpoint, as Backblaze shows it on the bucket page.
    var endpoint = "s3.us-west-004.backblazeb2.com"
    var bucket = ""
    /// A folder inside the bucket, for a bucket that holds more than one repository.
    var bucketFolder = ""
    var otherRepository = ""
    var keyID = ""
    var key = ""
    /// A storage key is already in Keychain; empty key fields keep it.
    var keySaved = false
    var choice: Choice = .create
    var password = ""
    var confirmation = ""
    /// A password already in Keychain; an empty password field keeps it.
    var passwordSaved = false
    /// Existing file-backed configurations keep their password source on setup reruns.
    var usesPasswordFile = false
    /// Where an offline copy of the password is kept, shown in Security.
    var passwordManager = ""
    var host: String
    var wholeHome = true
    /// Folders to back up, relative to the home folder.
    var folders: [String] = []
    /// restic exclude patterns, one per line.
    var excludes: String
    var fileProblems: [String] = []
    var checkSubset = "5%"
    var intervalMinutes = 60
    var keepAllDays = 7
    var keepDailyDays = 90
    var watchdogHours = 3
    private var originalHourly: String?
    private var originalDaily: String?

    /// Preserve custom restic units unless the user changes that particular control.
    var hourlyRetention: String {
        if let originalHourly, keepAllDays == (Self.days(originalHourly) ?? 7) { return originalHourly }
        return "\(keepAllDays)d"
    }

    var dailyRetention: String {
        if let originalDaily, keepDailyDays == (Self.days(originalDaily) ?? 90) { return originalDaily }
        return "\(keepDailyDays)d"
    }

    /// Start the first backup as soon as setup finishes. Off: it starts on schedule, one interval
    /// later. Not a setting on disk; it only shapes how the jobs are loaded.
    var runFirstBackup = true

    init(host: String = SetupAnswers.defaultHost, excludes: String = "") {
        self.host = host
        self.excludes = excludes
    }

    /// The Mac's local name ("Alexs-MacBook-Pro"), which is how restic names hosts by default.
    static var defaultHost: String {
        let name = ProcessInfo.processInfo.hostName.split(separator: ".").first.map(String.init) ?? "my-mac"
        return name.isEmpty || name == "localhost" ? "my-mac" : name
    }

    /// The choices on the Schedule step, in minutes.
    static let intervals = [15, 30, 60, 120, 240, 720, 1440]

    var repository: String {
        guard storage == .b2 else { return otherRepository.trimmingCharacters(in: .whitespaces) }
        let host = Self.cleanEndpoint(endpoint)
        let folder = bucketFolder.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
        return "s3:\(host)/\(bucket.trimmingCharacters(in: .whitespaces))" + (folder.isEmpty ? "" : "/\(folder)")
    }

    var needsStorageKey: Bool { BackupConfig.needsStorageKey(repository) }

    /// "https://s3.us-west-004.backblazeb2.com/" as "s3.us-west-004.backblazeb2.com".
    static func cleanEndpoint(_ text: String) -> String {
        var value = text.trimmingCharacters(in: .whitespaces)
        for scheme in ["https://", "http://"] where value.lowercased().hasPrefix(scheme) { value = String(value.dropFirst(scheme.count)) }
        while value.hasSuffix("/") { value.removeLast() }
        return value
    }

    // MARK: - Checks

    /// What stops a step from going on, in plain words. Empty when the step is complete.
    func problems(for step: SetupStep, home: URL = Paths.home) -> [String] {
        switch step {
        case .welcome, .access, .finish: return []
        case .storage: return storageProblems
        case .password: return passwordProblems
        case .mac: return hostProblems
        case .folders: return folderProblems(home: home)
        case .schedule: return scheduleProblems
        }
    }

    /// Edit Settings has its own monthly check field. Only the wizard should validate
    /// the value here, or a stale invalid value could prevent edits in that sheet.
    func setupProblems(for step: SetupStep, home: URL) -> [String] {
        var list = problems(for: step, home: home)
        if step == .schedule, let problem = Self.checkSubsetProblem(checkSubset) { list.append(problem) }
        return list
    }

    /// Every problem, for the last step.
    func allProblems(home: URL = Paths.home) -> [String] {
        choice.steps.flatMap { setupProblems(for: $0, home: home) } + (choice == .recover ? fileProblems : [])
    }

    private var storageProblems: [String] {
        var problems: [String] = []
        if storage == .b2 {
            let host = Self.cleanEndpoint(endpoint)
            if host.isEmpty { problems.append("Enter the bucket's endpoint, such as s3.us-west-004.backblazeb2.com.") }
            else if !host.contains(".") || host.contains(" ") || host.contains("/") {
                problems.append("The endpoint should look like s3.us-west-004.backblazeb2.com. Backblaze shows it on the bucket's page.")
            }
            let name = bucket.trimmingCharacters(in: .whitespaces)
            if name.isEmpty { problems.append("Enter the bucket name.") }
            else if !(6...63).contains(name.count) || name.range(of: "^[A-Za-z0-9-]+$", options: .regularExpression) == nil {
                problems.append("A B2 bucket name is 6 to 63 letters, digits and hyphens.")
            }
            if bucketFolder.contains(" ") { problems.append("The folder inside the bucket cannot contain spaces.") }
        } else {
            let repo = otherRepository.trimmingCharacters(in: .whitespaces)
            if repo.isEmpty { problems.append("Enter where the repository is, such as /Volumes/Backup/restic.") }
            else if !(repo.hasPrefix("/") || repo.contains(":")) {
                problems.append("Enter a full path (starting with /) or a restic location such as sftp:user@host:/srv/restic.")
            }
        }
        if let unsafe = ConfigWriter.problem(with: repository) { problems.append("The repository location \(unsafe).") }
        if needsStorageKey {
            if keyID.trimmingCharacters(in: .whitespaces).isEmpty && !keySaved { problems.append("Enter the key ID.") }
            if key.isEmpty && !keySaved { problems.append("Enter the application key.") }
            if keyID.contains(where: \.isWhitespace) || key.contains(where: \.isNewline) {
                problems.append("The key ID and key cannot contain spaces or line breaks. Check for extra characters from copying.")
            }
        }
        return problems
    }

    private var passwordProblems: [String] {
        var problems: [String] = []
        if password.contains(where: \.isNewline) { problems.append("The password cannot contain a line break.") }
        if usesPasswordFile {
            if choice == .create || !password.isEmpty {
                problems.append("This repository uses a password file. Update the file before connecting.")
            }
        } else if choice == .create {
            if password.count < 10 { problems.append("Use a password of at least 10 characters. Suggest Password makes a strong one.") }
            else if password != confirmation { problems.append("The two passwords do not match.") }
        } else if password.isEmpty && !passwordSaved {
            problems.append("Enter the repository's password.")
        }
        if let unsafe = ConfigWriter.problem(with: passwordManager) { problems.append("Where you keep the password \(unsafe).") }
        return problems
    }

    private var hostProblems: [String] {
        let name = host.trimmingCharacters(in: .whitespaces)
        if name.isEmpty { return [choice == .recover ? "Enter the previous Mac’s host name." : "Enter a name for this Mac."] }
        if name.range(of: "^[A-Za-z0-9][A-Za-z0-9._-]*$", options: .regularExpression) == nil {
            return ["Use letters, digits, dots, hyphens and underscores, starting with a letter or digit."]
        }
        return []
    }

    private func folderProblems(home: URL) -> [String] {
        guard fileProblems.isEmpty else { return fileProblems }
        let invalid = ExcludeRules(text: excludes, home: home.path(percentEncoded: false)).unreadablePatterns
        var problems = invalid.map { "Fix the invalid skip rule “\($0)”. Check brackets and backslashes." }
        guard !wholeHome else { return problems }
        if folders.isEmpty { problems.append("Add at least one folder, or back up the whole home folder.") }
        for folder in folders {
            if folder.hasPrefix("#") {
                problems.append("~/\(folder) starts with # and would be treated as a comment. Choose a different folder.")
            } else if folder.isEmpty || folder != folder.trimmingCharacters(in: .whitespaces) {
                problems.append("Folder paths cannot be empty or start or end with whitespace.")
            } else if folder.hasPrefix("/") || folder.split(separator: "/").contains("..") {
                problems.append("\(folder) is not inside your home folder.")
            } else if folder.contains(where: \.isNewline) {
                problems.append("A folder name cannot contain a line break.")
            } else if !FileManager.default.fileExists(atPath: home.appending(path: folder).path(percentEncoded: false)) {
                problems.append("~/\(folder) does not exist.")
            }
        }
        return problems
    }

    static func checkSubsetProblem(_ value: String) -> String? {
        // Match decimal bounds exactly, without floating-point rounding or integer overflow.
        if value.wholeMatch(of: /0*(0\.[1-9][0-9]*|[1-9][0-9]?(\.[0-9]+)?|100(\.0+)?)%/) != nil ||
            value.wholeMatch(of: /0*[1-9][0-9]*[KMGT]?/) != nil { return nil }
        if let fraction = value.wholeMatch(of: /0*([1-9][0-9]*)\/0*([1-9][0-9]*)/) {
            let part = fraction.1, total = fraction.2
            if part.count < total.count || (part.count == total.count && part <= total) { return nil }
        }
        return "Enter a monthly check of 0.1% to 100%, a positive fraction no greater than one (1/10), or a positive size (500M)."
    }

    private var scheduleProblems: [String] {
        var problems: [String] = []
        if !(5...1440).contains(intervalMinutes) { problems.append("Back up at least once a day and at most every 5 minutes.") }
        if !(1...365).contains(keepAllDays), hourlyRetention != originalHourly {
            problems.append("Keep hourly backups for 1 to 365 days.")
        }
        if keepDailyDays < keepAllDays, hourlyRetention != originalHourly || dailyRetention != originalDaily {
            problems.append("Keep daily backups for at least as long as hourly backups.")
        }
        if !(1...720).contains(watchdogHours) { problems.append("The alert waits 1 to 720 hours.") }
        else if watchdogHours * 60 <= intervalMinutes {
            problems.append("The alert must wait longer than the time between backups, or it goes off between runs.")
        }
        return problems
    }

    // MARK: - Settings files

    /// The config values these answers set.
    func configValues(home: String, resticBinary: String, passwordFile: String?) -> [(String, String)] {
        var values: [(String, String)] = [
            ("RESTIC_REPOSITORY", repository),
            ("RESTIC_HOST", host.trimmingCharacters(in: .whitespaces)),
            ("RESTIC_BIN", resticBinary),
            ("PASSWORD_MANAGER", passwordManager.trimmingCharacters(in: .whitespaces)),
        ]
        if choice != .recover {
            values += [
                ("BACKUP_INTERVAL_MINUTES", "\(intervalMinutes)"),
                ("KEEP_HOURLY", hourlyRetention),
                ("KEEP_DAILY", dailyRetention),
                ("WATCHDOG_HOURS", "\(watchdogHours)"),
                ("CHECK_SUBSET", checkSubset.contains("%") || checkSubset.contains("/")
                    ? checkSubset : String(checkSubset.drop(while: { $0 == "0" }))),
            ]
        }
        if let passwordFile { values.append(("RESTIC_PASSWORD_FILE", passwordFile)) }
        return values
    }

    /// backup-paths: "." for the whole home folder, or one folder per line.
    var backupPathsText: String {
        let header = "# Folders to back up, relative to the home folder; \".\" is the whole home folder.\n# Written by macOS Restic Pilot. Edit Settings in the app changes it too.\n"
        return header + (wholeHome ? "." : folders.joined(separator: "\n")) + "\n"
    }

    var excludesText: String {
        excludes.hasSuffix("\n") || excludes.isEmpty ? excludes : excludes + "\n"
    }

    /// Answers that describe settings already on disk, for Edit Settings.
    static func from(config: BackupConfig, paths: String?, excludes: String?) -> SetupAnswers {
        var answers = SetupAnswers(host: config.host, excludes: excludes ?? "")
        let repo = config.repository
        if repo.hasPrefix("s3:"), config.isBackblaze, !repo.contains("://") {
            let parts = repo.dropFirst(3).split(separator: "/", maxSplits: 2).map(String.init)
            answers.storage = .b2
            answers.endpoint = parts.first ?? ""
            answers.bucket = parts.count > 1 ? parts[1] : ""
            answers.bucketFolder = parts.count > 2 ? parts[2] : ""
        } else {
            answers.storage = .other
            answers.otherRepository = repo
        }
        answers.keySaved = true
        answers.usesPasswordFile = config.passwordFile != nil
        answers.passwordSaved = !answers.usesPasswordFile
        answers.choice = .connect
        answers.passwordManager = config.passwordManager ?? ""
        // Keep significant spaces so validation can flag them instead of selecting another folder.
        let lines = (paths ?? ".").split(separator: "\n").filter { !$0.hasPrefix("#") }.map(String.init)
        // Only an explicit dot selects the entire home. An empty list must be fixed.
        answers.wholeHome = lines == ["."]
        answers.folders = answers.wholeHome ? [] : lines
        answers.intervalMinutes = config.backupIntervalMinutes
        answers.checkSubset = config.checkSubset
        answers.keepAllDays = days(config.keepHourly) ?? 7
        answers.keepDailyDays = days(config.keepDaily) ?? 90
        answers.originalHourly = config.keepHourly
        answers.originalDaily = config.keepDaily
        answers.watchdogHours = config.watchdogHours
        return answers
    }

    /// Start the day controls at the next whole day. The original duration stays on disk until edited.
    static func days(_ duration: String) -> Int? {
        let units: [Character: Int] = ["h": 1, "d": 24, "w": 168, "m": 720, "y": 8760]
        var total = 0, number = ""
        for character in duration.lowercased() {
            if character.isNumber { number.append(character); continue }
            guard let unit = units[character], let count = Int(number) else { return nil }
            guard count <= (Int.max - total) / unit else { return nil }
            total += count * unit
            number = ""
        }
        return number.isEmpty && total > 0 ? (total - 1) / 24 + 1 : nil
    }

    /// A strong password that is easy to read back and type: five groups of five letters and
    /// digits, about 128 bits.
    static func suggestedPassword() -> String {
        let alphabet = Array("abcdefghijkmnpqrstuvwxyzABCDEFGHJKLMNPQRSTUVWXYZ23456789")
        var generator = SystemRandomNumberGenerator()
        return (0..<5).map { _ in String((0..<5).map { _ in alphabet.randomElement(using: &generator)! }) }
            .joined(separator: "-")
    }
}

/// Only a missing directory entry permits defaults. A broken link, a non-file or invalid
/// UTF-8 must never widen a backup or discard skip rules when setup is run again.
struct SetupFolderFiles {
    let paths: String?
    let excludes: String?
    let problems: [String]

    init(directory: URL) {
        var errors: [String] = []
        func read(_ name: String) -> String? {
            let url = directory.appending(path: name)
            var info = stat()
            if lstat(url.path, &info) != 0 && errno == ENOENT { return nil }
            guard BackupConfig.excludesState(at: url) == .readable,
                  let text = try? String(contentsOf: url, encoding: .utf8) else {
                errors.append("Setup can’t read \(name). Repair the file or its permissions and reopen setup.")
                return nil
            }
            return text
        }
        paths = read("backup-paths")
        excludes = read("excludes")
        problems = errors
    }
}

/// Writes plain `KEY="value"` lines into the config file, keeping its comments and layout.
enum ConfigWriter {
    enum Failure: LocalizedError {
        case unsafe(String, String)
        var errorDescription: String? {
            if case .unsafe(let key, let problem) = self { return "\(key) \(problem)." }
            return nil
        }
    }

    /// Why a value cannot go in a double-quoted zsh string the app can also read, or nil.
    static func problem(with value: String) -> String? {
        if value.contains(where: \.isNewline) { return "cannot contain a line break" }
        for character in ["\"", "`", "\\", "$"] where value.contains(character) { return "cannot contain \(character)" }
        return nil
    }

    /// A value as written: double-quoted, with the home folder as $HOME.
    static func quoted(_ value: String, home: String) -> String {
        var text = value
        if text == home { text = "$HOME" } else if text.hasPrefix(home + "/") { text = "$HOME" + text.dropFirst(home.count) }
        return "\"" + text + "\""
    }

    /// The config text with each key set: the key's line is changed in place, or added at the
    /// end. Values that already match are left alone, so the file changes only where it must.
    static func update(_ text: String, with values: [(String, String)], home: String) throws -> String {
        var lines = text.components(separatedBy: "\n")
        if lines.last == "" { lines.removeLast() }
        let current = BackupConfig.parse(text, home: home)
        var added: [String] = []
        for (key, value) in values {
            if let problem = problem(with: value) { throw Failure.unsafe(key, problem) }
            if current[key] == value { continue }
            let line = "\(key)=\(quoted(value, home: home))"
            if let index = lines.lastIndex(where: { $0.trimmingCharacters(in: .whitespaces).hasPrefix(key + "=") }) {
                lines[index] = line
            } else {
                added.append(line)
            }
        }
        if !added.isEmpty {
            if lines.last?.isEmpty == false { lines.append("") }
            lines.append("# Set by macOS Restic Pilot.")
            lines += added
        }
        return lines.joined(separator: "\n") + "\n"
    }
}
