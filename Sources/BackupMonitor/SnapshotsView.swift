import SwiftUI

/// Every snapshot in the repository, with what each one changed.
struct SnapshotsView: View {
    @Environment(BackupModel.self) private var model
    @State private var selection: Snapshot.ID?

    init(initialSelection: Snapshot.ID? = nil) {
        _selection = State(initialValue: initialSelection)
    }
    @State private var sortOrder = [KeyPathComparator(\Snapshot.time, order: .reverse)]

    private var rows: [Snapshot] { model.snapshots.sorted(using: sortOrder) }
    private var selected: Snapshot? { model.snapshots.first { $0.id == selection } }

    var body: some View {
        Table(rows, selection: $selection, sortOrder: $sortOrder) {
            TableColumn("Time", value: \.time) { snapshot in
                Text(snapshot.time.formatted(.dateTime.month(.abbreviated).day().hour().minute())).monospacedDigit()
            }
            .width(min: 110, ideal: 120)
            TableColumn("ID") { snapshot in
                Text(snapshot.shortID).font(.body.monospaced()).foregroundStyle(.secondary)
            }
            .width(min: 70, ideal: 80)
            TableColumn("New") { snapshot in
                Text(snapshot.summary.map { "\($0.filesNew)" } ?? "—").monospacedDigit()
            }
            .width(min: 50, ideal: 70)
            TableColumn("Changed") { snapshot in
                Text(snapshot.summary.map { "\($0.filesChanged)" } ?? "—").monospacedDigit()
            }
            .width(min: 50, ideal: 70)
            TableColumn("Uploaded") { snapshot in
                Text(Format.bytes(snapshot.summary?.dataAddedPacked)).monospacedDigit()
            }
            .width(min: 70, ideal: 90)
            TableColumn("Duration") { snapshot in
                Text(Format.duration(snapshot.summary?.duration)).monospacedDigit().foregroundStyle(.secondary)
            }
            .width(min: 60, ideal: 80)
        }
        .safeAreaInset(edge: .top, spacing: 0) {
            if let error = model.repoError, !model.snapshots.isEmpty {
                HStack {
                    Label {
                        VStack(alignment: .leading, spacing: 2) {
                            let stamp = model.repositoryLoadedAt?.formatted(date: .abbreviated, time: .standard) ?? "unknown"
                            Text("Scheduled repository refresh failed · Last confirmed \(stamp)")
                            Text(error).lineLimit(1).truncationMode(.middle).font(.caption).foregroundStyle(.secondary).help(error)
                        }
                    } icon: { Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange) }
                    Spacer()
                    Button("Retry") { Task { await model.loadRepository() } }.disabled(model.loadingRepository)
                }.padding(10).background(.bar)
            }
        }
        .overlay { RepositoryStatusOverlay(isEmpty: model.snapshots.isEmpty) }
        .inspector(isPresented: .constant(selected != nil)) {
            if let selected {
                let previous = previous(of: selected)
                SnapshotDetail(snapshot: selected, previous: previous)
                    // Keep results scoped to this exact pair, including the archive they came from.
                    .id([selected, previous])
                    .inspectorColumnWidth(min: 300, ideal: 340)
            }
        }
        .toolbar {
            ToolbarItem { LocalIndexButton() }
            ToolbarItem { ArchivePicker() }
            ToolbarItem { HostPicker().environment(\.showsArchivePicker, false) }
            RepositoryRefreshButton()
            // Keep recovery tools ahead of backup in the overflow order on narrow windows.
            BackUpNowButton()
        }
        .navigationTitle("Snapshots")
        .navigationSubtitle("\(model.snapshots.count) in \(model.archive?.folder.lastPathComponent ?? Paths.config.place)")
    }

    private func previous(of snapshot: Snapshot) -> Snapshot? {
        model.snapshots.filter { $0.time < snapshot.time }.max { $0.time < $1.time }
    }

}

/// The inspector: summary numbers plus the list of changed files versus the previous snapshot.
private struct SnapshotDetail: View {
    @Environment(BackupModel.self) private var model
    let snapshot: Snapshot
    let previous: Snapshot?
    @State private var changes: [DiffChange] = []
    @State private var total = 0
    @State private var loading = true
    @State private var error: String?

    var body: some View {
        List {
            Section(snapshot.tags?.contains("initial") == true ? "Snapshot \(snapshot.shortID) · first full backup" : "Snapshot \(snapshot.shortID)") {
                Button("Browse this snapshot") { browse(snapshot) }
                LabeledContent("Taken", value: snapshot.time.formatted(date: .abbreviated, time: .standard))
                if let summary = snapshot.summary {
                    LabeledContent("Duration", value: Format.duration(summary.duration))
                    LabeledContent("Files", value: summary.totalFilesProcessed.formatted())
                    LabeledContent("Size of files", value: Format.bytes(summary.totalBytesProcessed))
                    LabeledContent("New / changed", value: "\(summary.filesNew) / \(summary.filesChanged)")
                    LabeledContent("Uploaded", value: Format.bytes(summary.dataAddedPacked))
                }
                LabeledContent("Folders") {
                    VStack(alignment: .trailing) {
                        ForEach(snapshot.paths, id: \.self) { Text(($0 as NSString).abbreviatingWithTildeInPath) }
                    }
                }
            }
            Section(previous.map { "Changes since \($0.shortID)" } ?? "Changes") {
                if previous == nil {
                    Text("No earlier snapshot is available for comparison or recovery before deletion.").foregroundStyle(.secondary)
                } else if loading {
                    HStack { ProgressView().controlSize(.small); Text("Comparing…").foregroundStyle(.secondary) }
                } else if let error {
                    Text(error).foregroundStyle(.red)
                } else if changes.isEmpty {
                    Text("No file changes.").foregroundStyle(.secondary)
                } else {
                    if total > changes.count {
                        Text("Showing \(changes.count.formatted()) of \(total.formatted()) changes.").foregroundStyle(.secondary)
                    }
                    ForEach(changes) { change in
                        HStack(alignment: .firstTextBaseline) {
                            Text(change.modifier).font(.body.monospaced()).foregroundStyle(tint(change)).frame(width: 14)
                            Text((change.path as NSString).abbreviatingWithTildeInPath)
                                .lineLimit(1).truncationMode(.head).help(change.path)
                            Spacer(minLength: 0)
                            Menu {
                                Button("Browse this snapshot") { browse(snapshot) }
                                if let target = change.restoreSource(current: snapshot, previous: previous) {
                                    Button(change.modifier == "-" ? "Restore before deletion" : "Restore this version") {
                                        browse(target, path: change.path)
                                    }
                                } else {
                                    Button("Restore before deletion (earlier snapshot unavailable)") {}.disabled(true)
                                }
                            } label: { Label("Actions for \(change.path)", systemImage: "ellipsis.circle") }
                                .labelStyle(.iconOnly).menuStyle(.borderlessButton).fixedSize()
                        }
                    }
                }
            }
        }
        .task { await load() }
    }

    private func browse(_ source: Snapshot, path: String? = nil) {
        model.requestedSnapshotID = source.id
        model.revealPath = path.map(Restic.normalizePath)
        model.requestedSection = .restore
    }

    private func tint(_ change: DiffChange) -> Color {
        switch change.modifier {
        case "+": .green
        case "-": .red
        default: .orange
        }
    }

    private func load() async {
        guard let previous else { return }
        loading = true; error = nil
        do {
            let result = try await Restic.diff(from: previous, to: snapshot)
            guard !Task.isCancelled else { return }
            (changes, total) = result
        } catch {
            guard !Task.isCancelled else { return }
            self.error = error.localizedDescription
        }
        loading = false
    }
}

extension DiffChange {
    func restoreSource(current: Snapshot, previous: Snapshot?) -> Snapshot? {
        modifier == "-" ? previous : current
    }
}

/// Shared by sections that need the repository: loading, error and empty states.
struct RepositoryStatusOverlay: View {
    @Environment(BackupModel.self) private var model
    let isEmpty: Bool
    var body: some View {
        if isEmpty {
            if model.loadingRepository {
                ProgressView("Reading the backup repository…")
            } else if let error = model.repoError {
                ContentUnavailableView("Couldn't read the repository", systemImage: "exclamationmark.icloud", description: Text(error))
            } else {
                ContentUnavailableView("No snapshots yet", systemImage: "icloud")
            }
        }
    }
}

struct LocalIndexButton: View {
    @Environment(BackupModel.self) private var model

    var body: some View {
        Button { model.showingBackupHistory = true } label: {
            Label("Local Index", systemImage: "cylinder.split.1x2")
                .labelStyle(.titleAndIcon)
        }
        .help("Search local backup index and file history")
    }
}

struct RepositoryRefreshButton: ToolbarContent {
    @Environment(BackupModel.self) private var model
    var body: some ToolbarContent {
        ToolbarItem {
            Button {
                Task { await model.loadRepository() }
            } label: {
                Label("Refresh", systemImage: "arrow.clockwise")
                    .labelStyle(.titleAndIcon)
            }
            .disabled(model.loadingRepository || model.archive != nil)
            .help(model.repositoryLoadedAt.map { "Updated \(Format.relative($0).lowercased())" } ?? "Read the repository")
        }
    }
}

/// Inline notice for pages that show repository numbers alongside other content.
struct RepositoryBanner: View {
    @Environment(BackupModel.self) private var model
    var body: some View {
        if let error = model.repoError {
            Label("Couldn't read the repository: \(error)", systemImage: "exclamationmark.icloud")
                .foregroundStyle(.red).font(.callout)
        } else if model.loadingRepository && model.stats == nil {
            HStack { ProgressView().controlSize(.small); Text("Reading the backup repository…").foregroundStyle(.secondary) }
        }
    }
}
