import Foundation
import Testing
@testable import BackupMonitor

/// No installed wrapper, repository, app preferences or remote data.
@Suite struct RecoveryTests {
    private func snapshot(in folder: URL, script: String) throws -> Snapshot {
        let binary = folder.appending(path: "fake-restic")
        try ("#!/bin/sh\n" + script + "\n").write(to: binary, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: binary.path)
        let source = LocalArchive(folder: folder, passwordFile: folder.appending(path: "unused"), binary: binary.path)
        return Snapshot(source: source, id: "c3b67e1c00", shortID: "c3b67e1c", time: .now,
                        hostname: "fixture", paths: ["/home"], tags: nil, summary: nil)
    }

    @Test func reservesExactlyOnce() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try RestoreJob.reserve(folder)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "existing.txt")
        try Data("original".utf8).write(to: file)
        #expect(throws: CocoaError.self) { try RestoreJob.reserve(folder) }
        #expect(try String(contentsOf: file, encoding: .utf8) == "original")
    }

    @Test func temporaryCopiesRequireEnoughSpace() {
        #expect(TemporaryCopy.spaceProblem(bytes: 6_200_000_000_000, available: 100_000_000_000) != nil)
        #expect(TemporaryCopy.spaceProblem(bytes: 10, available: nil) != nil)
        #expect(TemporaryCopy.spaceProblem(bytes: nil, available: 10) != nil)
        #expect(TemporaryCopy.spaceProblem(bytes: 10, available: 100) == nil)
    }

    @Test func runCancellationStopsChildAndDrainsBothPipes() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try RestoreJob.reserve(folder)
        defer { try? FileManager.default.removeItem(at: folder) }
        let ready = folder.appending(path: "ready")
        let task = Task {
            await Shell.run("/bin/sh", ["-c", #"""
            read line
            echo "$line"
            echo warning >&2
            echo $$ > "$READY"
            exec /bin/sleep 10
            """#], environment: ["READY": ready.path], input: Data("hello\n".utf8))
        }
        defer { task.cancel() }
        let deadline = ContinuousClock.now + .seconds(5)
        while !FileManager.default.fileExists(atPath: ready.path) && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let pid = try #require(Int32(String(contentsOf: ready, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)))
        #expect(kill(pid, 0) == 0)
        let start = ContinuousClock.now
        task.cancel()
        let result = await task.value
        #expect(ContinuousClock.now - start < .seconds(2))
        #expect(kill(pid, 0) == -1 && errno == ESRCH)
        #expect(result.status != 0)
        #expect(result.output == "hello\n")
        #expect(result.errorOutput == "warning\n")
    }

    @Test func cancelledRunNeverLaunches() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try RestoreJob.reserve(folder)
        defer { try? FileManager.default.removeItem(at: folder) }
        let marker = folder.appending(path: "unexpected")
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await Shell.run("/usr/bin/touch", [marker.path])
        }
        #expect(await task.value.status == -1)
        #expect(!FileManager.default.fileExists(atPath: marker.path))
    }

    @Test func runDrainsOutputWhileWritingLargeInput() async {
        let data = Data(repeating: 65, count: 256_000)
        let result = await Shell.run("/bin/sh", ["-c", "head -c 256000 /dev/zero >&2; cat"], input: data)
        #expect(result.status == 0)
        #expect(result.output.utf8.count == data.count)
        #expect(result.errorOutput.utf8.count == 256_000)
    }

    @Test func stopTerminatesTheRunningReader() async {
        let ready = AsyncStream.makeStream(of: String.self)
        let reader = Task {
            defer { ready.continuation.finish() }
            return await Shell.stream("/bin/sh", ["-c", "echo ready; exec /bin/sleep 3"]) { line in
                ready.continuation.yield(line)
            }
        }
        var iterator = ready.stream.makeAsyncIterator()
        #expect(await iterator.next() == "ready")
        reader.cancel()
        #expect(await reader.value.status != 0)
    }

    @Test @MainActor func streamsProgressAndKeepsAllErrors() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try RestoreJob.reserve(folder)
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = try snapshot(in: folder, script: #"""
        case " $* " in *" --overwrite never "*) ;; *) exit 9 ;; esac
        echo '{"message_type":"status","bytes_restored":32}'
        i=0
        while [ "$i" -lt 100 ]; do
          echo '{"message_type":"error","item":"a","error":{"message":"missing"}}' >&2
          i=$((i+1))
        done
        echo '{"message_type":"summary","files_restored":1,"files_skipped":2,"bytes_restored":64}'
        echo '{"message_type":"exit_error","message":"some files failed"}' >&2
        exit 1
        """#)
        let node = SnapshotNode(name: "doc", type: "file", path: "/home/doc", size: 64, mtime: .now)
        var updates: [Int64] = []
        let (result, output) = await Restic.restore(snapshot: source, directory: "/home", items: [node], destination: folder) {
            updates.append($0.bytesRestored ?? 0)
        }
        #expect(result.status == 1)
        #expect(updates == [32, 64])
        #expect(output.errors.filter { $0 == "a: missing" }.count == 100)
        #expect(output.errors.contains { $0.contains("2 existing files") })
        #expect(output.exitMessage == "some files failed")
    }

    @Test @MainActor func summaryOnErrorStreamTakesPrecedence() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try RestoreJob.reserve(folder)
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = try snapshot(in: folder, script: #"""
        echo '{"message_type":"status","bytes_restored":12}'
        echo '{"message_type":"summary","bytes_restored":24,"files_restored":1}' >&2
        echo '{"message_type":"status","bytes_restored":10}' >&2
        exit 1
        """#)
        var updates: [Int64] = []
        let (_, output) = await Restic.restore(snapshot: source, directory: "/home", items: [], destination: folder) {
            updates.append($0.bytesRestored ?? 0)
        }
        #expect(updates == [12, 24])
        #expect(output.progress?.filesRestored == 1)
    }

    /// The stand-in switches the active scope after launch, then runs inside the reserved target.
    @MainActor private func restore(_ script: String, type: String = "file", expectedFiles: Int = 1,
                                    quit: Bool = false) async throws -> (job: RestoreJob, record: RunRecord) {
        let home = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try RestoreJob.reserve(home)
        defer { try? FileManager.default.removeItem(at: home) }
        let source = try snapshot(in: home, script: """
        set -e
        while [ "$#" -gt 1 ] && [ "$1" != --target ]; do shift; done
        [ "$1" = --target ] && cd "$2" || exit 9
        touch ../switched
        \(script)
        """)
        let node = SnapshotNode(name: "doc", type: type, path: "/home/doc", size: nil, mtime: .now)
        let origin = Paths.Scoped(home: home, scope: "origin")
        let other = Paths.Scoped(home: home, scope: "other")
        let switched = home.appending(path: "switched")
        let job = RestoreJob(snapshot: source, directory: "/home", items: [node], measured: (expectedFiles, 0),
                             originScope: origin.scope, statusLogURL: origin.statusLog,
                             currentScope: { FileManager.default.fileExists(atPath: switched.path) ? other.scope : origin.scope },
                             destinationParent: home)
        job.start()
        defer { job.stop() }
        try #require(job.phase == .restoring)
        let deadline = ContinuousClock.now + .seconds(5)
        while job.finishedAt == nil && ContinuousClock.now < deadline {
            if quit && job.progress?.bytesRestored == 1 { job.stopForQuit() }
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(job.finishedAt != nil)
        #expect(FileManager.default.fileExists(atPath: switched.path))
        #expect(!FileManager.default.fileExists(atPath: other.statusLog.path))
        let log = try String(contentsOf: origin.statusLog, encoding: .utf8)
        let records = RunRecord.parseLines(log)
        #expect(records.count == 1)
        let record = try #require(records.first)
        #expect(record.isLocalRestore)
        return (job, record)
    }

    @Test @MainActor func completionAndQuitStayWithOrigin() async throws {
        let completed = try await restore(#"""
        touch doc
        echo '{"message_type":"summary","files_restored":1}'
        """#)
        #expect(completed.job.phase == .finished)
        #expect(completed.record.outcome == .ok)
        let stopped = try await restore(#"""
        echo '{"message_type":"status","bytes_restored":1}'
        exec /bin/sleep 3
        """#, quit: true)
        #expect(stopped.job.phase == .stopped)
        #expect(stopped.record.outcome == .warn)
        #expect(stopped.record.detail.contains("stopped because Restic Pilot quit"))
    }

    @Test @MainActor func cleanExitNeedsSummary() async throws {
        let result = try await restore(#"""
        touch doc
        echo '{"message_type":"status","files_restored":1}'
        """#)
        guard case .failed(let reason) = result.job.phase else { Issue.record("Accepted progress as a summary"); return }
        #expect(reason.contains("without reporting a restore summary"))
        #expect(result.record.outcome == .fail)
    }

    @Test @MainActor func summaryCannotSubstituteForMissingOutput() async throws {
        let result = try await restore(#"echo '{"message_type":"summary","files_restored":1}'"#)
        guard case .failed(let reason) = result.job.phase else { Issue.record("Accepted a missing file"); return }
        #expect(reason.contains("doc"))
        #expect(result.record.outcome == .fail)
    }

    @Test @MainActor func zeroFilesAllowedOnlyForEmptyFolderOrSkippedItems() async throws {
        let invalid = try await restore(#"""
        touch doc
        echo '{"message_type":"summary","files_restored":-1}'
        """#)
        #expect(invalid.record.outcome == .fail)
        let summary = #"echo '{"message_type":"summary","files_restored":0}'"#
        for (type, count, command) in [("file", 0, "touch doc"), ("dir", 1, "mkdir doc")] {
            let result = try await restore("\(command)\n\(summary)", type: type, expectedFiles: count)
            guard case .failed(let reason) = result.job.phase else { Issue.record("Accepted an empty restore"); return }
            #expect(reason.contains("no files restored"))
            #expect(result.record.outcome == .fail)
        }
        let empty = try await restore("mkdir doc\n\(summary)", type: "dir", expectedFiles: 0)
        #expect(empty.job.phase == .finished)
        #expect(empty.record.outcome == .ok)
        let skipped = try await restore(#"""
        touch doc
        echo '{"message_type":"summary","files_restored":0,"files_skipped":1}'
        """#)
        #expect(skipped.job.phase == .finished)
        #expect(skipped.job.errors.first?.contains("skipped") == true)
        #expect(skipped.record.outcome == .warn)
    }

    @Test @MainActor func danglingSymlinkIsRestored() async throws {
        let result = try await restore(#"""
        ln -s missing doc
        echo '{"message_type":"summary","files_restored":1}'
        """#, type: "symlink")
        #expect(result.job.phase == .finished)
        #expect(result.record.outcome == .ok)
    }

    @Test @MainActor func lockMessageIncludesAvailableDetail() async throws {
        for detail in [#"{"message_type":"exit_error","message":"lock held by another host"}"#,
                       #"{"message_type":"error","error":{"message":"lock held by another host"}}"#,
                       "lock held by another host"] {
            let result = try await restore("echo '\(detail)' >&2\nexit 11")
            guard case .failed(let reason) = result.job.phase else { Issue.record("Accepted locked repository"); return }
            #expect(reason.contains("locked by another operation"))
            #expect(reason.contains("lock held by another host"))
            #expect(!reason.contains("15 minutes") && !reason.contains("integrity check"))
            #expect(result.record.outcome == .fail)
        }
    }

    @Test func snapshotDiffIsBoundedAndHonorsCancellation() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try RestoreJob.reserve(folder)
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = try snapshot(in: folder, script: #"""
        echo '{"message_type":"change","path":"/home/a","modifier":"M"}'
        echo '{"message_type":"change","path":"/home/b","modifier":"+"}'
        echo '{"message_type":"statistics"}'
        """#)
        let result = try await Restic.diff(from: source, to: source, limit: 1)
        #expect(result.changes.map(\.path) == ["/home/a"])
        #expect(result.total == 2)
        let stale = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await Restic.diff(from: source, to: source)
        }
        await #expect(throws: CancellationError.self) { _ = try await stale.value }
    }

    @Test func localArchivesDoNotSpendTheB2Estimate() throws {
        let records = RunRecord.parseLines("""
        2026-09-10 12:01 OK   restore local 1 item from c3b67e1c to ~/Downloads/test  500000000000 bytes  1s
        2026-09-10 12:01 OK   restore 1 item from c3b67e1c to ~/Downloads/test-2  100 bytes  1s
        2026-09-10 12:01 OK   compare from c3b67e1c  120 bytes
        2026-09-10 12:01 WARN preview from c3b67e1c  50 bytes
        """)
        let local = try #require(records.first)
        #expect(local.isLocalRestore)
        #expect(local.count == 1)
        #expect(local.repositoryBytes == 500_000_000_000)
        #expect(B2Caps.downloadedToday(runs: records, storedBytes: nil, now: local.date) == 270)
    }
}
