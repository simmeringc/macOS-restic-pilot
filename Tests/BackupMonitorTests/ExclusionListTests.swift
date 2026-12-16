import Foundation
import AppKit
import Testing
@testable import BackupMonitor

@Suite struct ExclusionLists {
    private let text = """
    # note
    # Skipped: caches
    $HOME/Library/Caches
    $HOME/**/node_modules

    # Skipped: logs
    $HOME/Library/Logs
    *.log
    !$HOME/keep.log
    """

    @Test func blocksGroupPatternsByReason() {
        let rules = ExcludeRules(text: text, home: "/Users/alex")
        let groups = rules.groups
        #expect(groups.map(\.reason) == ["Caches", "Logs"])
        #expect(groups[0].patterns == ["~/Library/Caches", "~/**/node_modules"])
        #expect(groups[1].patterns == ["~/Library/Logs", "*.log"])
        #expect(rules.rules[0].pattern == "~/Library/Caches")
    }

    @Test func decidingRuleFollowsLaterNegations() {
        let rules = ExcludeRules(text: text, home: "/Users/alex")
        #expect(rules.decidingRule(forPath: "/Users/alex/Library/Logs") != nil)
        #expect(rules.decidingRule(forPath: "/Users/alex/keep.log") == nil)
        #expect(rules.decidingRule(forPath: "/Users/alex/Documents") == nil)
    }

    @Test func excludesListShowsAtMostThreeThenMore() {
        #expect(BackupTreeNode.listExcludes(["a", "b"]) == "a, b")
        #expect(BackupTreeNode.listExcludes(["a", "b", "c", "d", "e"]) == "a, b, c, +2 more")
    }

    @Test func partialLabelIsHasExclusions() {
        #expect(BackupTreeNode.Coverage.partial.tag == "Has exclusions")
    }

    @Test func countsItemsEachBlockSkips() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "bm-exclusions-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let fm = FileManager.default
        for dir in ["Library/Caches/a", "Library/Logs", "Documents"] { try fm.createDirectory(at: root.appending(path: dir), withIntermediateDirectories: true) }
        try Data("x".utf8).write(to: root.appending(path: "Documents/app.log"))
        try Data("x".utf8).write(to: root.appending(path: "keep.log"))
        let rules = ExcludeRules(text: text.replacingOccurrences(of: "$HOME", with: root.path), home: root.path)
        let result = ExclusionCounter.count(rules: rules, roots: [root])
        #expect(result.counts[0] == 1)   // Library/Caches, counted once and not entered
        #expect(result.counts[1] == 2)   // Library/Logs and Documents/app.log; keep.log is put back
        #expect(!result.truncated)
    }
}

@Suite struct SubLines {
    @Test func subLineListsOnlyBlocksWhoseTargetsExistOnDisk() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "bm-short-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root.appending(path: "Library/Logs"), withIntermediateDirectories: true)
        let rules = ExcludeRules(text: "# Skipped: logs\n$HOME/Library/Logs/*\n$HOME/Library/Metadata/CoreSpotlight\n", home: root.path)
        // Nothing on disk matches yet: a rule whose target is missing is not listed.
        #expect(rules.rulesInside(root.appending(path: "Library")).isEmpty)
        try Data("x".utf8).write(to: root.appending(path: "Library/Logs/app.log"))
        #expect(rules.rulesInside(root.appending(path: "Library")) == ["Logs"])
        // A literal target that exists is listed; one that does not is not.
        try FileManager.default.createDirectory(at: root.appending(path: "Library/Metadata/CoreSpotlight"), withIntermediateDirectories: true)
        let both = ExcludeRules(text: "# Skipped: logs\n$HOME/Library/Logs/*\n\n# Skipped: system index\n$HOME/Library/Metadata/CoreSpotlight\n", home: root.path)
        #expect(both.rulesInside(root.appending(path: "Library")) == ["Logs", "System index"])
    }
}

@Suite struct MidPathWildcards {
    @Test func listsRulesWithAWildcardBeforeTheLastPart() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "bm-mid-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let fm = FileManager.default
        try fm.createDirectory(at: root.appending(path: "Library/Mail/V10/MailData"), withIntermediateDirectories: true)
        try Data("x".utf8).write(to: root.appending(path: "Library/Mail/V10/MailData/Envelope Index"))
        try fm.createDirectory(at: root.appending(path: "b"), withIntermediateDirectories: true)
        try Data("x".utf8).write(to: root.appending(path: "b/x"))
        try fm.createDirectory(at: root.appending(path: "a"), withIntermediateDirectories: true)
        let rules = ExcludeRules(text: "# Skipped: Mail index\n$HOME/Library/Mail/V*/MailData/Envelope Index*\n\n# Skipped: sibling\n$HOME/*/x\n", home: root.path)
        #expect(rules.rulesInside(root.appending(path: "Library/Mail")) == ["Mail index"])
        #expect(rules.skipsSomethingInside(root.appending(path: "Library/Mail")))
        // ~/b/x exists, so ~/b has exclusions; ~/a does not, even though the pattern ~/ */x matches there.
        #expect(rules.rulesInside(root.appending(path: "b")) == ["Sibling"])
        #expect(rules.rulesInside(root.appending(path: "a")).isEmpty)
    }
}

@Suite struct BlockGrouping {
    @Test func unlabeledRulesAreGroupedByBlankLines() {
        let text = "$HOME/a\n$HOME/b\n\n$HOME/c\n\n# Skipped: logs\n$HOME/d\n\n# Skipped: logs\n$HOME/e\n"
        let groups = ExcludeRules(text: text, home: "/Users/alex").groups
        #expect(groups.map(\.patterns) == [["~/a", "~/b"], ["~/c"], ["~/d", "~/e"]])
        #expect(groups.map(\.reason) == ["Listed in the excludes file", "Listed in the excludes file", "Logs"])
    }
}

@Suite struct HighlightSets {
    @Test func collectsSkippedPathsAndTheFoldersAboveThem() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "bm-hl-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let fm = FileManager.default
        try fm.createDirectory(at: root.appending(path: "proj/node_modules/x"), withIntermediateDirectories: true)
        try fm.createDirectory(at: root.appending(path: "tagged/node_modules"), withIntermediateDirectories: true)
        try Data("Signature: 8a477f597d28d172789f06886806bc55".utf8).write(to: root.appending(path: "tagged/CACHEDIR.TAG"))
        let rules = ExcludeRules(text: "# Skipped: tool output\n$HOME/**/node_modules\n", home: root.path)
        let result = ExclusionCounter.count(rules: rules, roots: [root])
        let skipped = ExcludeRules.canonical(root.appending(path: "proj/node_modules").path(percentEncoded: false))
        #expect(result.skipped[0] == [skipped], "got \(String(describing: result.skipped[0])) want \(skipped)")
        #expect(result.holders[0]?.contains(ExcludeRules.canonical(root.appending(path: "proj").path(percentEncoded: false))) == true)
        // A folder marked with CACHEDIR.TAG is skipped whole, so nothing inside it is highlighted.
        #expect(result.skipped[0]?.contains { $0.contains("/tagged/") } == false)
        #expect(result.holders[0]?.contains { $0.hasSuffix("/tagged") } == false)
    }
}

@Suite struct IconShapes {
    /// The icon's transparency map: what is drawn, whatever its color.
    @MainActor private func silhouette(_ health: BackupModel.Health) throws -> [Bool] {
        let image = MenuBarIcon.image(for: health)
        let rep = try #require(image.tiffRepresentation.flatMap(NSBitmapImageRep.init(data:)))
        return (0..<rep.pixelsHigh).flatMap { y in (0..<rep.pixelsWide).map { x in (rep.colorAt(x: x, y: y)?.alphaComponent ?? 0) > 0.5 } }
    }

    @MainActor @Test func lateAndWarningDifferInShapeNotOnlyColor() throws {
        let warning = try silhouette(.warning), late = try silhouette(.late), failing = try silhouette(.failing)
        #expect(MenuBarIcon.image(for: .warning).size != MenuBarIcon.image(for: .late).size || warning != late)
        // A plain dot and the late clock dot are not the same shape either.
        #expect(failing != late)
        #expect(BackupModel.Health.warning.symbol != BackupModel.Health.late.symbol)
    }
}

@Suite struct RuleChecks {
    @Test func rowsInsideASkippedFolderAreHighlightedToo() {
        let skipped: Set<String> = ["/Users/alex/Library/Caches"], holders: Set<String> = ["/Users/alex", "/Users/alex/Library"]
        #expect(RowHighlight.of(key: "/Users/alex/Library/Caches", skipped: skipped, holders: holders) == .skipped)
        #expect(RowHighlight.of(key: "/Users/alex/Library/Caches/com.app/x", skipped: skipped, holders: holders) == .skipped)
        #expect(RowHighlight.of(key: "/Users/alex/Library", skipped: skipped, holders: holders) == .contains)
        #expect(RowHighlight.of(key: "/Users/alex/Documents", skipped: skipped, holders: holders) == nil)
        #expect(RowHighlight.of(key: "/Users/alex/Library/CachesOther", skipped: skipped, holders: holders) == nil)
    }

    @Test func malformedPatternsAreFlaggedLikeResticWouldRefuseThem() {
        let rules = ExcludeRules(text: "# Skipped: odd\n$HOME/k/[]]\n$HOME/fine/[ab]*\n$HOME/z/[a-\n", home: "/Users/alex")
        #expect(rules.rules.map(\.invalid) == [true, false, true])
        #expect(rules.groups[0].invalidPatterns == ["~/k/[]]", "~/z/[a-"])
    }

    @Test func malformedNegatedPatternsAreListedToo() {
        let rules = ExcludeRules(text: "# Skipped: a\n$HOME/a\n!$HOME/a/[]]\n", home: "/Users/alex")
        #expect(rules.unreadablePatterns == ["!~/a/[]]"])
        #expect(rules.groups[0].invalidPatterns.isEmpty)
    }

    @Test func windowsLineEndingsReadLikeUnixOnes() {
        let rules = ExcludeRules(text: "# Skipped: logs\r\n$HOME/q/plain\r\n\r\n$HOME/other\r\n", home: "/Users/alex")
        #expect(rules.rules.count == 2 && rules.rules[0].reason == "Logs" && rules.rules[0].pattern == "~/q/plain")
        #expect(rules.decidingRule(forPath: "/Users/alex/q/plain") != nil)
    }

    @Test func aRuleBelowASkippedOrCacheTaggedFolderIsNotListed() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "bm-below-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let fm = FileManager.default
        try fm.createDirectory(at: root.appending(path: "a/b/c"), withIntermediateDirectories: true)
        try fm.createDirectory(at: root.appending(path: "t/inner"), withIntermediateDirectories: true)
        try Data("Signature: 8a477f597d28d172789f06886806bc55".utf8).write(to: root.appending(path: "t/CACHEDIR.TAG"))
        let rules = ExcludeRules(text: "# Skipped: whole\n$HOME/a/b\n$HOME/a/b/c\n\n# Skipped: inner\n$HOME/t/inner\n", home: root.path)
        // ~/a/b is skipped whole, so the rule for ~/a/b/c hits nothing; ~/t is a cache folder, and restic keeps only its tag file.
        #expect(rules.rulesInside(root.appending(path: "a")) == ["Whole"])
        #expect(rules.rulesInside(root).sorted() == ["Whole"])
    }
}

@Suite struct ExclusionScanning {
    private func temporaryRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appending(path: "scan-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    @Test func unreadableFoldersMakeCountsPartial() throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let locked = root.appending(path: "private")
        try FileManager.default.createDirectory(at: locked, withIntermediateDirectories: true)
        try Data().write(to: locked.appending(path: "secret.tmp"))
        try Data().write(to: root.appending(path: "visible.tmp"))
        try #require(chmod(locked.path, 0o000) == 0)
        defer { chmod(locked.path, 0o700) }
        let rules = ExcludeRules(text: "*.tmp", home: root.path)
        let result = ExclusionCounter.count(rules: rules, roots: [root])
        #expect(result.unreadablePaths == [ExcludeRules.highlightKey(locked.path)])
        #expect(result.unreadableCount == 1)
        #expect(result.counts[0] == 1)
        #expect(result.applying(to: rules.groups).first?.partial == true)
    }

    @Test func pathLimitAffectsOneGroupAndWalkLimitAffectsAll() throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        for file in ["a.tmp", "b.tmp", "c.log"] { try Data().write(to: root.appending(path: file)) }
        let rules = ExcludeRules(text: "*.tmp\n\n*.log", home: root.path)
        let paths = ExclusionCounter.count(rules: rules, roots: [root], pathLimit: 1)
        #expect(paths.counts == [0: 2, 1: 1])
        #expect(paths.skipped[0]?.count == 1)
        #expect(paths.applying(to: rules.groups).map(\.partial) == [true, false])
        #expect(!paths.truncated)
        let limited = ExclusionCounter.count(rules: rules, roots: [root], limit: 1)
        #expect(limited.truncated)
        #expect(limited.applying(to: rules.groups).allSatisfy { $0.partial })
    }

    @MainActor @Test func cacheNeedsACompletedScanAndInvalidatesOnEitherInput() throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = root.appending(path: "backup-paths")
        let excludes = root.appending(path: "excludes")
        func settings() -> CoverageSettings { CoverageSettings(home: root, pathsFile: paths, excludesFile: excludes) }
        let cache = ExclusionCounter.Cache()
        try Data("Projects\nProjects/Important\n".utf8).write(to: paths)
        try Data("*.tmp".utf8).write(to: excludes)
        let first = settings()
        #expect(first.roots.count == 1)
        #expect(cache.lookup(first) == nil)
        let time = Date(timeIntervalSince1970: 123)
        cache.store(ExclusionCounter.Result(counts: [0: 2]), for: first, at: time)
        #expect(cache.lookup(settings())?.countedAt == time)
        #expect(cache.lookup(settings())?.result.counts == [0: 2])
        try Data("*.log".utf8).write(to: excludes)
        #expect(cache.lookup(settings()) == nil)
        cache.store(ExclusionCounter.Result(), for: settings())
        try Data(".".utf8).write(to: paths)
        #expect(cache.lookup(settings()) == nil)
        cache.store(ExclusionCounter.Result(), for: settings())
        try FileManager.default.removeItem(at: excludes)
        #expect(cache.lookup(settings()) == nil)
        #expect(settings().rules.fileUnavailable)
    }

    @Test func importantExclusionsRespectExceptionsAndIgnoreNarrowRules() {
        let home = URL(filePath: "/fixture", directoryHint: .isDirectory)
        let rules = ExcludeRules(text: """
            $HOME/Library/Containers
            $HOME/Library/Group Containers
            !$HOME/Library/Group Containers
            $HOME/Library/Mail/Index
            $HOME/Documents
            """, home: home.path)
        #expect(rules.importantExclusions(home: home) == ["~/Library/Containers", "~/Documents"])
    }

    @Test func inspectTargetsTheDecidingGroupIncludingOverrides() throws {
        let home = URL(filePath: "/fixture", directoryHint: .isDirectory)
        let rules = ExcludeRules(text: """
            # Skipped: library data
            $HOME/Library/*
            !$HOME/Library/Mail

            # Skipped: app sandboxes
            $HOME/Library/Containers
            """, home: home.path)
        let important = rules.importantGroups(home: home)
        let containers = try #require(important.first { $0.path == "~/Library/Containers" })
        #expect(containers.groupID == 1)
        #expect(rules.groups[containers.groupID].reason == "App sandboxes")
        #expect(important.first { $0.path == "~/Library/Group Containers" }?.groupID == 0)
        #expect(!important.contains { $0.path == "~/Library/Mail" })
    }

    @Test func searchMatchesFullReasonsAndPatternsWithoutChangingGroupIDs() {
        let groups = ExcludeRules(text: """
            # Skipped: caches, rebuilt automatically
            $HOME/Library/Caches

            # Skipped: tool output
            $HOME/**/node_modules
            $HOME/**/.venv
            """, home: "/fixture").groups
        func ids(_ query: String) -> [Int] { groups.filter { $0.matchesSearch(query) }.map(\.id) }
        #expect(ids("  REBUILT ") == [0])
        #expect(ids("tool Output") == [1])
        #expect(ids("~/**/.venv") == [1])
        #expect(ids("NODE_modules") == [1])
        #expect(ids("missing").isEmpty)
        #expect(ids("  ") == [0, 1])
    }

    @Test func navigationUsesStableSortedTargetsAndVirtualHiddenAncestor() {
        let home = URL(filePath: "/fixture", directoryHint: .isDirectory)
        var targets = ExclusionMatches(["/fixture/Projects/B", "/fixture/Projects/A"])
        #expect(targets.route(home: home) == ["home", "home/Projects", "home/Projects/A"])
        targets.move(-1)
        #expect(targets.current == "/fixture/Projects/B")
        targets.move(1)
        #expect(targets.index == 0)
        let hidden = ExclusionMatches(["/fixture/.config/nvim/file"])
        #expect(hidden.route(home: home) == ["home", "home/.hidden", "home/.hidden/.config",
                                            "home/.hidden/.config/nvim", "home/.hidden/.config/nvim/file"])
        var empty = ExclusionMatches()
        empty.move(-1)
        #expect(empty.current == nil)
    }

    @Test func anchoredRulesSurviveWalkTruncationAndRespectOverrides() throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let fm = FileManager.default
        for i in 0..<25 {
            try fm.createDirectory(at: root.appending(path: "big/sub\(i)"), withIntermediateDirectories: true)
            try Data().write(to: root.appending(path: "big/sub\(i)/file.txt"))
        }
        try fm.createDirectory(at: root.appending(path: ".Trash"), withIntermediateDirectories: true)
        try fm.createDirectory(at: root.appending(path: "Library/Logs"), withIntermediateDirectories: true)
        try Data().write(to: root.appending(path: "Library/Logs/app.log"))
        try Data().write(to: root.appending(path: "Library/Logs/keep.log"))
        try fm.createDirectory(at: root.appending(path: "Library/Containers/com.app/Caches"), withIntermediateDirectories: true)
        let text = """
        # Skipped: trash
        $HOME/.Trash

        # Skipped: logs
        $HOME/Library/Logs/*
        !$HOME/Library/Logs/keep.log

        # Skipped: containers
        $HOME/Library/Containers

        # Skipped: nested cache
        $HOME/Library/Containers/*/Caches
        """
        let rules = ExcludeRules(text: text, home: root.path)
        let result = ExclusionCounter.count(rules: rules, roots: [root], limit: 10)
        #expect(result.truncated)
        #expect(result.counts[0] == 1)
        #expect(result.counts[1] == 1)
        #expect(result.counts[2] == 1)
        #expect(result.counts[3] == nil) // parent Library/Containers is already excluded
        let full = ExclusionCounter.count(rules: rules, roots: [root])
        #expect(!full.truncated)
        #expect(full.counts[0] == 1) // Pass 2 never double-counts Pass 1 hits
        #expect(full.counts[1] == 1)
        #expect(full.counts[2] == 1)
        #expect(full.counts[3] == nil)
    }

    @Test func breadthFirstWalkReachesEveryTopLevelFolderBeforeDeepSubtrees() throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let fm = FileManager.default
        var deep = root.appending(path: "alpha")
        for i in 0..<20 {
            deep = deep.appending(path: "d\(i)")
            try fm.createDirectory(at: deep, withIntermediateDirectories: true)
            try Data().write(to: deep.appending(path: "f.txt"))
        }
        try fm.createDirectory(at: root.appending(path: "zeta"), withIntermediateDirectories: true)
        try Data().write(to: root.appending(path: "zeta/hit.tmp"))
        let rules = ExcludeRules(text: "# Skipped: temp\n*.tmp\n", home: root.path)
        let result = ExclusionCounter.count(rules: rules, roots: [root], limit: 15)
        #expect(result.truncated)
        #expect(result.counts[0] == 1)
        let expected = ExcludeRules.highlightKey(root.appending(path: "zeta/hit.tmp").path(percentEncoded: false))
        #expect(result.skipped[0] == [expected])
    }

    @Test func recursivePrefixesSurviveAnExhaustedHomeWalk() throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let fm = FileManager.default
        for i in 0..<70 { try Data().write(to: root.appending(path: "sibling-\(i)")) }
        let deep = ".tools/workspace/a/b/c/d/foo"
        let cache = "Library/Application Support/Example/Data/Caches"
        for path in [deep, cache, "Library/Caches", ".tools/downloads/content", "other/foo"] {
            try fm.createDirectory(at: root.appending(path: path), withIntermediateDirectories: true)
        }
        let rules = ExcludeRules(text: """
            # Skipped: tool state
            $HOME/.tools/work*/**/foo

            # Skipped: caches
            $HOME/Library/**/Caches
            $HOME/Library/Application Support/**/Caches

            # Skipped: downloads
            $HOME/.tools/downloads/**
            """, home: root.path)
        func key(_ name: String) -> String { ExcludeRules.highlightKey(root.appending(path: name).path) }
        let limited = ExclusionCounter.count(rules: rules, roots: [root], limit: 10)
        #expect(limited.truncated)
        #expect(limited.skipped[1]?.contains(key("Library/Caches")) == true)
        #expect(limited.skipped[2] == [key(".tools/downloads")])
        let tools = ExclusionCounter.focusedMatches(rules: rules, roots: [root], groupID: 0, limit: 10)
        #expect(!tools.truncated)
        #expect(tools.skipped == [0: [key(deep)]])
        let caches = ExclusionCounter.focusedMatches(rules: rules, roots: [root], groupID: 1, limit: 10)
        #expect(!caches.truncated)
        #expect(caches.skipped == [1: [key(cache), key("Library/Caches")]])
        #expect(ExclusionCounter.count(rules: rules, roots: [root]).counts == [0: 1, 1: 2, 2: 1])
        let nested = root.appending(path: "Library/Application Support")
        #expect(ExclusionCounter.focusedMatches(rules: rules, roots: [nested], groupID: 1).skipped == [1: [key(cache)]])
        #expect(ExclusionCounter.focusedMatches(rules: rules, roots: [nested], groupID: 0).obstacles == [.outsideRoots])
    }

    @Test func wholeHomeFocusTakesTurnsGoingDeepAndRespectsExceptions() throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let fm = FileManager.default
        for i in 0..<12 {
            try fm.createDirectory(at: root.appending(path: "busy/project-\(i)/a/b/c"), withIntermediateDirectories: true)
        }
        let target = root.appending(path: "work/a/b/c/d/node_modules")
        for url in [target, root.appending(path: "apps/node_modules"), root.appending(path: "work/vendor/node_modules")] {
            try fm.createDirectory(at: url, withIntermediateDirectories: true)
        }
        let rules = ExcludeRules(text: """
            $HOME/**/node_modules
            !$HOME/apps

            $HOME/work/vendor
            """, home: root.path)
        let count = ExclusionCounter.count(rules: rules, roots: [root], limit: 32)
        #expect(count.truncated && count.skipped[0] == nil)
        let result = ExclusionCounter.focusedMatches(rules: rules, roots: [root], groupID: 0, limit: 32)
        #expect(result.skipped == [0: [ExcludeRules.highlightKey(target.path)]])
        #expect(result.partialGroups == [0])
    }

    @Test func focusedSearchExplainsPrunedAndOverriddenRules() throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let fm = FileManager.default
        for folder in ["Library/Containers/app/Caches", "tagged/child", "keep", "later"] {
            try fm.createDirectory(at: root.appending(path: folder), withIntermediateDirectories: true)
        }
        try Data("Signature: 8a477f597d28d172789f06886806bc55".utf8).write(to: root.appending(path: "tagged/CACHEDIR.TAG"))
        try fm.createSymbolicLink(at: root.appending(path: "link"), withDestinationURL: root.appending(path: "tagged"))
        let rules = ExcludeRules(text: """
            # Skipped: sandboxes
            $HOME/Library/Containers

            # Skipped: inside
            $HOME/Library/Containers/**/Caches

            # Skipped: tagged contents
            $HOME/tagged/child

            # Skipped: exception
            $HOME/keep
            !$HOME/keep

            # Skipped: first
            $HOME/later

            # Skipped: second
            $HOME/later

            # Skipped: linked contents
            $HOME/link/**/child
            """, home: root.path)
        let groups = rules.groups
        let cases: [(Int, ExclusionCounter.Obstacle, String)] = [
            (1, .excludedBy(0), "Already skipped by “Sandboxes”"),
            (2, .cacheTag, "CACHEDIR.TAG"), (3, .negated, "later ! rule"),
            (4, .excludedBy(5), "Already skipped by “Second”"), (6, .symlink, "symbolic links")
        ]
        for (id, obstacle, detail) in cases {
            let result = ExclusionCounter.focusedMatches(rules: rules, roots: [root], groupID: id)
            #expect(result.skipped.isEmpty)
            #expect(result.obstacles == [obstacle])
            #expect(result.emptyMessage(for: groups[id], groups: groups).contains(detail))
        }
    }

    @Test func missingBlockedAndLimitedSearchesHaveDistinctFeedback() throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appending(path: "folder")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let rules = ExcludeRules(text: "# Skipped: reports\n$HOME/folder/**/report", home: root.path)
        let group = try #require(rules.groups.first)
        func search(_ limit: Int) -> ExclusionCounter.Result {
            ExclusionCounter.focusedMatches(rules: rules, roots: [root], groupID: 0, limit: limit)
        }
        #expect(search(10).emptyMessage(for: group, groups: rules.groups).contains("on disk for “Reports”"))
        try Data().write(to: folder.appending(path: "report"))
        #expect(search(0).emptyMessage(for: group, groups: rules.groups).contains("Scan limit reached"))
        #expect(search(10).counts == [0: 1])
        try #require(chmod(folder.path, 0o000) == 0)
        defer { chmod(folder.path, 0o700) }
        let blocked = search(10)
        #expect(blocked.unreadableCount == 1)
        #expect(blocked.emptyMessage(for: group, groups: rules.groups).contains("couldn’t be read"))
    }

    @Test func focusedSearchUsesAllRulesToDecideEachHit() throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let fm = FileManager.default
        let text = (0..<19).map { block in
            let lines = (0..<5).map { "$HOME/Library/**/item-\(block)-\($0)" }
            return (["# Skipped: block \(block)"] + lines).joined(separator: "\n")
        }.joined(separator: "\n\n")
        let rules = ExcludeRules(text: text + "\n!$HOME/Library/keep\n$HOME/Library/skip", home: root.path)
        let target = "Library/a/b/c/item-7-2"
        for folder in [target, "Library/a/b/c/item-8-1", "Library/keep/item-7-2", "Library/skip/item-7-2"] {
            try fm.createDirectory(at: root.appending(path: folder), withIntermediateDirectories: true)
        }
        let focused = ExclusionCounter.focusedMatches(rules: rules, roots: [root], groupID: 7)
        #expect(focused.skipped == [7: [ExcludeRules.highlightKey(root.appending(path: target).path)]])
        #expect(focused.obstacles == [.negated])
        #expect(ExclusionCounter.count(rules: rules, roots: [root]).counts == [7: 1, 8: 1, 18: 1])
    }

    @Test func zeroMatchCardStaysVisibleOnlyWhileSelectedOrRequested() throws {
        let rules = ExcludeRules(text: "# Skipped: reports\n$HOME/missing", home: "/fixture")
        var card = try #require(rules.groups.first)
        #expect(card.isVisible(query: "", showUnused: false, selected: nil))
        card.matches = 0
        #expect(card.isVisible(query: "", showUnused: false, selected: 0))
        #expect(!card.isVisible(query: "", showUnused: false, selected: nil))
        #expect(!card.isVisible(query: "", showUnused: false, selected: 1))
        #expect(card.isVisible(query: "reports", showUnused: false, selected: nil))
        #expect(card.isVisible(query: "", showUnused: true, selected: nil))
        card.partial = true
        #expect(card.isVisible(query: "", showUnused: false, selected: nil))
    }

    @Test func mergingLoadedMatchesSupplementsTruncatedResultsWithoutDuplicates() {
        var base = ExclusionCounter.Result()
        base.record("/fixture/a/x", group: 0, pathLimit: 100)
        var extra = ExclusionCounter.Result()
        extra.record("/fixture/a/x", group: 0, pathLimit: 100)
        extra.record("/fixture/b/y", group: 0, pathLimit: 100)
        base.merge(extra, group: 0, pathLimit: 100)
        #expect(base.counts[0] == 2)
        #expect(base.skipped[0] == ["/fixture/a/x", "/fixture/b/y"])
        #expect(base.holders[0]?.contains("/fixture/b") == true)
    }
}
