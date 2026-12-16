import AppKit
import SwiftUI
import UniformTypeIdentifiers

extension Snapshot {
    /// A nil selection follows the latest. An explicit choice must still exist.
    static func resolve(_ id: ID?, in snapshots: [Snapshot]) -> Snapshot? {
        guard let id else { return snapshots.first }
        return snapshots.first { $0.id == id }
    }
}

struct DirectoryHistory {
    private(set) var current: String
    private var back: [String] = []
    private var forward: [String] = []
    var canGoBack: Bool { !back.isEmpty }
    var canGoForward: Bool { !forward.isEmpty }

    init(_ directory: String) { current = directory }

    mutating func open(_ directory: String) {
        guard directory != current else { return }
        back.append(current)
        current = directory
        forward.removeAll()
    }

    mutating func goBack() {
        guard let previous = back.popLast() else { return }
        forward.append(current)
        current = previous
    }

    mutating func goForward() {
        guard let next = forward.popLast() else { return }
        back.append(current)
        current = next
    }
}

private func copyPaths(_ paths: [String]) {
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(paths.joined(separator: "\n"), forType: .string)
}

@MainActor
final class FileIconCache {
    static let shared = FileIconCache()

    enum Key: Hashable {
        case folder
        case file(String)

        init(_ node: SnapshotNode) {
            self = node.isDirectory ? .folder : .file((node.name as NSString).pathExtension.lowercased())
        }
    }

    private var icons: [Key: NSImage] = [:]

    func icon(for node: SnapshotNode) -> NSImage {
        let key = Key(node)
        if let icon = icons[key] { return icon }
        let type: UTType = switch key {
        case .folder: .folder
        case .file(let ext): UTType(filenameExtension: ext) ?? .data
        }
        let icon = NSWorkspace.shared.icon(for: type)
        if icons.count >= 256, let evicted = icons.keys.first { icons.removeValue(forKey: evicted) }
        icons[key] = icon
        return icon
    }
}

/// Browse any snapshot like a folder and restore files or folders into a new folder.
struct RestoreView: View {
    /// Where the browser opens; the screenshot renderer sets it.
    struct Start { var directory: String; var selection: SnapshotNode.ID? }

    @Environment(BackupModel.self) private var model
    @Environment(\.restoreStart) private var start
    @State private var snapshotID: Snapshot.ID?
    @State private var history = DirectoryHistory(RestoreView.home)
    private let queue = RestoreQueue.shared
    @State private var showingQueue = false
    @State private var showingRecent = false
    @State private var initialized = false
    private var directory: String { history.current }
    private struct Source: Equatable {
        let scope: String
        let archive: LocalArchive?
        let host: String
    }
    private struct Location: Equatable {
        let source: Source
        let id: String?
        let directory: String
    }
    private var source: Source { Source(scope: model.restoreScope, archive: model.archive, host: model.host) }
    private var locationKey: Location { Location(source: source, id: snapshot?.id, directory: directory) }
    @State private var loadedKey: Location?
    private var nodes: [SnapshotNode] { loadedKey == locationKey ? listingNodes : [] }
    @State private var listingNodes: [SnapshotNode] = []
    @State private var cachedRows: [SnapshotNode] = []
    @State private var exists = true
    @State private var loading = false
    @State private var error: String?
    @State private var selection = Set<SnapshotNode.ID>()
    @State private var search = ""
    @State private var finding = false
    @State private var pendingPath: String?
    @State private var sortOrder = [KeyPathComparator(\SnapshotNode.name, comparator: .localizedStandard)]

    static let home = (Paths.home.path(percentEncoded: false) as NSString).standardizingPath

    private var root: String { snapshot?.browserRoot(home: Self.home) ?? Self.home }
    private var snapshot: Snapshot? { Snapshot.resolve(snapshotID, in: model.snapshots) }

    private func updateRows() {
        cachedRows = Self.sortedRows(nodes: nodes, search: search, sortOrder: sortOrder)
    }

    // A new location must hide the previous rows immediately, even before load() starts.
    private var rows: [SnapshotNode] { loadedKey == locationKey ? cachedRows : [] }

    /// Folders first, then the chosen sort; filtered by the search field.
    nonisolated static func sortedRows(nodes: [SnapshotNode], search: String,
                                       sortOrder: [KeyPathComparator<SnapshotNode>]) -> [SnapshotNode] {
        let filtered = search.isEmpty ? nodes : nodes.filter { $0.name.localizedCaseInsensitiveContains(search) }
        let sorted = filtered.sorted(using: sortOrder)
        return sorted.filter(\.isDirectory) + sorted.filter { !$0.isDirectory }
    }

    private var selectedNodes: [SnapshotNode] { selection.isEmpty ? [] : nodes.filter { selection.contains($0.id) } }

    private var browser: some View {
        VStack(spacing: 0) {
            // Match the native 24-point row estimate (16 points plus cell insets).
            // Fractional text heights otherwise shift the scroll range as rows appear.
            Table(rows, selection: $selection, sortOrder: $sortOrder) {
                TableColumn("Name", value: \.name, comparator: .localizedStandard) { node in
                    Label {
                        Text(node.name)
                    } icon: {
                        Image(nsImage: FileIconCache.shared.icon(for: node)).resizable().frame(width: 16, height: 16)
                    }
                    .frame(height: 16)
                }
                .width(min: 160)
                TableColumn("Size", value: \.sortSize) { node in
                    Text(node.isDirectory ? "—" : Format.bytes(node.size)).monospacedDigit().foregroundStyle(.secondary)
                        .frame(height: 16)
                }
                .width(min: 60, ideal: 70, max: 90)
                TableColumn("Modified", value: \.mtime) { node in
                    Text(node.mtime.formatted(.dateTime.year().month(.abbreviated).day().hour().minute()))
                        .monospacedDigit().foregroundStyle(.secondary)
                        .frame(height: 16)
                }
                .width(min: 150, ideal: 160, max: 190)
            }
            .contextMenu(forSelectionType: SnapshotNode.ID.self) { ids in
                if !ids.isEmpty {
                    Button("Restore…") { beginRestore(ids) }
                    Button("Add to Restore Queue") { enqueue(nodes.filter { ids.contains($0.id) }) }
                    Button("Copy Path") { copyPaths(ids.sorted()) }
                }
            } primaryAction: { ids in
                if ids.count == 1, let node = nodes.first(where: { $0.id == ids.first }), node.isDirectory {
                    open(node.path)
                }
            }
            .overlay { overlay }
            Divider()
            PathBar(directory: directory, home: root, open: open)
                .background(.bar)
        }
    }

    @ViewBuilder private var inspector: some View {
        if let snapshot {
            RestoreInspector(snapshot: snapshot, isLatest: snapshot.id == model.snapshots.first?.id,
                             directory: directory, items: selectedNodes, enqueue: enqueue, showVersion: { source, path in
                                 snapshotID = source.id
                                 reveal(path, source: source)
                             }) { items, source, measured in
                model.restoreJob = RestoreJob(snapshot: source, directory: directory, items: items, measured: measured)
            }
        } else {
            Color.clear
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            recoveryBar
            Divider()
            // Span both panes with the bar, keeping the inspector independently resizable.
            HSplitView {
                browser.frame(minWidth: 240).layoutPriority(1)
                inspector.frame(minWidth: 280, idealWidth: 320, maxWidth: 420)
            }
            .frame(minWidth: 521, maxWidth: .infinity)
        }
        .onChange(of: search) { updateRows() }
        .onChange(of: sortOrder) { updateRows() }
        .searchable(text: $search, placement: .toolbar, prompt: "Filter this folder")
        .toolbar {
            ToolbarItemGroup(placement: .navigation) {
                Button {
                    search = ""; pendingPath = nil; history.goBack()
                } label: { Label("Back", systemImage: "chevron.left") }
                    .keyboardShortcut("[").disabled(!history.canGoBack || snapshot == nil).help("Back (⌘[)")
                Button {
                    search = ""; pendingPath = nil; history.goForward()
                } label: { Label("Forward", systemImage: "chevron.right") }
                    .keyboardShortcut("]").disabled(!history.canGoForward || snapshot == nil).help("Forward (⌘])")
                Button {
                    open((directory as NSString).deletingLastPathComponent)
                } label: {
                    Label("Enclosing Folder", systemImage: "chevron.up")
                }
                .keyboardShortcut(.upArrow, modifiers: .command)
                .disabled(snapshot == nil || directory == root || directory == "/")
                .help("Enclosing folder (⌘↑)")
            }
            ToolbarItem { HostPicker().environment(\.showsArchivePicker, false) }
            ToolbarItem { SnapshotMenu(selection: $snapshotID) }
        }
        .sheet(isPresented: $showingQueue) { RestoreQueueSheet(queue: queue) }
        .sheet(isPresented: $finding) {
            if let snapshot {
                SnapshotSearch(current: snapshot, snapshots: model.snapshots) { source, path in
                    snapshotID = source.id
                    reveal(path, source: source)
                }.id(model.snapshots.map(\.id))
            }
        }
        .sheet(item: Binding(get: { model.restoreJob }, set: { model.restoreJob = $0 })) { job in RestoreSheet(job: job) }
        .task(id: initialized ? locationKey : nil) {
            if initialized { await load() }
        }
        .onAppear {
            if !initialized {
                initialized = true
                history = DirectoryHistory(start?.directory ?? root)
            }
            consumeRequest()
        }
        .onChange(of: source) {
            snapshotID = nil
            finding = false
            search = ""
            pendingPath = nil
            history = DirectoryHistory(root)
            consumeRequest()
        }
        .onChange(of: model.revealPath) { consumeRequest() }
        .onChange(of: model.requestedSnapshotID) { consumeRequest() }
        .onChange(of: root) { old, new in
            if snapshot != nil && directory == old && pendingPath == nil { history = DirectoryHistory(new) }
        }
        .navigationTitle("Restore")
        .navigationSubtitle((model.archive.map { $0.folder.lastPathComponent + " · " } ?? "") + (snapshot.map { $0.id == model.snapshots.first?.id ? "Latest snapshot · \($0.shortID)"
                                                                             : "Snapshot from \(Format.relative($0.time).lowercased()) · \($0.shortID)" } ?? ""))
    }

    private var recoveryBar: some View {
        let count = queue.pendingCount
        return GeometryReader { proxy in
            let compact = proxy.size.width < 650
            HStack(spacing: compact ? 3 : 6) {
                Button { finding = true } label: { Label("Find in Snapshots", systemImage: "magnifyingglass") }
                    .disabled(snapshot == nil).help("Find files, including deleted items")
                LocalIndexButton()
                Button { showingRecent.toggle() } label: { Label("Recent Restores", systemImage: "clock.badge.checkmark") }
                    .popover(isPresented: $showingRecent) { RecentRestoresView() }
                Button { showingQueue = true } label: {
                    Label(count > 0 ? "Restore Queue (\(count))" : "Restore Queue", systemImage: "tray.and.arrow.down")
                        .monospacedDigit()
                }
                .accessibilityLabel("Restore Queue, \(count) pending")
                Spacer(minLength: 8)
                ArchivePicker().layoutPriority(-1)
            }
            .labelStyle(.titleAndIcon)
            .buttonStyle(.bordered)
            .controlSize(compact ? .mini : .small)
            .lineLimit(1)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(height: 24)
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(.bar)
    }

    @ViewBuilder private var overlay: some View {
        if let snapshotID, snapshot == nil {
            ContentUnavailableView {
                Label("Snapshot unavailable", systemImage: "clock.badge.questionmark")
            } description: {
                Text("Snapshot \(String(snapshotID.prefix(8))) is no longer listed. It may have expired.")
            } actions: {
                Button("Switch to latest snapshot") { self.snapshotID = nil }
                    .disabled(model.snapshots.isEmpty)
            }
        } else if model.snapshots.isEmpty {
            RepositoryStatusOverlay(isEmpty: true)
        } else if loading && nodes.isEmpty {
            ProgressView("Reading the snapshot…")
        } else if let error {
            ContentUnavailableView("Couldn't read this folder", systemImage: "exclamationmark.icloud", description: Text(error))
        } else if !exists && !loading {
            ContentUnavailableView("Not in this snapshot", systemImage: "folder.badge.questionmark",
                                   description: Text("This snapshot has nothing at \((directory as NSString).abbreviatingWithTildeInPath). Pick another snapshot or go up a folder."))
        } else if nodes.isEmpty && !loading {
            ContentUnavailableView("Empty folder", systemImage: "folder",
                                   description: Text("This folder was empty when the snapshot was taken."))
        } else if rows.isEmpty {
            ContentUnavailableView.search(text: search)
        }
    }

    private func open(_ directory: String) {
        search = ""
        pendingPath = nil
        history.open(directory)
    }

    nonisolated static func revealTarget(for rawPath: String) -> (directory: String, selection: String?) {
        let path = Restic.normalizePath(rawPath)
        if path == "/" { return ("/", nil) }
        return ((path as NSString).deletingLastPathComponent, path)
    }

    private func reveal(_ rawPath: String, source: Snapshot) {
        let target = Self.revealTarget(for: rawPath)
        open(target.directory)
        if let selection = target.selection {
            if loadedKey == locationKey, loadedKey?.id == source.id { self.selection = [selection] }
            else { pendingPath = selection }
        }
    }

    private func load() async {
        guard let snapshot else { return }
        let key = locationKey
        loadedKey = nil
        cachedRows = []
        loading = true
        error = nil
        selection = []
        do {
            let listing = try await Restic.list(snapshot, directory: directory)
            guard !Task.isCancelled, key == locationKey else { return }
            loadedKey = key
            exists = listing.exists
            listingNodes = listing.children
            // Publish rows with their selection so the table can reveal the requested path.
            updateRows()
            defer { pendingPath = nil }
            if let id = pendingPath ?? start?.selection, nodes.contains(where: { $0.id == id }) { selection = [id] }
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled, key == locationKey else { return }
            listingNodes = []
            exists = true
            self.error = error.localizedDescription
        }
        loading = false
    }

    private func consumeRequest() {
        let path = model.revealPath
        guard path != nil || model.requestedSnapshotID != nil else { return }
        snapshotID = model.requestedSnapshotID
        model.requestedSnapshotID = nil
        model.revealPath = nil
        finding = false
        showingQueue = false
        search = ""
        selection = []
        pendingPath = nil
        if let path {
            let target = Self.revealTarget(for: path)
            history.open(target.directory)
            if let id = target.selection, loadedKey == locationKey { selection = [id] }
            else { pendingPath = target.selection }
        } else {
            history = DirectoryHistory(root)
        }
    }

    private func enqueue(_ items: [SnapshotNode]) {
        guard let snapshot, !items.isEmpty else { return }
        let scope = model.restoreScope
        let originDirectory = directory
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.directoryURL = Paths.home.appending(path: "Downloads")
        panel.prompt = "Add to Restore Queue"
        panel.message = "Each item will restore into a separate new folder here."
            + (snapshot.source == nil ? "" : " The queue retains the local archive and password file paths until you remove the item.")
        guard panel.runModal() == .OK, let parent = panel.url else { return }
        queue.enqueue(scope: scope, snapshot: snapshot, directory: originDirectory, items: items, parent: parent)
        showingQueue = true
    }

    private func beginRestore(_ ids: Set<SnapshotNode.ID>) {
        let items = nodes.filter { ids.contains($0.id) }
        guard let snapshot, !items.isEmpty else { return }
        model.restoreJob = RestoreJob(snapshot: snapshot, directory: directory, items: items)
    }
}

extension EnvironmentValues {
    @Entry var restoreStart: RestoreView.Start?
}

/// Home › data › config-mirror, each part clickable, at the bottom of the browser as in
/// Finder. Deep paths keep Home and the last three folders.
private struct PathBar: View {
    let directory: String
    let home: String
    let open: (String) -> Void

    private var parts: [(name: String, path: String)] {
        var result = [(name: home == "/" ? "Root" : "Home", path: home)]
        guard directory.hasPrefix(home == "/" ? "/" : home + "/") else { return result }
        var path = home == "/" ? "" : home
        for component in directory.dropFirst(home == "/" ? 1 : home.count + 1).split(separator: "/") {
            path += "/" + component
            result.append((String(component), path))
        }
        return result
    }

    /// nil marks the collapsed middle.
    private var shown: [(name: String, path: String)?] {
        parts.count <= 5 ? parts : [parts[0], nil] + parts.suffix(3)
    }

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "house").foregroundStyle(.secondary).font(.caption)
            ForEach(Array(shown.enumerated()), id: \.offset) { index, part in
                if index > 0 { Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.tertiary) }
                if let part {
                    Button(part.name) { open(part.path) }
                        .buttonStyle(.plain)
                        .lineLimit(1)
                        .foregroundStyle(part.path == directory ? .primary : .secondary)
                        .fontWeight(part.path == directory ? .semibold : .regular)
                        .help((part.path as NSString).abbreviatingWithTildeInPath)
                } else {
                    Text("…").foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 0)
        }
        .font(.callout)
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
    }
}

private struct RecentRestoresView: View {
    @Environment(BackupModel.self) private var model

    var body: some View {
        let entries = RecentRestore.entries(runs: model.runs, session: model.recentRestores, scope: model.restoreScope)
        VStack(alignment: .leading, spacing: 8) {
            Text("Recent Restores").font(.headline)
            if entries.isEmpty {
                Text("No restores recorded yet.").foregroundStyle(.secondary)
            } else {
                List(entries) { entry in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(entry.summary).lineLimit(2).help(entry.summary)
                        HStack {
                            Text(entry.date.formatted(date: .abbreviated, time: .shortened)).foregroundStyle(.secondary)
                            Spacer()
                            if let folder = entry.destination {
                                Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([folder]) }
                                    .disabled(!entry.available).help(folder.path)
                            }
                        }.font(.caption)
                    }
                }.frame(height: 280)
            }
        }.padding().frame(width: 400, alignment: .leading)
    }
}

/// Picks the snapshot to browse. Today's snapshots are listed directly, the last week by day and
/// older ones by month, so the menu stays short with hundreds of snapshots.
private struct SnapshotMenu: View {
    @Environment(BackupModel.self) private var model
    @Binding var selection: Snapshot.ID?

    private var current: Snapshot? { Snapshot.resolve(selection, in: model.snapshots) }

    private struct Group: Identifiable { let title: String; let snapshots: [Snapshot]; var id: String { title } }

    private var groups: (today: [Snapshot], days: [Group], months: [Group]) {
        let calendar = Calendar.current
        let weekAgo = calendar.date(byAdding: .day, value: -7, to: calendar.startOfDay(for: .now)) ?? .now
        let sorted = model.snapshots.sorted { $0.time > $1.time }
        let today = sorted.filter { calendar.isDateInToday($0.time) }
        let recent = sorted.filter { !calendar.isDateInToday($0.time) && $0.time >= weekAgo }
        let older = sorted.filter { $0.time < weekAgo }
        let days = Dictionary(grouping: recent) { calendar.startOfDay(for: $0.time) }
            .sorted { $0.key > $1.key }
            .map { Group(title: calendar.isDateInYesterday($0.key) ? "Yesterday" : $0.key.formatted(.dateTime.weekday(.wide).month(.abbreviated).day()),
                         snapshots: $0.value) }
        let months = Dictionary(grouping: older) { calendar.dateInterval(of: .month, for: $0.time)?.start ?? $0.time }
            .sorted { $0.key > $1.key }
            .map { Group(title: $0.key.formatted(.dateTime.month(.wide).year()), snapshots: $0.value) }
        return (today, days, months)
    }

    var body: some View {
        let groups = groups
        Menu {
            if let current, let index = model.snapshots.firstIndex(of: current) {
                Button("Previous snapshot") { selection = model.snapshots.dropFirst(index + 1).first?.id }.disabled(index + 1 >= model.snapshots.count)
                Button("Next snapshot") { selection = model.snapshots.prefix(index).last?.id }.disabled(index == 0)
                Divider()
            }
            if !groups.today.isEmpty {
                Section("Today") {
                    ForEach(groups.today) { item($0, label: $0.time.formatted(date: .omitted, time: .shortened)) }
                }
            }
            ForEach(groups.days) { day in
                Menu(day.title) {
                    ForEach(day.snapshots) { item($0, label: $0.time.formatted(date: .omitted, time: .shortened)) }
                }
            }
            ForEach(groups.months) { month in
                Menu(month.title) {
                    ForEach(month.snapshots) { item($0, label: $0.time.formatted(.dateTime.month(.abbreviated).day().hour().minute())) }
                }
            }
        } label: {
            Label(current.map { $0.time.formatted(.dateTime.month(.abbreviated).day().hour().minute()) } ?? "Snapshot",
                  systemImage: "calendar")
                .labelStyle(.titleAndIcon)
        }
        .help("Choose the snapshot to browse")
        .disabled(model.snapshots.isEmpty)
    }

    private func item(_ snapshot: Snapshot, label: String) -> some View {
        Button {
            selection = snapshot.id
        } label: {
            if snapshot.id == current?.id { Label(label, systemImage: "checkmark") } else { Text(label) }
        }
    }
}

/// The slide-out: the snapshot when nothing is selected, otherwise the selection, its size and, for
/// a single file, its versions. The one Restore button sits pinned at the bottom.
private struct RestoreInspector: View {
    @Environment(BackupModel.self) private var model
    let snapshot: Snapshot
    let isLatest: Bool
    let directory: String
    let items: [SnapshotNode]
    let enqueue: ([SnapshotNode]) -> Void
    let showVersion: (Snapshot, String) -> Void
    /// Restore these items from this snapshot; the size is passed on when already measured.
    let restore: ([SnapshotNode], Snapshot, (files: Int, bytes: Int64)?) -> Void

    @State private var size: (files: Int, bytes: Int64)?
    @State private var measureError: String?
    @State private var versions: [FileVersion] = []
    @State private var failed = 0
    @State private var checked = 0
    @State private var searching = false
    @State private var searched = false
    @State private var versionKey: SelectionKey?
    @State private var measuredKey: SelectionKey?
    @State private var searchTask: Task<Void, Never>?

    private struct SelectionKey: Hashable {
        let scope: String
        let source: LocalArchive?
        let host: String
        let paths: [String]
        var snapshotID: String?
    }

    private var key: SelectionKey {
        SelectionKey(scope: model.restoreScope, source: snapshot.source, host: snapshot.hostname, paths: items.map(\.id))
    }
    private var measurementKey: SelectionKey {
        var selection = key
        selection.snapshotID = snapshot.id
        return selection
    }
    private var single: SnapshotNode? { items.count == 1 ? items[0] : nil }

    var body: some View {
        List {
            if items.isEmpty {
                snapshotSection
            } else if let node = single {
                itemSection(node)
                if node.type == "file" {
                    FileActions(snapshot: snapshot, node: node).id(measurementKey)
                    versionsSection(node)
                }
            } else {
                selectionSection
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if !items.isEmpty { actionBar }
        }
        .task(id: measurementKey) {
            // While jumping between copies of the same path the table is briefly empty.
            if !searched || (!items.isEmpty && versionKey != key) { clearSearch() }
            await measure()
        }
        .onChange(of: model.snapshots.map(\.id)) { clearSearch() }
        .onDisappear { searchTask?.cancel() }
    }

    // MARK: Sections

    @ViewBuilder private var snapshotSection: some View {
        Section {
            LabeledContent("Taken", value: snapshot.time.formatted(date: .abbreviated, time: .shortened))
            LabeledContent("Folders", value: "\(snapshot.paths.count)")
            if let summary = snapshot.summary {
                LabeledContent("Files", value: summary.totalFilesProcessed.formatted())
                LabeledContent("Size of files", value: Format.bytes(summary.totalBytesProcessed))
            }
        } header: {
            Text(isLatest ? "Latest snapshot · \(snapshot.shortID)" : "Snapshot \(snapshot.shortID)")
        }
        Section {
            Label("Select files or folders to restore them.", systemImage: "cursorarrow.click")
            Label("Double-click a folder to open it.", systemImage: "folder")
            Label("Pick an older snapshot from the toolbar to go back in time.", systemImage: "arrow.uturn.backward")
        } header: {
            Text("How to restore")
        }
        .font(.callout)
        .foregroundStyle(.secondary)
    }

    private func itemSection(_ node: SnapshotNode) -> some View {
        Section {
            LabeledContent("Kind", value: node.isDirectory ? "Folder" : "File")
            LabeledContent("Size") { sizeText }
            LabeledContent("Modified", value: node.mtime.formatted(date: .abbreviated, time: .shortened))
            Button("Copy Path") { copyPaths([node.path]) }
            LabeledContent("Location") {
                Text(location(of: node)).lineLimit(2).truncationMode(.head).textSelection(.enabled)
            }
        } header: {
            Label {
                Text(node.name).lineLimit(2)
            } icon: {
                Image(systemName: node.isDirectory ? "folder.fill" : "doc.fill").foregroundStyle(.secondary)
            }
        }
    }

    private var selectionSection: some View {
        Section {
            LabeledContent("Size") { sizeText }
            Button("Copy Path") { copyPaths(items.map(\.path)) }
            ForEach(items.prefix(8)) { node in
                Label(node.name, systemImage: node.isDirectory ? "folder" : "doc").lineLimit(1)
            }
            if items.count > 8 {
                Text("and \(items.count - 8) more").foregroundStyle(.secondary)
            }
        } header: {
            Text("\(items.count) items selected")
        }
    }

    private func versionsSection(_ node: SnapshotNode) -> some View {
        Section {
            if !searched && !searching {
                Button("Find Versions") { searchTask = Task { await search(node) } }
                Text("Checks all \(model.snapshots.count) snapshots for this exact path.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Text("Grouped by modified time and size. Files with identical metadata may still differ.")
                .font(.caption).foregroundStyle(.secondary)
            if searching {
                HStack {
                    Button("Stop", action: clearSearch)
                    ProgressView(value: Double(checked), total: Double(max(model.snapshots.count, 1)))
                    Text("\(checked) of \(model.snapshots.count)").font(.caption).monospacedDigit().foregroundStyle(.secondary)
                }
            }
            if let index = versions.firstIndex(where: { $0.snapshots.contains(snapshot) }) {
                HStack {
                    Button {
                        if let older = versions.dropFirst(index + 1).first { showVersion(older.newest, node.path) }
                    } label: { Label("Older", systemImage: "chevron.left") }.disabled(index + 1 >= versions.count)
                    Button {
                        if let newer = versions.prefix(index).last { showVersion(newer.newest, node.path) }
                    } label: { Label("Newer", systemImage: "chevron.right") }.disabled(index == 0)
                }.disabled(searching)
            }
            ForEach(versions) { version in
                VersionRow(version: version, currentID: snapshot.id, jump: { showVersion($0, node.path) }) {
                    // That version's size and date, not the one shown in the browser.
                    let item = SnapshotNode(name: node.name, type: node.type, path: node.path, size: version.size, mtime: version.modified)
                    restore([item], version.newest, (1, version.size))
                }
            }
            if searched && failed > 0 { Text("Incomplete search. \(failed) snapshots could not be read.").foregroundStyle(.orange) }
            if searched && versions.isEmpty && failed == 0 {
                Text("No versions found.").foregroundStyle(.secondary)
            }
        } header: {
            Text(versions.isEmpty ? "Versions" : "\(versions.count) version\(versions.count == 1 ? "" : "s")")
        }
    }

    // MARK: Action bar

    private var actionBar: some View {
        VStack(alignment: .leading, spacing: 8) {
            Divider()
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Image(systemName: "folder").foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Downloads/\(destinationName)").font(.callout).lineLimit(1).truncationMode(.middle)
                    Text("A new folder, so nothing on this Mac is overwritten.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 14)
            .padding(.top, 4)
            Button {
                restore(items, snapshot, measuredKey == measurementKey ? size : nil)
            } label: {
                Text(single.map { "Restore “\($0.name)”…" } ?? "Restore \(items.count) Items…")
                    .lineLimit(1).truncationMode(.middle)
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .keyboardShortcut("r")
            .help("Restore (⌘R)")
            .padding(.horizontal, 14)
            Button { enqueue(items) } label: {
                Label("Add to Restore Queue", systemImage: "text.badge.plus").frame(maxWidth: .infinity)
            }
            .padding(.horizontal, 14)
            .padding(.bottom, 14)
        }
        .background(.bar)
    }

    private var destinationName: String {
        RestoreJob.defaultDestination(for: snapshot, in: Paths.home.appending(path: "Downloads")).lastPathComponent
    }

    // MARK: Size

    @ViewBuilder private var sizeText: some View {
        if let size, measuredKey == measurementKey {
            Text(items.allSatisfy { !$0.isDirectory } && items.count == 1
                 ? Format.bytes(size.bytes)
                 : "\(Format.bytes(size.bytes)) in \(size.files.formatted()) file\(size.files == 1 ? "" : "s")")
                .monospacedDigit()
        } else if let measureError {
            Text(measureError).foregroundStyle(.red).font(.caption)
        } else {
            HStack(spacing: 6) { ProgressView().controlSize(.small); Text("Measuring…").foregroundStyle(.secondary) }
        }
    }

    /// Files add their own size; folders are counted from the snapshot listing (local cache).
    private func measure() async {
        size = nil
        measureError = nil
        guard !items.isEmpty else { return }
        var files = 0
        var bytes: Int64 = 0
        for item in items {
            if item.isDirectory {
                do {
                    let result = try await FolderMeasurements.shared.measure(snapshot, path: item.path, scope: model.restoreScope)
                    files += result.files
                    bytes += result.bytes
                } catch {
                    if !Task.isCancelled { measureError = "Couldn't measure: \(error.localizedDescription)" }
                    return
                }
            } else {
                files += 1
                bytes += item.size ?? 0
            }
            if Task.isCancelled { return }
        }
        size = (files, bytes)
        measuredKey = measurementKey
    }

    private func clearSearch() {
        searchTask?.cancel()
        versions = []
        failed = 0
        checked = 0
        searching = false
        searched = false
        versionKey = nil
    }

    private func search(_ node: SnapshotNode) async {
        searching = true
        await VersionSearch.run(path: node.path, in: model.snapshots) { count, failures, found in
            guard !Task.isCancelled else { return }
            failed = failures
            checked = count
            versions = found
        }
        guard !Task.isCancelled else { return }
        searching = false
        versionKey = key
        searched = true
    }

    private func location(of node: SnapshotNode) -> String {
        let parent = (node.path as NSString).deletingLastPathComponent
        return parent == RestoreView.home ? "Home" : (parent as NSString).abbreviatingWithTildeInPath
    }
}

private struct VersionRow: View {
    let version: FileVersion
    let currentID: Snapshot.ID
    let jump: (Snapshot) -> Void
    let restore: () -> Void

    private var span: String {
        let oldest = version.oldest.time, newest = version.newest.time
        let count = version.snapshots.count
        if count == 1 { return "In 1 snapshot, \(newest.formatted(date: .abbreviated, time: .shortened))" }
        return "In \(count) snapshots, \(oldest.formatted(.dateTime.month(.abbreviated).day())) to \(newest.formatted(.dateTime.month(.abbreviated).day()))"
    }

    var body: some View {
        DisclosureGroup {
            ForEach(version.snapshots) { source in
                Button("\(Format.clock(source.time)) · \(source.shortID)") { jump(source) }
                    .buttonStyle(.link).disabled(source.id == currentID)
            }
        } label: {
            VStack(alignment: .leading, spacing: 3) {
                Text(version.modified.formatted(date: .abbreviated, time: .shortened)).monospacedDigit()
                Text("\(Format.bytes(version.size)) · \(span)").font(.caption).foregroundStyle(.secondary)
                HStack {
                    Button("Restore newest copy…", action: restore).controlSize(.small)
                    if version.snapshots.contains(where: { $0.id == currentID }) {
                        Text("Shown").font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
        }
    }
}

/// Confirms, runs and reports one restore.
struct RestoreSheet: View {
    @Environment(BackupModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let job: RestoreJob

    private var freeSpace: Int64? { job.freeSpace }
    private var tooBig: Bool { freeSpace.map { job.bytes > $0 } ?? false }
    private var remainingDownload: Int64 { B2Caps.remainingDownload(runs: model.runs, storedBytes: model.stats?.totalSize) }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 12) {
                Image(systemName: "arrow.down.doc").font(.largeTitle).foregroundStyle(.tint)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Restore \(job.title)").font(.headline).lineLimit(2)
                    Text("From " + (job.snapshot.source?.folder.lastPathComponent ?? Paths.config.destination) + " · snapshot \(job.snapshot.shortID), \(job.snapshot.time.formatted(date: .abbreviated, time: .shortened))")
                        .font(.callout).foregroundStyle(.secondary)
                }
            }
            if job.items.count > 1 {
                Text(job.items.prefix(4).map(\.name).joined(separator: ", ") + (job.items.count > 4 ? ", and \(job.items.count - 4) more" : ""))
                    .font(.callout).lineLimit(3)
            }
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 8) {
                GridRow {
                    Text("Size").foregroundStyle(.secondary)
                    sizeText
                }
                GridRow {
                    Text("Restore to").foregroundStyle(.secondary)
                    HStack {
                        Text((job.destination.path(percentEncoded: false) as NSString).abbreviatingWithTildeInPath)
                            .lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                        if job.phase == .measuring || job.phase == .ready {
                            Button("Change…", action: chooseFolder).controlSize(.small)
                        }
                    }
                }
            }
            .font(.callout)
            notices
            status
            Divider()
            buttons
        }
        .padding(20)
        .frame(width: 480)
        .task { if job.phase == .measuring { job.measure() } }
        .interactiveDismissDisabled(job.phase == .restoring)
    }

    @ViewBuilder private var sizeText: some View {
        let text = "\(Format.bytes(job.bytes)) in \(job.files.formatted()) file\(job.files == 1 ? "" : "s")"
        if job.phase == .measuring {
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text(job.files == 0 ? "Measuring…" : "Measuring… \(text) so far").monospacedDigit()
            }
        } else {
            Text(text).monospacedDigit()
        }
    }

    @ViewBuilder private var notices: some View {
        if job.phase == .ready || job.phase == .measuring {
            VStack(alignment: .leading, spacing: 6) {
                if let freeSpace { Text("Available at destination · " + Format.bytes(freeSpace)).foregroundStyle(.secondary) }
                if tooBig, let freeSpace {
                    Label("Not enough free space: this needs \(Format.bytes(job.bytes)) and the destination has \(Format.bytes(freeSpace)) free.",
                          systemImage: "xmark.octagon.fill").foregroundStyle(.red)
                } else if job.snapshot.source == nil && Paths.config.isBackblaze && job.bytes > remainingDownload {
                    Label("The selected files exceed the estimated \(Format.bytes(remainingDownload)) left under today’s B2 download cap. Actual downloads can differ from file size. Check the B2 console before restoring.",
                          systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                }
                Text("Files go into a new folder, so nothing on this Mac is overwritten. Original dates and permissions are kept.")
                    .foregroundStyle(.secondary)
            }
            .font(.caption)
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder private var status: some View {
        switch job.phase {
        case .restoring:
            let progress = job.progress
            VStack(alignment: .leading, spacing: 6) {
                ProgressView(value: progress?.percentDone ?? 0)
                Text("\(Int((progress?.percentDone ?? 0) * 100))% · \(Format.bytes(progress?.bytesRestored ?? 0)) of \(Format.bytes(progress?.totalBytes ?? job.bytes)) · \((progress?.filesRestored ?? 0).formatted()) of \((progress?.totalFiles ?? job.files).formatted()) files")
                    .font(.caption).monospacedDigit().foregroundStyle(.secondary)
            }
        case .finished:
            Label(job.errors.isEmpty ? "Restored \(Format.bytes(job.progress?.bytesRestored ?? job.bytes))."
                  : "Restore finished with \(job.errors.count) issue\(job.errors.count == 1 ? "" : "s").",
                  systemImage: job.errors.isEmpty ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                .foregroundStyle(job.errors.isEmpty ? .green : .orange)
            errorList
        case .stopped:
            Label("Stopped. restic creates each file at full size before filling it in, so files in the folder above may be incomplete. Delete the folder, or restore again.",
                  systemImage: "stop.circle.fill")
                .foregroundStyle(.orange)
                .fixedSize(horizontal: false, vertical: true)
        case .failed(let reason):
            Label(reason, systemImage: "xmark.octagon.fill").foregroundStyle(.red).textSelection(.enabled)
            errorList
            if job.reservedDestination && FileManager.default.fileExists(atPath: job.destination.path(percentEncoded: false)) {
                Text("Files already in the restore folder may be incomplete.").font(.caption).foregroundStyle(.secondary)
            }
        default:
            EmptyView()
        }
    }

    @ViewBuilder private var errorList: some View {
        if !job.errors.isEmpty {
            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(Array(job.errors.prefix(200).enumerated()), id: \.offset) { _, message in
                        Text(message).font(.caption.monospaced()).textSelection(.enabled)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 120)
        }
    }

    @ViewBuilder private var buttons: some View {
        HStack {
            switch job.phase {
            case .measuring, .ready:
                Spacer()
                Button("Cancel") { job.stop(); dismiss() }.keyboardShortcut(.cancelAction)
                Button("Restore") { job.start() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(job.phase != .ready || tooBig)
            case .restoring:
                Spacer()
                Button("Stop") { job.stop() }
            case .finished, .stopped:
                Button("Show in Finder") {
                    NSWorkspace.shared.activateFileViewerSelecting([job.destination])
                }
                .disabled(!job.reservedDestination || !FileManager.default.fileExists(atPath: job.destination.path(percentEncoded: false)))
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            case .failed:
                Button("Show in Finder") {
                    NSWorkspace.shared.activateFileViewerSelecting([job.destination])
                }
                .disabled(!job.reservedDestination || !FileManager.default.fileExists(atPath: job.destination.path(percentEncoded: false)))
                Spacer()
                Button("Close") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.prompt = "Restore Here"
        panel.message = "A new folder for this restore is created inside the folder you choose."
        panel.directoryURL = job.destination.deletingLastPathComponent()
        if panel.runModal() == .OK, let url = panel.url { job.chooseParent(url) }
    }
}

private struct RestoreQueueSheet: View {
    @Environment(\.dismiss) private var dismiss
    let queue: RestoreQueue

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Restore Queue").font(.headline)
                Spacer()
                if queue.running {
                    Button("Pause") { queue.pause() }
                } else {
                    Button(queue.entries.contains { $0.status == .paused } ? "Resume" : "Start") { queue.start() }
                        .buttonStyle(.borderedProminent)
                        .disabled(queue.pendingCount == 0 || queue.storageError != nil)
                }
            }
            Text("Items restore one at a time. Pausing removes the partial copy. Resume downloads that item again. Provider charges may apply.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if let error = queue.storageError {
                HStack {
                    Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.red)
                    Button("Reload") { queue.reload() }.disabled(queue.running)
                }
            }
            List(queue.entries) { entry in
                RestoreQueueRow(queue: queue, entry: entry)
            }
            .overlay {
                if queue.entries.isEmpty {
                    ContentUnavailableView("No queued restores", systemImage: "list.bullet.rectangle",
                                           description: Text("Select files or folders in Restore and choose Add to Restore Queue."))
                }
            }
            HStack {
                Button("Clear Completed") { queue.clearCompleted() }
                    .disabled(!queue.entries.contains { $0.status == .completed } || queue.storageError != nil)
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }.padding(20).frame(width: 580, height: 460)
    }
}

private struct RestoreQueueRow: View {
    let queue: RestoreQueue
    let entry: RestoreQueueEntry

    private var status: String {
        switch entry.status {
        case .queued: "Queued"
        case .restoring: entry.destination == nil ? "Preparing…" : "Restoring…"
        case .paused: "Paused"
        case .completed: "Completed"
        case .failed: "Failed"
        case .cancelled: "Cancelled"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Label(entry.item.name, systemImage: entry.item.type == "dir" ? "folder" : "doc")
                    .lineLimit(1).truncationMode(.middle).help(entry.item.path)
                Spacer()
                Text(status).foregroundStyle(.secondary)
                controls.controlSize(.small).disabled(queue.storageError != nil)
            }
            let path = (entry.destination ?? entry.destinationParent).path
            Text("\(entry.snapshot.hostname) · \(entry.snapshot.shortID) → \(path)")
                .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle).help(path)
            if entry.status.pending || entry.status == .completed {
                let fraction = Double(entry.bytesRestored) / Double(max(1, entry.totalBytes))
                ProgressView(value: entry.status == .completed ? 1 : max(0, min(fraction, 1)))
                    .accessibilityLabel("Restore progress")
            }
            if entry.status == .restoring || entry.status == .completed {
                Text("\(Format.bytes(entry.bytesRestored)) of \(Format.bytes(entry.totalBytes)) · \(entry.filesRestored) files")
                    .font(.caption).monospacedDigit().foregroundStyle(.secondary)
            }
            if case .failed(let reason) = entry.status {
                Text(reason).font(.caption).foregroundStyle(.red).textSelection(.enabled)
            }
        }.padding(.vertical, 5)
    }

    @ViewBuilder private var controls: some View {
        if entry.status == .completed, let folder = entry.destination {
            Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([folder]) }
        } else if entry.status == .cancelled && !entry.reservedByQueue {
            Button("Remove") { queue.remove(entry.id) }
        } else {
            if case .failed = entry.status { Button("Retry") { queue.retry(entry.id) } }
            Button("Cancel") { Task { await queue.cancel(entry.id) } }
        }
    }
}
