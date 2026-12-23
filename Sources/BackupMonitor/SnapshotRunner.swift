import AppKit
import SwiftUI

/// Developer tool: `BackupMonitor --snapshot <dir>` renders every screen in light and dark
/// appearance to PNG files and quits. An app can always capture its own windows, so this
/// needs no Screen Recording permission.
@MainActor
enum SnapshotRunner {
    static var outputDirectory: URL? {
        let args = CommandLine.arguments
        guard let index = args.firstIndex(of: "--snapshot"), index + 1 < args.count else { return nil }
        return URL(filePath: args[index + 1])
    }

    static func run(model: BackupModel, into directory: URL) async {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        if CommandLine.arguments.contains("--setup") {
            await captureSetup(model: model, into: directory)
            exit(0)
        }
        if CommandLine.arguments.contains("--menus") {
            await captureMenus(into: directory)
            exit(0)
        }
        if CommandLine.arguments.contains("--scale-test") {
            let seconds = model.loadSyntheticHistory()
            try? "parsed \(model.runs.count) records in \(String(format: "%.2f", seconds)) s\n"
                .write(to: directory.appending(path: "scale-test.txt"), atomically: true, encoding: .utf8)
            for (name, appearance) in [("light", NSAppearance.Name.aqua)] {
                for section in [SidebarItem.storage, .activity, .overview] {
                    await capture(MainWindow(initialSection: section).environment(model), size: CGSize(width: 980, height: 1100),
                                  titled: true, appearance: appearance, to: directory.appending(path: "scale-\(section.slug)-\(name).png"))
                }
            }
            for range in StorageHistory.Range.allCases {
                await capture(StorageHistory(range: range).padding(20).environment(model), size: CGSize(width: 760, height: 520),
                              titled: false, appearance: .aqua, to: directory.appending(path: "scale-history-\(range.days ?? 0).png"))
            }
            exit(0)
        }
        await model.refresh()
        await model.loadRepository()
        if !CommandLine.arguments.contains("--portfolio") { await model.runAudit() }
        for (name, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
            for section in SidebarItem.allCases {
                if CommandLine.arguments.contains("--portfolio") && ![.overview, .activity, .restore, .coverage].contains(section) { continue }
                let view = MainWindow(initialSection: section).environment(model)
                await capture(view, size: CGSize(width: section == .restore || section == .activity ? 1190 : 980, height: section == .overview ? 960 : 700), titled: true,
                              appearance: appearance, to: directory.appending(path: "\(section.slug)-\(name).png"))
            }
            if !CommandLine.arguments.contains("--portfolio") {
                // Full-height pages, for sections below the fold.
                for (section, height) in [(SidebarItem.schedule, 2600.0), (.storage, 1700.0), (.security, 1300.0)] {
                    await capture(MainWindow(initialSection: section).environment(model), size: CGSize(width: 980, height: height),
                                  titled: true, appearance: appearance, to: directory.appending(path: "\(section.slug)-full-\(name).png"))
                }
                await capture(NavigationStack { ScheduleView(expanded: ["backup", "watchdog"]) }.environment(model),
                              size: CGSize(width: 900, height: 2400), titled: true, appearance: appearance,
                              to: directory.appending(path: "schedule-expanded-\(name).png"))
                let coverage = NavigationStack {
                    CoverageView(initialExpanded: ["home", "home/data", "home/Library"])
                }.environment(model)
                await capture(coverage, size: CGSize(width: 900, height: 1400), titled: true, appearance: appearance,
                              to: directory.appending(path: "coverage-expanded-\(name).png"))
                let hidden = NavigationStack {
                    CoverageView(initialExpanded: ["home", "home/.hidden", "home/.hidden/.claude", "home/.hidden/.local"])
                }.environment(model)
                await capture(hidden, size: CGSize(width: 900, height: 1600), titled: true, appearance: appearance,
                              to: directory.appending(path: "coverage-hidden-\(name).png"), wait: .seconds(3))
                if let latest = model.snapshots.first {
                    let detail = MainWindow(initialSection: .snapshots, initialSnapshot: latest.id).environment(model)
                    await capture(detail, size: CGSize(width: 1180, height: 660), titled: true, appearance: appearance,
                                  to: directory.appending(path: "snapshot-detail-\(name).png"))
                }
                if let latest = model.snapshots.first, let sample = await restoreSample(in: latest) {
                    let browser = MainWindow(initialSection: .restore).environment(model)
                        .environment(\.restoreStart, RestoreView.Start(directory: sample.directory, selection: sample.file.id))
                    await capture(browser, size: CGSize(width: 1180, height: 660), titled: true, appearance: appearance,
                                  to: directory.appending(path: "restore-folder-\(name).png"), wait: .seconds(5))
                    for (label, items) in [("file", [sample.file]), ("folder", [sample.folder])] {
                        let job = RestoreJob(snapshot: latest, directory: (items[0].path as NSString).deletingLastPathComponent, items: items)
                        job.measure()
                        await capture(RestoreSheet(job: job).environment(model), size: CGSize(width: 480, height: 10), titled: false,
                                      appearance: appearance, to: directory.appending(path: "restore-sheet-\(label)-\(name).png"), wait: .seconds(6))
                    }
                }
            }
            let states: [BackupModel.Health] = [.healthy, .running, .warning, .late, .failing, .unknown]
            let labels: [BackupModel.Health: String] = [
                .healthy: "Healthy", .running: "Running", .warning: "Warning", .late: "Late", .failing: "Failing", .unknown: "Unknown"
            ]
            let icons = VStack(alignment: .leading, spacing: 16) {
                Text("MENU BAR ICON, BY STATE").font(.headline).foregroundStyle(.secondary)
                Grid(horizontalSpacing: 16, verticalSpacing: 20) {
                    ForEach(0..<2, id: \.self) { row in
                        GridRow {
                            ForEach(0..<3, id: \.self) { column in
                                let state = states[row * 3 + column]
                                VStack(spacing: 8) {
                                    HStack(spacing: 11) {
                                        Image(systemName: "wifi")
                                        Image(systemName: "battery.75percent")
                                        Image(nsImage: MenuBarIcon.image(for: state)).resizable().aspectRatio(contentMode: .fit).frame(height: 26)
                                        Text("Wed 9:41 AM")
                                    }.font(.system(size: 14, weight: .medium)).padding(12)
                                        .background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
                                    Text(labels[state] ?? "").font(.headline)
                                }
                            }
                        }
                    }
                }
            }.padding(20).background(Color(nsColor: .windowBackgroundColor))
            await capture(icons, size: CGSize(width: 10, height: 10), titled: false, appearance: appearance,
                          to: directory.appending(path: "menubar-icons-\(name).png"))
            let panel = MenuPanel().environment(model).background(Color(nsColor: .windowBackgroundColor))
            await capture(panel, size: CGSize(width: 320, height: 10), titled: false,
                          appearance: appearance, to: directory.appending(path: "menu-\(name).png"))
        }
        // A developer run: exit outright rather than wait on the normal quit path.
        exit(0)
    }

    /// The live menu bar as text, plus how the app presents itself before, during and after the
    /// main window is open. Reads titles and shortcuts only: SwiftUI updates the enabled state of
    /// an item on its own schedule, so that is tested through `MenuState`.
    private static func captureMenus(into directory: URL) async {
        func presence() -> String {
            switch NSApp.activationPolicy() {
            case .regular: "regular app"
            case .accessory: "menu bar only"
            default: "hidden"
            }
        }
        var lines = ["before: \(presence())"]
        MainWindowPresence.willOpen()
        EnvironmentValues().openWindow(id: MainWindowPresence.id)
        try? await Task.sleep(for: .seconds(2))
        lines.append("open: \(presence()), window found: \(MainWindowPresence.window != nil)")
        for menu in NSApp.mainMenu?.items ?? [] {
            lines.append(menu.title)
            for item in menu.submenu?.items ?? [] where !item.isSeparatorItem && !item.isHidden {
                let flags = item.keyEquivalentModifierMask
                let keys = item.keyEquivalent.isEmpty ? "" : "  "
                    + (flags.contains(.control) ? "⌃" : "") + (flags.contains(.option) ? "⌥" : "")
                    + (flags.contains(.shift) ? "⇧" : "") + (flags.contains(.command) ? "⌘" : "")
                    + item.keyEquivalent.uppercased()
                lines.append("  \(item.title)\(keys)")
            }
        }
        MainWindowPresence.window?.close()
        try? await Task.sleep(for: .seconds(1))
        lines.append("closed: \(presence())")
        try? (lines.joined(separator: "\n") + "\n")
            .write(to: directory.appending(path: "menus.txt"), atomically: true, encoding: .utf8)
    }

    /// Every setup step with sample answers, and the last step running, failed and finished.
    /// Nothing is saved or run: the flow only renders.
    private static func captureSetup(model: BackupModel, into directory: URL) async {
        struct NoSecrets: SecretStore {
            func exists(_ service: String) async -> Bool { false }
            func read(_ service: String) async -> String? { nil }
            func save(_ secret: String, service: String) async throws {}
        }
        let environment = SetupEnvironment(home: Paths.home, resticBinary: SetupEnvironment.findRestic(),
                                           backupFolder: Setup.installer?.deletingLastPathComponent(), secrets: NoSecrets(), loadJobs: false)
        func flow() -> SetupFlow {
            let flow = SetupFlow(environment: environment)
            flow.answers.bucket = "alex-mac-backup"
            flow.answers.keyID = "004a1b2c3d4e5f60000000001"
            // Placeholders that only fill the secure fields; nothing is saved.
            flow.answers.key = String(repeating: "x", count: 31)
            flow.answers.password = SetupAnswers.suggestedPassword()
            flow.answers.confirmation = flow.answers.password
            flow.answers.passwordManager = "1Password"
            flow.answers.host = "Alexs-MacBook-Air"
            return flow
        }
        let size = CGSize(width: 980, height: 700)
        for (name, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
            for step in SetupStep.allCases {
                let f = flow()
                f.show(step: step)
                await capture(SetupWizard(flow: f) {}.environment(model), size: size, titled: true, appearance: appearance,
                              to: directory.appending(path: "setup-\(step.rawValue)-\(step.title.lowercased().replacingOccurrences(of: " ", with: "-"))-\(name).png"))
            }
            let chosen = flow()
            chosen.answers.wholeHome = false
            chosen.answers.folders = ["Documents", "Pictures"]
            chosen.show(step: .folders)
            await capture(SetupWizard(flow: chosen) {}.environment(model), size: size, titled: true, appearance: appearance,
                          to: directory.appending(path: "setup-4-folders-chosen-\(name).png"))
            let empty = SetupFlow(environment: environment)
            empty.show(step: .storage, problems: true)
            await capture(SetupWizard(flow: empty) {}.environment(model), size: size, titled: true, appearance: appearance,
                          to: directory.appending(path: "setup-1-storage-problems-\(name).png"))
            let running = flow()
            running.show(step: .finish, tasks: [.restic: .done, .repository: .done, .secrets: .running])
            await capture(SetupWizard(flow: running) {}.environment(model), size: size, titled: true, appearance: appearance,
                          to: directory.appending(path: "setup-7-finish-running-\(name).png"))
            let failed = flow()
            failed.answers.choice = .connect
            failed.show(step: .finish, tasks: [.restic: .done, .repository: .failed],
                        failure: SetupFailure(task: .repository, message: SetupRunner.explain("Fatal: wrong password or no key found", choice: .connect),
                                              detail: "Fatal: wrong password or no key found"))
            await capture(SetupWizard(flow: failed) {}.environment(model), size: size, titled: true, appearance: appearance,
                          to: directory.appending(path: "setup-7-finish-failed-\(name).png"))
            let done = flow()
            done.show(step: .finish, tasks: Dictionary(uniqueKeysWithValues: SetupTask.allCases.map { ($0, .done) }), finished: true)
            await capture(SetupWizard(flow: done) {}.environment(model), size: size, titled: true, appearance: appearance,
                          to: directory.appending(path: "setup-7-finish-done-\(name).png"))
            await capture(SetupPrompt {}.background(Color(nsColor: .windowBackgroundColor)), size: CGSize(width: 320, height: 10), titled: false,
                          appearance: appearance, to: directory.appending(path: "setup-menu-\(name).png"))
            await capture(MonitorSettings().environment(model), size: CGSize(width: 780, height: 2100), titled: true, appearance: appearance,
                          to: directory.appending(path: "settings-editor-\(name).png"))
        }
    }

    /// A real folder and a file inside it from the latest snapshot, found by walking down from
    /// home, so no personal path is written into the source.
    private static func restoreSample(in snapshot: Snapshot) async -> (directory: String, folder: SnapshotNode, file: SnapshotNode)? {
        var directory = RestoreView.home
        for _ in 0..<6 {
            guard let nodes = try? await Restic.list(snapshot, directory: directory).children else { return nil }
            let folders = nodes.filter { $0.isDirectory && !$0.name.hasPrefix(".") }
            if let file = nodes.first(where: { !$0.isDirectory && !$0.name.hasPrefix(".") }), let folder = folders.first {
                return (directory, folder, file)
            }
            guard let next = folders.first else { return nil }
            directory = next.path
        }
        return nil
    }

    private static func capture<V: View>(_ view: V, size: CGSize, titled: Bool,
                                         appearance: NSAppearance.Name, to url: URL, wait: Duration = .milliseconds(1200)) async {
        let host = NSHostingView(rootView: view)
        let style: NSWindow.StyleMask = titled ? [.titled, .closable, .resizable, .fullSizeContentView] : [.borderless]
        let window = NSWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: style, backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: appearance)
        window.contentView = host
        if !titled { window.setContentSize(host.fittingSize) }
        window.setFrameOrigin(CGPoint(x: 40, y: 40))
        window.orderFrontRegardless()
        try? await Task.sleep(for: wait)
        let target = titled ? (window.contentView?.superview ?? host) : host
        if let rep = target.bitmapImageRepForCachingDisplay(in: target.bounds) {
            target.cacheDisplay(in: target.bounds, to: rep)
            try? rep.representation(using: .png, properties: [:])?.write(to: url)
        }
        window.orderOut(nil)
    }
}
