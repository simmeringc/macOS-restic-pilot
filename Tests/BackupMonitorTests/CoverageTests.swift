import Foundation
import Testing
@testable import BackupMonitor

/// Coverage must say honestly what is backed up: the folder list and latest snapshot for home
/// folders, and the config mirror (what it actually copied) for hidden files and folders.
@Suite struct CoverageTree {
    /// A fake home and config mirror under a short path (Unix socket paths are limited to 104 bytes).
    private struct Fixture {
        let base: URL, home: URL, mirror: URL

        init() throws {
            base = URL(filePath: "/tmp/bmt-\(UUID().uuidString.prefix(8))")
            home = base.appending(path: "h")
            mirror = base.appending(path: "m")
            do { try populate() } catch { remove(); throw error }
        }

        private func populate() throws {
            for folder in ["data", "Documents", "Library/Fonts", "Library/Caches", ".config/fish", ".config/btop/themes",
                           ".claude/sessions", ".claude/projects/p1/memory", ".claude/projects/p2", ".extra", ".empty/inner", ".notes"] {
                try FileManager.default.createDirectory(at: home.appending(path: folder), withIntermediateDirectories: true)
            }
            for file in [".zshrc", ".gitconfig-local", ".DS_Store", ".config/fish/config.fish", ".claude/CLAUDE.md",
                         ".claude/settings.json", ".claude/sessions/a.jsonl", ".claude/projects/p1/memory/m.md",
                         ".claude/projects/p1/t.jsonl", ".claude/projects/p2/t.jsonl", ".extra/x.json"] {
                try Data("x".utf8).write(to: home.appending(path: file))
            }
            try Self.makeSocket(at: home.appending(path: ".app.sock").path(percentEncoded: false))
            // What restic-data-configs copied: top-level names lose their dot, names below keep it.
            // A leftover dotted copy (the old layout) and a bot's folder must not count.
            for folder in ["Library/Fonts", "config/fish", "claude/projects/p1/memory", ".extra", "example-bot/skills"] {
                try FileManager.default.createDirectory(at: mirror.appending(path: folder), withIntermediateDirectories: true)
            }
            for file in ["zshrc", "config/fish/config.fish", "claude/CLAUDE.md", "claude/settings.json", "claude/projects/p1/memory/m.md",
                         ".extra/x.json", "example-bot/skills/s.md"] {
                try Data("x".utf8).write(to: mirror.appending(path: file))
            }
            try Data("x".utf8).write(to: base.appending(path: "Brewfile"))
        }

        /// Library plus one MIRROR_KEEP name another tool writes into the mirror.
        static let reserved: Set<String> = ["library", "example-bot"]

        func remove() { try? FileManager.default.removeItem(at: base) }

        func tree(configured: [String] = ["data", ".notes"], snapshot: Set<String>? = nil) -> BackupTreeNode {
            BackupTreeNode.build(configured: configured, snapshotPaths: snapshot, home: home, mirror: mirror, reserved: Self.reserved, rules: ExcludeRules(rules: []))
        }

        static func makeSocket(at path: String) throws {
            let fd = socket(AF_UNIX, SOCK_STREAM, 0)
            try #require(fd >= 0)
            defer { close(fd) }
            var address = sockaddr_un()
            address.sun_family = sa_family_t(AF_UNIX)
            let bytes = Array(path.utf8)
            try #require(bytes.count < MemoryLayout.size(ofValue: address.sun_path))
            withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
            let bound = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
            }
            try #require(bound == 0)
        }
    }

    private func child(_ node: BackupTreeNode?, _ name: String) throws -> BackupTreeNode {
        try #require(node?.fixedChildren?.first { $0.name == name })
    }

    @Test func homeFoldersFollowTheFolderListAndSnapshot() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let home = fixture.home.path(percentEncoded: false)
        #expect(try child(fixture.tree(), "data").coverage == .unverified)   // repository not read yet
        #expect(try child(fixture.tree(snapshot: ["\(home)/data"]), "data").coverage == .included)
        #expect(try child(fixture.tree(snapshot: []), "data").coverage == .unverified)
        #expect(try child(fixture.tree(), "Documents").coverage == .notBackedUp)
        #expect(try child(fixture.tree(), "Library").coverage == .partial)
        // Hidden items never appear among the home folders themselves.
        #expect(fixture.tree().fixedChildren?.contains { $0.name.hasPrefix(".") } == false)
    }

    @Test func everyHiddenItemIsListedExceptClutterAndSockets() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let hidden = try child(fixture.tree(), "Hidden files and folders")
        #expect(hidden.fixedChildren?.map(\.name) == [".claude", ".config", ".empty", ".extra", ".notes", ".gitconfig-local", ".zshrc", "Brewfile"])
        #expect(hidden.coverage == .partial)
        #expect(hidden.detail == "2 via config mirror, 1 partial, 3 skipped, 1 unverified")
        #expect(hidden.fixedChildren?.allSatisfy(\.changesFromParent) == true)
    }

    @Test func hiddenStatusComesFromTheMirror() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let hidden = try child(fixture.tree(snapshot: []), "Hidden files and folders")
        #expect(try child(hidden, ".zshrc").coverage == .mirrored)
        #expect(try child(hidden, ".gitconfig-local").coverage == .notBackedUp)
        // .config/btop holds only an empty folder: the mirror skips it, and it is not missing.
        let config = try child(hidden, ".config")
        #expect(config.coverage == .mirrored && config.detail == nil)
        let claude = try child(hidden, ".claude")
        #expect(claude.coverage == .partial)
        #expect(claude.detail == "Copied: projects, CLAUDE.md, settings.json; 1 other item not backed up; 1 folder only in part")
        let extraFolder = try child(hidden, ".extra")
        #expect(extraFolder.coverage == .notBackedUp && extraFolder.detail == nil && extraFolder.mirrorURL == nil)
        #expect(try child(hidden, ".empty").detail == "Empty: nothing to copy")
        // A hidden folder in the backup's own folder list follows the snapshot instead.
        #expect(try child(hidden, ".notes").coverage == .unverified)
        #expect(try child(hidden, "Brewfile").coverage == .mirrored)
    }

    @Test func partlyCopiedFoldersCompareTheirContents() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let claude = try child(try child(fixture.tree(), "Hidden files and folders"), ".claude")
        let inside = BackupTreeNode.loadChildren(of: claude)
        #expect(inside.map(\.name) == ["projects", "sessions", "CLAUDE.md", "settings.json"])
        let byName = Dictionary(uniqueKeysWithValues: inside.map { ($0.name, $0) })
        #expect(byName["CLAUDE.md"]?.coverage == .mirrored && byName["CLAUDE.md"]?.changesFromParent == true)
        #expect(byName["sessions"]?.coverage == .notBackedUp && byName["sessions"]?.changesFromParent == false)
        let projects = try #require(byName["projects"])
        #expect(projects.coverage == .partial)
        let perProject = BackupTreeNode.loadChildren(of: projects)
        #expect(perProject.map(\.coverage) == [.partial, .notBackedUp])   // p1 keeps only memory; p2 nothing
        let memory = try #require(BackupTreeNode.loadChildren(of: perProject[0]).first { $0.name == "memory" })
        #expect(memory.coverage == .mirrored)
    }

    @Test func foldersCompareAtEveryDepth() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        // Every project now has memory, so every project folder is in the mirror, but no
        // transcript is: projects and .claude are still only partly copied.
        let memory = "/projects/p2/memory"
        try FileManager.default.createDirectory(at: fixture.home.appending(path: ".claude" + memory), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: fixture.mirror.appending(path: "claude" + memory), withIntermediateDirectories: true)
        try Data("x".utf8).write(to: fixture.home.appending(path: ".claude" + memory + "/m.md"))
        try Data("x".utf8).write(to: fixture.mirror.appending(path: "claude" + memory + "/m.md"))
        let claude = try child(try child(fixture.tree(), "Hidden files and folders"), ".claude")
        #expect(claude.coverage == .partial)
        let projects = try #require(BackupTreeNode.loadChildren(of: claude).first { $0.name == "projects" })
        #expect(projects.coverage == .partial)
        #expect(projects.detail == "Copied: p1, p2; 2 folders only in part")
        #expect(BackupTreeNode.fullyCopied(fixture.home.appending(path: ".config"), into: fixture.mirror.appending(path: "config")))
        #expect(!BackupTreeNode.fullyCopied(fixture.home.appending(path: ".claude/projects"),
                                            into: fixture.mirror.appending(path: "claude/projects")))
    }

    @Test func linksAreJudgedAsLinks() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let fm = FileManager.default
        // A dangling link the mirror copied, and a link to a folder it did not.
        try fm.createSymbolicLink(atPath: fixture.home.appending(path: ".gone").path(percentEncoded: false), withDestinationPath: "/nonexistent")
        try fm.createSymbolicLink(atPath: fixture.mirror.appending(path: "gone").path(percentEncoded: false), withDestinationPath: "/nonexistent")
        try fm.createSymbolicLink(atPath: fixture.home.appending(path: ".extra-link").path(percentEncoded: false),
                                  withDestinationPath: fixture.home.appending(path: ".extra").path(percentEncoded: false))
        let hidden = try child(fixture.tree(), "Hidden files and folders")
        let gone = try child(hidden, ".gone"), link = try child(hidden, ".extra-link")
        #expect(gone.coverage == .mirrored && gone.isFile)
        #expect(link.coverage == .notBackedUp && link.isFile && !link.isExpandable)
    }

    @Test func missingBrewfileIsNotClaimed() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        try FileManager.default.removeItem(at: fixture.base.appending(path: "Brewfile"))
        #expect(try child(try child(fixture.tree(), "Hidden files and folders"), "Brewfile").coverage == .notBackedUp)
        // With nothing else missing, the gap alone keeps the group from claiming full coverage.
        let fm = FileManager.default
        try fm.removeItem(at: fixture.base)
        try fm.createDirectory(at: fixture.home, withIntermediateDirectories: true)
        try fm.createDirectory(at: fixture.mirror, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: fixture.home.appending(path: ".zshrc"))
        try Data("x".utf8).write(to: fixture.mirror.appending(path: "zshrc"))
        #expect(try child(fixture.tree(), "Hidden files and folders").coverage == .partial)
        try Data("x".utf8).write(to: fixture.base.appending(path: "Brewfile"))
        #expect(try child(fixture.tree(), "Hidden files and folders").coverage == .mirrored)
    }

    @Test func mirrorNamesDropOnlyTheTopLevelDot() {
        #expect(Paths.mirrorName(".claude") == "claude" && Paths.mirrorName("Library") == "Library")
        let live = URL(filePath: "/tmp/mirror/live", directoryHint: .isDirectory)
        #expect(Paths.mirrorURL(forHomeRelative: ".local/bin/restic-data", in: live).path(percentEncoded: false)
            == "/tmp/mirror/live/home/local/bin/restic-data")
        #expect(Paths.mirrorURL(forHomeRelative: ".config/fish/.hidden", in: live).path(percentEncoded: false)
            == "/tmp/mirror/live/home/config/fish/.hidden")
        #expect(Paths.mirrorURL(forHomeRelative: "Library/LaunchAgents/a.plist", in: live).path(percentEncoded: false)
            == "/tmp/mirror/live/home/Library/LaunchAgents/a.plist")
        #expect(Paths.mirrorURL(forHomeRelative: BackupScript.wrapper.relativePath, in: live).path(percentEncoded: false)
            == "/tmp/mirror/live/home/local/bin/restic-data")
    }

    @Test func reservedMirrorNamesAreNeverACopy() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        try FileManager.default.createDirectory(at: fixture.home.appending(path: ".example-bot/skills"), withIntermediateDirectories: true)
        try Data("x".utf8).write(to: fixture.home.appending(path: ".example-bot/skills/s.md"))
        let hidden = try child(fixture.tree(), "Hidden files and folders")
        let exampleBot = try child(hidden, ".example-bot")
        #expect(exampleBot.coverage == .notBackedUp && exampleBot.mirrorURL == nil)
    }

    @Test func foldersOutsideTheMirrorStayNotBackedUp() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let extraFolder = try child(try child(fixture.tree(), "Hidden files and folders"), ".extra")
        let inside = BackupTreeNode.loadChildren(of: extraFolder)
        #expect(inside.map(\.name) == ["x.json"])
        #expect(inside.allSatisfy { $0.coverage == .notBackedUp && !$0.changesFromParent })
    }

    @Test func libraryCoversOnlyMirroredFolders() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let library = BackupTreeNode.loadChildren(of: try child(fixture.tree(), "Library"))
        #expect(library.first { $0.name == "Fonts" }?.coverage == .mirrored)
        #expect(library.first { $0.name == "Caches" }?.coverage == .notBackedUp)
    }

    @Test func hasFilesLooksAtAnyDepth() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        #expect(!BackupTreeNode.hasFiles(fixture.home.appending(path: ".empty")))
        #expect(!BackupTreeNode.hasFiles(fixture.home.appending(path: ".config/btop")))
        #expect(BackupTreeNode.hasFiles(fixture.home.appending(path: ".claude/projects")))
        #expect(BackupTreeNode.hasFiles(fixture.base.appending(path: "missing")))   // unreadable counts as full
    }

    // MARK: Whole home folder ("." in the folder list)

    private static let wholeHomeExcludes = """
        # Skipped: tool output
        $HOME/**/node_modules
        !$HOME/Applications

        # Skipped: cache
        $HOME/Library/**/Caches

        # Skipped: logs
        $HOME/Library/Logs/*
        !$HOME/Library/Logs/restic-data

        # Skipped: downloads
        $HOME/.extra
        $HOME/.claude/sessions

        # Skipped: a desktop app's VM disk image, rebuilt by the app and churns every run
        $HOME/Library/Application Support/Claude/vm_bundles

        # Skipped: app sandbox folders, mostly temp files and caches; their folder attributes made restic re-upload ~300 MB every hour
        $HOME/Library/Containers
        """

    private func wholeHome(_ fixture: Fixture, snapshot: Set<String>? = nil) throws -> (BackupTreeNode, ExcludeRules) {
        for folder in ["Library/Logs/restic-data", "Library/Logs/Other", "Applications/A.app/node_modules", "data/web/node_modules"] {
            try FileManager.default.createDirectory(at: fixture.home.appending(path: folder), withIntermediateDirectories: true)
        }
        let rules = ExcludeRules(text: Self.wholeHomeExcludes, home: fixture.home.path(percentEncoded: false))
        return (BackupTreeNode.build(configured: ["."], snapshotPaths: snapshot ?? [fixture.home.path(percentEncoded: false)], home: fixture.home, mirror: fixture.mirror, rules: rules), rules)
    }

    @Test func wholeHomeIncludesEveryFolderBeyondTheSkipList() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let home = fixture.home.path(percentEncoded: false)
        let (tree, _) = try wholeHome(fixture, snapshot: [home])
        #expect(try child(tree, "Documents").coverage == .included)
        #expect(try child(tree, "Applications").coverage == .included)
        let library = try child(tree, "Library")
        #expect(library.coverage == .partial && library.inherits == .included)
        // An older folder selection only overlaps one current folder.
        let (older, _) = try wholeHome(fixture, snapshot: ["\(home)/data"])
        #expect(try child(older, "data").coverage == .included)
        #expect(try child(older, "Documents").coverage == .pending)
    }

    @Test func wholeHomeLabelsSkippedItemsInsideFolders() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let (tree, rules) = try wholeHome(fixture)
        let library = BackupTreeNode.loadChildren(of: try child(tree, "Library"), rules: rules)
        let byName = Dictionary(uniqueKeysWithValues: library.map { ($0.name, $0) })
        #expect(byName["Caches"]?.coverage == .excluded && byName["Caches"]?.detail == "Cache")
        #expect(byName["Caches"]?.changesFromParent == true)
        #expect(byName["Fonts"]?.coverage == .included && byName["Fonts"]?.changesFromParent == false)
        // Caches inside app containers are skipped too; app data and mail are not.
        let lib = fixture.home.appending(path: "Library")
        // Inside an app sandbox the later "app sandbox folders" block decides, as in the Exclusions section.
        #expect(rules.reason(for: lib.appending(path: "Containers/com.app/Data/Library/Caches"))?.hasPrefix("App sandbox folders") == true)
        #expect(rules.reason(for: lib.appending(path: "Messages/chat.db"), isDirectory: false) == nil)
        #expect(rules.reason(for: lib.appending(path: "Application Support/App/state.json"), isDirectory: false) == nil)
        // The desktop app's VM disk is skipped as junk; the rest of its app data is kept.
        let vmDisk = "A desktop app's VM disk image, rebuilt by the app and churns every run"
        #expect(rules.reason(for: lib.appending(path: "Application Support/Claude/vm_bundles")) == vmDisk)
        #expect(rules.reason(for: lib.appending(path: "Application Support/Claude/vm_bundles/claudevm.bundle/rootfs.img"), isDirectory: false) == vmDisk)
        #expect(rules.reason(for: lib.appending(path: "Application Support/Claude/config.json"), isDirectory: false) == nil)
        // App sandboxes are skipped as a whole; shared Group Containers are kept.
        #expect(rules.reason(for: lib.appending(path: "Containers"))?.hasPrefix("App sandbox folders") == true)
        #expect(rules.reason(for: lib.appending(path: "Containers/org.app/Data/Library/Application Support/db.sqlite"), isDirectory: false) != nil)
        #expect(rules.reason(for: lib.appending(path: "Group Containers/group.com.apple.notes/NoteStore.sqlite"), isDirectory: false) == nil)
        let logs = try #require(byName["Logs"])
        #expect(logs.coverage == .partial && logs.inherits == .included)
        let inLogs = BackupTreeNode.loadChildren(of: logs, rules: rules)
        #expect(inLogs.map(\.coverage) == [.excluded, .included])   // Other, restic-data
        #expect(inLogs.last?.changesFromParent == false)
        // Rebuildable names are skipped everywhere except inside app bundles.
        let app = BackupTreeNode.loadChildren(of: try #require(BackupTreeNode.loadChildren(of: try child(tree, "Applications"), rules: rules).first),
                                              rules: rules)
        #expect(app.first { $0.name == "node_modules" }?.coverage == .included)
        let web = BackupTreeNode.loadChildren(of: try #require(BackupTreeNode.loadChildren(of: try child(tree, "data"), rules: rules).first),
                                              rules: rules)
        #expect(web.first { $0.name == "node_modules" }?.coverage == .excluded)
    }

    @Test func wholeHomeHiddenItemsAreIncludedDirectly() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let (tree, rules) = try wholeHome(fixture)
        let hidden = try child(tree, "Hidden files and folders")
        #expect(hidden.coverage == .partial)
        #expect(hidden.detail == "5 included directly, 1 partial, 1 skipped")
        #expect(try child(hidden, ".extra").coverage == .excluded && child(hidden, ".extra").detail == "Downloads")
        #expect(try child(hidden, ".zshrc").coverage == .included && child(hidden, ".zshrc").mirrorURL == nil)
        #expect(try child(hidden, ".gitconfig-local").coverage == .included)   // the mirror never copied it
        #expect(try child(hidden, "Brewfile").coverage == .mirrored)
        let claude = try child(hidden, ".claude")
        #expect(claude.coverage == .partial)
        let inside = BackupTreeNode.loadChildren(of: claude, rules: rules)
        #expect(inside.first { $0.name == "sessions" }?.coverage == .excluded)
        #expect(inside.first { $0.name == "projects" }?.coverage == .included)
        #expect(hidden.fixedChildren?.contains { $0.name == ".app.sock" } == false)
    }

    @Test func wholeHomeLibraryNeverFallsBackToMirrorOnly() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        // No rule names anything inside Library: the folder and contents are eligible.
        let rules = ExcludeRules(text: "$HOME/**/node_modules", home: fixture.home.path(percentEncoded: false))
        let tree = BackupTreeNode.build(configured: ["."], snapshotPaths: [fixture.home.path(percentEncoded: false)], home: fixture.home, mirror: fixture.mirror, rules: rules)
        let library = try child(tree, "Library")
        #expect(library.coverage == .included)
        #expect(BackupTreeNode.loadChildren(of: library, rules: rules).allSatisfy { $0.coverage == .included })
    }

    @Test func unverifiedUntilACompatibleRootIsKnown() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let tree = BackupTreeNode.build(configured: ["."], snapshotPaths: nil, home: fixture.home, mirror: nil, rules: ExcludeRules(rules: []))
        #expect(try child(tree, "Documents").coverage == .unverified)
        #expect(try child(tree, "Hidden files and folders").coverage == .unverified)
    }

    @Test func wholeHomeHiddenGroupWaitsForTheFirstSnapshot() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let home = fixture.home.path(percentEncoded: false)
        let (before, _) = try wholeHome(fixture, snapshot: ["\(home)/data"])
        #expect(try child(try child(before, "Hidden files and folders"), ".zshrc").coverage == .pending)
        let (after, _) = try wholeHome(fixture, snapshot: [home])
        #expect(try child(after, "Hidden files and folders").coverage == .partial)
    }

    @Test func onlyExactMatchesVerifyAndNewerChangesWin() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let url = fixture.home.appending(path: "data/note")
        let sibling = fixture.home.appending(path: "data/another")
        let skipped = fixture.home.appending(path: "data/temp")
        for file in [url, sibling, skipped] { try Data().write(to: file) }
        let snapshot = Date.now.addingTimeInterval(60)
        let rules = ExcludeRules(text: "$HOME/data/temp", home: fixture.home.path)
        func children(_ paths: Set<String>?) throws -> [String: BackupTreeNode] {
            let tree = BackupTreeNode.build(configured: ["data"], snapshotPaths: paths, home: fixture.home,
                                            mirror: nil, reserved: [], rules: rules, snapshotTime: snapshot,
                                            verifiedPaths: [url.path, skipped.path, fixture.home.appending(path: "data").path])
            let parent = try child(tree, "data")
            if paths != nil {
                #expect(parent.state == .verified)
                #expect(parent.coverage == .partial)
            }
            return Dictionary(uniqueKeysWithValues: BackupTreeNode.loadChildren(of: parent).map { ($0.name, $0) })
        }
        let first = try children([fixture.home.path])
        #expect(first["note"]?.state.tag == "Verified in snapshot")
        #expect(first["another"]?.state.tag == "Included by settings")
        #expect(first["temp"]?.state.tag == "Excluded or unverified")
        #expect(try children(nil)["note"]?.state.tag == "Excluded or unverified")
        for file in [url, sibling] {
            try FileManager.default.setAttributes([.modificationDate: snapshot.addingTimeInterval(1)], ofItemAtPath: file.path)
        }
        let changed = try children([fixture.home.path])
        #expect(changed["note"]?.state.tag == "Changes pending")
        #expect(changed["another"]?.state == .pending)
    }

    @Test func nestedRootsUseComponentBoundariesAtEveryLevel() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        for folder in ["Projects/Important/docs", "Projects/Scratch", "Projects/Important-old", ".config/nvim"] {
            try FileManager.default.createDirectory(at: fixture.home.appending(path: folder), withIntermediateDirectories: true)
        }
        let home = fixture.home.path
        for prefix in ["", "/Projects", "/Projects/Important", "/Projects/Other", "/Projects/Important-old"] {
            let tree = fixture.tree(configured: ["Projects/Important", ".config/nvim"], snapshot: [home + prefix])
            let parent = try child(tree, "Projects")
            #expect(parent.coverage == .partial && parent.isExpandable)
            let nodes = BackupTreeNode.loadChildren(of: parent)
            let important = try #require(nodes.first { $0.name == "Important" })
            let expected: BackupTreeNode.Coverage = prefix.hasSuffix("Other") || prefix.hasSuffix("-old") ? .pending : .included
            #expect(important.state == expected)
            #expect(BackupTreeNode.loadChildren(of: important).first?.state == expected)
            #expect(nodes.filter { $0.name != "Important" }.allSatisfy { $0.coverage == .notBackedUp })
            let config = try child(try child(tree, "Hidden files and folders"), ".config")
            #expect(config.coverage == .partial)
            let nested = BackupTreeNode.loadChildren(of: config)
            #expect(nested.first { $0.name == "nvim" }?.state == (prefix.isEmpty ? .included : .pending))
            #expect(nested.first { $0.name == "fish" }?.coverage == .mirrored)
        }
    }

    @Test func unreadableDirectoryIsNeverAnEmptySuccess() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let path = fixture.home.appending(path: "data").path
        let original = try child(fixture.tree(snapshot: [path]), "data")
        try #require(chmod(path, 0o000) == 0)
        defer { chmod(path, 0o700) }
        let folder = try child(fixture.tree(snapshot: [path]), "data")
        #expect(folder.state == .unverified)
        #expect(folder.detail?.contains("permission denied") == true)
        let placeholder = try #require(BackupTreeNode.loadChildren(of: original).first)
        #expect(placeholder.state.tag == "Excluded or unverified")
        #expect(placeholder.detail?.contains("Unreadable") == true)
    }

    @Test func missingAndUnreadableRulesFailClosedButEmptyRulesAreValid() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let file = fixture.base.appending(path: "excludes")
        func data() throws -> BackupTreeNode {
            let rules = ExcludeRules.load(home: fixture.home, file: file)
            return try child(BackupTreeNode.build(configured: ["."], snapshotPaths: [fixture.home.path],
                                                  home: fixture.home, mirror: nil, reserved: [], rules: rules), "data")
        }
        #expect(try data().state == .unverified)
        #expect(try data().detail?.contains("missing or unreadable") == true)
        try Data().write(to: file)
        #expect(try data().state == .included)
        try #require(chmod(file.path, 0o000) == 0)
        defer { chmod(file.path, 0o600) }
        #expect(try data().state == .unverified)
    }

    @Test func summaryCountsTopLevelStatesWithoutDoubleCountingTheHiddenGroup() {
        let tree = BackupTreeNode(id: "home", name: "Home", coverage: .home, fixedChildren: [
            .init(id: "projects", name: "Projects", coverage: .partial, inherits: .included),
            .init(id: "pictures", name: "Pictures", coverage: .verified),
            .init(id: "music", name: "Music", coverage: .pending),
            .init(id: "other", name: "Other", coverage: .notBackedUp),
            .init(id: "hidden", name: "Hidden", coverage: .partial, fixedChildren: [
                .init(id: "cache", name: ".cache", coverage: .excluded),
                .init(id: "unknown", name: ".unknown", coverage: .unverified),
                .init(id: "notes", name: ".notes", coverage: .included),
                .init(id: "config", name: ".config", coverage: .mirrored)
            ])
        ])
        let counts = CoverageSummary(tree: tree)
        #expect(counts.included == 2)
        #expect(counts.verified == 1)
        #expect(counts.pending == 1)
        #expect(counts.excluded == 3)
        #expect(CoverageSummary(tree: nil).verified == 0)
    }

    @Test func highlightScansOnlyForAnAvailableUncountedSelection() {
        #expect(CoverageView.shouldScan(selection: 0, hasCount: false, counting: false, canCount: true))
        #expect(!CoverageView.shouldScan(selection: 0, hasCount: true, counting: false, canCount: true))
        #expect(!CoverageView.shouldScan(selection: 0, hasCount: false, counting: true, canCount: true))
        #expect(!CoverageView.shouldScan(selection: nil, hasCount: false, counting: false, canCount: true))
        #expect(!CoverageView.shouldScan(selection: 0, hasCount: false, counting: false, canCount: false))
    }

    @Test func highlightBeforeCountingUsesOnlyLoadedMatchesAndTheirAncestors() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let (tree, rules) = try wholeHome(fixture)
        let group = try #require(rules.groups.first { $0.reason == "Cache" })
        let library = try child(tree, "Library")
        #expect(group.loadedMatches(tree: tree, loaded: [:]).skipped.isEmpty)
        let children = BackupTreeNode.loadChildren(of: library)
        let result = group.loadedMatches(tree: tree, loaded: [library.id: children])
        let key = try #require(children.first { $0.name == "Caches" }?.key)
        #expect(result.skipped[group.id] == [key])
        let parent = try #require(library.key)
        #expect(result.holders[group.id]?.contains(parent) == true)
    }

    @Test func recursiveMatchesRevealThroughLibraryAndVirtualHiddenRows() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let home = fixture.home
        let destinations = [".config/work/a/b/c/Caches", "Library/Support/a/b/c/Caches"]
        for path in destinations {
            try FileManager.default.createDirectory(at: home.appending(path: path), withIntermediateDirectories: true)
        }
        let rules = ExcludeRules(text: "$HOME/.config/**/Caches\n$HOME/Library/Support/**/Caches", home: home.path)
        let tree = BackupTreeNode.build(configured: ["."], snapshotPaths: nil, home: home, mirror: nil,
                                        reserved: [], rules: rules)
        let result = ExclusionCounter.focusedMatches(rules: rules, roots: [home], groupID: 0)
        let skipped = try #require(result.skipped[0])
        #expect(skipped.count == 2)
        for path in skipped {
            let route = ExclusionMatches([path]).route(home: home)
            var loaded: [String: [BackupTreeNode]] = [:]
            var node = tree
            for step in route.dropFirst() {
                #expect(node.highlight(skipped: skipped, holders: result.holders[0]) == .contains)
                let children = BackupTreeNode.loadChildren(of: node)
                loaded[node.id] = children
                node = try #require(children.first { $0.id == step })
            }
            #expect(node.key == path)
            #expect(node.highlight(skipped: skipped, holders: result.holders[0]) == .skipped)
            let collapsed = CoverageRowItem.rows(tree: tree, loaded: loaded, expanded: ["home"], mode: "All", query: "")
            #expect(!collapsed.contains { $0.id == node.id })
            let rows = CoverageRowItem.rows(tree: tree, loaded: loaded, expanded: Set(route.dropLast()), mode: "All", query: "")
            #expect(rows.contains { $0.id == node.id && $0.node.key == path })
        }
    }

    @Test func explicitMetadataFilesAreReachableAndActualSocketsAreOmitted() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let home = fixture.home
        try Data().write(to: home.appending(path: "data/.localized"))
        let rules = ExcludeRules(text: "$HOME/.DS_Store\n$HOME/data/.localized\n\n$HOME/**/*.sock", home: home.path)
        let tree = BackupTreeNode.build(configured: ["."], snapshotPaths: nil, home: home, mirror: nil,
                                        reserved: [], rules: rules)
        let hidden = try child(tree, "Hidden files and folders")
        #expect(try child(hidden, ".DS_Store").exclusionRule == 0)
        #expect(hidden.fixedChildren?.contains { $0.name == ".app.sock" } == false)
        let parent = try child(tree, "data")
        let loaded = [parent.id: BackupTreeNode.loadChildren(of: parent)]
        let counted = ExclusionCounter.count(rules: rules, roots: [home])
        #expect(counted.counts == [0: 2])
        #expect(rules.groups[0].loadedMatches(tree: tree, loaded: loaded).skipped == counted.skipped)
        let sockets = ExclusionCounter.focusedMatches(rules: rules, roots: [home], groupID: 1)
        #expect(sockets.skipped.isEmpty && sockets.obstacles == [.socket])
    }

    @Test func diskSpellingDecidesButEquivalentRowIDsStillNavigate() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let home = fixture.home
        let composed = "caf\u{e9}"
        let decomposed = "cafe\u{301}"
        // Use a POSIX name so URL construction cannot change the bytes before creation.
        let path = home.path + "/" + composed
        try #require(mkdir(path, 0o700) == 0)
        let actual = try #require(FileManager.default.contentsOfDirectory(atPath: home.path).first { $0 == composed })
        let other = actual.utf8.elementsEqual(composed.utf8) ? decomposed : composed
        let rules = ExcludeRules(text: "$HOME/\(actual)\n\n$HOME/\(other)", home: home.path)
        let tree = BackupTreeNode.build(configured: ["."], snapshotPaths: nil, home: home, mirror: nil,
                                        reserved: [], rules: rules)
        let row = try child(tree, actual)
        #expect(row.exclusionRule == 0)
        let result = ExclusionCounter.count(rules: rules, roots: [home])
        #expect(result.counts == [0: 1])
        #expect(row.highlight(skipped: result.skipped[0], holders: result.holders[0]) == .skipped)
        let alternate = ExcludeRules.highlightKey(home.path + "/" + other)
        #expect(ExclusionMatches([alternate]).route(home: home).last == row.id)
        let mismatch = ExclusionCounter.focusedMatches(rules: rules, roots: [home], groupID: 1)
        #expect(mismatch.skipped.isEmpty)
        #expect(mismatch.obstacles == [.spelling])
    }

    @Test func wholeHomeExclusionCanTargetTheHomeRow() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let rules = ExcludeRules(text: "$HOME/**", home: fixture.home.path)
        let tree = BackupTreeNode.build(configured: ["."], snapshotPaths: nil, home: fixture.home,
                                        mirror: nil, reserved: [], rules: rules)
        let result = ExclusionCounter.count(rules: rules, roots: [fixture.home])
        let skipped = try #require(result.skipped[0])
        #expect(ExclusionMatches(skipped).route(home: fixture.home) == ["home"])
        #expect(tree.key == skipped.first)
        #expect(rules.groups[0].loadedMatches(tree: tree, loaded: [:]).skipped == result.skipped)
        #expect(tree.highlight(skipped: skipped, holders: nil) == .skipped)
    }

    @Test func includedAndVerifiedFiltersKeepOnlyMatchesAndTheirAncestors() {
        let tree = BackupTreeNode(id: "home", name: "Home", coverage: .home, fixedChildren: [
            .init(id: "parent", name: "Parent", coverage: .partial),
            .init(id: "skip", name: "Skip", coverage: .excluded, url: URL(filePath: "/fixture/skip"))
        ])
        let loaded: [String: [BackupTreeNode]] = ["parent": [
            .init(id: "note", name: "Note", coverage: .included),
            .init(id: "checked", name: "Checked", coverage: .partial, inherits: .verified)
        ]]
        for (mode, target) in [("Included", "note"), ("Verified", "checked")] {
            let rows = CoverageRowItem.rows(tree: tree, loaded: loaded, expanded: [], mode: mode, query: "")
            #expect(rows.map(\.id) == ["home", "parent", target])
            let collapsed = CoverageRowItem.rows(tree: tree, loaded: loaded, expanded: [], mode: mode,
                                                 query: "", collapsed: ["parent"])
            #expect(collapsed.map(\.id) == ["home", "parent"])
        }
    }

    @Test func collapsedDescendantsKeepTheirAncestorsInFilters() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let (tree, _) = try wholeHome(fixture, snapshot: [fixture.home.appending(path: "data").path])
        let library = try child(tree, "Library")
        let children = BackupTreeNode.loadChildren(of: library)
        let logs = try #require(children.first { $0.name == "Logs" })
        let loaded = [library.id: children, logs.id: BackupTreeNode.loadChildren(of: logs)]
        for (mode, query, name) in [("Excluded", "", "Other"), ("Pending", "", "restic-data"), ("All", "other", "Other")] {
            let rows = CoverageRowItem.rows(tree: tree, loaded: loaded, expanded: [], mode: mode, query: query)
            let ids = rows.map(\.id)
            #expect(ids.contains("home") && ids.contains(library.id) && ids.contains(logs.id))
            #expect(ids.contains(logs.id + "/" + name))
            #expect(rows.filter { $0.id == logs.id }.first?.expanded == true)
        }
    }

    @Test func standaloneChecksRespectCacheAncestorsAndSnapshotEvidence() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let file = fixture.home.appending(path: "data/note")
        try Data().write(to: file)
        let evidence = CoverageEvidence(configured: ["data"], home: fixture.home, snapshotPaths: [fixture.home.path],
                                        snapshotTime: Date.now.addingTimeInterval(10), rules: ExcludeRules(rules: []))
        #expect(evidence.check(file, confirmed: false).coverage == .included)
        #expect(evidence.check(file, confirmed: true).coverage == .verified)
        #expect(evidence.check(fixture.home.appending(path: "Documents"), confirmed: false).coverage.tag == "Excluded or unverified")
        try Data("Signature: 8a477f597d28d172789f06886806bc55".utf8)
            .write(to: fixture.home.appending(path: "data/CACHEDIR.TAG"))
        #expect(evidence.check(file, confirmed: true).coverage == .excluded)
        #expect(evidence.check(file, confirmed: false).detail == ExcludeRules.cacheReason)
    }
}
