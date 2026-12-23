import SwiftUI

/// Live audit of the protections around the backup, plus the integrity-check history.
struct SecurityView: View {
    @Environment(BackupModel.self) private var model

    private var config: BackupConfig { Paths.config }

    // Paths.config is lock-backed. Observe the model's refresh so edits and marker changes
    // also reach the task while this screen remains open.
    private var fingerprint: String {
        _ = model.refreshedAt
        return Audit.fingerprint(for: config, configDir: Paths.configDir)
    }

    @State private var pendingRefresh = false

    nonisolated static func deletionText(_ item: AuditItem?) -> String {
        guard let item, item.id == "nodelete" else { return "File deletion permission is unverified." }
        switch (item.status, item.evidence) {
        case (.pass, .verified): return "B2 did not grant permission to delete file versions."
        case (.fail, .needsAttention): return "This key can delete file versions."
        default: return "File deletion permission is unverified."
        }
    }

    nonisolated static func verificationLabel(_ run: RunRecord) -> String {
        switch run.outcome {
        case .ok: run.kind == .check ? "Verified" : "Identical"
        case .warn: "Incomplete"
        default: run.outcome.label
        }
    }

    private var passwordPlaces: [KeyRow.Place] {
        [config.passwordFile == nil ? .keychain : .file] + (config.passwordManager.map { [.offline($0)] } ?? [])
    }

    /// The last year of monthly checks: the data check and the restore test.
    private var checks: [RunRecord] { Array(model.runs.filter { $0.kind == .check || $0.kind == .restoreTest }.prefix(24)) }

    var body: some View {
        let current = fingerprint
        let items = Audit.currentItems(model.auditItems, fingerprint: current)
        Form {
            RecoveryReadiness().id(config.scope)
            RecoveryDrillSection(config: config).id(config.scope)
            Section {
                KeyRow(name: "Backup password", technical: "restic repository password",
                       purpose: "Encrypts your backups and unlocks them for a restore.",
                       places: passwordPlaces)
                if config.isBackblaze {
                    KeyRow(name: "Backup key", technical: config.b2KeyName.map { "B2 key \($0)" } ?? "B2 application key",
                           purpose: Self.deletionText(items.first { $0.id == "nodelete" }), places: [.keychain])
                    KeyRow(name: "Master key", technical: "B2 master application key",
                           purpose: "Manages your account and creates keys. Keep it off this Mac.",
                           places: config.passwordManager.map { [.offline($0)] } ?? [])
                } else if config.needsStorageKey {
                    KeyRow(name: "Storage key", technical: "S3 credentials",
                           purpose: "Check access and deletion permissions with your storage provider.", places: [.keychain])
                } else {
                    KeyRow(name: "Storage access", technical: config.place,
                           purpose: "macOS Restic Pilot uses no separate storage key for this destination.", places: [])
                }
            } header: {
                Text("Keys")
            } footer: {
                Text("Locations come from settings. Keep an independent copy of your password and storage access details off this Mac.")
                    .font(.caption).foregroundStyle(.secondary)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Section {
                if items.isEmpty {
                    HStack { ProgressView().controlSize(.small); Text("Checking…").foregroundStyle(.secondary) }
                }
                ForEach(items) { item in
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: item.evidence == .selfReported ? "person.fill" : symbol(item.status))
                            .foregroundStyle(item.evidence == .selfReported ? Color.secondary : tint(item.status)).font(.title3)
                        VStack(alignment: .leading, spacing: 2) {
                            HStack {
                                Text(item.title)
                                Spacer()
                                Text(item.evidence.rawValue).font(.caption.weight(.medium))
                                    .padding(.horizontal, 8).padding(.vertical, 3).background(.quaternary, in: Capsule())
                                Text(item.checkedAt.formatted(date: .abbreviated, time: .shortened))
                                    .font(.caption).monospacedDigit().foregroundStyle(.secondary)
                            }
                            Text(item.detail).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                        }
                    }
                    .padding(.vertical, 2)
                }
            } header: {
                Text("Protections")
            } footer: {
                if !items.isEmpty, let date = model.auditedAt {
                    Text("Checked \(Format.relative(date).lowercased()).")
                        .font(.caption).foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            Section("Encryption") {
                LabeledContent("Backup data", value: "Encrypted by restic before upload (AES-256)")
                let vault = items.first { $0.id == "filevault" }
                LabeledContent("FileVault on this Mac", value: vault?.status == .pass ? "On" : vault?.status == .fail ? "Off" : "Unverified")
                LabeledContent("Repository password", value: passwordPlaces.map(\.label).joined(separator: " and "))
            }
            Section {
                if checks.isEmpty {
                    Text("Both run with the first backup of each month.").foregroundStyle(.secondary)
                }
                ForEach(checks) { run in
                    LabeledContent {
                        Label(Self.verificationLabel(run),
                              systemImage: run.outcome.symbol).foregroundStyle(run.outcome.tint)
                    } label: {
                        Text(run.kind == .check ? "Data check" + (run.checkSubset.map { " (\($0))" } ?? "") : "Restore test")
                        Text(run.date.formatted(date: .abbreviated, time: .shortened) + (run.outcome == .ok ? "" : " · \(run.summary)"))
                    }
                }
            } header: {
                Text("Verification history")
            } footer: {
                Text("The monthly check uses a \(config.checkSubset) sample. The restore test compares up to \(config.restoreTestFiles) random files with the originals.")
                    .font(.caption).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .formStyle(.grouped)
        .toolbar {
            ToolbarItem {
                Button {
                    Task { await model.runAudit() }
                } label: {
                    Label("Check Again", systemImage: "arrow.clockwise")
                }
                .disabled(model.auditing)
            }
        }
        .task(id: current) {
            guard !Task.isCancelled, items.isEmpty else { return }
            // A prior configuration's audit may still own the model. Retry once when it ends.
            if model.auditing { pendingRefresh = true }
            else { await model.runAudit() }
        }
        .onChange(of: model.auditing) { _, busy in
            guard !busy, pendingRefresh else { return }
            pendingRefresh = false
            if items.isEmpty { Task { await model.runAudit() } }
        }
        .navigationTitle("Security")
    }

    private func symbol(_ status: AuditItem.Status) -> String {
        switch status {
        case .pass: "checkmark.shield.fill"
        case .warn: "exclamationmark.triangle.fill"
        case .fail: "xmark.shield.fill"
        }
    }

    private func tint(_ status: AuditItem.Status) -> Color {
        switch status {
        case .pass: .green
        case .warn: .orange
        case .fail: .red
        }
    }
}

/// One secret: plain name, what it is technically, what it does, and where it is stored.
private struct KeyRow: View {
    enum Place: Hashable {
        case keychain, file, offline(String)
        var label: String {
            switch self {
            case .keychain: "Keychain (configured)"
            case .file: "File (configured)"
            case .offline(let name): "\(name) (Self-reported)"
            }
        }
        var symbol: String {
            switch self {
            case .keychain, .file: "laptopcomputer"
            case .offline: "lock.shield"
            }
        }
    }

    let name: String
    let technical: String
    let purpose: String
    let places: [Place]

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "key.fill").foregroundStyle(.secondary).frame(width: 18)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(name).font(.body.weight(.medium))
                    Text(technical).font(.caption).foregroundStyle(.tertiary)
                }
                Text(purpose).font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 12)
            VStack(alignment: .trailing, spacing: 4) {
                ForEach(places, id: \.self) { place in
                    Label(place.label, systemImage: place.symbol)
                        .font(.caption)
                        .padding(.horizontal, 8).padding(.vertical, 3)
                        .background(.quaternary.opacity(0.6), in: .capsule)
                }
            }
        }
        .padding(.vertical, 4)
    }
}

private struct RecoveryDrillSection: View {
    @Environment(BackupModel.self) private var model
    let config: BackupConfig
    private let drill = RecoveryDrill()
    @State private var history: [RecoveryDrillRecord] = []
    @State private var selectedFiles: [URL]?
    @State private var confirm = false
    @State private var task: Task<Void, Never>?
    @State private var progress = ""
    @State private var fraction = 0.0
    @State private var message: String?

    private var available: Bool {
        model.localSnapshot != nil && model.restoreScope == config.scope && model.repoError == nil
            && !model.isBackingUp && !model.recoveryRunning && model.restoreJob == nil
    }

    var body: some View {
        Section {
            if let latest = history.first {
                DrillSummary(record: latest)
            } else {
                Text("Unverified · No drill recorded for this Mac and repository.").foregroundStyle(.secondary)
            }
            if let task {
                HStack {
                    VStack(alignment: .leading) {
                        Text(progress).lineLimit(1).truncationMode(.middle)
                        ProgressView(value: fraction == 0 ? nil : fraction)
                            .progressViewStyle(.linear).accessibilityLabel("Drill progress")
                    }
                    Button("Cancel") { task.cancel() }
                }
            } else {
                HStack {
                    Button("Run Sample Drill…") { request(nil) }
                    Button("Choose Files for Drill…") {
                        let panel = NSOpenPanel()
                        panel.canChooseDirectories = false
                        panel.allowsMultipleSelection = true
                        panel.prompt = "Choose Files"
                        panel.message = "Compare these files with temporary copies from the latest snapshot."
                        if panel.runModal() == .OK { request(panel.urls) }
                    }
                }
                .disabled(!available)
                .confirmationDialog("Download files from Backblaze B2? Download charges may apply.",
                                    isPresented: $confirm, titleVisibility: .visible) {
                    Button("Run Drill") { run(selectedFiles) }
                    Button("Cancel", role: .cancel) { selectedFiles = nil }
                }
                if model.localSnapshot == nil || model.repoError != nil {
                    Text("Refresh Snapshots to confirm a backup for this Mac.").foregroundStyle(.secondary)
                }
            }
            if let message { Text(message).textSelection(.enabled) }
            if let latest = history.first {
                if latest.files.isEmpty {
                    Text("No readable sample files found. Choose files to test.").foregroundStyle(.secondary)
                } else {
                    DisclosureGroup("Latest SHA-256 results (\(latest.files.count))") {
                        ForEach(latest.files) { result in DrillFileRow(file: result) }
                    }
                }
                DisclosureGroup("Drill history (\(history.count))") {
                    ForEach(history) { record in
                        DisclosureGroup {
                            ForEach(record.files) { file in DrillFileRow(file: file) }
                        } label: { DrillSummary(record: record) }
                    }
                }
            }
        } header: {
            Text("Disaster Recovery Drill")
        } footer: {
            Text("Restores temporary copies from the latest snapshot and compares SHA-256 hashes with files on this Mac. The copies are deleted after the drill. Only the files tested are verified.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        .onAppear { loadHistory() }
        .onDisappear { task?.cancel() }
    }

    private func loadHistory() {
        do { history = try drill.history(scope: config.scope) }
        catch { message = "Couldn’t read drill history. \(error.localizedDescription)" }
    }

    private func request(_ files: [URL]?) {
        if config.isBackblaze {
            selectedFiles = files
            confirm = true
        } else {
            run(files)
        }
    }

    private func run(_ files: [URL]?) {
        guard task == nil, available, let snapshot = model.localSnapshot else { return }
        message = nil
        selectedFiles = nil
        progress = "Selecting files…"
        fraction = 0
        model.recoveryRunning = true
        task = Task {
            defer { task = nil; model.recoveryRunning = false }
            do {
                let chosen: [URL]
                if let files { chosen = files }
                else { chosen = try await RecoveryDrill.sample(config: config, settings: CoverageSettings()) }
                try Task.checkCancellation()
                _ = try await drill.run(snapshot: snapshot, scope: config.scope, files: chosen) { index, file in
                    progress = "Checking \(index + 1) of \(chosen.count) · \(file.lastPathComponent)"
                    fraction = Double(index) / Double(chosen.count)
                }
                loadHistory()
            } catch is CancellationError {
                message = "Drill cancelled."
            } catch {
                message = "Couldn’t finish the drill. \(error.localizedDescription)"
            }
        }
    }
}

private struct DrillSummary: View {
    let record: RecoveryDrillRecord

    var body: some View {
        HStack {
            switch record.status {
            case .passed: Label("Passed", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
            case .warning: Label("Warning", systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            case .failed: Label("Failed", systemImage: "xmark.octagon.fill").foregroundStyle(.red)
            }
            Text("\(record.verified) of \(record.files.count) verified")
            Spacer()
            Text("\(record.snapshotID) · \(record.date.formatted(date: .abbreviated, time: .shortened))")
                .font(.caption).monospacedDigit().foregroundStyle(.secondary)
        }
    }
}

private struct DrillFileRow: View {
    let file: RecoveryDrillRecord.FileResult

    private var outcome: String {
        switch file.outcome {
        case .matched: "Matched"
        case .localChanged: "Changed locally since snapshot"
        case .mismatch: "SHA-256 mismatch"
        case .missingInSnapshot: "Missing in snapshot"
        case .unreadableLocal: "Local file unreadable"
        case .restoreError(let message): "Restore failed · \(message)"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(file.path).lineLimit(1).truncationMode(.middle).help(file.path)
            Text("\(outcome) · \(Format.bytes(file.bytesRestored)) · \(Format.duration(file.duration))")
                .font(.caption)
            if let restored = file.restoredDigest {
                Text("SHA-256 prefixes · restored \(restored) · local \(file.localDigest ?? "unavailable")")
                    .font(.caption.monospaced()).foregroundStyle(.secondary)
            }
        }.textSelection(.enabled).padding(.vertical, 2)
    }
}
