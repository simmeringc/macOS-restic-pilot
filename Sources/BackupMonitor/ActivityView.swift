import SwiftUI

private extension RunRecord {
    var isCheckIn: Bool { kind == .other && (detail == "heartbeat" || detail.hasPrefix("heartbeat ")) }
    var activityTask: String { isCheckIn ? "Check-in" : kind.rawValue }
}

enum ActivityFilter: String, CaseIterable, Identifiable {
    case open = "Unresolved", all = "All", backups = "Backups", problems = "Problems", alerts = "Alerts"
    var id: String { rawValue }

    // A day carried from Overview stays visible even when it isn't applied to Unresolved.
    func activeDay(_ day: Date?, optedIn: Date?) -> Date? {
        self == .open && optedIn != day ? nil : day
    }

    func rows(runs: [RunRecord], issues: [RunRecord], day: Date? = nil, optedIn: Date? = nil,
              since: Date? = nil, search: String = "", calendar: Calendar = .current) -> [RunRecord] {
        let selected = activeDay(day, optedIn: optedIn)
        return (self == .open ? issues : runs).filter { run in
            guard !run.isBookkeeping else { return false }
            if let selected {
                guard calendar.isDate(run.date, inSameDayAs: selected) else { return false }
            } else if self != .open, let since, run.date < since { return false }
            switch self {
            case .backups where run.kind != .backup: return false
            case .problems where ![.fail, .warn].contains(run.shownOutcome): return false
            case .alerts where run.kind != .alert: return false
            default: break
            }
            return search.isEmpty || [run.summary, run.detail, run.activityTask, run.shownOutcome.label]
                .contains { $0.localizedCaseInsensitiveContains(search) }
        }
    }
}

enum ActivityRemediation {
    case retry, privacy, security, schedule, settings, restore, superseded, none

    static func plan(for run: RunRecord, isUnresolved: Bool) -> Self {
        guard [.warn, .fail].contains(run.shownOutcome) else { return .none }
        if !isUnresolved && (run.isCheckIn || [.backup, .configs, .databases, .cleanup, .check, .restoreTest].contains(run.kind)) {
            return .superseded
        }
        switch run.kind {
        case .backup: return Audit.blockedByPrivacy(run) ? .privacy : .retry
        case .check, .restoreTest: return .security
        case .watchdog, .configs, .databases, .cleanup: return .schedule
        case .other where run.isCheckIn: return .settings
        case .restore: return .restore
        default: return .none
        }
    }
}

enum ActivityRedactor {
    private static let rules: [(NSRegularExpression, String)] = [
        (#"(?i)(\b[a-z][a-z0-9+.-]{0,31}://)[^/\s?#"]+@"#, "$1<redacted>@"),
        (#"(?i)(\b[a-z][a-z0-9+.-]{0,31}://[^\s?#"]*[?#])[^\s"]*"#, "$1<redacted>"),
        (#"(?i)(\bauthorization["']?\h*[:=]\h*)[^\r\n]*"#, "$1<redacted>"),
        (#"(?i)(\bbearer\h+)[^\s"',;]+"#, "$1<redacted>"),
        (#"(?i)(\b(?:[\w-]{1,64}[_-])?(?:token|key|secret|password)["']?\h*[:=]\h*)(?:"[^"\r\n]*"|'[^'\r\n]*'|[^\s,;]+)"#, "$1<redacted>"),
        (#"/Users/[^/\s"'<>]+"#, "~")
    ].map { (try! NSRegularExpression(pattern: $0.0), $0.1) }

    static func redact(_ text: String, homePath: String = Paths.home.path(percentEncoded: false)) -> String {
        // JSON can escape the slashes in paths and URLs.
        var result = text.replacingOccurrences(of: #"\/"#, with: "/")
        let home = homePath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if !home.isEmpty {
            result = result.replacingOccurrences(of: "/" + NSRegularExpression.escapedPattern(for: home) + #"(?=/|\s|$|["',:;])"#,
                                                 with: "~", options: .regularExpression)
        }
        for (pattern, replacement) in rules {
            result = pattern.stringByReplacingMatches(in: result, range: NSRange(result.startIndex..., in: result),
                                                       withTemplate: replacement)
        }
        return result
    }
}

enum ActivityLogInspector {
    struct Section: Sendable {
        let file: URL
        let header: String
        let unreadable: [String]
        let text: String
        let truncated: Bool
    }

    static func label(for run: RunRecord) -> String? {
        switch run.kind {
        case .backup where run.outcome != .skip: return "backup"
        case .configs: return "config mirror"
        case .databases: return "database export"
        case .cleanup: return run.detail.split(separator: " ").first.map(String.init)
        case .check: return "check"
        case .restoreTest: return "restore test"
        case .other where run.detail == "unlock" || run.detail.hasPrefix("unlock "): return "unlock"
        default: return nil
        }
    }

    static func inspect(run: RunRecord, in logDir: URL, calendar: Calendar = .current) -> Section? {
        guard let label = label(for: run) else { return nil }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = calendar.timeZone
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        let start = run.date.addingTimeInterval(-(run.duration ?? 0))
        var months = [run.date]
        // The script picks one file at launch, even for maintenance after midnight.
        if calendar.component(.day, from: run.date) == 1 || !calendar.isDate(start, equalTo: run.date, toGranularity: .month),
           let previous = calendar.date(byAdding: .month, value: -1, to: run.date) {
            months.append(previous)
        }
        for month in months {
            let file = logDir.appending(path: "restic-\(formatter.string(from: month).prefix(7)).log")
            guard !Task.isCancelled, let data = try? Data(contentsOf: file, options: .mappedIfSafe),
                  let match = section(in: data, label: label, start: start, finish: run.date,
                                      hasDuration: run.duration != nil, formatter: formatter)
            else { continue }
            return extract(data[match], file: file)
        }
        return nil
    }

    /// Lookback window for steps whose status.log line carries no duration (e.g. failed check/prune/restore test).
    private static func lookback(for label: String) -> TimeInterval {
        switch label {
        case "check": 4 * 3600
        case "forget", "prune", "forget+prune", "restore test", "config mirror", "database export": 2 * 3600
        default: 90
        }
    }

    // Scan only header lines, without decoding a month of restic output into strings.
    private static func section(in data: Data, label: String, start: Date, finish: Date,
                                hasDuration: Bool, formatter: DateFormatter) -> Range<Int>? {
        let marker = Data("===== ".utf8)
        let windowStart = hasDuration ? start.addingTimeInterval(-5) : finish.addingTimeInterval(-lookback(for: label))
        let windowEnd = finish.addingTimeInterval(60)
        var cursor = data.startIndex
        var best: Range<Int>?
        var bestScore = TimeInterval.greatestFiniteMagnitude
        var afterUnlock = false
        while cursor < data.endIndex, let markerRange = data.range(of: marker, in: cursor..<data.endIndex) {
            if Task.isCancelled { return nil }
            cursor = markerRange.upperBound
            let offset = markerRange.lowerBound
            guard offset == 0 || data[offset - 1] == 10 else { continue }
            let line = data[cursor...].prefix(128).prefix { $0 != 10 }
            guard line.count > 20, line[cursor + 19] == 32,
                  let date = formatter.date(from: String(decoding: line.prefix(19), as: UTF8.self)) else { continue }
            let name = String(decoding: line.dropFirst(20), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            let followsMatch = best?.upperBound == data.endIndex
            if let previous = best, followsMatch { best = previous.lowerBound..<offset }
            // A lock recovery writes backup → unlock → backup. The result describes the retry.
            let retry = afterUnlock && name == "backup"
            afterUnlock = label == "backup" && followsMatch && name == "unlock"
            guard name == label, date < windowEnd else { continue }
            guard retry || date >= windowStart else { continue }
            let score = hasDuration ? abs(date.timeIntervalSince(start)) : windowEnd.timeIntervalSince(date)
            if retry || score <= bestScore {
                best = offset..<data.endIndex
                bestScore = retry ? 0 : score
            }
        }
        return best
    }

    private static func extract(_ block: Data, file: URL) -> Section? {
        let limit = 128 * 1024
        var seen = Set<String>()
        var files: [String] = []
        // Keep scanning beyond the preview limit. Never cut a credential in half before redaction.
        var previewEnd = block.startIndex
        var cursor = block.startIndex
        while cursor < block.endIndex {
            if Task.isCancelled { return nil }
            let end = block[cursor...].firstIndex(of: 10) ?? block.endIndex
            let line = block[cursor..<end]
            cursor = end < block.endIndex ? end + 1 : end
            if end - block.startIndex <= limit { previewEnd = end }
            guard line.first(where: { $0 != 32 && $0 != 9 }) == 123,
                  let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                  object["message_type"] as? String == "error" else { continue }
            let item = object["item"] as? String
            let reason = (object["error"] as? [String: Any])?["message"] as? String
            let entry = [item, reason].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " — ")
            if !entry.isEmpty, seen.insert(entry).inserted { files.append(ActivityRedactor.redact(entry)) }
        }
        let text = ActivityRedactor.redact(String(decoding: block[..<previewEnd], as: UTF8.self))
        return Section(file: file, header: String(text.prefix { !$0.isNewline }), unreadable: files,
                       text: text, truncated: block.count > limit)
    }
}

/// Every line of status.log as a sortable, filterable table.
struct ActivityView: View {
    @Environment(BackupModel.self) private var model
    @State private var filter: ActivityFilter = .all
    @State private var range: Range = .week

    enum Range: String, CaseIterable, Identifiable {
        case today = "Today", week = "Last 7 days", month = "Last 30 days", all = "All time"
        var id: String { rawValue }
        var start: Date? {
            switch self {
            case .today: Calendar.current.startOfDay(for: .now)
            case .week: Calendar.current.date(byAdding: .day, value: -7, to: .now)
            case .month: Calendar.current.date(byAdding: .day, value: -30, to: .now)
            case .all: nil
            }
        }
    }
    @State private var search = ""
    @State private var sortOrder = [KeyPathComparator(\RunRecord.date, order: .reverse)]

    @State private var selected: String?
    @State private var optedInDay: Date?

    var body: some View {
        let logDir = Paths.logDir
        let day = filter.activeDay(model.activityDay, optedIn: optedInDay)
        let period = day?.formatted(date: .abbreviated, time: .omitted) ?? (filter == .open ? "all time" : range.rawValue.lowercased())
        let rows = filter.rows(runs: model.runs, issues: model.issues, day: model.activityDay,
                               optedIn: optedInDay, since: range.start, search: search).sorted(using: sortOrder)
        Table(rows, selection: $selected, sortOrder: $sortOrder) {
            TableColumn("Time", value: \.date) { run in
                Text(run.date.formatted(.dateTime.month(.abbreviated).day().hour().minute())).monospacedDigit()
            }
            .width(min: 110, ideal: 130)
            TableColumn("Result", value: \.shownOutcome.rawValue) { run in
                Label(run.shownOutcome.label, systemImage: run.shownOutcome.symbol).foregroundStyle(run.shownOutcome.tint)
            }
            .width(min: 90, ideal: 100)
            TableColumn("Task", value: \.activityTask)
                .width(min: 90, ideal: 110)
            TableColumn("Details") { run in
                Text(run.summary).help(run.detail)
            }
            .width(min: 200, ideal: 260)
            TableColumn("Duration") { run in
                Text(Format.duration(run.duration)).monospacedDigit().foregroundStyle(.secondary)
            }
            .width(min: 60, ideal: 80)
        }
        .overlay {
            if rows.isEmpty {
                ContentUnavailableView("No matching events", systemImage: "line.3.horizontal.decrease.circle",
                                       description: Text("Try another date or clear the filters."))
            }
        }
        .safeAreaInset(edge: .bottom) {
            if let run = rows.first(where: { $0.id == selected }) {
                ActivityDetail(run: run, logDir: logDir)
                    .id(run)
                    .id(logDir)
            }
        }
        .safeAreaInset(edge: .top, spacing: 0) {
            if let selection = model.activityDay {
                HStack {
                    Button { model.activityDay = nil } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "calendar")
                            Text(selection.formatted(date: .abbreviated, time: .omitted))
                            Image(systemName: "xmark.circle.fill")
                        }
                        .padding(.horizontal, 9).padding(.vertical, 4)
                        .background(.quaternary, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Clear selected date, \(selection.formatted(date: .long, time: .omitted))")
                    .help("Clear selected date")
                    if filter == .open {
                        if day == nil {
                            Text("Showing all dates").foregroundStyle(.secondary)
                            Button("Apply to Unresolved") { optedInDay = selection }
                        } else {
                            Button("Show all dates") { optedInDay = nil }
                        }
                    }
                    Spacer()
                }
                .padding(.horizontal, 12).padding(.vertical, 6).background(.bar)
            }
            if model.isBackingUp {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(model.runStartedAt.map { "Backup in progress since \(Format.clock($0))" } ?? "Backup in progress")
                    Spacer()
                    if let percent = model.progress?.filePercent {
                        Text("\(percent) of files checked").monospacedDigit().foregroundStyle(.secondary)
                    }
                }
                .font(.callout)
                .padding(.horizontal, 12).padding(.vertical, 8)
                .background(.bar)
            }
        }
        .searchable(text: $search, prompt: "Search activity")
        .toolbar {
            ToolbarItem {
                Button("Reset") { search = ""; range = .week; filter = .all; model.activityDay = nil; selected = nil }
                Picker("Range", selection: $range) {
                    ForEach(Range.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.menu)
                .disabled(filter == .open)
                .onChange(of: range) { model.activityDay = nil }
            }
            ToolbarItem(placement: .principal) {
                Picker("Show", selection: $filter) {
                    ForEach(ActivityFilter.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
            }
        }
        .navigationTitle("Activity")
        .navigationSubtitle("\(rows.count.formatted()) \(rows.count == 1 ? "event" : "events") · \(period)")
        .onChange(of: filter) { optedInDay = nil }
        .onChange(of: model.activityDay) { optedInDay = nil }
        .onChange(of: logDir) { selected = nil; optedInDay = nil }
    }
}

private struct ActivityDetail: View {
    let run: RunRecord
    let logDir: URL
    @Environment(BackupModel.self) private var model
    @State private var section: ActivityLogInspector.Section?
    @State private var loading = true
    @State private var showingLog = false

    var body: some View {
        // An incomplete restore test leaves an earlier mismatch in issues. Neither is superseded.
        let latestWarning = run.kind == .restoreTest && run.outcome == .warn && run == model.lastTest
        let action = ActivityRemediation.plan(for: run, isUnresolved: latestWarning || model.issues.contains(run))
        let detail = ActivityRedactor.redact(run.detail)
        let title = run.activityTask + " · " + run.shownOutcome.label
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(title).bold()
                if action == .superseded { Text("Superseded by a later run").foregroundStyle(.secondary) }
                Spacer()
                if let count = section?.unreadable.count, count > 1 {
                    Button("Show all \(count) unreadable files") { showingLog = true }.buttonStyle(.link)
                }
            }
            Text(detail).textSelection(.enabled).lineLimit(3)
            if action == .privacy {
                Text("Check Full Disk Access for restic in Security.").foregroundStyle(.secondary)
            } else if action == .settings {
                Text("Verify the external check-in URL and service name in Settings.").foregroundStyle(.secondary)
            }
            HStack {
                switch action {
                case .retry:
                    Button("Retry backup") { Task { await model.backUpNow() } }
                        .disabled(model.isBackingUp || model.startingBackup || model.recoveryRunning)
                case .privacy, .security: Button("Open Security") { model.requestedSection = .security }
                case .schedule: Button("Open Schedule") { model.requestedSection = .schedule }
                case .restore: Button("Open Restore") { model.requestedSection = .restore }
                case .settings: Button("Open Settings") { model.requestedSection = .settings }
                case .superseded, .none: EmptyView()
                }
                if ActivityLogInspector.label(for: run) != nil {
                    if section != nil {
                        Button("Open in log") { showingLog = true }
                    } else {
                        Text(loading ? "Finding log…" : "No matching log section").foregroundStyle(.secondary)
                    }
                }
                Button("Copy redacted details") {
                    let lines = [run.date.formatted() + " · " + title, detail] + (section?.unreadable ?? [])
                    copyToPasteboard(lines.joined(separator: "\n"))
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading).padding().background(.bar)
        .sheet(isPresented: $showingLog) {
            if let section { ActivityLogSheet(section: section) }
        }
        .task {
            let work = Task.detached(priority: .userInitiated) { [run, logDir] in
                ActivityLogInspector.inspect(run: run, in: logDir)
            }
            let result = await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
            guard !Task.isCancelled else { return }
            section = result
            loading = false
        }
    }
}

private struct ActivityLogSheet: View {
    let section: ActivityLogInspector.Section
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(section.file.lastPathComponent).font(.title2.bold())
            Text(section.header).font(.body.monospaced()).textSelection(.enabled)
            if !section.unreadable.isEmpty {
                Text("Unreadable files (\(section.unreadable.count))").font(.headline)
                List(section.unreadable.indices, id: \.self) { index in
                    Text(section.unreadable[index]).textSelection(.enabled)
                }
                .frame(maxHeight: 160)
            }
            Text("Redacted log").font(.headline)
            ScrollView {
                Text(String(section.text.drop(while: { !$0.isNewline }).dropFirst()))
                    .font(.callout.monospaced()).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            if section.truncated {
                Text("Preview and copy are truncated. Reveal the file for the full log.").foregroundStyle(.secondary)
            }
            HStack {
                Button("Copy redacted log") { copyToPasteboard(section.text) }
                Button("Reveal log file in Finder") { NSWorkspace.shared.activateFileViewerSelecting([section.file]) }
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(20).frame(width: 680, height: 520)
    }
}
