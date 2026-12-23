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

    private func node(_ name: String, size: Int64? = nil) -> SnapshotNode {
        SnapshotNode(name: name, type: size == nil ? "dir" : "file", path: "/home/" + name,
                     size: size, mtime: Date(timeIntervalSince1970: 1))
    }

    @Test func restoreRowsKeepFoldersFirstAcrossSortOrders() {
        let nodes = [node("a.txt", size: 10), node("z"), node("b.txt", size: 30), node("c")]
        let byName = [KeyPathComparator(\SnapshotNode.name, comparator: .localizedStandard)]
        let bySize = [KeyPathComparator(\SnapshotNode.sortSize, order: .reverse)] + byName
        #expect(RestoreView.sortedRows(nodes: nodes, search: "", sortOrder: byName).map(\.name)
                == ["c", "z", "a.txt", "b.txt"])
        #expect(RestoreView.sortedRows(nodes: nodes, search: "", sortOrder: bySize).map(\.name)
                == ["c", "z", "b.txt", "a.txt"])
    }

    @Test func restoreRowsFilterNamesCaseInsensitively() {
        let nodes = [node("notes 10.txt", size: 2), node("Notes 2.txt", size: 1), node("My Notes"), node("Other")]
        let order = [KeyPathComparator(\SnapshotNode.name, comparator: .localizedStandard)]
        #expect(RestoreView.sortedRows(nodes: nodes, search: "NOTES", sortOrder: order).map(\.name)
                == ["My Notes", "Notes 2.txt", "notes 10.txt"])
        #expect(RestoreView.sortedRows(nodes: nodes, search: "home", sortOrder: order).isEmpty)
        #expect(RestoreView.sortedRows(nodes: [], search: "", sortOrder: order).isEmpty)
    }

    @Test @MainActor func restoreIconKeysGroupFoldersAndNormalizeExtensions() {
        #expect(FileIconCache.Key(node("Books.pdf")) == .folder)
        #expect(FileIconCache.Key(node("a.PDF", size: 1)) == .file("pdf"))
        #expect(FileIconCache.Key(node("b.pdf", size: 4)) == FileIconCache.Key(node("a.PDF", size: 1)))
        #expect(FileIconCache.Key(node("archive.tar.GZ", size: 2)) == .file("gz"))
        #expect(FileIconCache.Key(node("README", size: 1)) == .file(""))
        #expect(FileIconCache.Key(node(".hidden", size: 1)) == .file(""))
    }

    @Test func compactionCadenceReflectsConfiguredDays() {
        #expect(ScheduleView.compactionCadence(days: 1) == "daily")
        #expect(ScheduleView.compactionCadence(days: 7) == "weekly")
        #expect(ScheduleView.compactionCadence(days: 2) == "every 2 days")
        #expect(ScheduleView.compactionCadence(days: 90) == "every 90 days")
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
        #expect(stopped.record.detail.contains("stopped because macOS Restic Pilot quit"))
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

    private func history(_ source: Snapshot, count: Int = 23) -> [Snapshot] {
        (0..<count).map { index in
            Snapshot(source: source.source, id: "s\(index)", shortID: "s\(index)",
                     time: source.time.addingTimeInterval(-Double(index) * 60),
                     hostname: source.hostname, paths: source.paths, tags: nil, summary: nil)
        }
    }

    private static let findScript = #"""
    cd "$2" || exit 9
    shift 4
    [ "$1" = find ] || exit 10
    case " $* " in *" --json --no-lock --ignore-case "*) ;; *) exit 11 ;; esac
    echo "$*" >> calls
    shift 4
    printf '['
    separator=''
    while [ "$1" = --snapshot ]; do
        id="$2"
        shift 2
        case "$id" in
            s0|s2|s21) ;;
            *) continue ;;
        esac
        printf '%s{"matches":[' "$separator"
        if [ "$id" != s0 ]; then
            printf '{"path":"/z-lost"},{"path":"/z-lost"},'
        fi
        printf '{"path":"/other/a[1]","type":"file"},{"path":"/A[1]","type":"file"},'
        printf '{"path":"/a[1]","type":"dir"},'
        bytes=42
        if [ "$id" = s21 ]; then bytes=11; fi
        printf '{"path":"/a[1]","type":"file","mtime":"2026-01-01T00:00:00Z","size":%s}],"snapshot":"%s"}' "$bytes" "$id"
        separator=','
    done
    printf ']\n'
    """#

    @Test @MainActor func findGroupsPathsNewestFirstAndPrioritizesDeletedItems() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try RestoreJob.reserve(folder)
        defer { try? FileManager.default.removeItem(at: folder) }
        let snapshots = history(try snapshot(in: folder, script: Self.findScript))
        var checks: [Int] = []
        var results: [SnapshotHit] = []
        await SnapshotLookup.run("[", in: snapshots.reversed(), latestID: "s0") { checked, failed, hits, capped in
            #expect(!capped && failed == 0)
            checks.append(checked)
            results = hits
        }
        #expect(checks == [20, 23])
        #expect(results.count == 4)
        let lost = try #require(results.first)
        #expect(lost.path == "/z-lost" && lost.deleted)
        #expect(lost.snapshots.map(\.id) == ["s2", "s21"])
        #expect(lost.firstSeen == snapshots[21].time && lost.lastSeen == snapshots[2].time)
        let present = try #require(results.first { $0.path == "/a[1]" })
        #expect(!present.deleted && present.snapshots.map(\.id) == ["s0", "s2", "s21"])
        let calls = try String(contentsOf: folder.appending(path: "calls"), encoding: .utf8).split(separator: "\n")
        #expect(calls.map { $0.components(separatedBy: "--snapshot ").count - 1 } == [20, 3])
    }

    @Test @MainActor func deletedOnlyDoesNotSpendLimitOnCurrentFiles() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try RestoreJob.reserve(folder)
        defer { try? FileManager.default.removeItem(at: folder) }
        let snapshots = history(try snapshot(in: folder, script: Self.findScript))
        var results: [SnapshotHit] = []
        await SnapshotLookup.run("a", in: snapshots, latestID: "s0", deletedOnly: true, limit: 2) { _, _, hits, capped in
            #expect(!capped)
            results = hits
        }
        #expect(results.map(\.path) == ["/z-lost"])
        #expect(results.first?.snapshots.map(\.id) == ["s2", "s21"])
    }

    @Test @MainActor func cappedAndCancelledFindStopBeforeAnotherBatch() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try RestoreJob.reserve(folder)
        defer { try? FileManager.default.removeItem(at: folder) }
        let snapshots = history(try snapshot(in: folder, script: Self.findScript))
        await SnapshotLookup.run("a", in: snapshots, latestID: "s0", limit: 2) { checked, failed, hits, capped in
            #expect(capped && hits.count == 2 && checked == 20 && failed == 0)
        }
        let task = Task {
            await SnapshotLookup.run("a", in: snapshots, latestID: "s0") { checked, _, _, _ in
                #expect(checked == 20)
                withUnsafeCurrentTask { $0?.cancel() }
            }
        }
        await task.value
        let calls = try String(contentsOf: folder.appending(path: "calls"), encoding: .utf8)
        #expect(calls.split(separator: "\n").count == 2)
    }

    @Test @MainActor func missingLatestNeverImpliesDeleted() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try RestoreJob.reserve(folder)
        defer { try? FileManager.default.removeItem(at: folder) }
        let snapshots = history(try snapshot(in: folder, script: #"""
        case " $* " in *" --snapshot s0 "*) echo 'Ignoring "s0"' >&2; echo '[]'; exit 0 ;; esac
        """# + "\n" + Self.findScript))
        var results: [SnapshotHit] = []
        await SnapshotLookup.run("a", in: snapshots, latestID: "s0") { _, failed, hits, _ in
            #expect(failed == 20)
            results = hits
        }
        #expect(!results.isEmpty && results.allSatisfy { !$0.deleted })
        await SnapshotLookup.run("a", in: [snapshots[2]], latestID: "s0") { _, _, hits, _ in
            #expect(hits.allSatisfy { !$0.deleted })
        }
    }

    @Test @MainActor func versionsMatchExactPathAndKeepEverySnapshot() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try RestoreJob.reserve(folder)
        defer { try? FileManager.default.removeItem(at: folder) }
        let snapshots = history(try snapshot(in: folder, script: Self.findScript))
        var checks: [Int] = []
        var versions: [FileVersion] = []
        await VersionSearch.run(path: "/a[1]", in: snapshots) { checked, failed, found in
            checks.append(checked)
            #expect(failed == 0)
            versions = found
        }
        #expect(checks == [20, 23])
        #expect(versions.count == 2)
        #expect(versions.first { $0.size == 42 }?.snapshots.map(\.id) == ["s0", "s2"])
        #expect(versions.first { $0.size == 11 }?.snapshots.map(\.id) == ["s21"])
        let calls = try String(contentsOf: folder.appending(path: "calls"), encoding: .utf8).split(separator: "\n")
        #expect(calls.count == 2 && calls.allSatisfy { $0.hasSuffix(#"-- /a\[1\]"#) })
    }

    @Test func successfulRootListingNeedsNoRootNode() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try RestoreJob.reserve(folder)
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = try snapshot(in: folder, script: #"""
        case "$7" in
            /|/home)
              echo '{"message_type":"node","name":"/","path":"/","type":"dir","mtime":"2026-01-01T00:00:00Z"}'
              echo '{"message_type":"node","name":"home","path":"/home","type":"dir","mtime":"2026-01-01T00:00:00Z"}'
              echo '{"message_type":"node","name":"file","path":"/home/file","type":"file","mtime":"2026-01-01T00:00:00Z"}' ;;
            /missing) ;;
            *) exit 3 ;;
        esac
        """#)
        let root = try await Restic.list(source, directory: "/")
        #expect(root.exists && root.children.map(\.path) == ["/home"])
        let home = try await Restic.list(source, directory: "/home///")
        #expect(home.exists && home.children.map(\.path) == ["/home/file"])
        #expect(try await !Restic.list(source, directory: "/missing/").exists)
        let empty = try snapshot(in: folder, script: "exit 0")
        #expect(try await Restic.list(empty, directory: "/").exists)
        let failure = try snapshot(in: folder, script: "exit 1")
        await #expect(throws: Restic.Failure.self) { _ = try await Restic.list(failure, directory: "/") }
    }

    @Test func trailingSlashDiffDirectoryResolvesToNodeID() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try RestoreJob.reserve(folder)
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = try snapshot(in: folder, script: #"""
        [ "$7" = /home/docs ] || exit 3
        echo '{"message_type":"node","name":"docs","path":"/home/docs","type":"dir","mtime":"2026-01-01T00:00:00Z"}'
        echo '{"message_type":"node","name":"dirA","path":"/home/docs/dirA","type":"dir","mtime":"2026-01-01T00:00:00Z"}'
        """#)
        let removedDir = DiffChange(path: "/home/docs/dirA/", modifier: "-")
        let target = RestoreView.revealTarget(for: removedDir.path)
        #expect(target.directory == "/home/docs")
        #expect(target.selection == "/home/docs/dirA")
        let listing = try await Restic.list(source, directory: target.directory)
        #expect(listing.exists)
        #expect(listing.children.contains { $0.id == target.selection })
        let rootTarget = RestoreView.revealTarget(for: "/")
        #expect(rootTarget.directory == "/" && rootTarget.selection == nil)
    }

    @Test func unavailableSelectionAndDiffActionsNeverSubstituteLatest() {
        let latest = Snapshot(id: "latest", shortID: "latest", time: .now, hostname: "fixture", paths: [], tags: nil, summary: nil)
        let older = history(latest, count: 2)[1]
        #expect(Snapshot.resolve(nil, in: [latest]) == latest)
        #expect(Snapshot.resolve(older.id, in: [latest]) == nil)
        #expect(Snapshot.resolve(older.id, in: []) == nil)
        #expect(Snapshot.resolve(older.id, in: [latest, older]) == older)
        let removed = DiffChange(path: "/home/item", modifier: "-")
        #expect(removed.restoreSource(current: latest, previous: older) == older)
        #expect(removed.restoreSource(current: latest, previous: nil) == nil)
        for modifier in ["+", "M", "U", "T"] {
            let changed = DiffChange(path: removed.path, modifier: modifier)
            #expect(changed.restoreSource(current: latest, previous: older) == latest)
        }
    }

    @Test func directoryHistoryBranchesAfterBack() {
        var history = DirectoryHistory("/")
        history.goBack()
        history.open("/home")
        history.open("/home")
        history.open("/home/docs")
        history.goBack()
        #expect(history.current == "/home" && history.canGoForward)
        history.goForward()
        #expect(history.current == "/home/docs" && !history.canGoForward)
        history.goBack()
        history.open("/home/photos")
        #expect(!history.canGoForward)
        history.goBack()
        history.goBack()
        #expect(history.current == "/" && !history.canGoBack)
    }

    @Test @MainActor func measurementsDebounceCoalesceAndSeparateSources() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try RestoreJob.reserve(folder)
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = try snapshot(in: folder, script: #"""
        [ "$5" = ls ] && [ "$6" = --recursive ] || exit 9
        echo "$7 $8" >> "$2/calls"
        echo '{"type":"file","size":30}'
        """#)
        let cache = FolderMeasurements()
        let abandoned = Task { try await cache.measure(source, path: "/other", scope: "one") }
        try await Task.sleep(for: .milliseconds(20))
        abandoned.cancel()
        await #expect(throws: CancellationError.self) { _ = try await abandoned.value }
        let first = Task { try await cache.measure(source, path: "/home", scope: "one") }
        let second = Task { try await cache.measure(source, path: "/home", scope: "one") }
        let third = Task { try await cache.measure(source, path: "/home", scope: "one") }
        try await Task.sleep(for: .milliseconds(20))
        third.cancel()
        await #expect(throws: CancellationError.self) { _ = try await third.value }
        #expect(try await first.value.files == 1)
        #expect(try await second.value.bytes == 30)
        #expect(try await cache.measure(source, path: "/home", scope: "one").bytes == 30)
        let calls = folder.appending(path: "calls")
        #expect(try String(contentsOf: calls, encoding: .utf8).split(separator: "\n").count == 1)
        var other = source
        other.source = LocalArchive(folder: folder, passwordFile: folder.appending(path: "second"), binary: try #require(source.source).binary)
        _ = try await cache.measure(other, path: "/home", scope: "one")
        _ = try await cache.measure(source, path: "/home", scope: "two")
        _ = try await cache.measure(source, path: "/other", scope: "one")
        _ = try await cache.measure(history(source)[1], path: "/home", scope: "one")
        #expect(try String(contentsOf: calls, encoding: .utf8).split(separator: "\n").count == 5)
    }

    @Test @MainActor func recentRestoresCombineSessionAndLogWithinScope() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try RestoreJob.reserve(folder)
        defer { try? FileManager.default.removeItem(at: folder) }
        let restored = try await restore(#"""
        touch doc
        echo '{"message_type":"summary","files_restored":1}'
        """#)
        let entry = try #require(RecentRestore(job: restored.job))
        let destination = folder.appending(path: "previous  restore")
        try RestoreJob.reserve(destination)
        let runs = RunRecord.parseLines("""
        2026-01-02 12:00 OK   restore local 1 item from abcd1234 to ~/previous  restore  100 bytes  3s
        2026-01-02 11:01 OK   restore test  1 file matched  10 bytes  2s
        2026-01-02 11:00 FAIL restore 1 item from abcd1234 to ~/missing  0 bytes  0s
        """) + [restored.record]
        let entries = RecentRestore.entries(runs: runs, session: [entry], scope: "origin", home: folder)
        try #require(entries.count == 3)
        #expect(entries[0].destination == restored.job.destination)
        #expect(!entries[0].available)
        #expect(entries[1].destination?.path == destination.path && entries[1].available)
        #expect(entries[2].destination == nil)
        #expect(RecentRestore.entries(runs: [], session: [entry], scope: "other", home: folder).isEmpty)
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
