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
    struct Result: Sendable {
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

    /// Resolve bounded anchored patterns (starting with `/` and containing no `**`) directly on
    /// disk without walking unrelated folders. Fast (< 5ms) and immune to walk truncation.
    static func anchoredMatches(rules: ExcludeRules, roots: [URL], groupID: Int? = nil, pathLimit: Int = pathLimit) -> Result {
        var result = Result()
        var recorded = Set<String>()
        resolveAnchored(rules: rules, prepared: rules.preparedRules(), roots: roots,
                        onlyGroup: groupID, into: &result, recorded: &recorded, pathLimit: pathLimit)
        return result
    }

    private static func resolveAnchored(rules: ExcludeRules, prepared: [PreparedRule], roots: [URL],
                                        onlyGroup: Int?, into result: inout Result,
                                        recorded: inout Set<String>, pathLimit: Int) {
        let rootList = roots.map { ExcludeRules.split(ExcludeRules.highlightKey($0.path(percentEncoded: false))) }
        for (ruleIndex, rule) in prepared.enumerated() {
            if Task.isCancelled { return }
            guard !rule.negated, let group = rule.group, onlyGroup == nil || group == onlyGroup,
                  rule.parts.first == "/", !rule.parts.contains("**") else { continue }
            for rootParts in rootList {
                guard rule.parts.count >= rootParts.count,
                      ExcludeRules.match(Array(rule.parts.prefix(rootParts.count)), rootParts) else { continue }
                let rootPath = rootParts.count == 1 ? "/" : "/" + rootParts.dropFirst().joined(separator: "/")
                // If an ancestor at or above root is already excluded by another rule or CACHEDIR.TAG, skip.
                if rule.parts.count > rootParts.count {
                    if ExcludeRules.hasCacheTag(rootPath) || rules.decidingRule(prepared: prepared, pathParts: rootParts) != nil {
                        continue
                    }
                }
                expandAnchored(path: rootPath, pathParts: rootParts, remaining: rule.parts[rootParts.count...],
                               ruleIndex: ruleIndex, group: group, rules: rules, prepared: prepared,
                               into: &result, recorded: &recorded, pathLimit: pathLimit)
            }
        }
    }

    private static func expandAnchored(path: String, pathParts: [String], remaining: ArraySlice<String>,
                                       ruleIndex: Int, group: Int, rules: ExcludeRules, prepared: [PreparedRule],
                                       into result: inout Result, recorded: inout Set<String>, pathLimit: Int) {
        if Task.isCancelled { return }
        guard let part = remaining.first else {
            var info = stat()
            guard lstat(path, &info) == 0 else { return }
            let kind = info.st_mode & S_IFMT
            guard kind != S_IFSOCK else { return }
            let isDir = kind == S_IFDIR
            if isDir, ExcludeRules.hasCacheTag(path) { return }
            guard rules.decidingRule(prepared: prepared, pathParts: pathParts) == ruleIndex else { return }
            let key = ExcludeRules.highlightKey(path)
            if recorded.insert(key).inserted {
                result.record(key, group: group, pathLimit: pathLimit)
            }
            return
        }
        let rest = remaining.dropFirst()
        let hasWildcard = part.utf8.contains { $0 == 42 || $0 == 63 || $0 == 91 || $0 == 92 || $0 == 93 }
        let candidates: [String]
        if !hasWildcard {
            let childPath = (path == "/" ? "" : path) + "/" + part
            var info = stat()
            guard lstat(childPath, &info) == 0 else { return }
            // Match exact on-disk casing on case-insensitive APFS to stay faithful to restic.
            let actualName = (try? URL(filePath: childPath).resourceValues(forKeys: [.nameKey]).name) ?? part
            guard ExcludeRules.part(part, matches: actualName) else { return }
            candidates = [actualName]
        } else {
            guard let names = try? FileManager.default.contentsOfDirectory(atPath: path) else { return }
            candidates = names.filter { ExcludeRules.part(part, matches: $0) }
        }
        for name in candidates {
            if Task.isCancelled { return }
            let childPath = (path == "/" ? "" : path) + "/" + name
            let childParts = pathParts + [name]
            if !rest.isEmpty {
                var info = stat()
                guard lstat(childPath, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR else { continue }
                // restic does not descend into excluded or cache-tagged directories.
                if ExcludeRules.hasCacheTag(childPath) || rules.decidingRule(prepared: prepared, pathParts: childParts) != nil {
                    continue
                }
            }
            expandAnchored(path: childPath, pathParts: childParts, remaining: rest,
                           ruleIndex: ruleIndex, group: group, rules: rules, prepared: prepared,
                           into: &result, recorded: &recorded, pathLimit: pathLimit)
        }
    }

    static func count(rules: ExcludeRules, roots: [URL], limit: Int = 400_000, pathLimit: Int = pathLimit) -> Result {
        var result = Result()
        let prepared = rules.preparedRules()
        var recorded = Set<String>()
        var seen = 0
        var unreadable = Set<String>()

        // Pass 1: resolve bounded anchored patterns directly so they are never starved by walk limits.
        resolveAnchored(rules: rules, prepared: prepared, roots: roots,
                        onlyGroup: nil, into: &result, recorded: &recorded, pathLimit: pathLimit)

        func skipped(_ key: String, directory: Bool) -> Bool {
            if directory, ExcludeRules.hasCacheTag(key) { return true }
            guard let index = rules.decidingRule(prepared: prepared, pathParts: ExcludeRules.split(key)),
                  let group = prepared[index].group else { return false }
            if recorded.insert(key).inserted {
                result.record(key, group: group, pathLimit: pathLimit)
            }
            return true
        }

        // Pass 2: breadth-first walk so every top-level folder is visited before any deep tree
        // can consume the scan budget.
        var queue: [String] = []
        var head = 0
        for root in roots {
            if Task.isCancelled { break }
            let key = ExcludeRules.highlightKey(root.path(percentEncoded: false))
            if skipped(key, directory: true) { continue }
            queue.append(key)
        }

        bfs: while head < queue.count {
            if Task.isCancelled { break }
            let dirPath = queue[head]
            head += 1
            let names: [String]
            do {
                names = try FileManager.default.contentsOfDirectory(atPath: dirPath)
            } catch {
                unreadable.insert(dirPath)
                continue
            }
            let prefix = dirPath == "/" ? "/" : dirPath + "/"
            for name in names {
                if Task.isCancelled { break bfs }
                seen += 1
                if seen > limit { result.truncated = true; break bfs }
                let childPath = prefix + name
                var info = stat()
                guard lstat(childPath, &info) == 0 else {
                    unreadable.insert(childPath)
                    continue
                }
                let kind = info.st_mode & S_IFMT
                if kind == S_IFSOCK { continue }
                let directory = kind == S_IFDIR
                if skipped(childPath, directory: directory) { continue }
                if directory { queue.append(childPath) }
            }
        }

        result.unreadablePaths = unreadable
        if result.truncated || !unreadable.isEmpty || Task.isCancelled {
            result.partialGroups.formUnion(rules.groups.map(\.id))
        }
        return result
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

    init(rule: ExcludeRules.Rule, group: Int?) {
        parts = ExcludeRules.canonicalParts(rule.parts)
        negated = rule.negated
        self.group = group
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
