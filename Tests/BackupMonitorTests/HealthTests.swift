import Foundation
import Testing
@testable import BackupMonitor

/// The menu bar dot: any backup that lost files, whether unreadable or deleted mid-read, is a
/// warning (orange, "Last backup had warnings"), and lists show it as one with the details kept.
@Suite struct HealthRules {
    @Test func phaseLabelsAndElapsedTime() {
        let labels = ["Mirroring configs", "Exporting databases", "Checking files", "Snapshot saved · Cleaning up",
                      "Snapshot saved · Compressing repository", "Measuring storage",
                      "Checking repository integrity", "Running restore test"]
        #expect(CurrentPhase.Phase.allCases.map(\.label) == labels)
        let marker = CurrentPhase(phase: .check, startedAt: now)
        #expect(marker.elapsed(at: now.addingTimeInterval(95)) == 95)
        #expect(marker.elapsed(at: now.addingTimeInterval(-5)) == 0)
    }

    @Test func nextBackupUsesEvidenceForMissingAndDueRuns() {
        func next(pending: Bool = false, running: Bool = false, loaded: Bool = true, date: Date? = nil) -> (String, String) {
            Format.nextBackup(pending: pending, running: running, loaded: loaded, next: date, interval: "an hour", now: now)
        }
        #expect(next(pending: true, running: true) == ("Update pending", "Open Schedule to apply the new interval."))
        #expect(next(running: true) == ("After this one", "An hour after this run finishes"))
        #expect(next() == ("Pending", "Runs after the first backup finishes."))
        #expect(next(loaded: false) == ("Unavailable", "Backup schedule is not loaded. Check Schedule."))
        #expect(next(date: now).0 == "Due now")
        #expect(next(date: now.addingTimeInterval(-1)).0 == "Due now")
        #expect(next(date: now.addingTimeInterval(1)).0 == "In under a minute")
    }

    @Test func recoveryDistinguishesCaptureFromRepositoryConfirmation() throws {
        let saved = try run("2026-10-01 10:00 OK   snapshot abcdef12  1 new, 0 changed  +0 bytes  1s")
        let snapshot = Snapshot(id: "0123456789", shortID: "01234567", time: now,
                                hostname: "my-mac", paths: [], tags: nil, summary: nil)
        let refreshed = now.addingTimeInterval(600)
        let fresh = Format.recovery(snapshot: snapshot, saved: saved, lastSuccess: saved.date, loadedAt: refreshed, failed: false)
        #expect(fresh.capture == "Snapshot 01234567 · Captured \(Format.clock(now))")
        #expect(fresh.refresh == "Repository refreshed \(Format.clock(refreshed))")
        let stale = Format.recovery(snapshot: snapshot, saved: nil, lastSuccess: nil, loadedAt: refreshed, failed: true)
        #expect(stale.capture == fresh.capture)
        #expect(stale.refresh == "Refresh failed · Last confirmed \(Format.clock(refreshed))")
        let local = Format.recovery(snapshot: nil, saved: saved, lastSuccess: saved.date, loadedAt: nil, failed: false)
        #expect(local.capture == "Snapshot abcdef12 · Captured \(Format.clock(saved.date))")
        #expect(local.refresh == "Repository not yet refreshed")
        let empty = Format.recovery(snapshot: nil, saved: nil, lastSuccess: nil, loadedAt: nil, failed: true)
        #expect(empty.capture == "No snapshot ID recorded")
        #expect(empty.refresh == "Refresh failed · No confirmed refresh")
    }

    @Test func heartbeatHasItsOwnResolutionStream() throws {
        let failure = try run("2026-10-01 10:00 WARN heartbeat delivery failed")
        let unrelated = try run("2026-10-01 10:01 OK   heartbeat-other")
        let unlock = try run("2026-10-01 10:02 INFO unlock removed 1 stale lock(s)")
        let success = try run("2026-10-01 10:03 OK   heartbeat")
        #expect(BackupModel.unresolved([unlock, unrelated, failure]) == [failure])
        #expect(BackupModel.unresolved([success, unlock, failure]).isEmpty)
    }

    @Test func concurrentRFC3339Parsing() async {
        await withTaskGroup(of: Bool.self) { group in
            for _ in 0..<64 {
                group.addTask {
                    for _ in 0..<32 {
                        guard let nano = Restic.parseDate("2026-10-07T13:57:45.323089123-06:00"),
                              let milli = Restic.parseDate("2026-10-07T19:57:45.323Z"),
                              let whole = Restic.parseDate("2026-10-07T19:57:45Z"),
                              abs(nano.timeIntervalSince(whole) - 0.323089123) < 0.000001,
                              abs(milli.timeIntervalSince(whole) - 0.323) < 0.000001,
                              Restic.parseDate("invalid") == nil else { return false }
                    }
                    return true
                }
            }
            for await valid in group { #expect(valid) }
        }
    }

    @Test func verificationPersistsUntilItsOwnSuccess() throws {
        let failure = try run("2026-10-01 10:00 FAIL restore test  \"mismatch\"")
        let check = try run("2026-10-03 10:00 OK   check 5%  9s")
        let success = try run("2026-10-04 10:00 OK   restore test  1 files matched  123 bytes  2s")
        #expect(BackupModel.unresolved([check, failure]) == [failure])
        #expect(BackupModel.unresolved([success, check, failure]).isEmpty)
    }

    @Test func missingSampleDoesNotClearFailedVerification() throws {
        let failed = try run(#"2026-10-01 10:00 FAIL restore test  "mismatch""#)
        let incomplete = try run(#"2026-10-02 10:00 WARN restore test  1024 bytes  "Matched 1 of 3 files.""#)
        let passed = try run("2026-10-03 10:00 OK   restore test  3 files matched  4096 bytes  1s")
        #expect(incomplete.summary == "Matched 1 of 3 files.")
        #expect(incomplete.repositoryBytes == 1024)
        #expect(BackupModel.unresolved([incomplete, failed]) == [failed])
        #expect(BackupModel.unresolved([incomplete, passed, failed]) == [incomplete])
        #expect(BackupModel.unresolved([passed, incomplete, failed]).isEmpty)
    }

    @Test func scopesSeparateDestinationsAndHosts() {
        let base = BackupConfig(values: ["RESTIC_REPOSITORY": "/a"], home: "/tmp", hostName: "one")
        var changed = base
        changed.host = "two"
        #expect(base.scope != changed.scope)
        changed = base
        changed.repository = "/b"
        #expect(base.scope != changed.scope)
    }

    @Test func historyKeepsTheWorstBackupResultEachDay() throws {
        let records = RunRecord.parseLines("""
        2026-10-01 10:00 FAIL exit 1  no snapshot  "unable to open repository"
        2026-10-01 11:00 WARN snapshot aaaaaaaa  1 new, 2 changed  +100 bytes  3s
        2026-10-01 12:00 OK   snapshot bbbbbbbb  1 new, 2 changed  +100 bytes  3s
        2026-10-02 10:00 OK   snapshot cccccccc  1 new, 2 changed  +100 bytes  3s  "1 file vanished while being read"
        2026-10-02 11:00 OK   snapshot dddddddd  1 new, 2 changed  +100 bytes  3s
        2026-10-03 10:00 OK   snapshot eeeeeeee  1 new, 2 changed  +100 bytes  3s
        2026-10-04 10:00 START backup 13 folders
        2026-10-04 11:00 SKIP previous run still going
        2026-10-04 12:00 FAIL restore test  "mismatch"
        """)
        let results = HealthCalendar.dailyResults(records, since: .distantPast, calendar: .current)
        #expect(results.keys.sorted().compactMap { results[$0] } == [.fail, .warn, .ok])
        #expect(HealthCalendar.dailyResults(records.reversed(), since: .distantPast, calendar: .current) == results)
        let lastDay = try #require(results.keys.max())
        #expect(HealthCalendar.dailyResults(records, since: lastDay, calendar: .current) == [lastDay: .ok])
    }

    @Test func storageForecastUsesAtLeastAWeek() {
        #expect(StorageSummary.forecast(start: 100, current: 110, seconds: 86400) == nil)
        #expect(StorageSummary.forecast(start: 100, current: 110, seconds: 10 * 86400) == 140)
        #expect(StorageSummary.forecast(start: 100, current: 20, seconds: 10 * 86400) == 0)
    }

    private let now = Date(timeIntervalSince1970: 1_791_403_065)

    private func run(_ line: String) throws -> RunRecord {
        try #require(RunRecord.parseLines(line).first)
    }

    private func health(_ last: RunRecord?, successAgo: TimeInterval? = 600, backingUp: Bool = false) -> BackupModel.Health {
        BackupModel.health(isBackingUp: backingUp, lastBackupRun: last,
                           lastSuccess: successAgo.map { now.addingTimeInterval(-$0) }, hasRuns: last != nil, now: now)
    }

    @Test func vanishedNoteOnAWarnLineIsAWarning() throws {
        let last = try run(#"2026-10-07 20:33 WARN snapshot 9f42da6a  24 new, 603 changed  +513826237 bytes  253s  "2 files vanished while being read""#)
        #expect(last.onlyVanishedFiles)
        #expect(health(last) == .warning)
        #expect(last.summary == "24 new, 603 changed · 513.8 MB uploaded · 2 files vanished while being read")
        #expect(last.shownOutcome == .warn)   // Activity and Overview agree with the menu bar
    }

    @Test func oneUnreadableFileThatVanishedIsAWarning() throws {
        let last = try run(#"2026-10-07 21:02 WARN snapshot 1a2b3c4d  0 new, 5 changed  +10 bytes  60s  "1 file unreadable: lstat ~/Downloads/a.part: no such file or directory""#)
        #expect(last.onlyVanishedFiles)
        #expect(health(last) == .warning && last.shownOutcome == .warn)
    }

    @Test func vanishedOKLineShowsAsAWarning() throws {
        // The script logs vanished-only runs as OK; the app still flags them, keeping the note.
        let last = try run(#"2026-10-07 20:33 OK   snapshot 9f42da6a  24 new, 603 changed  +513826237 bytes  253s  "1 file vanished while being read""#)
        #expect(last.onlyVanishedFiles && last.shownOutcome == .warn)
        #expect(health(last) == .warning)
        #expect(last.summary.hasSuffix("1 file vanished while being read"))
        let plain = try run("2026-10-07 15:02 OK   snapshot c3b67e1c  0 new, 18 changed  +72522 bytes  112s")
        #expect(!plain.onlyVanishedFiles && plain.shownOutcome == .ok && health(plain) == .healthy)
    }

    @Test func otherUnreadableFilesAreWarnings() throws {
        let io = try run(#"2026-10-07 21:02 WARN snapshot 1a2b3c4d  0 new, 5 changed  +10 bytes  60s  "1 file unreadable: read ~/disk.img: input/output error""#)
        let denied = try run(#"2026-10-07 21:02 WARN snapshot 1a2b3c4d  0 new, 5 changed  +10 bytes  60s  "3 files unreadable: open ~/Library/Mail: operation not permitted""#)
        let unknown = try run(#"2026-10-07 15:02 WARN snapshot 9f1e2a3b  3 new, 4 changed  +1024 bytes  80s  "2 files unreadable""#)
        let bare = try run("2026-10-07 15:02 WARN snapshot 9f1e2a3b  3 new, 4 changed  +1024 bytes  80s")
        for last in [io, denied, unknown, bare] {
            #expect(!last.onlyVanishedFiles && last.shownOutcome == .warn)
            #expect(health(last) == .warning)
        }
    }

    @Test func severalUnreadableFilesNeverCountAsVanished() throws {
        // Only the first reason is logged, so the others could be anything.
        let last = try run(#"2026-10-07 21:02 WARN snapshot 1a2b3c4d  0 new, 5 changed  +10 bytes  60s  "2 files unreadable: lstat ~/a: no such file or directory""#)
        #expect(!last.onlyVanishedFiles)
        #expect(health(last) == .warning)
    }

    @Test func partialSnapshotDoesNotAdvancePreviousSuccess() throws {
        let partial = try run(#"2026-10-07 21:02 WARN snapshot 1a2b3c4d  0 new, 5 changed  +10 bytes  60s  "1 file unreadable: input/output error""#)
        let success = try run("2026-10-07 19:00 OK   snapshot c3b67e1c  0 new, 18 changed  +72522 bytes  112s")
        let oldMarker = partial.date.addingTimeInterval(21)
        #expect(BackupModel.successDate(marker: oldMarker, runs: [partial, success]) == success.date)
        #expect(BackupModel.successDate(marker: oldMarker, runs: [partial]) == nil)
        let again = try run("2026-10-07 22:00 WARN snapshot 00000001  0 new, 1 changed  +3 bytes  8s")
        #expect(BackupModel.successDate(marker: oldMarker, runs: [again, partial, success]) == success.date)
        let precise = success.date.addingTimeInterval(32)
        #expect(BackupModel.successDate(marker: precise, runs: [partial, success]) == precise)
        #expect(BackupModel.successDate(marker: precise, runs: []) == precise)
    }

    @Test func ageStillApplies() throws {
        let vanished = try run(#"2026-10-07 20:33 WARN snapshot 9f42da6a  1 new, 0 changed  +1 bytes  5s  "1 file vanished while being read""#)
        #expect(health(vanished, successAgo: 1 * 3600) == .warning)
        #expect(health(vanished, successAgo: 2 * 3600) == .late)      // overdue beats the warning
        #expect(health(vanished, successAgo: 4 * 3600) == .failing)
    }

    @Test func failuresAndRunningAndUnknown() throws {
        let failed = try run(#"2026-10-07 15:02 FAIL exit 1  no snapshot  "unable to open repository""#)
        #expect(health(failed) == .failing)
        #expect(health(failed, backingUp: true) == .failing)
        let ok = try run("2026-10-07 15:02 OK   snapshot c3b67e1c  0 new, 18 changed  +72522 bytes  112s")
        #expect(health(ok, backingUp: true) == .running)
        #expect(health(nil, successAgo: nil) == .unknown)
        #expect(health(ok, successAgo: nil) == .failing)
    }

    @Test func otherWarningsAreNotVanished() throws {
        let watchdog = try run("2026-10-07 18:00 WARN no successful backup for 4h (last: Tue 10-07 14:00)")
        let restore = try run(#"2026-10-07 18:31 WARN restore 1 item from c3b67e1c to ~/Downloads/x  110005081 bytes  4s  "stopped before finishing""#)
        #expect(!watchdog.onlyVanishedFiles && !restore.onlyVanishedFiles)
    }

    @Test func onlyPrivacyBlocksPointAtFullDiskAccess() throws {
        let tcc = try run(#"2026-10-08 15:00 WARN snapshot 1a2b3c4d  0 new, 5 changed  +10 bytes  60s  "1 file unreadable: open ~/Library/Mail: operation not permitted""#)
        let mode000 = try run(#"2026-10-08 15:00 WARN snapshot 1a2b3c4d  0 new, 5 changed  +10 bytes  60s  "1 file unreadable: open ~/Library/x/tombstone/a: permission denied""#)
        let vanished = try run(#"2026-10-08 15:00 OK   snapshot 1a2b3c4d  0 new, 5 changed  +10 bytes  60s  "1 file vanished while being read""#)
        let bare = try run("2026-10-08 15:00 WARN snapshot 1a2b3c4d  0 new, 5 changed  +10 bytes  60s")
        let io = try run(#"2026-10-08 15:00 WARN snapshot 1a2b3c4d  0 new, 5 changed  +10 bytes  60s  "1 file unreadable: read ~/disk.img: input/output error""#)
        let seeLog = try run(#"2026-10-08 15:00 WARN snapshot 1a2b3c4d  0 new, 5 changed  +10 bytes  60s  "2 files unreadable: see restic-2026-10.log""#)
        // A long reason is logged as "…" plus its end, which keeps the error kind.
        let cut = try run(#"2026-10-08 15:00 WARN snapshot 1a2b3c4d  0 new, 5 changed  +10 bytes  60s  "1 file unreadable: …tainers/group.com.example.app/Library/Application Support/very-long-file-name.db: operation not permitted""#)
        #expect(Audit.blockedByPrivacy(cut))
        #expect(Audit.blockedByPrivacy(tcc) && Audit.blockedByPrivacy(bare) && Audit.blockedByPrivacy(seeLog))
        // The script logs a privacy error first when there is one, so another named reason rules it out.
        #expect(!Audit.blockedByPrivacy(mode000) && !Audit.blockedByPrivacy(vanished) && !Audit.blockedByPrivacy(io))
        #expect(health(mode000) == .warning)   // still a warning, just not an FDA one
    }
}
