import AppKit
import Observation
import SwiftUI

/// Screen geometry needed to place the menu bar panel without touching AppKit directly in tests.
struct ScreenMetrics: Equatable, Sendable {
    let frame: CGRect
    let visibleFrame: CGRect
    let safeAreaTop: CGFloat

    init(frame: CGRect, visibleFrame: CGRect, safeAreaTop: CGFloat = 0) {
        self.frame = frame
        self.visibleFrame = visibleFrame
        self.safeAreaTop = safeAreaTop
    }

    @MainActor
    init(screen: NSScreen) {
        self.frame = screen.frame
        self.visibleFrame = screen.visibleFrame
        self.safeAreaTop = screen.safeAreaInsets.top
    }

    func containsInclusive(_ point: CGPoint) -> Bool {
        point.x >= frame.minX && point.x <= frame.maxX
            && point.y >= frame.minY && point.y <= frame.maxY
    }

    func squaredDistance(to point: CGPoint) -> CGFloat {
        let dx: CGFloat = point.x < frame.minX ? frame.minX - point.x : (point.x > frame.maxX ? point.x - frame.maxX : 0)
        let dy: CGFloat = point.y < frame.minY ? frame.minY - point.y : (point.y > frame.maxY ? point.y - frame.maxY : 0)
        return dx * dx + dy * dy
    }
}

/// Computes the exact menu bar panel frame across any monitor arrangement, keeping the top edge
/// pinned directly below the clicked monitor's menu bar even as content grows and shrinks.
enum MenuBarPlacement {
    static let gap: CGFloat = 6
    static let margin: CGFloat = 8
    /// A menu bar icon always sits within this distance of the top of its display (covers both
    /// standard 24 pt bars and taller notched displays).
    private static let maxMenuBarBand: CGFloat = 80

    struct Anchor: Equatable, Sendable {
        let screen: ScreenMetrics
        let centerX: CGFloat
        let topY: CGFloat
        var availableHeight: CGFloat {
            max(1, min(topY, screen.visibleFrame.maxY) - screen.visibleFrame.minY - MenuBarPlacement.margin)
        }
    }

    static func anchor(
        screens: [ScreenMetrics],
        statusItemFrame: CGRect?,
        mouseLocation: CGPoint?,
        fallbackScreen: ScreenMetrics? = nil,
        menuBarThickness: CGFloat = 24,
        gap: CGFloat = Self.gap
    ) -> Anchor? {
        let validStatusFrame = statusItemFrame.flatMap { $0.width > 0 && $0.height > 0 ? $0 : nil }

        // Resolve which monitor owns this click. When monitors are stacked vertically, a click on
        // the top pixel of the lower monitor's menu bar lies on the upper monitor's minY seam, so
        // prefer a screen where the status item or pointer sits in the menu bar band at the top.
        let screen: ScreenMetrics? = {
            if let mouse = mouseLocation {
                if let rect = validStatusFrame, rect.insetBy(dx: -2, dy: -2).contains(mouse) {
                    return screenContaining(CGPoint(x: rect.midX, y: rect.midY), in: screens)
                }
                if let topBand = screens.first(where: {
                    $0.containsInclusive(mouse) && mouse.y >= $0.frame.maxY - maxMenuBarBand
                }) {
                    return topBand
                }
                return screenContaining(mouse, in: screens)
            }
            if let rect = validStatusFrame {
                return screenContaining(CGPoint(x: rect.midX, y: rect.midY), in: screens)
            }
            return fallbackScreen ?? screens.first
        }()
        guard let screen else { return nil }

        let statusItemMatchesScreen: Bool = {
            guard let rect = validStatusFrame else { return false }
            let center = CGPoint(x: rect.midX, y: rect.midY)
            return screen.containsInclusive(center) && rect.minY >= screen.frame.maxY - maxMenuBarBand
        }()

        let centerX: CGFloat
        let menuBarBottom: CGFloat
        if statusItemMatchesScreen, let rect = validStatusFrame {
            centerX = rect.midX
            menuBarBottom = min(rect.minY, screen.visibleFrame.maxY)
        } else {
            centerX = mouseLocation?.x ?? screen.visibleFrame.midX
            if screen.visibleFrame.maxY < screen.frame.maxY {
                menuBarBottom = screen.visibleFrame.maxY
            } else {
                // Auto-hidden menu bar or fullscreen Space where the status window frame lagged
                // behind on another monitor.
                let barHeight = max(menuBarThickness, screen.safeAreaTop)
                menuBarBottom = screen.frame.maxY - barHeight
            }
        }

        return Anchor(screen: screen, centerX: centerX, topY: menuBarBottom - gap)
    }

    static func frame(
        for anchor: Anchor,
        contentSize: CGSize,
        margin: CGFloat = Self.margin
    ) -> CGRect {
        let visible = anchor.screen.visibleFrame
        let maxWidth = max(1, visible.width - margin * 2)
        let width = min(max(1, ceil(contentSize.width)), maxWidth)

        let topY = min(anchor.topY, visible.maxY)
        let minAllowedY = visible.minY + margin
        let maxHeight = max(1, topY - minAllowedY)
        let height = min(max(1, ceil(contentSize.height)), maxHeight)

        let idealX = (anchor.centerX - width / 2).rounded()
        let minX = visible.minX + margin
        let maxX = visible.maxX - width - margin
        let originX = minX <= maxX ? min(max(idealX, minX), maxX) : visible.minX
        let originY = topY - height

        return CGRect(x: originX, y: originY, width: width, height: height)
    }

    static func screenContaining(_ point: CGPoint, in screens: [ScreenMetrics]) -> ScreenMetrics? {
        if let exact = screens.first(where: { $0.frame.contains(point) }) { return exact }
        if let inclusive = screens.first(where: { $0.containsInclusive(point) }) { return inclusive }
        return screens.min(by: { $0.squaredDistance(to: point) < $1.squaredDistance(to: point) })
    }
}

/// Manages the macOS menu bar icon and its dropdown panel directly via AppKit.
/// Replaces SwiftUI's `MenuBarExtra(.window)`, which retains stale peak heights after dynamic
/// sections shrink (leaving the card floating far below the menu bar) and misplaces popups across
/// multiple monitors with different menu bar heights and Spaces.
@MainActor
final class MenuBarController: NSObject, NSWindowDelegate {
    private static let cornerRadius: CGFloat = 14

    private let model: BackupModel
    private let statusItem: NSStatusItem
    private let panel: MenuBarPanel
    private let container: NSView

    private var hostingView: NSHostingView<AnyView>?
    private var activeAnchor: MenuBarPlacement.Anchor?
    private var globalMouseMonitor: Any?
    private var localEventMonitor: Any?

    init(model: BackupModel) {
        self.model = model
        // Leave the default autosaveName ("Item-0") so macOS keeps the user's saved menu bar
        // position and visibility from MenuBarExtra instead of creating a new item behind the notch.
        self.statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)

        let panel = MenuBarPanel(
            contentRect: NSRect(x: 0, y: 0, width: 368, height: 280),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: true
        )
        panel.level = .popUpMenu
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.isMovable = false
        panel.isReleasedWhenClosed = false
        panel.animationBehavior = .none
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
        self.panel = panel

        // Solid adaptive panel surface keeps Light and Dark Mode text crisp over any dark or bright
        // window behind the menu bar and avoids behind-window blur compositing on open.
        let container = NSView()
        container.wantsLayer = true
        container.layer?.cornerRadius = Self.cornerRadius
        container.layer?.cornerCurve = .continuous
        container.layer?.masksToBounds = true
        self.container = container
        panel.contentView = container

        super.init()

        panel.delegate = self
        panel.onCancel = { [weak self] in self?.close() }

        if let button = statusItem.button {
            button.imagePosition = .imageOnly
            button.target = self
            button.action = #selector(statusItemClicked(_:))
            button.sendAction(on: [.leftMouseDown, .rightMouseDown])
        }

        observeHealth()
        observeSystemEvents()
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
        NSWorkspace.shared.notificationCenter.removeObserver(self)
    }

    nonisolated static func tooltip(health: BackupModel.Health, phase: CurrentPhase?,
                                    lastSuccess: Date?, now: Date) -> String {
        var text = "Restic Pilot — " + health.title
        if let phase {
            if health == .running { return "Restic Pilot — Backing up: " + phase.phase.label }
            text += " · " + phase.phase.label
        } else if let lastSuccess {
            text += " · Last backup " + Format.relative(lastSuccess, now: now).lowercased()
        }
        return text
    }

    private func observeHealth() {
        let (health, description) = withObservationTracking {
            let health = model.health
            let description = Self.tooltip(health: health, phase: model.currentPhase,
                                           lastSuccess: model.lastSuccess, now: model.refreshedAt ?? .now)
            return (health, description)
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in self?.observeHealth() }
        }
        guard let button = statusItem.button else { return }
        button.image = MenuBarIcon.image(for: health)
        button.toolTip = description
        button.setAccessibilityLabel(description)
    }

    private func observeSystemEvents() {
        let nc = NotificationCenter.default
        let ws = NSWorkspace.shared.notificationCenter
        ws.addObserver(self, selector: #selector(handleSystemDismiss(_:)), name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)
        nc.addObserver(self, selector: #selector(handleSystemDismiss(_:)), name: NSApplication.didChangeScreenParametersNotification, object: nil)
        nc.addObserver(self, selector: #selector(handleSystemDismiss(_:)), name: NSApplication.didResignActiveNotification, object: nil)
        nc.addObserver(self, selector: #selector(handleOpenMainWindow(_:)), name: .openMainWindow, object: nil)
    }

    @objc private func handleSystemDismiss(_ notification: Notification) {
        close()
    }

    @objc private func handleOpenMainWindow(_ notification: Notification) {
        close()
        MainWindowPresence.willOpen()
        EnvironmentValues().openWindow(id: MainWindowPresence.id)
        NSApp.activate()
    }

    @objc private func statusItemClicked(_ sender: Any?) {
        let event = NSApp.currentEvent
        let isMouse = event?.type == .leftMouseDown || event?.type == .rightMouseDown
        let clickLocation = isMouse ? NSEvent.mouseLocation : nil
        let targetAnchor = resolveAnchor(mouseLocation: clickLocation)

        if panel.isVisible {
            // Clicking the icon on a different monitor moves the panel there instead of requiring
            // two clicks; clicking on the same monitor toggles it closed.
            if let current = activeAnchor, let target = targetAnchor, target.screen != current.screen {
                open(at: target)
            } else {
                close()
            }
        } else if let targetAnchor {
            open(at: targetAnchor)
        }
    }

    private func resolveAnchor(mouseLocation: CGPoint?) -> MenuBarPlacement.Anchor? {
        let screens = NSScreen.screens.map(ScreenMetrics.init(screen:))
        let fallback = NSScreen.main.map(ScreenMetrics.init(screen:))
        return MenuBarPlacement.anchor(
            screens: screens,
            statusItemFrame: statusItem.button?.window?.frame,
            mouseLocation: mouseLocation,
            fallbackScreen: fallback,
            menuBarThickness: NSStatusBar.system.thickness
        )
    }

    private func open(at anchor: MenuBarPlacement.Anchor) {
        activeAnchor = anchor
        installContent(availableHeight: anchor.availableHeight)

        if let host = hostingView {
            host.layoutSubtreeIfNeeded()
            let initialSize = host.fittingSize
            if initialSize.width > 0 && initialSize.height > 0 {
                applyFrame(for: initialSize)
            }
        }

        panel.makeKeyAndOrderFront(nil)
        panel.invalidateShadow()
        setButtonHighlighted(true)
        installDismissMonitors()
    }

    func close() {
        removeDismissMonitors()
        if panel.isVisible {
            panel.orderOut(nil)
        }
        activeAnchor = nil
        teardownContent()
        setButtonHighlighted(false)
    }

    private func setButtonHighlighted(_ highlighted: Bool) {
        statusItem.button?.highlight(highlighted)
        if highlighted {
            // AppKit clears button highlight at the end of mouse tracking unless re-applied.
            DispatchQueue.main.async { [weak self] in
                guard let self, self.panel.isVisible else { return }
                self.statusItem.button?.highlight(true)
            }
        }
    }

    private func installContent(availableHeight: CGFloat) {
        teardownContent()
        let root = MenuPanelContainer(
            model: model,
            cornerRadius: Self.cornerRadius,
            availableHeight: availableHeight,
            onDismiss: { [weak self] in self?.close() },
            onSizeChange: { [weak self] size in self?.applyFrame(for: size) }
        )
        let host = NSHostingView(rootView: AnyView(root))
        // Let MenuBarController own panel sizing so dynamic height changes always stay pinned to
        // the top edge beneath the menu bar instead of resizing from AppKit's bottom-left origin.
        host.sizingOptions = []
        host.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(host)
        NSLayoutConstraint.activate([
            host.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            host.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            host.topAnchor.constraint(equalTo: container.topAnchor),
            host.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ])
        hostingView = host
    }

    private func teardownContent() {
        hostingView?.removeFromSuperview()
        hostingView = nil
    }

    private func applyFrame(for contentSize: CGSize) {
        guard let anchor = activeAnchor, contentSize.width > 0, contentSize.height > 0 else { return }
        let frame = MenuBarPlacement.frame(for: anchor, contentSize: contentSize)
        if abs(panel.frame.origin.x - frame.origin.x) >= 0.5
            || abs(panel.frame.origin.y - frame.origin.y) >= 0.5
            || abs(panel.frame.size.width - frame.size.width) >= 0.5
            || abs(panel.frame.size.height - frame.size.height) >= 0.5 {
            panel.setFrame(frame, display: true)
            panel.invalidateShadow()
        }
    }

    private func installDismissMonitors() {
        removeDismissMonitors()
        globalMouseMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.panel.isVisible else { return }
                let point = NSEvent.mouseLocation
                if !self.isPointInPanelOrStatusItem(point) {
                    self.close()
                }
            }
        }
        localEventMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .keyDown]) { [weak self] event in
            guard let self, self.panel.isVisible else { return event }
            if event.type == .keyDown {
                if event.keyCode == 53 { // Escape
                    self.close()
                    return nil
                }
                return event
            }
            if event.window === self.panel || event.window === self.statusItem.button?.window {
                return event
            }
            if !self.isPointInPanelOrStatusItem(NSEvent.mouseLocation) {
                self.close()
            }
            return event
        }
    }

    private func removeDismissMonitors() {
        if let globalMouseMonitor {
            NSEvent.removeMonitor(globalMouseMonitor)
            self.globalMouseMonitor = nil
        }
        if let localEventMonitor {
            NSEvent.removeMonitor(localEventMonitor)
            self.localEventMonitor = nil
        }
    }

    private func isPointInPanelOrStatusItem(_ point: CGPoint) -> Bool {
        if point.x >= panel.frame.minX && point.x <= panel.frame.maxX
            && point.y >= panel.frame.minY && point.y <= panel.frame.maxY {
            return true
        }
        if let frame = statusItem.button?.window?.frame,
           point.x >= frame.minX && point.x <= frame.maxX
            && point.y >= frame.minY && point.y <= frame.maxY {
            return true
        }
        if let anchor = activeAnchor {
            let barTop = anchor.screen.frame.maxY
            let barBottom = anchor.topY + MenuBarPlacement.gap
            if point.x >= anchor.centerX - 24 && point.x <= anchor.centerX + 24
                && point.y >= barBottom && point.y <= barTop {
                return true
            }
        }
        return false
    }

    func windowDidResignKey(_ notification: Notification) {
        guard panel.isVisible else { return }
        if let event = NSApp.currentEvent,
           event.type == .leftMouseDown || event.type == .rightMouseDown {
            if event.window === statusItem.button?.window || isPointInPanelOrStatusItem(NSEvent.mouseLocation) {
                return
            }
        }
        close()
    }
}

private final class MenuBarPanel: NSPanel {
    var onCancel: (() -> Void)?

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func cancelOperation(_ sender: Any?) {
        onCancel?()
    }
}

private struct MenuPanelContainer: View {
    let model: BackupModel
    let cornerRadius: CGFloat
    let availableHeight: CGFloat
    let onDismiss: () -> Void
    let onSizeChange: (CGSize) -> Void

    var body: some View {
        MenuPanel(onDismiss: onDismiss, availableHeight: availableHeight)
            .environment(model)
            .fixedSize(horizontal: false, vertical: true)
            .background(Color(nsColor: .windowBackgroundColor))
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(Color(nsColor: .separatorColor).opacity(0.8), lineWidth: 0.75)
                    .allowsHitTesting(false)
            )
            .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            .onGeometryChange(for: CGSize.self) { $0.size } action: { newSize in
                onSizeChange(newSize)
            }
    }
}
