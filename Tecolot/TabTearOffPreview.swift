import AppKit
import QuartzCore
import SwiftTerm

/// Dimmed non-overlapping return placeholder kept at the dragged tab's resting slot
/// while the tab is pulled out into the floating tear-off preview panel.
@MainActor
final class DetachedTabPlaceholderView: NSView {
    private let pill = NSView()
    private let iconView = NSImageView()
    private let titleField = NSTextField(labelWithString: "")
    private let returnGlyph = NSImageView()

    override var isFlipped: Bool {
        true
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        setAccessibilityElement(false)

        pill.wantsLayer = true
        pill.layer?.cornerRadius = 16
        pill.setAccessibilityElement(false)
        addSubview(pill)

        iconView.wantsLayer = true
        iconView.alphaValue = 0.42
        iconView.setAccessibilityElement(false)
        addSubview(iconView)

        titleField.lineBreakMode = .byTruncatingTail
        titleField.isSelectable = false
        titleField.textColor = .secondaryLabelColor
        titleField.alphaValue = 0.55
        titleField.setAccessibilityElement(false)
        addSubview(titleField)

        returnGlyph.image = NSImage(systemSymbolName: "arrow.uturn.left", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 11, weight: .medium))
        returnGlyph.contentTintColor = .secondaryLabelColor
        returnGlyph.alphaValue = 0.72
        returnGlyph.setAccessibilityElement(false)
        addSubview(returnGlyph)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    func configure(
        tab: TerminalTab,
        preferences: TabStripPreferences,
        appearance: NSAppearance,
        scale: CGFloat
    ) {
        let dark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        pill.layer?.backgroundColor = NSColor.labelColor
            .withAlphaComponent(dark ? 0.055 : 0.035).cgColor
        pill.layer?.borderColor = NSColor.labelColor
            .withAlphaComponent(dark ? 0.14 : 0.10).cgColor
        pill.layer?.borderWidth = 1

        let fontSize = SidebarPreferences().textSize
        titleField.font = .systemFont(ofSize: fontSize, weight: .regular)
        titleField.stringValue = tab.title

        let iconCount = min(3, min(preferences.iconCount, tab.loadedWorkspace?.controllers.count ?? 0))
        if let workspace = tab.loadedWorkspace, iconCount > 0 {
            iconView.image = TerminalTabIconStack.image(
                workspace: workspace,
                preferences: preferences,
                selected: false,
                appearance: appearance,
                scale: scale,
                showsProgress: false,
                vertical: true
            )
            iconView.isHidden = false
        } else {
            iconView.image = nil
            iconView.isHidden = true
        }
        needsLayout = true
    }

    override func layout() {
        super.layout()
        pill.frame = bounds.insetBy(dx: 0, dy: 1)
        let compact = bounds.width < 92
        let showIcon = !iconView.isHidden && !compact
        iconView.alphaValue = showIcon ? 0.42 : 0
        iconView.frame = NSRect(x: 9, y: 4, width: showIcon ? 24 : 0, height: 24)
        let textStart: CGFloat = showIcon ? 38 : 11
        let textWidth = max(0, bounds.width - textStart - 30)
        titleField.isHidden = textWidth < 12
        titleField.frame = NSRect(x: textStart, y: 7, width: textWidth, height: 18)
        if bounds.width < 46 {
            returnGlyph.frame = NSRect(x: (bounds.width - 15) / 2, y: 9, width: 15, height: 14)
        } else {
            returnGlyph.frame = NSRect(x: bounds.width - 25, y: 9, width: 15, height: 14)
        }
    }
}

/// Borderless, non-activating floating panel that renders the live detached-window preview.
@MainActor
final class TabTearOffPanel: NSPanel {
    init(contentRect: NSRect) {
        super.init(
            contentRect: contentRect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        ignoresMouseEvents = true
        level = .floating
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        hidesOnDeactivate = true
        isReleasedWhenClosed = false
        setAccessibilityElement(false)
    }

    override var canBecomeKey: Bool {
        false
    }

    override var canBecomeMain: Bool {
        false
    }
}

/// Flipped container view so top-down layout coordinates match `TabTearOffPreviewView`.
@MainActor
final class FlippedPreviewContainer: NSView {
    override var isFlipped: Bool {
        true
    }
}

/// Renders the rounded floating window card: header (icon + title) above a scaled
/// terminal workspace snapshot (or themed miniature card for dormant/unmounted tabs).
@MainActor
final class TabTearOffPreviewView: NSView {
    private let card = FlippedPreviewContainer()
    let iconView = NSImageView()
    let titleField = NSTextField(labelWithString: "")
    let bodyContainer = FlippedPreviewContainer()
    private let snapshotView = NSImageView()
    private let placeholderHeader = FlippedPreviewContainer()
    private let placeholderTitle = NSTextField(labelWithString: "")
    private var isCompactChip = false

    override var isFlipped: Bool {
        true
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        setAccessibilityElement(false)

        card.wantsLayer = true
        card.layer?.cornerRadius = 14
        card.layer?.masksToBounds = true
        card.layer?.borderWidth = 1
        addSubview(card)

        iconView.wantsLayer = true
        card.addSubview(iconView)

        titleField.font = .systemFont(ofSize: 13, weight: .medium)
        titleField.textColor = .labelColor
        titleField.lineBreakMode = .byTruncatingTail
        titleField.isSelectable = false
        card.addSubview(titleField)

        bodyContainer.wantsLayer = true
        bodyContainer.layer?.cornerRadius = 10
        bodyContainer.layer?.masksToBounds = true
        bodyContainer.layer?.borderWidth = 0.5
        card.addSubview(bodyContainer)

        snapshotView.imageScaling = .scaleAxesIndependently
        snapshotView.imageAlignment = .alignTopLeft
        bodyContainer.addSubview(snapshotView)

        placeholderHeader.wantsLayer = true
        bodyContainer.addSubview(placeholderHeader)

        placeholderTitle.font = .systemFont(ofSize: 10, weight: .medium)
        placeholderTitle.textColor = .secondaryLabelColor
        placeholderTitle.lineBreakMode = .byTruncatingTail
        placeholderTitle.isSelectable = false
        placeholderHeader.addSubview(placeholderTitle)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    func configure(
        tab: TerminalTab,
        snapshot: NSImage?,
        chrome: TabStripChrome,
        theme: TerminalTheme?,
        appearance: NSAppearance,
        preferences: TabStripPreferences,
        scale: CGFloat,
        compactChip: Bool = false
    ) {
        self.appearance = appearance
        self.isCompactChip = compactChip
        let dark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        card.layer?.cornerRadius = compactChip ? 12 : 14
        card.layer?.backgroundColor = chrome.bar.cgColor
        card.layer?.borderColor = NSColor.labelColor.withAlphaComponent(dark ? 0.16 : 0.10).cgColor

        titleField.stringValue = tab.title
        let iconCount = min(3, min(preferences.iconCount, tab.loadedWorkspace?.controllers.count ?? 0))
        if let workspace = tab.loadedWorkspace, iconCount > 0 {
            iconView.image = TerminalTabIconStack.image(
                workspace: workspace,
                preferences: preferences,
                selected: true,
                appearance: appearance,
                scale: scale,
                showsProgress: false,
                vertical: true
            )
            iconView.isHidden = false
        } else {
            iconView.image = nil
            iconView.isHidden = true
        }

        bodyContainer.isHidden = compactChip
        if !compactChip {
            let terminalBackground = TerminalWindowAppearance.background(theme: theme, opacity: 1)
            bodyContainer.layer?.backgroundColor = terminalBackground.cgColor
            bodyContainer.layer?.borderColor = chrome.hairline.cgColor

            if let snapshot {
                snapshotView.image = snapshot
                snapshotView.isHidden = false
                placeholderHeader.isHidden = true
            } else {
                snapshotView.image = nil
                snapshotView.isHidden = true
                placeholderHeader.isHidden = false
                placeholderHeader.layer?.backgroundColor = chrome.selection.withAlphaComponent(0.65).cgColor
                placeholderTitle.stringValue = tab.title
            }
        } else {
            snapshotView.image = nil
            snapshotView.isHidden = true
            placeholderHeader.isHidden = true
        }
        needsLayout = true
    }

    override func layout() {
        super.layout()
        card.frame = bounds
        let hasIcon = !iconView.isHidden
        let iconY: CGFloat = isCompactChip ? max(0, floor((bounds.height - 24) / 2)) : 7
        let titleY: CGFloat = isCompactChip ? max(0, floor((bounds.height - 18) / 2)) : 10
        iconView.frame = NSRect(x: 11, y: iconY, width: hasIcon ? 24 : 0, height: 24)
        let titleStart: CGFloat = hasIcon ? 41 : 14
        titleField.frame = NSRect(x: titleStart, y: titleY, width: max(0, bounds.width - titleStart - 12), height: 18)

        guard !isCompactChip else {
            return
        }
        let bodyRect = NSRect(
            x: 8,
            y: 38,
            width: max(0, bounds.width - 16),
            height: max(0, bounds.height - 46)
        )
        bodyContainer.frame = bodyRect
        snapshotView.frame = bodyContainer.bounds
        placeholderHeader.frame = NSRect(x: 0, y: 0, width: bodyContainer.bounds.width, height: 22)
        placeholderTitle.frame = NSRect(x: 8, y: 4, width: max(0, bodyContainer.bounds.width - 16), height: 14)
    }
}

/// Manages lifecycle, snapshotting, morph animations, and screen positioning for
/// the floating detached-window tear-off preview panel.
@MainActor
final class TabTearOffPreviewController {
    nonisolated enum Style: Equatable, Sendable {
        /// Full scaled terminal window card shown when releasing over empty space opens a new window.
        case windowPreview
        /// Compact floating tab chip shown when dragging a sole tab across windows (no new window on desktop drop).
        case tabChip
    }

    private var panel: TabTearOffPanel?
    private var previewView: TabTearOffPreviewView?
    private(set) var currentStyle: Style = .windowPreview
    private(set) var targetSize: NSSize = NSSize(width: 340, height: 360)
    private(set) var grabOffsetX: CGFloat = 100
    private var latestPointerScreenPoint: NSPoint = .zero
    private var isMorphingIn = false
    private var generation = 0

    var isVisible: Bool {
        panel?.isVisible == true
    }

    var isShowingWindowPreview: Bool {
        isVisible && currentStyle == .windowPreview
    }

    var currentFrame: NSRect? {
        panel?.frame
    }

    /// Renders a crisp Retina preview of a live tab's workspace (including split panes,
    /// pane headers, and live Metal/CoreGraphics terminal cells) without ever waking a dormant tab.
    static func captureSnapshot(
        for tab: TerminalTab,
        targetBodySize: NSSize = NSSize(width: 344, height: 374),
        chrome: TabStripChrome? = nil,
        theme: TerminalTheme? = nil,
        scale: CGFloat = 2
    ) -> NSImage? {
        guard let workspace = tab.loadedWorkspace,
              targetBodySize.width > 8,
              targetBodySize.height > 8
        else {
            return nil
        }

        let effectiveScale = max(1, min(3, scale))
        let pixelWidth = max(1, Int(ceil(targetBodySize.width * effectiveScale)))
        let pixelHeight = max(1, Int(ceil(targetBodySize.height * effectiveScale)))
        guard let cgContext = CGContext(
            data: nil,
            width: pixelWidth,
            height: pixelHeight,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return nil
        }

        cgContext.translateBy(x: 0, y: CGFloat(pixelHeight))
        cgContext.scaleBy(x: effectiveScale, y: -effectiveScale)

        let nsContext = NSGraphicsContext(cgContext: cgContext, flipped: true)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = nsContext
        defer { NSGraphicsContext.restoreGraphicsState() }

        let bounds = NSRect(origin: .zero, size: targetBodySize)
        let backdrop = chrome?.bar ?? TerminalWindowAppearance.background(theme: theme, opacity: 1)
        backdrop.setFill()
        bounds.fill()

        let paneRects = layoutPaneRects(
            workspace: workspace,
            hostView: tab.loadedHostView,
            in: bounds
        )
        let multiPane = paneRects.count > 1
        let fallbackBg = TerminalWindowAppearance.background(theme: theme, opacity: 1)
        let cornerRadius: CGFloat = multiPane ? 7 : 0

        for (controller, paneRect) in paneRects {
            drawPanePreview(
                controller: controller,
                in: paneRect,
                cornerRadius: cornerRadius,
                fallbackBackground: fallbackBg,
                chrome: chrome,
                effectiveScale: effectiveScale
            )
        }

        guard let cgImage = cgContext.makeImage() else {
            return nil
        }
        return NSImage(cgImage: cgImage, size: targetBodySize)
    }

    private static func layoutPaneRects(
        workspace: TerminalPaneWorkspace,
        hostView: TerminalPaneHostView?,
        in bounds: NSRect
    ) -> [(TerminalSessionController, NSRect)] {
        if let zoomedID = workspace.zoomedControllerID,
           let zoomed = workspace.controllers.first(where: { $0.id == zoomedID }) {
            return [(zoomed, bounds)]
        }
        var result: [(TerminalSessionController, NSRect)] = []
        let gap: CGFloat = 4

        func walk(_ node: TerminalPaneNode, rect: NSRect) {
            switch node.content {
            case .terminal(let controller):
                result.append((controller, rect))
            case .split(let orientation, let first, let second):
                let fraction = min(0.85, max(0.15, hostView?.dividerFraction(for: node.id) ?? 0.5))
                switch orientation {
                case .vertical:
                    let available = max(0, rect.width - gap)
                    let firstW = floor(available * fraction)
                    let secondW = max(0, available - firstW)
                    walk(first, rect: NSRect(x: rect.minX, y: rect.minY, width: firstW, height: rect.height))
                    walk(second, rect: NSRect(x: rect.minX + firstW + gap, y: rect.minY, width: secondW, height: rect.height))
                case .horizontal:
                    let available = max(0, rect.height - gap)
                    let firstH = floor(available * fraction)
                    let secondH = max(0, available - firstH)
                    walk(first, rect: NSRect(x: rect.minX, y: rect.minY, width: rect.width, height: firstH))
                    walk(second, rect: NSRect(x: rect.minX, y: rect.minY + firstH + gap, width: rect.width, height: secondH))
                }
            }
        }

        walk(workspace.root, rect: bounds)
        return result
    }

    private static func drawPanePreview(
        controller: TerminalSessionController,
        in paneRect: NSRect,
        cornerRadius: CGFloat,
        fallbackBackground: NSColor,
        chrome: TabStripChrome?,
        effectiveScale: CGFloat
    ) {
        guard paneRect.width > 4, paneRect.height > 4 else {
            return
        }
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }

        let clipPath = cornerRadius > 0
            ? NSBezierPath(roundedRect: paneRect, xRadius: cornerRadius, yRadius: cornerRadius)
            : NSBezierPath(rect: paneRect)
        clipPath.addClip()

        let snapshot = controller.viewportContentSnapshot()
        let defaultBg: NSColor = controller.surface?.nativeBackgroundColor
            ?? snapshot?.backgroundColor.map(nsColor(from:))
            ?? fallbackBackground
        let defaultFg: NSColor = controller.surface?.nativeForegroundColor
            ?? snapshot?.foregroundColor.map(nsColor(from:))
            ?? .labelColor

        defaultBg.setFill()
        paneRect.fill()

        // Miniature pane header bar.
        let headerHeight: CGFloat = min(16, max(0, paneRect.height * 0.2))
        if headerHeight >= 11 {
            let headerRect = NSRect(x: paneRect.minX, y: paneRect.minY, width: paneRect.width, height: headerHeight)
            let isDarkBg = (defaultBg.usingColorSpace(.sRGB)?.brightnessComponent ?? 0.5) < 0.5
            let headerTint = isDarkBg ? NSColor.white.withAlphaComponent(0.05) : NSColor.black.withAlphaComponent(0.035)
            headerTint.setFill()
            headerRect.fill()

            let separator = isDarkBg ? NSColor.white.withAlphaComponent(0.08) : NSColor.black.withAlphaComponent(0.07)
            separator.setFill()
            NSRect(x: headerRect.minX, y: headerRect.maxY - 0.5, width: headerRect.width, height: 0.5).fill()

            let title = controller.panePresentation.title
            let titleAttrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 8.5, weight: .medium),
                .foregroundColor: defaultFg.withAlphaComponent(0.68),
            ]
            let titleRect = NSRect(
                x: headerRect.minX + 6,
                y: headerRect.minY + max(1, (headerHeight - 11) / 2),
                width: max(0, headerRect.width - 12),
                height: 11
            )
            (title as NSString).draw(in: titleRect, withAttributes: titleAttrs)
        }

        if let snapshot, snapshot.dimensions.cols > 0, snapshot.dimensions.rows > 0 {
            let padX: CGFloat = 5
            let padY: CGFloat = 4
            let contentRect = NSRect(
                x: paneRect.minX + padX,
                y: paneRect.minY + headerHeight + padY,
                width: max(0, paneRect.width - padX * 2),
                height: max(0, paneRect.height - headerHeight - padY * 2)
            )
            drawTerminalSnapshot(
                snapshot,
                in: contentRect,
                defaultForeground: defaultFg,
                defaultBackground: defaultBg,
                scale: effectiveScale
            )
        }

        if cornerRadius > 0 {
            (chrome?.hairline ?? defaultFg.withAlphaComponent(0.14)).setStroke()
            clipPath.lineWidth = 0.75
            clipPath.stroke()
        }
    }

    private static func drawTerminalSnapshot(
        _ snapshot: TerminalContentSnapshot,
        in rect: NSRect,
        defaultForeground: NSColor,
        defaultBackground: NSColor,
        scale: CGFloat
    ) {
        guard rect.width > 4, rect.height > 4 else {
            return
        }
        let cols = max(1, snapshot.dimensions.cols)
        let rows = max(1, snapshot.dimensions.rows)
        let cellW = rect.width / CGFloat(cols)
        let cellH = rect.height / CGFloat(rows)
        let palette = snapshot.palette
        let maxRows = min(rows, snapshot.rows.count)
        let cgContext = NSGraphicsContext.current?.cgContext

        func snap(_ value: CGFloat) -> CGFloat {
            round(value * scale) / scale
        }

        // Pass 1: Fill all cell backgrounds snapped to exact device-pixel edges with
        // anti-aliasing disabled so adjacent rows and columns share integer pixel borders
        // with zero hairline seams and never clip descenders from the row above.
        cgContext?.saveGState()
        cgContext?.setShouldAntialias(false)
        for rowIndex in 0..<maxRows {
            let row = snapshot.rows[rowIndex]
            let y0 = snap(rect.minY + CGFloat(rowIndex) * cellH)
            let y1 = snap(rect.minY + CGFloat(rowIndex + 1) * cellH)
            guard y0 < rect.maxY, y1 > y0 else {
                continue
            }
            let cells = row.cells
            let limit = min(cols, cells.count)
            var col = 0
            while col < limit {
                let cell = cells[col]
                if cell.width == 0 {
                    col += 1
                    continue
                }
                let (_, bg) = resolvedColors(
                    for: cell.attribute,
                    palette: palette,
                    defaultForeground: defaultForeground,
                    defaultBackground: defaultBackground
                )
                var runEnd = col + max(1, cell.width)
                while runEnd < limit {
                    let next = cells[runEnd]
                    if next.width == 0 {
                        runEnd += 1
                        continue
                    }
                    let (_, nextBg) = resolvedColors(
                        for: next.attribute,
                        palette: palette,
                        defaultForeground: defaultForeground,
                        defaultBackground: defaultBackground
                    )
                    if nextBg != bg {
                        break
                    }
                    runEnd += max(1, next.width)
                }
                if let bg {
                    let x0 = snap(rect.minX + CGFloat(col) * cellW)
                    let x1 = snap(rect.minX + CGFloat(runEnd) * cellW)
                    if x1 > x0 {
                        bg.setFill()
                        NSRect(x: x0, y: y0, width: x1 - x0, height: y1 - y0).fill()
                    }
                }
                col = runEnd
            }
        }
        cgContext?.restoreGState()

        // Pass 2: Draw text runs using native monospace metrics scaled cleanly to the grid
        // so columns and box-drawing borders align straight across every row.
        let refFontSize: CGFloat = 12
        let regularFont = NSFont.monospacedSystemFont(ofSize: refFontSize, weight: .regular)
        let boldFont = NSFont.monospacedSystemFont(ofSize: refFontSize, weight: .bold)
        let refCellW = max(1, ("M" as NSString).size(withAttributes: [.font: regularFont]).width)
        let refCellH = max(1, ceil(regularFont.ascender - regularFont.descender + regularFont.leading))
        let scaleX = rect.width / (CGFloat(cols) * refCellW)
        let scaleY = rect.height / (CGFloat(rows) * refCellH)

        cgContext?.saveGState()
        cgContext?.setShouldAntialias(true)
        cgContext?.translateBy(x: rect.minX, y: rect.minY)
        cgContext?.scaleBy(x: scaleX, y: scaleY)

        for rowIndex in 0..<maxRows {
            let row = snapshot.rows[rowIndex]
            let rowY = CGFloat(rowIndex) * refCellH
            let cells = row.cells
            let limit = min(cols, cells.count)
            var col = 0
            while col < limit {
                let cell = cells[col]
                if cell.width == 0 {
                    col += 1
                    continue
                }
                let attr = cell.attribute
                if attr.style.contains(.invisible) {
                    col += max(1, cell.width)
                    continue
                }
                let (fg, _) = resolvedColors(
                    for: attr,
                    palette: palette,
                    defaultForeground: defaultForeground,
                    defaultBackground: defaultBackground
                )

                var runEnd = col + max(1, cell.width)
                var text = cell.isBlank ? " " : cell.text
                var hasNonSpace = !cell.isBlank && cell.text != " "

                // Break runs around wide characters (> 1 col) so following columns stay locked to the grid.
                if cell.width <= 1 {
                    while runEnd < limit {
                        let next = cells[runEnd]
                        if next.width == 0 {
                            runEnd += 1
                            continue
                        }
                        if next.width > 1 || next.attribute != attr {
                            break
                        }
                        let piece = next.isBlank ? " " : next.text
                        if piece != " " {
                            hasNonSpace = true
                        }
                        text.append(piece)
                        runEnd += 1
                    }
                }

                if hasNonSpace {
                    let font = attr.style.contains(.bold) ? boldFont : regularFont
                    let color = attr.style.contains(.dim) ? fg.withAlphaComponent(fg.alphaComponent * 0.62) : fg
                    let attrs: [NSAttributedString.Key: Any] = [
                        .font: font,
                        .foregroundColor: color,
                    ]
                    (text as NSString).draw(at: NSPoint(x: CGFloat(col) * refCellW, y: rowY), withAttributes: attrs)
                }
                col = runEnd
            }
        }
        cgContext?.restoreGState()

        // Draw subtle cursor block at the active cursor position.
        let cursorScreenRow = snapshot.cursorRow - snapshot.capturedRange.lowerBound
        if cursorScreenRow >= 0, cursorScreenRow < rows,
           snapshot.cursorColumn >= 0, snapshot.cursorColumn < cols {
            let cx0 = snap(rect.minX + CGFloat(snapshot.cursorColumn) * cellW)
            let cx1 = snap(rect.minX + CGFloat(snapshot.cursorColumn + 1) * cellW)
            let cy0 = snap(rect.minY + CGFloat(cursorScreenRow) * cellH)
            let cy1 = snap(rect.minY + CGFloat(cursorScreenRow + 1) * cellH)
            defaultForeground.withAlphaComponent(0.45).setFill()
            NSRect(x: cx0, y: cy0, width: max(1.5, cx1 - cx0), height: max(2.0, cy1 - cy0)).fill()
        }
    }

    private static func resolvedColors(
        for attribute: Attribute,
        palette: [Color],
        defaultForeground: NSColor,
        defaultBackground: NSColor
    ) -> (fg: NSColor, bg: NSColor?) {
        let inverse = attribute.style.contains(.inverse)
        let fgColor = resolveColor(
            attribute.fg,
            isForeground: true,
            palette: palette,
            defaultForeground: defaultForeground,
            defaultBackground: defaultBackground
        )
        let bgColor = resolveColor(
            attribute.bg,
            isForeground: false,
            palette: palette,
            defaultForeground: defaultForeground,
            defaultBackground: defaultBackground
        )
        if inverse {
            return (bgColor ?? defaultBackground, fgColor ?? defaultForeground)
        }
        return (fgColor ?? defaultForeground, bgColor)
    }

    private static func resolveColor(
        _ color: Attribute.Color,
        isForeground: Bool,
        palette: [Color],
        defaultForeground: NSColor,
        defaultBackground: NSColor
    ) -> NSColor? {
        switch color {
        case .defaultColor:
            return isForeground ? defaultForeground : nil
        case .defaultInvertedColor:
            return isForeground ? defaultBackground : nil
        case .trueColor(let r, let g, let b):
            return NSColor(srgbRed: CGFloat(r) / 255, green: CGFloat(g) / 255, blue: CGFloat(b) / 255, alpha: 1)
        case .ansi256(let code):
            let index = Int(code)
            if index < palette.count {
                return nsColor(from: palette[index])
            }
            return fallbackAnsiColor(code)
        }
    }

    private static func nsColor(from color: Color) -> NSColor {
        NSColor(
            srgbRed: CGFloat(color.red) / 65535,
            green: CGFloat(color.green) / 65535,
            blue: CGFloat(color.blue) / 65535,
            alpha: 1
        )
    }

    private static func fallbackAnsiColor(_ code: UInt8) -> NSColor {
        if code < 16 {
            let table: [UInt32] = [
                0x000000, 0xCD3131, 0x0DBC79, 0xE5E510, 0x2472C8, 0xBC3FBC, 0x11A8CD, 0xE5E5E5,
                0x666666, 0xF14C4C, 0x23D18B, 0xF5F543, 0x3B8EEA, 0xD670D6, 0x29B8DB, 0xFFFFFF,
            ]
            let rgb = table[Int(code)]
            return NSColor(
                srgbRed: CGFloat((rgb >> 16) & 0xFF) / 255,
                green: CGFloat((rgb >> 8) & 0xFF) / 255,
                blue: CGFloat(rgb & 0xFF) / 255,
                alpha: 1
            )
        }
        if code < 232 {
            let n = Int(code) - 16
            let r = n / 36
            let g = (n / 6) % 6
            let b = n % 6
            let levels: [CGFloat] = [0, 95, 135, 175, 215, 255]
            return NSColor(srgbRed: levels[r] / 255, green: levels[g] / 255, blue: levels[b] / 255, alpha: 1)
        }
        let gray = CGFloat(8 + Int(code - 232) * 10) / 255
        return NSColor(srgbRed: gray, green: gray, blue: gray, alpha: 1)
    }

    /// Computes a pleasing preview card size scaled ~0.33x from the source window's aspect ratio.
    static func previewSize(for sourceWindowFrame: NSRect) -> NSSize {
        let baseWidth = sourceWindowFrame.width > 100 ? sourceWindowFrame.width : 1100
        let baseHeight = sourceWindowFrame.height > 100 ? sourceWindowFrame.height : 760
        let scale: CGFloat = 0.33
        let rawWidth = baseWidth * scale
        let rawHeight = baseHeight * scale
        let clampedWidth = min(380, max(280, rawWidth))
        let aspect = baseHeight / max(1, baseWidth)
        let clampedHeight = min(440, max(220, round(clampedWidth * aspect)))
        return NSSize(width: round(clampedWidth), height: max(220, min(440, max(round(rawHeight), clampedHeight))))
    }

    /// Computes the preview panel's screen frame anchored to `pointerScreenPoint`.
    func panelFrame(for pointerScreenPoint: NSPoint) -> NSRect {
        let anchorYFromTop: CGFloat = currentStyle == .tabChip ? targetSize.height / 2 : 20
        let originX = pointerScreenPoint.x - grabOffsetX
        let originY = pointerScreenPoint.y - (targetSize.height - anchorYFromTop)
        return NSRect(x: originX, y: originY, width: targetSize.width, height: targetSize.height)
    }

    /// Computes a clamped top-left point for a newly torn-off window dropped at `dropScreenPoint`.
    static func detachedWindowTopLeft(
        forDropScreenPoint point: NSPoint,
        windowSize: NSSize,
        grabOffsetX: CGFloat,
        visibleScreenFrame: NSRect?
    ) -> NSPoint {
        var topLeft = NSPoint(x: point.x - grabOffsetX, y: point.y + 22)
        if let screen = visibleScreenFrame {
            let minX = screen.minX + 8
            let maxX = max(minX, screen.maxX - min(windowSize.width, screen.width) - 8)
            let maxY = screen.maxY - 4
            let minY = min(maxY, screen.minY + min(windowSize.height, screen.height) + 8)
            topLeft.x = min(maxX, max(minX, topLeft.x))
            topLeft.y = min(maxY, max(minY, topLeft.y))
        }
        return topLeft
    }

    /// Computes a safe, non-null starting rect for the tear-off morph animation.
    /// Clamps insets so compact styles like `.tabChip` (36 pt tall) never produce `CGRect.null`.
    nonisolated static func morphStartRect(
        initialRowScreenFrame: NSRect,
        destination: NSRect,
        style: Style
    ) -> NSRect {
        if initialRowScreenFrame.width > 10 && initialRowScreenFrame.height > 10 {
            return initialRowScreenFrame
        }
        let maxInset: CGFloat = style == .tabChip ? 8 : 24
        let insetX = min(maxInset, max(0, floor(destination.width / 2) - 2))
        let insetY = min(maxInset, max(0, floor(destination.height / 2) - 2))
        let inset = destination.insetBy(dx: insetX, dy: insetY)
        return inset.isNull || inset.isEmpty ? destination : inset
    }

    func show(
        tab: TerminalTab,
        chrome: TabStripChrome,
        theme: TerminalTheme?,
        appearance: NSAppearance,
        preferences: TabStripPreferences,
        sourceWindowFrame: NSRect,
        initialRowScreenFrame: NSRect,
        pointerScreenPoint: NSPoint,
        grabFractionX: CGFloat,
        scale: CGFloat,
        animated: Bool,
        style: Style = .windowPreview
    ) {
        generation += 1
        let expected = generation
        latestPointerScreenPoint = pointerScreenPoint
        isMorphingIn = false
        currentStyle = style

        let size: NSSize
        let snapshot: NSImage?
        switch style {
        case .windowPreview:
            size = Self.previewSize(for: sourceWindowFrame)
            let bodySize = NSSize(width: max(16, size.width - 16), height: max(16, size.height - 46))
            snapshot = Self.captureSnapshot(
                for: tab,
                targetBodySize: bodySize,
                chrome: chrome,
                theme: theme,
                scale: scale
            )
            grabOffsetX = min(size.width - 28, max(28, grabFractionX * size.width))
        case .tabChip:
            let chipWidth = initialRowScreenFrame.width > 40
                ? min(240, max(120, round(initialRowScreenFrame.width)))
                : 180
            size = NSSize(width: chipWidth, height: 36)
            snapshot = nil
            grabOffsetX = min(size.width - 20, max(20, grabFractionX * size.width))
        }
        targetSize = size

        let view = previewView ?? TabTearOffPreviewView(frame: NSRect(origin: .zero, size: size))
        view.autoresizingMask = [.width, .height]
        view.configure(
            tab: tab,
            snapshot: snapshot,
            chrome: chrome,
            theme: theme,
            appearance: appearance,
            preferences: preferences,
            scale: scale,
            compactChip: style == .tabChip
        )
        view.frame = NSRect(origin: .zero, size: size)
        view.layoutSubtreeIfNeeded()
        previewView = view

        let destination = panelFrame(for: pointerScreenPoint)
        let activePanel = panel ?? TabTearOffPanel(contentRect: destination)
        activePanel.contentView = view
        panel = activePanel

        let motion = TabAnimationPolicy.layout(
            reduceMotion: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
            style: preferences.animationStyle
        )
        if animated && motion == .moving {
            let startRect = Self.morphStartRect(
                initialRowScreenFrame: initialRowScreenFrame,
                destination: destination,
                style: style
            )
            activePanel.setFrame(startRect, display: true)
            activePanel.alphaValue = 0.85
            activePanel.orderFront(nil)
            isMorphingIn = true
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.20
                context.timingFunction = CAMediaTimingFunction(name: .easeOut)
                activePanel.animator().setFrame(destination, display: true)
                activePanel.animator().alphaValue = 1
            } completionHandler: { [weak self, weak activePanel] in
                MainActor.assumeIsolated {
                    guard let self, self.generation == expected else {
                        return
                    }
                    self.isMorphingIn = false
                    activePanel?.setFrame(self.panelFrame(for: self.latestPointerScreenPoint), display: true)
                }
            }
        } else if animated && motion == .crossfade {
            activePanel.setFrame(destination, display: true)
            activePanel.alphaValue = 0
            activePanel.orderFront(nil)
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.12
                activePanel.animator().alphaValue = 1
            }
        } else {
            activePanel.setFrame(destination, display: true)
            activePanel.alphaValue = 1
            activePanel.orderFront(nil)
        }
    }

    func update(pointerScreenPoint: NSPoint) {
        latestPointerScreenPoint = pointerScreenPoint
        guard let panel else {
            return
        }
        let target = panelFrame(for: pointerScreenPoint)
        if isMorphingIn {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.08
                context.timingFunction = CAMediaTimingFunction(name: .easeOut)
                panel.animator().setFrame(target, display: true)
            }
        } else {
            panel.setFrameOrigin(target.origin)
        }
    }

    func dismiss(toScreenFrame targetRect: NSRect? = nil, animated: Bool, completion: (() -> Void)? = nil) {
        generation += 1
        isMorphingIn = false
        let expected = generation
        guard let panel, panel.isVisible else {
            panel?.orderOut(nil)
            completion?()
            return
        }
        let motion = TabAnimationPolicy.layout(
            reduceMotion: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
            style: TabStripPreferences().animationStyle
        )
        if animated && motion != .immediate {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = motion == .moving ? 0.16 : 0.10
                context.timingFunction = CAMediaTimingFunction(name: .easeOut)
                if motion == .moving, let targetRect, targetRect.width > 10, targetRect.height > 10 {
                    panel.animator().setFrame(targetRect, display: true)
                }
                panel.animator().alphaValue = 0
            } completionHandler: { [weak self, weak panel] in
                MainActor.assumeIsolated {
                    guard let self, self.generation == expected else {
                        return
                    }
                    panel?.orderOut(nil)
                    panel?.alphaValue = 1
                    completion?()
                }
            }
        } else {
            panel.orderOut(nil)
            panel.alphaValue = 1
            completion?()
        }
    }

    func tearDown() {
        generation += 1
        isMorphingIn = false
        panel?.orderOut(nil)
        panel = nil
        previewView = nil
    }
}
