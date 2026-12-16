import Darwin
import Foundation
import SQLite3

/// One scheduled repository and host per scope. Only explicit sync reads the repository.
/// The path dictionary keeps repeated names out of the much larger version table.
actor MetadataIndex {
    struct Status: Sendable, Equatable {
        var snapshots = 0
        var entries = 0
        var lastSynced: Date?
        var bytes: Int64 = 0
    }

    struct Version: Identifiable, Sendable {
        let snapshotID: String
        let hostname: String
        let time: Date
        let node: SnapshotNode
        let deleted: Bool
        var id: String { snapshotID }
    }

    struct Match: Identifiable, Sendable {
        let path: String
        let firstSeen: Date
        let lastSeen: Date
        let count: Int
        let deleted: Bool
        var id: String { path }
    }

    enum Failure: LocalizedError {
        case invalidScope, unsafeFile, busy, invalidListing, corrupt, database(String)
        var errorDescription: String? {
            switch self {
            case .invalidScope: "The backup destination or Mac does not match this index."
            case .unsafeFile: "Cannot open the private index safely. Check its file permissions."
            case .busy: "The local index is busy. Try again when it finishes."
            case .invalidListing: "The snapshot listing was incomplete or invalid."
            case .corrupt: "The local index is damaged. Rebuild it from the repository."
            case .database(let message): "Local index error. \(message)"
            }
        }
    }

    typealias Sink = @Sendable (SnapshotNode) async throws -> Void
    typealias Lister = @Sendable (Snapshot, String, @escaping Sink) async throws -> Void
    typealias Progress = @Sendable (Int, Int) async -> Void

    let scope: String
    private let directory: URL
    private let list: Lister
    private var writing = false
    private var ingestion: Import?

    init(scope: String, directory: URL = Paths.home.appending(path: "Library/Application Support/Backup Monitor/index"),
         wrapper: URL = Paths.resticWrapper, list: Lister? = nil) {
        self.scope = scope
        self.directory = directory
        self.list = list ?? { snapshot, scope, sink in
            try await Self.stream(snapshot, scope: scope, wrapper: wrapper, sink: sink)
        }
    }

    private var file: URL { directory.appending(path: scope + ".sqlite", directoryHint: .notDirectory) }
    private var files: [String] { ["", "-wal", "-shm"].map { file.path(percentEncoded: false) + $0 } }

    // Keep purge/recovery from unlinking a database still open in a prior sheet.
    private func lock(exclusive: Bool = false) throws -> Int32 {
        guard !scope.isEmpty, scope.utf8.count <= 128,
              scope.utf8.allSatisfy({ (97...122).contains($0) || (48...57).contains($0) }) else {
            throw Failure.invalidScope
        }
        try Task.checkCancellation()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let fd = open(Restic.normalizePath(directory.path(percentEncoded: false)), O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw Failure.unsafeFile }
        do {
            guard fchmod(fd, 0o700) == 0 else { throw Failure.unsafeFile }
            guard flock(fd, (exclusive ? LOCK_EX : LOCK_SH) | LOCK_NB) == 0 else { throw Failure.busy }
            for path in files {
                var info = stat()
                if lstat(path, &info) == 0 {
                    guard info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1, info.st_uid == getuid(),
                          chmod(path, 0o600) == 0 else { throw Failure.unsafeFile }
                } else if errno != ENOENT { throw Failure.unsafeFile }
            }
            return fd
        } catch {
            close(fd)
            throw error
        }
    }

    private func unlock(_ fd: Int32) {
        // A concurrent process launch can briefly hold a duplicate descriptor
        // until exec. Release our lock explicitly before allowing the next action.
        flock(fd, LOCK_UN)
        close(fd)
    }

    private func removeFiles() throws {
        for path in files where unlink(path) != 0 && errno != ENOENT { throw Failure.unsafeFile }
    }

    func purge() throws {
        guard !writing else { throw Failure.busy }
        let fd = try lock(exclusive: true)
        defer { unlock(fd) }
        try removeFiles()
    }

    private func read<T>(_ empty: T, _ body: (Database) throws -> T) throws -> T {
        let fd = try lock()
        defer { unlock(fd) }
        guard FileManager.default.fileExists(atPath: file.path) else { return empty }
        return try body(Database(file, create: false))
    }

    func status() throws -> Status {
        try read(Status()) { db in
            let row = try db.prepare("""
                SELECT count(*), coalesce(sum(entry_count), 0), (SELECT synced FROM state)
                FROM snapshots
                """)
            guard try row.next() else { throw Failure.corrupt }
            let bytes = files.reduce(Int64(0)) { total, path in
                var info = stat()
                return total + (lstat(path, &info) == 0 ? info.st_size : 0)
            }
            return Status(snapshots: Int(row.int(0)), entries: Int(row.int(1)),
                          lastSynced: row.isNull(2) ? nil : row.date(2), bytes: bytes)
        }
    }

    /// Preserve exact case on case-sensitive volumes. Only fall back to a folded
    /// spelling when unambiguous. Always return the actual snapshot path for Restore.
    func versions(forPath path: String) throws -> [Version] {
        guard let path = FinderService.normalizedPath(path) else { return [] }
        let key = Self.key(path)
        return try read([]) { db in
            let candidates = try db.prepare("SELECT id, path FROM paths WHERE folded = ? ORDER BY path = ? DESC LIMIT 2")
            try candidates.bind([.text(key.lowercased()), .text(key)])
            guard try candidates.next() else { return [] }
            let id = candidates.int(0)
            if candidates.text(1) != key, try candidates.next() { return [] }
            let rows = try db.prepare("""
                SELECT s.snapshot_id, s.hostname, s.time, coalesce(e.alias, p.path), p.name,
                       e.type, e.size, e.mtime, p.deleted
                FROM paths p JOIN entries e ON p.id = e.path_id JOIN snapshots s ON s.id = e.snapshot
                WHERE p.id = ? ORDER BY s.time DESC, s.snapshot_id DESC
                """)
            try rows.bind([.int(id)])
            var versions: [Version] = []
            while try rows.next() {
                let node = SnapshotNode(name: rows.text(4), type: rows.text(5), path: rows.text(3),
                                        size: rows.isNull(6) ? nil : rows.int(6), mtime: rows.date(7))
                versions.append(Version(snapshotID: rows.text(0), hostname: rows.text(1), time: rows.date(2),
                                        node: node, deleted: rows.int(8) != 0))
            }
            return versions
        }
    }

    func search(_ query: String, deletedOnly: Bool = false, limit: Int = 100) throws -> [Match] {
        guard limit > 0 else { return [] }
        return try read([]) { db in
            // Substrings are literal, including SQL wildcards. Limit distinct paths
            // before joining their versions, even for an empty Deleted Items query.
            let rows = try db.prepare("""
                WITH hits AS MATERIALIZED (
                    SELECT id, path, deleted FROM paths WHERE deleted >= ? AND instr(folded, ?) > 0
                    ORDER BY deleted DESC, path LIMIT ?
                )
                SELECT h.path, min(s.time), max(s.time), count(*), h.deleted
                FROM hits h JOIN entries e ON h.id = e.path_id JOIN snapshots s ON s.id = e.snapshot
                GROUP BY h.id ORDER BY h.deleted DESC, h.path
                """)
            try rows.bind([.int(deletedOnly ? 1 : 0), .text(query.precomposedStringWithCanonicalMapping.lowercased()),
                           .int(Int64(limit))])
            var hits: [Match] = []
            while try rows.next() {
                hits.append(Match(path: rows.text(0), firstSeen: rows.date(1), lastSeen: rows.date(2),
                                  count: Int(rows.int(3)), deleted: rows.int(4) != 0))
            }
            return hits
        }
    }

    private static func key(_ path: String) -> String {
        // Also canonicalize the alias roots themselves (e.g. /var without a slash).
        ExcludeRules.highlightKey(path + "/").precomposedStringWithCanonicalMapping
    }

    func sync(_ snapshots: [Snapshot], progress: @escaping Progress = { _, _ in }) async throws {
        try await update(snapshots, rebuild: false, progress: progress)
    }

    func rebuild(_ snapshots: [Snapshot], progress: @escaping Progress = { _, _ in }) async throws {
        try await update(snapshots, rebuild: true, progress: progress)
    }

    private func update(_ snapshots: [Snapshot], rebuild: Bool, progress: Progress) async throws {
        guard !writing else { throw Failure.busy }
        guard snapshots.allSatisfy({ $0.source == nil && $0.hostname == snapshots.first?.hostname }) else {
            throw Failure.invalidScope
        }
        writing = true
        defer { writing = false }
        let fd = try lock(exclusive: rebuild)
        defer { unlock(fd) }
        let tag = directory.appending(path: "CACHEDIR.TAG")
        if !FileManager.default.fileExists(atPath: tag.path) {
            try Data("Signature: 8a477f597d28d172789f06886806bc55\n".utf8).write(to: tag, options: .withoutOverwriting)
        }
        do {
            try await ingest(snapshots, rebuild: rebuild, progress: progress)
        } catch Failure.corrupt where rebuild {
            // Damage can surface while reading old rows as well as at open.
            try Task.checkCancellation()
            try removeFiles()
            try await ingest(snapshots, rebuild: false, progress: progress)
        }
    }

    private func ingest(_ snapshots: [Snapshot], rebuild: Bool, progress: Progress) async throws {
        let db = try Database(file, create: true)
        try db.exec("BEGIN IMMEDIATE")
        var committed = false
        defer {
            ingestion = nil
            if !committed { try? db.exec("ROLLBACK") }
        }
        if rebuild {
            try db.exec("DELETE FROM snapshots; DELETE FROM paths;")
        }
        let present = try db.prepare("SELECT snapshot_id, hostname FROM snapshots")
        var known = Set<String>()
        while try present.next() {
            if let first = snapshots.first, present.text(1) != first.hostname { throw Failure.invalidScope }
            known.insert(present.text(0))
        }
        let removed = known.subtracting(snapshots.map(\.id))
        for id in removed {
            try db.prepare("DELETE FROM snapshots WHERE snapshot_id = ?").run([.text(id)])
        }
        let additions = snapshots.filter { known.insert($0.id).inserted }
        for (offset, snapshot) in additions.enumerated() {
            try Task.checkCancellation()
            await progress(offset, additions.count)
            try db.prepare("INSERT INTO snapshots(snapshot_id, hostname, time, indexed_at) VALUES (?, ?, ?, ?)")
                .run([.text(snapshot.id), .text(snapshot.hostname), .date(snapshot.time), .date(.now)])
            let id = sqlite3_last_insert_rowid(db.handle)
            let batch = try Import(db, id: id)
            ingestion = batch
            try await list(snapshot, scope) { node in try await self.append(node, to: id) }
            ingestion = nil
            try Task.checkCancellation()
            try db.prepare("UPDATE snapshots SET entry_count = ? WHERE id = ?")
                .run([.int(batch.count), .int(id)])
        }
        if !removed.isEmpty {
            try db.exec("DELETE FROM paths WHERE NOT EXISTS (SELECT 1 FROM entries WHERE path_id = paths.id)")
        }
        if !removed.isEmpty || !additions.isEmpty {
            // Flip only stale flags: a deleted path is present again, or a live
            // path is missing. Avoid rewriting every path after each backup.
            try db.exec("""
                UPDATE paths SET deleted = 1 - deleted WHERE deleted = EXISTS (
                    SELECT 1 FROM entries WHERE path_id = paths.id AND snapshot =
                        (SELECT id FROM snapshots ORDER BY time DESC, snapshot_id DESC LIMIT 1)
                )
                """)
        }
        try db.prepare("INSERT OR REPLACE INTO state(id, synced) VALUES (1, ?)").run([.date(.now)])
        try Task.checkCancellation()
        try db.exec("COMMIT")
        committed = true
    }

    private func append(_ node: SnapshotNode, to id: Int64) throws {
        guard let ingestion, ingestion.id == id else { throw Failure.invalidListing }
        try ingestion.append(node)
    }

    /// Prepared once per snapshot. The stream awaits each insert for backpressure.
    private final class Import {
        let id: Int64
        let path: Statement
        let entry: Statement
        private(set) var count: Int64 = 0

        init(_ db: Database, id: Int64) throws {
            self.id = id
            path = try db.prepare("INSERT INTO paths(path, folded, name) VALUES (?, ?, ?) ON CONFLICT(path) DO NOTHING")
            entry = try db.prepare("""
                INSERT INTO entries(path_id, snapshot, type, size, mtime, alias)
                VALUES ((SELECT id FROM paths WHERE path = ?), ?, ?, ?, ?, ?)
                """)
        }

        func append(_ node: SnapshotNode) throws {
            let raw = Restic.normalizePath(node.path)
            guard raw.hasPrefix("/"), !raw.utf8.contains(0), !node.name.isEmpty,
                  node.name == (raw as NSString).lastPathComponent, (node.size ?? 0) >= 0 else {
                throw Failure.invalidListing
            }
            let key = MetadataIndex.key(raw)
            try path.run([.text(key), .text(key.lowercased()), .text(node.name)])
            try entry.run([.text(key), .int(id), .text(node.type), node.size.map(Value.int) ?? .null,
                           .date(node.mtime), raw.utf8.elementsEqual(key.utf8) ? .null : .text(raw)])
            count += 1
        }
    }

    private static func stream(_ snapshot: Snapshot, scope: String, wrapper: URL, sink: @escaping Sink) async throws {
        let listing = Listing()
        let result = await Shell.stream(wrapper.path(percentEncoded: false),
                                        ["ls", "--recursive", snapshot.id, "--json", "--no-lock"],
                                        environment: ["BM_EXPECTED_SCOPE": scope]) { line in
            await listing.accept(line, expected: snapshot.id, sink: sink)
        }
        try Task.checkCancellation()
        guard result.status == 0 else {
            throw Restic.Failure.command(Restic.lastLine(result.errorOutput) ?? "restic exited \(result.status)")
        }
        try await listing.finish()
    }

    private actor Listing {
        struct Header: Decodable { let id: String; let messageType: String }
        var started = false
        var failure: Error?

        func accept(_ line: String, expected: String, sink: Sink) async {
            guard failure == nil else { return }
            do {
                let data = Data(line.utf8)
                if !started {
                    let header = try Restic.decoder.decode(Header.self, from: data)
                    guard header.messageType == "snapshot", header.id == expected else { throw Failure.invalidListing }
                    started = true
                } else {
                    try await sink(Restic.decoder.decode(SnapshotNode.self, from: data))
                }
            } catch { failure = error }
        }

        func finish() throws {
            if let failure { throw failure }
            guard started else { throw Failure.invalidListing }
        }
    }
}

private enum Value {
    case text(String), int(Int64), date(Date), null
}

/// All connections and statements are confined to MetadataIndex. Short-lived readers
/// use separate WAL connections so they never see a partially imported snapshot.
private final class Database {
    let handle: OpaquePointer

    init(_ file: URL, create: Bool) throws {
        // macOS temporary homes commonly start at /var, a symlink to /private/var.
        // Resolve the validated parent only. Keep NOFOLLOW on the database itself.
        guard let parent = realpath(file.deletingLastPathComponent().path(percentEncoded: false), nil) else {
            throw MetadataIndex.Failure.unsafeFile
        }
        defer { free(parent) }
        let path = String(cString: parent) + "/" + file.lastPathComponent
        if create {
            let fd = open(path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard fd >= 0 else { throw MetadataIndex.Failure.unsafeFile }
            close(fd)
        }
        var pointer: OpaquePointer?
        let result = sqlite3_open_v2(path, &pointer, (create ? SQLITE_OPEN_READWRITE : SQLITE_OPEN_READONLY) | SQLITE_OPEN_NOFOLLOW, nil)
        guard result == SQLITE_OK, let pointer else {
            sqlite3_close_v2(pointer)
            throw MetadataIndex.Failure.unsafeFile
        }
        handle = pointer
        sqlite3_busy_timeout(handle, 500)
        sqlite3_progress_handler(handle, 2000, { _ in Task.isCancelled ? 1 : 0 }, nil)
        try exec("PRAGMA foreign_keys = ON; PRAGMA trusted_schema = OFF; PRAGMA temp_store = MEMORY;")
        if create {
            try exec("""
                PRAGMA journal_mode = WAL;
                CREATE TABLE IF NOT EXISTS state(id INTEGER PRIMARY KEY, synced REAL NOT NULL);
                CREATE TABLE IF NOT EXISTS snapshots(
                    id INTEGER PRIMARY KEY, snapshot_id TEXT UNIQUE NOT NULL, hostname TEXT NOT NULL,
                    time REAL NOT NULL, indexed_at REAL NOT NULL, entry_count INTEGER NOT NULL DEFAULT 0
                );
                CREATE TABLE IF NOT EXISTS paths(
                    id INTEGER PRIMARY KEY, path TEXT UNIQUE NOT NULL, folded TEXT NOT NULL,
                    name TEXT NOT NULL, deleted INTEGER NOT NULL DEFAULT 0
                );
                CREATE INDEX IF NOT EXISTS lookup ON paths(folded);
                CREATE INDEX IF NOT EXISTS priority ON paths(deleted DESC, path);
                CREATE TABLE IF NOT EXISTS entries(
                    path_id INTEGER NOT NULL REFERENCES paths(id),
                    snapshot INTEGER NOT NULL REFERENCES snapshots(id) ON DELETE CASCADE,
                    type TEXT NOT NULL, size INTEGER, mtime REAL NOT NULL, alias TEXT,
                    PRIMARY KEY(path_id, snapshot)
                ) WITHOUT ROWID;
                CREATE INDEX IF NOT EXISTS by_snapshot ON entries(snapshot);
                """)
        }
    }

    deinit { sqlite3_close_v2(handle) }

    func check(_ result: Int32) throws {
        switch result {
        case SQLITE_OK: return
        case SQLITE_INTERRUPT: throw CancellationError()
        case SQLITE_BUSY, SQLITE_LOCKED: throw MetadataIndex.Failure.busy
        case SQLITE_CORRUPT, SQLITE_NOTADB: throw MetadataIndex.Failure.corrupt
        default: throw MetadataIndex.Failure.database(String(cString: sqlite3_errmsg(handle)))
        }
    }

    func exec(_ sql: String) throws { try check(sqlite3_exec(handle, sql, nil, nil, nil)) }
    func prepare(_ sql: String) throws -> Statement { try Statement(self, sql) }
}

private final class Statement {
    private let db: Database
    private let handle: OpaquePointer

    init(_ db: Database, _ sql: String) throws {
        self.db = db
        var pointer: OpaquePointer?
        try db.check(sqlite3_prepare_v2(db.handle, sql, -1, &pointer, nil))
        guard let pointer else { throw MetadataIndex.Failure.corrupt }
        handle = pointer
    }

    deinit { sqlite3_finalize(handle) }

    func bind(_ values: [Value]) throws {
        try db.check(sqlite3_reset(handle))
        for (offset, value) in values.enumerated() {
            let index = Int32(offset + 1)
            switch value {
            case .text(let string):
                let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
                try db.check(sqlite3_bind_text(handle, index, string, -1, transient))
            case .int(let number): try db.check(sqlite3_bind_int64(handle, index, number))
            case .date(let date): try db.check(sqlite3_bind_double(handle, index, date.timeIntervalSince1970))
            case .null: try db.check(sqlite3_bind_null(handle, index))
            }
        }
    }

    func run(_ values: [Value]) throws {
        try bind(values)
        let result = sqlite3_step(handle)
        if result != SQLITE_DONE { try db.check(result) }
    }

    func next() throws -> Bool {
        let result = sqlite3_step(handle)
        if result == SQLITE_ROW { return true }
        if result != SQLITE_DONE { try db.check(result) }
        return false
    }

    func isNull(_ i: Int32) -> Bool { sqlite3_column_type(handle, i) == SQLITE_NULL }
    func int(_ i: Int32) -> Int64 { sqlite3_column_int64(handle, i) }
    func date(_ i: Int32) -> Date { Date(timeIntervalSince1970: sqlite3_column_double(handle, i)) }
    func text(_ i: Int32) -> String { sqlite3_column_text(handle, i).map { String(cString: $0) } ?? "" }
}
