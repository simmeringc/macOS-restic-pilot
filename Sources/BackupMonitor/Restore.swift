import Foundation

/// One file or folder inside a snapshot, from `restic ls --json`.
struct SnapshotNode: Identifiable, Hashable, Decodable {
    let name: String
    let type: String
    let path: String
    let size: Int64?
    let mtime: Date
    var id: String { path }
    var isDirectory: Bool { type == "dir" }
    /// Sort key that puts folders (no size) before every file.
    var sortSize: Int64 { size ?? -1 }
}

/// `restic restore --json` progress and summary lines.
struct RestoreProgress: Decodable, Sendable {
    var percentDone: Double?
    var totalFiles: Int?
    var filesRestored: Int?
    var totalBytes: Int64?
    var bytesRestored: Int64?
    var filesSkipped: Int?
    var messageType: String?
}

/// Consume each event in order. Progress goes to stdout, while per-file errors and the final
/// diagnostic normally go to stderr. Some wrappers forward both on the same stream.
@MainActor
final class RestoreOutput {
    private(set) var progress: RestoreProgress?
    private(set) var errors: [String] = []
    private(set) var exitMessage: String?

    func consume(_ line: String) {
        let data = Data(line.utf8)
        guard let event = try? Restic.decoder.decode(RestoreProgress.self, from: data) else { return }
        switch event.messageType {
        case "status", "summary":
            guard progress?.messageType != "summary" else { return }
            progress = event
            if event.messageType == "summary", let skipped = event.filesSkipped, skipped > 0 {
                errors.append("\(skipped) existing file\(skipped == 1 ? " was" : "s were") skipped to prevent overwriting.")
            }
        case "error", "exit_error":
            let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            let message = (object?["error"] as? [String: Any])?["message"] as? String ?? object?["message"] as? String ?? line
            if event.messageType == "exit_error" { exitMessage = message }
            else { errors.append((object?["item"] as? String).map { "\($0): \(message)" } ?? message) }
        default: break
        }
    }
}

extension Restic {
    /// Only restore into an exclusively created directory. Never replace a file that arrives
    /// later, including while restic is waiting for the repository lock.
    static func restoreArguments(snapshot: Snapshot, directory: String, items: [SnapshotNode], destination: URL) -> [String] {
        ["restore", "\(snapshot.id):\(directory)", "--target", destination.path(percentEncoded: false),
         "--overwrite", "never", "--json", "--retry-lock", "2m"]
            + items.flatMap { ["--include", "/" + escapeGlob($0.name)] }
    }

    @MainActor
    static func restore(snapshot: Snapshot, directory: String, items: [SnapshotNode], destination: URL,
                        onProgress: @escaping @MainActor (RestoreProgress) -> Void) async -> (Shell.Result, RestoreOutput) {
        let args = restoreArguments(snapshot: snapshot, directory: directory, items: items, destination: destination)
        let output = RestoreOutput()
        let result = await Shell.stream(snapshot.source?.binary ?? Paths.resticWrapper.path,
                                        (snapshot.source?.options ?? []) + args) { @MainActor line in
            output.consume(line)
            if let progress = output.progress { onProgress(progress) }
        }
        let sawSummary = output.progress?.messageType == "summary"
        for line in result.errorOutput.split(separator: "\n") { output.consume(String(line)) }
        if !sawSummary, let final = output.progress, final.messageType == "summary" { onProgress(final) }
        return (result, output)
    }

    nonisolated static func normalizePath(_ path: String) -> String {
        var normalized = path
        while normalized.count > 1 && normalized.hasSuffix("/") { normalized.removeLast() }
        return normalized
    }

    /// The immediate children of `directory` in a snapshot. `exists` is false when the snapshot
    /// does not contain the folder, which restic reports as an empty listing.
    static func list(_ snapshot: Snapshot, directory: String) async throws -> (exists: Bool, children: [SnapshotNode]) {
        let directory = normalizePath(directory)
        let data = try await run(["ls", snapshot.id, directory], source: snapshot.source)
        try Task.checkCancellation()
        var exists = directory == "/"
        var children: [SnapshotNode] = []
        for line in String(decoding: data, as: UTF8.self).split(separator: "\n") where line.contains("\"message_type\":\"node\"") {
            let node = try decoder.decode(SnapshotNode.self, from: Data(line.utf8))
            if node.path == directory { exists = true }
            if node.path != directory && (node.path as NSString).deletingLastPathComponent == directory { children.append(node) }
        }
        return (exists, children)
    }

    /// Files and bytes under a folder in a snapshot (`ls --recursive`), reported while counting.
    /// Folder listings come from restic's local cache; B2 is only asked for the file list.
    static func measure(_ snapshot: Snapshot, path: String, scope: String,
                        progress: @escaping @Sendable (Int, Int64) -> Void) async throws -> (files: Int, bytes: Int64) {
        struct Entry: Decodable { let type: String?; let size: Int64? }
        // Shell.stream awaits each line before the next, so only one line touches this at a time.
        final class Tally: @unchecked Sendable { var files = 0; var bytes: Int64 = 0 }
        let tally = Tally()
        let result = await Shell.stream(snapshot.source?.binary ?? Paths.resticWrapper.path(percentEncoded: false),
                                        (snapshot.source?.options ?? []) + ["ls", "--recursive", snapshot.id, path, "--json", "--no-lock"],
                                        environment: snapshot.source == nil ? ["BM_EXPECTED_SCOPE": scope] : [:]) { line in
            guard line.contains("\"type\":\"file\""),
                  let entry = try? JSONDecoder().decode(Entry.self, from: Data(line.utf8)) else { return }
            tally.files += 1
            tally.bytes += entry.size ?? 0
            if tally.files % 2000 == 0 { progress(tally.files, tally.bytes) }
        }
        try Task.checkCancellation()
        guard result.status == 0 else { throw Failure.command(lastLine(result.errorOutput) ?? "restic exited \(result.status)") }
        return (tally.files, tally.bytes)
    }

    /// restic include patterns are globs: escape the characters that would match other names.
    static func escapeGlob(_ name: String) -> String {
        var escaped = ""
        for character in name {
            if "\\*?[]".contains(character) { escaped.append("\\") }
            escaped.append(character)
        }
        return escaped
    }

    static func lastLine(_ text: String) -> String? {
        text.split(separator: "\n").last.map(String.init)
    }
}

/// Only the last subscriber leaving cancels a shared recursive listing. Never cache
/// errors or partial counts. Snapshot contents are immutable, so reuse successful totals.
@MainActor
final class FolderMeasurements {
    static let shared = FolderMeasurements()
    typealias Total = (files: Int, bytes: Int64)
    private struct Key: Hashable {
        let scope: String
        let source: LocalArchive?
        let snapshotID: String
        let path: String
    }
    private struct Listener {
        let progress: @MainActor (Int, Int64) -> Void
        let continuation: CheckedContinuation<Total, Error>
    }
    @MainActor private final class Request {
        var listeners: [UUID: Listener] = [:]
        var task: Task<Void, Never>?
    }
    private var pending: [Key: Request] = [:]
    private var cache: [Key: Total] = [:]

    func measure(_ snapshot: Snapshot, path: String, scope: String,
                 progress: @escaping @MainActor (Int, Int64) -> Void = { _, _ in }) async throws -> Total {
        try Task.checkCancellation()
        let key = Key(scope: scope, source: snapshot.source, snapshotID: snapshot.id, path: path)
        if let total = cache[key] { return total }
        let id = UUID()
        let total: Total = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let request = pending[key] ?? Request()
                request.listeners[id] = Listener(progress: progress, continuation: continuation)
                guard pending[key] == nil else { return }
                pending[key] = request
                request.task = Task {
                    let result: Result<Total, Error>
                    do {
                        try await Task.sleep(for: .milliseconds(220))
                        let value = try await Restic.measure(snapshot, path: path, scope: scope) { files, bytes in
                            Task { @MainActor in
                                guard self.pending[key] === request else { return }
                                for listener in request.listeners.values { listener.progress(files, bytes) }
                            }
                        }
                        result = .success(value)
                    } catch { result = .failure(error) }
                    guard pending[key] === request else { return }
                    pending[key] = nil
                    if case .success(let value) = result {
                        if cache.count >= 256, let victim = cache.keys.first { cache[victim] = nil }
                        cache[key] = value
                    }
                    for listener in request.listeners.values { listener.continuation.resume(with: result) }
                }
            }
        } onCancel: {
            Task { @MainActor in
                guard let request = self.pending[key], let listener = request.listeners.removeValue(forKey: id) else { return }
                listener.continuation.resume(throwing: CancellationError())
                if request.listeners.isEmpty {
                    self.pending[key] = nil
                    request.task?.cancel()
                }
            }
        }
        try Task.checkCancellation()
        return total
    }
}

/// The versions of one file across snapshots: each distinct (modified time, size) once, with the
/// snapshots that hold it.
struct FileVersion: Identifiable, Hashable {
    let modified: Date
    let size: Int64
    var snapshots: [Snapshot]
    var id: String { "\(modified.timeIntervalSince1970)-\(size)" }
    var newest: Snapshot { snapshots.max { $0.time < $1.time }! }
    var oldest: Snapshot { snapshots.min { $0.time < $1.time }! }
}

enum VersionSearch {
    static func run(path: String, in snapshots: [Snapshot],
                    progress: @escaping @MainActor (Int, Int, [FileVersion]) -> Void) async {
        var versions: [String: FileVersion] = [:]
        var checked = 0, failed = 0
        await Restic.findBatches(pattern: Restic.escapeGlob(path), in: snapshots) { batch, matches in
            checked += batch.count
            if let matches {
                for snapshot in batch {
                    guard let node = matches[snapshot.id]?.first(where: { $0.path == path && $0.type != "dir" }) else { continue }
                    guard let modified = node.mtime.flatMap(Restic.parseDate), node.type != nil else { failed += 1; continue }
                    let version = FileVersion(modified: modified, size: node.size ?? 0, snapshots: [])
                    versions[version.id, default: version].snapshots.append(snapshot)
                }
            } else { failed += batch.count }
            let sorted = versions.values.sorted { $0.modified > $1.modified }
            await progress(checked, failed, sorted)
            return true
        }
    }
}

/// One restore: what to restore, where to, and how it is going.
@Observable @MainActor
final class RestoreJob: Identifiable {
    enum Phase: Equatable { case measuring, ready, restoring, finished, stopped, failed(String) }

    let id = UUID()
    let snapshot: Snapshot
    let origin: String
    private let statusLogURL: URL
    private let currentScope: @Sendable () -> String
    let directory: String
    let items: [SnapshotNode]
    var phase: Phase = .measuring
    var files = 0
    var bytes: Int64 = 0
    var destination: URL
    private(set) var reservedDestination = false
    var progress: RestoreProgress?
    var errors: [String] = []
    var finishedAt: Date?
    private var startedAt = Date.now
    private var task: Task<Void, Never>?

    /// `measured` skips measuring again when the size is already known.
    init(snapshot: Snapshot, directory: String, items: [SnapshotNode], measured: (files: Int, bytes: Int64)? = nil,
         originScope: String = Paths.config.scope, statusLogURL: URL = Paths.statusLog,
         currentScope: @escaping @Sendable () -> String = { Paths.config.scope },
         destinationParent: URL = Paths.home.appending(path: "Downloads")) {
        self.origin = originScope
        self.statusLogURL = statusLogURL
        self.currentScope = currentScope
        self.snapshot = snapshot
        self.directory = directory
        self.items = items
        destination = Self.defaultDestination(for: snapshot, in: destinationParent)
        if let measured {
            files = measured.files
            bytes = measured.bytes
            phase = .ready
        }
    }

    var title: String {
        items.count == 1 ? items[0].name : "\(items.count) items"
    }

    /// A new folder named for the snapshot, so a restore never overwrites anything:
    /// `~/Downloads/2026-10-07_restore-c3b67e1c`, then `-2`, `-3`.
    static func defaultDestination(for snapshot: Snapshot, in parent: URL) -> URL {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        let base = "\(formatter.string(from: snapshot.time))_restore-\(snapshot.shortID)"
        var candidate = parent.appending(path: base)
        var number = 2
        while FileManager.default.fileExists(atPath: candidate.path(percentEncoded: false)) {
            candidate = parent.appending(path: "\(base)-\(number)")
            number += 1
        }
        return candidate
    }

    func chooseParent(_ parent: URL) {
        destination = Self.defaultDestination(for: snapshot, in: parent)
    }

    /// No intermediate directories. The final mkdir must fail if another operation got here first.
    nonisolated static func reserve(_ destination: URL) throws {
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
    }

    /// Free space on the volume the restore writes to, which may not be the startup disk.
    var freeSpace: Int64? {
        (try? destination.deletingLastPathComponent()
            .resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?.volumeAvailableCapacityForImportantUsage
    }

    func measure() {
        task?.cancel()
        phase = .measuring
        task = Task {
            var files = 0
            var bytes: Int64 = 0
            for item in items {
                if item.isDirectory {
                    let base = (files, bytes)
                    do {
                        let result = try await FolderMeasurements.shared.measure(snapshot, path: item.path, scope: origin) { count, size in
                            guard self.phase == .measuring, base.0 + count > self.files else { return }
                            self.files = base.0 + count
                            self.bytes = base.1 + size
                        }
                        files += result.files
                        bytes += result.bytes
                    } catch is CancellationError {
                        return
                    } catch {
                        guard !Task.isCancelled else { return }
                        phase = .failed("Couldn't measure \(item.name): \(error.localizedDescription)")
                        return
                    }
                } else {
                    files += 1
                    bytes += item.size ?? 0
                }
                self.files = files
                self.bytes = bytes
            }
            phase = .ready
        }
    }

    func start() {
        guard origin == currentScope() else { phase = .failed("Destination changed. Reopen Restore."); return }
        guard phase == .ready, !items.isEmpty,
              items.allSatisfy({ !["", ".", ".."].contains($0.name) && !$0.name.contains("/") }) else { return }
        if let freeSpace, bytes > freeSpace { phase = .failed("There is no longer enough free space. Choose another folder."); return }
        do {
            try Self.reserve(destination)
            reservedDestination = true
        } catch CocoaError.fileWriteFileExists {
            phase = .failed("This folder already exists. Nothing was changed. Reopen Restore to choose a new folder.")
            return
        } catch {
            phase = .failed("Couldn't create the restore folder. \(error.localizedDescription)")
            return
        }
        phase = .restoring
        startedAt = .now
        progress = RestoreProgress(percentDone: 0, totalFiles: files, filesRestored: 0, totalBytes: bytes, bytesRestored: 0)
        Self.current = self
        task = Task {
            let (result, output) = await Restic.restore(snapshot: snapshot, directory: directory, items: items, destination: destination) {
                self.progress = $0
            }
            await finish(status: result.status, output: output, stderr: result.errorOutput)
        }
    }

    /// The restore running now, so quitting the app can stop it instead of orphaning restic.
    static weak var current: RestoreJob?

    func stop() {
        task?.cancel()
        if phase == .measuring { phase = .stopped }
    }

    /// Called as the app quits: stops restic and records it, since `finish` will not run.
    func stopForQuit() {
        guard phase == .restoring else { return }
        task?.cancel()
        phase = .stopped
        record("WARN", "stopped because macOS Restic Pilot quit")
    }

    private var logSummary: String {
        "restore \(snapshot.source == nil ? "" : "local ")\(items.count) item\(items.count == 1 ? "" : "s") from \(snapshot.shortID) to \((destination.path(percentEncoded: false) as NSString).abbreviatingWithTildeInPath)"
    }

    private var elapsed: Int { Int(Date.now.timeIntervalSince(startedAt)) }

    private func record(_ outcome: String, _ reason: String? = nil) {
        var detail = "\(logSummary)  \(progress?.bytesRestored ?? 0) bytes  \(elapsed)s"
        if let reason { detail += "  \"\(reason.replacingOccurrences(of: "\"", with: "'"))\"" }
        RestoreLog.write(outcome, detail, to: statusLogURL)
    }

    /// Check the actual destination off the main actor. A dangling symlink is a restored item too.
    nonisolated static func validationFailure(summary: RestoreProgress?, items: [SnapshotNode],
                                              destination: URL, expectedFiles: Int) async -> String? {
        guard let summary, summary.messageType == "summary" else {
            return "restic exited without reporting a restore summary. Check the destination folder before assuming files were restored."
        }
        let restored = summary.filesRestored ?? 0
        let skipped = summary.filesSkipped ?? 0
        guard restored >= 0, skipped >= 0 else {
            return "restic reported invalid file counts. Check the destination folder before retrying."
        }
        for item in items {
            if Task.isCancelled { return nil }
            let url = destination.appending(path: item.name, directoryHint: .notDirectory)
            var info = stat()
            guard lstat(url.path(percentEncoded: false), &info) == 0 else {
                return "Couldn’t find “\(item.name)” in the restore folder. Check the destination before retrying."
            }
            guard item.isDirectory == ((info.st_mode & S_IFMT) == S_IFDIR) else {
                return "“\(item.name)” has a different type in the restore folder. Check the destination before retrying."
            }
        }
        if restored == 0 && skipped == 0 && (expectedFiles > 0 || items.contains(where: { !$0.isDirectory })) {
            return "restic reported no files restored or skipped. Check the destination folder before retrying."
        }
        return nil
    }

    /// restic restore exits 1 both when nothing could be done and when some files failed; the
    /// per-file error lines and the restored count tell the two apart.
    private func finish(status: Int32, output: RestoreOutput, stderr: String) async {
        let failure = status == 0 ? await Self.validationFailure(summary: output.progress, items: items,
                                                                 destination: destination, expectedFiles: files) : nil
        finishedAt = .now
        guard phase == .restoring else { return } // A quit already recorded the interruption.
        errors = output.errors
        let partial = !errors.isEmpty && (output.progress?.filesRestored ?? 0) > 0
        if Task.isCancelled {
            phase = .stopped
            record("WARN", "stopped before finishing")
        } else if let failure {
            phase = .failed(failure)
            record("FAIL", failure)
        } else if status == 0 && errors.isEmpty {
            phase = .finished
            record("OK  ")
        } else if status == 0 || (status == 1 && partial) {
            phase = .finished
            record("WARN", "\(errors.count) restore issue\(errors.count == 1 ? "" : "s")")
        } else {
            let detail = [output.exitMessage, errors.last, Restic.lastLine(stderr)]
                .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
                .first { !$0.isEmpty }
            let reason = status == 11
                ? "The repository is locked by another operation. Try again once it finishes." + (detail.map { " " + $0 } ?? "")
                : detail ?? "restic exited \(status)"
            phase = .failed(reason)
            record("FAIL", reason)
        }
    }
}

struct RecentRestore: Identifiable {
    let id: String
    let scope: String
    let date: Date
    let summary: String
    let destination: URL?

    @MainActor init?(job: RestoreJob) {
        guard job.phase == .finished, let finished = job.finishedAt else { return nil }
        id = job.id.uuidString
        scope = job.origin
        date = finished
        summary = "\(job.title) · \(job.snapshot.shortID)" + (job.errors.isEmpty ? "" : " · Finished with issues")
        destination = job.destination
    }

    private init(record: RunRecord, scope: String, home: URL) {
        id = record.id
        self.scope = scope
        date = record.date
        summary = record.summary
        // The delimiter is the byte count and duration. Folder names may contain double spaces.
        guard record.outcome != .fail,
              let start = record.detail.range(of: " to "),
              let end = record.detail.range(of: #"  [0-9]+ bytes  [0-9]+s(?:  "|$)"#, options: .regularExpression,
                                            range: start.upperBound..<record.detail.endIndex) else {
            destination = nil
            return
        }
        let path = String(record.detail[start.upperBound..<end.lowerBound])
        if path.hasPrefix("~/") { destination = home.appending(path: String(path.dropFirst(2))) }
        else if path.hasPrefix("/") { destination = URL(filePath: path) }
        else { destination = nil }
    }

    var available: Bool {
        guard let destination else { return false }
        var directory: ObjCBool = false
        return FileManager.default.fileExists(atPath: destination.path, isDirectory: &directory) && directory.boolValue
    }

    static func entries(runs: [RunRecord], session: [RecentRestore], scope: String, home: URL = Paths.home) -> [RecentRestore] {
        let current = session.filter { $0.scope == scope }
        let logged = runs.filter { $0.kind == .restore }.map { RecentRestore(record: $0, scope: scope, home: home) }
        let unique = logged.filter { entry in
            !current.contains { live in
                live.destination?.path == entry.destination?.path && abs(live.date.timeIntervalSince(entry.date)) < 60
            }
        }
        return Array((current + unique).sorted { $0.date > $1.date }.prefix(20))
    }
}

/// Restores are recorded in status.log beside the backup events, so Activity shows them.
enum RestoreLog {
    static func write(_ outcome: String, _ detail: String, to url: URL = Paths.statusLog) {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        let line = "\(formatter.string(from: .now)) \(outcome) \(detail)\n"
        // Append mode, so a line from the backup script written at the same moment is never overwritten.
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard let file = fopen(url.path(percentEncoded: false), "a") else { return }
        fputs(line, file)
        fclose(file)
    }
}
