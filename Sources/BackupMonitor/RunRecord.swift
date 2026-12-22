import Foundation

/// One event from status.log. The backup scripts write one line per event, e.g.
///   2026-10-07 15:00 START backup 13 folders
///   2026-10-07 15:00 OK   config mirror 504 files
///   2026-10-07 15:00 OK   database export  6 databases  54857600 bytes  3s
///   2026-10-07 15:02 OK   snapshot c3b67e1c  0 new, 18 changed  +72522 bytes  112s
///   2026-10-07 15:02 WARN snapshot 9f1e2a3b  3 new, 4 changed  +1024 bytes  80s  "2 files unreadable: <reason>"
///   2026-10-07 20:33 OK   snapshot 9f42da6a  24 new, 603 changed  +513826237 bytes  253s  "1 file vanished while being read"
///   2026-10-07 15:02 FAIL exit 1  no snapshot  "unable to open repository"
///   2026-10-07 15:02 OK   forget+prune  removed 3 snapshots  41s
///   2026-10-08 15:02 OK   forget  removed 3 snapshots  2s
///   2026-10-08 15:03 OK   prune  39s
///   2026-10-07 15:03 OK   check 5%  790s
///   2026-10-07 16:00 SKIP previous run still going
///   2026-10-07 18:00 WARN no successful backup for 4h (last: Tue 10-07 14:00)
///   2026-10-07 18:00 ALERT No backup in 4 hours: Last good backup: Tue 10/7 14:00.
///   2026-10-07 18:12 OK   restore test  3 files matched  1821732 bytes  15s
///   2026-10-07 18:30 OK   restore 2 items from c3b67e1c to ~/Downloads/2026-10-07_restore-c3b67e1c  2408827 bytes  3s
/// Older lines record "+<n> MB" instead of bytes; both are read.
struct RunRecord: Identifiable, Hashable, Sendable {
    enum Outcome: String {
        case ok = "OK", fail = "FAIL", skip = "SKIP", warn = "WARN", start = "START", alert = "ALERT", info = "INFO"
    }
    enum Kind: String { case backup = "Backup", configs = "Config mirror", databases = "Database export", cleanup = "Cleanup", check = "Integrity check",
                        watchdog = "Watchdog", alert = "Alert", size = "Repository size", restore = "Restore", restoreTest = "Restore test",
                        preview = "Quick Look", compare = "Compare", other = "Other" }

    let id: String
    let date: Date
    let outcome: Outcome
    let kind: Kind
    let detail: String
    var checkSubset: String? = nil
    var snapshot: String?
    var newFiles: Int?
    var changedFiles: Int?
    var uploadedBytes: Int64?
    var duration: TimeInterval?
    var count: Int?           // files mirrored, snapshots removed, files unreadable
    var interrupted = false   // a START with no result: killed by a reboot, sleep or crash
    var roundedToMB = false   // legacy lines recorded whole MB, rounded down
    var repositoryBytes: Int64?  // daily "repository size" lines; bytes restored on restore and restore test lines
    var isLocalRestore: Bool { kind == .restore && detail.hasPrefix("restore local ") }

    // MARK: Parsing

    /// Parses status.log oldest-first and adds an "Interrupted" record for every backup that
    /// started but never reported a result (except the one running now).
    static func parse(_ text: String, backupRunning: Bool) -> [RunRecord] {
        markInterrupted(parseLines(text), backupRunning: backupRunning)
    }

    /// The expensive part, cached by the model until status.log changes.
    static func parseLines(_ text: String, startingIndex: Int = 0) -> [RunRecord] {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        var records: [RunRecord] = []
        for (index, raw) in text.split(separator: "\n").enumerated() {
            let line = String(raw)
            guard line.count > 17, let date = formatter.date(from: String(line.prefix(16))) else { continue }
            let rest = line.dropFirst(17).trimmingCharacters(in: .whitespaces)
            let word = rest.split(separator: " ", maxSplits: 1).first.map(String.init) ?? ""
            guard let outcome = Outcome(rawValue: word) else { continue }
            let detail = rest.dropFirst(word.count).trimmingCharacters(in: .whitespaces)
            var record = RunRecord(id: "line-\(startingIndex + index)", date: date, outcome: outcome,
                                   kind: kind(of: detail, outcome: outcome), detail: detail)
            record.fillNumbers()
            records.append(record)
        }
        return records
    }

    private static func kind(of detail: String, outcome: Outcome) -> Kind {
        switch outcome {
        case .alert: return .alert
        case .info: return .other
        case .start: return detail.hasPrefix("backup") ? .backup : .other
        case .skip: return .backup
        default: break
        }
        if detail.hasPrefix("no successful backup") { return .watchdog }
        if detail.hasPrefix("repository size") { return .size }
        if detail.hasPrefix("restore test") { return .restoreTest }
        if detail.hasPrefix("restore") { return .restore }
        if detail.hasPrefix("preview from ") { return .preview }
        if detail.hasPrefix("compare from ") { return .compare }
        if detail.hasPrefix("check") { return .check }
        if detail.hasPrefix("config mirror") { return .configs }
        if detail.hasPrefix("database export") { return .databases }
        if detail.hasPrefix("snapshot") || detail.hasPrefix("exit") { return .backup }
        switch detail.prefix(while: { !$0.isWhitespace }) {
        case "forget", "prune", "forget+prune": return .cleanup
        default: return .other
        }
    }

    /// Compiled once: status.log grows by roughly 26,000 lines a year.
    private static let patterns: [String: NSRegularExpression] = [
        "snapshot": #"snapshot ([0-9a-f]{8})"#, "new": #"(\d+) new"#, "changed": #"(\d+) changed"#,
        "bytes": #"\+(\d+) bytes"#, "mb": #"\+(\d+) MB"#, "duration": #"\s(\d+)s(?:\s|$)"#,
        "mirrored": #"config mirror (\d+) files"#, "exported": #"(\d+) databases"#, "removed": #"removed (\d+) snapshots"#,
        "unlocked": #"^unlock\s+removed (\d+) stale lock(?:s|\(s\))?$"#,
        "unreadable": #"(\d+) files? unreadable"#, "size": #"repository size (\d+) bytes"#,
        "items": #"restore (?:local )?(\d+) items?"#, "matched": #"(\d+) files? matched"#, "restored": #"\s(\d+) bytes"#,
    ].mapValues { try! NSRegularExpression(pattern: $0) }

    private mutating func fillNumbers() {
        let text = detail
        func capture(_ name: String) -> String? {
            guard let match = Self.patterns[name]?.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
                  let range = Range(match.range(at: 1), in: text) else { return nil }
            return String(text[range])
        }
        snapshot = capture("snapshot")
        newFiles = capture("new").flatMap(Int.init)
        changedFiles = capture("changed").flatMap(Int.init)
        if let bytes = capture("bytes").flatMap(Int64.init) {
            uploadedBytes = bytes
        } else if let mb = capture("mb").flatMap(Int64.init) {
            uploadedBytes = mb * 1_000_000
            roundedToMB = true
        }
        duration = capture("duration").flatMap(Double.init)
        switch kind {
        case .check:
            let words = detail.split(maxSplits: 2, whereSeparator: \.isWhitespace)
            if words.count >= 2, words[0] == "check", CheckSubset(String(words[1])) != nil {
                checkSubset = String(words[1])
            }
        case .configs: count = capture("mirrored").flatMap(Int.init)
        case .databases:
            count = capture("exported").flatMap(Int.init)
            repositoryBytes = capture("restored").flatMap(Int64.init)
        case .cleanup: count = capture("removed").flatMap(Int.init)
        case .other where outcome == .info: count = capture("unlocked").flatMap(Int.init)
        case .backup where outcome == .warn: count = capture("unreadable").flatMap(Int.init)
        case .size: repositoryBytes = capture("size").flatMap(Int64.init)
        case .restore:
            count = capture("items").flatMap(Int.init)
            repositoryBytes = capture("restored").flatMap(Int64.init)
        case .restoreTest:
            count = capture("matched").flatMap(Int.init)
            repositoryBytes = capture("restored").flatMap(Int64.init)
        case .compare, .preview:
            repositoryBytes = capture("restored").flatMap(Int64.init)
        default: break
        }
    }

    /// A START needs a backup result (OK, WARN or FAIL) before the next START. Without one,
    /// the run was killed; the last START is still in progress if the job is running.
    static func markInterrupted(_ records: [RunRecord], backupRunning: Bool) -> [RunRecord] {
        var result: [RunRecord] = []
        var openStart: RunRecord?
        for var record in records {
            if record.kind == .backup && record.outcome == .start {
                if let open = openStart { result.append(interruption(of: open)) }
                openStart = record
            } else if record.kind == .backup && [.ok, .warn, .fail].contains(record.outcome) {
                // FAIL lines carry no duration; take it from the run's START (minute precision).
                if let open = openStart, record.duration == nil { record.duration = record.date.timeIntervalSince(open.date) }
                openStart = nil
            }
            result.append(record)
        }
        if let open = openStart, !backupRunning { result.append(interruption(of: open)) }
        return result
    }

    private static func interruption(of start: RunRecord) -> RunRecord {
        var record = RunRecord(id: start.id + "-interrupted", date: start.date, outcome: .fail, kind: .backup,
                               detail: "interrupted before finishing")
        record.interrupted = true
        return record
    }

    // MARK: Presentation

    /// A short human sentence for lists.
    var summary: String {
        if interrupted { return "Stopped before finishing: the Mac restarted, slept, or the job crashed" }
        switch (kind, outcome) {
        case (.backup, .start):
            // "backup home" (the whole home folder) or "backup <n> folders" (a folder list).
            switch detail.split(separator: " ").dropFirst().first {
            case nil: return "Started"
            case "home": return "Started, whole home folder"
            case let count?: return "Started, \(count) folder\(count == "1" ? "" : "s")"
            }
        case (.backup, .ok):
            // A note such as "1 file vanished while being read": deleted mid-backup, nothing missed.
            return "\(newFiles ?? 0) new, \(changedFiles ?? 0) changed · " + uploadText + (quoted.map { " · \($0)" } ?? "")
        case (.backup, .warn) where onlyVanishedFiles:
            return "\(newFiles ?? 0) new, \(changedFiles ?? 0) changed · " + uploadText + (quoted.map { " · \($0)" } ?? "")
        case (.backup, .warn):
            let reason = quoted.flatMap { $0.range(of: "unreadable: ").map { String(quoted![$0.upperBound...]) } }
            return "Saved, but \(count.map { "\($0) file\($0 == 1 ? "" : "s")" } ?? "some files") couldn't be read · " + uploadText
                + (reason.map { " · \($0)" } ?? "")
        case (.backup, .skip):
            return "Skipped: the previous run was still going"
        case (.configs, .ok):
            return count.map { "Mirrored \($0.formatted()) config files" } ?? "Config files mirrored"
        case (.databases, .ok):
            return "Exported \(count.map { "\($0) " } ?? "")database\(count == 1 ? "" : "s")" + (repositoryBytes.map { " (\(Format.bytes($0)))" } ?? "")
        case (.cleanup, .ok):
            if detail.hasPrefix("prune") { return "Compacted repository" }
            return count.map { $0 == 0 ? "No snapshots to remove" : "Removed \($0) old snapshot\($0 == 1 ? "" : "s")" } ?? "Old snapshots removed"
        case (.check, .ok):
            guard let checkSubset else { return "Verified backup integrity" }
            return "Verified backup integrity using sample \(checkSubset)"
        case (.backup, .fail):
            let reason = quoted ?? "unknown error"
            return "Failed: \(reason)" + (exitCode.map { " (exit \($0))" } ?? "")
        case (.watchdog, _):
            return "No successful backup for " + (detail.split(separator: " ").dropFirst(4).first.map { "\($0)".replacingOccurrences(of: "h", with: " hours") } ?? "a while")
                + (detail.range(of: "(last: ").map { " · last " + detail[$0.upperBound...].dropLast() } ?? "")
        case (.configs, .fail), (.databases, .fail), (.cleanup, .fail), (.check, .fail):
            return "Failed" + (quoted.map { ": \($0)" } ?? "")
        case (.alert, _):
            return detail
        case (.other, .info):
            return count.map { "Cleared \($0) stale lock\($0 == 1 ? "" : "s")" } ?? detail
        case (.restoreTest, .ok):
            let files = count.map { "\($0) random file\($0 == 1 ? "" : "s")" } ?? "Random files"
            return "Restored \(files) and compared them with the originals: identical" + (repositoryBytes.map { " (\(Format.bytes($0)))" } ?? "")
        case (.restoreTest, .warn):
            return quoted ?? "Not enough files to complete the restore test."
        case (.restoreTest, _):
            return "Failed: " + (quoted ?? "unknown error")
        case (.compare, _), (.preview, _):
            return (outcome == .ok ? "Read a temporary copy" : "Temporary copy incomplete")
                + (repositoryBytes.map { " (\(Format.bytes($0)))" } ?? "")
        case (.restore, _):
            let items = count.map { "\($0) item\($0 == 1 ? "" : "s")" } ?? "files"
            let snapshot = detail.range(of: "from ").map { (isLocalRestore ? " from local snapshot " : " from ") + detail[$0.upperBound...].prefix(8) } ?? ""
            let size = repositoryBytes.map { " (\(Format.bytes($0)))" } ?? ""
            switch outcome {
            case .ok: return "Restored \(items)\(size)\(snapshot)" + destinationText
            case .warn: return "Restored \(items)\(size)\(snapshot), " + (quoted ?? "with problems") + destinationText
            default: return "Restore of \(items)\(snapshot) failed: " + (quoted ?? "unknown error")
            }
        default:
            return detail
        }
    }

    /// A backup whose only unread files were deleted or moved while restic read them (a download
    /// finishing, an app saving). restic-data-backup logs these as OK with a "vanished while being
    /// read" note; a WARN line counts too when its note says so, or its one unreadable file was
    /// "no such file or directory". They are shown as warnings (see shownOutcome), not as
    /// permission problems.
    var onlyVanishedFiles: Bool {
        guard kind == .backup, outcome == .ok || outcome == .warn, let note = quoted?.lowercased() else { return false }
        guard let reason = note.range(of: "unreadable: ") else {
            return note.contains("vanished while being read") && !note.contains("unreadable")
        }
        return count == 1 && note[reason.upperBound...].contains("no such file or directory")
    }

    /// The outcome health and lists show: a backup that lost files mid-read is a warning, even
    /// when the script logged it OK. The snapshot holds what still existed, but a vanished file
    /// may be one that mattered, so it is worth a look.
    var shownOutcome: Outcome { onlyVanishedFiles ? .warn : outcome }

    /// The quoted reason at the end of FAIL and WARN lines, if any.
    private var quoted: String? {
        guard let open = detail.firstIndex(of: "\""), let close = detail.lastIndex(of: "\""), open < close else { return nil }
        return String(detail[detail.index(after: open)..<close])
    }

    /// "to ~/Downloads/2026-10-07_restore-c3b67e1c" on restore lines, up to the next double space.
    private var destinationText: String {
        guard let start = detail.range(of: " to ") else { return "" }
        let rest = detail[start.upperBound...]
        return " to " + (rest.range(of: "  ").map { rest[..<$0.lowerBound] } ?? rest)
    }

    private var exitCode: String? { detail.hasPrefix("exit ") ? detail.split(separator: " ").dropFirst().first.map(String.init) : nil }

    private var uploadText: String {
        guard let uploadedBytes else { return "upload size unknown" }
        if roundedToMB { return uploadedBytes == 0 ? "under 1 MB uploaded" : "about \(Format.bytes(uploadedBytes)) uploaded" }
        return uploadedBytes == 0 ? "nothing to upload" : Format.bytes(uploadedBytes) + " uploaded"
    }

    /// Hidden from the Activity table by default: each START is shown through its result row.
    var isBookkeeping: Bool { outcome == .start || kind == .size }
}

/// restic reads either a random percentage, one numbered partition, or a byte budget.
enum CheckSubset: Equatable, Sendable {
    case percent(Double)
    case partition(Int64, of: Int64)
    case bytes(Int64)

    init?(_ text: String) {
        if let match = text.wholeMatch(of: /([0-9]+(?:\.[0-9]+)?)%/),
           let percent = Double(match.1), percent > 0, percent <= 100 {
            self = .percent(percent)
        } else if let match = text.wholeMatch(of: /([0-9]+)\/([0-9]+)/),
                  let part = Int64(match.1), let count = Int64(match.2), part > 0, part <= count {
            self = .partition(part, of: count)
        } else if let match = text.uppercased().wholeMatch(of: /([0-9]+)([BKMGT]?)/),
                  let count = Int64(match.1), count > 0 {
            let units: [Substring: Int64] = ["": 1, "B": 1, "K": 1 << 10, "M": 1 << 20, "G": 1 << 30, "T": 1 << 40]
            guard let scale = units[match.2] else { return nil }
            let (bytes, overflow) = count.multipliedReportingOverflow(by: scale)
            self = .bytes(overflow ? .max : bytes)
        } else { return nil }
    }
}
