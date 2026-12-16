import SwiftUI

struct HostPicker: View {
    @Environment(BackupModel.self) private var model
    var body: some View {
        let hosts = Set(model.browsing.map(\.hostname) + [model.host]).sorted()
        ArchivePicker()
        if hosts.count > 1 {
            Picker("Mac", selection: Binding(get: { model.host }, set: { model.hostOverride = $0 })) {
                ForEach(hosts, id: \.self) { Text($0).tag($0) }
            }.fixedSize()
        }
    }
}

private struct HistoryBlock: View {
    let result: RunRecord.Outcome?

    var body: some View {
        RoundedRectangle(cornerRadius: 3)
            .fill(result?.tint ?? Color.secondary.opacity(0.23))
            .overlay {
                if result == .fail || result == .warn {
                    Text(result == .fail ? "×" : "!").font(.system(size: 13, weight: .bold)).foregroundStyle(.black)
                }
            }
    }
}

struct HealthCalendar: View {
    @Environment(BackupModel.self) private var model
    @State private var days = 30

    /// A successful retry updates current health, but doesn't erase earlier problems that day.
    nonisolated static func dailyResults(_ runs: [RunRecord], since start: Date, calendar: Calendar) -> [Date: RunRecord.Outcome] {
        var results: [Date: RunRecord.Outcome] = [:]
        for run in runs where run.date >= start && run.kind == .backup && [.ok, .fail, .warn].contains(run.outcome) {
            let day = calendar.startOfDay(for: run.date)
            let result = run.shownOutcome
            if results[day] == nil || result == .fail || (result == .warn && results[day] == .ok) {
                results[day] = result
            }
        }
        return results
    }

    private func key(_ result: RunRecord.Outcome?) -> some View {
        HStack(spacing: 5) {
            HistoryBlock(result: result).frame(width: 14, height: 14).accessibilityHidden(true)
            Text(result?.label ?? "No record")
        }
    }

    var body: some View {
        let calendar = Calendar.current
        let today = calendar.startOfDay(for: .now)
        let dates = (0..<days).reversed().compactMap { calendar.date(byAdding: .day, value: -$0, to: today) }
        let firstDay = dates.first ?? today
        let results = Self.dailyResults(model.runs, since: firstDay, calendar: calendar)
        GroupBox {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("Backup history").font(.headline)
                    Spacer()
                    Picker("Days", selection: $days) {
                        Text("30 days").tag(30)
                        Text("90 days").tag(90)
                    }.labelsHidden().pickerStyle(.segmented).fixedSize()
                }
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 3), count: 30), spacing: 4) {
                    ForEach(dates, id: \.self) { day in
                        let result = results[day]
                        let title = day.formatted(date: .abbreviated, time: .omitted) + " · " + (result?.label ?? "No recorded backup")
                        Button {
                            model.activityDay = day
                            model.requestedSection = .activity
                        } label: {
                            HistoryBlock(result: result).frame(height: 18)
                        }.buttonStyle(.plain).help(title).accessibilityLabel(title)
                            .accessibilityHint("Show this day in Activity")
                    }
                }
                HStack(spacing: 14) {
                    Text(firstDay.formatted(.dateTime.month(.abbreviated).day()))
                    Spacer(minLength: 0)
                    key(.ok)
                    key(.warn)
                    key(.fail)
                    key(nil)
                    Spacer(minLength: 0)
                    Text("Today")
                }.font(.callout)
            }.padding(4)
        }
    }
}

struct StorageSummary: View {
    var showDetails = false
    @Environment(BackupModel.self) private var model

    struct Projection: Equatable, Sendable {
        let dailyGrowth: Int64
        let estimate: Int64
        let range: ClosedRange<Int64>
    }

    struct Analysis: Sendable {
        let projection: Projection?
        let typicalUpload: Int64?
        let outliers: [StorageHistory.Point]
    }

    var body: some View {
        let config = Paths.config
        let analysis = Self.analyze(runs: model.runs, snapshots: model.inventory.filter { $0.hostname == config.host },
                                    current: model.stats?.totalSize, measuredAt: model.statsMeasuredAt)
        GroupBox {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("Repository storage").font(.headline)
                    Spacer()
                    if showDetails {
                        Button("View storage") { model.requestedSection = .storage }.buttonStyle(.link)
                    }
                }
                HStack {
                    Text(Format.bytes(model.stats?.totalSize))
                    if showDetails, let measured = model.statsMeasuredAt {
                        Text("Measured \(Format.clock(measured))").font(.caption).foregroundStyle(.secondary)
                    }
                }
                if let forecast = analysis.projection {
                    Text("Typical daily change \(forecast.dailyGrowth > 0 ? "+" : "")\(Format.bytes(forecast.dailyGrowth))")
                    Text("30 days after measurement · \(Format.bytes(forecast.estimate)) (range \(Format.bytes(forecast.range.lowerBound)) to \(Format.bytes(forecast.range.upperBound)))")
                    if let cost = Self.monthlyCostRange(forecast.range, isBackblaze: config.isBackblaze) {
                        Text(cost)
                    }
                    if !showDetails {
                        Text("Based on the median and middle half of daily size changes over the last 30 days.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                } else {
                    Text("Forecast needs at least four measurements spanning a week in the last 30 days.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if let typical = analysis.typicalUpload {
                    Text("Typical upload on backup days \(Format.bytes(typical))")
                }
                if let largest = analysis.outliers.max(by: { $0.bytes < $1.bytes }) {
                    Label("Unusually large uploads on \(analysis.outliers.count) day\(analysis.outliers.count == 1 ? "" : "s"). Largest was \(Format.bytes(largest.bytes)) on \(largest.date.formatted(date: .abbreviated, time: .omitted)).",
                          systemImage: "arrow.up.right.circle")
                        .font(.callout)
                }
            }
            .monospacedDigit()
            .padding(4)
        }
    }

    nonisolated static func monthlyCostRange(_ range: ClosedRange<Int64>, isBackblaze: Bool) -> String? {
        guard isBackblaze else { return nil }
        func price(_ bytes: Int64) -> String {
            (Double(bytes) / 1e12 * B2Caps.storagePerTBMonth).formatted(.currency(code: "USD"))
        }
        return "Estimated B2 storage \(price(range.lowerBound)) to \(price(range.upperBound)) per month"
    }

    /// Keep packed uploads separate from net size changes, which can include compaction.
    /// Exclude the partial day from the upload baseline, but allow it to raise a flag.
    nonisolated static func analyze(runs: [RunRecord], snapshots: [Snapshot], current: Int64?, measuredAt: Date?,
                                    now: Date = .now, calendar: Calendar = .current) -> Analysis {
        let today = calendar.startOfDay(for: now)
        let start = calendar.date(byAdding: .day, value: -30, to: today) ?? today
        let recent = runs.filter { $0.date >= start && $0.date <= now }
        let uploads = StorageHistory.uploads(runs: recent, snapshots: snapshots.filter { $0.time >= start && $0.time <= now })
        let days = StorageHistory.points(uploads, unit: .day, since: start, calendar: calendar)
        let baseline = days.filter { $0.date < today }.map { Double($0.bytes) }.sorted()
        let median = baseline.count >= 3 ? percentile(baseline, 0.5) : nil
        let outliers: [StorageHistory.Point]
        if let median {
            let deviation = percentile(baseline.map { abs($0 - median) }.sorted(), 0.5)
            let threshold = max(3 * median, median + 3 * deviation)
            outliers = days.filter { Double($0.bytes) > threshold }
        } else { outliers = [] }
        let projection = project(recent, current: current, measuredAt: measuredAt, start: start, now: now, calendar: calendar)
        return Analysis(projection: projection, typicalUpload: median.map { Int64(exactly: $0.rounded()) ?? .max }, outliers: outliers)
    }

    /// One latest size per day. Normalize gaps by elapsed time, so missed days and
    /// multiple measurements on one day don't give a single upload extra weight.
    private nonisolated static func project(_ runs: [RunRecord], current: Int64?, measuredAt: Date?,
                                            start: Date, now: Date, calendar: Calendar) -> Projection? {
        guard let current, current >= 0, let measuredAt, measuredAt >= start, measuredAt <= now else { return nil }
        var daily: [Date: (date: Date, bytes: Int64)] = [:]
        for run in runs where run.kind == .size && run.date < measuredAt {
            guard let bytes = run.repositoryBytes, bytes >= 0 else { continue }
            let day = calendar.startOfDay(for: run.date)
            if let existing = daily[day], existing.date >= run.date { continue }
            daily[day] = (run.date, bytes)
        }
        daily[calendar.startOfDay(for: measuredAt)] = (measuredAt, current)
        let sizes = daily.values.sorted { $0.date < $1.date }
        guard sizes.count >= 4, let first = sizes.first, measuredAt.timeIntervalSince(first.date) >= 7 * 86_400 else { return nil }
        let rates = zip(sizes, sizes.dropFirst()).map { earlier, later in
            Double(later.bytes - earlier.bytes) * 86_400 / later.date.timeIntervalSince(earlier.date)
        }.sorted()
        let typical = percentile(rates, 0.5)
        func projected(_ rate: Double) -> Int64 {
            Int64(exactly: max(0, (Double(current) + 30 * rate).rounded())) ?? .max
        }
        let range = projected(percentile(rates, 0.25))...projected(percentile(rates, 0.75))
        return Projection(dailyGrowth: Int64(exactly: typical.rounded()) ?? (typical < 0 ? -.max : .max),
                          estimate: projected(typical), range: range)
    }

    private nonisolated static func percentile(_ sorted: [Double], _ fraction: Double) -> Double {
        let index = Double(sorted.count - 1) * fraction
        let lower = Int(index), upper = Int(index.rounded(.up))
        return sorted[lower] + (sorted[upper] - sorted[lower]) * (index - Double(lower))
    }

    nonisolated static func forecast(start: Int64, current: Int64, seconds: Double) -> Int64? {
        guard seconds >= 7 * 86400 else { return nil }
        let value = Double(current) + (Double(current) - Double(start)) * 30 * 86400 / seconds
        return Int64(exactly: max(0, value.rounded()))
    }
}
