import AppKit

/// Both recovery features store paths, so stage the private file before publishing it.
enum RecoveryStorage {
    static let root = Paths.home.appending(path: "Library/Application Support/Backup Monitor")

    static func read<T: Decodable>(_ type: T.Type, from url: URL) throws -> T? {
        do { return try JSONDecoder().decode(type, from: Data(contentsOf: url)) }
        catch CocoaError.fileReadNoSuchFile { return nil }
    }

    static func write(_ value: some Encodable, to url: URL) throws {
        let parent = url.deletingLastPathComponent()
        let manager = FileManager.default
        try manager.createDirectory(at: parent, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var info = stat()
        guard lstat(parent.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
              chmod(parent.path, 0o700) == 0 else { throw CocoaError(.fileWriteNoPermission) }
        let staged = parent.appending(path: ".\(UUID().uuidString).tmp")
        try JSONEncoder().encode(value).write(to: staged, options: .withoutOverwriting)
        defer { try? manager.removeItem(at: staged) }
        guard chmod(staged.path, 0o600) == 0, rename(staged.path, url.path) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }
}

/// The scheduled repository wrapper checks this scope again after reading settings.
enum ScopedRestore {
    typealias Runner = @MainActor (Snapshot, String, SnapshotNode, URL, String,
                                    @escaping @MainActor (RestoreProgress) -> Void) async throws -> RestoreProgress?

    @MainActor static func run(_ snapshot: Snapshot, _ directory: String, _ item: SnapshotNode,
                               _ destination: URL, _ scope: String,
                               _ progress: @escaping @MainActor (RestoreProgress) -> Void) async throws -> RestoreProgress? {
        let args = Restic.restoreArguments(snapshot: snapshot, directory: directory, items: [item], destination: destination)
        let output = RestoreOutput()
        let result = await Shell.stream(snapshot.source?.binary ?? Paths.resticWrapper.path,
                                        (snapshot.source?.options ?? []) + args,
                                        environment: snapshot.source == nil ? ["BM_EXPECTED_SCOPE": scope] : [:]) { @MainActor line in
            output.consume(line)
            if let event = output.progress { progress(event) }
        }
        try Task.checkCancellation()
        for line in result.errorOutput.split(separator: "\n") { output.consume(String(line)) }
        guard result.status == 0, output.errors.isEmpty, output.exitMessage == nil else {
            // Raw provider diagnostics may include signed URLs. Keep them out of saved state.
            throw Restic.Failure.command(result.status == 11 ? "The repository is locked. Try again later."
                : "Restore failed (exit \(result.status), \(output.errors.count) file issues). Check the repository and retry.")
        }
        return output.progress
    }
}

struct RestoreQueueEntry: Codable, Identifiable, Sendable {
    enum Status: Codable, Sendable, Equatable {
        case queued, restoring, paused, completed, failed(String), cancelled
        var pending: Bool { self == .queued || self == .paused || self == .restoring }
    }

    struct Origin: Codable, Sendable {
        let id: String
        let shortID: String
        let time: Date
        let hostname: String
        let archiveFolder: URL?
        let passwordFile: URL?

        func snapshot(binary: String) throws -> Snapshot {
            var source: LocalArchive?
            if archiveFolder != nil || passwordFile != nil {
                guard let archiveFolder, let passwordFile, archiveFolder.isFileURL, passwordFile.isFileURL else {
                    throw Restic.Failure.command("The local archive settings are incomplete.")
                }
                source = LocalArchive(folder: archiveFolder, passwordFile: passwordFile, binary: binary)
            }
            return Snapshot(source: source, id: id, shortID: shortID, time: time, hostname: hostname,
                            paths: [], tags: nil, summary: nil)
        }
    }

    struct Item: Codable, Sendable {
        let name: String
        let type: String
        let path: String
        let size: Int64?
        let mtime: Date
        var node: SnapshotNode { SnapshotNode(name: name, type: type, path: path, size: size, mtime: mtime) }
    }

    let id: UUID
    let scope: String
    let snapshot: Origin
    let directory: String
    let item: Item
    let destinationParent: URL
    var destination: URL?
    private var reservedInode: UInt64?
    var reservedByQueue = false
    var status: Status = .queued
    var filesRestored = 0
    var bytesRestored: Int64 = 0
    var totalBytes: Int64
    let createdAt: Date
    var updatedAt: Date

    init(scope: String, snapshot: Snapshot, directory: String, node: SnapshotNode, parent: URL) {
        id = UUID()
        self.scope = scope
        self.snapshot = Origin(id: snapshot.id, shortID: snapshot.shortID, time: snapshot.time, hostname: snapshot.hostname,
                               archiveFolder: snapshot.source?.folder, passwordFile: snapshot.source?.passwordFile)
        self.directory = directory
        item = Item(name: node.name, type: node.type, path: node.path, size: node.size, mtime: node.mtime)
        destinationParent = parent.standardizedFileURL
        totalBytes = node.size ?? 0
        createdAt = .now
        updatedAt = createdAt
    }

    /// A persisted path alone is insufficient. A user may have replaced the directory
    /// while the app was closed. The marker is retired before publishing a completed item.
    private func marker(in folder: URL) -> URL { folder.appending(path: ".restore-\(id.uuidString)") }

    mutating func reserve(_ folder: URL) throws {
        try RestoreJob.reserve(folder)
        do { try Data().write(to: marker(in: folder), options: .withoutOverwriting) }
        catch {
            _ = rmdir(folder.path) // Only if still empty.
            throw error
        }
        var info = stat()
        guard lstat(folder.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else {
            throw Restic.Failure.command("The restore folder changed.")
        }
        destination = folder
        reservedInode = info.st_ino
        reservedByQueue = true
    }

    private func owns(_ folder: URL) -> Bool {
        var info = stat()
        return reservedByQueue && status != .completed && folder.isFileURL && destinationParent.isFileURL
            && folder.path == folder.standardizedFileURL.path
            && folder.deletingLastPathComponent().path == destinationParent.standardizedFileURL.path
            && folder.standardizedFileURL.path != destinationParent.standardizedFileURL.path
            && lstat(folder.path, &info) == 0 && info.st_mode & S_IFMT == S_IFDIR && info.st_ino == reservedInode
            && lstat(marker(in: folder).path, &info) == 0 && info.st_mode & S_IFMT == S_IFREG
    }

    mutating func complete() throws {
        guard let destination, owns(destination) else { throw Restic.Failure.command("The restore folder changed.") }
        try FileManager.default.removeItem(at: marker(in: destination))
        reservedByQueue = false
        status = .completed
    }

    func cleanPartial() async throws {
        guard let destination, owns(destination) else { return }
        try FileManager.default.removeItem(at: destination)
    }
}

@Observable @MainActor
final class RestoreQueue: NSObject {
    static let shared = RestoreQueue()
    typealias Entry = RestoreQueueEntry
    private(set) var entries: [Entry] = []
    private(set) var storageError: String?
    private(set) var activeID: UUID?
    private var worker: Task<Void, Never>?
    private let fileURL: URL
    private let statusLogURL: URL?
    private let config: () -> BackupConfig
    private let freeSpace: (URL) -> Int64?
    private let runner: ScopedRestore.Runner
    private let measure: @MainActor (Snapshot, String, String) async throws -> FolderMeasurements.Total
    var running: Bool { worker != nil }
    var pendingCount: Int { entries.count { $0.status.pending } }

    init(fileURL: URL = RecoveryStorage.root.appending(path: "restore-queue.json"), statusLogURL: URL? = nil,
         notifications: NotificationCenter = .default,
         config: @escaping () -> BackupConfig = { Paths.config },
         freeSpace: @escaping (URL) -> Int64? = {
             (try? $0.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?.volumeAvailableCapacityForImportantUsage
         },
         measure: @escaping @MainActor (Snapshot, String, String) async throws -> FolderMeasurements.Total = {
             do { return try await FolderMeasurements.shared.measure($0, path: $1, scope: $2) }
             catch { throw Restic.Failure.command("Couldn’t measure this folder. Check the repository and retry.") }
         }, runner: @escaping ScopedRestore.Runner = ScopedRestore.run) {
        self.fileURL = fileURL
        self.statusLogURL = statusLogURL
        self.config = config
        self.freeSpace = freeSpace
        self.measure = measure
        self.runner = runner
        super.init()
        reload()
        notifications.addObserver(self, selector: #selector(terminating(_:)), name: NSApplication.willTerminateNotification, object: nil)
    }

    func reload() {
        guard !running else { return }
        do {
            let saved = try RecoveryStorage.read([Entry].self, from: fileURL) ?? []
            guard Set(saved.map(\.id)).count == saved.count else { throw CocoaError(.fileReadCorruptFile) }
            entries = saved
            storageError = nil
            if saved.contains(where: { $0.status == .restoring }) {
                for i in entries.indices where entries[i].status == .restoring {
                    entries[i].status = .paused
                    entries[i].updatedAt = .now
                }
                checkpoint()
            }
        } catch { storageError = "Couldn’t read the restore queue. \(error.localizedDescription)" }
    }

    @discardableResult private func checkpoint() -> Bool {
        do {
            try RecoveryStorage.write(entries, to: fileURL)
            storageError = nil
            return true
        } catch {
            storageError = "Couldn’t save the restore queue. \(error.localizedDescription)"
            return false
        }
    }

    func enqueue(scope: String, snapshot: Snapshot, directory: String, items: [SnapshotNode], parent: URL) {
        guard storageError == nil else { return }
        entries += items.map { Entry(scope: scope, snapshot: snapshot, directory: directory, node: $0, parent: parent) }
        checkpoint()
    }

    func clearCompleted() {
        guard storageError == nil else { return }
        entries.removeAll { $0.status == .completed }
        checkpoint()
    }

    func remove(_ id: UUID) {
        guard storageError == nil, activeID != id else { return }
        entries.removeAll { $0.id == id && $0.status == .cancelled && !$0.reservedByQueue }
        checkpoint()
    }

    func retry(_ id: UUID) {
        guard storageError == nil, let i = index(id), case .failed = entries[i].status else { return }
        entries[i].status = .queued
        entries[i].updatedAt = .now
        if checkpoint() { start() }
    }

    func start() {
        guard !running, storageError == nil, pendingCount > 0 else { return }
        worker = Task {
            defer { activeID = nil; worker = nil }
            while !Task.isCancelled, storageError == nil,
                  let next = entries.first(where: { $0.status.pending }) {
                activeID = next.id
                await process(next)
            }
        }
    }

    func waitUntilIdle() async { await worker?.value }

    @objc private func terminating(_ notification: Notification) { pause() }

    func pause() {
        worker?.cancel()
        guard let activeID, let i = index(activeID), entries[i].status.pending else { return }
        // Synchronous checkpoint also covers quit, when the worker may never return.
        entries[i].status = .paused
        entries[i].updatedAt = .now
        checkpoint()
    }

    func cancel(_ id: UUID) async {
        guard storageError == nil, let i = index(id), entries[i].status != .completed else { return }
        entries[i].status = .cancelled
        entries[i].updatedAt = .now
        if activeID == id {
            worker?.cancel()
            checkpoint()
            await waitUntilIdle()
        } else {
            let entry = entries[i]
            checkpoint()
            await discard(entry)
        }
    }

    private func index(_ id: UUID) -> Int? { entries.firstIndex { $0.id == id } }

    private func discard(_ entry: Entry) async {
        guard entry.reservedByQueue else { return }
        do {
            try await entry.cleanPartial()
            guard let i = index(entry.id) else { return }
            entries[i].reservedByQueue = false
            entries[i].destination = nil
            entries[i].filesRestored = 0
            entries[i].bytesRestored = 0
        } catch {
            guard let i = index(entry.id) else { return }
            entries[i].status = .failed("Couldn’t remove the partial restore. \(error.localizedDescription)")
        }
        checkpoint()
    }

    private func process(_ entry: Entry) async {
        let started = Date.now
        let id = entry.id
        guard let first = index(id) else { return }
        entries[first].status = .restoring
        entries[first].filesRestored = 0
        entries[first].bytesRestored = 0
        entries[first].updatedAt = started
        guard checkpoint() else { entries[first].status = .paused; return }
        do {
            let current = config()
            guard current.scope == entry.scope else { throw Restic.Failure.command("Repository or Mac changed. Switch back and retry.") }
            if entry.reservedByQueue { try await entry.cleanPartial() }
            try Task.checkCancellation()
            guard let i = index(id) else { return }
            entries[i].destination = nil
            entries[i].reservedByQueue = false
            let snapshot = try entry.snapshot.snapshot(binary: current.resticBinary)
            let node = entry.item.node
            guard entry.destinationParent.isFileURL, !["", ".", ".."].contains(node.name),
                  !node.name.contains("/"), !node.name.contains("\0"),
                  !snapshot.id.hasPrefix("-"), !snapshot.id.isEmpty, entry.directory.hasPrefix("/"),
                  snapshot.shortID.wholeMatch(of: /[a-zA-Z0-9_-]+/) != nil else {
                throw Restic.Failure.command("Invalid restore destination or file name.")
            }
            let total: FolderMeasurements.Total = node.isDirectory ? try await measure(snapshot, node.path, entry.scope) : (1, node.size ?? 0)
            try Task.checkCancellation()
            guard let j = index(id) else { return }
            entries[j].totalBytes = total.bytes
            guard config().scope == entry.scope else { throw Restic.Failure.command("Repository or Mac changed. Switch back and retry.") }
            guard let free = freeSpace(entry.destinationParent), free >= total.bytes else {
                throw Restic.Failure.command("Cannot confirm enough free space for \(Format.bytes(total.bytes)). Check the destination volume.")
            }
            let folder = RestoreJob.defaultDestination(for: snapshot, in: entry.destinationParent)
            try entries[j].reserve(folder)
            guard checkpoint() else { entries[j].status = .paused; return }
            let summary = try await runner(snapshot, entry.directory, node, folder, entry.scope) { [weak self] event in
                self?.update(id, event)
            }
            try Task.checkCancellation()
            if let reason = await RestoreJob.validationFailure(summary: summary, items: [node], destination: folder, expectedFiles: total.files) {
                throw Restic.Failure.command(reason)
            }
            try Task.checkCancellation()
            guard let summary, (summary.filesSkipped ?? 0) == 0 else {
                throw Restic.Failure.command("Some files were skipped. Retry in a new folder.")
            }
            if node.type == "file" || node.type == "symlink" {
                var info = stat()
                let expected = node.type == "file" ? S_IFREG : S_IFLNK
                guard lstat(folder.appending(path: node.name).path, &info) == 0, info.st_mode & S_IFMT == expected else {
                    throw Restic.Failure.command("The restored file has a different type. Check the destination before retrying.")
                }
            }
            update(id, summary)
            guard let k = index(id) else { return }
            try entries[k].complete()
            entries[k].updatedAt = .now
            if checkpoint() {
                let path = (folder.path as NSString).abbreviatingWithTildeInPath
                let seconds = Int(Date.now.timeIntervalSince(started))
                let detail = "restore \(snapshot.source == nil ? "" : "local ")1 item from \(snapshot.shortID) to \(path)  \(entries[k].bytesRestored) bytes  \(seconds)s"
                RestoreLog.write("OK  ", detail.components(separatedBy: .newlines).joined(separator: " "),
                                 to: statusLogURL ?? Paths.Scoped(home: Paths.home, scope: entry.scope).statusLog)
            }
        } catch {
            guard let i = index(id) else { return }
            if Task.isCancelled {
                await discard(entries[i])
            } else {
                entries[i].status = .failed(error.localizedDescription)
                entries[i].updatedAt = .now
                checkpoint()
            }
        }
    }

    private func update(_ id: UUID, _ event: RestoreProgress) {
        guard let i = index(id), entries[i].status == .restoring else { return }
        entries[i].filesRestored = event.filesRestored ?? entries[i].filesRestored
        entries[i].bytesRestored = event.bytesRestored ?? entries[i].bytesRestored
        entries[i].totalBytes = event.totalBytes ?? entries[i].totalBytes
        entries[i].updatedAt = .now
    }
}
