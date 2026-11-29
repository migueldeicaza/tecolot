import AppKit
import QuartzCore
import SwiftUI

/// Protocol matching `CommandPalettePresenting` so window controllers and tests can substitute presenters.
@MainActor
protocol InsertPathPresenting: AnyObject {
    var isVisible: Bool { get }
    func present(
        for controller: TerminalWindowController,
        pane: TerminalSessionController,
        anchor: InsertPathAnchorContext
    )
    func dismiss(restoreFocus: Bool)
}

/// Cursor-anchored floating browser panel for Insert Path (⌃⌘I).
@MainActor
final class InsertPathPanel: NSPanel, InsertPathPresenting, NSWindowDelegate {
    private let rootView = InsertPathRootView()
    private var hostingView: NSHostingView<InsertPathView>?

    private weak var owner: TerminalWindowController?
    private weak var targetPane: TerminalSessionController?
    private weak var previousResponder: NSResponder?
    private var model: InsertPathModel?

    private var clickMonitor: Any?
    private var keyMonitor: Any?
    private var closing = false
    private var lastPointerScreenLocation: NSPoint?

    private enum VerticalPlacement {
        case below(topEdgeY: CGFloat)
        case above(bottomEdgeY: CGFloat)
    }

    private var fixedLeftX: CGFloat = 0
    private var placement: VerticalPlacement = .below(topEdgeY: 0)

    private let defaults: UserDefaults

    override var canBecomeKey: Bool {
        true
    }

    override var canBecomeMain: Bool {
        false
    }

    var activeModel: InsertPathModel? {
        model
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: InsertPathMetrics.width, height: 120),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        level = .normal
        isFloatingPanel = false
        hidesOnDeactivate = true
        isReleasedWhenClosed = false
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        delegate = self
        acceptsMouseMovedEvents = true
        contentView = rootView

        setAccessibilityRole(.window)
        setAccessibilitySubrole(.systemDialog)
        setAccessibilityLabel("Insert Path")
    }

    deinit {
        if let clickMonitor {
            NSEvent.removeMonitor(clickMonitor)
        }
        if let keyMonitor {
            NSEvent.removeMonitor(keyMonitor)
        }
    }

    // MARK: - Presentation

    func present(
        for controller: TerminalWindowController,
        pane: TerminalSessionController,
        anchor: InsertPathAnchorContext
    ) {
        if isVisible {
            dismiss(restoreFocus: true)
            return
        }

        owner = controller
        targetPane = pane
        previousResponder = controller.window?.firstResponder
        appearance = controller.window?.appearance

        let history = InsertPathHistory(defaults: defaults)
        let pathModel = InsertPathModel(
            workingDirectory: anchor.workingDirectory,
            cursorToken: anchor.cursorToken,
            history: history
        )
        pathModel.onLayoutNeedsUpdate = { [weak self] in
            self?.updatePanelFrame()
        }
        pathModel.onCommit = { [weak self] payload in
            guard let self else {
                return
            }
            let destinationPane = self.targetPane
            self.dismiss(restoreFocus: true)
            if !payload.isEmpty {
                destinationPane?.sendLiteralText(payload)
            }
        }
        pathModel.onCancel = { [weak self] in
            self?.dismiss(restoreFocus: true)
        }
        model = pathModel

        mountContent(for: pathModel)
        computePlacement(anchorRect: anchor.cursorScreenRect, parentWindow: controller.window)
        ignoreStationaryPointer()
        updatePanelFrame()

        controller.window?.addChildWindow(self, ordered: .above)
        if NSApp.isActive {
            makeKeyAndOrderFront(nil)
        } else {
            orderFront(nil)
        }
        pathModel.start()
        installMonitors()
    }

    func dismiss(restoreFocus: Bool = true) {
        guard !closing else {
            return
        }
        closing = true
        model?.cancelLoad()
        parent?.removeChildWindow(self)
        orderOut(nil)
        removeMonitors()
        if restoreFocus, let previousResponder {
            owner?.window?.makeFirstResponder(previousResponder)
        }
        closing = false
    }

    override func becomeKey() {
        super.becomeKey()
        DispatchQueue.main.async { [weak self] in
            guard let self, self.isVisible, self.firstResponder === self else {
                return
            }
            self.model?.requestFieldFocus(moveCaretToEnd: !(self.model?.query.isEmpty ?? true))
        }
    }

    private func mountContent(for pathModel: InsertPathModel) {
        hostingView?.removeFromSuperview()
        let host = NSHostingView(rootView: InsertPathView(model: pathModel))
        host.sizingOptions = []
        host.safeAreaRegions = []
        host.frame = rootView.contentContainer.bounds
        host.autoresizingMask = [.width, .height]
        rootView.contentContainer.addSubview(host)
        hostingView = host
    }

    // MARK: - Monitors

    private func installMonitors() {
        removeMonitors()
        clickMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]) { [weak self] event in
            if let self, event.window !== self {
                self.dismiss(restoreFocus: false)
            }
            return event
        }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard
                let self,
                self.isVisible,
                self.attachedSheet == nil,
                self.isKeyWindow || event.window === self else {
                return event
            }
            if self.isReservedNavigationKey(event), self.handleKeyDown(event) {
                return nil
            }
            return event
        }
    }

    private func removeMonitors() {
        if let clickMonitor {
            NSEvent.removeMonitor(clickMonitor)
            self.clickMonitor = nil
        }
        if let keyMonitor {
            NSEvent.removeMonitor(keyMonitor)
            self.keyMonitor = nil
        }
    }

    func windowDidResignKey(_ notification: Notification) {
        guard !closing, isVisible else {
            return
        }
        dismiss(restoreFocus: false)
    }

    // MARK: - Positioning & Dynamic Height

    private func computePlacement(anchorRect: NSRect, parentWindow: NSWindow?) {
        let visible = parentWindow?.screen?.visibleFrame ?? NSScreen.main?.visibleFrame
        let effectiveAnchor: NSRect
        if anchorRect.isEmpty {
            if let parentWindow, parentWindow.isVisible {
                effectiveAnchor = NSRect(
                    x: parentWindow.frame.midX - InsertPathMetrics.width / 2,
                    y: parentWindow.frame.maxY - 96,
                    width: 8,
                    height: 16
                )
            } else if let visible {
                effectiveAnchor = NSRect(
                    x: visible.midX - InsertPathMetrics.width / 2,
                    y: visible.midY,
                    width: 8,
                    height: 16
                )
            } else {
                effectiveAnchor = NSRect(x: 200, y: 400, width: 8, height: 16)
            }
        } else {
            effectiveAnchor = anchorRect
        }

        fixedLeftX = effectiveAnchor.minX

        let spaceBelow = visible.map { effectiveAnchor.minY - InsertPathMetrics.cursorGap - ($0.minY + 8) } ?? InsertPathMetrics.maxHeight
        let spaceAbove = visible.map { ($0.maxY - 8) - (effectiveAnchor.maxY + InsertPathMetrics.cursorGap) } ?? InsertPathMetrics.maxHeight

        if spaceBelow >= InsertPathMetrics.maxHeight || spaceBelow >= spaceAbove {
            placement = .below(topEdgeY: effectiveAnchor.minY - InsertPathMetrics.cursorGap)
        } else {
            placement = .above(bottomEdgeY: effectiveAnchor.maxY + InsertPathMetrics.cursorGap)
        }
    }

    private func updatePanelFrame() {
        let width = InsertPathMetrics.width
        let height = model?.desiredPanelHeight() ?? 68
        let rawY: CGFloat = switch placement {
        case .below(let topEdgeY):
            topEdgeY - height
        case .above(let bottomEdgeY):
            bottomEdgeY
        }
        var origin = NSPoint(x: round(fixedLeftX), y: round(rawY))

        let visible = owner?.window?.screen?.visibleFrame ?? NSScreen.main?.visibleFrame
        if let visible {
            origin.x = max(visible.minX + 8, min(visible.maxX - width - 8, origin.x))
            origin.y = max(visible.minY + 8, min(visible.maxY - height - 8, origin.y))
        }

        let targetFrame = NSRect(origin: origin, size: NSSize(width: width, height: height))
        if frame != targetFrame {
            setFrame(targetFrame, display: true)
        }
    }

    // MARK: - Keyboard & Pointer Handling

    private func ignoreStationaryPointer() {
        lastPointerScreenLocation = NSEvent.mouseLocation
    }

    override func sendEvent(_ event: NSEvent) {
        if event.type == .mouseMoved {
            let screenLocation = NSEvent.mouseLocation
            let moved = lastPointerScreenLocation.map {
                abs(screenLocation.x - $0.x) >= 0.5 || abs(screenLocation.y - $0.y) >= 0.5
            } ?? true
            if moved {
                lastPointerScreenLocation = screenLocation
                model?.pointerMoved()
            }
        }
        if event.type == .keyDown, handleKeyDown(event) {
            return
        }
        super.sendEvent(event)
    }

    private func isControlNavigationKey(_ event: NSEvent, letter: String) -> Bool {
        if event.charactersIgnoringModifiers?.lowercased() == letter {
            return true
        }
        return KeyCombo.character(from: event) == letter
    }

    private func isReservedNavigationKey(_ event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])
        if event.keyCode == 48, flags.isEmpty || flags == .shift {
            return true
        }
        if flags == .control {
            if isControlNavigationKey(event, letter: "n") || isControlNavigationKey(event, letter: "p") {
                return true
            }
        }
        if flags == .command, event.keyCode == 51 {
            return model?.selectedEntry?.isRecent == true
        }
        if flags.isEmpty {
            switch event.keyCode {
            case 53, 125, 126, 116, 121, 36, 76:
                return true
            case 124:
                return isCaretAtEndOfField() && model?.selectedEntry?.isDirectory == true
            default:
                return false
            }
        }
        return false
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if isReservedNavigationKey(event) {
            return handleKeyDown(event)
        }
        if AppShortcutStore.shared.matches(event, action: .insertPath) {
            dismiss(restoreFocus: true)
            return true
        }
        if AppShortcutStore.shared.matches(event, action: .commandPalette) {
            dismiss(restoreFocus: false)
            owner?.toggleCommandPalette()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    /// Exposed for unit testing with synthetic NSEvents.
    @discardableResult
    func handleKeyDown(_ event: NSEvent) -> Bool {
        if let editor = firstResponder as? NSTextView, editor.hasMarkedText() {
            return false
        }
        let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])

        // Tab completes selected entry; Shift-Tab stays in field.
        if event.keyCode == 48 {
            if flags.isEmpty {
                _ = model?.tabComplete()
                return true
            }
            if flags == .shift {
                return true
            }
        }

        // ⌘⌫ removes the selected recent path from history (only when a recent is selected).
        if flags == .command, event.keyCode == 51 {
            if model?.removeSelectedFromRecents() == true {
                return true
            }
            return false
        }

        // Ctrl+N / Ctrl+P navigation.
        if flags == .control {
            if isControlNavigationKey(event, letter: "n") {
                moveSelection(by: 1)
                return true
            }
            if isControlNavigationKey(event, letter: "p") {
                moveSelection(by: -1)
                return true
            }
        }

        if flags.isEmpty {
            switch event.keyCode {
            case 53: // Escape
                model?.cancel()
                return true
            case 125: // Down Arrow
                moveSelection(by: 1)
                return true
            case 126: // Up Arrow
                moveSelection(by: -1)
                return true
            case 116: // Page Up
                moveSelectionByPage(-1)
                return true
            case 121: // Page Down
                moveSelectionByPage(1)
                return true
            case 124: // Right Arrow navigates down into selected folder when caret is at end.
                if isCaretAtEndOfField(), model?.navigateRightIntoFolder() == true {
                    return true
                }
                return false
            case 36, 76: // Return / Enter
                model?.commitSelection()
                return true
            default:
                break
            }
        }

        if AppShortcutStore.shared.matches(event, action: .insertPath) {
            dismiss(restoreFocus: true)
            return true
        }
        return false
    }

    override func cancelOperation(_ sender: Any?) {
        model?.cancel()
    }

    private func isCaretAtEndOfField() -> Bool {
        if let editor = firstResponder as? NSTextView {
            let selection = editor.selectedRange()
            return selection.length == 0 && selection.location == (editor.string as NSString).length
        }
        return true
    }

    private func moveSelection(by delta: Int) {
        ignoreStationaryPointer()
        model?.moveSelection(by: delta)
    }

    private func moveSelectionByPage(_ direction: Int) {
        ignoreStationaryPointer()
        model?.moveSelectionByPage(direction)
    }
}

// MARK: - Root Glass / Vibrancy Surface

@MainActor
private final class InsertPathRootView: NSView {
    let contentContainer = NSView()
    private let backgroundView: NSView
    private let borderLayer = CALayer()

    override init(frame: NSRect) {
        let radius = InsertPathMetrics.cornerRadius
        if #available(macOS 26, *) {
            let glass = NSGlassEffectView()
            glass.style = .regular
            glass.cornerRadius = radius
            glass.contentView = contentContainer
            backgroundView = glass
        } else {
            let material = NSVisualEffectView()
            material.material = .popover
            material.blendingMode = .behindWindow
            material.state = .active
            material.wantsLayer = true
            material.layer?.cornerRadius = radius
            material.layer?.masksToBounds = true
            let side = radius * 2 + 1
            let mask = NSImage(size: NSSize(width: side, height: side), flipped: false) { rect in
                NSColor.black.setFill()
                NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).fill()
                return true
            }
            mask.capInsets = NSEdgeInsets(top: radius, left: radius, bottom: radius, right: radius)
            mask.resizingMode = .stretch
            material.maskImage = mask
            material.addSubview(contentContainer)
            backgroundView = material
        }

        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = radius
        layer?.masksToBounds = true

        backgroundView.frame = bounds
        backgroundView.autoresizingMask = [.width, .height]
        contentContainer.frame = bounds
        contentContainer.autoresizingMask = [.width, .height]
        addSubview(backgroundView)

        borderLayer.cornerRadius = radius
        borderLayer.borderWidth = 1
        layer?.addSublayer(borderLayer)
        refreshAppearance()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        borderLayer.frame = bounds
        CATransaction.commit()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshAppearance()
    }

    func refreshAppearance() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let reduceTransparency = NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
            layer?.backgroundColor = reduceTransparency ? NSColor.windowBackgroundColor.cgColor : NSColor.clear.cgColor
            borderLayer.borderColor = NSColor.separatorColor.withAlphaComponent(0.35).cgColor
        }
    }
}
