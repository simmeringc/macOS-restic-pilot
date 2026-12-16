import Foundation
import Testing
@testable import BackupMonitor

/// The caps card estimates B2 use: the math must match B2's prices and its midnight-GMT day.
@Suite struct B2CapMath {
    /// 2026-10-08 05:30 UTC, which is still Oct 7 at UTC-6.
    private let now = Date(timeIntervalSince1970: 1_791_437_400)

    private func run(_ kind: RunRecord.Kind, at date: Date, bytes: Int64? = nil) -> RunRecord {
        var record = RunRecord(id: UUID().uuidString, date: date, outcome: .ok, kind: kind, detail: "")
        record.repositoryBytes = bytes
        return record
    }

    @Test func dayStartsAtMidnightGMT() {
        let start = B2Caps.dayStart(now)
        #expect(start == Date(timeIntervalSince1970: 1_791_417_600))   // 2026-10-08 00:00 UTC
        #expect(B2Caps.dayStart(start) == start)
        #expect(B2Caps.dayStart(start.addingTimeInterval(-1)) == start.addingTimeInterval(-86_400))
    }

    @Test func capsInBytes() {
        // $5 a day at $0.01/GB is 500 GB of downloads.
        let download = B2Caps.capBytes(dollars: 5, perByte: B2Caps.downloadPerGB / 1e9)
        #expect(abs(download - 500_000_000_000) <= 1)
        // $1 a day of storage at $6.95 per TB-month is about 4.3 TB.
        let storage = B2Caps.capBytes(dollars: 1, perByte: B2Caps.storagePerTBMonth / 30 / 1e12)
        #expect(abs(Double(storage) - 4.3165e12) < 1e9)
        #expect(B2Caps.capBytes(dollars: 0, perByte: 1e-11) == 0)
    }

    @Test func storageCostScalesWithSize() {
        #expect(B2Caps.storageDollarsPerDay(bytes: 0) == 0)
        #expect(abs(B2Caps.storageDollarsPerDay(bytes: 1_000_000_000_000) - 6.95 / 30) < 1e-9)
    }

    @Test func downloadsCountRestoresTestsAndChecks() {
        let runs = [
            run(.restore, at: now.addingTimeInterval(-60), bytes: 1_000),
            run(.restoreTest, at: now.addingTimeInterval(-120), bytes: 200),
            run(.check, at: now.addingTimeInterval(-180)),                       // about 5% of what is stored
            run(.backup, at: now.addingTimeInterval(-240), bytes: 9_999),         // uploads are free
            run(.restore, at: B2Caps.dayStart(now).addingTimeInterval(-1), bytes: 7_000),   // yesterday in GMT
        ]
        #expect(B2Caps.downloadedToday(runs: runs, storedBytes: 2_000_000, now: now) == 1_000 + 200 + 100_000)
        #expect(B2Caps.downloadedToday(runs: runs, storedBytes: nil, now: now) == 1_200)
        #expect(B2Caps.downloadedToday(runs: [run(.restore, at: now)], storedBytes: nil, now: now) == 0)   // no size logged
    }

    @Test func remainingDownloadNeverGoesNegative() {
        let runs = [run(.restore, at: now.addingTimeInterval(-60), bytes: 3_000)]
        #expect(B2Caps.remainingDownload(runs: runs, storedBytes: nil, capBytes: 10_000, now: now) == 7_000)
        #expect(B2Caps.remainingDownload(runs: runs, storedBytes: nil, capBytes: 1_000, now: now) == 0)
    }
}

extension B2CapMath {
    @Test func invalidCapsAndExtremeConversionsStayInBounds() {
        for invalid in [Double.nan, .infinity, -.infinity, -1, 0] {
            #expect(B2Caps.clampedCap(invalid, perByte: 1) == 0)
            #expect(B2Caps.capBytes(dollars: invalid, perByte: 1) == 0)
            #expect(B2Caps.capBytes(dollars: 1, perByte: invalid) == 0)
        }
        for rate in [B2Caps.downloadPerByte, B2Caps.storagePerByte, 1, Double.leastNonzeroMagnitude] {
            let limit = B2Caps.clampedCap(.greatestFiniteMagnitude, perByte: rate)
            #expect(limit.isFinite && limit > 0)
            #expect(B2Caps.capBytes(dollars: .greatestFiniteMagnitude, perByte: rate) == .max)
        }
        #expect(B2Caps.capBytes(dollars: Double(Int64.max), perByte: 1) == .max)
    }

    @Test func sampleUnitsAndPartitionNumbers() {
        for (sample, bytes) in ["0.5%": Int64(500), "10%": 10_000, "1/20": 5_000, "17/20": 5_000,
                                "8": 8, "8B": 8, "1K": 1024, "500M": 100_000, "invalid": 0, "1/0": 0] {
            #expect(B2Caps.checkBytes(subset: sample, storedBytes: 100_000) == bytes)
        }
        #expect(B2Caps.checkBytes(subset: "500M", storedBytes: nil) == 500 << 20)
        #expect(B2Caps.checkBytes(subset: "2G", storedBytes: .max) == 2 << 30)
        #expect(B2Caps.checkBytes(subset: "1T", storedBytes: .max) == 1 << 40)
        #expect(B2Caps.checkBytes(subset: "100%", storedBytes: .max) == .max)
        #expect(B2Caps.checkBytes(subset: "9223372036854775807T", storedBytes: .max) == .max)
    }

    @Test func recordedSampleOverridesFallbackAndFailuresAreSkipped() {
        var check = run(.check, at: now)
        check.checkSubset = "20%"
        let failed = RunRecord(id: "failure", date: now, outcome: .fail, kind: .check, detail: "check 80%", checkSubset: "80%")
        let runs = [check, failed, run(.check, at: now)]
        #expect(B2Caps.downloadedToday(runs: runs, storedBytes: 1000, now: now, defaultCheckSubset: "10%") == 300)
        #expect(B2Caps.remainingDownload(runs: runs, storedBytes: 1000, capBytes: 900, now: now, defaultCheckSubset: "10%") == 600)
        #expect(B2Caps.downloadedToday(runs: runs, storedBytes: 1000, now: now) == 250)
    }

    @Test func downloadTotalsSaturateAndIgnoreNegativeSizes() {
        let runs = [run(.restore, at: now, bytes: .max), run(.preview, at: now, bytes: 30), run(.restoreTest, at: now, bytes: .min)]
        #expect(B2Caps.downloadedToday(runs: runs, storedBytes: nil, now: now) == .max)
        #expect(B2Caps.remainingDownload(runs: runs, storedBytes: nil, capBytes: .min, now: now) == 0)
    }
}
