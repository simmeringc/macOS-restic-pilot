import Charts
import SwiftUI

/// Storage over time, built to stay readable over years.
///
/// Uploads come from status.log (kept forever) merged with retained snapshot summaries, so
/// history survives snapshot pruning. Repository size comes from the daily "repository size" line,
/// plus the current size. Bars are grouped by day, week or month to fit the chosen range.
struct StorageHistory: View {
    @Environment(BackupModel.self) private var model
    @State private var range: Range
    @State private var cache = ChartCache()

    init(range: Range = .quarter) { _range = State(initialValue: range) }

    enum Range: String, CaseIterable, Identifiable {
        case month = "30 days", quarter = "90 days", year = "1 year", all = "All"
        var id: String { rawValue }
        var days: Int? {
            switch self {
            case .month: 30
            case .quarter: 90
            case .year: 365
            case .all: nil
            }
        }
    }

    struct Point: Identifiable, Equatable { let date: Date; let bytes: Int64; let count: Int; var id: Date { date } }

    var body: some View {
        let config = Paths.config
        let data = cache.data(runs: model.runs, snapshots: model.inventory, host: config.host, range: range,
                              current: model.stats?.totalSize, measuredAt: model.statsMeasuredAt, source: model.statsSource,
                              now: model.refreshedAt ?? .now)
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text("History").font(.headline)
                Spacer()
                Picker("Range", selection: $range) {
                    ForEach(Range.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                .fixedSize()
            }
            HistoryCharts(data: data, isBackblaze: config.isBackblaze).id(range)
        }
    }

    nonisolated static func sizeChartTitle(isBackblaze: Bool) -> String {
        isBackblaze ? "Stored in B2" : "Stored in repository"
    }

    struct ChartData {
        let unit: Calendar.Component
        let uploadPoints: [Point]
        let sizePoints: [Point]
        let xDomain: ClosedRange<Date>
        let dateTicks: [Date]
        let logTicks: [Double]
        let totalUploadedBytes: Int64
        let sizeChange: Int64?

        var unitName: String {
            switch unit {
            case .day: "day"
            case .weekOfYear: "week"
            default: "month"
            }
        }
    }

    /// Keep the arrays themselves as copy-on-write keys. A rotated log can have exactly
    /// the same count and first ID while its contents have changed.
    @MainActor final class ChartCache {
        private struct Key: Equatable {
            let runs: [RunRecord]
            let snapshots: [Snapshot]
            let host: String
            let range: Range
            let current: Int64?
            let measuredAt: Date?
            let source: BackupModel.StatsSource?
            let today: Date
            let calendar: Calendar
        }

        private var cached: (Key, ChartData)?
        private(set) var recomputations = 0

        func data(runs: [RunRecord], snapshots: [Snapshot], host: String, range: Range,
                  current: Int64?, measuredAt: Date?, source: BackupModel.StatsSource?,
                  now: Date, calendar: Calendar = .current) -> ChartData {
            let today = calendar.startOfDay(for: now)
            let key = Key(runs: runs, snapshots: snapshots, host: host, range: range, current: current,
                          measuredAt: measuredAt, source: source, today: today, calendar: calendar)
            if let cached, cached.0 == key { return cached.1 }

            let cutoff = range.days.flatMap { calendar.date(byAdding: .day, value: 1 - $0, to: today) }
            let uploads = StorageHistory.uploads(runs: runs, snapshots: snapshots.filter { $0.hostname == host })
            var sizes: [Date: Int64] = [:]
            for run in runs where run.kind == .size && run.date >= (cutoff ?? .distantPast) {
                if let bytes = run.repositoryBytes, bytes >= 0 { sizes[run.date] = bytes }
            }
            if source != .statusLog, let current, current >= 0, let measuredAt, measuredAt >= (cutoff ?? .distantPast) {
                sizes[measuredAt] = current
            }
            let sizePoints = sizes.map { Point(date: $0.key, bytes: $0.value, count: 1) }.sorted { $0.date < $1.date }
            let first = min(uploads.lazy.map(\.time).min() ?? today, sizePoints.first?.date ?? today)
            let unit = StorageHistory.unit(for: range, firstUpload: first, now: today)
            let points = StorageHistory.points(uploads, unit: unit, since: cutoff, calendar: calendar)
            let start = calendar.dateInterval(of: unit, for: cutoff ?? first)?.start ?? first
            let end = calendar.dateInterval(of: unit, for: today)?.end ?? today.addingTimeInterval(86_400)
            let domain = start...max(end, start)
            let change = sizePoints.count > 1 ? sizePoints[sizePoints.count - 1].bytes - sizePoints[0].bytes : nil
            let data = ChartData(unit: unit, uploadPoints: points, sizePoints: sizePoints, xDomain: domain,
                                 dateTicks: dateTicks(domain, calendar: calendar), logTicks: logTicks(points.map(\.bytes)),
                                 totalUploadedBytes: points.reduce(0) { $0 + min(Int64.max - $0, $1.bytes) },
                                 sizeChange: change)
            cached = (key, data)
            recomputations += 1
            return data
        }
    }
}

/// Hover is local to this child. Moving the pointer never reads the model or rebuilds the data.
private struct HistoryCharts: View {
    let data: StorageHistory.ChartData
    let isBackblaze: Bool
    @State private var hovered: Date?

    var body: some View {
        uploadsChart
        sizeChart
    }

    // MARK: Charts

    private var uploadsChart: some View {
        let points = data.uploadPoints
        let hoveredPoint = hovered.flatMap { h in points.first { $0.date == h } }
        return GroupBox {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .firstTextBaseline) {
                    Text("Uploaded per \(data.unitName)").font(.subheadline.weight(.semibold))
                    Spacer()
                    if let point = hoveredPoint {
                        Text("\(label(point.date)) · \(Format.bytes(point.bytes)) in \(point.count) backup\(point.count == 1 ? "" : "s")")
                            .font(.callout).monospacedDigit().foregroundStyle(.secondary)
                    } else {
                        Text("Total \(Format.bytes(data.totalUploadedBytes))")
                            .font(.callout).monospacedDigit().foregroundStyle(.secondary)
                    }
                }
                if points.isEmpty {
                    empty("No backups in this range.")
                } else {
                    Chart(points) { point in
                        BarMark(x: .value("Date", point.date, unit: data.unit),
                                y: .value("Uploaded", Double(max(point.bytes, 1))))
                            .foregroundStyle(hoveredPoint == nil || hoveredPoint?.date == point.date
                                             ? Color.accentColor : Color.accentColor.opacity(0.35))
                    }
                    .chartYScale(type: .symmetricLog)
                    .chartYAxis {
                        AxisMarks(position: .trailing, values: data.logTicks) { value in
                            AxisGridLine().foregroundStyle(.quaternary)
                            AxisValueLabel(anchor: .leading) {
                                if let bytes = value.as(Double.self) {
                                    Text(bytes == 0 ? "0" : Format.bytes(Int64(exactly: bytes.rounded()) ?? .max))
                                }
                            }
                        }
                    }
                    .chartXScale(domain: data.xDomain)
                    .chartXAxis { dateAxis }
                    .chartOverlay { proxy in hoverLayer(proxy) }
                    .frame(height: 170)
                    Text("Log scale, so a large first backup and small hourly changes both stay visible.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            .padding(6)
        }
    }

    private var sizeChart: some View {
        let points = data.sizePoints
        return GroupBox {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .firstTextBaseline) {
                    Text(StorageHistory.sizeChartTitle(isBackblaze: isBackblaze)).font(.subheadline.weight(.semibold))
                    Spacer()
                    if let change = data.sizeChange {
                        Text("\(change >= 0 ? "+" : "−")\(Format.bytes(abs(change))) in this range")
                            .font(.callout).monospacedDigit().foregroundStyle(.secondary)
                    }
                }
                if points.count < 2 {
                    empty("Recorded once a day after cleanup. The line appears after the second day.")
                } else {
                    Chart(points) { point in
                        LineMark(x: .value("Date", point.date), y: .value("Stored", Double(point.bytes)))
                            .interpolationMethod(.monotone)
                            .lineStyle(StrokeStyle(lineWidth: 2))
                        AreaMark(x: .value("Date", point.date), y: .value("Stored", Double(point.bytes)))
                            .foregroundStyle(Color.accentColor.opacity(0.12))
                            .interpolationMethod(.monotone)
                    }
                    .chartYAxis {
                        AxisMarks(position: .trailing, values: .automatic(desiredCount: 4)) { value in
                            AxisGridLine().foregroundStyle(.quaternary)
                            AxisValueLabel(anchor: .leading) {
                                if let bytes = value.as(Double.self) {
                                    Text(bytes == 0 ? "0" : Format.bytes(Int64(exactly: bytes.rounded()) ?? .max))
                                }
                            }
                        }
                    }
                    .chartXScale(domain: data.xDomain)
                    .chartXAxis { dateAxis }
                    .frame(height: 140)
                }
            }
            .padding(6)
        }
    }

    // MARK: Axes and hover

    private var dateAxis: some AxisContent {
        AxisMarks(values: data.dateTicks) { value in
            AxisGridLine().foregroundStyle(.quaternary)
            AxisValueLabel(anchor: .top) {
                if let date = value.as(Date.self) { Text(axisLabel(date)) }
            }
        }
    }

    /// Short labels sized to the span: "Sep 14" up to four months, then "Sep", with January shown as the year.
    private func axisLabel(_ date: Date) -> String {
        let days = data.xDomain.upperBound.timeIntervalSince(data.xDomain.lowerBound) / 86_400
        if days <= 120 { return date.formatted(.dateTime.month(.abbreviated).day()) }
        let month = Calendar.current.component(.month, from: date)
        return month == 1 ? date.formatted(.dateTime.year()) : date.formatted(.dateTime.month(.abbreviated))
    }

    private func label(_ date: Date) -> String {
        switch data.unit {
        case .day: date.formatted(.dateTime.month(.abbreviated).day())
        case .weekOfYear: "Week of " + date.formatted(.dateTime.month(.abbreviated).day())
        default: date.formatted(.dateTime.month(.abbreviated).year(.twoDigits))
        }
    }

    private func hoverLayer(_ proxy: ChartProxy) -> some View {
        GeometryReader { geometry in
            Rectangle().fill(.clear).contentShape(Rectangle())
                .onContinuousHover { phase in
                    switch phase {
                    case .active(let location):
                        guard let plot = proxy.plotFrame,
                              let date: Date = proxy.value(atX: location.x - geometry[plot].origin.x) else { return }
                        hovered = Calendar.current.dateInterval(of: data.unit, for: date)?.start
                    case .ended:
                        hovered = nil
                    }
                }
        }
    }

    private func empty(_ text: String) -> some View {
        Text(text).font(.callout).foregroundStyle(.secondary).frame(maxWidth: .infinity, minHeight: 120)
    }
}

struct Upload: Equatable { let time: Date; let bytes: Int64 }

// MARK: - Grouping (pure, so it can be tested)

extension StorageHistory {
    /// Limit short ranges to about six labels so adjacent dates fit the compact window.
    /// Ticks too close to the right edge are dropped: their labels would be clipped.
    private static func dateTicks(_ domain: ClosedRange<Date>, calendar: Calendar) -> [Date] {
        let span = domain.upperBound.timeIntervalSince(domain.lowerBound)
        let days = span / 86_400
        let (component, step): (Calendar.Component, Int) = days <= 120
            ? (.weekOfYear, days <= 45 ? 1 : 2)
            : days <= 540 ? (.month, 2) : (.month, 6)
        var tick = calendar.dateInterval(of: component == .weekOfYear ? .weekOfYear : .year, for: domain.lowerBound)?.start
            ?? domain.lowerBound
        var ticks: [Date] = []
        while tick <= domain.upperBound {
            if tick >= domain.lowerBound, domain.upperBound.timeIntervalSince(tick) > span * 0.1 { ticks.append(tick) }
            guard let next = calendar.date(byAdding: component, value: step, to: tick) else { break }
            tick = next
        }
        return ticks
    }

    /// Powers of 1000 spanning the data, so log-scale labels read 1 KB, 1 MB, 1 GB, 1 TB.
    private static func logTicks(_ values: [Int64]) -> [Double] {
        guard let maxValue = values.max(), maxValue > 0 else { return [1] }
        var ticks: [Double] = []
        var tick: Double = 1000
        while tick < Double(Int64.max), tick <= Double(maxValue) * 1000 { ticks.append(tick); tick *= 1000 }
        return ticks
    }

    /// Day for 30/90 days; week for a year; for "All", day, week or month by how much history exists.
    nonisolated static func unit(for range: Range, firstUpload: Date?, now: Date = .now) -> Calendar.Component {
        switch range {
        case .month, .quarter: return .day
        case .year: return .weekOfYear
        case .all:
            let span = now.timeIntervalSince(firstUpload ?? now) / 86_400
            return span <= 120 ? .day : span <= 730 ? .weekOfYear : .month
        }
    }

    /// Uploads since `since`, summed per day, week or month (the start of each is the bar's date).
    nonisolated static func points(_ uploads: [Upload], unit: Calendar.Component, since: Date?,
                                   calendar: Calendar = .current) -> [Point] {
        let filtered = uploads.filter { upload in since.map { upload.time >= $0 } ?? true }
        return Dictionary(grouping: filtered) { calendar.dateInterval(of: unit, for: $0.time)?.start ?? $0.time }
            .map { Point(date: $0.key, bytes: $0.value.reduce(0) { $0 + min(Int64.max - $0, max(0, $1.bytes)) }, count: $0.value.count) }
            .sorted { $0.date < $1.date }
    }

    /// Every backup's upload, once: status.log's OK and WARN backups, plus snapshots (kept 90
    /// days) that the log doesn't record.
    nonisolated static func uploads(runs: [RunRecord], snapshots: [Snapshot]) -> [Upload] {
        var seen = Set<String>()
        var result: [Upload] = []
        for run in runs where run.kind == .backup && (run.outcome == .ok || run.outcome == .warn) {
            guard let bytes = run.uploadedBytes else { continue }
            if let id = run.snapshot { seen.insert(id) }
            result.append(Upload(time: run.date, bytes: bytes))
        }
        for snapshot in snapshots where !seen.contains(snapshot.shortID) {
            if let summary = snapshot.summary { result.append(Upload(time: snapshot.time, bytes: summary.dataAddedPacked)) }
        }
        return result
    }
}
