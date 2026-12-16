import CryptoKit
import Foundation

struct RecoveryDrillRecord: Codable, Identifiable, Sendable {
    enum Status: String, Codable, Sendable { case passed, warning, failed }
    enum Outcome: Codable, Sendable, Equatable {
        case matched, localChanged, mismatch, missingInSnapshot, unreadableLocal, restoreError(String)
    }

    struct FileResult: Codable, Identifiable, Sendable {
        let id: UUID
        let path: String
        let outcome: Outcome
        let bytesRestored: Int64
        let duration: TimeInterval
        let localDigest: String?
        let restoredDigest: String?
    }

    let id: UUID
    let date: Date
    let snapshotID: String
    let duration: TimeInterval
    let files: [FileResult]
    var verified: Int { files.count { $0.outcome == .matched } }
    var status: Status {
        guard verified > 0 else { return .failed }
        for file in files {
            switch file.outcome {
            case .restoreError, .mismatch: return .failed
            default: break
            }
        }
        return verified == files.count ? .passed : .warning
    }
}

struct RecoveryDrill: Sendable {
    typealias Record = RecoveryDrillRecord
    /// Return false only when the repository positively reports the path absent.
    typealias Runner = @Sendable (Snapshot, URL, URL, String) async throws -> Bool
    let storage: URL
    let temporaryDirectory: URL
    let runner: Runner

    init(storage: URL = RecoveryStorage.root.appending(path: "drills"),
         temporaryDirectory: URL = FileManager.default.temporaryDirectory,
         runner: @escaping Runner = Self.restore) {
        self.storage = storage
        self.temporaryDirectory = temporaryDirectory
        self.runner = runner
    }

    private func file(_ scope: String) throws -> URL {
        guard scope.wholeMatch(of: /[0-9a-f]{64}/) != nil else { throw CocoaError(.fileWriteInvalidFileName) }
        return storage.appending(path: "\(scope).json")
    }

    func history(scope: String) throws -> [Record] {
        try RecoveryStorage.read([Record].self, from: file(scope)) ?? []
    }

    func save(_ record: Record, scope: String) throws {
        let previous = try history(scope: scope)
        try RecoveryStorage.write([record] + previous.prefix(49), to: file(scope))
    }

    static func sample(config: BackupConfig, settings: CoverageSettings) async throws -> [URL] {
        let limit = max(1, min(config.restoreTestFiles, 5))
        let preferred = URL(filePath: config.restoreTestDirectory)
        let roots = settings.roots
        let usePreferred = preferred.path != settings.home.appending(path: ".config").path || roots.isEmpty ||
            roots.contains { CoverageSettings.isWithin(preferred.path, root: $0.path) }
        let rules = settings.rules
        var files: [URL] = []
        for root in (usePreferred ? [preferred] : []) + roots {
            try Task.checkCancellation()
            guard let walk = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isDirectoryKey],
                                                            options: [.skipsPackageDescendants], errorHandler: { _, _ in true }) else { continue }
            while let url = walk.nextObject() as? URL {
                try Task.checkCancellation()
                if rules.decidingRule(forPath: url.path) != nil {
                    if url.hasDirectoryPath { walk.skipDescendants() }
                    continue
                }
                var info = stat()
                guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
                      (1...25_000_000).contains(info.st_size), access(url.path, R_OK) == 0,
                      !files.contains(url) else { continue }
                files.append(url)
                if files.count == limit { return files }
            }
        }
        return files
    }

    func run(snapshot: Snapshot, scope: String, files: [URL],
             progress: @escaping @MainActor @Sendable (Int, URL) -> Void = { _, _ in }) async throws -> Record {
        _ = try file(scope)
        let started = Date.now
        let folder = temporaryDirectory.appending(path: "recovery-drill-\(UUID().uuidString)")
        try RestoreJob.reserve(folder)
        defer { try? FileManager.default.removeItem(at: folder) }
        var results: [Record.FileResult] = []
        for (index, local) in files.enumerated() {
            try Task.checkCancellation()
            await progress(index, local)
            // Separate targets also cover equal basenames from different folders.
            let target = folder.appending(path: String(index))
            try RestoreJob.reserve(target)
            let result = try await compare(snapshot: snapshot, scope: scope, local: local, target: target)
            results.append(result)
            // Large user-selected files need only one temporary copy at a time.
            try FileManager.default.removeItem(at: target)
        }
        try Task.checkCancellation()
        let record = Record(id: UUID(), date: started, snapshotID: snapshot.shortID,
                            duration: Date.now.timeIntervalSince(started), files: results)
        try save(record, scope: scope)
        return record
    }

    private func compare(snapshot: Snapshot, scope: String, local: URL, target: URL) async throws -> Record.FileResult {
        let started = Date.now
        var original: Digest?
        var restored: Digest?
        func result(_ outcome: Record.Outcome) -> Record.FileResult {
            .init(id: UUID(), path: local.path, outcome: outcome, bytesRestored: restored?.bytes ?? 0,
                  duration: Date.now.timeIntervalSince(started), localDigest: original?.prefix, restoredDigest: restored?.prefix)
        }
        guard local.isFileURL, !["", ".", "..", "/"].contains(local.lastPathComponent),
              Self.readableFile(local) else { return result(.unreadableLocal) }
        do {
            guard try await runner(snapshot, local, target, scope) else { return result(.missingInSnapshot) }
            try Task.checkCancellation()
            restored = try Self.digest(target.appending(path: local.lastPathComponent))
        } catch {
            try Task.checkCancellation()
            return result(.restoreError(error.localizedDescription))
        }
        do { original = try Self.digest(local) }
        catch {
            try Task.checkCancellation()
            return result(.unreadableLocal)
        }
        guard let original, let restored else { return result(.unreadableLocal) }
        if original.hash == restored.hash { return result(.matched) }
        return result(original.modified > snapshot.time ? .localChanged : .mismatch)
    }

    private struct Digest {
        let hash: SHA256.Digest
        let bytes: Int64
        let modified: Date
        var prefix: String { hash.prefix(8).map { String(format: "%02x", $0) }.joined() }
    }

    private static func readableFile(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path, &info) == 0 && info.st_mode & S_IFMT == S_IFREG && access(url.path, R_OK) == 0
    }

    /// Never follow a snapshot symlink back to the original file and compare it to itself.
    private static func digest(_ url: URL) throws -> Digest {
        let descriptor = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard descriptor >= 0 else { throw CocoaError(.fileReadUnknown) }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { throw CocoaError(.fileReadUnknown) }
        var hash = SHA256()
        var count: Int64 = 0
        while let chunk = try handle.read(upToCount: 1024 * 1024), !chunk.isEmpty {
            try Task.checkCancellation()
            hash.update(data: chunk)
            count += Int64(chunk.count)
        }
        var end = stat()
        guard fstat(descriptor, &end) == 0, count == end.st_size,
              info.st_mtimespec.tv_sec == end.st_mtimespec.tv_sec,
              info.st_mtimespec.tv_nsec == end.st_mtimespec.tv_nsec else { throw CocoaError(.fileReadUnknown) }
        let modified = Date(timeIntervalSince1970: Double(end.st_mtimespec.tv_sec) + Double(end.st_mtimespec.tv_nsec) / 1e9)
        return Digest(hash: hash.finalize(), bytes: count, modified: modified)
    }

    private static func restore(_ snapshot: Snapshot, _ file: URL, _ target: URL, _ scope: String) async throws -> Bool {
        // Confirm the exact path first. A missing parent can also make "restore ID:parent" fail.
        let data: Data
        do {
            data = try await Restic.run(["ls", snapshot.id, file.path], source: snapshot.source, expectedScope: scope)
        } catch {
            throw Restic.Failure.command("Couldn’t read the snapshot. Check the repository and retry.")
        }
        try Task.checkCancellation()
        struct Event: Decodable { let messageType: String }
        var listedSnapshot = false
        for line in data.split(separator: 10) {
            let event = try Restic.decoder.decode(Event.self, from: Data(line))
            if event.messageType == "snapshot" { listedSnapshot = true }
            guard event.messageType == "node" else { continue }
            let node = try Restic.decoder.decode(SnapshotNode.self, from: Data(line))
            guard node.path == file.path else { continue }
            guard node.type == "file" else { return false }
            let summary = try await ScopedRestore.run(snapshot, file.deletingLastPathComponent().path, node, target, scope) { _ in }
            if let failure = await RestoreJob.validationFailure(summary: summary, items: [node], destination: target, expectedFiles: 1) {
                throw Restic.Failure.command(failure)
            }
            return true
        }
        guard listedSnapshot else { throw Restic.Failure.command("Incomplete snapshot listing.") }
        return false
    }
}
