import AppKit
import Testing
@testable import BackupMonitor

@Suite struct MetadataIndexTests {
    private let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    private var directory: URL { root.appending(path: "index") }
    private var file: URL { directory.appending(path: "abc123.sqlite") }
    private func clean() { try? FileManager.default.removeItem(at: root) }

    private func snapshot(_ number: Int, host: String = "fixture") -> Snapshot {
        Snapshot(id: "id\(number)", shortID: "id\(number)", time: Date(timeIntervalSince1970: Double(number)),
                 hostname: host, paths: ["/work"], tags: nil, summary: nil)
    }

    private func node(_ path: String, size: Int64? = 42) -> SnapshotNode {
        SnapshotNode(name: (path as NSString).lastPathComponent, type: size == nil ? "dir" : "file",
                     path: path, size: size, mtime: Date(timeIntervalSince1970: 123.25))
    }

    private actor Fixture {
        var calls: [String] = []
        let entries: [String: [SnapshotNode]]

        init(_ entries: [String: [SnapshotNode]]) { self.entries = entries }

        func list(_ snapshot: Snapshot, scope: String, sink: MetadataIndex.Sink) async throws {
            #expect(scope == "abc123")
            calls.append(snapshot.id)
            for item in entries[snapshot.id] ?? [] { try await sink(item) }
        }
    }

    private func index(_ fixture: Fixture) -> MetadataIndex {
        MetadataIndex(scope: "abc123", directory: directory) { snapshot, scope, sink in
            try await fixture.list(snapshot, scope: scope, sink: sink)
        }
    }

    @Test func privateWALCacheAndScopeIsolation() async throws {
        defer { clean() }
        let cache = index(Fixture(["id1": [node("/work/file")]]))
        #expect(try await cache.status() == .init())
        try await cache.sync([snapshot(1)])
        func permissions(_ url: URL) throws -> Int? {
            try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int
        }
        #expect(try permissions(file) == 0o600)
        #expect(try permissions(directory) == 0o700)
        #expect(ExcludeRules.hasCacheTag(directory.path))
        let state = try await cache.status()
        #expect(state.snapshots == 1 && state.entries == 1)
        #expect(state.lastSynced != nil && state.bytes > 0)
        let header = try Data(contentsOf: file).prefix(20)
        #expect(Array(header[18...19]) == [2, 2]) // WAL read and write formats
        let other = MetadataIndex(scope: "other", directory: directory) { _, _, _ in }
        try await other.sync([])
        #expect(try await other.search("").isEmpty)
        #expect(try await other.status().lastSynced != nil)
        try await other.purge()
        #expect(try await cache.status().entries == 1)
        for scope in ["", "../outside", "a/b", "ABC", "."] {
            let unsafe = MetadataIndex(scope: scope, directory: directory) { _, _, _ in }
            await #expect(throws: MetadataIndex.Failure.self) { try await unsafe.sync([]) }
        }
        await #expect(throws: MetadataIndex.Failure.self) {
            try await cache.sync([snapshot(1), snapshot(2, host: "other")])
        }
        #expect(try await cache.status().entries == 1)
    }

    @Test func incrementalRetentionAndDeletedPriority() async throws {
        defer { clean() }
        let fixture = Fixture(["id1": [node("/work/z"), node("/work/a")],
                               "id2": [node("/work/a", size: 54)], "id3": [node("/work/z")]])
        let cache = index(fixture)
        try await cache.sync([snapshot(1)])
        try await cache.sync([snapshot(2), snapshot(1)])
        try await index(fixture).sync([snapshot(1), snapshot(2)])
        #expect(await fixture.calls == ["id1", "id2"])
        let hits = try await cache.search("WORK/")
        #expect(hits.map(\.path) == ["/work/z", "/work/a"])
        #expect(hits.map(\.deleted) == [true, false])
        #expect(hits.last?.firstSeen == snapshot(1).time && hits.last?.lastSeen == snapshot(2).time)
        #expect(hits.last?.count == 2)
        #expect(try await cache.search("", limit: 1).first?.path == "/work/z")
        #expect(try await cache.search("", deletedOnly: true).count == 1)
        #expect(try await cache.versions(forPath: "/work/z").first?.deleted == true)
        let history = try await cache.versions(forPath: "/work/a")
        #expect(history.map(\.snapshotID) == ["id2", "id1"])
        #expect(history.first?.node == node("/work/a", size: 54))
        try await cache.sync([snapshot(3), snapshot(1)])
        #expect(try await cache.search("", deletedOnly: true).map(\.path) == ["/work/a"])
        #expect(try await cache.versions(forPath: "/work/z").allSatisfy { !$0.deleted })
        try await cache.sync([snapshot(1)])
        #expect(try await cache.search("", deletedOnly: true).isEmpty)
        #expect(await fixture.calls == ["id1", "id2", "id3"])
        try await cache.sync([])
        #expect(try await cache.status().entries == 0)
        #expect(try await cache.search("").isEmpty)
    }

    @Test func aliasesKeepSnapshotSpellingAndDistinctCase() async throws {
        defer { clean() }
        let folder = node("/var/Project", size: nil)
        let next = node("/private/var/Project", size: nil)
        let cache = index(Fixture(["id1": [folder, node("/work/A"), node("/work/a")], "id2": [next]]))
        try await cache.sync([snapshot(1), snapshot(2)])
        let versions = try await cache.versions(forPath: "/var/project///")
        #expect(versions.map(\.node) == [next, folder])
        #expect(versions.allSatisfy { !$0.deleted && $0.hostname == "fixture" })
        #expect(try await cache.versions(forPath: "/work/A").map(\.node) == [node("/work/A")])
        #expect(try await cache.versions(forPath: "/WORK/A").isEmpty)
        #expect(try await cache.versions(forPath: "work/a").isEmpty)
        #expect(try await cache.versions(forPath: "/work").isEmpty)
    }

    @Test func literalSearchAndBoundValues() async throws {
        defer { clean() }
        let odd = node("/work/50%_O'Brien?+[x]\\.txt", size: 9_000_000_000)
        let cache = index(Fixture(["id1": [odd, node("/work/other")]]))
        try await cache.sync([snapshot(1)])
        for term in ["%", "_", "O'BRIEN", "?+[x]\\"] {
            #expect(try await cache.search(term).map(\.path) == [odd.path])
        }
        #expect(try await cache.search("' OR 1=1 --").isEmpty)
        #expect(try await cache.search("", limit: -1).isEmpty)
        #expect(try await cache.versions(forPath: odd.path).first?.node == odd)
    }

    @Test func streamedListingPinsScopeAndRejectsPartialResults() async throws {
        defer { clean() }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let wrapper = root.appending(path: "fixture")
        let script = #"""
        #!/bin/zsh
        [[ "$BM_EXPECTED_SCOPE" == abc123 && "$*" == "ls --recursive $3 --json --no-lock" ]] || exit 1
        print -r -- '{"message_type":"snapshot","id":"'$3'"}'
        print -r -- '{"message_type":"node","name":"file","path":"/work/file","type":"file","mtime":"2026-01-01T00:00:00Z","size":10}'
        case "$3" in
          id2) print -r -- '{"message_type":"node"}' ;;
          id3) exit 1 ;;
        esac
        """#
        try script.write(to: wrapper, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: wrapper.path)
        let cache = MetadataIndex(scope: "abc123", directory: directory, wrapper: wrapper)
        try await cache.sync([snapshot(1)])
        #expect(try await cache.versions(forPath: "/work/file").first?.node.size == 10)
        await #expect(throws: DecodingError.self) { try await cache.sync([snapshot(2)]) }
        await #expect(throws: Restic.Failure.self) { try await cache.rebuild([snapshot(3)]) }
        #expect(try await cache.versions(forPath: "/work/file").map(\.snapshotID) == ["id1"])
    }

    @Test func failedListingRollsBackAdditionsAndRetention() async throws {
        defer { clean() }
        let cache = index(Fixture(["id1": [node("/work/original")]]))
        try await cache.sync([snapshot(1)])
        let synced = try await cache.status().lastSynced
        let failing = MetadataIndex(scope: "abc123", directory: directory) { snapshot, _, sink in
            try await sink(self.node("/work/partial"))
            if snapshot.id == "id3" { throw MetadataIndex.Failure.invalidListing }
        }
        await #expect(throws: MetadataIndex.Failure.self) { try await failing.sync([snapshot(2), snapshot(3)]) }
        #expect(try await cache.status().lastSynced == synced)
        #expect(try await cache.search("").map(\.path) == ["/work/original"])
        try await cache.sync([snapshot(1), snapshot(2)])
        #expect(try await cache.status().snapshots == 2)
    }

    @Test func cancelledSyncKeepsLastCompleteIndex() async throws {
        defer { clean() }
        let cache = index(Fixture(["id1": [node("/work/original")]]))
        try await cache.sync([snapshot(1)])
        let (started, signal) = AsyncStream.makeStream(of: Void.self)
        let updating = MetadataIndex(scope: "abc123", directory: directory) { _, _, sink in
            try await sink(self.node("/work/new"))
            signal.yield()
            try await Task.sleep(for: .seconds(30))
        }
        let task = Task {
            defer { signal.finish() }
            try await updating.sync([snapshot(2)])
        }
        defer { task.cancel() }
        for await _ in started { break }
        #expect(try await cache.search("").map(\.path) == ["/work/original"])
        await #expect(throws: MetadataIndex.Failure.self) { try await cache.purge() }
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(try await cache.search("").map(\.path) == ["/work/original"])
    }

    @Test func rebuildAndPurgeIncludingSidecars() async throws {
        defer { clean() }
        let fixture = Fixture(["id1": [node("/work/file")]])
        let cache = index(fixture)
        try await cache.sync([snapshot(1), snapshot(2)])
        try await cache.rebuild([snapshot(1)])
        #expect(await fixture.calls == ["id1", "id2", "id1"])
        #expect(try await cache.status().snapshots == 1)
        for suffix in ["-wal", "-shm"] {
            try Data().write(to: URL(filePath: file.path + suffix))
        }
        try await cache.purge()
        #expect(try await cache.status() == .init())
        for suffix in ["", "-wal", "-shm"] {
            #expect(!FileManager.default.fileExists(atPath: file.path + suffix))
        }
        try await cache.purge()
    }

    @Test func rebuildDamagedDatabase() async throws {
        defer { clean() }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data(repeating: 7, count: 1024).write(to: file)
        let cache = index(Fixture(["id1": [node("/work/file")]]))
        await #expect(throws: MetadataIndex.Failure.self) { try await cache.status() }
        try await cache.rebuild([snapshot(1)])
        #expect(try await cache.status().entries == 1)
    }

    @Test func unsafeSymlinkIsNeverFollowedOrPurged() async throws {
        defer { clean() }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let target = root.appending(path: "target")
        try Data("unchanged".utf8).write(to: target)
        try FileManager.default.createSymbolicLink(at: file, withDestinationURL: target)
        let cache = index(Fixture([:]))
        await #expect(throws: MetadataIndex.Failure.self) { try await cache.rebuild([]) }
        await #expect(throws: MetadataIndex.Failure.self) { try await cache.purge() }
        #expect(try Data(contentsOf: target) == Data("unchanged".utf8))
    }

    @Test func historyURLsRemainSeparateFromNotifications() throws {
        let url = try #require(URL(string: "backup-monitor://history?path=%2Fwork%2F.%2Fa%20%26%20b%23%2B%25%2F"))
        #expect(FinderService.parseHistoryURL(url) == "/work/a & b#+%")
        #expect(NotificationPayload.parse(url) == nil)
        for invalid in ["https://history?path=/work", "backup-monitor://notify?path=/work",
                        "backup-monitor://history", "backup-monitor://history?path=",
                        "backup-monitor://history?path=relative", "backup-monitor://history?path=/a%00b",
                        "backup-monitor://history?path=/a&path=/b"] {
            #expect(FinderService.parseHistoryURL(try #require(URL(string: invalid))) == nil)
        }
    }

    @Test @MainActor func serviceAndURLQueueHistoryBeforeWindowOpens() throws {
        let service = FinderService.shared
        defer { service.requestedPath = nil }
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        #expect(FinderService.path(from: board) == nil)
        board.writeObjects([NSURL(fileURLWithPath: "/work/folder with spaces", isDirectory: true)])
        var error: NSString?
        service.showBackupHistory(board, userData: nil, error: &error)
        #expect(error == nil)
        #expect(service.requestedPath == "/work/folder with spaces")
        board.clearContents()
        board.setPropertyList(["/work/legacy"], forType: .init("NSFilenamesPboardType"))
        #expect(FinderService.path(from: board) == "/work/legacy")
        board.clearContents()
        board.setString("file:///work/item%23", forType: .fileURL)
        #expect(FinderService.path(from: board) == "/work/item#")
        let url = try #require(URL(string: "backup-monitor://history?path=/work/other"))
        AppDelegate().application(NSApplication.shared, open: [url])
        #expect(service.requestedPath == "/work/other")
    }

    @Test @MainActor func serviceDeclarationMatchesSelector() throws {
        let repo = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let data = try Data(contentsOf: repo.appending(path: "Resources/Info.plist"))
        let root = try #require(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
        let services = try #require(root["NSServices"] as? [[String: Any]])
        let service = try #require(services.first { $0["NSMessage"] as? String == "showBackupHistory" })
        #expect((service["NSMenuItem"] as? [String: String])?["default"] == "Show Backup History in macOS Restic Pilot")
        #expect(service["NSPortName"] as? String == "macOS Restic Pilot")
        #expect((service["NSSendFileTypes"] as? [String])?.contains("public.item") == true)
        let types = try #require(service["NSSendTypes"] as? [String])
        #expect(types.contains("public.file-url") && types.contains("NSFilenamesPboardType"))
        #expect(FinderService.shared.responds(to: NSSelectorFromString("showBackupHistory:userData:error:")))
    }
}
