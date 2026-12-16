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
                           purpose: "Restic Pilot uses no separate storage key for this destination.", places: [])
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
