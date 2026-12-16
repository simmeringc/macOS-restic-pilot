import Charts
import SwiftUI

/// Repository storage and growth, with optional B2 estimates.
struct StorageView: View {
    @Environment(BackupModel.self) private var model

    static var pricePerTBMonth: Double { B2Caps.storagePerTBMonth }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                RepositoryBanner()
                measurementControls
                LazyVGrid(columns: [GridItem(.flexible(), spacing: 16), GridItem(.flexible(), spacing: 16)], spacing: 16) {
                    StatCard(title: "Repository size", value: Format.bytes(model.stats?.totalSize),
                             detail: compression, symbol: "externaldrive.badge.icloud")
                    if Paths.config.isBackblaze {
                        let items = Audit.currentItems(model.auditItems, fingerprint: Audit.fingerprint(for: Paths.config))
                        StatCard(title: "Estimated cost", value: cost, detail: Self.costDetail(items: items),
                                 symbol: "dollarsign.circle")
                    }
                    StatCard(title: "Snapshots", value: snapshotCount,
                             detail: Paths.config.retention.capitalizedFirst, symbol: "square.stack.3d.up")
                    StatCard(title: "Free on this Mac", value: Format.bytes(model.diskFree),
                             detail: "Startup disk", symbol: "internaldrive")
                }
                StorageSummary()
                StorageHistory()
                if Paths.config.isBackblaze { CapsCard() }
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
