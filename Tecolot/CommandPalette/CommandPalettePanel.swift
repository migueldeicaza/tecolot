import AppKit
import QuartzCore
import SwiftUI

/// Floating borderless Command Palette panel (⇧⌘P), hosting `CommandPaletteView` inside a
/// glass/vibrancy `NSPanel` shell for windowing, outside-click dismissal, and keyboard/IME control.
@MainActor
final class CommandPalettePanel: NSPanel, CommandPalettePresenting, NSWindowDelegate {
    private let rootView = CommandPaletteRootView()
    private var hostingView: NSHostingView<CommandPaletteView>?

    private weak var owner: TerminalWindowController?
    private weak var quickTerminal: QuickTerminalController?
    private weak var manager: TerminalWindowManager?
    private weak var previousResponder: NSResponder?
    private var model: CommandPaletteModel?

    private var hostWindow: NSWindow? {
        owner?.window ?? quickTerminal?.panel
    }

    private struct PendingClickDismissal {
        let windowNumber: Int
        let eventNumber: Int
        let timestamp: TimeInterval
    }

    private var clickMonitor: Any?
    private var keyMonitor: Any?
    private var groupsObserver: NSObjectProtocol?
    private var closing = false
    private var topEdgeScreenY: CGFloat = 0
    private var fixedCenterX: CGFloat = 0
    private var fixedAnchorPoint: NSPoint?
    private var pendingClickDismissal: PendingClickDismissal?
    private var lastPointerScreenLocation: NSPoint?
    private var isDispatchingMainMenuKeyEquivalent = false

    private let defaults: UserDefaults
    private let appModel: AppModel

    override var canBecomeKey: Bool {
        true
    }

    override var canBecomeMain: Bool {
        false
    }

    var activeModel: CommandPaletteModel? {
        model
    }

    init(defaults: UserDefaults = .standard, appModel: AppModel = .shared) {
        self.defaults = defaults
        self.appModel = appModel
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: CommandPaletteMetrics.width, height: 320),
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
        setAccessibilityLabel("Command Palette")
    }

    deinit {
        if let clickMonitor {
            NSEvent.removeMonitor(clickMonitor)
        }
        if let keyMonitor {
            NSEvent.removeMonitor(keyMonitor)
        }
        if let groupsObserver {
            NotificationCenter.default.removeObserver(groupsObserver)
        }
    }

    // MARK: - Presentation

    func present(
        for controller: TerminalWindowController,
        manager: TerminalWindowManager,
        initialScope: PaletteScope = .root,
        anchor: NSPoint? = nil
    ) {
        present(
            owner: controller,
            quickTerminal: nil,
            hostWindow: controller.window,
            manager: manager,
            initialScope: initialScope,
            anchor: anchor
        )
    }

    func present(
        for quickTerminal: QuickTerminalController,
        manager: TerminalWindowManager,
        initialScope: PaletteScope = .root,
        anchor: NSPoint? = nil
    ) {
        present(
            owner: nil,
            quickTerminal: quickTerminal,
            hostWindow: quickTerminal.panel,
            manager: manager,
            initialScope: initialScope,
            anchor: anchor
        )
    }

    private func present(
        owner: TerminalWindowController?,
        quickTerminal: QuickTerminalController?,
        hostWindow: NSWindow?,
        manager: TerminalWindowManager,
        initialScope: PaletteScope,
        anchor: NSPoint?
    ) {
        if shouldSuppressReopenForCurrentClick() {
            return
        }
        if isVisible {
            // If triggered with the same scope (e.g. ⇧⌘P toggle), dismiss cleanly.
            if case .root = initialScope, model?.isAtRoot == true {
                dismiss(focus: .restorePreviousResponder)
                return
            }
            dismiss(focus: .none, notifyQuickTerminal: false)
        }

        self.owner = owner
        self.quickTerminal = quickTerminal
        self.manager = manager
        previousResponder = hostWindow?.firstResponder
        appearance = hostWindow?.appearance
        fixedAnchorPoint = anchor
        configureWindow(forQuickTerminal: quickTerminal != nil, hostWindow: hostWindow)

        let catalog = CommandPaletteCatalog(
            owner: owner,
            quickTerminal: quickTerminal,
            manager: manager,
            appModel: appModel,
            defaults: defaults
        )
        let paletteModel = CommandPaletteModel(
            catalog: catalog,
            mru: CommandPaletteMRU(defaults: defaults)
        )
        paletteModel.onItemsChanged = { [weak self] in
            self?.updatePanelFrame()
        }
        paletteModel.onRequestDismiss = { [weak self] focus in
            self?.dismiss(focus: focus)
        }
        model = paletteModel

        mountContent(for: paletteModel)
        computeAnchorOrigin(over: hostWindow)
        ignoreStationaryPointer()
        paletteModel.reset(initialScope: initialScope)
        updatePanelFrame()

        hostWindow?.addChildWindow(self, ordered: .above)
        if NSApp.isActive {
            makeKeyAndOrderFront(nil)
            paletteModel.requestFieldFocus(moveCaretToEnd: !paletteModel.query.isEmpty)
        } else if quickTerminal != nil {
            orderFrontRegardless()
            makeKey()
            paletteModel.requestFieldFocus(moveCaretToEnd: !paletteModel.query.isEmpty)
        } else {
            orderFront(nil)
        }

        installMonitors(manager: manager)
    }

    private func configureWindow(forQuickTerminal isQuickTerminal: Bool, hostWindow: NSWindow?) {
        if isQuickTerminal {
            level = hostWindow?.level ?? .floating
            isFloatingPanel = true
            hidesOnDeactivate = false
            canHide = false
            collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        } else {
            level = .normal
            isFloatingPanel = false
            hidesOnDeactivate = true
            canHide = true
            collectionBehavior = []
        }
    }

    func dismiss(restoreFocus: Bool = true) {
        dismiss(focus: restoreFocus ? .restorePreviousResponder : .none)
    }

    func dismiss(focus: PaletteDismissFocus, notifyQuickTerminal: Bool = true) {
        guard !closing else {
            return
        }
        closing = true
        recordPointerDismissalIfNeeded()
        model?.cancelDirectoryLoad()
        model?.revertPreviewIfNeeded()
        let currentHostWindow = hostWindow
        let currentQuickTerminal = quickTerminal
        let savedResponder = previousResponder
        let quickTerminalPanel: QuickTerminalPanel? = if currentQuickTerminal?.isVisible == true {
            currentHostWindow as? QuickTerminalPanel
        } else {
            nil
        }
        parent?.removeChildWindow(self)
        removeMonitors()
        // In Quick Terminal, give key status to the panel before this palette orders out.
        // Otherwise AppKit gives it for a short time to the main window (a regular window),
        // which then marks its activity as seen.
        switch focus {
        case .restorePreviousResponder:
            if let quickTerminalPanel, let currentQuickTerminal {
                Self.makeQuickTerminalPanelKey(quickTerminalPanel)
                orderOut(nil)
                if let savedResponder,
                   (savedResponder as? NSView)?.window === quickTerminalPanel || savedResponder === quickTerminalPanel
                {
                    quickTerminalPanel.makeFirstResponder(savedResponder)
                } else if let surface = currentQuickTerminal.focusedController?.surface,
                          surface.window === quickTerminalPanel
                {
                    quickTerminalPanel.makeFirstResponder(surface)
                }
            } else {
                orderOut(nil)
                if let savedResponder {
                    currentHostWindow?.makeFirstResponder(savedResponder)
                }
            }
        case .keepHostWindowKey:
            if let quickTerminalPanel,
               quickTerminalPanel.attachedSheet == nil,
               NSApp.modalWindow == nil
            {
                Self.makeQuickTerminalPanelKey(quickTerminalPanel)
            }
            orderOut(nil)
        case .none:
            orderOut(nil)
            if notifyQuickTerminal {
                currentQuickTerminal?.handleCommandPaletteDidDismiss()
            }
        }
        closing = false
    }

    private static func makeQuickTerminalPanelKey(_ panel: QuickTerminalPanel) {
        if NSApp.isActive {
            panel.makeKeyAndOrderFront(nil)
        } else {
            panel.orderFrontRegardless()
            panel.makeKey()
        }
    }

    override func becomeKey() {
        super.becomeKey()
        // Wait for SwiftUI to observe that the panel became key before requesting field focus.
        DispatchQueue.main.async { [weak self] in
            guard let self, self.isVisible else {
                return
            }
            let moveCaretToEnd = !(self.model?.query.isEmpty ?? true)
            if self.firstResponder === self {
                self.model?.requestFieldFocus(moveCaretToEnd: moveCaretToEnd)
            }
            guard !NSApp.isActive, self.quickTerminal != nil else {
                return
            }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.isVisible, self.isKeyWindow, !(self.firstResponder is NSTextView) else {
                    return
                }
                self.focusSearchFieldIfNeeded(moveCaretToEnd: moveCaretToEnd)
            }
        }
    }

    private func focusSearchFieldIfNeeded(moveCaretToEnd: Bool) {
        guard isVisible, isKeyWindow else {
            return
        }
        if let editor = firstResponder as? NSTextView {
            if moveCaretToEnd {
                let end = (editor.string as NSString).length
                editor.selectedRange = NSRange(location: end, length: 0)
            }
            return
        }
        guard let textField = findEditableTextField(in: hostingView) else {
            return
        }
        if makeFirstResponder(textField), let editor = firstResponder as? NSTextView, moveCaretToEnd {
            let end = (editor.string as NSString).length
            editor.selectedRange = NSRange(location: end, length: 0)
        }
    }

    private func findEditableTextField(in root: NSView?) -> NSTextField? {
        guard let root else {
            return nil
        }
        if let field = root as? NSTextField, field.isEditable {
            return field
        }
        for subview in root.subviews {
            if let found = findEditableTextField(in: subview) {
                return found
            }
        }
        return nil
    }

    private func mountContent(for paletteModel: CommandPaletteModel) {
        hostingView?.removeFromSuperview()
        let host = NSHostingView(rootView: CommandPaletteView(model: paletteModel))
        host.sizingOptions = []
        host.safeAreaRegions = []
        host.frame = rootView.contentContainer.bounds
        host.autoresizingMask = [.width, .height]
        rootView.contentContainer.addSubview(host)
        hostingView = host
    }

    // MARK: - Monitors & Dismissal Guard

    private func installMonitors(manager: TerminalWindowManager) {
        removeMonitors()
        clickMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]) { [weak self] event in
            if let self, event.window !== self {
                if event.type == .leftMouseDown {
                    self.recordClickDismissal(from: event)
                }
                self.dismiss(restoreFocus: false)
            }
            return event
        }
        // Intercept reserved navigation keys (such as Ctrl+N / Ctrl+P) before
        // NSApp.mainMenu can fire a non-Command menu shortcut bound to the same key.
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard
                let self,
                self.isVisible,
                self.attachedSheet == nil,
                self.isKeyWindow || event.window === self else {
                return event
            }
            if self.isReservedPaletteNavigationKey(event), self.handleKeyDown(event) {
                return nil
            }
            return event
        }
        groupsObserver = NotificationCenter.default.addObserver(
            forName: .groupsDidChange,
            object: manager,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.isVisible else {
                    return
                }
                self.model?.rebuild(preferredSelectionID: self.model?.selectedRow?.id)
            }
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
        if let groupsObserver {
            NotificationCenter.default.removeObserver(groupsObserver)
            self.groupsObserver = nil
        }
    }

    /// Exposed for unit testing toolbar-button mouse-down -> mouse-up toggle suppression.
    func recordClickDismissal(from event: NSEvent) {
        pendingClickDismissal = PendingClickDismissal(
            windowNumber: event.windowNumber,
            eventNumber: event.eventNumber,
            timestamp: event.timestamp
        )
    }

    func shouldSuppressReopen(for event: NSEvent?) -> Bool {
        guard let event, let pending = pendingClickDismissal else {
            return false
        }
        if event.type == .leftMouseDown {
            if event.windowNumber == pending.windowNumber && abs(event.timestamp - pending.timestamp) < 0.05 {
                pendingClickDismissal = nil
                return true
            }
            pendingClickDismissal = nil
            return false
        }
        if event.type == .leftMouseUp {
            let matchesGesture = event.windowNumber == pending.windowNumber
                && event.eventNumber == pending.eventNumber
            pendingClickDismissal = nil
            return matchesGesture
        }
        pendingClickDismissal = nil
        return false
    }

    private func shouldSuppressReopenForCurrentClick() -> Bool {
        shouldSuppressReopen(for: NSApp.currentEvent)
    }

    private func recordPointerDismissalIfNeeded() {
        if let event = NSApp.currentEvent, event.type == .leftMouseDown {
            recordClickDismissal(from: event)
        }
    }

    func windowDidResignKey(_ notification: Notification) {
        guard !closing, isVisible else {
            return
        }
        dismiss(restoreFocus: false)
    }

    // MARK: - Positioning & Dynamic Height

    private func computeAnchorOrigin(over parentWindow: NSWindow?) {
        let width = CommandPaletteMetrics.width
        if let anchor = fixedAnchorPoint {
            fixedCenterX = anchor.x + width / 2
            topEdgeScreenY = anchor.y
            return
        }
        if let parentWindow, parentWindow.isVisible {
            fixedCenterX = parentWindow.frame.midX
            topEdgeScreenY = parentWindow.frame.maxY - CommandPaletteMetrics.topOffset
        } else if let visible = NSScreen.main?.visibleFrame {
            fixedCenterX = visible.midX
            topEdgeScreenY = visible.maxY - max(120, visible.height * 0.18)
        } else {
            fixedCenterX = 400
            topEdgeScreenY = 600
        }
    }

    private func desiredHeight() -> CGFloat {
        let headerTotal = CommandPaletteMetrics.headerTopInset
            + CommandPaletteMetrics.inputHeight
            + CommandPaletteMetrics.headerBottomInset
        let showsFooter = model?.currentScope.showsFooter ?? true
        let footerTotal: CGFloat = showsFooter ? CommandPaletteMetrics.footerHeight : 0
        let listContentHeight = (model?.items ?? []).reduce(CGFloat(0)) {
            $0 + $1.height
        }
        let listVerticalPadding = CommandPaletteMetrics.listTopPadding
            + (showsFooter
                ? CommandPaletteMetrics.listBottomPaddingWithFooter
                : CommandPaletteMetrics.listBottomPaddingWithoutFooter)
        let rawHeight = headerTotal + listContentHeight + listVerticalPadding + footerTotal
        return min(CommandPaletteMetrics.maxHeight, max(CommandPaletteMetrics.minHeight, rawHeight))
    }

    private func updatePanelFrame() {
        let width = CommandPaletteMetrics.width
        let height = desiredHeight()
        var origin = NSPoint(x: round(fixedCenterX - width / 2), y: round(topEdgeScreenY - height))

        let visible = hostWindow?.screen?.visibleFrame ?? NSScreen.main?.visibleFrame
        if let visible {
            origin.x = max(visible.minX + 8, min(visible.maxX - width - 8, origin.x))
            origin.y = max(visible.minY + 8, min(visible.maxY - height - 8, origin.y))
        }

        let targetFrame = NSRect(origin: origin, size: NSSize(width: width, height: height))
        if frame != targetFrame {
            setFrame(targetFrame, display: true)
        }
    }

    // MARK: - Keyboard, Pointer & IME Handling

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

    private func isReservedPaletteNavigationKey(_ event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])
        if event.keyCode == 48, flags.isEmpty || flags == .shift {
            return true
        }
        if flags == .control {
            if isControlNavigationKey(event, letter: "n") || isControlNavigationKey(event, letter: "p") {
                return true
            }
        }
        if flags.isEmpty {
            switch event.keyCode {
            case 53, 125, 126, 36, 76, 51:
                return true
            default:
                return false
            }
        }
        return false
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if isReservedPaletteNavigationKey(event) {
            return handleKeyDown(event)
        }
        if AppShortcutStore.shared.matches(event, action: .commandPalette) {
            dismiss(restoreFocus: true)
            return true
        }
        if AppShortcutStore.shared.matches(event, action: .goToDirectory) {
            return handleGoToDirectoryShortcut()
        }
        if AppShortcutStore.shared.matches(event, action: .insertPath) {
            guard owner?.group.selectedTab?.loadedWorkspace?.focusedController?.canInsertPath == true else {
                return true
            }
            dismiss(restoreFocus: false)
            owner?.toggleInsertPath()
            return true
        }
        if AppShortcutStore.shared.matches(event, action: .activity) {
            model?.cancelAndDismiss()
            return true
        }
        if super.performKeyEquivalent(with: event) {
            return true
        }
        // Over another app (Tecolot not active), AppKit does not send key equivalents to
        // NSApp.mainMenu, so the Edit menu commands (⌘C, ⌘V, ⌘X, ⌘A, ⌘Z) do not reach the
        // search field. Send them to the menu, as QuickTerminalPanel does.
        guard quickTerminal != nil, !NSApp.isActive, !isDispatchingMainMenuKeyEquivalent else {
            return false
        }
        guard !QuickTerminalPanel.shouldSuppressInactiveMenuKeyEquivalent(event) else {
            return false
        }
        isDispatchingMainMenuKeyEquivalent = true
        defer { isDispatchingMainMenuKeyEquivalent = false }
        return NSApp.mainMenu?.performKeyEquivalent(with: event) ?? false
    }

    private func handleGoToDirectoryShortcut() -> Bool {
        if case .directoryPicker = model?.currentScope {
            dismiss(restoreFocus: true)
        } else {
            model?.reset(initialScope: .directoryPicker(initialPath: nil))
        }
        return true
    }

    /// Exposed for unit testing with synthetic NSEvents.
    @discardableResult
    func handleKeyDown(_ event: NSEvent) -> Bool {
        if let editor = firstResponder as? NSTextView, editor.hasMarkedText() {
            return false
        }
        let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])

        // Built-in palette navigation keys always win over configurable shortcuts.
        // Always consume Tab and Shift-Tab so focus never leaves the search field.
        if event.keyCode == 48 {
            if flags.isEmpty {
                _ = model?.tabComplete()
                return true
            }
            if flags == .shift {
                return true
            }
        }

        // Ctrl+N / Ctrl+P navigation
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
                model?.handleEscape()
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
            case 115: // Home
                guard model?.currentScope.isTextEntryScope != true else { return false }
                selectFirst()
                return true
            case 119: // End
                guard model?.currentScope.isTextEntryScope != true else { return false }
                selectLast()
                return true
            case 36, 76: // Return / Enter
                model?.executeSelected()
                return true
            case 51: // Backspace on empty input pops scope chip
                if model?.query.isEmpty == true, model?.handleBackspaceOnEmpty() == true {
                    return true
                }
                return false
            default:
                break
            }
        }

        if AppShortcutStore.shared.matches(event, action: .commandPalette) {
            dismiss(restoreFocus: true)
            return true
        }
        if AppShortcutStore.shared.matches(event, action: .goToDirectory) {
            return handleGoToDirectoryShortcut()
        }
        if AppShortcutStore.shared.matches(event, action: .insertPath) {
            guard owner?.group.selectedTab?.loadedWorkspace?.focusedController?.canInsertPath == true else {
                return true
            }
            dismiss(restoreFocus: false)
            owner?.toggleInsertPath()
            return true
        }
        if AppShortcutStore.shared.matches(event, action: .activity) {
            model?.cancelAndDismiss()
            return true
        }

        return false
    }

    override func cancelOperation(_ sender: Any?) {
        model?.handleEscape()
    }

    private func moveSelection(by delta: Int) {
        ignoreStationaryPointer()
        model?.moveSelection(by: delta)
    }

    private func moveSelectionByPage(_ direction: Int) {
        ignoreStationaryPointer()
        model?.moveSelectionByPage(direction)
    }

    private func selectFirst() {
        ignoreStationaryPointer()
        model?.selectFirst()
    }

    private func selectLast() {
        ignoreStationaryPointer()
        model?.selectLast()
    }
}

// MARK: - Root Glass / Vibrancy Surface

@MainActor
private final class CommandPaletteRootView: NSView {
    let contentContainer = NSView()
    private let backgroundView: NSView
    private let borderLayer = CALayer()

    override init(frame: NSRect) {
        let radius = CommandPaletteMetrics.cornerRadius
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
