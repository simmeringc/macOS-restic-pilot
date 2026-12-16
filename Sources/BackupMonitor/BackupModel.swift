import Foundation
import Observation

/// Everything the app shows, refreshed every 10 seconds from the log files and launchd.
@MainActor @Observable
final class BackupModel {
    enum Health { case healthy, running, warning, late, failing, unknown }

    private(set) var runs: [RunRecord] = []
    private var parsedLines: [RunRecord] = []
    private var statusSignature: String?
    private(set) var lastSuccess: Date?
    private(set) var lastStart: Date?
    private(set) var lastFinish: Date?
    private(set) var lastCheckMonth: String?
    private(set) var lastPruneDay: String?
    private(set) var schedulePending = false
    private(set) var backupJob = JobState()
    private(set) var watchdogJob = JobState()
    private(set) var progress: LiveProgress?
    private(set) var refreshedAt: Date?
    private(set) var startingBackup = false
    /// Set by the menu panel to open the window on a section.
    var requestedSection: SidebarItem?
    var activityDay: Date?
    var revealPath: String?
    var recoveryRunning = false
    var recoveryMessage: String?
    var attentionSection: SidebarItem {
        if lastBackupRun?.outcome == .fail { return .activity }
        if startError != nil { return .schedule }
        if issues.contains(where: { [.check, .restoreTest].contains($0.kind) }) { return .security }
        if schedulePending || !backupJob.loaded || !watchdogJob.loaded { return .schedule }
        return repoError == nil && localSnapshot != nil ? .activity : .snapshots
    }
    /// The window shows setup instead of the sections: on a Mac with no settings yet, or when
    /// setup is run again from Schedule.
    var setupActive: Bool
    /// The restore shown in the Restore sheet. Kept here so it survives leaving the section.
    var restoreJob: RestoreJob?

    // Repository data from restic (slower; refreshed every 10 minutes and after each backup).
    private(set) var inventory: [Snapshot] = []
    var hostOverride: String?
    var extraSnapshots: [Snapshot] = []
    var archive: LocalArchive?
    var browsing: [Snapshot] { archive == nil ? inventory : extraSnapshots }
    func usePrimary() { archive = nil; extraSnapshots = []; hostOverride = nil }
    var host: String { hostOverride ?? config.host }
    var snapshots: [Snapshot] { browsing.filter { $0.hostname == host } }
    var localSnapshot: Snapshot? { inventory.first { $0.hostname == config.host } }
    var startError: String?
    private let dependencies: Dependencies
    private var config: BackupConfig
    private var paths: Paths.Scoped
    private var generation = 0
    enum StatsSource: Equatable { case cache(String), statusLog }
    private(set) var stats: RepoStats?
    private(set) var statsMeasuredAt: Date?
    private(set) var statsSource: StatsSource?
    private(set) var statsError: String?
    private(set) var refreshingStats = false
    private var statsTask: Task<Void, Never>?
    private var statsRequest = 0
    private(set) var repoError: String?
    private var repositoryTask: Task<Void, Never>?
    var loadingRepository: Bool { repositoryTask != nil }
    private(set) var repositoryLoadedAt: Date?
    private var repositoryAttemptAt: Date?

    // Security audit (talks to B2; run when the section opens).
    private(set) var auditItems: [AuditItem] = []
    private(set) var auditing = false
    private(set) var auditedAt: Date?

    private(set) var diskFree: Int64?
    /// When the running restic backup process started (from the process itself, so it is known
    /// even for runs that write no progress file).
    private(set) var runStartedAt: Date?

    @MainActor struct Dependencies {
        var home = Paths.home
        var loadConfig: () -> BackupConfig = {
            ConfigStore.shared.reload()
            return Paths.config
        }
        var now: () -> Date = { .now }
        var job: @MainActor (String) async -> JobState = { await JobState.read(label: $0) }
        var startTime: @MainActor () async -> Date? = { await BackupModel.resticStartTime() }
        var snapshots: @MainActor (String) async throws -> [Snapshot] = { try await Restic.snapshots(expectedScope: $0) }
        var stats: @MainActor (String) async throws -> RepoStats = { try await Restic.stats(expectedScope: $0) }
    }

    init(dependencies: Dependencies = Dependencies(), startLoop: Bool = true) {
        self.dependencies = dependencies
        let initial = dependencies.loadConfig()
        config = initial
        paths = Paths.Scoped(home: dependencies.home, scope: initial.scope)
        setupActive = !initial.found
        if startLoop { Task { await self.refreshLoop() } }
    }

    private func refreshLoop() async {
        while !Task.isCancelled {
            await refresh()
            try? await Task.sleep(for: .seconds(10))
        }
    }

    func refresh() async {
        let current = dependencies.loadConfig()
        if current != config { config = current }
        let scope = current.scope
        if paths.scope != scope {
            generation += 1
            cancelStatsRefresh()
            repositoryTask?.cancel()
            repositoryTask = nil
            paths = Paths.Scoped(home: dependencies.home, scope: scope)
            stats = nil; statsMeasuredAt = nil; statsSource = nil; statsError = nil
            inventory = []; repoError = nil; usePrimary()
            lastSuccess = nil; progress = nil; runStartedAt = nil
            repositoryLoadedAt = nil; repositoryAttemptAt = nil
            statusSignature = nil; runs = []; issues = []; parsedLines = []; auditItems = []; auditedAt = nil
            startError = nil; recoveryMessage = nil
        }
        let token = generation
        var cached = CachedRepoStats.load(from: paths.statsCache)
        if let cached { applyCache(cached) }
        let successMarker = Self.readEpoch(paths.lastSuccess)
        schedulePending = FileManager.default.fileExists(atPath: paths.pendingSchedule.path)
        lastStart = Self.readEpoch(paths.lastStart)
        lastFinish = Self.readEpoch(paths.lastFinish)
        lastCheckMonth = Self.readText(paths.lastCheck)
        lastPruneDay = Self.readText(paths.lastPrune)
        // status.log only changes a few times an hour; parse it only then.
        let attributes = try? FileManager.default.attributesOfItem(atPath: paths.statusLog.path(percentEncoded: false))
        let signature = "\((attributes?[.size] as? Int) ?? -1)-\((attributes?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0)"
        if signature != statusSignature && statusSignature != "synthetic" {
            // Lossy decode: one malformed byte must not hide every run.
            let text = (try? Data(contentsOf: paths.statusLog)).map { String(decoding: $0, as: UTF8.self) } ?? ""
            let parsed = await Task.detached { RunRecord.parseLines(text) }.value
            guard token == generation else { return }
            parsedLines = parsed
            statusSignature = signature
            // A measurement may have been written while parsing a long log.
            if cached == nil {
                cached = CachedRepoStats.load(from: paths.statsCache)
                if let cached { applyCache(cached) }
            }
        }
        if cached == nil { applyDailySize() }
        let demo = SnapshotRunner.outputDirectory != nil && CommandLine.arguments.contains("--portfolio")
        let watchdog = demo ? JobState(loaded: true) : await dependencies.job(Paths.watchdogJob)
        guard token == generation else { return }
        let wasBackingUp = isBackingUp
        let job = demo ? JobState(loaded: true) : await dependencies.job(Paths.backupJob)
        guard token == generation else { return }
        watchdogJob = watchdog
        backupJob = job
        if job.running { startError = nil }
        // Reassign only on change: every view showing runs redraws when it is set.
        let latest = Array(RunRecord.markInterrupted(parsedLines, backupRunning: isBackingUp).reversed())
        if latest != runs { runs = latest; issues = Self.unresolved(latest) }
        lastSuccess = Self.successDate(marker: successMarker, runs: latest)
        progress = isBackingUp ? LiveProgress.read(from: paths.currentRun, startedAt: lastStart) : nil
        let started = isBackingUp ? await dependencies.startTime() : nil
        guard token == generation else { return }
        runStartedAt = started
        diskFree = (try? paths.home.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?
            .volumeAvailableCapacityForImportantUsage
        let now = dependencies.now()
        refreshedAt = now
        let stale = repositoryAttemptAt.map { now.timeIntervalSince($0) >= 600 } ?? true
        if config.found && ((wasBackingUp && !isBackingUp) || stale) { startRepositoryLoad() }
    }

    func loadRepository() async {
        await startRepositoryLoad().value
    }

    /// Reserve the request synchronously so overlapping ticks share the same inventory read.
    @discardableResult
    private func startRepositoryLoad() -> Task<Void, Never> {
        if let repositoryTask { return repositoryTask }
        let token = generation
        repositoryAttemptAt = dependencies.now()
        let task = Task {
            defer {
                if token == generation {
                    repositoryAttemptAt = dependencies.now()
                    repositoryTask = nil
                }
            }
            guard token == generation else { return }
            do {
                let fresh = try await dependencies.snapshots(paths.scope)
                guard token == generation else { return }
                inventory = fresh
                repoError = nil
                repositoryLoadedAt = dependencies.now()
            } catch {
                if token == generation { repoError = error.localizedDescription }
            }
        }
        repositoryTask = task
        return task
    }

    private func applyCache(_ cached: CachedRepoStats, fromDisk: Bool = true) {
        if fromDisk, statsSource == .cache("manual"), let measured = statsMeasuredAt, cached.measuredAt < measured { return }
        let source = StatsSource.cache(cached.source)
        guard stats != cached.repoStats || statsMeasuredAt != cached.measuredAt || statsSource != source else { return }
        stats = cached.repoStats
        statsMeasuredAt = cached.measuredAt
        statsSource = source
    }

    private func applyDailySize() {
        // Parsed lines are oldest first. Only backup records can be marked interrupted.
        guard let run = parsedLines.last(where: { $0.kind == .size && $0.repositoryBytes != nil }),
              let bytes = run.repositoryBytes else { return }
        if statsSource == .statusLog, statsMeasuredAt == run.date, stats?.totalSize == bytes { return }
        stats = RepoStats(totalSize: bytes, totalUncompressedSize: 0, compressionSpaceSaving: 0,
                          totalBlobCount: 0, snapshotsCount: 0)
        statsMeasuredAt = run.date
        statsSource = .statusLog
    }

    @discardableResult
    func refreshStats() -> Task<Void, Never> {
        if let statsTask { return statsTask }
        statsRequest += 1
        let request = statsRequest
        let token = generation
        let scope = paths.scope
        let url = paths.statsCache
        refreshingStats = true
        statsError = nil
        let task = Task {
            defer {
                // Cancel can be followed immediately by a replacement in the same scope.
                if token == generation && request == statsRequest {
                    refreshingStats = false
                    statsTask = nil
                }
            }
            do {
                try Task.checkCancellation()
                let totals = try await dependencies.stats(scope)
                guard token == generation, !Task.isCancelled else { return }
                let measurement = CachedRepoStats(measuredAt: dependencies.now(), source: "manual", repoStats: totals)
                try measurement.save(to: url)
                applyCache(measurement, fromDisk: false)
            } catch {
                guard token == generation, !Task.isCancelled, !(error is CancellationError) else { return }
                statsError = error.localizedDescription
            }
        }
        statsTask = task
        return task
    }

    func cancelStatsRefresh() {
        statsTask?.cancel()
        statsTask = nil
        refreshingStats = false
    }

    func runAudit() async {
        guard !auditing else { return }
        auditing = true
        let token = generation
        let items = await Audit.run(lastBackup: lastBackupRun, latestSnapshot: localSnapshot)
        guard token == generation else { auditing = false; return }
        auditItems = items
        auditedAt = .now
        auditing = false
    }

    /// A backup is running when launchd says the job is running (the lock alone can be stale).
    var isBackingUp: Bool { backupJob.running }

    /// The latest finished backup (succeeded, partial, failed or interrupted).
    var lastBackupRun: RunRecord? { runs.first { $0.kind == .backup && [.ok, .warn, .fail].contains($0.outcome) } }

    var lastSavedBackup: RunRecord? { runs.first { $0.kind == .backup && $0.snapshot != nil } }
    var lastSavedIncomplete: Bool { lastSavedBackup?.outcome == .warn && lastSavedBackup?.onlyVanishedFiles != true }

    /// Older helpers advanced last-success even on unreadable files. Only replace a
    /// marker that falls in the same minute as a recorded incomplete snapshot.
    nonisolated static func successDate(marker: Date?, runs: [RunRecord]) -> Date? {
        guard let marker else { return nil }
        let match = runs.firstIndex {
            $0.kind == .backup && $0.snapshot != nil && (0..<60).contains(marker.timeIntervalSince($0.date))
        }
        guard let match, runs[match].outcome == .warn, !runs[match].onlyVanishedFiles else { return marker }
        return runs[(match + 1)...].first { $0.kind == .backup && $0.outcome == .ok && $0.snapshot != nil }?.date
    }

    var lastCleanup: RunRecord? { runs.first { $0.kind == .cleanup } }
    var lastCheck: RunRecord? { runs.first { $0.kind == .check } }

    var lastTest: RunRecord? { runs.first { $0.kind == .restoreTest } }
    private(set) var issues: [RunRecord] = []

    // Newest first. A later success clears only its own task.
    nonisolated static func unresolved(_ runs: [RunRecord]) -> [RunRecord] {
        var seen = Set<RunRecord.Kind>()
        var unresolved: [RunRecord] = []
        for run in runs where [.backup, .configs, .cleanup, .check, .restoreTest].contains(run.kind) {
            guard [.fail, .warn, .ok].contains(run.shownOutcome), seen.insert(run.kind).inserted else { continue }
            if run.shownOutcome != .ok { unresolved.append(run) }
        }
        // A short sample cannot clear a previous mismatch. Only a complete pass can.
        if let index = unresolved.firstIndex(where: { $0.kind == .restoreTest && $0.outcome == .warn }),
           let prior = runs.first(where: { $0.kind == .restoreTest && [.ok, .fail].contains($0.outcome) }),
           prior.outcome == .fail { unresolved[index] = prior }
        return unresolved
    }

    var attention: String? {
        if lastBackupRun?.outcome == .fail { return "Last backup failed. " + (lastBackupRun?.summary ?? "") }
        if let startError { return startError }
        if let issue = issues.first(where: { ($0.kind == .check || $0.kind == .restoreTest) && $0.outcome == .fail }) {
            return "\(issue.kind.rawValue) failed. Review the result in Security."
        }
        if issues.contains(where: { $0.kind == .restoreTest && $0.outcome == .warn }) {
            return "Restore test incomplete. Review the sample in Security."
        }
        if refreshedAt != nil && !backupJob.loaded { return "Backup schedule unavailable. Check Schedule." }
        if refreshedAt != nil && !watchdogJob.loaded { return "Watchdog unavailable. Check Schedule." }
        if schedulePending { return Setup.pendingMessage }
        if lastBackupRun?.outcome == .warn && lastSavedIncomplete {
            return "Backup incomplete. Some files could not be read. Review Activity for details."
        }
        if repoError != nil { return "Repository refresh failed. Check Snapshots." }
        if lastSuccess != nil && repositoryLoadedAt != nil && localSnapshot == nil {
            return "No snapshot found for this Mac. Check Snapshots."
        }
        if let issue = issues.first(where: { $0.kind != .backup }) { return issue.kind.rawValue + " needs attention." }
        return nil
    }

    var health: Health {
        let base = Self.health(isBackingUp: isBackingUp, lastBackupRun: lastBackupRun, lastSuccess: lastSuccess, hasRuns: !runs.isEmpty,
                    interval: TimeInterval(config.backupIntervalMinutes * 60), watchdog: TimeInterval(config.watchdogHours) * 3600,
                    now: dependencies.now())
        if issues.contains(where: { ($0.kind == .check || $0.kind == .restoreTest) && $0.outcome == .fail }) { return .failing }
        return attention != nil && base != .failing && base != .late ? .warning : base
    }

    /// Age of the last success past which the icon turns late (yellow) and failing (red).
    nonisolated static func lateAfter(interval: TimeInterval) -> TimeInterval { 1.5 * interval }
    nonisolated static func failingAfter(interval: TimeInterval, watchdog: TimeInterval) -> TimeInterval { max(watchdog, 2 * interval) }

    /// "90 minutes", "3 hours": whole hours as hours, anything else in minutes.
    nonisolated static func span(_ seconds: TimeInterval) -> String {
        let hours = Int((seconds / 3600).rounded())
        if seconds.truncatingRemainder(dividingBy: 3600) == 0 { return "\(hours) hour\(hours == 1 ? "" : "s")" }
        return "\(Int((seconds / 60).rounded())) minutes"
    }

    /// Failing (red) once the watchdog would alert (3 hours by default) or when the last run
    /// failed; late (yellow) after one and a half intervals between backups, even if the last run
    /// also had warnings, so an overdue backup is never hidden; otherwise warning (orange) when the
    /// last run was saved but couldn't read some files or lost files that vanished mid-backup.
    nonisolated static func health(isBackingUp: Bool, lastBackupRun: RunRecord?, lastSuccess: Date?, hasRuns: Bool,
                                   interval: TimeInterval = 3600, watchdog: TimeInterval = 3 * 3600,
                                   now: Date = .now) -> Health {
        if isBackingUp { return lastBackupRun?.outcome == .fail ? .failing : .running }
        guard let lastSuccess else { return hasRuns ? .failing : .unknown }
        if lastBackupRun?.outcome == .fail { return .failing }
        let age = now.timeIntervalSince(lastSuccess)
        if age > Self.failingAfter(interval: interval, watchdog: watchdog) { return .failing }
        if age > Self.lateAfter(interval: interval) { return .late }
        if lastBackupRun?.shownOutcome == .warn { return .warning }   // saved, but files unreadable or vanished
        return .healthy
    }

    /// launchd (StartInterval) starts the job an hour after the previous run exits, so a long run
    /// pushes the schedule back. Without a recorded exit, the last event the job logged stands in.
    /// If that hour has passed (the Mac was asleep), launchd runs the job as soon as it can.
    var nextRun: Date? {
        guard !schedulePending, backupJob.loaded, !isBackingUp else { return nil }
        let jobKinds: Set<RunRecord.Kind> = [.backup, .configs, .cleanup, .check, .size, .restoreTest]
        guard let finished = lastFinish ?? runs.first(where: { jobKinds.contains($0.kind) })?.date else { return nil }
        return max(finished.addingTimeInterval(TimeInterval(config.backupIntervalMinutes * 60)), dependencies.now())
    }

    func backUpNow() async {
        guard !setupActive, !isBackingUp, !startingBackup, !recoveryRunning else { return }
        startingBackup = true
        defer { startingBackup = false }
        startError = nil
        let result = await Shell.run("/bin/launchctl", ["kickstart", "gui/\(getuid())/\(Paths.backupJob)"])
        if result.status != 0 {
            startError = "Couldn’t start backup. Check the job in Schedule."
            return
        }
        try? await Task.sleep(for: .seconds(2))
        await refresh()
    }

    /// Developer scale test (`--snapshot <dir> --scale-test`): replaces the log with two years of
    /// synthetic hourly history so charts and tables can be checked at the size they will reach.
    func loadSyntheticHistory() -> TimeInterval {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        var lines: [String] = []
        var generator = SystemRandomNumberGenerator()
        let hours = 2 * 365 * 24
        let start = Date.now.addingTimeInterval(-Double(hours) * 3600)
        for hour in 0..<hours {
            let date = start.addingTimeInterval(Double(hour) * 3600)
            let stamp = formatter.string(from: date)
            lines.append("\(stamp) START backup 13 folders")
            if hour % 997 == 0 {
                lines.append("\(stamp) FAIL exit 1  no snapshot  \"unable to open repository\"")
                lines.append("\(stamp) ALERT Backup failed: unable to open repository.")
                continue
            }
            let bytes = Int64(pow(10, Double.random(in: 4...9, using: &generator)))
            lines.append("\(stamp) OK   snapshot \(String(format: "%08x", hour))  \(hour % 40) new, \(hour % 90) changed  +\(bytes) bytes  \(60 + hour % 120)s")
            if hour % 24 == 3 {
                let size = Int64(1.5e12 + Double(hour) / Double(hours) * 1.1e12)
                lines.append("\(stamp) OK   forget+prune  removed \(hour % 5) snapshots  40s")
                lines.append("\(stamp) OK   repository size \(size) bytes")
            }
        }
        let clock = ContinuousClock.now
        parsedLines = RunRecord.parseLines(lines.joined(separator: "\n"))
        runs = RunRecord.markInterrupted(parsedLines, backupRunning: false).reversed()
        statusSignature = "synthetic"
        let elapsed = ContinuousClock.now - clock
        return Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
    }

    private static func resticStartTime() async -> Date? {
        let pid = await Shell.run("/usr/bin/pgrep", ["-f", "^\(Paths.config.resticBinary) backup"]).output
            .split(separator: "\n").first.map(String.init)
        guard let pid else { return nil }
        let started = await Shell.run("/bin/ps", ["-o", "lstart=", "-p", pid]).output.trimmingCharacters(in: .whitespacesAndNewlines)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "EEE MMM d HH:mm:ss yyyy"
        return formatter.date(from: started.replacingOccurrences(of: "  ", with: " "))
    }

    private static func readText(_ url: URL) -> String? {
        (try? String(contentsOf: url, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func readEpoch(_ url: URL) -> Date? {
        readText(url).flatMap(TimeInterval.init).map(Date.init(timeIntervalSince1970:))
    }
}
