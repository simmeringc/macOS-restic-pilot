import AppKit
import Observation

@MainActor @Observable
final class FinderService: NSObject {
    static let shared = FinderService()
    var requestedPath: String?

    /// Clean components lexically. A deleted path may no longer exist, and
    /// resolving arbitrary symlinks here could select a different snapshot item.
    nonisolated static func normalizedPath(_ path: String) -> String? {
        guard path.hasPrefix("/"), !path.utf8.contains(0) else { return nil }
        return "/" + ExcludeRules.split(Restic.normalizePath(path)).dropFirst().joined(separator: "/")
    }

    nonisolated static func parseHistoryURL(_ url: URL) -> String? {
        guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.scheme == "backup-monitor", parts.host == "history",
              parts.user == nil, parts.password == nil, parts.port == nil,
              parts.path.isEmpty || parts.path == "/",
              let paths = parts.queryItems?.filter({ $0.name == "path" }), paths.count == 1,
              let path = paths.first?.value else { return nil }
        return normalizedPath(path)
    }

    static func path(from pasteboard: NSPasteboard) -> String? {
        if let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] {
            for url in urls where url.isFileURL {
                if let path = normalizedPath(url.path(percentEncoded: false)) { return path }
            }
        }
        if let value = pasteboard.string(forType: .fileURL), let url = URL(string: value), url.isFileURL {
            return normalizedPath(url.path(percentEncoded: false))
        }
        let filenames = pasteboard.propertyList(forType: .init("NSFilenamesPboardType")) as? [String]
        return filenames?.lazy.compactMap(normalizedPath).first
    }

    @objc func showBackupHistory(_ pboard: NSPasteboard, userData: String?,
                                 error: AutoreleasingUnsafeMutablePointer<NSString?>) {
        guard let path = Self.path(from: pboard) else {
            error.pointee = "Select a file or folder in Finder."
            return
        }
        openHistory(forPath: path)
    }

    func openHistory(forPath path: String) {
        guard let path = Self.normalizedPath(path) else { return }
        requestedPath = path
        NotificationCenter.default.post(name: .openMainWindow, object: nil)
    }
}
