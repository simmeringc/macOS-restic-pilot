import Foundation

/// The inventory is enough to pick a comparison. Only analyze() reads the repository.
struct UploadAttribution: Sendable {
    struct Comparison: Identifiable, Hashable, Sendable {
        let previous: Snapshot
        let snapshot: Snapshot
        var id: String { snapshot.id }
        var packedBytes: Int64? { snapshot.summary?.dataAddedPacked }
        var initial: Bool { snapshot.tags?.contains("initial") == true }
    }

    struct Candidates: Sendable {
        let newestFirst: [Comparison]
        let median: Int64?
        let largest: Comparison?
        let outliers: Set<String>

        /// Keep older comparisons selectable, but use only recent incremental uploads for ranking.
        init(inventory: [Snapshot], host: String, recentLimit: Int = 100) {
            let ordered = inventory.filter { $0.hostname == host }.sorted {
                $0.time == $1.time ? $0.id < $1.id : $0.time < $1.time
            }
            newestFirst = zip(ordered, ordered.dropFirst()).reversed().compactMap { previous, snapshot in
                guard previous.source == snapshot.source else { return nil }
                return Comparison(previous: previous, snapshot: snapshot)
            }
            let recent = newestFirst.prefix(max(0, recentLimit)).filter { !$0.initial && ($0.packedBytes ?? -1) >= 0 }
            let bytes = recent.compactMap(\.packedBytes).sorted()
            largest = recent.max { ($0.packedBytes ?? 0) < ($1.packedBytes ?? 0) }
            guard bytes.count >= 3 else {
                median = nil
                outliers = []
                return
            }
            let lower = bytes[(bytes.count - 1) / 2], upper = bytes[bytes.count / 2]
            let typical = lower + (upper - lower) / 2
            median = typical
            // A zero median alone shouldn't make a few bytes of metadata look exceptional.
            let threshold = typical == 0 ? 1_000_000 : 3 * Double(typical)
            outliers = Set(recent.filter { Double($0.packedBytes ?? 0) > threshold }.map(\.id))
        }
    }

    struct Statistics: Decodable, Sendable {
        struct Totals: Decodable, Sendable {
            let files: Int
            let dirs: Int?
            let bytes: Int64
        }
        let changedFiles: Int
        let added: Totals
        let removed: Totals

        // restic reports modified files separately from additions and removals.
        var totalFiles: Int { added.files + changedFiles + removed.files }
    }

    struct Folder: Identifiable, Sendable {
        let path: String
        var id: String { path }
        var addedCount = 0
        var modifiedCount = 0
        var removedCount = 0
        var metadataCount = 0
        var totalChanges: Int { addedCount + modifiedCount + removedCount + metadataCount }
        var children: [Folder] = []

        mutating func record(_ modifier: String) {
            switch modifier {
            case "+": addedCount += 1
            case "-": removedCount += 1
            case "U": metadataCount += 1
            default: modifiedCount += 1 // Content, type or combined changes
            }
        }

        static func ranked(_ lhs: Self, _ rhs: Self) -> Bool {
            lhs.totalChanges == rhs.totalChanges ? lhs.path < rhs.path : lhs.totalChanges > rhs.totalChanges
        }
    }

    struct Report: Sendable {
        let packedBytes: Int64?
        let statistics: Statistics
        let folders: [Folder]
        let truncated: Bool
        let changeLimit: Int
    }

    typealias Runner = @Sendable (String, [String], @escaping @Sendable (String) async -> Void) async -> Shell.Result
    var changeLimit = 25_000
    var home = Paths.home.path(percentEncoded: false)
    var wrapper = Paths.resticWrapper.path(percentEncoded: false)
    var run: Runner = { executable, arguments, consume in
        await Shell.stream(executable, arguments, onLine: consume)
    }

    func analyze(_ pair: Comparison, expectedScope: String) async throws -> Report {
        try Task.checkCancellation()
        let source = pair.snapshot.source
        guard pair.previous.source == source, pair.previous.hostname == pair.snapshot.hostname else {
            throw Restic.Failure.command("Choose two snapshots from the same Mac and repository.")
        }
        let buffer = Buffer(pair: pair, home: home, limit: max(0, changeLimit))
        let prefix = source?.options ?? ["BM_EXPECTED_SCOPE=\(expectedScope)", wrapper]
        let arguments = prefix + ["diff", pair.previous.id, pair.snapshot.id, "--json", "--no-lock"]
        let result = await run(source?.binary ?? "/usr/bin/env", arguments) { line in await buffer.append(line) }
        try Task.checkCancellation()
        guard result.status == 0 else {
            throw Restic.Failure.command(Restic.lastLine(result.errorOutput) ?? "restic exited \(result.status)")
        }
        return try await buffer.report(packedBytes: pair.packedBytes)
    }

    private actor Buffer {
        struct Message: Decodable {
            let messageType: String
            let path: String?
            let modifier: String?
        }

        let limit: Int
        let homeRoot: String
        let roots: [String]
        var count = 0
        var truncated = false
        var invalid = false
        var statistics: Statistics?
        var folders: [String: Folder] = [:]
        var children: [String: [String: Folder]] = [:]

        init(pair: Comparison, home: String, limit: Int) {
            self.limit = limit
            let root = pair.snapshot.browserRoot(home: home)
            homeRoot = ExcludeRules.highlightKey(root == "/" ? home : root)
            roots = Set((pair.snapshot.paths + pair.previous.paths).map(ExcludeRules.highlightKey))
                .filter { $0 != "/" }.sorted { $0.count > $1.count }
        }

        func append(_ line: String) {
            // Keep draining stdout for the final statistics even after reaching the path budget.
            if invalid || line.isEmpty { return }
            if count >= limit && line.hasPrefix(#"{"message_type":"change","#) {
                truncated = true
                return
            }
            do {
                let data = Data(line.utf8)
                let message = try Restic.decoder.decode(Message.self, from: data)
                switch message.messageType {
                case "statistics":
                    statistics = try Restic.decoder.decode(Statistics.self, from: data)
                case "change":
                    guard count < limit else { truncated = true; return }
                    count += 1
                    guard let path = message.path, !path.isEmpty, let modifier = message.modifier, !modifier.isEmpty else {
                        invalid = true
                        return
                    }
                    // Directory rows also precede their contents. Count only the file paths.
                    if !path.hasSuffix("/") { record(path, modifier) }
                default: break
                }
            } catch { invalid = true }
        }

        private func record(_ path: String, _ modifier: String) {
            let key = ExcludeRules.highlightKey(path)
            let inHome = homeRoot != "/" && key.hasPrefix(homeRoot + "/")
            let root = inHome ? homeRoot : roots.first { key.hasPrefix($0 + "/") } ?? ""
            let base = inHome ? "~" : root
            let parts = key.dropFirst(root.count).split(separator: "/").dropLast()
            let top = parts.first.map { base + "/" + $0 } ?? (base.isEmpty ? "/" : base)
            folders[top, default: Folder(path: top)].record(modifier)
            if let next = parts.dropFirst().first {
                let child = top + "/" + next
                children[top, default: [:]][child, default: Folder(path: child)].record(modifier)
            }
        }

        func report(packedBytes: Int64?) throws -> Report {
            guard !invalid, let statistics,
                  statistics.changedFiles >= 0, statistics.added.files >= 0, statistics.removed.files >= 0,
                  (statistics.added.dirs ?? 0) >= 0, (statistics.removed.dirs ?? 0) >= 0,
                  statistics.added.bytes >= 0, statistics.removed.bytes >= 0,
                  statistics.changedFiles <= Int.max - statistics.added.files - statistics.removed.files else {
                throw Restic.Failure.command("The snapshot comparison was incomplete or unreadable. Try again.")
            }
            let ranked = folders.values.map { folder in
                var row = folder
                row.children = children[row.path]?.values.sorted(by: Folder.ranked) ?? []
                return row
            }.sorted(by: Folder.ranked)
            return Report(packedBytes: packedBytes, statistics: statistics, folders: ranked,
                          truncated: truncated, changeLimit: limit)
        }
    }
}
