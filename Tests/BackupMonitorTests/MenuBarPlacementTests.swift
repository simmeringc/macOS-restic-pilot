import AppKit
import SwiftUI
import Testing
@testable import BackupMonitor

@Suite struct MenuBarPlacementTests {
    private let states: [BackupModel.Health] = [.healthy, .running, .warning, .late, .failing, .unknown]

    @Test func statusCloudContainsSolidUpArrow() {
        let frame = CGRect(x: 0, y: 0, width: 18, height: 18)
        let cloud = StatusCloudShape().path(in: frame)
        let arrow = StatusCloudArrowShape().path(in: frame)
        #expect(!cloud.isEmpty)
        #expect(!arrow.isEmpty)
        let outer = cloud.boundingRect
        let inner = arrow.boundingRect
        #expect(frame.contains(outer))
        #expect(outer.minX < inner.minX && inner.maxX < outer.maxX)
        #expect(outer.minY < inner.minY && inner.maxY < outer.maxY)
        #expect(cloud.contains(CGPoint(x: 9, y: 9)))
        #expect(arrow.contains(CGPoint(x: 9, y: 7)))
        #expect(arrow.contains(CGPoint(x: 7, y: 9)))
        #expect(!arrow.contains(CGPoint(x: 7, y: 11)))
        #expect(arrow.contains(CGPoint(x: 9, y: 11)))
    }

    @Test func statusCloudScalesBothLayersWithoutStretching() {
        let original = CGRect(x: 0, y: 0, width: 18, height: 18)
        for side: CGFloat in [29, 44] {
            let frame = CGRect(x: 3, y: 5, width: side + 8, height: side)
            let square = frame.insetBy(dx: 4, dy: 0)
            for shape: any Shape in [StatusCloudShape(), StatusCloudArrowShape()] {
                let base = shape.path(in: original).boundingRect
                let scaled = shape.path(in: frame).boundingRect
                #expect(square.contains(scaled))
                #expect(abs(scaled.minX - (square.minX + base.minX * side / 18)) < 0.001)
                #expect(abs(scaled.minY - (square.minY + base.minY * side / 18)) < 0.001)
                #expect(abs(scaled.width - base.width * side / 18) < 0.001)
                #expect(abs(scaled.height - base.height * side / 18) < 0.001)
            }
        }
    }

    @MainActor @Test func statusCloudArrowRendersOpaqueWhiteInBothAppearances() throws {
        for scheme in [ColorScheme.light, .dark] {
            let renderer = ImageRenderer(content: StatusCloud(health: .healthy, height: 18)
                .environment(\.colorScheme, scheme))
            renderer.scale = 2
            let bitmap = NSBitmapImageRep(cgImage: try #require(renderer.cgImage))
            #expect(bitmap.pixelsWide == 36 && bitmap.pixelsHigh == 36)
            let arrow = try #require(bitmap.colorAt(x: 17, y: 22)?.usingColorSpace(.sRGB))
            #expect(arrow.alphaComponent == 1)
            #expect(arrow.redComponent > 0.99 && arrow.greenComponent > 0.99 && arrow.blueComponent > 0.99)
        }
    }

    @MainActor @Test func allStatusIconsDifferWithoutColor() throws {
        var shapes = Set<[Bool]>()
        for state in states {
            let image = MenuBarIcon.image(for: state)
            #expect(image.isTemplate == (state == .healthy))
            let rep = try #require(image.tiffRepresentation.flatMap(NSBitmapImageRep.init(data:)))
            var mask: [Bool] = []
            for y in 0..<rep.pixelsHigh {
                for x in 0..<rep.pixelsWide {
                    mask.append((rep.colorAt(x: x, y: y)?.alphaComponent ?? 0) > 0.5)
                }
            }
            #expect(shapes.insert(mask).inserted, "Duplicate icon shape for \(state)")
        }
    }

    @Test func tooltipReflectsHealthAndEveryActivePhase() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        for state in states {
            let idle = MenuBarController.tooltip(health: state, phase: nil, lastSuccess: nil, now: now)
            #expect(idle == "macOS Restic Pilot — " + state.title)
            let recent = MenuBarController.tooltip(health: state, phase: nil, lastSuccess: now.addingTimeInterval(-20), now: now)
            #expect(recent == idle + " · Last backup just now")
            for phase in CurrentPhase.Phase.allCases {
                let marker = CurrentPhase(phase: phase, startedAt: now)
                let tip = MenuBarController.tooltip(health: state, phase: marker, lastSuccess: nil, now: now)
                #expect(tip.contains(phase.label))
                if state == .running { #expect(tip == "macOS Restic Pilot — Backing up: " + phase.label) }
                else { #expect(tip.hasPrefix(idle)) }
            }
        }
    }

    @Test func tooltipPrioritizesCurrentPhaseOverPreviousSuccess() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let phase = CurrentPhase(phase: .check, startedAt: now)
        let previous = now.addingTimeInterval(-3600)
        #expect(MenuBarController.tooltip(health: .running, phase: phase, lastSuccess: previous, now: now)
            == "macOS Restic Pilot — Backing up: Checking repository integrity")
        #expect(MenuBarController.tooltip(health: .warning, phase: phase, lastSuccess: previous, now: now)
            == "macOS Restic Pilot — Backup needs attention · Checking repository integrity")
    }

    @Test func shortPanelUsesTheSameLimitAsTheWindow() {
        let screen = ScreenMetrics(frame: CGRect(x: 0, y: 0, width: 800, height: 480),
                                   visibleFrame: CGRect(x: 0, y: 40, width: 800, height: 410))
        let anchor = MenuBarPlacement.Anchor(screen: screen, centerX: 400, topY: 444)
        let frame = MenuBarPlacement.frame(for: anchor, contentSize: CGSize(width: 368, height: 900))
        #expect(anchor.availableHeight == frame.height)
        #expect(frame.minY >= 40 + MenuBarPlacement.margin)
    }

    @Test func errorSummaryBoundsLongLinesAndURLs() {
        let message = "Backup failed.\n\n  " + String(repeating: "https://example.invalid/long-path/", count: 500)
        let summary = Format.attentionSummary(message)
        #expect(summary.count <= 121)
        #expect(summary.hasPrefix("Backup failed. https://"))
        #expect(summary.hasSuffix("…"))
        #expect(Format.attentionSummary("Short error") == "Short error")
    }


    /// Built-in 16" MacBook Pro (33 pt notched menu bar, bottom Dock absent for clean math).
    private let builtIn = ScreenMetrics(
        frame: CGRect(x: 0, y: 0, width: 1728, height: 1117),
        visibleFrame: CGRect(x: 0, y: 0, width: 1728, height: 1084),
        safeAreaTop: 33
    )

    /// External 2560x1440 monitor to the right (25 pt menu bar, 5 pt bottom Dock offset).
    private let externalRight = ScreenMetrics(
        frame: CGRect(x: 1728, y: 0, width: 2560, height: 1440),
        visibleFrame: CGRect(x: 1728, y: 5, width: 2560, height: 1410),
        safeAreaTop: 0
    )

    /// External monitor to the left (negative X coordinates, Dock on left edge).
    private let externalLeft = ScreenMetrics(
        frame: CGRect(x: -2560, y: 0, width: 2560, height: 1440),
        visibleFrame: CGRect(x: -2500, y: 0, width: 2500, height: 1416),
        safeAreaTop: 0
    )

    /// External monitor stacked directly above the built-in display.
    private let externalAbove = ScreenMetrics(
        frame: CGRect(x: 0, y: 1117, width: 2560, height: 1440),
        visibleFrame: CGRect(x: 0, y: 1117, width: 2560, height: 1416),
        safeAreaTop: 0
    )

    @Test func anchorsDirectlyBelowNotchedMenuBarOnBuiltInDisplay() throws {
        let status = CGRect(x: 1217, y: 1084, width: 34, height: 33)
        let anchor = try #require(MenuBarPlacement.anchor(
            screens: [builtIn, externalRight],
            statusItemFrame: status,
            mouseLocation: CGPoint(x: 1234, y: 1100)
        ))
        let frame = MenuBarPlacement.frame(for: anchor, contentSize: CGSize(width: 368, height: 273))
        #expect(anchor.screen == builtIn)
        #expect(frame.width == 368)
        #expect(frame.height == 273)
        #expect(frame.maxY == 1084 - MenuBarPlacement.gap)
        #expect(frame.midX == 1234)
    }

    @Test func anchorsBelowSecondaryMonitorMenuBarToTheRight() throws {
        let status = CGRect(x: 3780, y: 1415, width: 34, height: 25)
        let anchor = try #require(MenuBarPlacement.anchor(
            screens: [builtIn, externalRight],
            statusItemFrame: status,
            mouseLocation: CGPoint(x: 3797, y: 1428)
        ))
        let frame = MenuBarPlacement.frame(for: anchor, contentSize: CGSize(width: 368, height: 273))
        #expect(anchor.screen == externalRight)
        #expect(frame.maxY == 1415 - MenuBarPlacement.gap)
        #expect(frame.midX == 3797)
    }

    @Test func anchorsAndClampsInsideLeftMonitorWithNegativeCoordinates() throws {
        // Icon right near the left edge of the left-hand monitor, beside a left-side Dock.
        let status = CGRect(x: -2490, y: 1416, width: 34, height: 24)
        let anchor = try #require(MenuBarPlacement.anchor(
            screens: [builtIn, externalLeft],
            statusItemFrame: status,
            mouseLocation: CGPoint(x: -2473, y: 1428)
        ))
        let frame = MenuBarPlacement.frame(for: anchor, contentSize: CGSize(width: 368, height: 273))
        #expect(anchor.screen == externalLeft)
        #expect(frame.minX == externalLeft.visibleFrame.minX + MenuBarPlacement.margin)
        #expect(frame.maxY == 1416 - MenuBarPlacement.gap)
    }

    @Test func clampsNearRightEdgeWithoutSpillingOntoAdjacentMonitor() throws {
        let status = CGRect(x: 1680, y: 1084, width: 34, height: 33)
        let anchor = try #require(MenuBarPlacement.anchor(
            screens: [builtIn, externalRight],
            statusItemFrame: status,
            mouseLocation: CGPoint(x: 1697, y: 1100)
        ))
        let frame = MenuBarPlacement.frame(for: anchor, contentSize: CGSize(width: 368, height: 273))
        #expect(anchor.screen == builtIn)
        #expect(frame.maxX == builtIn.visibleFrame.maxX - MenuBarPlacement.margin)
    }

    @Test func topEdgeClickOnStackedLowerMonitorStaysOnLowerMonitor() throws {
        // Cursor slammed to y == 1117, which is both builtIn.frame.maxY and externalAbove.frame.minY.
        let status = CGRect(x: 1200, y: 1084, width: 34, height: 33)
        let anchor = try #require(MenuBarPlacement.anchor(
            screens: [externalAbove, builtIn],
            statusItemFrame: status,
            mouseLocation: CGPoint(x: 1217, y: 1117)
        ))
        let frame = MenuBarPlacement.frame(for: anchor, contentSize: CGSize(width: 368, height: 273))
        #expect(anchor.screen == builtIn)
        #expect(frame.maxY == 1084 - MenuBarPlacement.gap)

        // Even if statusItemFrame lagged on externalAbove, a pointer on the seam at builtIn's top band
        // still picks builtIn rather than the bottom edge of externalAbove.
        let lagged = CGRect(x: 1900, y: 2533, width: 34, height: 24)
        let laggedAnchor = try #require(MenuBarPlacement.anchor(
            screens: [externalAbove, builtIn],
            statusItemFrame: lagged,
            mouseLocation: CGPoint(x: 1217, y: 1117)
        ))
        #expect(laggedAnchor.screen == builtIn)
        #expect(laggedAnchor.topY == 1084 - MenuBarPlacement.gap)
    }

    @Test func handlesReplicantLagWhenStatusWindowStillReportsPrimaryMonitor() throws {
        let stalePrimaryStatus = CGRect(x: 1217, y: 1084, width: 34, height: 33)
        let anchor = try #require(MenuBarPlacement.anchor(
            screens: [builtIn, externalRight],
            statusItemFrame: stalePrimaryStatus,
            mouseLocation: CGPoint(x: 3800, y: 1428)
        ))
        let frame = MenuBarPlacement.frame(for: anchor, contentSize: CGSize(width: 368, height: 273))
        #expect(anchor.screen == externalRight)
        #expect(frame.maxY == 1415 - MenuBarPlacement.gap)
        #expect(frame.midX == 3800)
    }

    @Test func respectsAutoHiddenAndFullscreenMenuBar() throws {
        let fullscreenBuiltIn = ScreenMetrics(
            frame: CGRect(x: 0, y: 0, width: 1728, height: 1117),
            visibleFrame: CGRect(x: 0, y: 0, width: 1728, height: 1117),
            safeAreaTop: 33
        )
        let slidDownStatus = CGRect(x: 1217, y: 1084, width: 34, height: 33)
        let anchor = try #require(MenuBarPlacement.anchor(
            screens: [fullscreenBuiltIn],
            statusItemFrame: slidDownStatus,
            mouseLocation: CGPoint(x: 1234, y: 1100)
        ))
        let frame = MenuBarPlacement.frame(for: anchor, contentSize: CGSize(width: 368, height: 273))
        #expect(frame.maxY == 1084 - MenuBarPlacement.gap)

        // Fallback when statusItemFrame is unavailable on an auto-hidden notched screen.
        let fallbackAnchor = try #require(MenuBarPlacement.anchor(
            screens: [fullscreenBuiltIn],
            statusItemFrame: nil,
            mouseLocation: CGPoint(x: 1234, y: 1100),
            menuBarThickness: 24
        ))
        #expect(fallbackAnchor.topY == 1117 - 33 - MenuBarPlacement.gap)
    }

    @Test func growingAndShrinkingContentKeepsTopEdgePinnedBelowMenuBar() throws {
        let status = CGRect(x: 1217, y: 1084, width: 34, height: 33)
        let anchor = try #require(MenuBarPlacement.anchor(
            screens: [builtIn],
            statusItemFrame: status,
            mouseLocation: CGPoint(x: 1234, y: 1100)
        ))

        let idle = MenuBarPlacement.frame(for: anchor, contentSize: CGSize(width: 368, height: 273))
        let backingUp = MenuBarPlacement.frame(for: anchor, contentSize: CGSize(width: 368, height: 464))
        let shrunk = MenuBarPlacement.frame(for: anchor, contentSize: CGSize(width: 368, height: 273))

        #expect(idle.maxY == 1084 - MenuBarPlacement.gap)
        #expect(backingUp.maxY == idle.maxY)
        #expect(shrunk.maxY == idle.maxY)
        #expect(backingUp.height == 464)
        #expect(shrunk == idle)
    }

    @Test func clampsHeightOnShortDisplayAndSupportsKeyboardOpen() throws {
        let shortScreen = ScreenMetrics(
            frame: CGRect(x: 0, y: 0, width: 1024, height: 400),
            visibleFrame: CGRect(x: 0, y: 0, width: 1024, height: 376),
            safeAreaTop: 0
        )
        let status = CGRect(x: 600, y: 376, width: 34, height: 24)
        let anchor = try #require(MenuBarPlacement.anchor(
            screens: [shortScreen],
            statusItemFrame: status,
            mouseLocation: nil
        ))
        let frame = MenuBarPlacement.frame(for: anchor, contentSize: CGSize(width: 368, height: 464))
        #expect(frame.maxY == 376 - MenuBarPlacement.gap)
        #expect(frame.minY == MenuBarPlacement.margin)
        #expect(frame.height == 376 - MenuBarPlacement.gap - MenuBarPlacement.margin)
    }
}
