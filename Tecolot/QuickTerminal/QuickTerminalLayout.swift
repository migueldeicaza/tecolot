//
//  QuickTerminalLayout.swift
//  Tecolot
//
//  Pure, display-independent geometry for positioning, sliding, rounding, and
//  edge-resizing the Quick Terminal panel.
//

import AppKit
import QuartzCore

nonisolated struct QuickTerminalScreenGeometry: Equatable, Sendable {
    let frame: CGRect
    let visibleFrame: CGRect
    let safeTopInset: CGFloat

    init(frame: CGRect, visibleFrame: CGRect, safeTopInset: CGFloat = 0) {
        self.frame = frame
        self.visibleFrame = visibleFrame
        self.safeTopInset = safeTopInset
    }

    @MainActor
    init(screen: NSScreen) {
        frame = screen.frame
        visibleFrame = screen.visibleFrame
        safeTopInset = screen.safeAreaInsets.top
    }
}

nonisolated enum QuickTerminalLayout {
    static let defaultMinSize = CGSize(width: 320, height: 180)
    static let cornerRadius: CGFloat = 12
    /// Concentric outer radius around Comfortable pane cards (card radius + card spacing).
    static let comfortableCornerRadius: CGFloat = PaneCardGeometry.radius + GlobalAppearanceSettings.cardSpacing
    static let allCorners: CACornerMask = [
        .layerMinXMinYCorner,
        .layerMaxXMinYCorner,
        .layerMinXMaxYCorner,
        .layerMaxXMaxYCorner,
    ]

    /// Computes the anchored panel frame in screen coordinates (bottom-left origin).
    static func panelFrame(
        edge: QuickTerminalEdge,
        widthFraction: Double,
        heightFraction: Double,
        in screen: QuickTerminalScreenGeometry,
        minSize: CGSize = defaultMinSize
    ) -> CGRect {
        let visible = screen.visibleFrame
        guard visible.width > 0, visible.height > 0 else {
            return CGRect(origin: .zero, size: minSize)
        }

        let clampedW = QuickTerminalSettings.clampFraction(widthFraction)
        let clampedH = QuickTerminalSettings.clampFraction(heightFraction)

        let effectiveMinWidth = min(minSize.width, visible.width)
        let effectiveMinHeight = min(minSize.height, visible.height)

        let width = round(min(visible.width, max(effectiveMinWidth, visible.width * clampedW)))
        let height = round(min(visible.height, max(effectiveMinHeight, visible.height * clampedH)))

        let origin: CGPoint
        switch edge {
        case .top:
            let x = round(visible.minX + (visible.width - width) / 2)
            let y = round(visible.maxY - height)
            origin = CGPoint(x: x, y: y)
        case .bottom:
            let x = round(visible.minX + (visible.width - width) / 2)
            let y = round(visible.minY)
            origin = CGPoint(x: x, y: y)
        case .left:
            let x = round(visible.minX)
            let y = round(visible.minY + (visible.height - height) / 2)
            origin = CGPoint(x: x, y: y)
        case .right:
            let x = round(visible.maxX - width)
            let y = round(visible.minY + (visible.height - height) / 2)
            origin = CGPoint(x: x, y: y)
        }

        return CGRect(origin: origin, size: CGSize(width: width, height: height))
    }

    /// Translation vector applied to the inner layer when hidden (in AppKit non-flipped layer coordinates: +Y is up).
    static func slideOffset(for edge: QuickTerminalEdge, size: CGSize) -> CGPoint {
        switch edge {
        case .top:
            CGPoint(x: 0, y: size.height)
        case .bottom:
            CGPoint(x: 0, y: -size.height)
        case .left:
            CGPoint(x: -size.width, y: 0)
        case .right:
            CGPoint(x: size.width, y: 0)
        }
    }

    /// Rounds all four corners so the floating panel stays concentric with Tecolot's
    /// rounded pane cards and macOS's translucent menu bar on every edge.
    static func cornerMask(for edge: QuickTerminalEdge, widthFraction: Double = 1.0, heightFraction: Double = 1.0) -> CACornerMask {
        _ = (edge, widthFraction, heightFraction)
        return allCorners
    }

    /// Re-anchors a resized frame against the pinned edge and clamps within `screen.visibleFrame`.
    static func anchorFrame(
        _ proposed: CGRect,
        edge: QuickTerminalEdge,
        in screen: QuickTerminalScreenGeometry,
        minSize: CGSize = defaultMinSize
    ) -> CGRect {
        let visible = screen.visibleFrame
        guard visible.width > 0, visible.height > 0 else {
            return proposed
        }
        let effectiveMinW = min(minSize.width, visible.width)
        let effectiveMinH = min(minSize.height, visible.height)
        let width = round(min(visible.width, max(effectiveMinW, proposed.width)))
        let height = round(min(visible.height, max(effectiveMinH, proposed.height)))

        switch edge {
        case .top:
            let x = round(visible.minX + (visible.width - width) / 2)
            return CGRect(x: x, y: round(visible.maxY - height), width: width, height: height)
        case .bottom:
            let x = round(visible.minX + (visible.width - width) / 2)
            return CGRect(x: x, y: round(visible.minY), width: width, height: height)
        case .left:
            let y = round(visible.minY + (visible.height - height) / 2)
            return CGRect(x: round(visible.minX), y: y, width: width, height: height)
        case .right:
            let y = round(visible.minY + (visible.height - height) / 2)
            return CGRect(x: round(visible.maxX - width), y: y, width: width, height: height)
        }
    }

    /// Converts a panel frame back into clamped width/height display fractions.
    static func fractions(
        from frame: CGRect,
        in screen: QuickTerminalScreenGeometry
    ) -> (width: Double, height: Double) {
        let visible = screen.visibleFrame
        guard visible.width > 0, visible.height > 0 else {
            return (QuickTerminalSettings.widthFractionDefault, QuickTerminalSettings.heightFractionDefault)
        }
        let width = QuickTerminalSettings.clampFraction(Double(frame.width / visible.width))
        let height = QuickTerminalSettings.clampFraction(Double(frame.height / visible.height))
        return (width, height)
    }

    /// Resolves the target `NSScreen` for the configured `QuickTerminalScreenTarget`.
    @MainActor
    static func resolveScreen(
        for target: QuickTerminalScreenTarget,
        mouseLocation: NSPoint = NSEvent.mouseLocation,
        screens: [NSScreen] = NSScreen.screens,
        mainScreen: NSScreen? = NSScreen.main
    ) -> NSScreen? {
        switch target {
        case .mouse:
            return screens.first { NSMouseInRect(mouseLocation, $0.frame, false) }
                ?? mainScreen
                ?? screens.first
        case .activeWindow:
            return mainScreen ?? screens.first
        case .primary:
            return screens.first ?? mainScreen
        }
    }
}
