import Foundation
import Testing
@testable import BackupMonitor

@Suite struct RecoveryDrillTests {
    private struct Fixture {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let snapshot = Snapshot(id: "abcdef1200", shortID: "abcdef12", time: Date(timeIntervalSince1970: 1_700_000_000),
                                hostname: "fixture", paths: [], tags: nil, summary: nil)
        var storage: URL { root.appending(path: "drills") }
        var temp: URL { root.appending(path: "temp") }
        var scope: String { BackupConfig(home: root.path, hostName: "fixture").scope }
        var leftovers: [String] { (try? FileManager.default.contentsOfDirectory(atPath: temp.path)) ?? ["missing temp root"] }

        init() throws {
            try RestoreJob.reserve(root)
            try RestoreJob.reserve(temp)
        }

        func remove() { try? FileManager.default.removeItem(at: root) }

        func local(_ name: String, data: Data = Data("abc".utf8), newer: Bool = false) throws -> URL {
            let url = root.appending(path: name)
            try data.write(to: url)
            try FileManager.default.setAttributes([.modificationDate: snapshot.time.addingTimeInterval(newer ? 10 : -10)],
                                                  ofItemAtPath: url.path)
            return url
        }

        func drill(_ runner: @escaping RecoveryDrill.Runner = { _, file, target, _ in
            try Data("abc".utf8).write(to: target.appending(path: file.lastPathComponent))
            return true
        }) -> RecoveryDrill {
            RecoveryDrill(storage: storage, temporaryDirectory: temp, runner: runner)
        }
    }

    @Test func streamingSHA256AndSameBasename() async throws {
        let box = try Fixture()
        defer { box.remove() }
        let small = try box.local("a")
        let large = try box.local("b", data: Data(repeating: 42, count: 2_500_000))
        let subfolder = box.root.appending(path: "other")
        try RestoreJob.reserve(subfolder)
        let duplicate = subfolder.appending(path: "a")
        try FileManager.default.moveItem(at: large, to: duplicate)
        let drill = box.drill { _, file, target, scope in
            #expect(scope == box.scope)
            #expect(target.deletingLastPathComponent().deletingLastPathComponent().path == box.temp.path)
            #expect(try FileManager.default.attributesOfItem(atPath: target.deletingLastPathComponent().path)[.posixPermissions] as? Int == 0o700)
            try FileManager.default.copyItem(at: file, to: target.appending(path: file.lastPathComponent))
            return true
        }
        let result = try await drill.run(snapshot: box.snapshot, scope: box.scope, files: [small, duplicate])
        #expect(result.status == .passed)
        #expect(result.verified == 2)
        #expect(result.files.map(\.bytesRestored) == [3, 2_500_000])
        #expect(result.files.first?.localDigest == "ba7816bf8f01cfea")
        #expect(result.files.first?.restoredDigest == "ba7816bf8f01cfea")
        #expect(result.snapshotID == box.snapshot.shortID)
        #expect(try box.drill().history(scope: box.scope).first?.status == .passed)
        #expect(box.leftovers.isEmpty)
    }

    @Test func mismatchWithOlderMtimeFailsEvenWithOtherMatches() async throws {
        let box = try Fixture()
        defer { box.remove() }
        let changed = try box.local("changed", data: Data("xyz".utf8))
        let record = try await box.drill().run(snapshot: box.snapshot, scope: box.scope, files: [box.local("ok"), changed])
        #expect(record.files.map(\.outcome) == [.matched, .mismatch])
        #expect(record.status == .failed)
        #expect(try Data(contentsOf: changed) == Data("xyz".utf8))
        #expect(box.leftovers.isEmpty)
    }

    @Test func localChangesAndSkippedFilesWarnOnlyWithVerifiedMatch() async throws {
        let box = try Fixture()
        defer { box.remove() }
        let changed = try box.local("new", data: Data("changed".utf8), newer: true)
        let missing = try box.local("absent")
        let unreadable = box.root.appending(path: "gone")
        let drill = box.drill { _, file, target, _ in
            guard file != missing else { return false }
            try Data("abc".utf8).write(to: target.appending(path: file.lastPathComponent))
            return true
        }
        let files = [changed, missing, unreadable]
        let empty = try await drill.run(snapshot: box.snapshot, scope: box.scope, files: files)
        #expect(empty.status == .failed)
        #expect(empty.files.map(\.outcome) == [.localChanged, .missingInSnapshot, .unreadableLocal])
        let mixed = try await drill.run(snapshot: box.snapshot, scope: box.scope, files: files + [box.local("match")])
        #expect(mixed.status == .warning)
        #expect(mixed.verified == 1)
        #expect(box.leftovers.isEmpty)
    }

    @Test func failureAndRestoredSymlinkCannotPassOrLeaveCopies() async throws {
        let box = try Fixture()
        defer { box.remove() }
        let files = try [box.local("match"), box.local("error"), box.local("link")]
        let drill = box.drill { _, local, target, _ in
            let copy = target.appending(path: local.lastPathComponent)
            if local.lastPathComponent == "link" {
                try FileManager.default.createSymbolicLink(at: copy, withDestinationURL: local)
            } else {
                try FileManager.default.copyItem(at: local, to: copy)
                if local.lastPathComponent == "error" { throw Restic.Failure.command("Offline") }
            }
            return true
        }
        let record = try await drill.run(snapshot: box.snapshot, scope: box.scope, files: files)
        #expect(record.status == .failed)
        #expect(record.verified == 1)
        #expect(record.files[1].outcome == .restoreError("Offline"))
        guard case .restoreError = record.files[2].outcome else { Issue.record("Followed a symlink"); return }
        #expect(box.leftovers.isEmpty)
        #expect(try Data(contentsOf: files[2]) == Data("abc".utf8))
    }

    @Test func cancellationRemovesDedicatedFolderAndDoesNotPublishPartialSuccess() async throws {
        let box = try Fixture()
        defer { box.remove() }
        let file = try box.local("note")
        let (paths, continuation) = AsyncStream<URL>.makeStream()
        let drill = box.drill { _, local, target, _ in
            try FileManager.default.copyItem(at: local, to: target.appending(path: local.lastPathComponent))
            continuation.yield(target.deletingLastPathComponent())
            try await Task.sleep(for: .seconds(30))
            return true
        }
        let task = Task {
            defer { continuation.finish() }
            return try await drill.run(snapshot: box.snapshot, scope: box.scope, files: [file])
        }
        var iterator = paths.makeAsyncIterator()
        let folder = try #require(await iterator.next())
        #expect(FileManager.default.fileExists(atPath: folder.path))
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(!FileManager.default.fileExists(atPath: folder.path))
        #expect(box.leftovers.isEmpty)
        #expect(try drill.history(scope: box.scope).isEmpty)
    }

    @Test func scopedPrivateHistoryKeepsLatestFiftyAndRejectsTraversal() async throws {
        let box = try Fixture()
        defer { box.remove() }
        let drill = box.drill()
        let other = BackupConfig(home: box.root.path, hostName: "other").scope
        let first = try await drill.run(snapshot: box.snapshot, scope: other, files: [])
        #expect(first.status == .failed)
        for index in 0..<52 {
            let record = RecoveryDrillRecord(id: UUID(), date: .now, snapshotID: String(index), duration: 1, files: [])
            try drill.save(record, scope: box.scope)
        }
        let history = try box.drill().history(scope: box.scope)
        #expect(history.count == 50)
        #expect(history.first?.snapshotID == "51")
        #expect(history.last?.snapshotID == "2")
        #expect(try drill.history(scope: other).map(\.id) == [first.id])
        #expect(throws: CocoaError.self) { try drill.save(first, scope: "../escape") }
        let file = box.storage.appending(path: box.scope + ".json")
        #expect(try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int == 0o600)
        #expect(try FileManager.default.attributesOfItem(atPath: box.storage.path)[.posixPermissions] as? Int == 0o700)
    }

    @Test func sampleUsesConfiguredRootsAndSkipsEmptyExcludedAndLinkedFiles() async throws {
        let box = try Fixture()
        defer { box.remove() }
        let source = box.root.appending(path: "source")
        try RestoreJob.reserve(source)
        let paths = try box.local("paths", data: Data("source\n".utf8))
        let excludes = try box.local("excludes", data: Data("*.skip\n".utf8))
        let settings = CoverageSettings(home: box.root, pathsFile: paths, excludesFile: excludes)
        var config = BackupConfig(home: box.root.path, hostName: "fixture")
        config.restoreTestFiles = 99
        _ = try box.local("source/empty", data: Data())
        _ = try box.local("source/excluded.skip")
        try FileManager.default.createSymbolicLink(at: source.appending(path: "link"), withDestinationURL: paths)
        for i in 0..<7 { _ = try box.local("source/file-\(i)") }
        let files = try await RecoveryDrill.sample(config: config, settings: settings)
        #expect(files.count == 5)
        #expect(files.allSatisfy { $0.lastPathComponent.hasPrefix("file-") })
        config.restoreTestFiles = 0
        #expect(try await RecoveryDrill.sample(config: config, settings: settings).count == 1)
    }
}
