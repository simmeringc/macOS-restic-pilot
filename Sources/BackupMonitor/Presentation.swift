import SwiftUI

extension BackupModel.Health {
    var title: String {
        switch self {
        case .healthy: "Backups are up to date"
        case .running: "Backing up…"
        case .warning: "Backup needs attention"
        case .late: "Backup is late"
        case .failing: "Backups need attention"
        case .unknown: "No backups recorded yet"
        }
    }

    /// One SF Symbol per state, with its own shape so no two states rely on color alone.
    var symbol: String {
        switch self {
        case .healthy: "checkmark.icloud"
        case .running: "arrow.clockwise.icloud"
        case .warning: "exclamationmark.icloud"
        case .late: "clock.badge.exclamationmark"
        case .failing: "xmark.icloud"
        case .unknown: "icloud.slash"
        }
    }

    var tint: Color {
        switch self {
        case .healthy: .green
        case .running: .blue
        case .warning: .orange
        case .late: .yellow
        case .failing: .red
        case .unknown: .secondary
        }
    }
}

extension RunRecord.Outcome {
    var tint: Color {
        switch self {
        case .ok: .green
        case .fail: .red
        case .skip: .secondary
        case .warn: .orange
        case .start: .blue
        case .alert: .purple
        case .info: .secondary
        }
    }

    var symbol: String {
        switch self {
        case .ok: "checkmark.circle.fill"
        case .fail: "xmark.octagon.fill"
        case .skip: "forward.circle"
        case .warn: "exclamationmark.triangle.fill"
        case .start: "play.circle"
        case .alert: "bell.badge.fill"
        case .info: "info.circle"
        }
    }

    var label: String {
        switch self {
        case .ok: "Succeeded"
        case .fail: "Failed"
        case .skip: "Skipped"
        case .warn: "Warning"
        case .start: "Started"
        case .alert: "Alert sent"
        case .info: "Info"
        }
    }
}

extension RunRecord {
    var menuUpload: String {
        guard let uploadedBytes else { return "Unknown" }
        if roundedToMB { return uploadedBytes == 0 ? "Under 1 MB" : "About \(Format.bytes(uploadedBytes))" }
        return uploadedBytes == 0 ? "Nothing new" : Format.bytes(uploadedBytes)
    }
}

enum Format {
    static func attentionSummary(_ message: String) -> String {
        let prefix = message.prefix(120)
        let compact = prefix.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return compact + (prefix.endIndex == message.endIndex ? "" : "…")
    }

    static func nextBackup(pending: Bool, running: Bool, loaded: Bool, next: Date?,
                           interval: String, now: Date) -> (value: String, detail: String) {
        if pending { return ("Update pending", "Open Schedule to apply the new interval.") }
        if running { return ("After this one", "\(interval.capitalizedFirst) after this run finishes") }
        guard let next else {
            return loaded ? ("Pending", "Runs after the first backup finishes.")
                          : ("Unavailable", "Backup schedule is not loaded. Check Schedule.")
        }
        return (next <= now ? "Due now" : relative(next, now: now),
                "\(clock(next)) · \(interval) after the last run finished")
    }

    static func recovery(snapshot: Snapshot?, saved: RunRecord?, lastSuccess: Date?,
                         loadedAt: Date?, failed: Bool) -> (capture: String, refresh: String) {
        let id = snapshot?.shortID ?? saved?.snapshot
        let partial = id != nil && id == saved?.snapshot && saved?.outcome == .warn && saved?.onlyVanishedFiles != true
        let name = partial ? "Partial snapshot" : "Snapshot"
        let captured = snapshot?.time ?? (partial ? saved?.date : lastSuccess)
        let capture = id.map { "\(name) \($0)" } ?? "No snapshot ID recorded"
        let refresh = loadedAt.map { "Repository refreshed \(clock($0))" } ?? "Repository not yet refreshed"
        return (capture + (captured.map { " · Captured \(clock($0))" } ?? ""),
                failed ? "Refresh failed · " + (loadedAt.map { "Last confirmed \(clock($0))" } ?? "No confirmed refresh") : refresh)
    }

    static func relative(_ date: Date?, now: Date = .now) -> String {
        guard let date else { return "Never" }
        if abs(date.timeIntervalSince(now)) < 60 { return date > now ? "In under a minute" : "Just now" }
        return Date.AnchoredRelativeFormatStyle(anchor: date, presentation: .named).format(now)
            .replacingOccurrences(of: "in ", with: "In ", options: .anchored)
    }

    static func clock(_ date: Date?) -> String {
        guard let date else { return "—" }
        return date.formatted(date: Calendar.current.isDateInToday(date) ? .omitted : .abbreviated, time: .shortened)
    }

    static func bytes(_ value: Int64?) -> String {
        guard let value else { return "—" }
        return ByteCountFormatter.string(fromByteCount: value, countStyle: .file)
    }

    static func duration(_ seconds: TimeInterval?) -> String {
        guard let seconds else { return "—" }
        let formatter = DateComponentsFormatter()
        formatter.allowedUnits = seconds >= 3600 ? [.hour, .minute] : [.minute, .second]
        formatter.unitsStyle = .abbreviated
        return formatter.string(from: seconds) ?? "—"
    }
}

// Both layers use the same 18 × 18 canvas as MenuBarCloud.pdf.
private func statusCloudTransform(in rect: CGRect) -> CGAffineTransform {
    let side = min(rect.width, rect.height)
    return CGAffineTransform(translationX: rect.midX - side / 2, y: rect.midY - side / 2)
        .scaledBy(x: side / 18, y: side / 18)
}

struct StatusCloudShape: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: 4.148, y: 15.043))
        path.addCurve(to: CGPoint(x: 0.406, y: 11.547), control1: CGPoint(x: 2.176, y: 15.043), control2: CGPoint(x: 0.539, y: 13.516))
        path.addCurve(to: CGPoint(x: 3.648, y: 7.586), control1: CGPoint(x: 0.277, y: 9.582), control2: CGPoint(x: 1.691, y: 7.848))
        path.addCurve(to: CGPoint(x: 8.02, y: 2.953), control1: CGPoint(x: 3.805, y: 5.191), control2: CGPoint(x: 5.641, y: 3.246))
        path.addCurve(to: CGPoint(x: 13.387, y: 6.387), control1: CGPoint(x: 10.402, y: 2.66), control2: CGPoint(x: 12.652, y: 4.102))
        path.addCurve(to: CGPoint(x: 17.676, y: 10.758), control1: CGPoint(x: 15.777, y: 6.41), control2: CGPoint(x: 17.699, y: 8.367))
        path.addCurve(to: CGPoint(x: 13.305, y: 15.043), control1: CGPoint(x: 17.652, y: 13.148), control2: CGPoint(x: 15.695, y: 15.066))
        path.closeSubpath()
        return path.applying(statusCloudTransform(in: rect))
    }
}

struct StatusCloudArrowShape: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: 8.727, y: 6.301))
        path.addLine(to: CGPoint(x: 5.73, y: 9.465))
        path.addLine(to: CGPoint(x: 7.727, y: 9.465))
        path.addLine(to: CGPoint(x: 7.727, y: 12.547))
        path.addLine(to: CGPoint(x: 9.723, y: 12.547))
        path.addLine(to: CGPoint(x: 9.723, y: 9.465))
        path.addLine(to: CGPoint(x: 11.719, y: 9.465))
        path.closeSubpath()
        return path.applying(statusCloudTransform(in: rect))
    }
}

/// The cloud glyph tinted by health, for the panel header and the Overview.
struct StatusCloud: View {
    let health: BackupModel.Health
    let height: CGFloat
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Group {
            if health == .running && !reduceMotion {
                cloud.phaseAnimator([false, true]) { content, pulsing in
                    content.scaleEffect(pulsing ? 0.92 : 1)
                } animation: { _ in .easeInOut(duration: 0.9) }
            } else {
                cloud
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(health.title)
    }

    private var cloud: some View {
        ZStack {
            StatusCloudShape().fill(health.tint)
            StatusCloudArrowShape().fill(.white)
        }
        .frame(width: height, height: height)
    }
}

/// Cards stand out from the window the way System Settings rows do: the control background
/// (white in light mode) with a hairline border, instead of a translucent gray box on gray.
struct CardBackground: ViewModifier {
    var cornerRadius: CGFloat = 10
    func body(content: Content) -> some View {
        content
            .background(Color(nsColor: .controlBackgroundColor), in: .rect(cornerRadius: cornerRadius))
            .overlay(RoundedRectangle(cornerRadius: cornerRadius).strokeBorder(Color(nsColor: .separatorColor)))
    }
}

extension View {
    func cardBackground(cornerRadius: CGFloat = 10) -> some View { modifier(CardBackground(cornerRadius: cornerRadius)) }
}

/// Every GroupBox in the window draws as a card.
struct CardGroupBoxStyle: GroupBoxStyle {
    func makeBody(configuration: Configuration) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            configuration.label
            configuration.content
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .cardBackground()
    }
}

extension String {
    /// "every hour" as "Every hour".
    var capitalizedFirst: String { prefix(1).uppercased() + dropFirst() }
}
