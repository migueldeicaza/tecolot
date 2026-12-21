//
//  QuickTerminalPanel.swift
//  Tecolot
//
//  Non-activating, borderless floating NSPanel hosting the Quick Terminal's
//  workspace with clipped inner-layer slide animations, backdrop blur/chrome,
//  interior-edge drag resizing, and inactive-app menu key-equivalent dispatch.
//

import AppKit
import QuartzCore

@MainActor
final class QuickTerminalPanel: NSPanel {
    let rootView = QuickTerminalRootView()

    var onDidBecomeKey: (() -> Void)?
    var onDidResignKey: (() -> Void)?
    var onInteractiveResize: ((CGFloat) -> Void)?
    var onInteractiveResizeEnded: (() -> Void)?
    var onToggleCommandPalette: (() -> Void)?
    var onOpenGoToDirectory: (() -> Void)?

    private var isDispatchingMainMenuKeyEquivalent = false

    override var canBecomeKey: Bool {
        true
    }

    override var canBecomeMain: Bool {
        false
    }

    init() {
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: 800, height: 400),
            styleMask: [.nonactivatingPanel, .borderless],
            backing: .buffered,
            defer: false
        )
        level = .floating
        isFloatingPanel = true
        hidesOnDeactivate = false
        canHide = false
        isRestorable = false
        isReleasedWhenClosed = false
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        acceptsMouseMovedEvents = true
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        contentView = rootView

        setAccessibilityRole(.window)
        setAccessibilitySubrole(.floatingWindow)
        setAccessibilityLabel("Quick Terminal")

        rootView.onInteractiveResize = { [weak self] delta in
            self?.onInteractiveResize?(delta)
        }
        rootView.onInteractiveResizeEnded = { [weak self] in
            self?.onInteractiveResizeEnded?()
        }
    }

    override func becomeKey() {
        super.becomeKey()
        onDidBecomeKey?()
    }

    override func resignKey() {
        super.resignKey()
        onDidResignKey?()
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if super.performKeyEquivalent(with: event) {
            return true
        }
        if let onToggleCommandPalette, AppShortcutStore.shared.matches(event, action: .commandPalette) {
            onToggleCommandPalette()
            return true
        }
        if let onOpenGoToDirectory, AppShortcutStore.shared.matches(event, action: .goToDirectory) {
            onOpenGoToDirectory()
            return true
        }
        // When summoned over another app (NSApp.isActive == false), AppKit does not
        // route key equivalents through NSApp.mainMenu automatically. Dispatch
        // directly to mainMenu while skipping app-wide quit/hide/minimize and
        // workspace-only Insert Path commands.
        guard !NSApp.isActive, !isDispatchingMainMenuKeyEquivalent else {
            return false
        }
        guard !Self.shouldSuppressInactiveMenuKeyEquivalent(event) else {
            return false
        }
        isDispatchingMainMenuKeyEquivalent = true
        defer { isDispatchingMainMenuKeyEquivalent = false }
        return NSApp.mainMenu?.performKeyEquivalent(with: event) ?? false
    }

    /// Shortcuts that must not trigger Tecolot's mainMenu while Tecolot is inactive.
    static func shouldSuppressInactiveMenuKeyEquivalent(_ event: NSEvent) -> Bool {
        let mods = ShortcutModifiers(nsModifierFlags: event.modifierFlags)
        if let raw = KeyCombo.character(from: event) {
            let combo = KeyCombo(raw, modifiers: mods)
            if KeyCombo.systemReserved.contains(combo) {
                return true
            }
        }
        if AppShortcutStore.shared.matches(event, action: .insertPath) {
            return true
        }
        return false
    }

    /// Animates the inner slide container in from `edge` inside the fixed panel frame
    /// (zero bleed onto adjacent monitors, zero PTY resize during animation).
    func animateIn(from edge: QuickTerminalEdge, duration: TimeInterval, completion: (() -> Void)? = nil) {
        rootView.layoutSubtreeIfNeeded()
        guard duration > 0 else {
            rootView.setSlideProgress(visible: true, edge: edge, animatedDuration: 0)
            hasShadow = true
            invalidateShadow()
            completion?()
            return
        }
        hasShadow = false
        rootView.setSlideProgress(visible: false, edge: edge, animatedDuration: 0)
        rootView.setSlideProgress(visible: true, edge: edge, animatedDuration: duration) { [weak self] in
            guard let self else {
                return
            }
            self.hasShadow = true
            self.invalidateShadow()
            completion?()
        }
    }

    /// Animates the inner slide container out toward `edge` before ordering out.
    func animateOut(toward edge: QuickTerminalEdge, duration: TimeInterval, completion: @escaping () -> Void) {
        guard duration > 0 else {
            rootView.setSlideProgress(visible: false, edge: edge, animatedDuration: 0)
            completion()
            return
        }
        hasShadow = false
        rootView.setSlideProgress(visible: false, edge: edge, animatedDuration: duration, completion: completion)
    }

    /// Resets the slide layer to its resting visible transform (used after canceling an out-animation).
    func snapToVisible(edge: QuickTerminalEdge) {
        rootView.setSlideProgress(visible: true, edge: edge, animatedDuration: 0)
        hasShadow = true
        invalidateShadow()
    }
}

// MARK: - Root Surface & Resize Edge

@MainActor
final class QuickTerminalRootView: NSView {
    let slideContainer = NSView()
    let chromeBackdrop = TerminalWorkspaceBackdropView(frame: .zero)
    let hostContainer = NSView()
    let cardOutlines = PaneCardOutlineOverlay(frame: .zero)
    private let resizeEdgeView = QuickTerminalResizeEdgeView()
    private let borderLayer = CALayer()

    private weak var mountedHost: TerminalPaneHostView?
    private var currentEdge: QuickTerminalEdge = .top
    private var animationGeneration: UInt64 = 0

    var onInteractiveResize: ((CGFloat) -> Void)?
    var onInteractiveResizeEnded: (() -> Void)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.masksToBounds = true

        slideContainer.wantsLayer = true
        slideContainer.layer?.masksToBounds = true
        slideContainer.layer?.cornerCurve = .continuous
        slideContainer.layer?.cornerRadius = QuickTerminalLayout.comfortableCornerRadius

        addSubview(slideContainer)
        slideContainer.addSubview(chromeBackdrop)
        slideContainer.addSubview(hostContainer)
        slideContainer.addSubview(cardOutlines)
        slideContainer.addSubview(resizeEdgeView)

        borderLayer.cornerCurve = .continuous
        borderLayer.cornerRadius = QuickTerminalLayout.comfortableCornerRadius
        borderLayer.borderWidth = 1
        slideContainer.layer?.addSublayer(borderLayer)

        resizeEdgeView.onDragDelta = { [weak self] delta in
            self?.onInteractiveResize?(delta)
        }
        resizeEdgeView.onDragEnded = { [weak self] in
            self?.onInteractiveResizeEnded?()
        }

        applyEdgeGeometry(edge: .top, widthFraction: 1, heightFraction: 0.45)
        refreshBorderColor()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    func mount(host: TerminalPaneHostView?) {
        if mountedHost === host {
            needsLayout = true
            return
        }
        mountedHost?.visibleCards.forEach { $0.setOutlineContainer(nil) }
        mountedHost?.removeFromSuperview()
        mountedHost = host
        if let host {
            host.usesWindowBackdrop = true
            host.windowCardInsets = nil
            host.requiresWindowHeader = false
            host.layer?.masksToBounds = false
            host.layer?.mask = nil
            host.frame = hostContainer.bounds
            host.autoresizingMask = [.width, .height]
            hostContainer.addSubview(host)
            host.onCardLayout = { [weak self] host in
                self?.updateCardChrome(for: host)
            }
            updateCardChrome(for: host)
        } else {
            cardOutlines.update(cards: [])
            chromeBackdrop.excludeCards([])
        }
        needsLayout = true
    }

    func applyEdgeGeometry(edge: QuickTerminalEdge, widthFraction: Double, heightFraction: Double) {
        currentEdge = edge
        let mask = QuickTerminalLayout.cornerMask(
            for: edge,
            widthFraction: widthFraction,
            heightFraction: heightFraction
        )
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        slideContainer.layer?.maskedCorners = mask
        borderLayer.maskedCorners = mask
        CATransaction.commit()
        resizeEdgeView.edge = edge
        needsLayout = true
    }

    func updateCardChrome(for host: TerminalPaneHostView) {
        for card in host.visibleCards {
            card.integratedWindowHeader = false
            card.windowLeadingInset = 0
            card.windowTrailingInset = 0
        }
        cardOutlines.update(cards: host.visibleCards)
        let concentric = host.cardsEnabled && host.appliedPaneStyle.showsDecorations
        updateCornerRadius(
            concentric ? QuickTerminalLayout.comfortableCornerRadius : QuickTerminalLayout.cornerRadius
        )
        let translucentCardFrames = host.visibleCards
            .filter { $0.controller.effectiveBackgroundOpacity < 1 }
            .map { chromeBackdrop.convert($0.bounds, from: $0) }
        chromeBackdrop.excludeCards(translucentCardFrames)
    }

    private func updateCornerRadius(_ radius: CGFloat) {
        guard slideContainer.layer?.cornerRadius != radius || borderLayer.cornerRadius != radius else {
            return
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        slideContainer.layer?.cornerRadius = radius
        borderLayer.cornerRadius = radius
        CATransaction.commit()
        window?.invalidateShadow()
    }

    func setSlideProgress(
        visible: Bool,
        edge: QuickTerminalEdge,
        animatedDuration: TimeInterval,
        completion: (() -> Void)? = nil
    ) {
        animationGeneration += 1
        let generation = animationGeneration
        guard let layer = slideContainer.layer else {
            completion?()
            return
        }

        let offset = QuickTerminalLayout.slideOffset(for: edge, size: bounds.size)
        let targetTransform = visible
            ? CATransform3DIdentity
            : CATransform3DMakeTranslation(offset.x, offset.y, 0)
        let targetOpacity: Float = visible ? 1 : 0

        layer.removeAnimation(forKey: "quickTerminalSlide")
        layer.removeAnimation(forKey: "quickTerminalOpacity")

        guard animatedDuration > 0 else {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.transform = targetTransform
            layer.opacity = targetOpacity
            CATransaction.commit()
            completion?()
            return
        }

        let startTransform = layer.presentation()?.transform ?? layer.transform
        let startOpacity = layer.presentation()?.opacity ?? layer.opacity

        CATransaction.begin()
        CATransaction.setAnimationDuration(animatedDuration)
        CATransaction.setAnimationTimingFunction(
            CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)
        )
        CATransaction.setCompletionBlock { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.animationGeneration == generation else {
                    return
                }
                completion?()
            }
        }

        let slide = CABasicAnimation(keyPath: "transform")
        slide.fromValue = NSValue(caTransform3D: startTransform)
        slide.toValue = NSValue(caTransform3D: targetTransform)

        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = startOpacity
        fade.toValue = targetOpacity

        layer.transform = targetTransform
        layer.opacity = targetOpacity
        layer.add(slide, forKey: "quickTerminalSlide")
        layer.add(fade, forKey: "quickTerminalOpacity")
        CATransaction.commit()
    }

    override func layout() {
        super.layout()
        slideContainer.frame = bounds
        chromeBackdrop.frame = slideContainer.bounds
        hostContainer.frame = slideContainer.bounds
        mountedHost?.frame = hostContainer.bounds
        cardOutlines.frame = slideContainer.bounds
        resizeEdgeView.frame = Self.resizeStripFrame(for: currentEdge, in: slideContainer.bounds)

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        borderLayer.frame = slideContainer.bounds
        CATransaction.commit()

        if let mountedHost {
            mountedHost.layoutSubtreeIfNeeded()
            updateCardChrome(for: mountedHost)
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshBorderColor()
    }

    func refreshBorderColor() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            borderLayer.borderColor = NSColor.separatorColor.withAlphaComponent(0.35).cgColor
        }
    }

    private static let resizeStripThickness: CGFloat = 6

    private static func resizeStripFrame(for edge: QuickTerminalEdge, in bounds: NSRect) -> NSRect {
        let t = resizeStripThickness
        switch edge {
        case .top:
            return NSRect(x: 0, y: 0, width: bounds.width, height: t)
        case .bottom:
            return NSRect(x: 0, y: max(0, bounds.height - t), width: bounds.width, height: t)
        case .left:
            return NSRect(x: max(0, bounds.width - t), y: 0, width: t, height: bounds.height)
        case .right:
            return NSRect(x: 0, y: 0, width: t, height: bounds.height)
        }
    }
}

/// Invisible interior-edge drag handle for smooth single-edge resizing of the borderless panel.
@MainActor
private final class QuickTerminalResizeEdgeView: NSView {
    var edge: QuickTerminalEdge = .top {
        didSet {
            window?.invalidateCursorRects(for: self)
        }
    }
    var onDragDelta: ((CGFloat) -> Void)?
    var onDragEnded: (() -> Void)?

    private var dragStartScreenLocation: NSPoint?

    override func resetCursorRects() {
        let cursor: NSCursor = edge.isHorizontal ? .resizeUpDown : .resizeLeftRight
        addCursorRect(bounds, cursor: cursor)
    }

    override func mouseDown(with event: NSEvent) {
        dragStartScreenLocation = NSEvent.mouseLocation
    }

    override func mouseDragged(with event: NSEvent) {
        guard let previous = dragStartScreenLocation else {
            return
        }
        let current = NSEvent.mouseLocation
        dragStartScreenLocation = current

        let delta: CGFloat
        switch edge {
        case .top:
            // Dragging bottom edge down increases height.
            delta = previous.y - current.y
        case .bottom:
            // Dragging top edge up increases height.
            delta = current.y - previous.y
        case .left:
            // Dragging right edge right increases width.
            delta = current.x - previous.x
        case .right:
            // Dragging left edge left increases width.
            delta = previous.x - current.x
        }
        if abs(delta) > 0 {
            onDragDelta?(delta)
        }
    }

    override func mouseUp(with event: NSEvent) {
        if dragStartScreenLocation != nil {
            dragStartScreenLocation = nil
            onDragEnded?()
        }
    }
}
