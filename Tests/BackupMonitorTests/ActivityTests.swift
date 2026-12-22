import Foundation
import Testing
@testable import BackupMonitor

@Suite struct ActivityTests {
    private func run(_ event: String, at date: String = "2026-09-12 10:15") throws -> RunRecord {
        try #require(RunRecord.parseLines("\(date) \(event)").first)
    }

    private func temporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @Test func carriedDateOnlyAppliesToOpenOnExplicitOptIn() throws {
        let older = try run("FAIL check 5%", at: "2026-09-01 08:00")
        let recent = try run("WARN heartbeat delivery failed")
        let issues = [recent, older]
        let day = older.date.addingTimeInterval(600)
        #expect(ActivityFilter.all.activeDay(day, optedIn: nil) == day)
        #expect(ActivityFilter.open.activeDay(day, optedIn: nil) == nil)
        #expect(ActivityFilter.open.activeDay(day, optedIn: day) == day)
        #expect(ActivityFilter.open.activeDay(nil, optedIn: day) == nil)
        #expect(ActivityFilter.all.rows(runs: issues, issues: [], day: day, since: recent.date) == [older])
        #expect(ActivityFilter.open.rows(runs: [], issues: issues, day: day, since: recent.date) == issues)
        #expect(ActivityFilter.open.rows(runs: [], issues: issues, day: day, optedIn: day) == [older])
        #expect(ActivityFilter.open.rows(runs: [], issues: issues, day: recent.date, optedIn: day) == issues)
        #expect(ActivityFilter.open.rows(runs: [], issues: issues, optedIn: day, since: recent.date) == issues)
    }

    @Test func searchRangeAndBookkeeping() {
        let runs = RunRecord.parseLines("""
            2026-09-11 09:00 OK heartbeat
            2026-09-12 09:31 START backup home
            2026-09-12 09:33 FAIL exit 1  no snapshot  "offline"
            2026-09-12 09:33 ALERT Backup failed
            2026-09-12 09:34 OK repository size 1024 bytes
            2026-09-12 09:35 INFO unlock  removed 1 stale lock
            """)
        #expect(ActivityFilter.all.rows(runs: runs, issues: []) == [runs[0], runs[2], runs[3], runs[5]])
        #expect(ActivityFilter.backups.rows(runs: runs, issues: []) == [runs[2]])
        #expect(ActivityFilter.alerts.rows(runs: runs, issues: []) == [runs[3]])
        #expect(ActivityFilter.all.rows(runs: runs, issues: [], since: runs[3].date) == [runs[2], runs[3], runs[5]])
        #expect(ActivityFilter.all.rows(runs: runs, issues: [], search: "oFFLine") == [runs[2]])
        #expect(ActivityFilter.open.rows(runs: runs, issues: [runs[2]], search: "missing").isEmpty)
        #expect(ActivityFilter.all.rows(runs: runs, issues: [], search: "succeeded") == [runs[0]])
    }

    @Test func checkInAndShownWarnings() throws {
        let failed = try run("WARN heartbeat delivery failed")
        let ok = try run("OK heartbeat")
        let vanished = try run(#"OK snapshot 01234567  "1 file vanished while being read""#)
        let runs = [failed, ok, vanished]
        #expect(failed.kind == .other)
        #expect(ActivityFilter.open.rows(runs: runs, issues: [failed]) == [failed])
        #expect(ActivityFilter.problems.rows(runs: runs, issues: []) == [failed, vanished])
        #expect(ActivityFilter.problems.rows(runs: runs, issues: [], search: "Check-in") == [failed])
        #expect(ActivityFilter.open.rows(runs: runs, issues: []).isEmpty)
    }

    @Test func routesFollowTheIncident() throws {
        let cases: [(String, ActivityRemediation)] = [
            ("FAIL exit 1  no snapshot", .retry),
            (#"WARN snapshot 01234567 "1 file unreadable: operation not permitted""#, .privacy),
            (#"WARN snapshot 01234567 "1 file unreadable: permission denied""#, .retry),
            ("FAIL check 5%", .security), ("WARN check 5%", .security),
            ("FAIL restore test", .security), ("WARN restore test", .security),
            ("FAIL config mirror", .schedule), ("FAIL database export", .schedule), ("FAIL forget+prune", .schedule),
            ("FAIL forget", .schedule), ("FAIL prune", .schedule),
            ("WARN heartbeat delivery failed", .settings)
        ]
        for (line, action) in cases {
            let incident = try run(line)
            #expect(ActivityRemediation.plan(for: incident, isUnresolved: true) == action)
            #expect(ActivityRemediation.plan(for: incident, isUnresolved: false) == .superseded)
        }
        for line in ["WARN no successful backup for 4h", "FAIL no successful backup for 4h"] {
            let event = try run(line)
            #expect(ActivityRemediation.plan(for: event, isUnresolved: false) == .schedule)
        }
        for line in ["WARN restore 2 items", "FAIL restore 2 items"] {
            let event = try run(line)
            #expect(ActivityRemediation.plan(for: event, isUnresolved: false) == .restore)
        }
        for line in ["OK heartbeat", "WARN heartbeatish", "INFO unlock  removed 1 stale lock", "OK snapshot 01234567"] {
            let event = try run(line)
            #expect(ActivityRemediation.plan(for: event, isUnresolved: true) == .none)
        }
    }

    @Test func matchesStartAndExtractsOnlyTheSelectedSection() throws {
        let dir = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let log = dir.appending(path: "restic-2026-09.log")
        let event = try run("WARN snapshot 01234567  300s")
        try #"""
            ===== 2026-09-12 10:09:15 backup
            unrelated
            ===== 2026-09-12 10:10:24 backup
            {"message_type":"error","item":"/Users/fixture/docs/a","error":{"message":"permission denied"}}
            {"message_type":"summary","item":"ignored"}
            malformed JSON
            {"message_type":"error","item":"/Users/fixture/docs/a","error":{"message":"permission denied"}}
            {"item":"docs/b", "message_type": "error", "error":{"message":"I/O error"}}
            https://example.invalid/path?hidden=fixture
            ===== 2026-09-12 10:15:25 backup
            {"message_type":"error","item":"unrelated","error":{"message":"wrong section"}}
            """#.write(to: log, atomically: true, encoding: .utf8)
        let result = try #require(ActivityLogInspector.inspect(run: event, in: dir))
        #expect(result.file == log)
        #expect(result.header == "===== 2026-09-12 10:10:24 backup")
        #expect(result.unreadable == ["~/docs/a — permission denied", "docs/b — I/O error"])
        #expect(!result.text.contains("unrelated"))
        #expect(!result.text.contains("fixture"))
        #expect(!result.truncated)
    }

    @Test func previousMonthWhenNoMatchingSectionInCurrentFile() throws {
        let dir = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let event = try run("OK snapshot 01234567  240s", at: "2027-01-01 00:02")
        let old = dir.appending(path: "restic-2026-12.log")
        try "===== 2026-12-31 23:58:51 backup\nsaved".write(to: old, atomically: true, encoding: .utf8)
        try "===== 2027-01-01 02:00:00 backup".write(to: dir.appending(path: "restic-2027-01.log"),
                                                      atomically: true, encoding: .utf8)
        #expect(ActivityLogInspector.inspect(run: event, in: dir)?.file == old)
    }

    @Test func missingDistantOrWrongLogReturnsNil() throws {
        let dir = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let event = try run("FAIL exit 1")
        #expect(ActivityLogInspector.inspect(run: event, in: dir) == nil)
        try "===== 2026-09-12 10:15:00 check\n===== 2026-09-12 10:00:00 backup\n"
            .write(to: dir.appending(path: "restic-2026-09.log"), atomically: true, encoding: .utf8)
        #expect(ActivityLogInspector.inspect(run: event, in: dir) == nil)
    }

    @Test func selectsRetryAfterUnlockAndScansPastPreview() throws {
        let dir = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let event = try run("WARN snapshot 01234567  300s")
        let body = """
            ===== 2026-09-12 10:10:00 backup
            locked
            ===== 2026-09-12 10:10:02 unlock
            ===== 2026-09-12 10:10:03 backup
            retry
            \(String(repeating: "x", count: 300_000))
            {"message_type":"error","item":"last","error":{"message":"denied"}}
            """
        try body.write(to: dir.appending(path: "restic-2026-09.log"), atomically: true, encoding: .utf8)
        let result = try #require(ActivityLogInspector.inspect(run: event, in: dir))
        #expect(result.truncated)
        #expect(result.text == "===== 2026-09-12 10:10:03 backup\nretry")
        #expect(result.unreadable == ["last — denied"])
    }

    @Test func matchesSpecificScriptLabels() throws {
        let dir = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let labels = ["config mirror", "database export", "forget", "prune", "forget+prune", "check", "restore test", "unlock"]
        let log = labels.map { "===== 2026-09-12 10:15:12 \($0)\noutput" }.joined(separator: "\n")
        try log.write(to: dir.appending(path: "restic-2026-09.log"), atomically: true, encoding: .utf8)
        for label in labels {
            let event = try run(label == "unlock" ? "INFO unlock  removed 1 stale lock" : "FAIL \(label)")
            #expect(ActivityLogInspector.inspect(run: event, in: dir)?.header == "===== 2026-09-12 10:15:12 \(label)")
        }
        let restore = try run("FAIL restore 1 item from c3b67e1c to ~/Downloads/x  \"disk full\"")
        let watchdog = try run("WARN no successful backup for 4h (last: Tue 10-07 14:00)")
        #expect(ActivityLogInspector.label(for: restore) == nil)
        #expect(ActivityLogInspector.label(for: watchdog) == nil)
    }

    @Test func matchesLongDurationlessFailuresAndSlowMirrorBackups() throws {
        let dir = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let log = """
            ===== 2026-09-12 08:30:00 check
            old check
            ===== 2026-09-12 09:40:00 check
            long check error
            ===== 2026-09-12 09:50:00 prune
            long prune error
            ===== 2026-09-12 10:09:15 backup
            unrelated previous backup
            ===== 2026-09-12 10:10:02 config mirror
            mirror output
            ===== 2026-09-12 10:12:30 backup
            {"message_type":"error","item":"/Users/fixture/file.txt","error":{"message":"permission denied"}}
            """
        try log.write(to: dir.appending(path: "restic-2026-09.log"), atomically: true, encoding: .utf8)
        let failedCheck = try run(#"FAIL check 5%  "data error""#, at: "2026-09-12 10:15")
        let failedPrune = try run(#"FAIL prune  "repository locked""#, at: "2026-09-12 10:15")
        let slowMirrorBackup = try run("WARN snapshot 01234567  300s", at: "2026-09-12 10:15")
        #expect(ActivityLogInspector.inspect(run: failedCheck, in: dir)?.header == "===== 2026-09-12 09:40:00 check")
        #expect(ActivityLogInspector.inspect(run: failedPrune, in: dir)?.header == "===== 2026-09-12 09:50:00 prune")
        let backupSection = try #require(ActivityLogInspector.inspect(run: slowMirrorBackup, in: dir))
        #expect(backupSection.header == "===== 2026-09-12 10:12:30 backup")
        #expect(backupSection.unreadable == ["~/file.txt — permission denied"])
    }

    @Test func redactsPathsAndURLs() {
        let text = "/Volumes/home /Volumes/home/data /Users/fixture/docs /Users/other"
        for home in ["/Volumes/home", "/Volumes/home/"] {
            #expect(ActivityRedactor.redact(text, homePath: home) == "~ ~/data ~/docs ~")
        }
        let url = "https://test:fixture@example.invalid/ping?token=fixture&id=1#fragment"
        #expect(ActivityRedactor.redact(url) == "https://<redacted>@example.invalid/ping?<redacted>")
        #expect(ActivityRedactor.redact("https://example.invalid/#fixture") == "https://example.invalid/#<redacted>")
        #expect(ActivityRedactor.redact(#"\/Users\/fixture\/docs"#) == "~/docs")
        let ordinary = "Snapshot saved · 120 files, 7 changed. No errors."
        #expect(ActivityRedactor.redact(ordinary) == ordinary)
    }

    @Test func redactsCredentialsAndHeaders() {
        for key in ["token", "key", "secret", "password", "AWS_SECRET_ACCESS_KEY", "RESTIC_PASSWORD", "api_key"] {
            #expect(ActivityRedactor.redact("\(key)=fixture") == "\(key)=<redacted>")
        }
        let text = "Authorization: Basic fixture\nbearer fixture\npassword=\"fixture with spaces\""
        #expect(ActivityRedactor.redact(text) == "Authorization: <redacted>\nbearer <redacted>\npassword=<redacted>")
    }

    @Test func checkInMarkersAreIndependentAndIdempotent() throws {
        let dir = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let settings = dir.appending(path: "settings")
        let first = CheckInDestination(directory: settings, scope: "first")
        let second = CheckInDestination(directory: settings, scope: "second")
        #expect(first.service == "backup-monitor-ping-first")
        #expect(!first.enabled)
        try first.setEnabled(true)
        try first.setEnabled(true)
        #expect(first.enabled && !second.enabled)
        try second.setEnabled(true)
        try first.setEnabled(false)
        try first.setEnabled(false)
        #expect(!first.enabled && second.enabled)
    }
}
