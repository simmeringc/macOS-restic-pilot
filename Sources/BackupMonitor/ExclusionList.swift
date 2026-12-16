import Foundation

/// One block of the excludes file, as the Coverage "Exclusions" section shows it: the plain-words
/// reason from its "# Skipped: ..." line and the patterns under it.
struct ExclusionGroup: Identifiable, Sendable {
    let id: Int
    let reason: String
    /// Patterns as written, with the home folder back as ~.
    let patterns: [String]
    /// Indexes into `ExcludeRules.rules`.
    let ruleIndexes: [Int]
    /// How many folders or files in the backup this block skips; nil before the first count.
    var matches: Int?
    var partial = false
    /// Patterns restic cannot read (it refuses to run with them).
    var invalidPatterns: [String] = []

    func isVisible(query: String, showUnused: Bool, selected: Int?) -> Bool {
        matchesSearch(query) && (showUnused || !query.isEmpty || partial || matches != 0
            || id == selected || !invalidPatterns.isEmpty)
    }

    func matchesSearch(_ query: String) -> Bool {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return term.isEmpty || reason.localizedCaseInsensitiveContains(term)
            || patterns.contains { $0.localizedCaseInsensitiveContains(term) }
    }
}

extension ExcludeRules {
    /// /var, /tmp and /etc are symlinks into /private, and the file enumerator reports the
    /// /private form. Compare both sides in that form.
    static func canonical(_ path: String) -> String {
        for prefix in ["/var/", "/tmp/", "/etc/"] where path.hasPrefix(prefix) { return "/private" + path }
        return path
    }

    /// A path as the highlight sets store it: in the /private form, with no trailing slash (the
    /// file enumerator adds one to folders).
    static func highlightKey(_ path: String) -> String {
        let canonical = canonical(path)
        return canonical.count > 1 && canonical.hasSuffix("/") ? String(canonical.dropLast()) : canonical
    }

    /// "logs, rebuilt automatically" -> "logs"; "Tool output (a cache ...)" -> "Tool output".
    static func shortReason(_ reason: String) -> String {
        let cut = reason.prefix { $0 != "," && $0 != "(" && $0 != ";" }
        return cut.trimmingCharacters(in: .whitespaces)
    }

    static func canonicalParts(_ parts: [String]) -> [String] {
        if parts.count > 1, parts[0] == "/", ["var", "tmp", "etc"].contains(parts[1]) { return ["/", "private"] + parts[1...] }
        return parts
    }

    /// The blocks of the excludes file, in order. Rules with the same "# Skipped:" reason, next to
    /// each other, are one block; rules without a reason are grouped by the blank lines around them,
    /// as written. A later "!" line that puts something back is left out: it is not a reason to skip.
    var groups: [ExclusionGroup] {
        var result: [ExclusionGroup] = []
        var lastRule: Rule?
        for (index, rule) in rules.enumerated() where !rule.negated {
            defer { lastRule = rule }
            if let last = result.indices.last, let previous = lastRule, result[last].reason == rule.reason,
               rule.labeled || previous.block == rule.block {
                result[last] = ExclusionGroup(id: result[last].id, reason: rule.reason,
                                              patterns: result[last].patterns + [rule.pattern],
                                              ruleIndexes: result[last].ruleIndexes + [index], matches: nil,
                                              invalidPatterns: result[last].invalidPatterns + (rule.invalid ? [rule.pattern] : []))
            } else {
                result.append(ExclusionGroup(id: result.count, reason: rule.reason, patterns: [rule.pattern],
                                             ruleIndexes: [index], matches: nil, invalidPatterns: rule.invalid ? [rule.pattern] : []))
            }
        }
        return result
    }

    /// The rule that decides whether this path is skipped (the last one that matches), or nil if
    /// none matches or a "!" line puts it back.
    func decidingRule(forPath path: String) -> Int? {
        let parts = Self.split(ExcludeRules.canonical(path))
        var decided: Int?
        for (index, rule) in rules.enumerated() where Self.match(ExcludeRules.canonicalParts(rule.parts), parts) {
            decided = rule.negated ? nil : index
        }
        return decided
    }
}

/// Capture both inputs together. The exact file bytes are the fingerprint, including comments,
/// negations and same-size edits. A missing file is distinct from an intentional empty file.
struct CoverageSettings: Hashable, Sendable {
    let home: URL
    let configured: [String]
    let excludes: Data?

    init(home: URL = Paths.home, pathsFile: URL = Paths.backupPathsFile, excludesFile: URL = Paths.excludesFile) {
        self.home = home
        let paths = (try? BackupConfig.settingsText(at: pathsFile)) ?? ""
        configured = paths.split(separator: "\n").map(String.init).filter { !$0.hasPrefix("#") }
        excludes = ExcludeRules.contents(of: excludesFile)
    }

    var rules: ExcludeRules {
        ExcludeRules(data: excludes, home: home)
    }

    var roots: [URL] {
        Self.roots(configured, home: home)
    }

    static func roots(_ configured: [String], home: URL) -> [URL] {
        if configured.contains(".") { return [home] }
        var roots: [URL] = []
        for parts in configured.map(ExcludeRules.split).sorted(by: { $0.count < $1.count }) {
            guard let first = parts.first, first != "..", first != "/" else { continue }
            let url = home.appending(path: parts.joined(separator: "/"), directoryHint: .isDirectory)
            let key = ExcludeRules.highlightKey(url.path)
            if !roots.contains(where: { isWithin(key, root: ExcludeRules.highlightKey($0.path)) }) {
                roots.append(url)
            }
        }
        return roots
    }

    static func isWithin(_ path: String, root: String) -> Bool {
        path == root || path.hasPrefix(root == "/" ? "/" : root + "/")
    }
}

/// Count skipped items without descending into excluded folders. Only a user action starts a walk.
enum ExclusionCounter {
    enum Obstacle: Hashable, Sendable {
        case excludedBy(Int), cacheTag, negated, socket, symlink, spelling, outsideRoots
    }

    struct Result: Sendable {
        /// Evidence for the selected block only. Never infer a match inside a pruned folder.
        var obstacles: Set<Obstacle> = []
        var counts: [Int: Int] = [:]
        var truncated = false
        var unreadablePaths: Set<String> = []
        var unreadableCount: Int { unreadablePaths.count }
        var partialGroups: Set<Int> = []
        var skipped: [Int: Set<String>] = [:]
        var holders: [Int: Set<String>] = [:]

        func applying(to groups: [ExclusionGroup]) -> [ExclusionGroup] {
            groups.map { group in
                var group = group
                group.matches = counts[group.id, default: 0]
                group.partial = partialGroups.contains(group.id)
                return group
            }
        }

        mutating func merge(_ other: Result, group: Int, pathLimit: Int) {
            for key in other.skipped[group] ?? [] {
                guard skipped[group]?.contains(key) != true else { continue }
                record(key, group: group, pathLimit: pathLimit)
            }
        }

        mutating func record(_ key: String, group: Int, pathLimit: Int) {
            counts[group, default: 0] += 1
            guard skipped[group, default: []].count < pathLimit else {
                partialGroups.insert(group)
                return
            }
            skipped[group, default: []].insert(key)
            var parent = (key as NSString).deletingLastPathComponent
            while parent.count > 1, holders[group, default: []].insert(parent).inserted {
                parent = (parent as NSString).deletingLastPathComponent
            }
        }
    }

    /// A single session-local result survives leaving Coverage. Never persist private file lists.
    @MainActor final class Cache {
        static let shared = Cache()
        struct Entry {
            let result: Result
            let countedAt: Date
        }
        private var key: CoverageSettings?
        private var entry: Entry?

        func lookup(_ settings: CoverageSettings) -> Entry? {
            if key != settings { key = settings; entry = nil }
            return entry
        }

        func store(_ result: Result, for settings: CoverageSettings, at date: Date = .now) {
            key = settings
            entry = Entry(result: result, countedAt: date)
        }
    }

    static let pathLimit = 20_000

    static func count(rules: ExcludeRules, roots: [URL], limit: Int = 400_000, pathLimit: Int = pathLimit) -> Result {
        var scan = Scan(prepared: rules.preparedRules(), group: nil, limit: limit, pathLimit: pathLimit)
        return scan.run(roots)
    }

    /// Supplement the cached count without replacing it. A click gets a separate, cancellable
    /// budget for its prefixes, even if the home walk already exhausted its budget.
    static func focusedMatches(rules: ExcludeRules, roots: [URL], groupID: Int, limit: Int = 100_000,
                               onFirst: (@Sendable (Result) -> Void)? = nil) -> Result {
        var scan = Scan(prepared: rules.preparedRules(), group: groupID, limit: limit, pathLimit: pathLimit, onFirst: onFirst)
        return scan.run(roots)
    }

    private struct Scan {
        let prepared: [PreparedRule]
        let group: Int?
        let limit: Int
        let pathLimit: Int
        var onFirst: (@Sendable (Result) -> Void)?
        var result = Result()
        var recorded = Set<String>()
        var seeds = Set<String>()
        var visited = Set<String>()
        var seen = 0

        mutating func run(_ roots: [URL]) -> Result {
            var inScope = false
            var broad = Set<String>()
            for root in roots {
                let path = ExcludeRules.highlightKey(root.path(percentEncoded: false))
                let parts = ExcludeRules.split(path)
                let applicable = prepared.filter { rule in
                    guard !rule.negated, group == nil || rule.group == group else { return false }
                    return zip(rule.prefix, parts).allSatisfy { ExcludeRules.part($0, matches: $1) }
                }
                if group != nil && applicable.isEmpty { continue }
                inScope = true
                guard inspect(path, parts: parts, root: true, prefix: true) else { continue }
                if group == nil { broad.insert(path) }
                for rule in applicable {
                    if Task.isCancelled { return result }
                    let recursive = rule.prefix.count < rule.parts.count
                    if rule.prefix.count <= parts.count {
                        if recursive { broad.insert(path) }
                    } else {
                        expand(path, parts: parts, remaining: rule.prefix.dropFirst(parts.count), recursive: recursive)
                    }
                }
            }
            if group != nil && !inScope { result.obstacles.insert(.outsideRoots) }
            // Share a single visit across overlapping ** prefixes and the ordinary home walk.
            let starts = seeds.sorted() + broad.sorted()
            if group == nil {
                var queue = starts
                var head = 0
                while head < queue.count && !stopped {
                    let children = children(of: queue[head])
                    head += 1
                    queue.append(contentsOf: children)
                }
            } else {
                // For whole-home globs, take turns going deep in each top-level folder.
                // Replaying the global breadth-first order would miss the very same paths.
                var branches = starts.flatMap { children(of: $0) }.map { [$0] }
                while !branches.isEmpty && !stopped {
                    for index in branches.indices {
                        guard !stopped, let next = branches[index].popLast() else { break }
                        branches[index].append(contentsOf: children(of: next))
                    }
                    branches.removeAll(where: \.isEmpty)
                }
            }
            if result.truncated || !result.unreadablePaths.isEmpty || Task.isCancelled {
                if let group { result.partialGroups.insert(group) }
                else { result.partialGroups.formUnion(prepared.compactMap(\.group)) }
            }
            return result
        }

        private var stopped: Bool { Task.isCancelled || result.truncated }

        private mutating func visitEntry() -> Bool {
            guard !stopped else { return false }
            guard seen < limit else { result.truncated = true; return false }
            seen += 1
            return true
        }

        /// Resolve literals without listing their siblings. Only recurse through real, included
        /// directories. In particular, a trailing ** can already match the prefix itself.
        private mutating func expand(_ path: String, parts: [String], remaining: ArraySlice<String>, recursive: Bool) {
            guard !Task.isCancelled, let part = remaining.first else { return }
            let prefix = path == "/" ? "/" : path + "/"
            let names: [String]
            let wildcard = ExcludeRules.hasWildcard(part)
            if wildcard {
                guard !stopped, let entries = entries(path) else { return }
                names = entries
            } else {
                let child = prefix + part
                var info = stat()
                guard lstat(child, &info) == 0 else {
                    if errno != ENOENT && errno != ENOTDIR { result.unreadablePaths.insert(child) }
                    return
                }
                // APFS lookup may succeed with different case or Unicode bytes. The filter
                // compares the name as stored, even when Swift String equality would succeed.
                let actual = (try? URL(filePath: child).resourceValues(forKeys: [.nameKey]).name) ?? part
                guard ExcludeRules.part(part, matches: actual) else {
                    if group != nil { result.obstacles.insert(.spelling) }
                    return
                }
                names = [actual]
            }
            for name in names {
                if Task.isCancelled { return }
                if wildcard {
                    guard visitEntry() else { return }
                    guard ExcludeRules.part(part, matches: name) else { continue }
                }
                let child = prefix + name
                let childParts = parts + [name]
                guard inspect(child, parts: childParts, prefix: true) else { continue }
                if remaining.count > 1 {
                    expand(child, parts: childParts, remaining: remaining.dropFirst(), recursive: recursive)
                } else if recursive {
                    seeds.insert(child)
                }
            }
        }

        private mutating func entries(_ path: String) -> [String]? {
            do { return try FileManager.default.contentsOfDirectory(atPath: path) }
            catch { result.unreadablePaths.insert(path); return nil }
        }

        private mutating func children(of path: String) -> [String] {
            guard !stopped, visited.insert(path).inserted, let names = entries(path) else { return [] }
            let parts = ExcludeRules.split(path)
            let prefix = path == "/" ? "/" : path + "/"
            var folders: [String] = []
            for name in names {
                guard visitEntry() else { break }
                let child = prefix + name
                if inspect(child, parts: parts + [name]) { folders.append(child) }
            }
            return folders
        }

        /// Returns whether the walk may descend. Keep the winning negation for diagnostics
        /// and record only the first excluded item on each branch, once across both passes.
        private mutating func inspect(_ path: String, parts: [String], root: Bool = false, prefix: Bool = false) -> Bool {
            var info = stat()
            guard lstat(path, &info) == 0 else { result.unreadablePaths.insert(path); return false }
            let kind = info.st_mode & S_IFMT
            let directory = kind == S_IFDIR
            let tagged = directory && ExcludeRules.hasCacheTag(path)
            let winner = prepared.last { $0.matches(parts, includedParent: !root) }
            if let group, prefix || tagged || kind == S_IFSOCK || winner != nil {
                let matched = prepared.contains { $0.group == group && $0.matches(parts, includedParent: !root) }
                if prefix || matched {
                    if kind == S_IFSOCK { result.obstacles.insert(.socket) }
                    else if tagged { result.obstacles.insert(.cacheTag) }
                    else if let other = winner?.group, other != group { result.obstacles.insert(.excludedBy(other)) }
                    else if winner?.negated == true && matched { result.obstacles.insert(.negated) }
                    else if kind == S_IFLNK && prefix { result.obstacles.insert(.symlink) }
                }
            }
            guard kind != S_IFSOCK, !tagged else { return false }
            guard let decision = winner?.group else { return directory }
            if (group == nil || decision == group), recorded.insert(path).inserted {
                result.record(path, group: decision, pathLimit: pathLimit)
                if recorded.count == 1 { onFirst?(result) }
            }
            return false
        }
    }
}

extension ExcludeRules {
    struct ImportantExclusion: Identifiable {
        let path: String
        let groupID: Int
        var id: String { path }
    }

    /// Evaluate active rules (including later exceptions) without walking the user's files.
    func importantExclusions(home: URL) -> [String] {
        importantGroups(home: home).map(\.path)
    }

    func importantGroups(home: URL) -> [ImportantExclusion] {
        let prepared = preparedRules()
        let folders = ["Library/Containers", "Library/Group Containers", "Library/Application Support",
                       "Library/Mail", "Library/Messages", "Documents", "Desktop", "Pictures", "Movies", "Music"]
        return folders.compactMap { folder in
            let path = home.appending(path: folder, directoryHint: .isDirectory).path
            guard let index = decidingRule(prepared: prepared, pathParts: Self.split(Self.canonical(path))),
                  !rules[index].invalid, let groupID = prepared[index].group else { return nil }
            return ImportantExclusion(path: "~/" + folder, groupID: groupID)
        }
    }
}

/// A rule prepared once for fast matching while walking the disk.
struct PreparedRule: Sendable {
    let parts: [String]
    let negated: Bool
    let group: Int?
    // Only the portion before ** has a fixed depth. An unanchored pattern has no prefix.
    let prefix: ArraySlice<String>
    private let literalLeaf: String?

    init(rule: ExcludeRules.Rule, group: Int?) {
        parts = ExcludeRules.canonicalParts(rule.parts)
        negated = rule.negated
        self.group = group
        prefix = parts.first == "/" ? parts.prefix(while: { $0 != "**" }) : parts.prefix(0)
        // Multiple ** components have a depth-dependent expansion bound.
        literalLeaf = parts.count(where: { $0 == "**" }) > 1 ? nil
            : parts.last.flatMap { ExcludeRules.hasWildcard($0) ? nil : $0 }
    }

    /// An exclusion matching only an already-included ancestor was superseded by an
    /// exception that still applies. Only a new match can exclude this child.
    func matches(_ path: [String], includedParent: Bool) -> Bool {
        if includedParent, !negated, let literalLeaf, literalLeaf != path.last { return false }
        return ExcludeRules.match(parts, path)
    }
}

extension ExcludeRules {
    /// The rule that decides whether this path is skipped, using prepared rules. Same result as
    /// `decidingRule(forPath:)`, without rebuilding arrays for each entry.
    func decidingRule(prepared: [PreparedRule], pathParts: [String]) -> Int? {
        var decided: Int?
        for (index, rule) in prepared.enumerated() where Self.match(rule.parts, pathParts) {
            decided = rule.negated ? nil : index
        }
        return decided
    }

    func preparedRules() -> [PreparedRule] {
        var groupOfRule: [Int: Int] = [:]
        for group in groups { for index in group.ruleIndexes { groupOfRule[index] = group.id } }
        return rules.enumerated().map { PreparedRule(rule: $1, group: groupOfRule[$0]) }
    }
}

/// How a Coverage row relates to the selected exclusion block.
enum RowHighlight: Sendable {
    /// The block skips this row, or the row sits inside a folder the block skips.
    case skipped
    /// The row is a folder above something the block skips.
    case contains

    /// Looks a row up in the sets the counting walk collected (keys from `ExcludeRules.highlightKey`).
    static func of(key: String, skipped: Set<String>?, holders: Set<String>?) -> RowHighlight? {
        if let skipped {
            var path = key
            while true {
                if skipped.contains(path) { return .skipped }
                let parent = (path as NSString).deletingLastPathComponent
                if parent == path || parent.count <= 1 { break }
                path = parent
            }
        }
        return holders?.contains(key) == true ? .contains : nil
    }
}
