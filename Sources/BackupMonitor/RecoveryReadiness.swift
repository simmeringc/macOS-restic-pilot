import SwiftUI

struct CoverageCheck: View {
    @Environment(BackupModel.self) private var model
    let compact: Bool
    let snapshot: Snapshot?
    let evidence: CoverageEvidence
    struct Request: Identifiable {
        let id = UUID()
        let url: URL
    }

    @Binding var request: Request?
    let checked: (String, Bool) -> Void
    @State private var isTargeted = false
    @State private var status: CoverageEvidence.Assessment?
    @State private var found: SnapshotNode?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Image(systemName: "folder.badge.questionmark")
                    .font(.title2).foregroundStyle(isTargeted ? Color.accentColor : .secondary)
                if !compact {
                    Text("Check a file or folder in the latest snapshot — drop here or choose").lineLimit(3)
                } else {
                    Text("Drop here").font(.caption)
                }
                Spacer(minLength: 0)
                Button("Choose File…") {
                    let panel = NSOpenPanel()
                    panel.canChooseDirectories = true
                    if panel.runModal() == .OK, let url = panel.url { start(url) }
                }.controlSize(.small).fixedSize()
            }
            if let request {
                Divider()
                let layout = compact ? AnyLayout(VStackLayout(alignment: .leading, spacing: 3)) : AnyLayout(HStackLayout())
                layout {
                    Text(request.url.lastPathComponent).lineLimit(1).truncationMode(.middle)
                        .help(request.url.path).textSelection(.enabled)
                    if !compact { Spacer(minLength: 0) }
                    if let status {
                        CoverageBadge(state: status.coverage, detail: status.detail)
                    } else {
                        ProgressView().controlSize(.small)
                        Text("Checking…")
                    }
                }
                if let detail = status?.detail {
                    Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                        .help(detail).textSelection(.enabled)
                }
                if let found, let snapshot {
                    layout {
                        Button("Reveal in Latest Snapshot") {
                            model.usePrimary()
                            model.revealPath = found.path
                            model.requestedSection = .restore
                        }
                        Button("Restore…") {
                            model.usePrimary()
                            model.restoreJob = RestoreJob(snapshot: snapshot, directory: (found.path as NSString).deletingLastPathComponent, items: [found])
                            model.requestedSection = .restore
                        }
                        .disabled(model.restoreJob != nil)
                    }.controlSize(.small)
                }
            }
        }
        .padding(9)
        .background(isTargeted ? Color.accentColor.opacity(0.1) : Color(nsColor: .controlBackgroundColor),
                    in: .rect(cornerRadius: 9))
        .overlay {
            RoundedRectangle(cornerRadius: 9)
                .strokeBorder(isTargeted ? Color.accentColor : Color.secondary.opacity(0.5),
                              style: StrokeStyle(lineWidth: 1, dash: [5, 3]))
                .allowsHitTesting(false)
        }
        .contentShape(Rectangle())
        .dropDestination(for: URL.self) { urls, _ in
            guard let url = urls.first, url.isFileURL else { return false }
            start(url)
            return true
        } isTargeted: { isTargeted = $0 }
        .task(id: request?.id) {
            if let request { await check(request) }
        }
    }

    private func start(_ url: URL) {
        request = Request(url: url)
    }

    private func check(_ input: Request) async {
        status = nil
        found = nil
        guard let snapshot else {
            status = .init(.unverified, "No confirmed snapshot for this Mac.")
            return
        }
        let path = ExcludeRules.highlightKey(input.url.standardizedFileURL.path(percentEncoded: false))
        do {
            let listing = try await Restic.list(snapshot, directory: (path as NSString).deletingLastPathComponent)
            guard !Task.isCancelled, request?.id == input.id, model.repoError == nil,
                  model.localSnapshot?.id == snapshot.id else { return }
            found = listing.children.first { ExcludeRules.highlightKey($0.path) == path }
            let assessment = evidence.check(input.url, confirmed: found != nil)
            let presence = found == nil ? "No match in" : "Present in"
            let scope = found?.isDirectory == true ? " Only the folder itself was checked." : ""
            let detail = assessment.detail.map { " · " + $0 } ?? ""
            status = .init(assessment.coverage, "\(presence) snapshot \(snapshot.shortID).\(scope)\(detail)")
            checked(path, found != nil)
        } catch {
            guard !Task.isCancelled, request?.id == input.id else { return }
            status = .init(.unverified, error.localizedDescription)
        }
    }
}

struct RecoveryReadiness: View {
    @Environment(BackupModel.self) private var model
    @State private var confirm = false
    @State private var speed = 100.0
    @State private var choices = Set<String>()
    private let key = "recovery-" + Paths.config.scope
    private let checks = ["Repository location recorded offline", "Independent password copy tested", "Storage account recovery confirmed", "Recovery instructions saved offline"]

    var body: some View {
        Section("Recovery readiness") {
            LabeledContent("Integrity check", value: result(model.lastCheck))
            LabeledContent("Restore test", value: result(model.lastTest))
            Button(model.recoveryRunning ? "Testing…" : "Run Recovery Test…") { confirm = true }
                .disabled(model.recoveryRunning || model.isBackingUp || model.restoreJob != nil)
                .confirmationDialog("Restore a random sample to a temporary folder, compare it and remove the temporary files? Downloads may incur charges.", isPresented: $confirm, titleVisibility: .visible) {
                    Button("Run Test") { Task { await model.testRecovery() } }
                }
            if let message = model.recoveryMessage { Text(message).textSelection(.enabled) }
            Text("To test one file, select it in Restore and choose Compare with Local File.").foregroundStyle(.secondary)
            if let size = model.localSnapshot?.summary?.totalBytesProcessed {
                Slider(value: $speed, in: 10...1000, step: 10) { Text("Download speed · \(Int(speed)) Mbps") }
                LabeledContent("Estimated full download", value: Format.duration(Double(size) * 8 / speed / 1e6))
                Text("Based on file size and constant throughput. Actual transfer and disk times vary.").font(.caption)
            }
            DisclosureGroup("Offline checklist · \(choices.count) of \(checks.count)") {
                ForEach(checks, id: \.self) { item in
                    Toggle(item, isOn: Binding(get: { choices.contains(item) }, set: { value in
                        if value { choices.insert(item) } else { choices.remove(item) }
                        UserDefaults.standard.set(Array(choices), forKey: key)
                    }))
                }
            }
        }.onAppear { choices = Set(UserDefaults.standard.stringArray(forKey: key) ?? []) }
    }

    private func result(_ run: RunRecord?) -> String {
        guard let run else { return "Not tested" }
        return run.shownOutcome.label + " · " + Format.relative(run.date)
    }
}

extension BackupModel {
    func testRecovery() async {
        guard !recoveryRunning, !isBackingUp, restoreJob == nil else { return }
        recoveryRunning = true
        defer { recoveryRunning = false }
        recoveryMessage = nil
        let scope = Paths.config.scope
        let result = await Shell.run(Paths.binDir.appending(path: "restic-data-restore-test").path, [])
        await refresh()
        guard Paths.config.scope == scope else { return }
        recoveryMessage = switch result.status {
        case 0: "Sample matched the originals."
        case 4: "Restore test incomplete. Check the sample size and folder in verification history."
        default: "Test failed. See verification history or check the installed scripts."
        }
    }
}
