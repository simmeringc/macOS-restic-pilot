import Foundation
import Testing
@testable import BackupMonitor

/// Storage history: every upload counted once, grouped into the right bars.
@Suite struct StorageHistoryGrouping {
    private var utc: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        calendar.firstWeekday = 1
        return calendar
    }

    /// 2026-10-07 00:00 UTC, a Wednesday.
    private let day = Date(timeIntervalSince1970: 1_791_331_200)

    @Test func unitFitsTheRange() {
        let now = day
        #expect(StorageHistory.unit(for: .month, firstUpload: nil, now: now) == .day)
        #expect(StorageHistory.unit(for: .quarter, firstUpload: nil, now: now) == .day)
        #expect(StorageHistory.unit(for: .year, firstUpload: nil, now: now) == .weekOfYear)
        #expect(StorageHistory.unit(for: .all, firstUpload: nil, now: now) == .day)
        #expect(StorageHistory.unit(for: .all, firstUpload: now.addingTimeInterval(-100 * 86_400), now: now) == .day)
        #expect(StorageHistory.unit(for: .all, firstUpload: now.addingTimeInterval(-300 * 86_400), now: now) == .weekOfYear)
        #expect(StorageHistory.unit(for: .all, firstUpload: now.addingTimeInterval(-800 * 86_400), now: now) == .month)
    }

    @Test func uploadsAreSummedPerDay() {
        let uploads = [
            Upload(time: day.addingTimeInterval(3_600), bytes: 10),
            Upload(time: day.addingTimeInterval(7_200), bytes: 20),
            Upload(time: day.addingTimeInterval(-3_600), bytes: 5),   // the day before
        ]
        let points = StorageHistory.points(uploads, unit: .day, since: nil, calendar: utc)
        #expect(points == [
            StorageHistory.Point(date: day.addingTimeInterval(-86_400), bytes: 5, count: 1),
            StorageHistory.Point(date: day, bytes: 30, count: 2),
        ])
    }

    @Test func rangeCutoffDropsOlderUploads() {
        let uploads = [Upload(time: day, bytes: 1), Upload(time: day.addingTimeInterval(-40 * 86_400), bytes: 2)]
        let points = StorageHistory.points(uploads, unit: .day, since: day.addingTimeInterval(-30 * 86_400), calendar: utc)
        #expect(points.map(\.bytes) == [1])
    }

    @Test func weeksAndMonthsStartOnTheirFirstDay() {
        // Mon Oct 5 and Sat Oct 10 share the week starting Sun Oct 4; Sep 30 is in the week before.
        let uploads = [Upload(time: day.addingTimeInterval(-2 * 86_400), bytes: 1), Upload(time: day.addingTimeInterval(3 * 86_400), bytes: 2),
                       Upload(time: day.addingTimeInterval(-7 * 86_400), bytes: 4)]
        let weeks = StorageHistory.points(uploads, unit: .weekOfYear, since: nil, calendar: utc)
        #expect(weeks.map(\.bytes) == [4, 3])
        #expect(weeks.last?.date == day.addingTimeInterval(-3 * 86_400))
        let months = StorageHistory.points(uploads, unit: .month, since: nil, calendar: utc)
        #expect(months.map(\.bytes) == [4, 3])
        #expect(months.last?.date == day.addingTimeInterval(-6 * 86_400))   // Oct 1
    }

    @Test func eachBackupCountsOnce() {
        let runs = RunRecord.parseLines("""
            2026-10-07 10:00 OK   snapshot aaaaaaaa  1 new, 0 changed  +10 bytes  5s
            2026-10-07 11:00 WARN snapshot bbbbbbbb  1 new, 0 changed  +20 bytes  5s  "1 file unreadable: x"
            2026-10-07 12:00 FAIL exit 1  no snapshot  "network"
            2026-10-07 13:00 OK   config mirror 504 files
            """)
        func snapshot(_ id: String, bytes: Int64?) -> Snapshot {
            let summary = bytes.map {
                Snapshot.Summary(backupStart: day, backupEnd: day, filesNew: 0, filesChanged: 0, filesUnmodified: 0,
                                 dataAdded: $0, dataAddedPacked: $0, totalFilesProcessed: 0, totalBytesProcessed: 0)
            }
            return Snapshot(id: id + "00", shortID: id, time: day, hostname: "test", paths: [], tags: nil, summary: summary)
        }
        // aaaaaaaa is in the log already; cccccccc predates it; dddddddd has no summary.
        let uploads = StorageHistory.uploads(runs: runs, snapshots: [snapshot("aaaaaaaa", bytes: 10), snapshot("cccccccc", bytes: 30),
                                                                     snapshot("dddddddd", bytes: nil)])
        #expect(uploads.map(\.bytes).sorted() == [10, 20, 30])
    }
}

extension StorageHistoryGrouping {
    private func sample(_ kind: RunRecord.Kind, _ offset: Int, _ bytes: Int64) -> RunRecord {
        var record = RunRecord(id: "\(kind)-\(offset)", date: day.addingTimeInterval(Double(offset) * 86_400),
                               outcome: .ok, kind: kind, detail: "")
        if kind == .size { record.repositoryBytes = bytes } else { record.uploadedBytes = bytes }
        return record
    }

    @Test func repositoryLabelsAndCostsFollowEvidence() {
        #expect(StorageHistory.sizeChartTitle(isBackblaze: false) == "Stored in repository")
        #expect(StorageHistory.sizeChartTitle(isBackblaze: true) == "Stored in B2")
        #expect(StorageView.costDetail(items: []).contains("Unverified"))
        #expect(StorageView.costDetail(items: [Audit.lifecycleItem(days: 23)]).contains("23 days"))
        #expect(StorageSummary.monthlyCostRange(1...1000, isBackblaze: false) == nil)
        #expect(StorageSummary.monthlyCostRange(1...1000, isBackblaze: true)?.contains("B2") == true)
    }

    @Test @MainActor func hoverReusesAllBucketsAndAxesUntilInputsChange() {
        let cache = StorageHistory.ChartCache()
        var runs = [sample(.backup, -1, 3000), sample(.size, -2, 10), sample(.backup, -1, 1200)]
        let measured = day.addingTimeInterval(-60)
        func read(_ range: StorageHistory.Range = .month, now: Date? = nil) -> StorageHistory.ChartData {
            cache.data(runs: runs, snapshots: [], host: "demo", range: range, current: 15, measuredAt: measured,
                       source: .cache("manual"), now: now ?? day, calendar: utc)
        }
        let first = read()
        #expect(first.totalUploadedBytes == 4200 && first.uploadPoints.count == 1)
        #expect(first.sizeChange == 5 && first.sizePoints.last?.date == measured)
        #expect(!first.dateTicks.isEmpty && !first.logTicks.isEmpty)
        for second in 1...30 {
            let repeated = read(now: day.addingTimeInterval(Double(second)))
            #expect(repeated.dateTicks == first.dateTicks && repeated.xDomain == first.xDomain)
        }
        #expect(cache.recomputations == 1)
        runs[2].uploadedBytes = 5000
        #expect(read().totalUploadedBytes == 8000)
        #expect(read(.year).unit == .weekOfYear)
        #expect(read(.year, now: day.addingTimeInterval(86_400)).sizeChange == 5)
        #expect(cache.recomputations == 4)
    }

    @Test @MainActor func onlyDistinctActualMeasurementsExtendSizeHistory() {
        let cache = StorageHistory.ChartCache()
        let runs = [sample(.size, -1, 100)]
        func sizes(_ source: BackupModel.StatsSource, _ date: Date?) -> [StorageHistory.Point] {
            cache.data(runs: runs, snapshots: [], host: "demo", range: .all, current: 50, measuredAt: date,
                       source: source, now: day, calendar: utc).sizePoints
        }
        #expect(sizes(.statusLog, day).map(\.bytes) == [100])
        #expect(sizes(.cache("manual"), nil).map(\.bytes) == [100])
        #expect(sizes(.cache("scheduled"), runs[0].date).map(\.bytes) == [50])
        #expect(sizes(.cache("manual"), day).map(\.bytes) == [100, 50])
    }

    @Test func aLargeUploadDoesNotBecomeTheDailyGrowthRate() throws {
        var runs: [RunRecord] = []
        for offset in -10...0 {
            let bytes = Int64(100 + 10 * (offset + 10) + (offset >= -4 ? 10000 : 0))
            runs.append(sample(.size, offset, bytes))
            runs.append(sample(.backup, offset, offset == -4 ? 10020 : 20))
        }
        let analysis = StorageSummary.analyze(runs: runs.reversed(), snapshots: [], current: 10200,
                                              measuredAt: day, now: day, calendar: utc)
        let projection = try #require(analysis.projection)
        #expect(projection.dailyGrowth == 10 && projection.estimate == 10500)
        #expect(projection.range == 10500...10500)
        #expect(analysis.typicalUpload == 20)
        #expect(analysis.outliers.map(\.date) == [day.addingTimeInterval(-4 * 86_400)])
    }

    @Test func rangeReflectsVariableRatesAndHandlesShrinkageAndOverflow() throws {
        func analyze(_ sizes: [Int64]) -> StorageSummary.Projection? {
            let runs = sizes.enumerated().map { sample(.size, $0.offset + 1 - sizes.count, $0.element) }
            return StorageSummary.analyze(runs: runs, snapshots: [], current: sizes.last, measuredAt: day,
                                          now: day, calendar: utc).projection
        }
        let varying = try #require(analyze([0, 1, 3, 6, 10, 15, 21, 28, 36]))
        #expect(varying.range.lowerBound < varying.estimate && varying.estimate < varying.range.upperBound)
        #expect(analyze([80, 70, 60, 50, 40, 30, 20, 10])?.estimate == 0)
        #expect(analyze([0, 1, 2, 3, 4, 5, 6, .max])?.estimate == .max)
        #expect(analyze([1, 2, 3, 4]) == nil)
        #expect(analyze([]) == nil)
    }

    @Test func aMissingMeasurementNeverInventsAProjection() {
        let runs = [sample(.size, -15, 100), sample(.size, -12, 130), sample(.size, -7, 180)]
        let analysis = StorageSummary.analyze(runs: runs, snapshots: [], current: 250, measuredAt: nil, now: day, calendar: utc)
        #expect(analysis.projection == nil && analysis.typicalUpload == nil && analysis.outliers.isEmpty)
        let measured = StorageSummary.analyze(runs: runs, snapshots: [], current: 250, measuredAt: day, now: day, calendar: utc)
        #expect(measured.projection?.dailyGrowth == 10 && measured.projection?.estimate == 550)
    }
}
