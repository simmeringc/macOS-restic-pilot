import Foundation

/// Every file and job the app reads. They are written by the restic-data scripts, which the
/// installer puts in ~/.local/bin, and configured in ~/.config/backup-monitor. The app
/// appends restore results to status.log and saves manual storage measurements.
enum Paths {
    static let home = FileManager.default.homeDirectoryForCurrentUser
    /// Capture a single destination for every file read or written by a refresh.
    struct Scoped {
        let home: URL
        let scope: String
        var configDir: URL { home.appending(path: ".config/backup-monitor") }
        var logDir: URL { home.appending(path: "Library/Logs/restic-data").appending(path: scope) }
        var statusLog: URL { logDir.appending(path: "status.log") }
        var statsCache: URL { logDir.appending(path: "stats-cache.json") }
        var lastSuccess: URL { logDir.appending(path: "last-success") }
        var lastStart: URL { logDir.appending(path: "last-start") }
        /// launchd starts the next run one interval after the backup script exits.
        var lastFinish: URL { logDir.appending(path: "last-finish") }
        var lastCheck: URL { logDir.appending(path: "last-check") }
        var lastPrune: URL { logDir.appending(path: "last-prune") }
        var currentPhase: URL { logDir.appending(path: "current-phase") }
        var currentRun: URL { logDir.appending(path: "current-run.jsonl") }
        var pendingSchedule: URL { home.appending(path: "Library/Application Support/Backup Monitor/reload-pending-\(Paths.backupJob)") }
    }

    private static var scoped: Scoped { Scoped(home: home, scope: config.scope) }
    static var logDir: URL { scoped.logDir }
    static var statusLog: URL { scoped.statusLog }
    static var statsCache: URL { scoped.statsCache }
    static var lastSuccess: URL { scoped.lastSuccess }
    static var lastStart: URL { scoped.lastStart }
    static var lastFinish: URL { scoped.lastFinish }
    static var lastCheck: URL { scoped.lastCheck }
    static var lastPrune: URL { scoped.lastPrune }
    static var currentPhase: URL { scoped.currentPhase }
    static var currentRun: URL { scoped.currentRun }
    static let runningLock = home.appending(path: "Library/Logs/restic-data/.running")

    static let binDir = home.appending(path: ".local/bin")
    static let resticWrapper = binDir.appending(path: "restic-data")

    /// Shared with the scripts: the settings folder and the files in it.
    static let configDir = home.appending(path: ".config/backup-monitor")
    static let configFile = configDir.appending(path: "config")
    /// The folders the backup includes ("." is the whole home folder).
    static let backupPathsFile = configDir.appending(path: "backup-paths")
    /// The restic patterns the backup skips.
    static let excludesFile = configDir.appending(path: "excludes")
    /// What the config mirror copies.
    static let mirrorRulesFile = configDir.appending(path: "mirror-rules")

    static let backupJob = "com.simmeringc.restic-data-backup"
    static let watchdogJob = "com.simmeringc.restic-data-watchdog"
    static var pendingSchedule: URL { scoped.pendingSchedule }
    /// Time between backups (BACKUP_INTERVAL_MINUTES, an hour by default).
    static var jobInterval: TimeInterval { TimeInterval(config.backupIntervalMinutes * 60) }

    /// The settings in effect, reread on every refresh.
    static var config: BackupConfig { ConfigStore.shared.current }

    /// The folder restic-data-configs mirrors config files into (MIRROR_DIR), or nil when the
    /// config mirror is off.
    static var configMirror: URL? { config.mirrorDirectory.map { URL(filePath: $0, directoryHint: .isDirectory) } }

    /// The mirror's name for a top-level item of home: the leading dot is dropped so nothing in
    /// the mirror is hidden (~/.zshrc is home/zshrc). Names further down keep their dots.
    static func mirrorName(_ name: String) -> String {
        name.hasPrefix(".") ? String(name.dropFirst()) : name
    }

    /// Mirror names restic-data-configs never writes from a hidden item (its `reserved` list):
    /// Library, which mirrors ~/Library, and the MIRROR_KEEP names another tool writes there.
    /// Compared lowercased.
    static var mirrorReserved: Set<String> { Set(["library"] + config.mirrorKeep.map { $0.lowercased() }) }

    /// Where a mirror keeps a path relative to home: ".local/bin/x" is "home/local/bin/x".
    static func mirrorURL(forHomeRelative path: String, in mirror: URL) -> URL {
        let parts = path.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
        return mirror.appending(path: "home/" + ([mirrorName(parts[0])] + parts.dropFirst()).joined(separator: "/"))
    }

    /// The B2 bucket the repository lives in, for display and the key checks.
    static var bucket: String { config.bucket ?? "your bucket" }
}
