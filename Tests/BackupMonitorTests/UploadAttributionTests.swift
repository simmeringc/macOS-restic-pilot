import Foundation
import Testing
@testable import BackupMonitor

@Suite struct UploadAttributionTests {
    private let home = "/tmp/fixture"
    private let statistics = """
        {"message_type": "statistics", "changed_files": 2,
         "added": {"files": 2, "dirs": 1, "bytes": 12000},
         "removed": {"files": 1, "dirs": 0, "bytes": 7200}}
        """.replacingOccurrences(of: "\n", with: "")
    private let empty = #"{"message_type":"statistics","changed_files":0,"added":{"files":0,"bytes":0},"removed":{"files":0,"bytes":0}}"#

    private func snapshot(_ index: Int, packed: Int64? = 100, host: String = "my-mac",
                          roots: [String]? = nil, initial: Bool = false, source: LocalArchive? = nil) -> Snapshot {
        let date = Date(timeIntervalSince1970: Double(index))
        let summary = packed.map {
            Snapshot.Summary(backupStart: date, backupEnd: date, filesNew: 2, filesChanged: 2, filesUnmodified: 9,
                             dataAdded: 8000, dataAddedPacked: $0, totalFilesProcessed: 13, totalBytesProcessed: 30000)
        }
        return Snapshot(source: source, id: "id\(index)", shortID: "s\(index)", time: date, hostname: host,
                        paths: roots ?? [home], tags: initial ? ["initial"] : nil, summary: summary)
    }

    private func pair(roots: [String]? = nil, packed: Int64? = 100, source: LocalArchive? = nil) -> UploadAttribution.Comparison {
        .init(previous: snapshot(1, roots: roots, source: source),
              snapshot: snapshot(2, packed: packed, roots: roots, source: source))
    }

    private func change(_ path: String, _ modifier: String = "+") -> String {
        #"{"message_type":"change","path":"\#(path)","modifier":"\#(modifier)"}"#
    }

    private func analyzer(_ lines: [String], limit: Int = 25_000) -> UploadAttribution {
        UploadAttribution(changeLimit: limit, home: home, wrapper: "/fixture/wrapper") { executable, arguments, consume in
            #expect(executable == "/usr/bin/env")
            #expect(arguments == ["BM_EXPECTED_SCOPE=test", "/fixture/wrapper", "diff", "id1", "id2", "--json", "--no-lock"])
            for line in lines { await consume(line) }
            return .init(status: 0, output: "", errorOutput: "")
        }
    }

    @Test func ranksFileActivitySeparatelyFromPackedAndLogicalBytes() async throws {
        let engine = analyzer([
            change("\(home)/data/"), change("\(home)/data/dev-local/project/code", "M"),
            change("\(home)/data/dev-local/project/readme"), change("\(home)/data/archive/old", "-"),
            change("\(home)/Library/Application Support/db", "M"), change("\(home)/Downloads/file"),
            change("\(home)/data/permissions", "U"), statistics
        ])
        let report = try await engine.analyze(pair(), expectedScope: "test")
        #expect(report.packedBytes == 100)
        #expect(report.statistics.added.bytes == 12000)
        #expect(report.statistics.removed.bytes == 7200)
        #expect(report.statistics.added.dirs == 1)
        #expect(report.statistics.changedFiles == 2)
        #expect(report.statistics.added.files == 2)
        #expect(report.statistics.removed.files == 1)
        #expect(report.statistics.totalFiles == 5)
        #expect(!report.truncated)
        #expect(report.folders.map(\.path) == ["~/data", "~/Downloads", "~/Library"])
        let data = try #require(report.folders.first)
        #expect(data.totalChanges == 4)
        #expect(data.addedCount == 1 && data.modifiedCount == 1 && data.removedCount == 1 && data.metadataCount == 1)
        #expect(data.children.map(\.path) == ["~/data/dev-local", "~/data/archive"])
        #expect(data.children.first?.modifiedCount == 1)
        #expect(data.children.first?.addedCount == 1)
        #expect(report.folders.last?.children.first?.path == "~/Library/Application Support")
        #expect(report.folders[1].children.isEmpty)
    }

    @Test func rootsAndAliasesRespectComponentBoundaries() async throws {
        let engine = analyzer([
            change("/private/tmp/fixture/data/dev-local/file"),
            change("/tmp/fixture/file"), change("/tmp/fixture-other/docs/file"),
            change("/Volumes/Drive/Projects/Client/draft"), change("/Volumes/Drive/Projects/design"),
            change("/var/archive/Media/Audio/song"), change("/private/var/archive/Media/Audio/track"), statistics
        ])
        let report = try await engine.analyze(pair(roots: ["/private/tmp/fixture/data", "/Volumes/Drive", "/var/archive"]),
                                              expectedScope: "test")
        #expect(report.folders.map(\.path) == ["/Volumes/Drive/Projects", "/private/var/archive/Media", "/private", "~", "~/data"])
        #expect(report.folders[0].children.map(\.path) == ["/Volumes/Drive/Projects/Client"])
        #expect(report.folders[1].children.first?.totalChanges == 2)
        #expect(report.folders[2].children.first?.path == "/private/tmp")
        #expect(report.folders[4].children.first?.path == "~/data/dev-local")
    }

    @Test func rootFilesAndOldHomeNames() async throws {
        let engine = analyzer([change("/Users/fixture/Downloads/item"), change("/system/file"), change("/item"), statistics])
        let report = try await engine.analyze(pair(roots: ["/Users/fixture/Downloads", "/"]), expectedScope: "test")
        #expect(report.folders.map(\.path) == ["/", "/system", "~/Downloads"])
    }

    @Test func truncationKeepsFullStatisticsAndStopsAddingFolders() async throws {
        let lines = [change("\(home)/a/file"), change("\(home)/b/file"), change("\(home)/c/file"),
                     #"{"path":"/other","modifier":"-", "message_type": "change"}"#, statistics]
        let report = try await analyzer(lines, limit: 2).analyze(pair(), expectedScope: "test")
        #expect(report.truncated && report.changeLimit == 2)
        #expect(report.folders.map(\.path) == ["~/a", "~/b"])
        #expect(report.statistics.totalFiles == 5)
        #expect(report.statistics.added.bytes == 12000)
        let exact = try await analyzer(lines, limit: 4).analyze(pair(), expectedScope: "test")
        #expect(!exact.truncated)
        let zero = try await analyzer(lines, limit: 0).analyze(pair(), expectedScope: "test")
        #expect(zero.truncated && zero.folders.isEmpty)
        #expect(zero.statistics.removed.bytes == 7200)
    }

    @Test func defaultBudgetDrainsALargeStream() async throws {
        let engine = UploadAttribution(home: home) { _, _, consume in
            let line = change("\(home)/Downloads/file")
            for _ in 0..<25_000 { await consume(line) }
            await consume(change("\(home)/beyond-limit/item"))
            await consume(#"{"message_type":"statistics","changed_files":0,"added":{"files":25001,"bytes":99000},"removed":{"files":0,"bytes":0}}"#)
            return .init(status: 0, output: "", errorOutput: "")
        }
        let report = try await engine.analyze(pair(), expectedScope: "test")
        #expect(report.truncated)
        #expect(report.folders.map(\.path) == ["~/Downloads"])
        #expect(report.folders.first?.addedCount == 25_000)
        #expect(report.statistics.totalFiles == 25_001)
    }

    @Test func missingSummaryAndEmptyDiffRemainDistinctFromZeroUpload() async throws {
        let report = try await analyzer([empty]).analyze(pair(packed: nil), expectedScope: "test")
        #expect(report.packedBytes == nil)
        #expect(report.folders.isEmpty && !report.truncated)
        #expect(report.statistics.totalFiles == 0)
        let zero = try await analyzer([empty]).analyze(pair(packed: 0), expectedScope: "test")
        #expect(zero.packedBytes == 0)
    }

    @Test func recentMedianFiltersHostAndKeepsFullAndUnknownComparisonsSelectable() {
        let inventory = [snapshot(8, packed: nil), snapshot(6, packed: 1000), snapshot(5, host: "another-mac"),
                         snapshot(0, packed: 90000), snapshot(1, packed: 10000), snapshot(2, packed: 200),
                         snapshot(3, packed: 400), snapshot(4, packed: 200), snapshot(7, packed: 50000, initial: true)]
        let choices = UploadAttribution.Candidates(inventory: inventory, host: "my-mac", recentLimit: 6)
        #expect(choices.median == 300)
        #expect(choices.largest?.id == "id6")
        #expect(choices.outliers == ["id6"])
        #expect(choices.newestFirst.map(\.id) == ["id8", "id7", "id6", "id4", "id3", "id2", "id1"])
        #expect(choices.largest?.previous.id == "id4")
        #expect(choices.newestFirst.first?.packedBytes == nil)
        #expect(choices.newestFirst.last?.previous.id == "id0")
    }

    @Test func noPredecessorOrInsufficientBaseline() {
        for inventory in [[], [snapshot(0, initial: true)], [snapshot(0), snapshot(1, host: "another-mac")]] {
            let choices = UploadAttribution.Candidates(inventory: inventory, host: "my-mac")
            #expect(choices.newestFirst.isEmpty && choices.outliers.isEmpty)
            #expect(choices.median == nil && choices.largest == nil)
        }
        let single = UploadAttribution.Candidates(inventory: [snapshot(1), snapshot(2)], host: "my-mac")
        #expect(single.median == nil && single.outliers.isEmpty)
        #expect(single.largest?.id == "id2")
    }

    @Test func zeroBaselineIgnoresTinyUploadsAndRecognizesLargeOnes() {
        let zeros = (0...4).map { snapshot($0, packed: 0) }
        let flat = UploadAttribution.Candidates(inventory: zeros, host: "my-mac")
        #expect(flat.median == 0 && flat.outliers.isEmpty)
        let mixed = UploadAttribution.Candidates(inventory: zeros + [snapshot(5), snapshot(6, packed: 2_000_000)], host: "my-mac")
        #expect(mixed.median == 0)
        #expect(mixed.outliers == ["id6"])
    }

    @Test func malformedOrMissingStatisticsCannotMasqueradeAsAnEmptyDiff() async {
        for lines in [[], [change("/file")], ["broken", empty], [#"{"message_type":"change"}"#, empty],
                      [#"{"message_type":"statistics"}"#], [empty.replacingOccurrences(of: "0", with: "-1")]] {
            await #expect(throws: Restic.Failure.self) {
                try await analyzer(lines).analyze(pair(), expectedScope: "test")
            }
        }
    }

    @Test func localArchiveUsesItsOwnBinaryAndOptionsAndRejectsMixedSources() async throws {
        let source = LocalArchive(folder: URL(filePath: "/fixture/archive"), passwordFile: URL(filePath: "/fixture/file"),
                                  binary: "/fixture/restic")
        let engine = UploadAttribution(home: home) { executable, arguments, consume in
            #expect(executable == source.binary)
            #expect(arguments == source.options + ["diff", "id1", "id2", "--json", "--no-lock"])
            await consume(empty)
            return .init(status: 0, output: "", errorOutput: "")
        }
        _ = try await engine.analyze(pair(source: source), expectedScope: "test")
        let mixed = UploadAttribution.Comparison(previous: snapshot(1), snapshot: snapshot(2, source: source))
        await #expect(throws: Restic.Failure.self) { try await engine.analyze(mixed, expectedScope: "test") }
    }

    private func fakeWrapper(_ body: String) throws -> URL {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let file = root.appending(path: "fake-restic")
        try "#!/bin/zsh\n\(body)\n".write(to: file, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path)
        return file
    }

    @Test func nonzeroExitDiscardsEvenValidOutput() async throws {
        let wrapper = try fakeWrapper("""
            print -r -- '\(empty)'
            print -u2 -- "repository unavailable"
            exit 10
            """)
        defer { try? FileManager.default.removeItem(at: wrapper.deletingLastPathComponent()) }
        do {
            _ = try await UploadAttribution(home: home, wrapper: wrapper.path).analyze(pair(), expectedScope: "test")
            Issue.record("Expected failure")
        } catch {
            #expect(error.localizedDescription == "repository unavailable")
        }
    }

    @Test func cancellingTerminatesTheScopedSubprocess() async throws {
        let wrapper = try fakeWrapper("""
            [[ $BM_EXPECTED_SCOPE == test && "$*" == "diff id1 id2 --json --no-lock" ]] || exit 2
            print -r -- $$ > "$0.pid"
            exec /bin/sleep 10
            """)
        defer { try? FileManager.default.removeItem(at: wrapper.deletingLastPathComponent()) }
        let engine = UploadAttribution(home: home, wrapper: wrapper.path)
        let task = Task { try await engine.analyze(pair(), expectedScope: "test") }
        defer { task.cancel() }
        let marker = wrapper.appendingPathExtension("pid")
        var pid: Int32?
        for _ in 0..<200 {
            if let value = try? String(contentsOf: marker, encoding: .utf8) {
                pid = Int32(value.trimmingCharacters(in: .whitespacesAndNewlines))
                if pid != nil { break }
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        let child = try #require(pid)
        #expect(kill(child, 0) == 0)
        let start = ContinuousClock.now
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(start.duration(to: .now) < .seconds(2))
        #expect(kill(child, 0) == -1 && errno == ESRCH)
    }
}
