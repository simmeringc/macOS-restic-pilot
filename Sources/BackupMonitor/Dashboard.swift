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
    var body: some View {
        let samples = model.runs.filter { $0.kind == .size && $0.repositoryBytes != nil && $0.date > Date.now.addingTimeInterval(-30 * 86400) }.reversed()
        GroupBox {
            HStack {
                VStack(alignment: .leading) {
                    Text("Repository storage").font(.headline)
                    HStack {
                        Text(Format.bytes(model.stats?.totalSize)).monospacedDigit()
                        if showDetails, let measured = model.statsMeasuredAt {
                            Text("Measured \(Format.clock(measured))").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    if let first = samples.first, let start = first.repositoryBytes, let current = model.stats?.totalSize,
                       let measured = model.statsMeasuredAt,
                       let estimate = Self.forecast(start: start, current: current, seconds: measured.timeIntervalSince(first.date)) {
                        Text("Projected in 30 days · " + Format.bytes(estimate) + (Paths.config.isBackblaze ? " · " + (Double(estimate) / 1e12 * B2Caps.storagePerTBMonth).formatted(.currency(code: "USD")) + "/month" : ""))
                            .font(.caption).foregroundStyle(.secondary)
                    } else { Text("Forecast available after a week of size history").font(.caption).foregroundStyle(.secondary) }
                }
                Spacer()
                if showDetails {
                    Button("View storage") { model.requestedSection = .storage }.buttonStyle(.link)
                }
            }.padding(4)
        }
    }

    nonisolated static func forecast(start: Int64, current: Int64, seconds: Double) -> Int64? {
        guard seconds >= 7 * 86400 else { return nil }
        let value = Double(current) + (Double(current) - Double(start)) * 30 * 86400 / seconds
        return Int64(exactly: max(0, value.rounded()))
    }
}
