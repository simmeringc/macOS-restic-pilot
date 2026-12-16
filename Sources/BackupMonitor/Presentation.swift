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
    static func relative(_ date: Date?) -> String {
        guard let date else { return "Never" }
        if abs(date.timeIntervalSinceNow) < 60 { return date > .now ? "In under a minute" : "Just now" }
        return date.formatted(.relative(presentation: .named))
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

/// The cloud glyph tinted by health, for the panel header and the Overview.
struct StatusCloud: View {
    let health: BackupModel.Health
    let height: CGFloat

    var body: some View {
        Group {
            if let mask = MenuBarIcon.mask {
                Image(nsImage: mask).resizable().renderingMode(.template).aspectRatio(contentMode: .fit)
            } else {
                Image(systemName: health.symbol).resizable().aspectRatio(contentMode: .fit)
            }
        }
        .frame(height: height)
        .foregroundStyle(health.tint)
        .symbolEffect(.pulse, isActive: health == .running)
        .accessibilityLabel(health.title)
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
