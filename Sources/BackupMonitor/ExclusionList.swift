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
        var result = Result()
        let prepared = rules.preparedRules()
        var seen = 0
        var unreadable = Set<String>()
        let keys: [URLResourceKey] = [.isDirectoryKey, .isSymbolicLinkKey, .fileResourceTypeKey]
        func skipped(_ url: URL, directory: Bool) -> Bool {
            let key = ExcludeRules.highlightKey(url.path(percentEncoded: false))
            if directory, ExcludeRules.hasCacheTag(key) { return true }
            guard let index = rules.decidingRule(prepared: prepared, pathParts: ExcludeRules.split(key)),
                  let group = prepared[index].group else { return false }
            result.record(key, group: group, pathLimit: pathLimit)
            return true
        }
        rootsLoop: for root in roots {
            if Task.isCancelled { break }
            if skipped(root, directory: true) { continue }
            guard let walker = FileManager.default.enumerator(at: root, includingPropertiesForKeys: keys,
                                                              options: [], errorHandler: { url, _ in
                unreadable.insert(ExcludeRules.highlightKey(url.path))
                return !Task.isCancelled
            }) else {
                unreadable.insert(ExcludeRules.highlightKey(root.path))
                continue
            }
            for case let url as URL in walker {
                if Task.isCancelled { break rootsLoop }
                seen += 1
                if seen > limit { result.truncated = true; break rootsLoop }
                do {
                    let values = try url.resourceValues(forKeys: Set(keys))
                    if values.fileResourceType == .socket { continue }
                    let directory = values.isDirectory == true && values.isSymbolicLink != true
                    if skipped(url, directory: directory), directory { walker.skipDescendants() }
                } catch {
                    unreadable.insert(ExcludeRules.highlightKey(url.path))
                    walker.skipDescendants()
                }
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
