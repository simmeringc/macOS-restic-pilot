import SwiftUI

/// Snapshot roots tell us what was requested. Only an exact listing proves a path was saved.
struct CoverageEvidence: Sendable {
    let roots: [String]
    let snapshotPaths: Set<String>?
    let snapshotTime: Date?
    let verifiedPaths: Set<String>
    var rules: ExcludeRules

    init(configured: [String], home: URL, snapshotPaths: Set<String>?, snapshotTime: Date? = nil,
         verifiedPaths: Set<String> = [], rules: ExcludeRules) {
        roots = CoverageSettings.roots(configured, home: home).map { ExcludeRules.highlightKey($0.path) }
        self.snapshotPaths = snapshotPaths.map { Set($0.map(ExcludeRules.highlightKey)) }
        self.snapshotTime = snapshotTime
        self.verifiedPaths = Set(verifiedPaths.map(ExcludeRules.highlightKey))
        self.rules = rules
    }

    struct Assessment {
        let coverage: BackupTreeNode.Coverage
        let detail: String?
        init(_ coverage: BackupTreeNode.Coverage, _ detail: String? = nil) {
            self.coverage = coverage
            self.detail = detail
        }
    }

    /// Standalone checks must also inspect the ancestors that the outline visits on expansion.
    func check(_ url: URL, confirmed: Bool) -> Assessment {
        if let problem = rules.problem { return Assessment(.unverified, problem) }
        let path = ExcludeRules.highlightKey(url.path)
        var parent = (path as NSString).deletingLastPathComponent
        if let root = roots.first(where: { CoverageSettings.isWithin(path, root: $0) }) {
            while CoverageSettings.isWithin(parent, root: root) {
                if let reason = rules.reason(for: URL(filePath: parent, directoryHint: .isDirectory)) {
                    return Assessment(.excluded, reason)
                }
                if parent == root { break }
                parent = (parent as NSString).deletingLastPathComponent
            }
        }
        let assessment = assess(url, confirmed: confirmed)
        if assessment.coverage == .partial { return Assessment(.unverified, assessment.detail) }
        return assessment
    }

    func assess(_ url: URL, confirmed: Bool = false, inheritedExclusion: String? = nil, diskPath: String? = nil) -> Assessment {
        let path = diskPath ?? ExcludeRules.highlightKey(url.path)
        var info = stat()
        guard lstat(path, &info) == 0 else { return Assessment(.unverified, "Unreadable or no longer available") }
        let directory = info.st_mode & S_IFMT == S_IFDIR
        if info.st_mode & S_IFMT != S_IFLNK, access(path, directory ? R_OK | X_OK : R_OK) != 0 {
            return Assessment(.unverified, "Unreadable (permission denied)")
        }
        guard roots.contains(where: { CoverageSettings.isWithin(path, root: $0) }) else {
            if directory, roots.contains(where: { CoverageSettings.isWithin($0, root: path) }) {
                return Assessment(.partial, "Only selected folders inside are included")
            }
            return Assessment(.notBackedUp, "Outside the selected folders")
        }
        if let problem = rules.problem { return Assessment(.unverified, problem) }
        if let reason = inheritedExclusion ?? rules.reason(forPath: path, isDirectory: directory) {
            return Assessment(.excluded, reason)
        }
        guard let snapshotPaths, !snapshotPaths.isEmpty || snapshotTime != nil else {
            return Assessment(.unverified, "No confirmed snapshot for this Mac")
        }
        let modified = Date(timeIntervalSince1970: Double(info.st_mtimespec.tv_sec) + Double(info.st_mtimespec.tv_nsec) / 1e9)
        if let snapshotTime, modified > snapshotTime { return Assessment(.pending, "Modified after the latest snapshot") }
        if confirmed || verifiedPaths.contains(path) { return Assessment(.verified) }
        guard snapshotPaths.contains(where: { CoverageSettings.isWithin(path, root: $0) }) else {
            return Assessment(.pending, "Outside the latest snapshot’s folders")
        }
        return Assessment(.included)
    }
}

struct BackupTreeNode: Identifiable, Sendable {
    enum Coverage: Sendable {
        case verified, included, pending, unverified
        case partial, mirrored, notBackedUp, excluded, home

        var tag: String? {
            switch self {
            case .verified: "Verified in snapshot"
            case .included: "Included by settings"
            case .pending: "Changes pending"
            case .unverified, .notBackedUp, .excluded: "Excluded or unverified"
            case .partial: "Has exclusions"
            case .mirrored: "Via config mirror"
            case .home: nil
            }
        }

        var tint: Color {
            switch self {
            case .verified: .green
            case .pending: .orange
            case .included, .mirrored: .blue
            case .home: .primary
            default: .secondary
            }
        }

        var folderSymbol: String {
            switch self {
            case .home: "house.fill"
            case .notBackedUp, .excluded: "folder.badge.minus"
            case .unverified: "questionmark.folder"
            default: "folder.fill"
            }
        }
    }

    let id: String
    let name: String
    var detail: String?
    var coverage: Coverage
    var url: URL?
    var fixedChildren: [BackupTreeNode]?
    var isFile = false
    var changesFromParent = true
    var mirrorURL: URL?
    /// Only the first skipped node in a branch is a navigation target, as in ExclusionCounter.
    var exclusionRule: Int?
    /// A folder's own status, independent of any exclusions inside it.
    var inherits: Coverage?
    private var evidence: CoverageEvidence? = nil

    func highlight(skipped: Set<String>?, holders: Set<String>?) -> RowHighlight? {
        if let key { return RowHighlight.of(key: key, skipped: skipped, holders: holders) }
        // The virtual hidden folder has no filesystem key of its own.
        return fixedChildren?.contains { $0.highlight(skipped: skipped, holders: holders) != nil } == true ? .contains : nil
    }

    var state: Coverage { inherits ?? coverage }
    var isExpandable: Bool { fixedChildren != nil || (url != nil && !isFile) }
    // URL can decompose Unicode. Preserve the directory listing's original bytes for
    // matching, while row IDs and sets use Swift's canonically equivalent strings.
    private var diskPath: String? = nil
    var key: String? { diskPath ?? url.map { ExcludeRules.highlightKey($0.path) } }

    nonisolated static var mirrorHome: URL? { Paths.configMirror?.appending(path: "home") }

    static func build(configured: [String], snapshotPaths: Set<String>?, home homeURL: URL = Paths.home,
                      mirror: URL? = mirrorHome, reserved: Set<String> = Paths.mirrorReserved,
                      rules: ExcludeRules? = nil, snapshotTime: Date? = nil,
                      verifiedPaths: Set<String> = []) -> BackupTreeNode {
        let evidence = CoverageEvidence(configured: configured, home: homeURL, snapshotPaths: snapshotPaths,
                                        snapshotTime: snapshotTime, verifiedPaths: verifiedPaths,
                                        rules: rules ?? ExcludeRules.load(home: homeURL))
        let items: [Entry]
        do { items = try entries(in: homeURL, rules: evidence.rules) }
        catch { return unreadable(id: "home", name: homeURL.lastPathComponent, error: error) }
        var visible: [BackupTreeNode] = [], hidden: [BackupTreeNode] = []
        for entry in items {
            let dot = entry.name.hasPrefix(".")
            let id = (dot ? "home/.hidden/" : "home/") + entry.name
            let copyName = Paths.mirrorName(entry.name)
            let canMirror = dot ? !reserved.contains(copyName.lowercased()) : entry.name == "Library"
            let node = makeNode(entry, id: id, url: homeURL.appending(path: entry.name),
                                copy: canMirror ? mirror?.appending(path: copyName) : nil, evidence: evidence)
            if dot { hidden.append(node) } else { visible.append(node) }
        }
        let copied = hidden.filter { $0.coverage == .mirrored }.count
        let skipped = hidden.filter { $0.coverage == .notBackedUp || $0.coverage == .excluded }.count
        let partly = hidden.filter { $0.coverage == .partial }.count
        let unknown = hidden.filter { $0.coverage == .unverified }.count
        let direct = hidden.count - copied - skipped - unknown - partly
        var summary: [String] = []
        if copied > 0 { summary.append("\(copied) via config mirror") }
        if direct > 0 { summary.append("\(direct) included directly") }
        if partly > 0 { summary.append("\(partly) partial") }
        if skipped > 0 { summary.append("\(skipped) skipped") }
        if unknown > 0 { summary.append("\(unknown) unverified") }
        if let mirror {
            let exists = itemType(mirror.deletingLastPathComponent().appending(path: "Brewfile")) != nil
            hidden.append(BackupTreeNode(id: "home/.hidden/Brewfile", name: "Brewfile",
                                         detail: exists ? "Homebrew inventory in the config mirror" : "No Homebrew inventory found",
                                         coverage: exists ? .mirrored : .notBackedUp, isFile: true))
        }
        let states = Set(hidden.map(\.coverage))
        let group: Coverage = states.count == 1 && !states.contains(.verified) ? (states.first ?? .unverified) : .partial
        visible.append(BackupTreeNode(id: "home/.hidden", name: "Hidden files and folders",
                                      detail: summary.joined(separator: ", "), coverage: group, fixedChildren: hidden))
        var root = BackupTreeNode(id: "home", name: homeURL.lastPathComponent, detail: homeURL.path, coverage: .home,
                                  url: homeURL, fixedChildren: visible)
        if configured.contains("."), evidence.rules.problem == nil, !ExcludeRules.hasCacheTag(homeURL.path) {
            root.exclusionRule = evidence.rules.decidingRule(forPath: homeURL.path)
        }
        return root
    }

    private static func makeNode(_ entry: Entry, id: String, url: URL, copy: URL?,
                                 evidence: CoverageEvidence, inheritedExclusion: String? = nil) -> BackupTreeNode {
        let status = evidence.assess(url, inheritedExclusion: inheritedExclusion, diskPath: entry.path)
        var node = BackupTreeNode(id: id, name: entry.name, detail: status.detail, coverage: status.coverage,
                                  url: url, isFile: !entry.isDirectory)
        if status.coverage == .excluded, inheritedExclusion == nil, status.detail != ExcludeRules.cacheReason {
            node.exclusionRule = evidence.rules.decidingRule(forPath: entry.path)
        }
        if status.coverage == .notBackedUp, let copy {
            if id == "home/Library" {
                node.coverage = .partial
                node.detail = "Only selected items may be copied via the config mirror"
                node.mirrorURL = copy
            } else {
                do { node = try mirrorNode(entry, id: id, url: url, copy: copy) }
                catch { return unreadable(id: id, name: entry.name, error: error) }
            }
        } else if status.coverage == .partial {
            node.mirrorURL = copy
        } else if entry.isDirectory, [.included, .verified, .pending].contains(status.coverage) {
            let excludes = evidence.rules.rulesInside(url)
            if !excludes.isEmpty {
                node.inherits = status.coverage
                node.coverage = .partial
                node.detail = "Excludes " + listExcludes(excludes)
            }
        }
        node.diskPath = entry.path
        node.evidence = evidence
        return node
    }

    /// At most three rules, then "+N more".
    static func listExcludes(_ excludes: [String], limit: Int = 3) -> String {
        let shown = excludes.prefix(limit).joined(separator: ", ")
        return excludes.count > limit ? "\(shown), +\(excludes.count - limit) more" : shown
    }

    /// A hidden item marked by how much of it the config mirror holds: all of it, part of it (a
    /// folder some of whose contents, at any depth, were not copied), or none.
    private static func mirrorNode(_ entry: Entry, id: String, url: URL, copy: URL) throws -> BackupTreeNode {
        guard let copyType = itemType(copy) else {
            let empty = entry.isDirectory && !hasFiles(url)
            return BackupTreeNode(id: id, name: entry.name, detail: empty ? "Empty: nothing to copy" : nil,
                                  coverage: .notBackedUp, url: url, isFile: !entry.isDirectory)
        }
        guard entry.isDirectory, copyType == S_IFDIR else {
            return BackupTreeNode(id: id, name: entry.name, coverage: .mirrored, url: url, isFile: !entry.isDirectory)
        }
        let copied = try entries(in: copy)
        let copiedFolders = Dictionary(copied.map { ($0.name, $0.isDirectory) }, uniquingKeysWith: { first, _ in first })
        var missing = 0, inPart = 0
        for item in try entries(in: url) {
            let source = url.appending(path: item.name)
            guard let copiedIsDirectory = copiedFolders[item.name] else {
                // The mirror leaves out folders with no files in them, so those are not missing.
                if !item.isDirectory || hasFiles(source) { missing += 1 }
                continue
            }
            if item.isDirectory, copiedIsDirectory, !fullyCopied(source, into: copy.appending(path: item.name)) { inPart += 1 }
        }
        var node = BackupTreeNode(id: id, name: entry.name, coverage: missing + inPart == 0 ? .mirrored : .partial, url: url)
        if missing + inPart > 0 {
            node.detail = "Copied: \(list(copied.map(\.name)))"
                + (missing > 0 ? "; \(missing) other item\(missing == 1 ? "" : "s") not backed up" : "")
                + (inPart > 0 ? "; \(inPart) folder\(inPart == 1 ? "" : "s") only in part" : "")
        }
        node.mirrorURL = copy
        return node
    }

    /// Whether the mirror holds everything in a folder, at any depth. Stops at the first gap.
    static func fullyCopied(_ url: URL, into copy: URL) -> Bool {
        guard let sourceItems = try? entries(in: url), let copyItems = try? entries(in: copy) else { return false }
        let copied = Dictionary(copyItems.map { ($0.name, $0.isDirectory) },
                                uniquingKeysWith: { first, _ in first })
        for item in sourceItems {
            let source = url.appending(path: item.name)
            guard let copiedIsDirectory = copied[item.name] else {
                if !item.isDirectory || hasFiles(source) { return false }
                continue
            }
            if item.isDirectory, copiedIsDirectory, !fullyCopied(source, into: copy.appending(path: item.name)) { return false }
        }
        return true
    }

    /// "a, b, c, d and 3 more"
    private static func list(_ names: [String]) -> String {
        guard !names.isEmpty else { return "nothing yet" }
        let shown = names.prefix(4).joined(separator: ", ")
        return names.count > 4 ? "\(shown) and \(names.count - 4) more" : shown
    }

    /// Whether a folder holds any file, at any depth. Stops at the first one. A folder that can't
    /// be read counts as holding files.
    static func hasFiles(_ url: URL) -> Bool {
        var unreadable = false
        guard let walker = FileManager.default.enumerator(at: url, includingPropertiesForKeys: [.isDirectoryKey, .fileResourceTypeKey],
                                                          options: [], errorHandler: { _, _ in unreadable = true; return false })
        else { return true }
        for case let item as URL in walker where !ignored(item.lastPathComponent) {
            let values = try? item.resourceValues(forKeys: [.isDirectoryKey, .fileResourceTypeKey])
            if values?.isDirectory != true && values?.fileResourceType != .socket { return true }
        }
        return unreadable
    }

    // MARK: Lazy children

    private static func unreadable(id: String, name: String, error: Error) -> BackupTreeNode {
        let denied = (error as? CocoaError)?.code == .fileReadNoPermission
        return BackupTreeNode(id: id, name: name, detail: denied ? "Unreadable (permission denied)" : "Unreadable. " + error.localizedDescription,
                              coverage: .unverified)
    }

    static func loadChildren(of node: BackupTreeNode, rules: ExcludeRules? = nil) -> [BackupTreeNode] {
        guard let url = node.url, var evidence = node.evidence else { return node.fixedChildren ?? [] }
        if let rules { evidence.rules = rules }
        let items: [Entry]
        do { items = try entries(in: url, rules: evidence.rules, parent: node.key) }
        catch { return [unreadable(id: node.id + "/", name: "Unreadable folder", error: error)] }
        return items.map { entry in
            let copy = node.mirrorURL?.appending(path: entry.name)
            var child = makeNode(entry, id: "\(node.id)/\(entry.name)", url: url.appending(path: entry.name),
                                 copy: copy, evidence: evidence,
                                 inheritedExclusion: node.coverage == .excluded ? node.detail : nil)
            child.changesFromParent = child.state != (node.state == .partial ? .notBackedUp : node.state)
            return child
        }
    }

    private struct Entry: Sendable { let name: String; let path: String; let isDirectory: Bool }
    private static func ignored(_ name: String) -> Bool { name == ".DS_Store" || name == ".localized" }

    private static func entries(in url: URL, rules: ExcludeRules? = nil, parent: String? = nil) throws -> [Entry] {
        let directory = parent ?? ExcludeRules.highlightKey(url.path(percentEncoded: false))
        return try FileManager.default.contentsOfDirectory(atPath: directory)
            .compactMap { name -> Entry? in
                let type = itemType(url.appending(path: name))
                guard type != S_IFSOCK else { return nil }
                let path = (directory == "/" ? "/" : directory + "/") + name
                if ignored(name), type != S_IFDIR || rules == nil, rules?.decidingRule(forPath: path) == nil { return nil }
                return Entry(name: name, path: path, isDirectory: type == S_IFDIR)
            }
            .sorted { lhs, rhs in
                if lhs.isDirectory != rhs.isDirectory { return lhs.isDirectory }
                return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
            }
    }

    /// The item's type (S_IFDIR, S_IFREG, S_IFLNK, S_IFSOCK…) without following links, or nil
    /// when nothing is there.
    static func itemType(_ url: URL) -> mode_t? {
        var info = stat()
        return lstat(url.path(percentEncoded: false), &info) == 0 ? info.st_mode & S_IFMT : nil
    }

}

// MARK: - View

/// Count the home directory's entries, including the contents of its virtual dotfile group.
struct CoverageSummary {
    private(set) var verified = 0
    private(set) var included = 0
    private(set) var pending = 0
    private(set) var excluded = 0

    init(tree: BackupTreeNode?) {
        for child in tree?.fixedChildren ?? [] {
            for node in child.fixedChildren ?? [child] {
                switch node.state {
                case .verified: verified += 1
                case .included: included += 1
                case .pending: pending += 1
                case .excluded, .unverified, .notBackedUp: excluded += 1
                case .home, .partial, .mirrored: break
                }
            }
        }
    }
}

/// Work only with materialized rows. A collapsed subtree can still contain a known match.
struct CoverageRowItem: Identifiable {
    let node: BackupTreeNode
    let depth: Int
    var id: String { node.id }
    var expanded: Bool

    static func rows(tree: BackupTreeNode, loaded: [String: [BackupTreeNode]], expanded: Set<String>,
                     mode: String, query: String, collapsed: Set<String> = []) -> [Self] {
        let filtering = mode != "All" || !query.isEmpty
        var result: [Self] = []
        func matches(_ node: BackupTreeNode) -> Bool {
            guard query.isEmpty || node.name.localizedCaseInsensitiveContains(query) else { return false }
            switch mode {
            case "Excluded": return [.excluded, .notBackedUp, .unverified].contains(node.state)
            case "Pending": return node.state == .pending
            case "Included": return node.state == .included
            case "Verified": return node.state == .verified
            default: return true
            }
        }
        func walk(_ node: BackupTreeNode, _ depth: Int) {
            let children = node.fixedChildren ?? loaded[node.id]
            let open = filtering ? children != nil && !collapsed.contains(node.id) : expanded.contains(node.id)
            let index = result.count
            result.append(Self(node: node, depth: depth, expanded: open))
            if filtering || open { children?.forEach { walk($0, depth + 1) } }
            guard filtering else { return }
            // Leave unexplored branches reachable without launching a recursive disk walk.
            let unexplored = (mode == "Pending" || mode == "Excluded") && query.isEmpty && node.isExpandable && children == nil
                && (mode != "Pending" || ![.excluded, .notBackedUp, .mirrored].contains(node.state))
            if result.count == index + 1, !matches(node), !unexplored { result.removeLast() }
            else if !open { result.removeSubrange((index + 1)..<result.count) }
        }
        walk(tree, 0)
        return result
    }
}

extension ExclusionGroup {
    /// Highlight known exclusions immediately while the full count runs.
    func loadedMatches(tree: BackupTreeNode, loaded: [String: [BackupTreeNode]]) -> ExclusionCounter.Result {
        var result = ExclusionCounter.Result()
        func visit(_ node: BackupTreeNode) {
            if let index = node.exclusionRule {
                if ruleIndexes.contains(index), let key = node.key {
                    result.record(key, group: id, pathLimit: ExclusionCounter.pathLimit)
                }
                return
            }
            (node.fixedChildren ?? loaded[node.id])?.forEach(visit)
        }
        visit(tree)
        return result
    }
}

struct ExclusionMatches: Equatable {
    let paths: [String]
    var index = 0
    var current: String? { paths.indices.contains(index) ? paths[index] : nil }

    init(_ paths: Set<String> = []) {
        self.paths = paths.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    mutating func move(_ step: Int) {
        guard !paths.isEmpty else { return }
        index = (index + step + paths.count) % paths.count
    }

    /// The outline has a virtual row between home and dotfiles.
    func route(home: URL) -> [String] {
        let root = ExcludeRules.highlightKey(home.path)
        guard let current, CoverageSettings.isWithin(current, root: root) else { return [] }
        let parts = current.dropFirst(root.count).split(separator: "/")
        var result = ["home"]
        if parts.first?.hasPrefix(".") == true { result.append("home/.hidden") }
        for part in parts { result.append(result.last! + "/" + part) }
        return result
    }
}

/// A completed focused search can be conclusive even if unrelated folders made Count Items partial.
extension ExclusionCounter.Result {
    func emptyMessage(for group: ExclusionGroup, groups: [ExclusionGroup]) -> String {
        let title = ExcludeRules.shortReason(group.reason)
        let parents = groups.filter { obstacles.contains(.excludedBy($0.id)) }
        var reasons = parents.map { "Already skipped by “\(ExcludeRules.shortReason($0.reason))”." }
        if obstacles.contains(.cacheTag) { reasons.append("A cache folder is already skipped by CACHEDIR.TAG.") }
        if obstacles.contains(.negated) { reasons.append("A later ! rule puts matching items back.") }
        if obstacles.contains(.socket) { reasons.append("Sockets are omitted from Coverage.") }
        if obstacles.contains(.symlink) { reasons.append("The backup doesn’t follow symbolic links.") }
        if obstacles.contains(.spelling) { reasons.append("Check capitalization and Unicode spelling against the name on disk.") }
        if obstacles.contains(.outsideRoots) { reasons.append("The rule is outside the selected backup folders.") }
        if truncated { reasons.append("Scan limit reached.") }
        if unreadableCount > 0 { reasons.append("Some paths couldn’t be read.") }
        if reasons.isEmpty { return "No matching files or folders on disk for “\(title)” in the selected backup folders." }
        let scope = truncated || unreadableCount > 0 ? " in the scanned folders" : ""
        return "No matches for “\(title)”\(scope). " + reasons.joined(separator: " ")
    }
}

struct CoverageView: View {
    @Environment(BackupModel.self) private var model
    @State private var tree: BackupTreeNode?
    @State private var expanded: Set<String>

    init(initialExpanded: Set<String> = ["home"]) {
        let demo = SnapshotRunner.outputDirectory != nil && CommandLine.arguments.contains("--portfolio")
        _expanded = State(initialValue: demo ? initialExpanded.union(["home/Library"]) : initialExpanded)
    }

    @State private var loaded: [String: [BackupTreeNode]] = [:]
    @State private var loading: Set<String> = []
    @State private var settings: CoverageSettings?
    @State private var rules = ExcludeRules(rules: [])
    @State private var groups: [ExclusionGroup] = []
    @State private var countEntry: ExclusionCounter.Cache.Entry?
    @State private var countTask: Task<Void, Never>?
    @State private var compact = false
    @State private var showingExclusions = true
    @State private var ruleQuery = ""
    @State private var important: [ExcludeRules.ImportantExclusion] = []
    @State private var showingImportant = true
    @State private var inspectVersion = UUID()
    @State private var selectedExclusion: Int?
    @State private var activeMatches = ExclusionCounter.Result()
    @State private var focusTask: Task<Void, Never>?
    @State private var focused: ExclusionCounter.Result?
    @State private var inspectedPath: String?
    @State private var scanCancelled = false
    @State private var revealNonce = UUID()
    @State private var checkRequest: CoverageCheck.Request?
    @State private var verifiedSnapshot: String?
    @State private var matches = ExclusionMatches()
    @State private var revealError = false
    @State private var presentedMatch: String?
    @State private var retriedReveal: UUID?
    @State private var verified: Set<String> = []
    @State private var checkVersion = UUID()
    @State private var nestedVerified = 0
    @State private var generation = UUID()
    @State private var query = ""
    @State private var mode = "All"
    @State private var collapsed: Set<String> = []

    private var rows: [CoverageRowItem] {
        guard let tree else { return [] }
        return CoverageRowItem.rows(tree: tree, loaded: loaded, expanded: expanded,
                                    mode: mode, query: query, collapsed: collapsed)
    }

    private var displayedGroups: [ExclusionGroup] {
        // The timestamped count may predate a new file or omit paths found by the focused walk.
        guard let id = selectedExclusion, let index = groups.firstIndex(where: { $0.id == id }),
              let counted = groups[index].matches, counted < matches.paths.count else { return groups }
        var updated = groups
        updated[index].matches = matches.paths.count
        updated[index].partial = true
        return updated
    }

    private var latest: Snapshot? { model.repoError == nil ? model.localSnapshot : nil }
    private var filtering: Bool { mode != "All" || !query.isEmpty }
    private struct TreeInput: Equatable {
        let settings: CoverageSettings?
        let snapshot: Snapshot?
        let checkVersion: UUID
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            matchControls
            Divider()
            folderList.overlay(alignment: .top) { matchNotice }
        }
        .onGeometryChange(for: Bool.self) { $0.size.width < 355 } action: { compact = $0 }
        .inspector(isPresented: $showingExclusions) {
            ExclusionsSection(groups: displayedGroups, entry: countEntry, counting: countTask != nil,
                              available: canCount, rules: rules, selected: Binding(get: { selectedExclusion }, set: { highlight($0) }),
                              query: $ruleQuery, inspectVersion: inspectVersion,
                              count: count, cancel: cancelCount)
                .inspectorColumnWidth(min: 280, ideal: 330, max: 420)
        }
        .task(id: model.refreshedAt) { refreshSettings() }
        .onChange(of: latest?.id) {
            verified.removeAll()
            tree = nil
            checkRequest = nil
            if mode == "Verified" { mode = "All" }
        }
        .task(id: TreeInput(settings: settings, snapshot: latest, checkVersion: checkVersion)) { await rebuild() }
        .onChange(of: mode) { collapsed.removeAll() }
        .onChange(of: query) { collapsed.removeAll() }
        .onDisappear { cancelCount() }
        .navigationTitle("Coverage")
        .searchable(text: $query, prompt: "Filter loaded folders and files")
        .toolbar {
            Button { showingExclusions.toggle() } label: {
                Label("Exclusions", systemImage: "line.3.horizontal.decrease.circle").labelStyle(.titleAndIcon)
            }
            .help("Show or hide exclusion rules")
            .accessibilityValue(showingExclusions ? "Shown" : "Hidden")
        }
    }

    nonisolated static func shouldScan(selection: Int?, hasCount: Bool, counting: Bool, canCount: Bool) -> Bool {
        selection != nil && !hasCount && !counting && canCount
    }

    private var canCount: Bool { rules.problem == nil && settings?.roots.isEmpty == false }

    private var header: some View {
        VStack(alignment: .leading, spacing: 8) {
            CoverageHeader(summary: CoverageSummary(tree: tree), nestedVerified: nestedVerified, latest: latest, mode: $mode)
            if let settings {
                CoverageCheck(compact: compact, snapshot: latest, evidence: CoverageEvidence(
                    configured: settings.configured, home: settings.home, snapshotPaths: latest.map { Set($0.paths) },
                    snapshotTime: latest?.time, rules: rules
                ), request: $checkRequest) { path, found in
                    verifiedSnapshot = latest?.id
                    if found {
                        verified.insert(path)
                        expanded.formUnion(ExclusionMatches([path]).route(home: settings.home).dropLast())
                    } else {
                        verified.remove(path)
                    }
                    checkVersion = UUID()
                }
                .id(TreeInputID(settings: settings, snapshot: latest?.id))
                if let problem = rules.problem {
                    Label(problem, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                }
                if settings.roots.isEmpty {
                    Label("No backup folders could be read from backup-paths.", systemImage: "exclamationmark.triangle")
                }
                importantExclusions
            }
        }
        .font(.callout)
        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 12).padding(.vertical, 10)
        .background(.bar)
    }

    private var folderList: some View {
        ScrollViewReader { proxy in
            List(rows) { row in
                let current = !revealError && matches.current != nil && row.node.key == matches.current
                CoverageRow(node: row.node, depth: row.depth, compact: compact, isExpanded: row.expanded,
                            isLoading: loading.contains(row.id), isEmpty: loaded[row.id]?.isEmpty == true,
                            highlight: revealError ? nil : selectedExclusion.flatMap {
                                row.node.highlight(skipped: activeMatches.skipped[$0], holders: activeMatches.holders[$0])
                            },
                            current: current) { toggle(row) }
                    .onChange(of: current, initial: true) {
                        if current { presentedMatch = row.id }
                        else if presentedMatch == row.id { presentedMatch = nil }
                    }
                    .onDisappear { if presentedMatch == row.id { presentedMatch = nil } }
                    .contextMenu {
                        if let url = row.node.url {
                            Button("Check in Snapshot") { checkRequest = .init(url: url) }
                            Button("Reveal in Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                            Button("Copy Path") {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(url.path(percentEncoded: false), forType: .string)
                            }
                        }
                    }
                    .id(row.id)
            }
            .listStyle(.inset(alternatesRowBackgrounds: true))
            .task(id: RevealID(generation: generation, path: matches.current, nonce: revealNonce)) {
                guard let target = await reveal(), !Task.isCancelled else { return }
                // A row can be in the data before the virtualized table can scroll to it.
                // Retry only until its view appears, or report a failed reveal.
                await Task.yield()
                for delay in [40, 80, 160, 320] {
                    guard !Task.isCancelled else { return }
                    if rows.contains(where: { $0.id == target }) {
                        proxy.scrollTo(target, anchor: .center)
                    }
                    try? await Task.sleep(for: .milliseconds(delay))
                    if presentedMatch == target { return }
                }
                if !Task.isCancelled { revealError = true }
            }
        }
    }

    private struct RevealID: Equatable {
        let generation: UUID
        let path: String?
        let nonce: UUID
    }

    private struct TreeInputID: Hashable {
        let settings: CoverageSettings
        let snapshot: String?
    }

    @ViewBuilder private var importantExclusions: some View {
        if let first = important.first {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 5) {
                    Button { showingImportant.toggle() } label: {
                        Image(systemName: showingImportant ? "chevron.down" : "chevron.right")
                            .frame(width: 14, height: 16)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(showingImportant ? "Collapse important exclusions" : "Expand important exclusions")
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    VStack(alignment: .leading, spacing: 1) {
                        Text("Important exclusions").fontWeight(.medium).lineLimit(2).fixedSize(horizontal: false, vertical: true)
                        if showingImportant && !compact { importantPaths }
                    }
                    Spacer(minLength: 0)
                    if important.count == 1 {
                        Button("Inspect") { inspect(first) }
                    } else {
                        Menu("Inspect") {
                            ForEach(important) { item in Button(item.path) { inspect(item) } }
                        }.fixedSize()
                    }
                }
                if compact && showingImportant { importantPaths }
            }
            .controlSize(.small).padding(6)
            .background(.orange.opacity(0.12), in: .rect(cornerRadius: 7))
        }
    }

    private var importantPaths: some View {
        Text(important.map(\.path).joined(separator: ", ") + " · May contain unique files")
            .font(.caption).lineLimit(2).help(important.map(\.path).joined(separator: "\n"))
    }

    private func inspect(_ item: ExcludeRules.ImportantExclusion) {
        ruleQuery = ""
        showingExclusions = true
        inspectVersion = UUID()
        highlight(item.groupID, preferred: item.path)
    }

    private func highlight(_ selection: Int?, preferred: String? = nil) {
        focusTask?.cancel()
        focusTask = nil
        focused = nil
        scanCancelled = false
        revealError = false
        revealNonce = UUID()
        selectedExclusion = selection
        inspectedPath = preferred.flatMap { path in
            settings.map { ExcludeRules.highlightKey($0.home.appending(path: String(path.dropFirst(2))).path) }
        }
        selectMatches()
        guard let selection else { return }
        mode = "All"
        query = ""
        if Self.shouldScan(selection: selection, hasCount: countEntry != nil, counting: countTask != nil, canCount: canCount) {
            count()
        }
        guard selectedExclusion == selection, let settings, canCount,
              let group = groups.first(where: { $0.id == selection }),
              group.partial || group.matches == nil || group.matches == 0 else { return }
        focusTask = Task { [rules] in
            // Send the first hit immediately, without doing any directory I/O on the main actor.
            let (stream, continuation) = AsyncStream<ExclusionCounter.Result>.makeStream()
            let worker = Task.detached(priority: .userInitiated) {
                let result = ExclusionCounter.focusedMatches(rules: rules, roots: settings.roots, groupID: selection) {
                    continuation.yield($0)
                }
                continuation.yield(result)
                continuation.finish()
            }
            await withTaskCancellationHandler {
                for await result in stream {
                    guard !Task.isCancelled else { return }
                    focused = result
                    selectMatches(keepingCurrent: true)
                }
            } onCancel: { worker.cancel() }
            guard !Task.isCancelled else { return }
            focusTask = nil
        }
    }

    private var scanning: Bool { countTask != nil || focusTask != nil }

    @ViewBuilder private var matchNotice: some View {
        if let group = groups.first(where: { $0.id == selectedExclusion }), matches.current == nil || revealError {
            let title = ExcludeRules.shortReason(group.reason)
            let result = focused ?? countEntry?.result ?? ExclusionCounter.Result()
            let conclusive = focused != nil && !result.partialGroups.contains(group.id)
            let busy = scanning && !revealError && !conclusive
            let message = if revealError { "Couldn’t show the path for “\(title)”. Recount to refresh the list." }
                else if !canCount { rules.problem ?? "No backup folders are available. Check Settings." }
                else if busy { "Scanning for “\(title)” matches…" }
                else if scanCancelled { "Scan cancelled for “\(title)”." }
                else { result.emptyMessage(for: group, groups: groups) }
            HStack(spacing: 10) {
                if busy { ProgressView().controlSize(.small) }
                else {
                    Image(systemName: revealError || result.truncated || result.unreadableCount > 0
                          ? "exclamationmark.triangle.fill" : "magnifyingglass")
                }
                Text(message).font(.body.weight(.medium)).lineLimit(5)
                    .fixedSize(horizontal: false, vertical: true).help(message)
                Spacer(minLength: 0)
                let actions = compact ? AnyLayout(VStackLayout()) : AnyLayout(HStackLayout())
                actions {
                    if busy { Button("Cancel", action: cancelCount) }
                    else if revealError || scanCancelled { Button("Recount", action: count).disabled(!canCount || scanning) }
                    Button("Clear") { highlight(nil) }
                }.fixedSize()
            }
            .controlSize(.small).padding(12)
            .background(Color(nsColor: .controlBackgroundColor), in: .rect(cornerRadius: 9))
            .overlay { RoundedRectangle(cornerRadius: 9).stroke(Color.secondary.opacity(0.4)) }
            .shadow(color: .black.opacity(0.16), radius: 5, y: 2)
            .padding(10)
            .accessibilityElement(children: .contain)
            .onChange(of: message, initial: true) { AccessibilityNotification.Announcement(message).post() }
        }
    }

    private func move(_ step: Int) {
        inspectedPath = nil
        matches.move(step)
        revealNonce = UUID()
    }

    @ViewBuilder private var matchControls: some View {
        if let selectedExclusion, matches.current != nil, !revealError || matches.paths.count > 1,
           let group = groups.first(where: { $0.id == selectedExclusion }) {
            VStack(alignment: .leading, spacing: 4) {
                let controls = compact ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4)) : AnyLayout(HStackLayout())
                controls {
                    Text(ExcludeRules.shortReason(group.reason)).lineLimit(1).help(group.reason)
                    if !compact { Spacer(minLength: 0) }
                    HStack {
                        if scanning {
                            ProgressView().controlSize(.small)
                            Button("Cancel", action: cancelCount)
                        } else if countEntry == nil {
                            Button("Count Items", action: count).disabled(!canCount)
                        }
                        if matches.paths.count == 1 && !revealError {
                            Button("Show Match") { move(0) }
                        }
                        if !revealError { Button("Clear") { highlight(nil) } }
                    }.layoutPriority(1)
                }
                if matches.paths.count > 1 {
                    let layout = compact ? AnyLayout(VStackLayout(alignment: .leading, spacing: 3)) : AnyLayout(HStackLayout())
                    layout {
                        Text("\(matches.index + 1) of \(matches.paths.count)").monospacedDigit()
                            .accessibilityLabel("Match \(matches.index + 1) of \(matches.paths.count)")
                        HStack(spacing: 4) {
                            Button("Previous match") { move(-1) }
                            Button("Next match") { move(1) }
                        }
                    }
                }
            }
            .font(.caption).controlSize(.small)
            .padding(.horizontal, 12).padding(.bottom, 8).background(.bar)
        }
    }

    private func selectMatches(keepingCurrent: Bool = false) {
        let current = keepingCurrent ? matches.current : nil
        activeMatches = ExclusionCounter.Result()
        guard let group = groups.first(where: { $0.id == selectedExclusion }) else {
            matches = ExclusionMatches()
            return
        }
        var merged = countEntry?.result ?? ExclusionCounter.Result()
        if let tree {
            merged.merge(group.loadedMatches(tree: tree, loaded: loaded), group: group.id, pathLimit: ExclusionCounter.pathLimit)
        }
        if let focused {
            merged.merge(focused, group: group.id, pathLimit: ExclusionCounter.pathLimit)
        }
        activeMatches = merged
        matches = ExclusionMatches(merged.skipped[group.id] ?? [])
        if let inspectedPath, let index = matches.paths.firstIndex(of: inspectedPath) {
            matches.index = index
        } else if let current, let index = matches.paths.firstIndex(of: current) { matches.index = index }
    }

    private func reveal() async -> String? {
        revealError = false
        guard let tree, let path = matches.current else { return nil }
        let route = matches.route(home: settings?.home ?? Paths.home)
        mode = "All"
        query = ""
        collapsed.removeAll()
        guard !route.isEmpty else { revealError = true; return nil }
        var node = tree
        for id in route.dropFirst() {
            expanded.insert(node.id)
            let children = await load(node)
            guard !Task.isCancelled else { return nil }
            guard let child = children.first(where: { $0.id == id }) else {
                // A focused search can find an item created after this branch was loaded.
                // Rebuild once, including the fixed home and hidden rows, before giving up.
                if retriedReveal != revealNonce {
                    retriedReveal = revealNonce
                    checkVersion = UUID()
                } else { revealError = true }
                return nil
            }
            node = child
        }
        guard node.key == path, let url = node.url else { revealError = true; return nil }
        let type = await Task.detached { BackupTreeNode.itemType(url) }.value
        guard !Task.isCancelled else { return nil }
        guard type != nil, type != S_IFSOCK else { revealError = true; return nil }
        return node.id
    }

    private func refreshSettings() {
        let current = CoverageSettings()
        guard settings != current else { return }
        cancelCount()
        highlight(nil)
        tree = nil
        settings = current
        checkRequest = nil
        rules = current.rules
        important = rules.importantGroups(home: current.home)
        countEntry = ExclusionCounter.Cache.shared.lookup(current)
        groups = countEntry?.result.applying(to: rules.groups) ?? rules.groups
    }

    private func cancelCount() {
        scanCancelled = scanning
        focusTask?.cancel()
        focusTask = nil
        countTask?.cancel()
        countTask = nil
    }

    private func count() {
        refreshSettings()
        guard let settings, rules.problem == nil, !settings.roots.isEmpty, countTask == nil else { return }
        let recount = countEntry != nil || revealError || scanCancelled
        scanCancelled = false
        countTask = Task { [rules] in
            let worker = Task.detached(priority: .utility) { ExclusionCounter.count(rules: rules, roots: settings.roots) }
            let result = await withTaskCancellationHandler { await worker.value } onCancel: { worker.cancel() }
            guard !Task.isCancelled else { return }
            countTask = nil
            guard settings == CoverageSettings() else { refreshSettings(); return }
            ExclusionCounter.Cache.shared.store(result, for: settings)
            countEntry = ExclusionCounter.Cache.shared.lookup(settings)
            groups = result.applying(to: rules.groups)
            if recount {
                tree = nil
                checkVersion = UUID()
                highlight(selectedExclusion)
            } else {
                selectMatches(keepingCurrent: true)
            }
        }
    }

    private func toggle(_ row: CoverageRowItem) {
        let node = row.node
        if row.expanded {
            if filtering { collapsed.insert(node.id) } else { expanded.remove(node.id) }
            return
        }
        if filtering { collapsed.remove(node.id) } else { expanded.insert(node.id) }
        if !loading.contains(node.id) { Task { _ = await load(node) } }
    }

    private func load(_ node: BackupTreeNode) async -> [BackupTreeNode] {
        if let known = node.fixedChildren ?? loaded[node.id] { return known }
        let version = generation
        loading.insert(node.id)
        let children = await Task.detached { BackupTreeNode.loadChildren(of: node) }.value
        guard generation == version else { return [] }
        loading.remove(node.id)
        if loaded[node.id] == nil { nestedVerified += children.count { $0.state == .verified } }
        loaded[node.id] = children
        if selectedExclusion != nil, children.contains(where: { $0.exclusionRule != nil }) {
            selectMatches(keepingCurrent: true)
        }
        return children
    }

    private func rebuild() async {
        guard let settings else { return }
        let snapshot = latest
        let confirmed: Set<String> = verifiedSnapshot == snapshot?.id ? verified : []
        let rebuilt = await Task.detached { [rules] in
            BackupTreeNode.build(configured: settings.configured, snapshotPaths: snapshot.map { Set($0.paths) },
                                 home: settings.home, rules: rules, snapshotTime: snapshot?.time, verifiedPaths: confirmed)
        }.value
        guard !Task.isCancelled else { return }
        generation = UUID()
        tree = rebuilt
        loaded = [:]
        nestedVerified = 0
        loading = []
        if selectedExclusion != nil { selectMatches(keepingCurrent: true) }
        var queue = tree?.fixedChildren ?? []
        while let node = queue.popLast(), !Task.isCancelled {
            guard expanded.contains(node.id) else { continue }
            queue.append(contentsOf: await load(node))
        }
        if !Task.isCancelled, mode == "Verified", CoverageSummary(tree: tree).verified + nestedVerified == 0 {
            mode = "All"
        }
    }
}

private struct CoveragePill: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled
    let active: Bool

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.callout.weight(.medium)).monospacedDigit()
            .padding(.horizontal, 8).padding(.vertical, 4)
            .foregroundStyle(active ? Color.white : Color(nsColor: .labelColor))
            .background(active ? Color.accentColor : Color.secondary.opacity(0.12), in: Capsule())
            .contentShape(Capsule())
            .opacity(isEnabled ? (configuration.isPressed ? 0.65 : 1) : 0.45)
            .accessibilityAddTraits(active ? .isSelected : [])
    }
}

private struct CoverageHeader: View {
    let summary: CoverageSummary
    let nestedVerified: Int
    let latest: Snapshot?
    @Binding var mode: String

    var body: some View {
        if let latest {
            Label("Latest snapshot \(latest.shortID) · \(Format.clock(latest.time)) (\(Format.relative(latest.time).lowercased()))",
                  systemImage: "camera.aperture")
                .fontWeight(.medium)
        } else {
            Text("No confirmed snapshot for this Mac. Coverage is unverified.")
        }
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 5) { leadingFilters; trailingFilters }.fixedSize()
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 4) { leadingFilters }
                HStack(spacing: 4) { trailingFilters }
            }
        }
        .help("Counts reflect top-level items. Verified also counts checked paths inside loaded folders. Excluded includes unverified items.")
    }

    @ViewBuilder private var leadingFilters: some View {
        pill("All")
        pill("Included", summary.included)
        if summary.verified + nestedVerified > 0 { pill("Verified", summary.verified + nestedVerified) }
    }

    @ViewBuilder private var trailingFilters: some View {
        pill("Pending", summary.pending)
        pill("Excluded", summary.excluded)
    }

    private func pill(_ name: String, _ count: Int? = nil) -> some View {
        Button(count.map { "\(name) (\($0))" } ?? name) { mode = name }
            .buttonStyle(CoveragePill(active: mode == name))
    }
}

struct CoverageBadge: View {
    let state: BackupTreeNode.Coverage
    let detail: String?

    var body: some View {
        if state == .included || state == .mirrored || state == .partial {
            Text(state == .partial ? "Partially included" : state.tag ?? "")
                .font(.caption).foregroundStyle(.secondary)
        } else if let tag = state.tag {
            HStack(spacing: 4) {
                switch state {
                case .verified: Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                case .pending: Image(systemName: "clock.fill").foregroundStyle(.orange)
                default:
                    if detail?.hasPrefix("Unreadable") == true {
                        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    }
                }
                Text(tag)
            }
            .font(.caption.weight(.medium))
            .foregroundStyle(state == .pending || state == .verified ? Color.primary : Color.secondary)
            .padding(.horizontal, 7).padding(.vertical, 3)
            .background(state.tint.opacity(0.13), in: Capsule())
        }
    }
}

/// Show the status in text even when the icon and tint match the parent.
private struct CoverageRow: View {
    let node: BackupTreeNode
    let depth: Int
    let compact: Bool
    let isExpanded: Bool
    let isLoading: Bool
    let isEmpty: Bool
    var highlight: RowHighlight?
    let current: Bool
    let toggle: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                Color.clear.frame(width: CGFloat(min(depth, compact ? 3 : 8)) * (compact ? 8 : 18), height: 1)
                Group {
                    if isLoading {
                        ProgressView().controlSize(.mini)
                    } else {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .rotationEffect(.degrees(isExpanded ? 90 : 0))
                            .opacity(node.isExpandable && !(isExpanded && isEmpty) ? 1 : 0)
                    }
                }
                .frame(width: 14, height: 14)
                Image(systemName: node.isFile ? "doc" : node.state.folderSymbol)
                    .foregroundStyle(node.state.tint)
                    .frame(width: 20)
                VStack(alignment: .leading, spacing: 1) {
                    Text(node.name).lineLimit(1).truncationMode(.middle).help(node.name)
                        .foregroundStyle(node.coverage == .notBackedUp || node.coverage == .excluded ? .secondary : .primary)
                    if let detail = node.detail {
                        Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.tail).help(detail)
                    }
                }
                Spacer(minLength: 0)
                if current { Image(systemName: "scope").accessibilityLabel("Current match") }
                if !compact { CoverageBadge(state: node.state, detail: node.detail).fixedSize() }
            }
            if compact {
                CoverageBadge(state: node.state, detail: node.detail).padding(.leading, 26)
            }
        }
        .padding(.vertical, 2)
        .background(highlight == .skipped ? Color.accentColor.opacity(0.22) : (highlight == .contains ? Color.accentColor.opacity(0.12) : Color.clear),
                    in: .rect(cornerRadius: 4))
        .overlay {
            if current {
                RoundedRectangle(cornerRadius: 4).stroke(Color.accentColor.opacity(0.65), lineWidth: 1)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture { if node.isExpandable { toggle() } }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(node.isExpandable ? .isButton : [])
        .accessibilityAddTraits(highlight == .skipped ? .isSelected : [])
        .accessibilityValue(highlight == .skipped ? "skipped by the selected block"
                            : (highlight == .contains ? "contains items the selected block skips" : ""))
    }
}

/// The backup's skip rules, as restic-data-backup applies them: folders a build tool marked with
/// CACHEDIR.TAG (--exclude-caches), and the patterns in the excludes file, matched the way
/// restic's filter package matches them. `$HOME` is expanded. A pattern matches a path and
/// everything inside it. `**` spans any number of folders. A pattern without a leading `/` can
/// start at any depth. A later `!pattern` puts back what an earlier one skipped.
struct ExcludeRules: Sendable {
    struct Rule: Sendable {
        /// Path components; "/" first when anchored at the root, "**" kept as is.
        let parts: [String]
        let negated: Bool
        /// Shown in Coverage for what this rule skips.
        let reason: String
        /// The pattern as written, with the home folder back as ~ (for the Exclusions list).
        var pattern = ""
        /// Which run of lines (between blank lines) the rule was written in, and whether it had a
        /// "# Skipped:" reason. The Exclusions list groups unlabeled rules by this run.
        var block = 0
        var labeled = false
        /// restic checks every pattern before it starts and refuses to run with a malformed one.
        var invalid = false
    }

    let rules: [Rule]
    private(set) var fileUnavailable = false
    var problem: String? {
        if fileUnavailable { return "The excludes file is missing or unreadable. Check your settings before backing up." }
        if rules.contains(where: \.invalid) { return "The excludes file contains an invalid pattern. Review Exclusions." }
        return nil
    }

    static let defaultReason = "Listed in the excludes file"
    static let cacheReason = "Marked by its build tool (CACHEDIR.TAG); rebuilt from the project's files"

    init(rules: [Rule]) { self.rules = rules }

    /// Parses an excludes file. A "# Skipped: <reason>" comment line gives the reason for the
    /// patterns below it, up to the next blank line.
    init(text: String, home: String) {
        var home = home
        if home.count > 1, home.hasSuffix("/") { home.removeLast() }
        var reason: String?
        var block = 0
        var rules: [Rule] = []
        for raw in text.split(omittingEmptySubsequences: false, whereSeparator: { $0 == "\n" || $0 == "\r\n" }) {
            let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty { reason = nil; block += 1; continue }
            if line.hasPrefix("#") {
                let comment = line.drop { $0 == "#" }.trimmingCharacters(in: .whitespaces)
                if comment.hasPrefix("Skipped:") {
                    reason = String(comment.dropFirst("Skipped:".count)).trimmingCharacters(in: .whitespaces)
                }
                continue
            }
            let negated = line.hasPrefix("!")
            let written = String(negated ? line.dropFirst() : line[...])
            let pattern = (written
                .replacingOccurrences(of: "${HOME}", with: home)
                .replacingOccurrences(of: "$HOME", with: home))
            let parts = Self.split(pattern)
            guard !parts.isEmpty else { continue }
            rules.append(Rule(parts: parts, negated: negated, reason: reason.map(Self.sentence) ?? Self.defaultReason,
                              pattern: written.hasPrefix("$HOME/") ? "~" + written.dropFirst(5) : (written.hasPrefix("${HOME}/") ? "~" + written.dropFirst(7) : written),
                              block: block, labeled: reason != nil,
                              invalid: parts.contains { $0 != "/" && GoPathMatch.match(Array($0.utf8)[...], Array($0.utf8)[...]) == nil }))
        }
        self.rules = rules
    }

    init(data: Data?, home: URL) {
        guard let data, let text = String(data: data, encoding: .utf8) else {
            self.init(rules: [])
            fileUnavailable = true
            return
        }
        self.init(text: text, home: home.path(percentEncoded: false))
    }

    static func contents(of file: URL) -> Data? {
        guard BackupConfig.excludesState(at: file) == .readable else { return nil }
        return try? Data(contentsOf: file)
    }

    static func load(home: URL = Paths.home, file: URL = Paths.excludesFile) -> ExcludeRules {
        ExcludeRules(data: contents(of: file), home: home)
    }

    /// Why the backup skips this item, or nil if it does not.
    func reason(for url: URL, isDirectory: Bool = true) -> String? {
        reason(forPath: url.path(percentEncoded: false), isDirectory: isDirectory)
    }

    func reason(forPath path: String, isDirectory: Bool) -> String? {
        if isDirectory, Self.hasCacheTag(path) { return Self.cacheReason }
        // The last rule that matches decides, the same rule the Exclusions section counts and
        // highlights by (see decidingRule).
        guard let index = decidingRule(forPath: path) else { return nil }
        return rules[index].reason
    }

    /// Whether a rule for a specific place (no `**`) skips something inside this folder, which then
    /// has exclusions. Names skipped at any depth (node_modules and the like) do not
    /// count, or every folder would have exclusions.
    func skipsSomethingInside(_ url: URL) -> Bool {
        // Same rules as the row's "Excludes:" sub-line, so a folder is "Has exclusions" only when
        // one of them is listed, and only when the rule's target exists on disk.
        !ruleIndexesInside(url).isEmpty
    }

    /// The plain-words reasons of the blocks that skip something inside this folder: the same rules
    /// `skipsSomethingInside` looks at, in file order and without repeats.
    /// Patterns restic refuses to run with, as written ("!" lines keep their "!").
    var unreadablePatterns: [String] {
        rules.filter(\.invalid).map { ($0.negated ? "!" : "") + $0.pattern }
    }

    func rulesInside(_ url: URL) -> [String] {
        var seen = Set<String>()
        return ruleIndexesInside(url).compactMap {
            // The block's plain-words reason, cut at its first comma or parenthesis.
            let label = ExcludeRules.shortReason(rules[$0].reason)
            return seen.insert(label).inserted ? label : nil
        }
    }

    /// Indexes of the rules that skip something inside this folder (see `skipsSomethingInside`).
    func ruleIndexesInside(_ url: URL) -> [Int] {
        let parts = ExcludeRules.canonicalParts(Self.split(url.path(percentEncoded: false)))
        return rules.indices.filter { index in
            let rule = rules[index]
            let pattern = ExcludeRules.canonicalParts(rule.parts)
            return !rule.negated && pattern.first == "/" && !pattern.contains("**") && pattern.count > parts.count
                && Self.match(Array(pattern.prefix(parts.count)), parts)
                && hitsSomething(index, below: parts)
        }
    }

    /// Whether the rule skips something on disk strictly inside `folder` (a later "!" line may put
    /// it back). Walks down from the folder, one pattern part at a time, so wildcards anywhere in
    /// the pattern are expanded, and nothing outside the folder is considered.
    private func hitsSomething(_ index: Int, below folder: [String]) -> Bool {
        let pattern = ExcludeRules.canonicalParts(rules[index].parts)
        let remaining = Array(pattern[folder.count...])
        let start = "/" + folder.dropFirst().joined(separator: "/")
        return reaches(start, remaining, rule: index)
    }

    private func reaches(_ path: String, _ remaining: [String], rule index: Int) -> Bool {
        guard let part = remaining.first else {
            guard let decided = decidingRule(forPath: path) else { return false }
            return decided == index
        }
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: path) else { return false }
        let rest = Array(remaining.dropFirst())
        return names.contains { name in
            let child = (path == "/" ? "" : path) + "/" + name
            guard Self.part(part, matches: name) else { return false }
            // restic does not follow a symlink inside the backup, so neither does this check.
            if !rest.isEmpty {
                if (try? FileManager.default.destinationOfSymbolicLink(atPath: child)) != nil { return false }
                // The counter never enters a folder that is skipped whole, so a rule below it hits nothing.
                if Self.hasCacheTag(child) || decidingRule(forPath: child) != nil { return false }
            }
            return reaches(child, rest, rule: index)
        }
    }

    /// restic --exclude-caches: a CACHEDIR.TAG file that starts with the standard signature.
    static func hasCacheTag(_ folder: String) -> Bool {
        let signature = Data("Signature: 8a477f597d28d172789f06886806bc55".utf8)
        guard let handle = FileHandle(forReadingAtPath: (folder as NSString).appendingPathComponent("CACHEDIR.TAG")) else { return false }
        defer { try? handle.close() }
        return (try? handle.read(upToCount: signature.count)) == signature
    }

    // MARK: restic's matcher (internal/filter/filter.go, v0.19)

    /// Path components, cleaned the way Go's `filepath.Clean` does before restic splits a pattern:
    /// empty and "." components go, and ".." removes the component before it.
    static func split(_ path: String) -> [String] {
        let rooted = path.hasPrefix("/")
        var parts: [String] = []
        for part in path.split(separator: "/").map(String.init) where part != "." {
            if part == "..", let last = parts.last, last != ".." { parts.removeLast(); continue }
            if part == "..", rooted { continue }
            parts.append(part)
        }
        return rooted ? ["/"] + parts : parts
    }

    /// restic's `match`: an anchored pattern compares from the root, an unanchored one at any
    /// offset; either matches when it covers a leading run of the path's components. `**` stands
    /// for any number of components. Works on slices, so no arrays are built along the way.
    static func match(_ pattern: [String], _ path: [String]) -> Bool {
        match(pattern[...], path[...])
    }

    static func match(_ pattern: ArraySlice<String>, _ path: ArraySlice<String>) -> Bool {
        var doubleStars = 0
        for part in pattern where part == "**" { doubleStars += 1 }
        if doubleStars > 1 {
            // restic expands the first ** to at most len(path) - len(pattern) + 1 components (the
            // length still counts the other **). Keep that bound so rare shapes agree with restic.
            let wildcard = pattern.firstIndex(of: "**")!
            let prefix = Array(pattern[..<wildcard]), suffix = Array(pattern[pattern.index(after: wildcard)...])
            var stars = 0
            while stars <= path.count - pattern.count + 1 {
                if match((prefix + Array(repeating: "*", count: stars) + suffix)[...], path) { return true }
                stars += 1
            }
            return false
        }
        if pattern.contains("**") {
            var minOffset = 0
            if pattern.first != "/", path.first == "/" { minOffset = 1 }
            for offset in minOffset...path.count where matchesFrom(pattern, pattern.startIndex, path, offset) {
                return true
            }
            return false
        }
        if pattern.isEmpty { return path.isEmpty }
        guard pattern.count <= path.count else { return false }
        var minOffset = 0, maxOffset = path.count - pattern.count
        if pattern.first == "/" { maxOffset = 0 } else if path.first == "/" { minOffset = 1 }
        guard maxOffset >= minOffset else { return false }
        for offset in stride(from: maxOffset, through: minOffset, by: -1)
        where pattern.indices.allSatisfy({ part(pattern[$0], matches: path[offset + $0]) }) {
            return true
        }
        return false
    }

    /// Whether the rest of `pattern` (which may hold `**`) matches a leading run of `path` starting
    /// at `j`. `**` stands for any number of components, including none.
    private static func matchesFrom(_ pattern: ArraySlice<String>, _ i: Int, _ path: ArraySlice<String>, _ j: Int) -> Bool {
        if i == pattern.endIndex { return true }
        // The common shape "…/**/name": the name only has to appear somewhere from here on.
        if pattern[i] == "**", i + 2 == pattern.endIndex {
            let last = pattern[i + 1]
            var k = j
            while k < path.endIndex {
                if part(last, matches: path[k]) { return true }
                k += 1
            }
            return false
        }
        if pattern[i] == "**" {
            var k = j
            while true {
                if matchesFrom(pattern, i + 1, path, k) { return true }
                if k == path.endIndex { return false }
                k += 1
            }
        }
        guard j < path.endIndex, part(pattern[i], matches: path[j]) else { return false }
        return matchesFrom(pattern, i + 1, path, j + 1)
    }

    @inline(__always) static func hasWildcard(_ pattern: String) -> Bool {
        pattern.utf8.contains { $0 == 42 || $0 == 63 || $0 == 91 || $0 == 92 || $0 == 93 }
    }

    /// One path component against one pattern component, the way restic compares them: a name with
    /// no wildcard character is compared byte for byte, anything else goes through Go's
    /// `filepath.Match` (see GoPathMatch).
    @inline(__always) static func part(_ pattern: String, matches name: String) -> Bool {
        if !hasWildcard(pattern) {
            return pattern.utf8.elementsEqual(name.utf8)
        }
        return GoPathMatch.matches(pattern, name)
    }

    /// "cache, rebuilt automatically" -> "Cache, rebuilt automatically"; "macOS data" stays as is.
    static func sentence(_ text: String) -> String {
        let firstWord = text.prefix { $0 != " " }
        guard !firstWord.dropFirst().contains(where: \.isUppercase) else { return text }
        return text.prefix(1).uppercased() + text.dropFirst()
    }
}

private struct ExclusionsSection: View {
    @Environment(BackupModel.self) private var model
    @State private var showUnused = false
    let groups: [ExclusionGroup]
    let entry: ExclusionCounter.Cache.Entry?
    let counting: Bool
    let available: Bool
    let rules: ExcludeRules
    @Binding var selected: Int?
    @Binding var query: String
    let inspectVersion: UUID
    let count: () -> Void
    let cancel: () -> Void

    private var visible: [ExclusionGroup] {
        groups.filter { $0.isVisible(query: query, showUnused: showUnused, selected: selected) }
    }

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("Exclusions").font(.headline)
                    Spacer()
                    Button("Edit Rules…") {
                        model.expandSkipRules = true
                        model.requestedSection = .settings
                    }
                    .help("Edit skip rules in Settings")
                }
                HStack {
                    if counting {
                        ProgressView().controlSize(.small)
                        Text("Counting…")
                        Button("Cancel", action: cancel)
                    } else {
                        Button(entry == nil ? "Count Items" : "Recount", action: count)
                            .disabled(!available || groups.isEmpty)
                    }
                    Spacer()
                    if selected != nil {
                        Button("Clear highlight") { selected = nil }.buttonStyle(.link)
                    }
                }
                if let entry {
                    Text("Last counted \(entry.countedAt.formatted(date: .abbreviated, time: .standard))")
                        .font(.caption).foregroundStyle(.secondary)
                }
                HStack {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    TextField("Filter rules or patterns", text: $query).textFieldStyle(.plain)
                    if !query.isEmpty {
                        Button("Clear search", systemImage: "xmark.circle.fill") { query = "" }
                            .buttonStyle(.plain).labelStyle(.iconOnly)
                    }
                }
                .padding(6).background(.quaternary, in: .rect(cornerRadius: 7))
                if groups.contains(where: { $0.matches == 0 && !$0.partial }) {
                    Toggle("Show rules with no matches", isOn: $showUnused)
                }
            }.controlSize(.small).padding(12)
            Divider()
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 8) {
                        notices
                        let filtered = visible
                        if filtered.isEmpty && !groups.isEmpty {
                            Text(query.isEmpty ? "No matching items. Show rules with no matches to see all rules."
                                               : "No rules match your search.").foregroundStyle(.secondary)
                        }
                        ForEach(filtered) { group in
                            ruleCard(group).id(group.id)
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading).padding(10)
                }
                .task(id: inspectVersion) {
                    guard let selected else { return }
                    await Task.yield()
                    proxy.scrollTo(selected, anchor: .center)
                }
            }
        }
        .background(.bar)
    }

    @ViewBuilder private var notices: some View {
        if rules.fileUnavailable {
            Text("Exclusions unavailable").foregroundStyle(.secondary)
        } else if groups.isEmpty {
            Text("No skip rules. Folders marked as a cache (CACHEDIR.TAG) are still skipped.").foregroundStyle(.secondary)
        }
        if !rules.unreadablePatterns.isEmpty {
            warning("Backups fail until these invalid patterns are fixed in Edit Rules…\n" + rules.unreadablePatterns.joined(separator: "\n"))
        }
        if let result = entry?.result, result.unreadableCount > 0 {
            warning("\(result.unreadableCount) unreadable folders. Counts are partial.")
        }
        if entry?.result.truncated == true {
            warning("Counting stopped at the scan limit. More items may be excluded.")
        }
        if groups.contains(where: \.partial) {
            Text("Partial results may omit matches from counts or navigation.").font(.caption).foregroundStyle(.secondary)
        }
    }

    private func warning(_ message: String) -> some View {
        Label { Text(message).textSelection(.enabled) } icon: {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
        }.font(.callout)
    }

    private func ruleCard(_ group: ExclusionGroup) -> some View {
        let active = selected == group.id
        let title = ExcludeRules.shortReason(group.reason)
        return VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .top) {
                Text(title).font(.callout.weight(.medium)).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                if let count = group.matches {
                    Text(group.partial ? "\(count.formatted()) · Partial" : "\(count.formatted()) item\(count == 1 ? "" : "s")")
                        .font(.caption).monospacedDigit().fixedSize()
                        .padding(.horizontal, 6).padding(.vertical, 3)
                        .background(.quaternary, in: Capsule())
                }
            }
            if group.reason != title {
                Text(group.reason).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            ZStack(alignment: .topTrailing) {
                DisclosureGroup {
                    ForEach(group.patterns.indices, id: \.self) { index in
                        let pattern = group.patterns[index]
                        HStack(alignment: .top) {
                            if group.invalidPatterns.contains(pattern) {
                                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                                    .accessibilityLabel("Invalid pattern")
                            }
                            Text(pattern).font(.callout.monospaced()).textSelection(.enabled)
                                .fixedSize(horizontal: false, vertical: true)
                        }.frame(maxWidth: .infinity, alignment: .leading)
                    }
                } label: {
                    Text("\(group.patterns.count) pattern\(group.patterns.count == 1 ? "" : "s")")
                        .font(.callout).foregroundStyle(.secondary).frame(minHeight: 24)
                }.frame(maxWidth: .infinity, alignment: .leading)
                Button { selected = active ? nil : group.id } label: {
                    Label(active ? (group.matches == 0 ? "Selected" : "Highlighting") : "Highlight", systemImage: "scope")
                }
                .buttonStyle(CoveragePill(active: active)).fixedSize()
                .disabled(!available && !active)
                .help(active ? "Clear highlight" : "Highlight matches and reveal the first one.")
            }
        }
        .padding(10)
        .background(active ? Color.accentColor.opacity(0.12) : Color(nsColor: .controlBackgroundColor),
                    in: .rect(cornerRadius: 9))
        .accessibilityAddTraits(active ? .isSelected : [])
    }
}
