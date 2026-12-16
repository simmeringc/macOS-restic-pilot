import SwiftUI

struct OverviewView: View {
    @Environment(BackupModel.self) private var model
    @State private var legend = false
    private static var interval: String { BackupConfig.intervalLength(Paths.config.backupIntervalMinutes) }

    var body: some View {
        let next = Format.nextBackup(pending: model.schedulePending, running: model.isBackingUp,
                                     loaded: model.backupJob.loaded, next: model.nextRun, interval: Self.interval, now: .now)
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                statusCard
                Grid(horizontalSpacing: 16, verticalSpacing: 16) {
                    GridRow {
                        StatCard(title: model.lastSavedIncomplete ? "Last successful backup" : "Last backup", value: Format.relative(model.lastSuccess),
                                 detail: Format.clock(model.lastSuccess), symbol: "clock.arrow.circlepath")
                        StatCard(title: "Next backup", value: next.value, detail: next.detail, symbol: "calendar.badge.clock")
                    }
                    GridRow {
                        StatCard(title: "Restore test", value: model.lastTest.map { $0.shownOutcome.label } ?? "Not yet",
                                 detail: model.lastTest.map { Format.clock($0.date) + " · " + $0.summary } ?? "Monthly file comparison",
                                 symbol: "checkmark.circle")
                        StatCard(title: "Last integrity check", value: model.lastCheck.map { Format.relative($0.date) } ?? model.lastCheckMonth.map(Self.month) ?? "Not yet",
                                 detail: model.lastCheck.map { "\($0.outcome == .ok ? "Passed" : "Failed") \(Format.clock($0.date)) · \(Paths.config.checkSubset) re-downloaded monthly" } ?? "\(Paths.config.checkSubset) of the backup re-downloaded monthly",
                                 symbol: "checkmark.shield")
                    }
                }
                HealthCalendar()
                StorageSummary(showDetails: true)
                recentActivity
            }
            .padding(24)
            .frame(maxWidth: 900, alignment: .leading)
        }
        .navigationTitle("Overview")
    }

    private var statusCard: some View {
        let recovery = Format.recovery(snapshot: model.localSnapshot, saved: model.lastSavedBackup, lastSuccess: model.lastSuccess,
                                       loadedAt: model.repositoryLoadedAt, failed: model.repoError != nil)
        return GroupBox {
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 14) {
                    StatusCloud(health: model.health, height: 44)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(model.health.title).font(.title2.weight(.semibold))
                        Text(statusDetail).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button { legend.toggle() } label: { Label("Icon guide", systemImage: "questionmark.circle").labelStyle(.iconOnly) }
                        .popover(isPresented: $legend) { IconLegend(current: model.health).padding().frame(width: 410) }
                }
                VStack(alignment: .leading, spacing: 3) {
                    Text(recovery.capture).font(.callout.weight(.medium)).textSelection(.enabled)
                    Text(recovery.refresh).font(.caption).foregroundStyle(.secondary)
                }
                .monospacedDigit()
                HStack {
                    Button(model.startingBackup ? "Starting…" : "Back Up Now") { Task { await model.backUpNow() } }
                        .disabled(model.isBackingUp || model.startingBackup || model.recoveryRunning)
                    Button("Restore Files…") { model.requestedSection = .restore }
                    if model.attention != nil { Button("Review issue") { model.requestedSection = model.attentionSection } }
                }
                if model.isBackingUp {
                    RunningProgress(showFileSizes: true, showPhaseTitle: model.attention != nil)
                }
            }
            .padding(8)
        }
    }

    private var statusDetail: String {
        if let attention = model.attention { return attention }
        if let phase = model.currentPhase { return phase.phase.label }
        let watchdog = TimeInterval(Paths.config.watchdogHours) * 3600
        return switch model.health {
        case .running: "Backup in progress for \(Paths.config.place)."
        case .healthy: "Selected folders are backed up to \(Paths.config.place)."
        case .warning: model.lastBackupRun?.onlyVanishedFiles == true
            ? "The last backup was saved, but some files vanished while being read (deleted or moved mid-backup)."
            : "The last backup was saved, but some files couldn't be read."
        case .late: "No successful backup in over \(BackupModel.span(BackupModel.lateAfter(interval: Paths.jobInterval))). The next one should catch up."
        case .failing: model.lastBackupRun?.outcome == .fail
            ? "The last backup failed: \(model.lastBackupRun?.summary ?? "")"
            : "No successful backup in over \(BackupModel.span(BackupModel.failingAfter(interval: Paths.jobInterval, watchdog: watchdog)))."
        case .unknown: "The backup job hasn't written any results yet."
        }
    }

    private var recentActivity: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack { Text("Recent activity").font(.headline); Spacer(); Button("View all") { model.activityDay = nil; model.requestedSection = .activity }.buttonStyle(.link) }
            if model.runs.isEmpty && !model.isBackingUp {
                Text("No runs recorded yet.").foregroundStyle(.secondary)
            } else {
                VStack(spacing: 0) {
                    if model.isBackingUp {
                        HStack(spacing: 10) {
                            Image(systemName: "arrow.triangle.2.circlepath").foregroundStyle(.blue)
                                .symbolEffect(.rotate, isActive: true)
                            VStack(alignment: .leading, spacing: 2) {
                                if let marker = model.currentPhase {
                                    Text(marker.phase.label).font(.callout.weight(.medium))
                                    PhaseTiming(marker: marker, capture: model.lastSavedBackup?.date ?? model.lastSuccess)
                                } else {
                                    Text("Backup · In progress").font(.callout.weight(.medium))
                                    Text((model.runStartedAt ?? model.lastStart).map { "Started \(Format.clock($0))" } ?? "Started recently")
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                            }
                            Spacer()
                        }
                        .padding(.vertical, 6)
                        if !model.runs.isEmpty { Divider() }
                    }
                    ForEach(Array(model.runs.filter { !$0.isBookkeeping }.prefix(6).enumerated()), id: \.element.id) { index, run in
                        if index > 0 { Divider() }
                        RunRow(run: run).padding(.vertical, 6)
                    }
                }
                .padding(.horizontal, 12)
                .cardBackground(cornerRadius: 8)
            }
        }
    }

    private static func day(_ value: String) -> String {
        let parser = DateFormatter(); parser.dateFormat = "yyyy-MM-dd"
        guard let date = parser.date(from: value) else { return value }
        return Calendar.current.isDateInToday(date) ? "Today" : date.formatted(date: .abbreviated, time: .omitted)
    }

    private static func month(_ value: String) -> String {
        let parser = DateFormatter(); parser.dateFormat = "yyyy-MM"
        guard let date = parser.date(from: value) else { return value }
        return date.formatted(.dateTime.month(.wide).year())
    }
}

struct StatCard: View {
    let title: String
    let value: String
    let detail: String
    let symbol: String

    var body: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 6) {
                Label(title, systemImage: symbol).font(.subheadline).foregroundStyle(.secondary)
                Text(value.capitalizedFirst).font(.title3.weight(.semibold)).monospacedDigit()
                Text(detail).font(.caption).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .padding(4)
        }
    }
}

/// One run, used by Overview and Activity.
struct RunRow: View {
    let run: RunRecord
    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: run.shownOutcome.symbol).foregroundStyle(run.shownOutcome.tint)
            VStack(alignment: .leading, spacing: 2) {
                Text("\(run.kind.rawValue) · \(run.shownOutcome.label)").font(.callout.weight(.medium))
                Text(run.summary).font(.caption).foregroundStyle(.secondary).lineLimit(2)
            }
            Spacer()
            VStack(alignment: .trailing, spacing: 2) {
                Text(Format.clock(run.date)).font(.caption).monospacedDigit()
                if let duration = run.duration {
                    Text(Format.duration(duration)).font(.caption2).foregroundStyle(.secondary)
                }
            }
        }
    }
}

/// Explains the menu bar icon, using the real icon images, with the current state highlighted.
private struct IconLegend: View {
    let current: BackupModel.Health

    private var entries: [(BackupModel.Health, String, String)] {
        let late = BackupModel.lateAfter(interval: Paths.jobInterval)
        let failing = BackupModel.failingAfter(interval: Paths.jobInterval, watchdog: TimeInterval(Paths.config.watchdogHours) * 3600)
        return [
        (.healthy, "Plain cloud", "Healthy: the last backup succeeded within \(BackupModel.span(late))."),
        (.running, "Blue dot", "A backup is running right now."),
        (.warning, "Orange triangle", "A backup was incomplete, a job is unavailable or a repository check needs attention."),
        (.late, "Yellow clock", "Late: the last successful backup was \(BackupModel.span(late)) to \(BackupModel.span(failing)) ago."),
        (.failing, "Red cross", "A backup, integrity check or restore test failed, or no backup succeeded in over \(BackupModel.span(failing))."),
        (.unknown, "Gray ring", "No backups recorded yet."),
        ]
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Menu bar icon").font(.headline)
            VStack(spacing: 0) {
                ForEach(Array(entries.enumerated()), id: \.offset) { index, entry in
                    if index > 0 { Divider() }
                    HStack(spacing: 12) {
                        Image(nsImage: MenuBarIcon.image(for: entry.0))
                            .renderingMode(entry.0 == .healthy ? .template : .original)
                            .foregroundStyle(.primary)
                            .frame(width: 24)
                        Text(entry.1).font(.callout.weight(.medium)).frame(width: 104, alignment: .leading)
                        Text(entry.2).font(.callout).foregroundStyle(.secondary)
                        Spacer()
                        if entry.0 == current {
                            Text("Now").font(.caption.weight(.semibold))
                                .padding(.horizontal, 8).padding(.vertical, 2)
                                .background(.tint.opacity(0.15), in: .capsule)
                                .foregroundStyle(.tint)
                        }
                    }
                    .padding(.vertical, 7)
                }
            }
            .padding(.horizontal, 12)
            .cardBackground(cornerRadius: 8)
        }
    }
}
