import SwiftUI

struct CoverageCheck: View {
    @Environment(BackupModel.self) private var model
    let snapshot: Snapshot?
    let evidence: CoverageEvidence
    let checked: (String, Bool) -> Void
    @State private var note = ""
    @State private var found: SnapshotNode?
    @State private var request = UUID()

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Button("Check in Snapshot…") {
                    let panel = NSOpenPanel()
                    panel.canChooseDirectories = true
                    if panel.runModal() == .OK, let url = panel.url { check(url) }
                }
                Text("Or drop a file or folder here").foregroundStyle(.secondary)
                Spacer()
            }
            if !note.isEmpty { Text(note).textSelection(.enabled) }
            if let found, let snapshot {
                HStack {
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
                }
            }
        }.padding(6).contentShape(Rectangle())
        .onDisappear { request = UUID() }
        .dropDestination(for: URL.self) { urls, _ in
            guard let url = urls.first, url.isFileURL else { return false }
            check(url)
            return true
        }
    }

    private func check(_ url: URL) {
        let path = ExcludeRules.highlightKey(url.standardizedFileURL.path(percentEncoded: false))
        let id = UUID()
        request = id
        found = nil
        let name = url.lastPathComponent
        guard let snapshot else {
            note = "\(name) · Excluded or unverified. No confirmed snapshot for this Mac."
            return
        }
        note = "Checking " + name + "…"
        Task {
            do {
                let listing = try await Restic.list(snapshot, directory: (path as NSString).deletingLastPathComponent)
                guard request == id, model.repoError == nil, model.localSnapshot?.id == snapshot.id else { return }
                found = listing.children.first { ExcludeRules.highlightKey($0.path) == path }
                let present = found != nil
                let status = evidence.check(url, confirmed: present)
                let presence = present ? "Present in" : "No match in"
                let detail = status.detail.map { " · " + $0 } ?? ""
                note = "\(name) · \(status.coverage.tag ?? "Excluded or unverified")\(detail) · \(presence) snapshot \(snapshot.shortID)."
                checked(path, present)
            } catch {
                if request == id { note = "\(name) · Excluded or unverified. " + error.localizedDescription }
            }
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
