import AppKit
import QuartzCore
import Testing
@testable import Tecolot

@Suite("QuickTerminalLayout")
struct QuickTerminalLayoutTests {
    private let mainDisplay = QuickTerminalScreenGeometry(
        frame: CGRect(x: 0, y: 0, width: 1440, height: 900),
        visibleFrame: CGRect(x: 0, y: 60, width: 1440, height: 810),
        safeTopInset: 30
    )

    private let secondaryDisplay = QuickTerminalScreenGeometry(
        frame: CGRect(x: -1920, y: 120, width: 1920, height: 1080),
        visibleFrame: CGRect(x: -1920, y: 120, width: 1920, height: 1055),
        safeTopInset: 0
    )

    @Test func topEdgeAnchorsBelowMenuBarAndCentersHorizontally() {
        let frame = QuickTerminalLayout.panelFrame(
            edge: .top,
            widthFraction: 0.8,
            heightFraction: 0.5,
            in: mainDisplay
        )
        #expect(frame.width == 1152)
        #expect(frame.height == 405)
        #expect(frame.maxY == mainDisplay.visibleFrame.maxY)
        #expect(frame.midX == mainDisplay.visibleFrame.midX)
    }

    @Test func bottomEdgeAnchorsAboveDock() {
        let frame = QuickTerminalLayout.panelFrame(
            edge: .bottom,
            widthFraction: 1.0,
            heightFraction: 0.4,
            in: mainDisplay
        )
        #expect(frame.minY == mainDisplay.visibleFrame.minY)
        #expect(frame.width == mainDisplay.visibleFrame.width)
        #expect(frame.height == 324)
    }

    @Test func leftAndRightEdgesWorkOnNegativeOriginSecondaryDisplay() {
        let left = QuickTerminalLayout.panelFrame(
            edge: .left,
            widthFraction: 0.45,
            heightFraction: 1.0,
            in: secondaryDisplay
        )
        #expect(left.minX == secondaryDisplay.visibleFrame.minX)
        #expect(left.height == secondaryDisplay.visibleFrame.height)
        #expect(left.width == 864)

        let right = QuickTerminalLayout.panelFrame(
            edge: .right,
            widthFraction: 0.35,
            heightFraction: 0.8,
            in: secondaryDisplay
        )
        #expect(right.maxX == secondaryDisplay.visibleFrame.maxX)
        #expect(abs(right.midY - secondaryDisplay.visibleFrame.midY) <= 0.5)
        #expect(right.width == 672)
    }

    @Test func clampsToMinimumSizeAndVisibleBounds() {
        let tiny = QuickTerminalScreenGeometry(
            frame: CGRect(x: 0, y: 0, width: 400, height: 260),
            visibleFrame: CGRect(x: 0, y: 0, width: 400, height: 240)
        )
        let frame = QuickTerminalLayout.panelFrame(
            edge: .top,
            widthFraction: 0.05,
            heightFraction: 0.05,
            in: tiny
        )
        #expect(frame.width == QuickTerminalLayout.defaultMinSize.width)
        #expect(frame.height == QuickTerminalLayout.defaultMinSize.height)
        #expect(frame.maxY == tiny.visibleFrame.maxY)
    }

    @Test func anchorFrameKeepsPinnedEdgeFixedAndRoundTripsFractions() {
        let proposed = CGRect(x: 20, y: 200, width: 1440, height: 500)
        let anchored = QuickTerminalLayout.anchorFrame(proposed, edge: .top, in: mainDisplay)
        #expect(anchored.maxY == mainDisplay.visibleFrame.maxY)
        #expect(anchored.height == 500)

        let fractions = QuickTerminalLayout.fractions(from: anchored, in: mainDisplay)
        #expect(abs(fractions.width - 1.0) < 0.001)
        #expect(abs(fractions.height - Double(500.0 / 810.0)) < 0.001)
    }

    @Test func slideOffsetsAndCornerMasksMatchPinnedEdge() {
        let size = CGSize(width: 800, height: 400)
        #expect(QuickTerminalLayout.slideOffset(for: .top, size: size) == CGPoint(x: 0, y: 400))
        #expect(QuickTerminalLayout.slideOffset(for: .bottom, size: size) == CGPoint(x: 0, y: -400))
        #expect(QuickTerminalLayout.slideOffset(for: .left, size: size) == CGPoint(x: -800, y: 0))
        #expect(QuickTerminalLayout.slideOffset(for: .right, size: size) == CGPoint(x: 800, y: 0))

        #expect(QuickTerminalLayout.cornerMask(for: .top) == QuickTerminalLayout.allCorners)
        #expect(QuickTerminalLayout.cornerMask(for: .bottom) == QuickTerminalLayout.allCorners)
        #expect(QuickTerminalLayout.cornerMask(for: .left) == QuickTerminalLayout.allCorners)
        #expect(QuickTerminalLayout.cornerMask(for: .right) == QuickTerminalLayout.allCorners)
        #expect(QuickTerminalLayout.comfortableCornerRadius == PaneCardGeometry.radius + GlobalAppearanceSettings.cardSpacing)
    }
}
