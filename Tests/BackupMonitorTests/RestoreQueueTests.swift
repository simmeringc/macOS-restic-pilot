import AppKit
import Testing
@testable import BackupMonitor

@Suite(.serialized) @MainActor struct RestoreQueueTests {
    private final class Fixture {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        var storage: URL { root.appending(path: "state/restore-queue.json") }
        var log: URL { root.appending(path: "origin/status.log") }
        let notifications = NotificationCenter()
        var config = BackupConfig(home: "/fixture", hostName: "test-mac")
        let snapshot = Snapshot(id: "abcd123400", shortID: "abcd1234", time: .now, hostname: "test-mac",
                                paths: ["/source"], tags: nil, summary: nil)
        var free: Int64? = 100
        var calls: [String] = []
        var interrupt: String?
        var missing: String?
        var noSummary: String?
        var wrongType: String?

        init() throws { try RestoreJob.reserve(root) }
        func remove() { try? FileManager.default.removeItem(at: root) }

        func node(_ name: String) -> SnapshotNode {
            SnapshotNode(name: name, type: "file", path: "/source/" + name, size: 4, mtime: .now)
        }

        @MainActor func queue() -> RestoreQueue {
            RestoreQueue(fileURL: storage, statusLogURL: log, notifications: notifications, config: { self.config },
                         freeSpace: { _ in self.free }, measure: { _, _, _ in (1, 10) }) { _, _, node, folder, _, progress in
                self.calls.append(node.name)
                let url = folder.appending(path: node.name)
                if node.name == self.wrongType { try RestoreJob.reserve(url) }
                else if node.name != self.missing { try Data("copy".utf8).write(to: url, options: .withoutOverwriting) }
                progress(RestoreProgress(totalBytes: 4, bytesRestored: 2, messageType: "status"))
                if node.name == self.interrupt { try await Task.sleep(for: .seconds(30)) }
                if node.name == self.noSummary { return nil }
                return RestoreProgress(filesRestored: 1, totalBytes: 4, bytesRestored: 4, messageType: "summary")
            }
        }

        @MainActor func enqueue(_ names: [String]) -> RestoreQueue {
            let queue = queue()
            queue.enqueue(scope: config.scope, snapshot: snapshot, directory: "/source", items: names.map(node), parent: root)
            return queue
        }

        @MainActor func waitForPartial(_ queue: RestoreQueue) async throws -> URL {
            let deadline = ContinuousClock.now + .seconds(4)
            while !calls.contains(interrupt ?? ""), ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(5))
            }
            let active = try #require(queue.entries.first { $0.status == .restoring })
            #expect(active.bytesRestored == 2)
            return try #require(active.destination)
        }
    }

    @Test func restartsWithPausedReservationAndPrivateState() async throws {
        let box = try Fixture()
        defer { box.remove() }
        let queue = box.enqueue(["first", "second"])
        let original = queue.entries.map(\.id)
        var saved = queue.entries
        let partial = box.root.appending(path: "partial")
        try saved[0].reserve(partial)
        saved[0].status = .restoring
        try RecoveryStorage.write(saved, to: box.storage)
        let restarted = box.queue()
        #expect(restarted.entries.map(\.id) == original)
        #expect(restarted.entries.map(\.status) == [.paused, .queued])
        #expect(try RecoveryStorage.read([RestoreQueueEntry].self, from: box.storage)?.first?.status == .paused)
        #expect(try FileManager.default.attributesOfItem(atPath: box.storage.path)[.posixPermissions] as? Int == 0o600)
        #expect(try FileManager.default.attributesOfItem(atPath: box.storage.deletingLastPathComponent().path)[.posixPermissions] as? Int == 0o700)
        restarted.start()
        await restarted.waitUntilIdle()
        #expect(!FileManager.default.fileExists(atPath: partial.path))
        #expect(restarted.entries.map(\.status) == [.completed, .completed])
        #expect(restarted.entries[0].destination != restarted.entries[1].destination)
        #expect(try String(contentsOf: box.log, encoding: .utf8).split(separator: "\n").count == 2)
    }

    @Test func pauseAndResumeSkipsCompletedEntries() async throws {
        let box = try Fixture()
        defer { box.remove() }
        box.interrupt = "second"
        let queue = box.enqueue(["first", "second", "third"])
        queue.start()
        queue.start()
        let partial = try await box.waitForPartial(queue)
        queue.pause()
        #expect(try RecoveryStorage.read([RestoreQueueEntry].self, from: box.storage)?.map(\.status) == [.completed, .paused, .queued])
        await queue.waitUntilIdle()
        #expect(!FileManager.default.fileExists(atPath: partial.path))
        box.interrupt = nil
        let restarted = box.queue()
        restarted.start()
        await restarted.waitUntilIdle()
        #expect(box.calls == ["first", "second", "second", "third"])
        #expect(restarted.entries.allSatisfy { $0.status == .completed && !$0.reservedByQueue })
        let completed = try #require(restarted.entries.first?.destination)
        await restarted.cancel(restarted.entries[0].id)
        restarted.clearCompleted()
        #expect(box.queue().entries.isEmpty)
        #expect(FileManager.default.fileExists(atPath: completed.appending(path: "first").path))
    }

    @Test func terminationCheckpointsBeforeWorkerExits() async throws {
        let box = try Fixture()
        defer { box.remove() }
        box.interrupt = "file"
        let queue = box.enqueue(["file", "later"])
        queue.start()
        let folder = try await box.waitForPartial(queue)
        box.notifications.post(name: NSApplication.willTerminateNotification, object: nil)
        let saved = try #require(try RecoveryStorage.read([RestoreQueueEntry].self, from: box.storage))
        #expect(saved.map(\.status) == [.paused, .queued])
        #expect(saved[0].reservedByQueue)
        #expect(saved[0].destination == folder)
        await queue.waitUntilIdle()
        #expect(!FileManager.default.fileExists(atPath: folder.path))
        #expect(box.calls == ["file"])
    }

    @Test func cancelWaitsForRunnerAndOnlyRemovesItsPartialFolder() async throws {
        let box = try Fixture()
        defer { box.remove() }
        box.interrupt = "file"
        let queue = box.enqueue(["file"])
        queue.start()
        let partial = try await box.waitForPartial(queue)
        let outside = box.root.appending(path: "outside")
        try Data("safe".utf8).write(to: outside)
        try FileManager.default.createSymbolicLink(at: partial.appending(path: "link"), withDestinationURL: outside)
        await queue.cancel(queue.entries[0].id)
        #expect(!FileManager.default.fileExists(atPath: partial.path))
        #expect(try Data(contentsOf: outside) == Data("safe".utf8))
        #expect(box.queue().entries.first?.status == .cancelled)
        queue.remove(queue.entries[0].id)
        #expect(box.queue().entries.isEmpty)
    }

    @Test func cleanupRefusesUnownedReplacedParentAndExternalDirectories() async throws {
        let box = try Fixture()
        defer { box.remove() }
        let parent = box.root.appending(path: "parent")
        try RestoreJob.reserve(parent)
        var saved = box.enqueue(["item"]).entries
        let outside = box.root.appending(path: "outside")
        try saved[0].reserve(outside)
        let marker = outside.appending(path: ".restore-\(saved[0].id.uuidString)")
        saved[0].status = .paused
        saved[0].reservedByQueue = false
        try await saved[0].cleanPartial()
        #expect(FileManager.default.fileExists(atPath: marker.path))
        saved[0].reservedByQueue = true
        var differentParent = RestoreQueueEntry(scope: box.config.scope, snapshot: box.snapshot, directory: "/source",
                                                node: box.node("item"), parent: parent)
        let other = box.root.appending(path: "other")
        try differentParent.reserve(other)
        try await differentParent.cleanPartial()
        #expect(FileManager.default.fileExists(atPath: other.path))
        saved[0].destination = box.root
        try await saved[0].cleanPartial()
        #expect(FileManager.default.fileExists(atPath: marker.path))
        saved[0].destination = outside
        try FileManager.default.moveItem(at: outside, to: parent.appending(path: "moved"))
        try FileManager.default.copyItem(at: parent.appending(path: "moved"), to: outside)
        try RecoveryStorage.write(saved, to: box.storage)
        await box.queue().cancel(saved[0].id)
        #expect(FileManager.default.fileExists(atPath: outside.path))
    }

    @Test func validatesSummaryPresenceAndTypeThenRetries() async throws {
        let box = try Fixture()
        defer { box.remove() }
        box.noSummary = "no-summary"
        box.missing = "missing"
        box.wrongType = "wrong"
        let queue = box.enqueue(["no-summary", "missing", "wrong"])
        queue.start()
        await queue.waitUntilIdle()
        for entry in queue.entries {
            guard case .failed = entry.status else { Issue.record("Accepted invalid output"); continue }
        }
        #expect(!FileManager.default.fileExists(atPath: box.log.path))
        box.missing = nil
        queue.retry(queue.entries[1].id)
        await queue.waitUntilIdle()
        #expect(queue.entries[1].status == .completed)
        #expect(box.calls == ["no-summary", "missing", "wrong", "missing"])
    }

    @Test func checksScopeAndFreeSpaceBeforeEachItem() async throws {
        let box = try Fixture()
        defer { box.remove() }
        let queue = box.enqueue(["file"])
        box.config.host = "different"
        queue.start()
        await queue.waitUntilIdle()
        guard case .failed(let scope) = queue.entries[0].status else { Issue.record("Ignored scope"); return }
        #expect(scope.contains("changed"))
        box.config.host = "test-mac"
        box.free = 3
        queue.retry(queue.entries[0].id)
        await queue.waitUntilIdle()
        guard case .failed(let space) = queue.entries[0].status else { Issue.record("Ignored free space"); return }
        #expect(space.contains("free space"))
        #expect(queue.entries[0].destination == nil)
        #expect(box.calls.isEmpty)
    }

    @Test func corruptQueueIsPreserved() throws {
        let box = try Fixture()
        defer { box.remove() }
        try RecoveryStorage.write("invalid", to: box.storage)
        let queue = box.enqueue(["item"])
        #expect(queue.storageError != nil)
        #expect(try RecoveryStorage.read(String.self, from: box.storage) == "invalid")
    }

    @Test func realLocalArchiveRoundTripAndDrill() async throws {
        guard let binary = SetupEnvironment.findRestic() else { return }
        let box = try Fixture()
        defer { box.remove() }
        let launcher = box.root.appending(path: "local-restic")
        try Data("#!/bin/sh\nexec \(binary) --no-cache \"$@\"\n".utf8).write(to: launcher)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: launcher.path)
        box.config.resticBinary = launcher.path
        let source = LocalArchive(folder: box.root.appending(path: "archive"), passwordFile: box.root.appending(path: "access"),
                                  binary: launcher.path)
        try Data(UUID().uuidString.utf8).write(to: source.passwordFile)
        let file = box.root.appending(path: "sample[1].txt")
        try Data("original".utf8).write(to: file)
        let folder = box.root.appending(path: "batch")
        try RestoreJob.reserve(folder)
        try Data("nested".utf8).write(to: folder.appending(path: "child"))
        for command in [["init"], ["backup", file.path, folder.path]] {
            let result = await Shell.run(launcher.path, source.options + command)
            try #require(result.status == 0, "\(result.errorOutput)")
        }
        let snapshot = try #require(try await Restic.snapshots(source: source).first)
        let nodes = try await Restic.list(snapshot, directory: box.root.path).children
        let node = try #require(nodes.first { $0.name == file.lastPathComponent })
        let batch = try #require(nodes.first { $0.isDirectory })
        let queue = RestoreQueue(fileURL: box.storage, statusLogURL: box.log, config: { box.config }, freeSpace: { _ in 100 })
        queue.enqueue(scope: box.config.scope, snapshot: snapshot, directory: box.root.path, items: [node, batch], parent: box.root)
        queue.reload()
        queue.start()
        await queue.waitUntilIdle()
        #expect(queue.entries.map(\.status) == [.completed, .completed])
        let nested = try #require(queue.entries[1].destination)
        #expect(try Data(contentsOf: nested.appending(path: "batch/child")) == Data("nested".utf8))
        let destination = try #require(queue.entries[0].destination)
        #expect(try Data(contentsOf: destination.appending(path: node.name)) == Data(contentsOf: file))
        let drill = RecoveryDrill(storage: box.root.appending(path: "drills"), temporaryDirectory: box.root)
        let result = try await drill.run(snapshot: snapshot, scope: box.config.scope, files: [file])
        #expect(result.files.first?.outcome == .matched)
        #expect(result.status == .passed)
        let absent = box.root.appending(path: "absent")
        try Data("new".utf8).write(to: absent)
        let missing = try await drill.run(snapshot: snapshot, scope: box.config.scope, files: [absent])
        #expect(missing.files.first?.outcome == .missingInSnapshot)
    }
}
