import SwiftUI

enum SidebarItem: String, CaseIterable, Identifiable {
    case overview = "Overview"
    case activity = "Activity"
    case snapshots = "Snapshots"
    case restore = "Restore"
    case storage = "Storage"
    case coverage = "Coverage"
    case schedule = "Schedule"
    case security = "Security"
    var id: String { rawValue }
    var symbol: String {
        switch self {
        case .overview: "gauge.with.dots.needle.67percent"
        case .activity: "list.bullet.rectangle"
        case .snapshots: "square.stack.3d.up"
        case .restore: "clock.arrow.circlepath"
        case .storage: "externaldrive.badge.icloud"
        case .coverage: "folder.badge.gearshape"
        case .schedule: "calendar.badge.clock"
        case .security: "lock.shield"
        }
    }
    /// File-name-safe name for snapshot images.
    var slug: String { rawValue.lowercased().replacingOccurrences(of: " & ", with: "-").replacingOccurrences(of: "'", with: "").replacingOccurrences(of: " ", with: "-") }
}

struct MainWindow: View {
    @Environment(BackupModel.self) private var model
    @State private var section: SidebarItem?
    @State private var showingHistory = false
    @State private var historyPath: String?
    @State private var historyDestination: HistoryDestination?
    @State private var restoreRequest = UUID()
    @State private var coverageFolders: Set<String> = ["home"]

    private let initialSnapshot: Snapshot.ID?

    init(initialSection: SidebarItem = .overview, initialSnapshot: Snapshot.ID? = nil) {
        _section = State(initialValue: initialSection)
        self.initialSnapshot = initialSnapshot
    }

    var body: some View {
        if model.setupActive {
            SetupWizard {
                model.setupActive = false
                section = .overview
            }
        } else {
            sections
        }
    }

    private func links(_ items: [SidebarItem]) -> some View {
        ForEach(items) { item in
            Label { Text(item.rawValue) } icon: {
                Image(systemName: item.symbol).foregroundStyle(section == item ? Color.primary : Color.accentColor)
            }.tag(item)
        }
    }

    private var sections: some View {
        NavigationSplitView {
            List(selection: $section) {
                Section("Monitor") { links([.overview, .activity, .storage]) }
                Section("Recovery") { links([.snapshots, .restore, .coverage]) }
                Section("System") { links([.schedule, .security]); SettingsLink {
                    Label { Text("Settings") } icon: { Image(systemName: "gear").foregroundStyle(Color.accentColor) }
                }.buttonStyle(.plain) }
            }
            .navigationSplitViewColumnWidth(min: 180, ideal: 200)
        } detail: {
            switch section ?? .overview {
            case .overview: OverviewView()
            case .activity: ActivityView()
            case .snapshots: SnapshotsView(initialSelection: initialSnapshot)
            case .restore: RestoreView().id(restoreRequest)
            case .storage: StorageView()
            case .coverage: CoverageView(initialExpanded: coverageFolders).id(coverageFolders)
            case .schedule: ScheduleView()
            case .security: SecurityView()
            }
        }
        .groupBoxStyle(CardGroupBoxStyle())
        .safeAreaInset(edge: .bottom) {
            if let message = model.startError {
                HStack {
                    Text(message)
                    Button("Schedule") { section = .schedule }
                    Button("Dismiss") { model.startError = nil }
                }.padding(8).frame(maxWidth: .infinity).background(.bar)
            }
        }
        .onChange(of: model.requestedSection, initial: true) { _, requested in
            if let requested { section = requested; model.requestedSection = nil }
        }
        .onChange(of: FinderService.shared.requestedPath, initial: true) { _, path in
            guard let path else { return }
            historyPath = path
            showingHistory = true
            FinderService.shared.requestedPath = nil
        }
        .sheet(isPresented: $showingHistory, onDismiss: followHistoryRequest) {
            BackupHistorySheet(path: $historyPath, scope: model.restoreScope) { destination in
                historyDestination = destination
                showingHistory = false
            }
            .id(model.restoreScope)
        }
        .toolbar {
            ToolbarItem {
                Button {
                    historyPath = nil
                    showingHistory = true
                } label: {
                    Label("Backup History", systemImage: "doc.text.magnifyingglass")
                }
                .help("Search backup history and manage the local index")
            }
            if section != .overview && section != .restore && section != .activity {
                ToolbarItem {
                    Button {
                        Task { await model.backUpNow() }
                    } label: {
                        Label(model.startingBackup ? "Starting…" : "Back Up Now", systemImage: "arrow.clockwise.circle")
                    }
                    .disabled(model.isBackingUp || model.startingBackup || model.recoveryRunning)
                    .help(model.isBackingUp ? "A backup is already running" : "Start a backup now")
                }
            }
        }
    }

    // Wait until the history sheet closes before presenting a Restore sheet.
    // RestoreView consumes its navigation request on first appearance.
    private func followHistoryRequest() {
        defer { historyDestination = nil }
        switch historyDestination {
        case .coverage(let path):
            let route = ExclusionMatches([ExcludeRules.highlightKey(path)]).route(home: Paths.home)
            coverageFolders = Set(route.dropLast()).union(["home"])
            model.requestedSection = .coverage
        case .restore(let scope, let snapshot, let node, let prepare):
            guard model.restoreScope == scope, Paths.config.scope == scope, model.restoreJob == nil else { return }
            model.usePrimary()
            model.requestedSnapshotID = snapshot.id
            model.revealPath = node.path
            restoreRequest = UUID()
            if prepare {
                model.restoreJob = RestoreJob(snapshot: snapshot, directory: (node.path as NSString).deletingLastPathComponent,
                                              items: [node], originScope: scope)
            }
            model.requestedSection = .restore
        case nil: break
        }
    }
}

private enum HistoryDestination {
    case coverage(String)
    case restore(String, Snapshot, SnapshotNode, prepare: Bool)
}

private struct BackupHistorySheet: View {
    @Environment(BackupModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @Binding var path: String?
    @State private var index: MetadataIndex
    let navigate: (HistoryDestination) -> Void

    @State private var query = ""
    @State private var deletedOnly = false
    @State private var matches: [MetadataIndex.Match] = []
    @State private var versions: [MetadataIndex.Version] = []
    @State private var status = MetadataIndex.Status()
    @State private var task: Task<Void, Never>?
    @State private var progress = ""
    @State private var problem: String?
    @State private var readError: String?
    @State private var confirmingPurge = false
    @State private var revision = 0
    @State private var reading = true
    @FocusState private var searching: Bool

    init(path: Binding<String?>, scope: String, navigate: @escaping (HistoryDestination) -> Void) {
        _path = path
        _index = State(initialValue: MetadataIndex(scope: scope))
        self.navigate = navigate
    }

    private struct Lookup: Equatable {
        let path: String?
        let query: String
        let deletedOnly: Bool
        let revision: Int
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Backup History & Local Index").font(.title2.bold())
                Spacer()
                Text(Paths.config.host).foregroundStyle(.secondary).lineLimit(1)
            }
            if let path { history(path) } else { search }
            if let message = readError ?? problem {
                Label(message, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange).lineLimit(2).help(message).textSelection(.enabled)
            }
            Divider()
            Text("This private cache stores file names, paths and metadata on this Mac. It can be rebuilt. Only the repository confirms what you can restore.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            controls
        }
        .padding(20)
        .frame(width: 720, height: 530)
        .task(id: Lookup(path: path, query: query, deletedOnly: deletedOnly, revision: revision)) {
            await lookup()
        }
        .onChange(of: path, initial: true) { searching = path == nil }
        .onDisappear { task?.cancel() }
        .interactiveDismissDisabled(task != nil)
    }

    private var search: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                TextField("Search indexed names and paths", text: $query)
                    .textFieldStyle(.roundedBorder).focused($searching)
                Toggle("Deleted Items", isOn: $deletedOnly)
            }
            List(matches) { match in
                Button {
                    path = match.path
                } label: {
                    HStack {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(match.path).lineLimit(1).truncationMode(.middle).help(match.path)
                            Text("\(match.count) \(match.count == 1 ? "snapshot" : "snapshots"), first seen \(Format.clock(match.firstSeen)), last seen \(Format.clock(match.lastSeen))")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        if match.deleted { deletedBadge }
                        Image(systemName: "chevron.right").foregroundStyle(.secondary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            .overlay { empty(matches.isEmpty, title: "No matching paths") }
            if matches.count == 100 {
                Text("Showing the first 100 matches. Narrow the search for more specific results.").font(.caption)
            }
        }
    }

    private var deletedBadge: some View {
        Label("Missing from latest indexed snapshot", systemImage: "trash")
            .foregroundStyle(.secondary).font(.caption)
    }

    private func history(_ path: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Button("Search Index", systemImage: "chevron.left") { self.path = nil }
                Text(path).font(.headline).lineLimit(1).truncationMode(.middle).help(path).textSelection(.enabled)
                Spacer()
                Button("Open in Coverage") { navigate(.coverage(path)) }.disabled(task != nil)
            }
            HistoryCoverage(path: path, snapshot: model.repoError == nil ? model.localSnapshot : nil)
            if versions.first?.deleted == true { deletedBadge }
            List(versions) { version in
                HStack {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("\(Format.clock(version.time))  (\(String(version.snapshotID.prefix(8))))")
                        Text("\(version.node.type), \(Format.bytes(version.node.size)), modified \(Format.clock(version.node.mtime))")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Reveal in Restore") { open(version, prepare: false) }
                    Button("Restore Version…") { open(version, prepare: true) }
                }
                .buttonStyle(.bordered).controlSize(.small)
                .disabled(task != nil || model.restoreJob != nil || model.recoveryRunning)
            }
            .overlay { empty(versions.isEmpty, title: "No indexed versions for this path") }
        }
    }

    @ViewBuilder private func empty(_ isEmpty: Bool, title: String) -> some View {
        if isEmpty && readError == nil && !reading {
            ContentUnavailableView(status.lastSynced == nil ? "No local index yet" : title,
                                   systemImage: "clock.badge.questionmark",
                                   description: Text("Choose Sync Index to read snapshots for this Mac."))
        }
    }

    private var controls: some View {
        VStack(alignment: .leading, spacing: 10) {
            if task != nil {
                HStack {
                    ProgressView().controlSize(.small)
                    Text(progress)
                }
            } else if let synced = status.lastSynced {
                Text("\(status.snapshots) snapshots, \(status.entries) entries, \(Format.bytes(status.bytes)) on disk. Last synced \(Format.clock(synced)).")
                    .monospacedDigit().lineLimit(1)
            }
            HStack {
                Button("Sync Index") { sync(rebuild: false) }
                    .disabled(task != nil || readError != nil)
                Button("Rebuild Index") { sync(rebuild: true) }.disabled(task != nil)
                Button("Purge Index…", role: .destructive) { confirmingPurge = true }
                    .disabled(task != nil || (status.bytes == 0 && readError == nil))
                    .confirmationDialog("Remove this Mac’s local index? Your backups will stay in the repository.",
                                        isPresented: $confirmingPurge, titleVisibility: .visible) {
                        Button("Purge Index", role: .destructive) {
                            perform("Removing local index…") { try await index.purge() }
                        }
                    }
                Spacer()
                if let task {
                    Button("Cancel") { task.cancel() }.keyboardShortcut(.cancelAction)
                } else {
                    Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
                }
            }
        }
    }

    private func lookup() async {
        reading = true
        defer { if !Task.isCancelled { reading = false } }
        versions = []
        matches = []
        do {
            if path == nil && !query.isEmpty { try await Task.sleep(for: .milliseconds(120)) }
            let current = try await index.status()
            if let path {
                let results = try await index.versions(forPath: path)
                try Task.checkCancellation()
                versions = results
            } else {
                let results = try await index.search(query, deletedOnly: deletedOnly)
                try Task.checkCancellation()
                matches = results
            }
            status = current
            readError = nil
        } catch {
            if !Task.isCancelled { readError = error.localizedDescription }
        }
    }

    private func perform(_ label: String, action: @escaping @MainActor () async throws -> Void) {
        guard task == nil else { return }
        progress = label
        problem = nil
        task = Task {
            defer { task = nil; revision += 1 }
            do {
                try Task.checkCancellation()
                try await action()
            } catch {
                problem = Task.isCancelled ? "Cancelled." : error.localizedDescription
            }
        }
    }

    private func sync(rebuild: Bool) {
        perform("Reading snapshots…") {
            let config = Paths.config
            guard config.found, config.scope == index.scope else { throw MetadataIndex.Failure.invalidScope }
            // Never prune from a stale inventory or from an open secondary archive.
            let snapshots = try await Restic.snapshots(expectedScope: index.scope).filter { $0.hostname == config.host }
            try Task.checkCancellation()
            let report: MetadataIndex.Progress = { done, total in
                await MainActor.run { progress = "Indexing snapshot \(done + 1) of \(total)…" }
            }
            if rebuild { try await index.rebuild(snapshots, progress: report) }
            else { try await index.sync(snapshots, progress: report) }
        }
    }

    private func open(_ version: MetadataIndex.Version, prepare: Bool) {
        let selectedPath = path
        perform("Checking the repository…") {
            if model.repoError != nil || !model.inventory.contains(where: { $0.id == version.snapshotID }) {
                await model.loadRepository()
            }
            try Task.checkCancellation()
            guard model.repoError == nil, Paths.config.scope == index.scope, model.restoreScope == index.scope,
                  let snapshot = model.inventory.first(where: { $0.id == version.snapshotID && $0.hostname == Paths.config.host })
            else { throw Restic.Failure.command("Snapshot unavailable. Reconnect and sync the index.") }
            var node = version.node
            guard FinderService.normalizedPath(node.path) == node.path else { throw MetadataIndex.Failure.corrupt }
            if prepare {
                // Never pass cached file metadata directly to a restore job.
                let data = try await Restic.run(["ls", snapshot.id, node.path], expectedScope: index.scope)
                try Task.checkCancellation()
                let nodes = data.split(separator: 10).lazy.compactMap { try? Restic.decoder.decode(SnapshotNode.self, from: $0) }
                guard let live = nodes.first(where: { $0.path == version.node.path }),
                      live.name == (live.path as NSString).lastPathComponent else {
                    throw Restic.Failure.command("This path is unavailable in the selected snapshot. Sync the index.")
                }
                node = live
            }
            guard model.restoreJob == nil, !model.recoveryRunning, path == selectedPath else { return }
            navigate(.restore(index.scope, snapshot, node, prepare: prepare))
        }
    }
}

private struct HistoryCoverage: View {
    let path: String
    let snapshot: Snapshot?
    @State private var assessment: CoverageEvidence.Assessment?
    private struct Input: Equatable {
        let path: String
        let snapshotID: String?
    }

    var body: some View {
        HStack {
            Text("Coverage").bold()
            if let assessment {
                Text(assessment.coverage.tag ?? "Unverified").foregroundStyle(assessment.coverage.tint)
                if let detail = assessment.detail {
                    Text(detail).foregroundStyle(.secondary).lineLimit(1).help(detail)
                }
            } else { Text("Checking…").foregroundStyle(.secondary) }
        }
        .task(id: Input(path: path, snapshotID: snapshot?.id)) { await check() }
    }

    private func check() async {
        assessment = nil
        let result = await Task.detached { [path, snapshot] in
            let settings = CoverageSettings()
            let evidence = CoverageEvidence(configured: settings.configured, home: settings.home,
                                            snapshotPaths: snapshot.map { Set($0.paths) },
                                            snapshotTime: snapshot?.time, rules: settings.rules)
            if let issue = evidence.rules.problem { return CoverageEvidence.Assessment(.unverified, issue) }
            return evidence.check(URL(filePath: path, directoryHint: .notDirectory), confirmed: false)
        }.value
        if !Task.isCancelled { assessment = result }
    }
}
