import Foundation
import Testing
@testable import BackupMonitor

@Suite @MainActor
struct RepositoryRefreshTests {
    /// Suspend a fake command even after cancellation, so late completions are deterministic.
    @MainActor private final class Gate {
        private var continuation: CheckedContinuation<Void, Never>?
        var waiting: Bool { continuation != nil }

        func pause() async {
            await withCheckedContinuation { continuation = $0 }
        }

        func release() {
            continuation?.resume()
            continuation = nil
        }
    }

    @MainActor private final class Fixture {
        let home = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        var config: BackupConfig
        var now = Date(timeIntervalSince1970: 1_800_000_000)
        var running = false
        var snapshotCalls: [String] = []
        var statsCalls: [String] = []
        var snapshots: [Snapshot] = []
        var totals = RepoStats(totalSize: 160, totalUncompressedSize: 200, compressionSpaceSaving: 20,
                               totalBlobCount: 6, snapshotsCount: 2)
        var snapshotGate: Gate?
        var statsGate: Gate?
        var auditGate: Gate?
        var failSnapshots = false
        var failStats = false
        var paths: Paths.Scoped { Paths.Scoped(home: home, scope: config.scope) }

        init() throws {
            config = BackupConfig(values: ["RESTIC_REPOSITORY": "repo"], home: home.path, hostName: "my-mac")
            config.found = true
            try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        }

        deinit { try? FileManager.default.removeItem(at: home) }

        func model() -> BackupModel {
            let dependencies = BackupModel.Dependencies(
                home: home, loadConfig: { self.config }, now: { self.now },
                job: { JobState(loaded: true, running: $0 == Paths.backupJob && self.running) },
                startTime: { self.now },
                snapshots: { scope in
                    self.snapshotCalls.append(scope)
                    let result = self.snapshots
                    await self.snapshotGate?.pause()
                    if self.failSnapshots { throw Restic.Failure.command("Inventory offline") }
                    return result
                },
                audit: { _, _ in
                    let fingerprint = Audit.fingerprint(for: self.config, configDir: self.paths.configDir)
                    let item = AuditItem(id: "sample", title: "Sample", status: .pass, detail: "Test")
                    await self.auditGate?.pause()
                    return Audit.stamped([item], fingerprint: fingerprint)
                },
                stats: { scope in
                    self.statsCalls.append(scope)
                    let result = self.totals
                    await self.statsGate?.pause()
                    if self.failStats { throw Restic.Failure.command("Measurement offline") }
                    return result
                })
            return BackupModel(dependencies: dependencies, startLoop: false)
        }

        func snapshot(_ id: String) -> Snapshot {
            Snapshot(id: id, shortID: id, time: now, hostname: config.host, paths: [], tags: nil, summary: nil)
        }

        func writeLog() throws {
            try FileManager.default.createDirectory(at: paths.logDir, withIntermediateDirectories: true)
            try """
                2026-10-06 11:10 OK   repository size 100 bytes
                2026-10-07 11:10 OK   repository size 120 bytes
                2026-10-07 11:11 OK   repository size unavailable
                2026-10-07 11:12 OK   restore test  3 files matched  999 bytes  1s
                """.write(to: paths.statusLog, atomically: true, encoding: .utf8)
        }
    }

    private func waitUntil(_ ready: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !ready() && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(1)) }
        try #require(ready())
    }

    @Test func phaseTracksJobAndScopeWithoutReplayingStaleProgress() async throws {
        let box = try Fixture()
        let model = box.model()
        try box.writeLog()
        let paths = box.paths
        try "1000".write(to: paths.lastStart, atomically: true, encoding: .utf8)
        try Data(#"{"message_type":"status","percent_done":0.25}"#.utf8).write(to: paths.currentRun)
        func writePhase(_ phase: String, epoch: Int = 1000) throws {
            try Data(#"{"phase":"\#(phase)","startedAt":\#(epoch)}"#.utf8).write(to: paths.currentPhase)
        }
        try writePhase("backup")
        await model.refresh()
        #expect(model.currentPhase == nil && model.progress == nil)
        box.running = true
        for phase in CurrentPhase.Phase.allCases {
            try writePhase(phase.rawValue, epoch: 995)
            await model.refresh()
            #expect(model.currentPhase?.phase == phase)
            #expect((model.progress != nil) == (phase == .backup))
        }
        try writePhase("backup", epoch: 994)
        await model.refresh()
        #expect(model.currentPhase == nil)
        try writePhase("invalid")
        await model.refresh()
        #expect(model.currentPhase == nil)
        try Data("{".utf8).write(to: paths.currentPhase)
        await model.refresh()
        #expect(model.currentPhase == nil)
        try writePhase("stats")
        await model.refresh()
        #expect(model.currentPhase?.phase == .stats)
        box.running = false
        await model.refresh()
        #expect(model.currentPhase == nil)
        box.running = true
        await model.refresh()
        box.config.host = "other-mac"
        await model.refresh()
        #expect(model.currentPhase == nil)
    }

    @Test func incrementalLogParsesOnlyCompleteNewRecords() async throws {
        let box = try Fixture()
        let model = box.model()
        try FileManager.default.createDirectory(at: box.paths.logDir, withIntermediateDirectories: true)
        let log = box.paths.statusLog
        let initial = "2026-10-07 11:10 WARN heartbeat delivery failed\n\nmalformed\n"
        let partial = "2026-10-07 11:11 OK   check 17%  3s"
        try Data((initial + partial).utf8).write(to: log)
        let first = try #require(try StatusLogCursor().read(log))
        #expect(first.cursor.parsedOffset == initial.utf8.count)
        #expect(first.cursor.parsedNonEmptyLineCount == 2)
        #expect(try first.cursor.read(log) == nil)
        await model.refresh()
        #expect(model.runs.map(\.id) == ["line-0"])
        #expect(model.attention == "External check-in failed. Review Activity or Settings.")
        #expect(model.attentionSection == .activity)
        let writer = try FileHandle(forWritingTo: log)
        defer { try? writer.close() }
        try writer.seekToEnd()
        let extra = "\n2026-10-07 11:12 INFO unlock removed 1 stale lock(s)\n2026-10-07 11:13 OK   heartbeat"
        try writer.write(contentsOf: Data(extra.utf8))
        let appended = try #require(try first.cursor.read(log))
        #expect(appended.appending)
        #expect(appended.records.map(\.id) == ["line-2", "line-3"])
        #expect(appended.records.first?.checkSubset == "17%")
        await model.refresh()
        #expect(model.runs.map(\.id) == ["line-3", "line-2", "line-0"])
        #expect(model.issues.count == 1)
        try writer.write(contentsOf: Data("\n".utf8))
        await model.refresh()
        #expect(model.issues.isEmpty)
        #expect(model.runs == Array(RunRecord.parseLines(initial + partial + extra).reversed()))
        #expect(Set(model.runs.map(\.id)).count == 4)
    }

    @Test func logTruncationRotationReplacementAndScopeChange() async throws {
        let box = try Fixture()
        let model = box.model()
        try box.writeLog()
        let log = box.paths.statusLog
        await model.refresh()
        let short = "2026-10-07 11:14 OK   check 4%  1s\n"
        let long = "2026-10-07 11:15 OK   check 8%  4s\n" + short
        let file = try FileHandle(forWritingTo: log)
        defer { try? file.close() }
        try file.truncate(atOffset: 0)
        try file.write(contentsOf: Data(short.utf8))
        await model.refresh()
        #expect(model.runs.map(\.id) == ["line-0"])
        try file.truncate(atOffset: 0)
        try file.write(contentsOf: Data(long.utf8))
        await model.refresh()
        #expect(model.runs.last?.checkSubset == "8%")
        try FileManager.default.moveItem(at: log, to: box.home.appending(path: "old.log"))
        try Data((short + long).utf8).write(to: log)
        await model.refresh()
        #expect(model.runs == Array(RunRecord.parseLines(short + long).reversed()))
        try Data((long + short).utf8).write(to: log, options: .atomic)
        await model.refresh()
        #expect(model.runs == Array(RunRecord.parseLines(long + short).reversed()))
        box.config.repository = "new-repo"
        try FileManager.default.createDirectory(at: box.paths.logDir, withIntermediateDirectories: true)
        try Data(short.utf8).write(to: box.paths.statusLog)
        await model.refresh()
        #expect(model.runs == RunRecord.parseLines(short))
        try FileManager.default.removeItem(at: box.paths.statusLog)
        await model.refresh()
        #expect(model.runs.isEmpty)
    }

    @Test func auditInvalidationRejectsLateResultsEvenAfterRevertingAnEdit() async throws {
        let box = try Fixture()
        let model = box.model()
        await model.runAudit()
        #expect(model.auditItems.count == 1 && model.auditedAt == box.now)
        let gate = Gate()
        box.auditGate = gate
        let stale = Task { await model.runAudit() }
        try await waitUntil { gate.waiting }
        try FileManager.default.createDirectory(at: box.paths.configDir, withIntermediateDirectories: true)
        let flag = box.paths.configDir.appending(path: "enable-heartbeat-" + box.config.scope)
        try Data().write(to: flag)
        await model.refresh()
        #expect(model.auditItems.isEmpty && model.auditFingerprint == nil && model.auditedAt == nil)
        #expect(!model.auditing)
        try FileManager.default.removeItem(at: flag)
        await model.refresh()
        gate.release()
        await stale.value
        #expect(model.auditItems.isEmpty && model.auditedAt == nil)
        box.auditGate = nil
        await model.runAudit()
        #expect(model.auditFingerprint == Audit.fingerprint(for: box.config, configDir: box.paths.configDir))
        box.config.checkSubset = "3%"
        await model.refresh()
        #expect(model.auditItems.isEmpty && model.auditedAt == nil)
    }

    @Test func auditWaitsForTheNewDestinationHistory() async throws {
        let box = try Fixture()
        let model = box.model()
        try box.writeLog()
        await model.refresh()
        await model.runAudit()
        #expect(model.auditItems.count == 1)
        box.config.repository = "other-repo"
        await model.runAudit()
        #expect(model.auditItems.isEmpty && model.auditedAt == nil && !model.auditing)
        await model.refresh()
        await model.runAudit()
        #expect(model.auditItems.count == 1)
        #expect(model.auditFingerprint == Audit.fingerprint(for: box.config, configDir: box.paths.configDir))
    }

    @Test func scheduledMeasurementClearsManualErrorOnlyWhenNewer() async throws {
        let box = try Fixture()
        let model = box.model()
        box.now.addTimeInterval(0.75)
        await model.refreshStats().value
        let measured = try #require(model.statsMeasuredAt)
        #expect(measured.timeIntervalSince1970 == floor(box.now.timeIntervalSince1970))
        #expect(measured == CachedRepoStats.load(from: box.paths.statsCache)?.measuredAt)
        box.failStats = true
        await model.refreshStats().value
        for delta in [0.0, 1.0] {
            try CachedRepoStats(measuredAt: measured.addingTimeInterval(delta), source: "scheduled",
                                repoStats: box.totals).save(to: box.paths.statsCache)
            await model.refresh()
            #expect((model.statsError == nil) == (delta > 0))
        }
    }

    @Test func scriptCacheReadsOnlyChangedFiles() async throws {
        let box = try Fixture()
        let cache = ScriptFileCache()
        let script = BackupScript.wrapper
        let original = box.home.appending(path: script.relativePath)
        let mirror = box.home.appending(path: "mirror")
        let copy = Paths.mirrorURL(forHomeRelative: script.relativePath, in: mirror)
        for url in [original, copy] {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        }
        func row() async -> ScriptFile? {
            await cache.readAll([script], home: box.home, mirror: mirror)[script.id]
        }
        #expect(await row() == nil)
        try Data("one".utf8).write(to: original)
        #expect(await row()?.mirrored == false)
        try Data("one".utf8).write(to: copy)
        #expect(await row()?.mirrored == true)
        #expect(await row()?.executable == false)
        #expect(await cache.contentReads == 2)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: original.path)
        #expect(await row()?.executable == true)
        #expect(await cache.contentReads == 3)
        try Data("two".utf8).write(to: copy, options: .atomic)
        #expect(await row()?.mirrored == false)
        #expect(await cache.contentReads == 4)
        try Data("two".utf8).write(to: original, options: .atomic)
        #expect(await row()?.source == "two")
        #expect(await row()?.mirrored == true)
        #expect(await cache.contentReads == 5)
        try FileManager.default.removeItem(at: copy)
        #expect(await row()?.mirrored == false)
        let disabled = await cache.readAll([script], home: box.home, mirror: nil)
        #expect(disabled[script.id]?.mirrored == nil)
        try FileManager.default.removeItem(at: original)
        #expect(await row() == nil)
    }

    @Test func mirrorTreeScansOnChangesOnly() async throws {
        let box = try Fixture()
        let cache = ScheduleView.MirrorCache()
        let mirror = box.home.appending(path: "mirror")
        let nested = mirror.appending(path: "home/nested")
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        for _ in 0..<3 {
            #expect(await cache.readMirror(mirror, scope: "one", lastMirror: nil)?.files == 0)
        }
        #expect(await cache.scans == 1)
        try Data().write(to: nested.appending(path: "file"))
        let run = RunRecord.parseLines("2026-10-01 10:00 OK   config mirror 1 files").first
        #expect(await cache.readMirror(mirror, scope: "one", lastMirror: run)?.files == 1)
        try Data("# list\nbrew\n".utf8).write(to: mirror.appending(path: "Brewfile"))
        #expect(await cache.readMirror(mirror, scope: "one", lastMirror: run)?.brewEntries == 1)
        _ = await cache.readMirror(mirror, scope: "two", lastMirror: run)
        #expect(await cache.scans == 4)
        #expect(await cache.readMirror(box.home, scope: "two", lastMirror: run)?.files == 0)
        #expect(await cache.readMirror(nil, scope: "two", lastMirror: run) == nil)
    }

    @Test func emptyAndPartialResults() throws {
        let empty = RepoStats(totalSize: 0, totalUncompressedSize: 0, compressionSpaceSaving: 0,
                              totalBlobCount: 0, snapshotsCount: 0)
        #expect(try Restic.decoder.decode(RepoStats.self, from: Data("{}".utf8)) == empty)
        let partial = try Restic.decoder.decode(RepoStats.self, from: Data(#"{"total_size":32,"snapshots_count":1}"#.utf8))
        #expect(partial == RepoStats(totalSize: 32, totalUncompressedSize: 0, compressionSpaceSaving: 0,
                                    totalBlobCount: 0, snapshotsCount: 1))
        let json = Data(#"{"measuredAt":"2026-12-15T01:50:00.125Z"}"#.utf8)
        let cached = try JSONDecoder().decode(CachedRepoStats.self, from: json)
        #expect(cached.repoStats == empty)
        #expect(cached.source == "scheduled")
        #expect(cached.measuredAt == Restic.parseDate("2026-12-15T01:50:00Z")?.addingTimeInterval(0.125))
        let data = try JSONEncoder().encode(cached)
        let object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(object["measuredAt"] as? String == "2026-12-15T01:50:00Z")
        #expect(Set(object.keys) == ["measuredAt", "source", "totalSize", "totalUncompressedSize",
                                     "compressionSpaceSaving", "totalBlobCount", "snapshotsCount"])
    }

    @Test func repeatedTicksAndBackupCompletionOnlyReadSnapshots() async throws {
        let box = try Fixture()
        let model = box.model()
        await model.refresh()
        try await waitUntil { !model.loadingRepository }
        for _ in 0..<59 {
            box.now.addTimeInterval(10)
            await model.refresh()
        }
        #expect(box.snapshotCalls.count == 1)
        box.now.addTimeInterval(10)
        await model.refresh()
        try await waitUntil { !model.loadingRepository }
        #expect(box.snapshotCalls.count == 2)
        box.running = true
        await model.refresh()
        #expect(model.isBackingUp)
        box.running = false
        await model.refresh()
        try await waitUntil { !model.loadingRepository }
        #expect(box.snapshotCalls.count == 3)
        await model.loadRepository()
        await model.loadRepository()
        #expect(box.snapshotCalls == Array(repeating: box.config.scope, count: 5))
        #expect(model.stats == nil)
        #expect(box.statsCalls.isEmpty)
    }

    @Test(arguments: [false, true])
    func slowInventoryThrottlesFromCompletion(fails: Bool) async throws {
        let box = try Fixture()
        let model = box.model()
        let gate = Gate()
        box.snapshotGate = gate
        box.failSnapshots = fails
        await model.refresh()
        try await waitUntil { gate.waiting }
        box.now.addTimeInterval(900)
        await model.refresh()
        box.snapshotGate = nil
        gate.release()
        try await waitUntil { !model.loadingRepository }
        #expect(model.repoError == (fails ? "Inventory offline" : nil))
        #expect(model.repositoryLoadedAt == (fails ? nil : box.now))
        box.now.addTimeInterval(10)
        await model.refresh()
        #expect(!model.loadingRepository)
        #expect(box.snapshotCalls.count == 1)
        box.now.addTimeInterval(600)
        box.failSnapshots = false
        await model.refresh()
        try await waitUntil { !model.loadingRepository }
        #expect(box.snapshotCalls.count == 2)
        #expect(model.repoError == nil)
        #expect(model.repositoryLoadedAt == box.now)
        #expect(box.statsCalls.isEmpty)
    }

    @Test func scheduledCacheAndAtomicManualReplacement() async throws {
        let box = try Fixture()
        let url = box.paths.statsCache
        let old = CachedRepoStats(measuredAt: box.now.addingTimeInterval(-86400), source: "scheduled", repoStats: box.totals)
        try old.save(to: url)
        let previousFile = try FileHandle(forReadingFrom: url)
        defer { try? previousFile.close() }
        let model = box.model()
        await model.refresh()
        #expect(model.stats == old.repoStats)
        #expect(model.statsMeasuredAt == old.measuredAt)
        #expect(model.statsSource == .cache("scheduled"))
        #expect(box.statsCalls.isEmpty)
        box.totals = RepoStats(totalSize: 300, totalUncompressedSize: 400, compressionSpaceSaving: 25,
                               totalBlobCount: 9, snapshotsCount: 3)
        await model.refreshStats().value
        #expect(model.stats == box.totals)
        #expect(model.statsSource == .cache("manual"))
        #expect(model.statsMeasuredAt == box.now)
        #expect(model.statsError == nil)
        #expect(box.statsCalls == [box.config.scope])
        #expect(CachedRepoStats.load(from: url) == CachedRepoStats(measuredAt: box.now, source: "manual", repoStats: box.totals))
        // An open reader still sees the old file, never a truncated or overwritten object.
        let previous = try #require(try previousFile.readToEnd())
        #expect(try JSONDecoder().decode(CachedRepoStats.self, from: previous) == old)
        try old.save(to: url)
        await model.refresh()
        #expect(model.stats == box.totals)
        #expect(model.statsSource == .cache("manual"))
        let next = CachedRepoStats(measuredAt: box.now.addingTimeInterval(86400), source: "scheduled", repoStats: old.repoStats)
        try next.save(to: url)
        await model.refresh()
        #expect(model.stats == old.repoStats)
        #expect(model.statsSource == .cache("scheduled"))
    }

    @Test(arguments: [nil, "{", #"{"measuredAt":"bad"}"#, #"{"measuredAt":"2026-12-15T01:50:00Z","totalSize":-1}"#] as [String?])
    func dailyLogUntilValidCacheAppears(invalid: String?) async throws {
        let box = try Fixture()
        try box.writeLog()
        try invalid?.write(to: box.paths.statsCache, atomically: true, encoding: .utf8)
        let model = box.model()
        await model.refresh()
        #expect(model.stats == RepoStats(totalSize: 120, totalUncompressedSize: 0, compressionSpaceSaving: 0,
                                        totalBlobCount: 0, snapshotsCount: 0))
        #expect(model.statsSource == .statusLog)
        #expect(model.statsMeasuredAt == model.runs.first { $0.kind == .size && $0.repositoryBytes != nil }?.date)
        let json = #"{"measuredAt":"2026-12-15T01:50:00Z","source":"scheduled","totalSize":2002183905514}"#
        try json.write(to: box.paths.statsCache, atomically: true, encoding: .utf8)
        await model.refresh()
        #expect(model.stats?.totalSize == 2_002_183_905_514)
        #expect(model.statsSource == .cache("scheduled"))
        #expect(box.statsCalls.isEmpty)
    }

    @Test func failedMeasurementPreservesInventoryAndLastSize() async throws {
        let box = try Fixture()
        let model = box.model()
        try box.writeLog()
        box.snapshots = [box.snapshot("first")]
        await model.refresh()
        try await waitUntil { !model.loadingRepository }
        box.failStats = true
        await model.refreshStats().value
        #expect(model.statsError == "Measurement offline")
        #expect(model.stats?.totalSize == 120)
        #expect(model.inventory == box.snapshots)
        box.snapshots = [box.snapshot("second")]
        await model.loadRepository()
        #expect(model.inventory == box.snapshots)
        #expect(model.repoError == nil)
        #expect(model.statsError != nil)
        box.failStats = false
        await model.refreshStats().value
        #expect(model.statsError == nil)
        #expect(model.stats == box.totals)
        box.failStats = true
        await model.refreshStats().value
        #expect(model.stats == box.totals)
        #expect(CachedRepoStats.load(from: box.paths.statsCache)?.repoStats == box.totals)
    }

    @Test func cancellationAndImmediateRetry() async throws {
        let box = try Fixture()
        let model = box.model()
        let first = Gate(), second = Gate()
        box.statsGate = first
        let task = model.refreshStats()
        #expect(model.refreshStats() == task)
        try await waitUntil { first.waiting }
        #expect(model.refreshingStats)
        #expect(box.statsCalls.count == 1)
        model.cancelStatsRefresh()
        #expect(task.isCancelled)
        #expect(!model.refreshingStats)
        box.statsGate = second
        let retry = model.refreshStats()
        first.release()
        await task.value
        try await waitUntil { second.waiting }
        #expect(model.refreshingStats)
        #expect(model.stats == nil)
        #expect(model.statsError == nil)
        #expect(!FileManager.default.fileExists(atPath: box.paths.statsCache.path))
        second.release()
        await retry.value
        #expect(!model.refreshingStats)
        #expect(box.statsCalls.count == 2)
        #expect(CachedRepoStats.load(from: box.paths.statsCache)?.repoStats == box.totals)
    }

    @Test func cacheWriteFailureRetainsDailySizeAndAllowsRetry() async throws {
        let box = try Fixture()
        try box.writeLog()
        let model = box.model()
        await model.refresh()
        let url = box.paths.statsCache
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        await model.refreshStats().value
        #expect(model.statsError != nil)
        #expect(model.statsSource == .statusLog)
        #expect(model.stats?.totalSize == 120)
        try FileManager.default.removeItem(at: url)
        await model.refreshStats().value
        #expect(model.statsError == nil)
        #expect(model.stats == box.totals)
    }

    @Test func missingConfigurationAndDestinationSwitch() async throws {
        let box = try Fixture()
        box.config.found = false
        let model = box.model()
        await model.refresh()
        #expect(model.setupActive)
        #expect(!model.loadingRepository && box.snapshotCalls.isEmpty)
        box.config.found = true
        await model.refresh()
        try await waitUntil { !model.loadingRepository }
        await model.refreshStats().value
        box.failStats = true
        await model.refreshStats().value
        #expect(model.statsError != nil)
        let original = box.paths
        box.config.repository = "other-repo"
        try box.writeLog()
        await model.refresh()
        try await waitUntil { !model.loadingRepository }
        #expect(model.statsSource == .statusLog && model.stats?.totalSize == 120)
        #expect(model.statsError == nil)
        #expect(box.snapshotCalls == [original.scope, box.config.scope])
        #expect(CachedRepoStats.load(from: original.statsCache)?.repoStats == box.totals)
        #expect(CachedRepoStats.load(from: box.paths.statsCache) == nil)
    }

    @Test func oldScopeCannotPublishOrFinishNewRequests() async throws {
        let box = try Fixture()
        try box.writeLog()
        let old = box.paths
        let model = box.model()
        let inventory = Gate(), stats = Gate(), replacement = Gate()
        box.snapshotGate = inventory
        box.statsGate = stats
        box.snapshots = [box.snapshot("old")]
        let oldInventory = Task { await model.loadRepository() }
        try await waitUntil { inventory.waiting }
        await model.refresh()
        let oldStats = model.refreshStats()
        try await waitUntil { inventory.waiting && stats.waiting }
        #expect(model.statsSource == .statusLog)
        box.config.host = "other-mac"
        box.snapshots = [box.snapshot("new")]
        box.snapshotGate = replacement
        await model.refresh()
        try await waitUntil { replacement.waiting }
        #expect(oldStats.isCancelled)
        #expect(!model.refreshingStats)
        #expect(model.stats == nil && model.statsMeasuredAt == nil && model.statsSource == nil)
        inventory.release()
        stats.release()
        await oldInventory.value
        await oldStats.value
        #expect(model.inventory.isEmpty && model.repositoryLoadedAt == nil)
        #expect(model.loadingRepository)
        #expect(model.stats == nil && model.statsError == nil)
        #expect(!FileManager.default.fileExists(atPath: old.statsCache.path))
        #expect(!FileManager.default.fileExists(atPath: box.paths.statsCache.path))
        replacement.release()
        try await waitUntil { !model.loadingRepository }
        #expect(model.inventory == box.snapshots)
        #expect(box.snapshotCalls == [old.scope, box.paths.scope])
        #expect(box.statsCalls == [old.scope])
    }
}
