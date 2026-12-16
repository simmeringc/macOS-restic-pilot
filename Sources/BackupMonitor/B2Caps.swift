import AppKit
import SwiftUI

/// B2's daily caps and an estimate of today's use. B2 offers no API for caps or usage, so the
/// caps are entered here. Restored file sizes are a proxy for downloads, not a billing meter.
enum B2Caps {
    static let storageKey = "b2StorageCapDollars"
    static let downloadKey = "b2DownloadCapDollars"
    static let consoleURL = URL(string: "https://secure.backblaze.com/data_caps.htm")!

    /// B2 list prices (checked 2026-10-07): storage per TB-month, download per GB.
    static let storagePerTBMonth = 6.95
    static let downloadPerGB = 0.01

    static let storagePerByte = storagePerTBMonth / 30 / 1e12
    static let downloadPerByte = downloadPerGB / 1e9

    static var storageCap: Double {
        clampedCap(UserDefaults.standard.object(forKey: storageKey) as? Double ?? 1, perByte: storagePerByte)
    }
    static var downloadCap: Double {
        clampedCap(UserDefaults.standard.object(forKey: downloadKey) as? Double ?? 5, perByte: downloadPerByte)
    }

    /// Caps reset at midnight GMT.
    static func dayStart(_ now: Date = .now) -> Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar.startOfDay(for: now)
    }

    static var nextReset: Date { dayStart().addingTimeInterval(86_400) }

    static func storageDollarsPerDay(bytes: Int64) -> Double {
        Double(bytes) / 1e12 * storagePerTBMonth / 30
    }

    static func clampedCap(_ dollars: Double, perByte: Double) -> Double {
        guard dollars.isFinite, dollars > 0, perByte.isFinite, perByte > 0 else { return 0 }
        return min(dollars, Double(Int64.max) * perByte)
    }

    static func capBytes(dollars: Double, perByte: Double) -> Int64 {
        let amount = clampedCap(dollars, perByte: perByte)
        guard amount > 0 else { return 0 }
        // Double(Int64.max) rounds up to 2^63, which traps a direct conversion.
        return Int64(exactly: (amount / perByte).rounded(.down)) ?? .max
    }

    static var downloadCapBytes: Int64 { capBytes(dollars: downloadCap, perByte: downloadPerByte) }

    static func checkBytes(subset: String, storedBytes: Int64?) -> Int64 {
        let stored = max(0, storedBytes ?? 0)
        switch CheckSubset(subset) {
        case .percent(let percent):
            return min(stored, Int64(exactly: (Double(stored) * percent / 100).rounded(.down)) ?? .max)
        case .partition(_, let count):
            // m/n selects partition m of n, even when m is greater than one.
            return stored / count
        case .bytes(let bytes): return storedBytes == nil ? bytes : min(stored, bytes)
        case nil: return 0
        }
    }

    /// Downloads since midnight GMT. Older check records can lack the original sample.
    static func downloadedToday(runs: [RunRecord], storedBytes: Int64?, now: Date = .now,
                                defaultCheckSubset: String = "5%") -> Int64 {
        let start = dayStart(now)
        var total: Int64 = 0
        for run in runs where run.date >= start && run.date <= now {
            let amount: Int64
            switch run.kind {
            case .restore where run.isLocalRestore: continue
            case .restore, .restoreTest, .preview, .compare: amount = max(0, run.repositoryBytes ?? 0)
            case .check where run.outcome == .ok || run.outcome == .warn:
                amount = checkBytes(subset: run.checkSubset ?? defaultCheckSubset, storedBytes: storedBytes)
            default: continue
            }
            total += min(Int64.max - total, amount)
        }
        return total
    }

    static func remainingDownload(runs: [RunRecord], storedBytes: Int64?, capBytes: Int64 = downloadCapBytes,
                                  now: Date = .now, defaultCheckSubset: String = "5%") -> Int64 {
        let downloaded = downloadedToday(runs: runs, storedBytes: storedBytes, now: now, defaultCheckSubset: defaultCheckSubset)
        return max(max(0, capBytes) - downloaded, 0)
    }
}

/// Storage's caps card: estimated use today against each cap, like the B2 console.
struct CapsCard: View {
    @Environment(BackupModel.self) private var model
    @AppStorage(B2Caps.storageKey) private var storageCap = 1.0
    @AppStorage(B2Caps.downloadKey) private var downloadCap = 5.0
    @State private var editing = false

    private func validated(_ binding: Binding<Double>, perByte: Double) -> Binding<Double> {
        Binding(get: { B2Caps.clampedCap(binding.wrappedValue, perByte: perByte) },
                set: { binding.wrappedValue = B2Caps.clampedCap($0, perByte: perByte) })
    }

    var body: some View {
        let storage = validated($storageCap, perByte: B2Caps.storagePerByte)
        let download = validated($downloadCap, perByte: B2Caps.downloadPerByte)
        GroupBox {
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    Label("B2 daily caps", systemImage: "gauge.with.dots.needle.33percent").font(.headline)
                    Spacer()
                    Button("Edit Caps…") { editing = true }
                    Button("Open B2 Caps Page") { NSWorkspace.shared.open(B2Caps.consoleURL) }
                }
                capRow(title: "Storage", symbol: "externaldrive",
                       usedDollars: model.stats.map { B2Caps.storageDollarsPerDay(bytes: $0.totalSize) },
                       usedText: model.stats.map { "\(Format.bytes($0.totalSize)) stored" },
                       cap: storage.wrappedValue,
                       capText: Format.bytes(B2Caps.capBytes(dollars: storage.wrappedValue, perByte: B2Caps.storagePerByte)))
                let downloaded = B2Caps.downloadedToday(runs: model.runs, storedBytes: model.stats?.totalSize,
                                                        defaultCheckSubset: Paths.config.checkSubset)
                capRow(title: "Download", symbol: "icloud.and.arrow.down",
                       usedDollars: Double(downloaded) / 1e9 * B2Caps.downloadPerGB,
                       usedText: "about \(Format.bytes(downloaded)) today",
                       cap: download.wrappedValue,
                       capText: Format.bytes(B2Caps.capBytes(dollars: download.wrappedValue, perByte: B2Caps.downloadPerByte)))
                Text("Estimates use the repository size and this Mac’s logged restores, previews, comparisons and checks. Older checks without a recorded sample use \(Paths.config.checkSubset). Failed checks and local archives are excluded. Actual B2 transfers and charges can differ. Check the B2 console for usage. Caps reset at \(B2Caps.nextReset.formatted(date: .omitted, time: .shortened)) (midnight GMT).")
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(6)
        }
        .popover(isPresented: $editing, arrowEdge: .bottom) {
            Form {
                Section {
                    TextField("Storage cap", value: storage, format: .currency(code: "USD"))
                    TextField("Download cap", value: download, format: .currency(code: "USD"))
                } footer: {
                    Text("Match the daily caps set in the B2 console.").font(.caption).foregroundStyle(.secondary)
                }
            }
            .formStyle(.grouped)
            .frame(width: 300)
        }
    }

    private func capRow(title: String, symbol: String, usedDollars: Double?, usedText: String?, cap: Double, capText: String) -> some View {
        let fraction = usedDollars.map { cap > 0 ? min(max($0 / cap, 0), 1) : ($0 > 0 ? 1 : 0) } ?? 0
        let tint: Color = fraction >= 1 ? .red : fraction >= 0.75 ? .orange : .accentColor
        return VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .firstTextBaseline) {
                Label(title, systemImage: symbol).font(.callout.weight(.medium))
                Spacer()
                Text("\(usedDollars.map { $0.formatted(.currency(code: "USD")) } ?? "—") of \(cap.formatted(.currency(code: "USD"))) a day")
                    .font(.callout).monospacedDigit()
            }
            ProgressView(value: fraction).tint(tint)
            HStack {
                Text(usedText ?? " ")
                Spacer()
                Text("cap \(capText)")
            }
            .font(.caption).foregroundStyle(.secondary).monospacedDigit()
        }
    }
}
