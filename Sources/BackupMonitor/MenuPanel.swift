import SwiftUI

/// The panel that drops down from the menu bar icon.
struct MenuPanel: View {
    var onDismiss: () -> Void = {}
    var availableHeight: CGFloat = .infinity
    @State private var detailsExpanded = false
    @State private var statusHeight: CGFloat?
    @State private var footerHeight: CGFloat = 96
    @Environment(BackupModel.self) private var model
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        if Paths.config.found { status } else { setUp }
    }

    private func openMainWindow() {
        MainWindowPresence.willOpen()
        openWindow(id: MainWindowPresence.id)
        NSApp.activate()
        onDismiss()
    }

    /// Before setup there is nothing to report, only the way in.
    private var setUp: some View {
        SetupPrompt {
            model.setupActive = true
            openMainWindow()
        }
        .disabled(model.settingsBusy)
    }

    // Keep actions outside the scrolling region. The controller pins the panel to
    // the clicked screen, which may have less room than the main display.
    private var status: some View {
        let inset: CGFloat = 16
        let maxStatusHeight = max(1, availableHeight - footerHeight - 2 * inset)
        return VStack(spacing: 0) {
            if let statusHeight, statusHeight > maxStatusHeight {
                ScrollView {
                    statusContent
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .onGeometryChange(for: CGFloat.self) { ceil($0.size.height) } action: { self.statusHeight = $0 }
                }
                .scrollBounceBehavior(.basedOnSize)
                .frame(height: maxStatusHeight)
            } else {
                statusContent
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .onGeometryChange(for: CGFloat.self) { ceil($0.size.height) } action: { self.statusHeight = $0 }
            }
            VStack(spacing: 14) {
                Divider()
                actions
            }
            .padding(.top, 14)
            .fixedSize(horizontal: false, vertical: true)
            .onGeometryChange(for: CGFloat.self) { ceil($0.size.height) } action: { footerHeight = $0 }
        }
        .padding(inset)
        .frame(width: 368)
    }

    private var statusContent: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                StatusCloud(health: model.health, height: 29).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text(model.health.title).font(.title3.weight(.semibold))
                    Text(Paths.config.destination)
                        .font(.callout).foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.middle).help(Paths.config.destination)
                }
            }
            if model.isBackingUp {
                RunningProgress()
                    .padding(12)
                    .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 10))
            }
            if let job = model.restoreJob, job.phase == .restoring { RestoreProgressRow(job: job) }
            if let message = model.attention ?? model.issues.first?.summary {
                attentionBanner(message)
                    .onDisappear { detailsExpanded = false }
                    .onChange(of: message) { detailsExpanded = false }
            }
            Divider()
            facts
        }
    }

    private func attentionBanner(_ message: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Label(Format.attentionSummary(message), systemImage: "exclamationmark.triangle")
                .lineLimit(3).fixedSize(horizontal: false, vertical: true)
            HStack {
                Button("Open \(model.attentionSection.rawValue)") {
                    if model.attentionSection == .activity { model.activityDay = nil }
                    model.requestedSection = model.attentionSection
                    openMainWindow()
                }
                Spacer()
                Button(detailsExpanded ? "Hide details" : "Show details") { detailsExpanded.toggle() }
            }
            .buttonStyle(.link)
            if detailsExpanded {
                ScrollView {
                    Text(verbatim: message)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(8)
                }
                .frame(height: 88)
                .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 6))
            }
        }
        .font(.callout)
    }

    private var nextBackup: String {
        if model.schedulePending { return "Update pending" }
        if model.isBackingUp {
            let interval = BackupConfig.intervalLength(Paths.config.backupIntervalMinutes)
            return "\(interval.capitalizedFirst) after this run"
        }
        guard let next = model.nextRun else { return model.backupJob.loaded ? "Pending" : "Unavailable" }
        return next <= .now ? "Due now" : Format.relative(next)
    }

    private var facts: some View {
        VStack(spacing: 10) {
            FactRow(icon: "clock", label: model.lastSavedIncomplete ? "Last success" : "Last backup", value: model.lastSuccess.map {
                "\(Format.clock($0)) · \(Format.relative($0).lowercased())"
            } ?? "Never")
            if let saved = model.lastSavedBackup {
                FactRow(icon: "arrow.up.circle", label: model.lastSavedIncomplete ? "Partial upload" : "Last upload", value: saved.menuUpload)
                    .help("Compressed data added to the repository by the last saved backup.")
            }
            FactRow(icon: "calendar", label: "Next backup", value: nextBackup)
            FactRow(icon: "checkmark.shield", label: "Restore test", value: model.lastTest.map {
                "\($0.shownOutcome.label) · \(Format.relative($0.date).lowercased())"
            } ?? "Not yet")
        }
    }

    private var actions: some View {
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                if model.isBackingUp {
                    Button {
                        model.activityDay = nil
                        model.requestedSection = .activity
                        openMainWindow()
                    } label: {
                        Label("View Activity", systemImage: "waveform.path.ecg")
                    }
                } else {
                    Button {
                        Task { await model.backUpNow() }
                    } label: {
                        Label(model.startingBackup ? "Starting…" : "Back Up Now", systemImage: "arrow.clockwise.circle")
                    }
                    .disabled(model.startingBackup || model.recoveryRunning || model.setupActive)
                }
                Button {
                    model.requestedSection = .restore
                    openMainWindow()
                } label: {
                    Label("Restore Files…", systemImage: "clock.arrow.circlepath")
                }
                .help("Browse a snapshot and restore files from it")
            }
            .buttonStyle(MenuPanelSecondaryButtonStyle())
            Button {
                openMainWindow()
            } label: {
                HStack(spacing: 7) {
                    PilotMark().fill(style: FillStyle(eoFill: true))
                        .frame(width: 22, height: 15).accessibilityHidden(true)
                    Text("Open Restic Pilot")
                }
                .frame(maxWidth: .infinity)
            }
            .keyboardShortcut("o")
            .controlSize(.large)
            .buttonStyle(.borderedProminent)
        }
    }
}

/// Keep the controls distinct from the vibrant backdrop even while the app is inactive.
private struct MenuPanelSecondaryButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.colorScheme) private var colorScheme
    @State private var hovering = false

    func makeBody(configuration: Configuration) -> some View {
        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        let pressed = isEnabled && configuration.isPressed
        let highlighted = isEnabled && hovering && !pressed
        let surface = colorScheme == .dark ? Color(white: highlighted ? 0.36 : 0.28) : Color.white
        let border = highlighted ? Color.primary.opacity(0.26) : Color(nsColor: .separatorColor)
        return configuration.label
            .foregroundStyle(.primary)
            .padding(.horizontal, 10)
            .frame(maxWidth: .infinity, minHeight: 32)
            .background {
                shape.fill(surface.opacity(highlighted ? 1 : 0.92))
                    .shadow(color: .black.opacity(pressed ? 0 : 0.10), radius: 1, y: 1)
                if pressed { shape.fill(.black.opacity(0.12)) }
                shape.strokeBorder(border, lineWidth: 1)
            }
            .contentShape(shape)
            .opacity(isEnabled ? 1 : 0.45)
            .onHover { hovering = $0 }
    }
}

/// Monochrome version of the Restic Pilot cloud with a compass needle cutout.
/// Inherits the button foreground so the mark stays legible on any accent color.
private struct PilotMark: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: 25, y: 76))
        path.addCurve(to: CGPoint(x: 21, y: 27), control1: CGPoint(x: -6, y: 76), control2: CGPoint(x: -9, y: 32))
        path.addCurve(to: CGPoint(x: 93, y: 29), control1: CGPoint(x: 31, y: -10), control2: CGPoint(x: 84, y: -9))
        path.addCurve(to: CGPoint(x: 90, y: 76), control1: CGPoint(x: 122, y: 33), control2: CGPoint(x: 120, y: 76))
        path.closeSubpath()
        path.move(to: CGPoint(x: 57, y: 12))
        path.addLine(to: CGPoint(x: 80, y: 62))
        path.addLine(to: CGPoint(x: 57, y: 50))
        path.addLine(to: CGPoint(x: 34, y: 62))
        path.closeSubpath()
        return path.applying(CGAffineTransform(translationX: rect.minX, y: rect.minY)
            .scaledBy(x: rect.width / 114, y: rect.height / 76))
    }
}

/// A restore running in the window, shown here so it is visible from the menu bar.
private struct RestoreProgressRow: View {
    let job: RestoreJob
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Label("Restoring \(job.title)", systemImage: "clock.arrow.circlepath").font(.callout.weight(.semibold))
            ProgressView(value: job.progress?.percentDone ?? 0)
            Text("\(Int((job.progress?.percentDone ?? 0) * 100))% · \(Format.bytes(job.progress?.bytesRestored ?? 0)) of \(Format.bytes(job.progress?.totalBytes ?? job.bytes))")
                .font(.caption).monospacedDigit().foregroundStyle(.secondary)
        }
    }
}

private struct FactRow: View {
    let icon: String
    let label: String
    let value: String

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: icon).frame(width: 16).foregroundStyle(.secondary).accessibilityHidden(true)
            Text(label).foregroundStyle(.secondary).fixedSize()
            Spacer(minLength: 0)
            Text(value).monospacedDigit().multilineTextAlignment(.trailing)
                .fixedSize(horizontal: false, vertical: true)
        }
        .font(.callout)
        .accessibilityElement(children: .combine)
    }
}

/// Shown while a backup runs: live progress when the backup script reports it, otherwise an
/// indeterminate bar (runs started before progress reporting existed write no progress file).
struct RunningProgress: View {
    var showFileSizes = false
    var showPhaseTitle = true
    @Environment(BackupModel.self) private var model

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let marker = model.currentPhase {
                if showPhaseTitle { Text(marker.phase.label).font(.callout.weight(.semibold)) }
                PhaseTiming(marker: marker, capture: model.lastSavedBackup?.date ?? model.lastSuccess)
            }
            if let progress = model.progress {
                ProgressSummary(progress: progress, showFileSizes: showFileSizes, showElapsed: model.currentPhase == nil)
            } else {
                ProgressView().progressViewStyle(.linear)
                if model.currentPhase == nil {
                    Text(model.runStartedAt.map { "Started \(Format.clock($0)). Waiting for progress…" } ?? "Waiting for backup status…")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }
}

struct PhaseTiming: View {
    let marker: CurrentPhase
    let capture: Date?

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { tick in
            Text("\(Format.duration(marker.elapsed(at: tick.date))) elapsed · \(capture.map { "Last capture \(Format.clock($0))" } ?? "No capture yet")")
                .font(.caption).monospacedDigit().foregroundStyle(.secondary)
        }
    }
}

/// The bar and percentage always refer to file count, even in the detailed view.
struct ProgressSummary: View {
    let progress: LiveProgress
    var showFileSizes = false
    var showElapsed = true

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                Text("Files checked").fontWeight(.semibold)
                Spacer()
                if let percent = progress.filePercent {
                    Text(percent).fontWeight(.semibold).foregroundStyle(.tint)
                }
            }
            .accessibilityElement(children: .combine)
            if let fraction = progress.fileFraction {
                ProgressView(value: fraction).accessibilityLabel("Files checked")
            } else {
                ProgressView().progressViewStyle(.linear).accessibilityLabel("Counting files")
            }
            HStack {
                Text(progress.fileCount)
                Spacer()
                if showElapsed, let elapsed = progress.secondsElapsed, elapsed > 0 {
                    Text("\(Format.duration(TimeInterval(elapsed))) elapsed").foregroundStyle(.secondary)
                }
            }
            if showFileSizes, progress.bytesDone != nil {
                Text("Logical file size: \(progress.processedSize). Includes unchanged files and the full capacity of sparse disks.")
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Text("Upload size appears when this backup finishes.")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if let file = progress.currentFiles?.first, !file.isEmpty {
                Label(URL(filePath: file).lastPathComponent, systemImage: "doc")
                    .foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            }
        }
        .font(.callout).monospacedDigit()
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// The menu bar panel before setup.
struct SetupPrompt: View {
    var start: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                StatusCloud(health: .unknown, height: 30)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Restic Pilot is not set up").font(.headline)
                    Text("Nothing is being backed up yet.").font(.subheadline).foregroundStyle(.secondary)
                }
            }
            Text("Setup connects to your storage, picks what to back up and starts the first backup. It takes about five minutes.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Button(action: start) {
                Text("Set Up Restic Pilot…").frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
        }
        .padding(16)
        .frame(width: 368)
    }
}
