import SwiftUI
import QuickLook

/// A second, local recovery source. Never repoint the scheduled backup or persist its credentials.
struct LocalArchive: Hashable, Sendable {
    let folder: URL
    let passwordFile: URL
    let binary: String
    var options: [String] { ["--repo", folder.path, "--password-file", passwordFile.path] }
}

extension EnvironmentValues {
    // HostPicker includes this menu unless its parent places the menu separately.
    @Entry var showsArchivePicker = true
}

struct ArchivePicker: View {
    @Environment(\.showsArchivePicker) private var showsArchivePicker
    @Environment(BackupModel.self) private var model
    @State private var error: String?
    @State private var opening = false

    var body: some View {
        if showsArchivePicker { menu }
    }

    private var menu: some View {
        Menu {
            Button("Scheduled repository") { model.usePrimary() }
            Button("Open Local Repository…") { open() }
        } label: {
            Label(opening ? "Opening…" : model.archive?.folder.lastPathComponent ?? "Repository",
                  systemImage: "externaldrive")
                .labelStyle(.titleAndIcon)
                .lineLimit(1).truncationMode(.middle)
        }
        .menuStyle(.borderlessButton)
        .frame(minWidth: 0, maxWidth: 128)
        .disabled(opening || model.restoreJob != nil)
        .help(model.archive?.folder.path ?? "Browse a different repository")
        .alert("Cannot open repository", isPresented: Binding(get: { error != nil }, set: { _ in error = nil })) {
            Button("OK") { error = nil }
        } message: { Text(error ?? "") }
    }

    private func open() {
        let folder = NSOpenPanel()
        folder.canChooseDirectories = true
        folder.canChooseFiles = false
        folder.message = "Choose a local restic repository for recovery."
        guard folder.runModal() == .OK, let url = folder.url else { return }
        let password = NSOpenPanel()
        password.message = "Choose the repository password file. This choice lasts for this session."
        guard password.runModal() == .OK, let file = password.url else { return }
        let scope = Paths.config.scope
        let source = LocalArchive(folder: url, passwordFile: file, binary: Paths.config.resticBinary)
        opening = true
        Task {
            defer { opening = false }
            do {
                let list = try await Restic.snapshots(source: source)
                guard scope == Paths.config.scope else { return }
                guard let first = list.first else { error = "No snapshots found."; return }
                model.extraSnapshots = list
                model.archive = source
                model.hostOverride = list.contains { $0.hostname == Paths.config.host } ? nil : first.hostname
            } catch { self.error = error.localizedDescription }
        }
    }
}

struct SnapshotSearch: View {
    @Environment(\.dismiss) private var dismiss
    let current: Snapshot
    let snapshots: [Snapshot]
    let reveal: (Snapshot, String) -> Void
    @State private var query = ""
    @State private var all = false
    @State private var deletedOnly = false
    @State private var results: [SnapshotHit] = []
    @State private var status = ""
    @State private var search: Task<Void, Never>?

    var body: some View {
        VStack(alignment: .leading) {
            HStack {
                TextField("File or folder name", text: $query)
                Toggle("All snapshots", isOn: $all).disabled(deletedOnly)
                Toggle("Deleted Items", isOn: $deletedOnly)
                    .onChange(of: deletedOnly) { _, value in
                        if value { all = true }
                        results = []
                        status = ""
                    }
                Button("Search") { search = Task { await find() } }
                    .keyboardShortcut(.defaultAction).disabled(query.trimmingCharacters(in: .whitespaces).isEmpty)
            }.disabled(search != nil)
            .onChange(of: all) { results = []; status = "" }
            .onChange(of: query) { results = []; status = "" }
            Text("Deleted means missing from the latest snapshot. Dates cover the snapshots searched.")
                .font(.callout).foregroundStyle(.secondary)
            List(results) { item in
                DisclosureGroup {
                    ForEach(item.snapshots) { source in
                        Button("\(Format.clock(source.time)) · \(source.shortID)") { open(item.path, in: source) }
                            .buttonStyle(.link)
                    }
                } label: {
                    Button { open(item.path, in: item.snapshots[0]) } label: {
                        VStack(alignment: .leading) {
                            HStack {
                                Text(item.path).lineLimit(1).truncationMode(.middle).help(item.path)
                                if item.deleted {
                                    Label("Deleted", systemImage: "trash").font(.caption).foregroundStyle(.orange)
                                }
                            }
                            Text("First seen \(Format.clock(item.firstSeen)) · Last seen \(Format.clock(item.lastSeen)) · \(item.snapshots.count) snapshot\(item.snapshots.count == 1 ? "" : "s")")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }.buttonStyle(.plain)
                }
            }
            HStack {
                Text(status).font(.callout)
                Spacer()
                if search != nil { Button("Stop") { search?.cancel() } }
                Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }.padding().frame(width: 670, height: 430).onDisappear { search?.cancel() }
    }

    private func open(_ path: String, in source: Snapshot) {
        search?.cancel()
        reveal(source, path)
        dismiss()
    }

    private func find() async {
        defer { search = nil }
        results = []
        let targets = all ? snapshots : [current]
        status = "Searching \(targets.count) snapshots…"
        await SnapshotLookup.run(query, in: targets, latestID: snapshots.first?.id ?? current.id,
                                 deletedOnly: deletedOnly) { checked, failed, hits, capped in
            guard !Task.isCancelled else { return }
            results = hits
            status = "\(hits.count) matches · \(checked) of \(targets.count) checked"
            if failed > 0 { status += " · \(failed) unreadable" }
            if capped { status += " · 250-path limit. Narrow your search." }
        }
        if Task.isCancelled { status = "Stopped · Partial results" }
    }
}

extension Restic {
    // find emits one JSON array per command. Each group has a full snapshot ID after
    // its matches. Snapshots with no matches can be omitted entirely.
    struct FindMatch: Decodable, Sendable {
        let path: String
        let type: String?
        let mtime: String?
        let size: Int64?
    }

    private struct FindGroup: Decodable {
        let snapshot: String
        let matches: [FindMatch]?
    }

    static func find(_ query: String, in snapshot: Snapshot) async throws -> [String] {
        let matches = try await findBatch(pattern: "*" + escapeGlob(query) + "*", in: [snapshot],
                                          scope: snapshot.source == nil ? Paths.config.scope : nil)
        return matches[snapshot.id, default: []].map(\.path)
    }

    private static func findBatch(pattern: String, in snapshots: [Snapshot], scope: String?) async throws -> [String: [FindMatch]] {
        guard let first = snapshots.first, snapshots.allSatisfy({ $0.source == first.source }) else {
            throw Failure.command("Choose snapshots from one repository.")
        }
        let args = ["find", "--json", "--no-lock", "--ignore-case"] + snapshots.flatMap { ["--snapshot", $0.id] }
        let result = await Shell.run(first.source?.binary ?? Paths.resticWrapper.path,
                                     (first.source?.options ?? []) + args + ["--", pattern],
                                     environment: scope.map { ["BM_EXPECTED_SCOPE": $0] } ?? [:])
        try Task.checkCancellation()
        // A forgotten snapshot can produce an "Ignoring" warning with exit status zero.
        // An incomplete listing cannot establish that a file was deleted.
        guard result.status == 0, lastLine(result.errorOutput) == nil else {
            throw Failure.command(lastLine(result.errorOutput) ?? "restic exited \(result.status)")
        }
        let groups = try decoder.decode([FindGroup].self, from: Data(result.output.utf8))
        var matches: [String: [FindMatch]] = [:]
        for group in groups {
            guard snapshots.contains(where: { $0.id == group.snapshot }) else {
                throw Failure.command("Unexpected snapshot in search results.")
            }
            matches[group.snapshot, default: []].append(contentsOf: group.matches ?? [])
        }
        return matches
    }

    static let findBatchSize = 20

    /// Publish complete batches newest first. A nil result marks an unreadable batch.
    static func findBatches(pattern: String, in snapshots: [Snapshot],
                            receive: ([Snapshot], [String: [FindMatch]]?) async -> Bool) async {
        guard !snapshots.isEmpty, !Task.isCancelled else { return }
        let scope = snapshots.contains { $0.source == nil } ? Paths.config.scope : nil
        var pending = snapshots.sorted { $0.time > $1.time }[...]
        while let first = pending.first, !Task.isCancelled {
            let batch = Array(pending.prefix(findBatchSize).prefix { $0.source == first.source })
            pending.removeFirst(batch.count)
            let matches = try? await findBatch(pattern: pattern, in: batch, scope: first.source == nil ? scope : nil)
            guard !Task.isCancelled, await receive(batch, matches) else { return }
        }
    }
}

struct SnapshotHit: Identifiable, Sendable {
    let path: String
    var snapshots: [Snapshot]
    let deleted: Bool
    var id: String { path }
    var firstSeen: Date { snapshots.last!.time }
    var lastSeen: Date { snapshots[0].time }
}

enum SnapshotLookup {
    static func run(_ query: String, in snapshots: [Snapshot], latestID: String, deletedOnly: Bool = false, limit: Int = 250,
                    progress: @escaping @MainActor (Int, Int, [SnapshotHit], Bool) -> Void) async {
        var paths: [String: SnapshotHit] = [:]
        var checked = 0, failed = 0
        // Keep the latest path set separate so present-day matches never consume
        // the Deleted Items budget. A failed or unsearched latest snapshot stays unknown.
        var latestPaths: Set<String>?
        await Restic.findBatches(pattern: "*" + Restic.escapeGlob(query) + "*", in: snapshots) { batch, matches in
            checked += batch.count
            if let matches {
                if batch.contains(where: { $0.id == latestID }) {
                    latestPaths = Set(matches[latestID, default: []].map(\.path))
                }
                for snapshot in batch {
                    for match in matches[snapshot.id, default: []] {
                        guard !Task.isCancelled else { return false }
                        let deleted = latestPaths?.contains(match.path) == false
                        if deletedOnly && !deleted { continue }
                        if paths[match.path] == nil {
                            guard paths.count < limit else { continue }
                            paths[match.path] = SnapshotHit(path: match.path, snapshots: [snapshot], deleted: deleted)
                        } else if paths[match.path]?.snapshots.last?.id != snapshot.id {
                            paths[match.path]?.snapshots.append(snapshot)
                        }
                    }
                }
            } else { failed += batch.count }
            let results = paths.values.sorted {
                if $0.deleted != $1.deleted { return $0.deleted }
                return $0.path.localizedStandardCompare($1.path) == .orderedAscending
            }
            await progress(checked, failed, results, paths.count >= limit)
            return paths.count < limit
        }
    }
}

/// Quick Look and Compare need a full temporary copy before they can open the file.
enum TemporaryCopy {
    static func spaceProblem(bytes: Int64?, available: Int64?) -> String? {
        guard let bytes, bytes >= 0 else { return "Couldn’t verify the file size. Try Restore to another folder." }
        guard let available else { return "Couldn’t check temporary disk space. Try Restore to another folder." }
        guard bytes <= available else {
            return "A temporary copy needs \(Format.bytes(bytes)). Only \(Format.bytes(available)) is available. Try Restore to another disk."
        }
        return nil
    }
}

struct FileActions: View {
    let snapshot: Snapshot
    let node: SnapshotNode
    @State private var preview: URL?
    @State private var message = ""
    @State private var confirm = false
    @State private var busy = false
    @State private var work: Task<Void, Never>?
    @State private var temporary: URL?
    @State private var fraction: Double?
    @State private var stopping = false

    var body: some View {
        Section {
            Button("Quick Look") { fetch(compare: false) }.keyboardShortcut(.space, modifiers: [])
                .disabled(busy || (node.size ?? 0) > 50_000_000)
            Button("Compare with Local File…") { confirm = true }
                .disabled(busy)
                .confirmationDialog("Make a \(Format.bytes(node.size)) temporary copy to compare with \(node.path)?", isPresented: $confirm, titleVisibility: .visible) {
                    Button("Compare") { fetch(compare: true) }
                } message: {
                    Text(snapshot.source == nil && Paths.config.isBackblaze
                         ? "B2 downloads may incur charges. The temporary copy is removed afterward."
                         : "The temporary copy is removed afterward.")
                }
            Text("Quick Look makes a temporary copy up to 50 MB.").font(.caption).foregroundStyle(.secondary)
            if busy {
                HStack {
                    if let fraction { ProgressView(value: fraction) }
                    else { ProgressView().controlSize(.small); Spacer() }
                    Button(stopping ? "Stopping…" : "Stop") {
                        stopping = true
                        work?.cancel()
                    }.disabled(stopping)
                }
            }
            if !message.isEmpty { Text(message).textSelection(.enabled) }
        }.quickLookPreview($preview)
        .onChange(of: preview) { _, url in if url == nil { clean() } }
        .onDisappear { work?.cancel(); clean() }
    }

    private func clean() {
        if let temporary { try? FileManager.default.removeItem(at: temporary) }
        temporary = nil
    }

    private func fetch(compare: Bool) {
        guard !busy, !node.name.contains("/"), !["", ".", ".."].contains(node.name) else { return }
        if compare && !FileManager.default.isReadableFile(atPath: node.path) {
            message = "The local file is missing or unreadable."
            return
        }
        let parentFolder = FileManager.default.temporaryDirectory
        let available = try? parentFolder.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage
        if let problem = TemporaryCopy.spaceProblem(bytes: node.size, available: available) {
            message = problem
            return
        }
        let config = Paths.config
        busy = true
        stopping = false
        fraction = nil
        message = "Reading snapshot…"
        work = Task {
            defer { busy = false }
            do {
                let folder = parentFolder.appending(path: UUID().uuidString)
                try RestoreJob.reserve(folder)
                defer { if temporary != folder { try? FileManager.default.removeItem(at: folder) } }
                let parent = (node.path as NSString).deletingLastPathComponent
                let (result, output) = await Restic.restore(snapshot: snapshot, directory: parent, items: [node], destination: folder) { update in
                    let copied = update.bytesRestored ?? 0
                    if let size = node.size, size > 0 {
                        fraction = min(1, Double(copied) / Double(size))
                        message = "Temporary copy · \(Format.bytes(copied)) of \(Format.bytes(size))"
                    }
                }
                let success = result.status == 0 && output.errors.isEmpty
                if snapshot.source == nil, config.isBackblaze, config.scope == Paths.config.scope {
                    let bytes = output.progress?.bytesRestored ?? (success ? node.size ?? 0 : 0)
                    if bytes > 0 {
                        RestoreLog.write(success ? "OK  " : "WARN", "\(compare ? "compare" : "preview") from \(snapshot.shortID)  \(bytes) bytes")
                    }
                }
                try Task.checkCancellation()
                let file = folder.appending(path: node.name)
                guard success, try file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
                    message = "Could not read this file."; return
                }
                if compare {
                    fraction = nil
                    message = "Comparing local files…"
                    let comparison = await Shell.stream("/usr/bin/cmp", ["-s", "--", file.path, node.path]) { _ in }
                    try Task.checkCancellation()
                    switch comparison.status {
                    case 0: message = "Identical, byte for byte."
                    case 1: message = "Contents differ."
                    default: message = "The local file is missing or unreadable."
                    }
                } else {
                    temporary = folder
                    preview = file
                    message = ""
                }
            } catch is CancellationError {
                message = "Stopped."
            } catch { message = error.localizedDescription }
        }
    }
}
