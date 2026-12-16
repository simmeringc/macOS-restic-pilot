import Foundation

/// One restic snapshot as reported by `restic snapshots --json`.
struct Snapshot: Identifiable, Hashable, Decodable {
    var source: LocalArchive? = nil
    let id: String
    let shortID: String
    let time: Date
    let hostname: String
    let paths: [String]
    let tags: [String]?
    let summary: Summary?

    /// Follow the path spelling stored by restic, including /private aliases and older user names.
    func browserRoot(home: String) -> String {
        for root in paths {
            if ExcludeRules.highlightKey(root) == ExcludeRules.highlightKey(home) { return root }
            if root.hasPrefix(home + "/") { return home }
            if root.hasPrefix("/Users/") {
                let parts = root.split(separator: "/")
                if parts.count >= 2 { return "/Users/" + parts[1] }
            }
        }
        return "/"
    }

    struct Summary: Hashable, Decodable {
        let backupStart: Date
        let backupEnd: Date
        let filesNew: Int
        let filesChanged: Int
        let filesUnmodified: Int
        let dataAdded: Int64
        let dataAddedPacked: Int64
        let totalFilesProcessed: Int
        let totalBytesProcessed: Int64
        var duration: TimeInterval { backupEnd.timeIntervalSince(backupStart) }
    }

    // The decoder converts snake_case first, so "short_id" arrives as "shortId".
    enum CodingKeys: String, CodingKey { case id, shortID = "shortId", time, hostname, paths, tags, summary }
}

/// Raw repository sizes from restic stats. Empty repositories omit zero fields.
struct RepoStats: Codable, Equatable, Sendable {
    let totalSize: Int64
    let totalUncompressedSize: Int64
    let compressionSpaceSaving: Double
    let totalBlobCount: Int
    let snapshotsCount: Int
}

extension RepoStats {
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        totalSize = try values.decodeIfPresent(Int64.self, forKey: .totalSize) ?? 0
        totalUncompressedSize = try values.decodeIfPresent(Int64.self, forKey: .totalUncompressedSize) ?? 0
        compressionSpaceSaving = try values.decodeIfPresent(Double.self, forKey: .compressionSpaceSaving) ?? 0
        totalBlobCount = try values.decodeIfPresent(Int.self, forKey: .totalBlobCount) ?? 0
        snapshotsCount = try values.decodeIfPresent(Int.self, forKey: .snapshotsCount) ?? 0
        guard totalSize >= 0, totalUncompressedSize >= 0, totalBlobCount >= 0, snapshotsCount >= 0 else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "Negative size or count"))
        }
    }
}

/// The daily job and manual measurements share a flat, camelCase JSON object.
struct CachedRepoStats: Codable, Equatable, Sendable {
    let measuredAt: Date
    let source: String
    let repoStats: RepoStats

    static func load(from url: URL) -> CachedRepoStats? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(Self.self, from: data)
    }

    func save(to url: URL) throws {
        let data = try JSONEncoder().encode(self)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
    }
}

extension CachedRepoStats {
    private enum Metadata: CodingKey { case measuredAt, source }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: Metadata.self)
        let timestamp = try values.decode(String.self, forKey: .measuredAt)
        guard let date = Restic.parseDate(timestamp) else {
            throw DecodingError.dataCorruptedError(forKey: .measuredAt, in: values, debugDescription: "Invalid measurement date")
        }
        measuredAt = date
        source = try values.decodeIfPresent(String.self, forKey: .source) ?? "scheduled"
        guard source == "scheduled" || source == "manual" else {
            throw DecodingError.dataCorruptedError(forKey: .source, in: values, debugDescription: "Unknown measurement source")
        }
        repoStats = try RepoStats(from: decoder)
    }

    func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: Metadata.self)
        try values.encode(measuredAt.ISO8601Format(), forKey: .measuredAt)
        try values.encode(source, forKey: .source)
        try repoStats.encode(to: encoder)
    }
}

/// One line of `restic diff --json`.
struct DiffChange: Identifiable, Hashable, Decodable {
    let path: String
    let modifier: String
    var id: String { path }

    var kind: String {
        switch modifier {
        case "+": "Added"
        case "-": "Removed"
        case "M": "Modified"
        case "T": "Type changed"
        default: "Metadata"
        }
    }
}

/// Read-only queries against the backup repository. Every call goes through the
/// `restic-data` wrapper (which reads the secrets from Keychain) with `--no-lock`, so the app
/// never blocks a running backup or check.
enum Restic {
    enum Failure: LocalizedError {
        case command(String)
        var errorDescription: String? {
            if case .command(let message) = self { return message }
            return nil
        }
    }

    static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        decoder.dateDecodingStrategy = .custom { decoder in
            let text = try decoder.singleValueContainer().decode(String.self)
            if let date = parseDate(text) { return date }
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "date \(text)"))
        }
        return decoder
    }()

    /// restic writes RFC 3339 with up to nanosecond fractions.
    static func parseDate(_ text: String) -> Date? {
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = fractional.date(from: text) { return date }
        // Trim nanoseconds to milliseconds, which ISO8601DateFormatter accepts.
        if let dot = text.firstIndex(of: "."),
           let zone = text[dot...].firstIndex(where: { $0 == "+" || $0 == "-" || $0 == "Z" }) {
            let digits = text[text.index(after: dot)..<zone].prefix(3)
            if let date = fractional.date(from: String(text[..<dot]) + "." + digits + String(text[zone...])) { return date }
        }
        return ISO8601DateFormatter().date(from: text)
    }

    static func run(_ arguments: [String], source: LocalArchive? = nil, expectedScope: String? = nil) async throws -> Data {
        let result = await Shell.run(source?.binary ?? Paths.resticWrapper.path(percentEncoded: false),
                                     (source?.options ?? []) + arguments + ["--json", "--no-lock"],
                                     environment: expectedScope.map { ["BM_EXPECTED_SCOPE": $0] } ?? [:])
        guard result.status == 0 else {
            let message = (result.errorOutput + result.output).split(separator: "\n").last.map(String.init) ?? "restic exited \(result.status)"
            throw Failure.command(message)
        }
        return Data(result.output.utf8)
    }

    static func snapshots(source: LocalArchive? = nil, expectedScope: String? = nil) async throws -> [Snapshot] {
        let data = try await run(["snapshots"], source: source, expectedScope: expectedScope)
        var snapshots = try decoder.decode([Snapshot].self, from: data).sorted { $0.time > $1.time }
        for index in snapshots.indices { snapshots[index].source = source }
        return snapshots
    }

    static func stats(expectedScope: String = Paths.config.scope) async throws -> RepoStats {
        // Shell.stream terminates the child on cancellation. env passes the scope to
        // the wrapper and execs it, keeping the cancellable process ID throughout.
        let output = StatsOutput()
        let result = await Shell.stream("/usr/bin/env", [
            "BM_EXPECTED_SCOPE=\(expectedScope)", Paths.resticWrapper.path(percentEncoded: false),
            "stats", "--mode", "raw-data", "--json", "--no-lock"
        ]) { line in await output.append(line) }
        try Task.checkCancellation()
        guard result.status == 0 else {
            throw Failure.command(lastLine(result.errorOutput) ?? "restic exited \(result.status)")
        }
        return try decoder.decode(RepoStats.self, from: await output.data)
    }

    private actor StatsOutput {
        var data = Data()
        func append(_ line: String) { data.append(contentsOf: line.utf8) }
    }

    /// Changes between two snapshots, capped so a huge first backup cannot flood the UI.
    static func diff(from old: Snapshot, to new: Snapshot, limit: Int = 2000) async throws -> (changes: [DiffChange], total: Int) {
        let buffer = DiffBuffer()
        let args = (new.source?.options ?? []) + ["diff", old.id, new.id, "--json", "--no-lock"]
        let result = await Shell.stream(new.source?.binary ?? Paths.resticWrapper.path, args) { line in
            await buffer.append(line, limit: limit)
        }
        try Task.checkCancellation()
        guard result.status == 0 else {
            throw Failure.command(lastLine(result.errorOutput) ?? "restic exited \(result.status)")
        }
        return await buffer.result
    }

    private actor DiffBuffer {
        var result = (changes: [DiffChange](), total: 0)

        func append(_ line: String, limit: Int) {
            guard line.contains("\"message_type\":\"change\"") else { return }
            result.total += 1
            if result.changes.count < limit, let change = try? decoder.decode(DiffChange.self, from: Data(line.utf8)) {
                result.changes.append(change)
            }
        }
    }

    static func version() async -> String {
        let result = await Shell.run(Paths.config.resticBinary, ["version"])
        return result.output.split(separator: " ").dropFirst().first.map(String.init) ?? "unknown"
    }
}
