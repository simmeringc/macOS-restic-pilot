import Charts
import SwiftUI

/// Repository storage and growth, with optional B2 estimates.
struct StorageView: View {
    @Environment(BackupModel.self) private var model

    static var pricePerTBMonth: Double { B2Caps.storagePerTBMonth }

    var body: some View {
        let _ = model.refreshedAt
        let config = Paths.config
        let scope = config.scope
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                RepositoryBanner()
                measurementControls
                LazyVGrid(columns: [GridItem(.flexible(), spacing: 16), GridItem(.flexible(), spacing: 16)], spacing: 16) {
                    StatCard(title: "Repository size", value: Format.bytes(model.stats?.totalSize),
                             detail: compression, symbol: "externaldrive.badge.icloud")
                    if config.isBackblaze {
                        let items = Audit.currentItems(model.auditItems, fingerprint: Audit.fingerprint(for: config))
                        StatCard(title: "Estimated cost", value: cost, detail: Self.costDetail(items: items),
                                 symbol: "dollarsign.circle")
                    }
                    StatCard(title: "Snapshots", value: snapshotCount,
                             detail: config.retention.capitalizedFirst, symbol: "square.stack.3d.up")
                    StatCard(title: "Free on this Mac", value: Format.bytes(model.diskFree),
                             detail: "Startup disk", symbol: "internaldrive")
                }
                StorageSummary().id(config.host)
                StorageHistory()
                UploadInspector(host: config.host, scope: scope, configured: config.found)
                    .id(scope)
                if config.isBackblaze { CapsCard().id(config.checkSubset) }
            }
            .padding(24)
            .frame(maxWidth: 900, alignment: .leading)
        }
        .toolbar { RepositoryRefreshButton() }
        .navigationTitle("Storage")
    }

    private var measurementControls: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(model.statsMeasuredAt.map { "Last measured \(Format.clock($0))" } ?? "No storage measurement yet")
                    .foregroundStyle(.secondary).monospacedDigit()
                Spacer()
                if model.refreshingStats {
                    ProgressView().controlSize(.small).accessibilityLabel("Recalculating storage")
                    Button("Cancel") { model.cancelStatsRefresh() }
                } else {
                    Button("Recalculate storage") { model.refreshStats() }
                }
            }
            if let error = model.statsError {
                Label("Couldn’t update storage. \(error)", systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange).font(.callout).lineLimit(2).help(error)
            }
        }
    }

    private var snapshotCount: String {
        if model.statsSource == .statusLog || model.stats == nil {
            return model.repositoryLoadedAt != nil ? "\(model.inventory.count)" : "—"
        }
        return model.stats.map { "\($0.snapshotsCount)" } ?? "—"
    }

    private var compression: String {
        if model.statsSource == .statusLog { return "Stored size from daily log · Recalculate for breakdown" }
        guard let stats = model.stats else { return " " }
        if stats.totalSize == 0 && stats.totalUncompressedSize == 0 { return "No data stored" }
        return "\(Format.bytes(stats.totalUncompressedSize)) before compression (−\(String(format: "%.1f", stats.compressionSpaceSaving))%)"
    }

    nonisolated static func costDetail(items: [AuditItem]) -> String {
        let price = String(format: "%.2f", B2Caps.storagePerTBMonth)
        let period = Audit.verifiedLifecycleDays(in: items).map { "\($0) day\($0 == 1 ? "" : "s")" } ?? "Unverified"
        return "$\(price)/TB/month before hidden versions. Hidden version retention · \(period)"
    }

    private var cost: String {
        guard let stats = model.stats else { return "—" }
        let dollars = Double(stats.totalSize) / 1e12 * Self.pricePerTBMonth
        return dollars.formatted(.currency(code: "USD")) + " / month"
    }
}

private struct UploadInspector: View {
    @Environment(BackupModel.self) private var model
    let host: String
    let scope: String
    let configured: Bool
    @State private var selection: String?

    var body: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 10) {
                Text("What drove storage growth?").font(.headline)
                if !configured {
                    Text("Set up a backup destination to compare uploads.")
                } else if model.repoError != nil {
                    Text("Refresh the repository to compare snapshots when it’s available again.")
                } else if model.repositoryLoadedAt == nil {
                    Text(model.loadingRepository ? "Reading snapshots…" : "Refresh the repository to load snapshots.")
                } else {
                    choices(UploadAttribution.Candidates(inventory: model.inventory, host: host))
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .monospacedDigit()
            .padding(4)
        }
    }

    @ViewBuilder private func choices(_ candidates: UploadAttribution.Candidates) -> some View {
        if let newest = candidates.newestFirst.first {
            let preferred = candidates.largest ?? newest
            let selectedID = selection ?? preferred.id
            let pair = candidates.newestFirst.first { $0.id == selectedID }
            if let largest = candidates.largest {
                let title = candidates.outliers.isEmpty ? "Largest recent upload" : "Unusually large upload"
                HStack {
                    Label("\(title) · \(Format.bytes(largest.packedBytes)) · \(largest.snapshot.time.formatted(date: .abbreviated, time: .shortened))",
                          systemImage: "arrow.up.right.circle")
                    if selectedID != largest.id {
                        Button("Select largest") { selection = largest.id }.buttonStyle(.link)
                    }
                }
                if let median = candidates.median {
                    Text("Median upload \(Format.bytes(median)) · \(candidates.outliers.count) unusually large")
                        .font(.callout).foregroundStyle(.secondary)
                        .help("Uses known incremental uploads among the last 100 comparisons. Large uploads exceed three times the median, or 1 MB when the median is zero.")
                }
            }
            Picker("Snapshot", selection: Binding(get: { selectedID }, set: { selection = $0 })) {
                if pair == nil { Text("Comparison unavailable").tag(selectedID) }
                ForEach(candidates.newestFirst) { item in
                    let size = item.packedBytes.map { Format.bytes($0) } ?? "Upload unknown"
                    let note = item.initial ? " · Full backup" : (candidates.outliers.contains(item.id) ? " · Large" : "")
                    Text("\(item.snapshot.time.formatted(date: .numeric, time: .shortened)) · \(item.snapshot.shortID) · \(size)\(note)").tag(item.id)
                }
            }
            .onAppear { if selection == nil { selection = preferred.id } }
            if let pair {
                UploadComparison(pair: pair, scope: scope).id(pair)
            } else {
                Text("This comparison is no longer available. Choose another snapshot.").foregroundStyle(.secondary)
            }
        } else if let only = model.inventory.first(where: { $0.hostname == host }) {
            let title = only.tags?.contains("initial") == true ? "First full backup" : "Only snapshot"
            Text("\(title) · \(Format.clock(only.time)) · Packed upload \(Format.bytes(only.summary?.dataAddedPacked))")
            Text("There’s no earlier snapshot for this Mac to compare.").foregroundStyle(.secondary)
        } else {
            Text("No snapshots for this Mac yet. A comparison needs two backups.").foregroundStyle(.secondary)
        }
    }
}

/// A new scope or snapshot pair replaces this view, cancelling any outstanding comparison.
private struct UploadComparison: View {
    let pair: UploadAttribution.Comparison
    let scope: String
    @State private var task: Task<Void, Never>?
    @State private var report: UploadAttribution.Report?
    @State private var failure: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Compare with \(Format.clock(pair.previous.time)) · \(pair.previous.shortID)")
                    .foregroundStyle(.secondary)
                Spacer()
                if task != nil {
                    ProgressView().controlSize(.small).accessibilityLabel("Comparing snapshots")
                    Button("Cancel", action: cancel)
                } else {
                    Button("Analyze", action: analyze)
                }
            }
            if let failure {
                Label("Couldn’t compare snapshots. \(failure)", systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange).font(.callout).lineLimit(2).help(failure)
            }
            if let report { UploadReport(report: report) }
        }
        .onDisappear(perform: cancel)
    }

    private func cancel() {
        task?.cancel()
        task = nil
    }

    private func analyze() {
        failure = nil
        report = nil
        task = Task {
            do {
                let result = try await UploadAttribution().analyze(pair, expectedScope: scope)
                guard !Task.isCancelled else { return }
                report = result
            } catch {
                guard !Task.isCancelled else { return }
                failure = error.localizedDescription
            }
            task = nil
        }
    }
}

private struct UploadReport: View {
    let report: UploadAttribution.Report

    var body: some View {
        let stats = report.statistics
        Divider()
        HStack(alignment: .top, spacing: 12) {
            metric("Actual packed upload", report.packedBytes.map { Format.bytes($0) } ?? "Unknown",
                   report.packedBytes == nil ? "No snapshot summary" : "Compressed in repository")
            metric("Logical data added", Format.bytes(stats.added.bytes), "\(Format.bytes(stats.removed.bytes)) removed")
            metric("Changed files", stats.totalFiles.formatted(),
                   "\(stats.added.files) added, \(stats.changedFiles) modified, \(stats.removed.files) removed")
        }
        Text("The comparison measures uncompressed data between retained snapshots. Deduplication and compression can reduce the upload. Restic reports packed bytes only for the whole backup.")
            .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        if report.truncated {
            Label("Folder rankings cover only the first \(report.changeLimit) changes. Totals cover the full comparison.",
                  systemImage: "exclamationmark.triangle").foregroundStyle(.orange).font(.callout)
        }
        if report.folders.isEmpty {
            Text("No file changes to rank.").foregroundStyle(.secondary)
        } else {
            Text("Top folders by file activity").font(.subheadline.bold())
            ForEach(report.folders.prefix(10)) { folder in
                if folder.children.isEmpty {
                    row(folder).padding(.leading, 11)
                } else {
                    DisclosureGroup {
                        ForEach(folder.children.prefix(10)) { child in row(child).foregroundStyle(.secondary) }
                    } label: { row(folder) }
                }
            }
        }
    }

    private func metric(_ title: String, _ value: String, _ detail: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).font(.subheadline)
            Text(value).font(.title3.weight(.semibold))
            Text(detail).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    private func row(_ folder: UploadAttribution.Folder) -> some View {
        HStack {
            Text(folder.path).lineLimit(1).truncationMode(.middle).help(folder.path)
            Spacer()
            Text("\(folder.addedCount) added, \(folder.modifiedCount) modified, \(folder.removedCount) removed, \(folder.metadataCount) metadata")
                .font(.caption).layoutPriority(1)
            Text(folder.totalChanges.formatted()).fontWeight(.medium).frame(minWidth: 42, alignment: .trailing)
        }.accessibilityElement(children: .combine)
    }
}
