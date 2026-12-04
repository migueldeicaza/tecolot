import AppKit
import QuartzCore

/// Coordinates direct pointer-tracked sidebar tab dragging:
/// - Lifts a live `TabItemView` into the sidebar overlay (no AppKit blue drop-bar).
/// - Springs neighboring rows and group headers out of the way in real time.
/// - Suppresses hover highlights on all non-dragged rows and headers during drag.
/// - Handles edge autoscrolling, collapsed-group drop highlights, Escape cancel,
///   smooth spring settle, cross-window drops, and the floating tear-off preview panel.
@MainActor
final class SidebarTabDragCoordinator {
    static let detachThreshold: CGFloat = 28
    static let reattachInset: CGFloat = 8
    static let autoscrollMargin: CGFloat = 28
    static let lostMouseUpGracePeriod: Double = 0.20

    private enum Mode {
        case idle
        case local
        case localGroup
        case detached
        case crossWindowSidebar(SidebarTabBarView)
        case crossWindowHorizontal(HorizontalTabBarView)
        case settling
    }

    private struct ActiveDrag {
        let tab: TerminalTab
        let sourceGroup: TerminalTabGroup
        var model: SidebarTabDragModel
        let startPointerYInOverlay: CGFloat
        let startOriginYInOverlay: CGFloat
        let grabFractionX: CGFloat
        let liftedRow: TabItemView
        let placeholderView: DetachedTabPlaceholderView
    }

    private struct ActiveGroupDrag {
        let group: TerminalTabGroup
        var model: SidebarGroupDragModel
        let overlay: NSView
        let startOriginXInOverlay: CGFloat
        let startPointerYInOverlay: CGFloat
        let startOriginYInOverlay: CGFloat
        let liftView: SidebarGroupLiftView
        var physics: SidebarGroupDragPhysics
        var lastPhysicsTimestamp: Double
        var isSettlingPhysics: Bool
    }

    private struct ExternalDrag {
        let tab: TerminalTab
        let sourceGroup: TerminalTabGroup
        var model: SidebarTabDragModel
        let liftedRow: TabItemView?
        let grabOffsetY: CGFloat
    }

    @MainActor
    private final class DisplayLinkProxy: NSObject {
        weak var coordinator: SidebarTabDragCoordinator?

        init(coordinator: SidebarTabDragCoordinator) {
            self.coordinator = coordinator
        }

        @objc func step(_ link: CADisplayLink) {
            coordinator?.stepGroupPhysics()
        }
    }

    private weak var sidebar: SidebarTabBarView?
    private var mode: Mode = .idle
    private var active: ActiveDrag?
    private var activeGroup: ActiveGroupDrag?
    private var external: ExternalDrag?
    private var eventMonitor: Any?
    private var notificationObservers: [NSObjectProtocol] = []
    private var autoscrollTimer: Timer?
    private var groupDisplayLink: CADisplayLink?
    private var lastScreenPoint: NSPoint = .zero
    private let tearOffPreview = TabTearOffPreviewController()
    private var sessionGeneration = 0
    private var highlightedCollapsedGroupID: UUID?
    private var pendingSettleCompletion: (() -> Void)?
    private var sawPressedMouseButton = false
    private var mouseButtonReleasedTimestamp: Double?
    /// Overridable in tests to simulate lost mouse-up recovery.
    var mouseButtonsProvider: () -> Int = { NSEvent.pressedMouseButtons }
    /// Overridable in tests to drive deterministic physics and grace-period timestamps.
    var nowProvider: () -> Double = { CACurrentMediaTime() }
    /// Overridable in tests to simulate Reduce Motion without mutating system accessibility settings.
    var reduceMotionProvider: () -> Bool = { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }
    /// Overridable in tests to isolate reattachment from live host window stacking.
    var sourceWindowOccludedProvider: ((NSPoint, NSWindow) -> Bool)?

    init(sidebar: SidebarTabBarView) {
        self.sidebar = sidebar
    }

    deinit {
        if let eventMonitor {
            NSEvent.removeMonitor(eventMonitor)
        }
        for observer in notificationObservers {
            NotificationCenter.default.removeObserver(observer)
        }
        groupDisplayLink?.invalidate()
    }

    /// True while this sidebar owns an active drag, settle animation, or incoming external preview.
    var isActive: Bool {
        active != nil || activeGroup != nil || external != nil || isSettling
    }

    private var isSettling: Bool {
        if case .settling = mode {
            return true
        }
        return false
    }

    var draggedTabID: UUID? {
        active?.tab.id
    }

    var draggedGroupID: UUID? {
        activeGroup?.group.id
    }

    var currentGroupTiltDegrees: CGFloat {
        activeGroup?.physics.angleDegrees ?? 0
    }

    var currentGroupLiftFrame: NSRect? {
        activeGroup?.liftView.frame
    }

    var currentGroupLiftSuperview: NSView? {
        activeGroup?.liftView.superview
    }

    /// Checks whether the dragged tab or group still exists (e.g. wasn't closed mid-drag).
    func draggedTabStillExists() -> Bool {
        if let active {
            guard let groups = sidebar?.controller?.manager.groups else {
                return false
            }
            return groups.contains { group in
                group === active.sourceGroup && group.tabs.contains { $0 === active.tab }
            }
        }
        if let activeGroup {
            guard let groups = sidebar?.controller?.manager.groups else {
                return false
            }
            return groups.contains { $0 === activeGroup.group }
        }
        if let external {
            guard let groups = sidebar?.controller?.manager.groups else {
                return false
            }
            return groups.contains { group in
                group === external.sourceGroup && group.tabs.contains { $0 === external.tab }
            }
        }
        return true
    }

    // MARK: - Starting an Interactive Local Drag

    func beginDrag(
        tab: TerminalTab,
        cell: TabItemView,
        downEvent: NSEvent,
        currentEvent: NSEvent
    ) {
        if isSettling {
            flushPendingSettle()
        }
        guard let sidebar,
              let controller = sidebar.controller,
              let window = sidebar.window,
              active == nil,
              activeGroup == nil,
              !isSettling,
              let sourceGroup = controller.manager.groups.first(where: { $0.tabs.contains { $0 === tab } }),
              let sidebarModel = sidebar.model
        else {
            return
        }

        let sections = Self.dragSections(from: sidebarModel)
        let dragModel = SidebarTabDragModel(
            sections: sections,
            draggedTabID: tab.id,
            sourceGroupID: sourceGroup.id,
            isExternal: false
        )

        sessionGeneration += 1
        let chrome = sidebar.currentChrome()
        let preferences = TabStripPreferences()
        let rowWidth = max(0, sidebar.outline.bounds.width - SidebarTabDragModel.tabHorizontalInset * 2)

        let startRectInOverlay = sidebar.dragOverlay.convert(cell.bounds, from: cell)
        let downInOverlay = sidebar.dragOverlay.convert(downEvent.locationInWindow, from: nil)
        let grabFractionX = startRectInOverlay.width > 1
            ? min(1, max(0, (downInOverlay.x - startRectInOverlay.minX) / startRectInOverlay.width))
            : 0.5

        // Build crisp live lifted row in the overlay.
        let lifted = TabItemView(tab: tab, controller: controller)
        lifted.sidebar = sidebar
        lifted.isHoverSuppressed = true
        lifted.showDivider(false)
        lifted.configure(
            selected: true,
            key: true,
            chrome: chrome,
            preferences: preferences,
            windowPresence: .current
        )
        lifted.setDragLifted(true, animated: true)
        lifted.frame = NSRect(
            x: SidebarTabDragModel.tabHorizontalInset,
            y: startRectInOverlay.minY,
            width: rowWidth,
            height: SidebarTabDragModel.tabHeight
        )
        lifted.layoutSubtreeIfNeeded()
        sidebar.dragOverlay.addSubview(lifted)

        // Build dimmed return placeholder (shown only while detached in tear-off preview).
        let placeholder = DetachedTabPlaceholderView(frame: lifted.frame)
        placeholder.configure(
            tab: tab,
            preferences: preferences,
            appearance: sidebar.effectiveAppearance,
            scale: window.backingScaleFactor
        )
        placeholder.isHidden = true
        sidebar.placeholderOverlay.addSubview(placeholder)

        // Hide the underlying source cell without disturbing NSOutlineView's row hierarchy.
        cell.alphaValue = 0

        sidebar.setHoverSuppressed(true)

        active = ActiveDrag(
            tab: tab,
            sourceGroup: sourceGroup,
            model: dragModel,
            startPointerYInOverlay: downInOverlay.y,
            startOriginYInOverlay: startRectInOverlay.minY,
            grabFractionX: grabFractionX,
            liftedRow: lifted,
            placeholderView: placeholder
        )
        mode = .local
        sawPressedMouseButton = (mouseButtonsProvider() & 1) != 0
        mouseButtonReleasedTimestamp = nil
        lastScreenPoint = window.convertPoint(toScreen: currentEvent.locationInWindow)

        installMonitors(for: window)
        startAutoscrollTimer()
        handlePointerMoved(to: lastScreenPoint)
    }

    // MARK: - Starting an Interactive Group Section Drag

    func beginGroupDrag(
        group: TerminalTabGroup,
        header: SidebarGroupHeader,
        downEvent: NSEvent,
        currentEvent: NSEvent
    ) {
        if isSettling {
            flushPendingSettle()
        }
        guard let sidebar,
              let controller = sidebar.controller,
              let window = sidebar.window,
              active == nil,
              activeGroup == nil,
              !isSettling,
              let sidebarModel = sidebar.model,
              sidebarModel.sections.count > 1,
              let section = sidebarModel.sections.first(where: { $0.group === group })
        else {
            return
        }

        let sections = Self.dragSections(from: sidebarModel)
        let groupModel = SidebarGroupDragModel(sections: sections, draggedGroupID: group.id)

        sessionGeneration += 1
        let chrome = sidebar.currentChrome()
        let preferences = TabStripPreferences()
        let width = sidebar.outline.bounds.width
        let sectionHeight = groupModel.draggedHeight
        let overlay = groupOverlayView(for: sidebar)

        let sectionRectInOutline = NSRect(
            x: 0,
            y: groupModel.originalSlotOriginY,
            width: width,
            height: sectionHeight
        )
        let startRectInOverlay = overlay.convert(sectionRectInOutline, from: sidebar.outline)
        let downInOverlay = overlay.convert(downEvent.locationInWindow, from: nil)
        let grabFractionX = startRectInOverlay.width > 1
            ? min(0.95, max(0.05, (downInOverlay.x - startRectInOverlay.minX) / startRectInOverlay.width))
            : 0.5
        let grabFractionY = startRectInOverlay.height > 1
            ? min(1, max(0, (downInOverlay.y - startRectInOverlay.minY) / startRectInOverlay.height))
            : 0.25

        let motion = TabAnimationPolicy.layout(
            reduceMotion: reduceMotionProvider(),
            style: preferences.animationStyle
        )
        let physicsStyle = SidebarGroupDragPhysics.Style.from(
            motion: motion,
            animationStyle: preferences.animationStyle
        )
        let now = nowProvider()
        var physics = SidebarGroupDragPhysics(
            style: physicsStyle,
            pivotFractionX: grabFractionX,
            pivotFractionY: grabFractionY
        )
        let downScreenPoint = window.convertPoint(toScreen: downEvent.locationInWindow)
        let downTimestamp = downEvent.timestamp > 0 ? downEvent.timestamp : (now - (1.0 / 60.0))
        physics.recordPointer(screenPoint: downScreenPoint, timestamp: downTimestamp)

        let liftView = SidebarGroupLiftView(frame: startRectInOverlay)
        liftView.configure(
            group: group,
            visibleTabs: group.isCollapsed ? [] : section.tabs,
            sidebar: sidebar,
            controller: controller,
            chrome: chrome,
            preferences: preferences,
            key: window.isKeyWindow,
            appearance: sidebar.effectiveAppearance
        )
        overlay.addSubview(liftView)
        liftView.setElevated(
            true,
            appearance: sidebar.effectiveAppearance,
            motion: motion,
            snappy: preferences.animationStyle == "snappy",
            animated: true
        )

        // Hide the underlying outline rows belonging to this group section.
        let hiddenIDs = groupModel.draggedRowIDs
        for row in 0..<sidebar.outline.numberOfRows {
            if let id = sidebar.outlineItemID(at: row),
               hiddenIDs.contains(id),
               let rowView = sidebar.outline.rowView(atRow: row, makeIfNecessary: false) {
                rowView.alphaValue = 0
            }
        }

        sidebar.setHoverSuppressed(true)

        activeGroup = ActiveGroupDrag(
            group: group,
            model: groupModel,
            overlay: overlay,
            startOriginXInOverlay: startRectInOverlay.minX,
            startPointerYInOverlay: downInOverlay.y,
            startOriginYInOverlay: startRectInOverlay.minY,
            liftView: liftView,
            physics: physics,
            lastPhysicsTimestamp: now,
            isSettlingPhysics: false
        )
        mode = .localGroup
        sawPressedMouseButton = (mouseButtonsProvider() & 1) != 0
        mouseButtonReleasedTimestamp = nil
        lastScreenPoint = window.convertPoint(toScreen: currentEvent.locationInWindow)

        installMonitors(for: window)
        startAutoscrollTimer()
        startGroupDisplayLink(for: sidebar)
        handlePointerMoved(
            to: lastScreenPoint,
            eventTimestamp: currentEvent.timestamp > 0 ? currentEvent.timestamp : nil
        )
    }

    // MARK: - Event Monitors

    private func installMonitors(for window: NSWindow) {
        removeMonitors()
        eventMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDragged, .leftMouseUp, .keyDown]) { [weak self] event in
            guard let self, self.active != nil || self.activeGroup != nil else {
                return event
            }
            switch event.type {
            case .leftMouseDragged:
                if (self.mouseButtonsProvider() & 1) != 0 {
                    self.sawPressedMouseButton = true
                    self.mouseButtonReleasedTimestamp = nil
                }
                self.handlePointerMoved(
                    to: NSEvent.mouseLocation,
                    eventTimestamp: event.timestamp > 0 ? event.timestamp : nil
                )
                return nil
            case .leftMouseUp:
                self.handlePointerReleased(at: NSEvent.mouseLocation)
                return nil
            case .keyDown:
                if event.keyCode == 53 {
                    self.cancel(animated: true)
                    return nil
                }
                return event
            default:
                return event
            }
        }
        let appResign = NotificationCenter.default.addObserver(
            forName: NSApplication.didResignActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.cancel(animated: false)
            }
        }
        let windowResignKey = NotificationCenter.default.addObserver(
            forName: NSWindow.didResignKeyNotification,
            object: window,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.cancel(animated: false)
            }
        }
        let windowClose = NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification,
            object: window,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.cancel(animated: false)
            }
        }
        notificationObservers = [appResign, windowResignKey, windowClose]
    }

    private func removeMonitors() {
        if let eventMonitor {
            NSEvent.removeMonitor(eventMonitor)
            self.eventMonitor = nil
        }
        for observer in notificationObservers {
            NotificationCenter.default.removeObserver(observer)
        }
        notificationObservers.removeAll()
    }

    private func startAutoscrollTimer() {
        stopAutoscrollTimer()
        autoscrollTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.autoscrollTick()
            }
        }
    }

    private func stopAutoscrollTimer() {
        autoscrollTimer?.invalidate()
        autoscrollTimer = nil
    }

    private func startGroupDisplayLink(for sidebar: SidebarTabBarView) {
        stopGroupDisplayLink()
        let proxy = DisplayLinkProxy(coordinator: self)
        let link = sidebar.displayLink(target: proxy, selector: #selector(DisplayLinkProxy.step(_:)))
        link.add(to: .main, forMode: .common)
        groupDisplayLink = link
    }

    private func stopGroupDisplayLink() {
        groupDisplayLink?.invalidate()
        groupDisplayLink = nil
    }

    private func groupOverlayView(for sidebar: SidebarTabBarView) -> NSView {
        sidebar.controller?.groupDragOverlay ?? sidebar.dragOverlay
    }

    /// Advances the lifted group card's grab-pivot wobble spring (called by CADisplayLink and
    /// as a deterministic fallback during pointer updates / 60 Hz ticks).
    func stepGroupPhysics() {
        guard var drag = activeGroup else {
            stopGroupDisplayLink()
            return
        }
        let now = nowProvider()
        let dt = now - drag.lastPhysicsTimestamp
        guard dt >= 0.0005 else {
            return
        }
        drag.lastPhysicsTimestamp = now
        drag.physics.step(dt: dt, now: now, isSettling: drag.isSettlingPhysics)
        drag.liftView.applyTilt(drag.physics.rotationTransform(in: drag.liftView.bounds))
        activeGroup = drag
    }

    // MARK: - Pointer Tracking

    func handlePointerMoved(to screenPoint: NSPoint, eventTimestamp: Double? = nil) {
        if activeGroup != nil {
            guard !isSettling else {
                return
            }
            lastScreenPoint = screenPoint
            updateGroupPosition(screenPoint: screenPoint, eventTimestamp: eventTimestamp)
            return
        }
        guard let sidebar, let window = sidebar.window, active != nil else {
            return
        }
        lastScreenPoint = screenPoint

        let localInSidebar = sidebar.convert(window.convertPoint(fromScreen: screenPoint), from: nil)
        let canTearOff = (active?.sourceGroup.tabs.count ?? 0) > 1
        let otherWindowExists = hasOtherVisibleWindow(excluding: window)

        switch mode {
        case .local:
            let dxOutside = max(
                0,
                sidebar.bounds.minX - localInSidebar.x,
                localInSidebar.x - sidebar.bounds.maxX
            )
            let pointInWindow = window.convertPoint(fromScreen: screenPoint)
            let windowBounds = window.contentView?.bounds ?? NSRect(origin: .zero, size: window.frame.size)
            let dyOutsideWindow = max(
                0,
                windowBounds.minY - pointInWindow.y,
                pointInWindow.y - windowBounds.maxY
            )
            if (dxOutside >= Self.detachThreshold || dyOutsideWindow >= Self.detachThreshold)
                && (canTearOff || otherWindowExists) {
                transitionFromLocalToDetached(screenPoint: screenPoint)
            } else {
                updateLocalPosition(screenPoint: screenPoint)
            }

        case .detached, .crossWindowSidebar, .crossWindowHorizontal:
            let reattachBounds = sidebar.bounds.insetBy(dx: -Self.reattachInset, dy: 0)
            let pointInWindow = window.convertPoint(fromScreen: screenPoint)
            let windowBounds = window.contentView?.bounds ?? NSRect(origin: .zero, size: window.frame.size)
            let insideWindowY = pointInWindow.y >= windowBounds.minY - Self.reattachInset
                && pointInWindow.y <= windowBounds.maxY + Self.reattachInset
            let canReattach = !window.isMiniaturized
                && !sidebar.isHidden
                && reattachBounds.contains(localInSidebar)
                && insideWindowY
                && !isSourceWindowOccluded(at: screenPoint, sourceWindow: window)
            if canReattach {
                transitionToLocal(screenPoint: screenPoint)
            } else {
                updateDetachedOrCrossWindow(screenPoint: screenPoint)
            }

        case .idle, .localGroup, .settling:
            break
        }
    }

    private func updateGroupPosition(
        screenPoint: NSPoint,
        recordVelocity: Bool = true,
        eventTimestamp: Double? = nil
    ) {
        guard let sidebar, let window = sidebar.window, var drag = activeGroup else {
            return
        }
        let pointerInOverlay = drag.overlay.convert(window.convertPoint(fromScreen: screenPoint), from: nil)
        let scrollInOverlay = drag.overlay.convert(sidebar.scroll.bounds, from: sidebar.scroll)
        let rawOriginY = drag.startOriginYInOverlay + (pointerInOverlay.y - drag.startPointerYInOverlay)
        let minOriginY = scrollInOverlay.minY - 12
        let maxOriginY = max(minOriginY, scrollInOverlay.maxY - SidebarTabDragModel.headerHeight)
        let clampedOriginY = min(maxOriginY, max(minOriginY, rawOriginY))

        let width = sidebar.outline.bounds.width
        drag.liftView.frame = NSRect(
            x: drag.startOriginXInOverlay,
            y: clampedOriginY,
            width: width,
            height: drag.model.draggedHeight
        )

        if recordVelocity {
            let now = nowProvider()
            let sampleTime = eventTimestamp ?? now
            drag.physics.recordPointer(screenPoint: screenPoint, timestamp: sampleTime)
            let dt = now - drag.lastPhysicsTimestamp
            if dt >= 0.0005 {
                drag.lastPhysicsTimestamp = now
                drag.physics.step(dt: dt, now: now, isSettling: false)
                drag.liftView.applyTilt(drag.physics.rotationTransform(in: drag.liftView.bounds))
            }
        }

        let topInOutline = sidebar.outline.convert(
            NSPoint(x: drag.liftView.frame.minX, y: drag.liftView.frame.minY),
            from: drag.overlay
        ).y
        let changed = drag.model.updateTarget(forLiftedOriginY: topInOutline)
        activeGroup = drag
        if changed {
            applyDisplacements(
                drag.model.rowDisplacements(),
                excluding: drag.model.draggedRowIDs,
                animated: true
            )
        }
    }

    private func updateLocalPosition(screenPoint: NSPoint) {
        guard let sidebar, let window = sidebar.window, var drag = active else {
            return
        }
        let pointerInOverlay = sidebar.dragOverlay.convert(window.convertPoint(fromScreen: screenPoint), from: nil)
        let rawOriginY = drag.startOriginYInOverlay + (pointerInOverlay.y - drag.startPointerYInOverlay)
        let maxOriginY = max(0, sidebar.dragOverlay.bounds.height - SidebarTabDragModel.tabHeight)
        let clampedOriginY = min(maxOriginY, max(0, rawOriginY))

        let rowWidth = max(0, sidebar.outline.bounds.width - SidebarTabDragModel.tabHorizontalInset * 2)
        drag.liftedRow.frame = NSRect(
            x: SidebarTabDragModel.tabHorizontalInset,
            y: clampedOriginY,
            width: rowWidth,
            height: SidebarTabDragModel.tabHeight
        )

        let liftedCenterInOverlay = NSPoint(x: drag.liftedRow.frame.midX, y: drag.liftedRow.frame.midY)
        let liftedCenterInOutline = sidebar.outline.convert(liftedCenterInOverlay, from: sidebar.dragOverlay)
        let changed = drag.model.updateTarget(forPointerCenterY: liftedCenterInOutline.y)
        active = drag
        if changed {
            applyDisplacements(for: drag.model, animated: true)
            updateCollapsedHighlight(for: drag.model)
        }
    }

    private func transitionFromLocalToDetached(screenPoint: NSPoint) {
        guard let sidebar, let window = sidebar.window, var drag = active else {
            return
        }
        drag.model.setDetached()
        active = drag

        // Spring rows back to their resting slots and reveal the dimmed return placeholder.
        applyDisplacements(for: drag.model, animated: true)
        updateCollapsedHighlight(for: drag.model)
        positionPlaceholder(for: drag)
        drag.placeholderView.isHidden = false

        let liftedRectInWindow = drag.liftedRow.convert(drag.liftedRow.bounds, to: nil)
        let liftedScreenFrame = window.convertToScreen(liftedRectInWindow)
        drag.liftedRow.isHidden = true

        mode = .detached

        // If already directly over another Tecolot window's sidebar or horizontal tab bar,
        // route there immediately; otherwise show the floating tear-off preview (or compact tab chip for a sole tab).
        if !routeToCrossWindowTarget(screenPoint: screenPoint, showTearOffIfNone: false) {
            let previewStyle: TabTearOffPreviewController.Style = drag.sourceGroup.tabs.count > 1
                ? .windowPreview
                : .tabChip
            tearOffPreview.show(
                tab: drag.tab,
                chrome: sidebar.currentChrome(),
                theme: sidebar.currentTheme,
                appearance: sidebar.effectiveAppearance,
                preferences: TabStripPreferences(),
                sourceWindowFrame: window.frame,
                initialRowScreenFrame: liftedScreenFrame,
                pointerScreenPoint: screenPoint,
                grabFractionX: drag.grabFractionX,
                scale: window.backingScaleFactor,
                animated: true,
                style: previewStyle
            )
        }
    }

    private func transitionToLocal(screenPoint: NSPoint) {
        guard let sidebar, let window = sidebar.window, let drag = active else {
            return
        }
        clearCurrentCrossWindowTarget(commit: false)

        let pointerInOverlay = sidebar.dragOverlay.convert(window.convertPoint(fromScreen: screenPoint), from: nil)
        let rawOriginY = drag.startOriginYInOverlay + (pointerInOverlay.y - drag.startPointerYInOverlay)
        let maxOriginY = max(0, sidebar.dragOverlay.bounds.height - SidebarTabDragModel.tabHeight)
        let clampedOriginY = min(maxOriginY, max(0, rawOriginY))
        let rowWidth = max(0, sidebar.outline.bounds.width - SidebarTabDragModel.tabHorizontalInset * 2)
        let reentryRect = NSRect(
            x: SidebarTabDragModel.tabHorizontalInset,
            y: clampedOriginY,
            width: rowWidth,
            height: SidebarTabDragModel.tabHeight
        )
        let reentryScreenRect = window.convertToScreen(sidebar.dragOverlay.convert(reentryRect, to: nil))
        tearOffPreview.dismiss(toScreenFrame: reentryScreenRect, animated: false)

        drag.placeholderView.isHidden = true
        drag.liftedRow.frame = reentryRect
        drag.liftedRow.isHidden = false
        mode = .local
        updateLocalPosition(screenPoint: screenPoint)
    }

    private func updateDetachedOrCrossWindow(screenPoint: NSPoint) {
        guard let drag = active else {
            return
        }
        positionPlaceholder(for: drag)
        _ = routeToCrossWindowTarget(screenPoint: screenPoint, showTearOffIfNone: true)
    }

    /// Hit-tests other visible Tecolot windows' sidebars and horizontal tab bars.
    /// Returns `true` if routed to another window's tab container.
    @discardableResult
    private func routeToCrossWindowTarget(screenPoint: NSPoint, showTearOffIfNone: Bool) -> Bool {
        guard let sidebar, let sourceWindow = sidebar.window, let drag = active else {
            return false
        }

        if let target = hitTestOtherWindowTarget(at: screenPoint, excluding: sourceWindow) {
            switch target {
            case .sidebar(let targetSidebar):
                if case .crossWindowSidebar(let existing) = mode, existing === targetSidebar {
                    targetSidebar.dragCoordinator.updateExternalPreview(
                        tab: drag.tab,
                        sourceGroup: drag.sourceGroup,
                        screenPoint: screenPoint,
                        showsLiftedRow: true
                    )
                } else {
                    clearCurrentCrossWindowTarget(commit: false)
                    tearOffPreview.dismiss(animated: false)
                    mode = .crossWindowSidebar(targetSidebar)
                    targetSidebar.dragCoordinator.updateExternalPreview(
                        tab: drag.tab,
                        sourceGroup: drag.sourceGroup,
                        screenPoint: screenPoint,
                        showsLiftedRow: true
                    )
                }
                return true

            case .horizontal(let targetBar):
                if case .crossWindowHorizontal(let existing) = mode, existing !== targetBar {
                    clearCurrentCrossWindowTarget(commit: false)
                } else if case .crossWindowSidebar = mode {
                    clearCurrentCrossWindowTarget(commit: false)
                }
                tearOffPreview.dismiss(animated: false)
                mode = .crossWindowHorizontal(targetBar)
                targetBar.dragController.updateExternalPreview(
                    tab: drag.tab,
                    sourceGroup: drag.sourceGroup,
                    screenPoint: screenPoint,
                    showsLiftedTab: true
                )
                return true
            }
        }

        // Not over any other window's tab container -> detached tear-off preview.
        if case .crossWindowSidebar = mode {
            clearCurrentCrossWindowTarget(commit: false)
        } else if case .crossWindowHorizontal = mode {
            clearCurrentCrossWindowTarget(commit: false)
        }
        mode = .detached
        if showTearOffIfNone {
            let previewStyle: TabTearOffPreviewController.Style = drag.sourceGroup.tabs.count > 1
                ? .windowPreview
                : .tabChip
            if tearOffPreview.isVisible && tearOffPreview.currentStyle == previewStyle {
                tearOffPreview.update(pointerScreenPoint: screenPoint)
            } else {
                tearOffPreview.show(
                    tab: drag.tab,
                    chrome: sidebar.currentChrome(),
                    theme: sidebar.currentTheme,
                    appearance: sidebar.effectiveAppearance,
                    preferences: TabStripPreferences(),
                    sourceWindowFrame: sourceWindow.frame,
                    initialRowScreenFrame: .zero,
                    pointerScreenPoint: screenPoint,
                    grabFractionX: drag.grabFractionX,
                    scale: sourceWindow.backingScaleFactor,
                    animated: true,
                    style: previewStyle
                )
            }
        }
        return false
    }

    private func clearCurrentCrossWindowTarget(commit: Bool) {
        switch mode {
        case .crossWindowSidebar(let targetSidebar):
            targetSidebar.dragCoordinator.endExternalPreview(commit: commit)
        case .crossWindowHorizontal(let targetBar):
            targetBar.dragController.endExternalPreview(commit: commit)
        case .idle, .local, .localGroup, .detached, .settling:
            break
        }
    }

    // MARK: - Pointer Release & Commit / Cancel

    func handlePointerReleased(at screenPoint: NSPoint, animated: Bool = true) {
        if let groupDrag = activeGroup {
            removeMonitors()
            stopAutoscrollTimer()
            settleAndFinishGroup(drag: groupDrag, commit: true, animated: animated)
            return
        }
        guard let sidebar, let drag = active else {
            return
        }
        removeMonitors()
        stopAutoscrollTimer()

        switch mode {
        case .local:
            settleAndFinishLocal(drag: drag, commit: true, animated: animated)

        case .crossWindowSidebar(let targetSidebar):
            if !targetSidebar.dragCoordinator.endExternalPreview(commit: true) {
                targetSidebar.dragCoordinator.commitFallbackDrop(tab: drag.tab, from: drag.sourceGroup, at: screenPoint)
            }
            tearOffPreview.tearDown()
            finishCleanup()

        case .crossWindowHorizontal(let targetBar):
            if !targetBar.dragController.endExternalPreview(commit: true) {
                targetBar.dragController.commitFallbackDrop(tab: drag.tab, from: drag.sourceGroup, at: screenPoint)
            }
            tearOffPreview.tearDown()
            finishCleanup()

        case .detached:
            guard let controller = sidebar.controller,
                  drag.sourceGroup.tabs.count > 1,
                  drag.sourceGroup.tabs.contains(where: { $0 === drag.tab })
            else {
                // Sole tab cannot tear off to a duplicate new window; animate back to placeholder.
                cancel(animated: true)
                return
            }
            let grabOffset = tearOffPreview.grabOffsetX
            tearOffPreview.dismiss(animated: false)
            if let detached = controller.manager.moveToNewWindow(drag.tab, from: drag.sourceGroup, activate: true) as? TerminalWindowController,
               let newWindow = detached.window {
                let targetScreen = NSScreen.screens.first { $0.frame.contains(screenPoint) } ?? newWindow.screen
                let topLeft = TabTearOffPreviewController.detachedWindowTopLeft(
                    forDropScreenPoint: screenPoint,
                    windowSize: newWindow.frame.size,
                    grabOffsetX: grabOffset,
                    visibleScreenFrame: targetScreen?.visibleFrame
                )
                newWindow.setFrameTopLeftPoint(topLeft)
                newWindow.makeKeyAndOrderFront(nil)
            }
            finishCleanup()

        case .idle, .localGroup, .settling:
            finishCleanup()
        }
    }

    func cancel(animated: Bool) {
        removeMonitors()
        stopAutoscrollTimer()
        let wasCrossWindow: Bool
        switch mode {
        case .crossWindowSidebar, .crossWindowHorizontal:
            wasCrossWindow = true
        default:
            wasCrossWindow = false
        }
        clearCurrentCrossWindowTarget(commit: false)
        if wasCrossWindow {
            mode = .detached
        }

        if var groupDrag = activeGroup {
            groupDrag.model.resetToOriginal()
            activeGroup = groupDrag
            applyDisplacements(
                groupDrag.model.rowDisplacements(),
                excluding: groupDrag.model.draggedRowIDs,
                animated: animated
            )
            settleAndFinishGroup(drag: groupDrag, commit: false, animated: animated)
            return
        }

        if let external {
            _ = external
            endExternalPreview(commit: false)
            return
        }

        guard let sidebar, var drag = active else {
            tearOffPreview.tearDown()
            finishCleanup()
            return
        }

        if case .detached = mode {
            let returnScreenRect: NSRect?
            if let window = sidebar.window {
                positionPlaceholder(for: drag)
                returnScreenRect = window.convertToScreen(
                    sidebar.placeholderOverlay.convert(drag.placeholderView.frame, to: nil)
                )
            } else {
                returnScreenRect = nil
            }
            mode = .settling
            let expected = sessionGeneration
            let finishDismiss: () -> Void = { [weak self] in
                guard let self, self.sessionGeneration == expected else {
                    return
                }
                self.pendingSettleCompletion = nil
                self.finishCleanup()
            }
            pendingSettleCompletion = finishDismiss
            tearOffPreview.dismiss(toScreenFrame: returnScreenRect, animated: animated) {
                finishDismiss()
            }
            return
        }

        drag.model.resetToOriginal()
        active = drag
        applyDisplacements(for: drag.model, animated: animated)
        updateCollapsedHighlight(for: drag.model)
        settleAndFinishLocal(drag: drag, commit: false, animated: animated)
    }

    private func settleAndFinishLocal(drag: ActiveDrag, commit: Bool, animated: Bool = true) {
        guard let sidebar else {
            finishCleanup()
            return
        }
        mode = .settling
        let expected = sessionGeneration
        let target = drag.model.target
        let landingRect = rectInDragOverlay(for: target, model: drag.model) ?? drag.liftedRow.frame
        let collapsesIntoHeader: Bool
        if case .collapsedGroup = target, commit {
            collapsesIntoHeader = true
        } else {
            collapsesIntoHeader = false
        }

        let performCommit: () -> Void = { [weak self] in
            guard let self, self.sessionGeneration == expected else {
                return
            }
            self.pendingSettleCompletion = nil
            if commit && drag.model.hasOrderChanged {
                _ = self.commitTarget(target, tab: drag.tab, sourceGroup: drag.sourceGroup, in: sidebar)
            }
            self.finishCleanup()
        }

        let motion = TabAnimationPolicy.layout(
            reduceMotion: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
            style: TabStripPreferences().animationStyle
        )
        guard animated && motion != .immediate else {
            performCommit()
            return
        }

        pendingSettleCompletion = performCommit
        drag.liftedRow.setDragLifted(false, animated: true)
        let duration: TimeInterval = motion == .moving
            ? (TabStripPreferences().animationStyle == "snappy" ? 0.14 : 0.19)
            : 0.10
        NSAnimationContext.runAnimationGroup { context in
            context.duration = duration
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            drag.liftedRow.animator().frame = landingRect
            if collapsesIntoHeader {
                drag.liftedRow.animator().alphaValue = 0
            }
        } completionHandler: {
            Task { @MainActor in
                performCommit()
            }
        }
    }

    private func settleAndFinishGroup(drag: ActiveGroupDrag, commit: Bool, animated: Bool = true) {
        guard let sidebar else {
            finishCleanup()
            return
        }
        mode = .settling
        let expected = sessionGeneration
        let targetY = commit ? drag.model.currentSlotOriginY : drag.model.originalSlotOriginY
        let landingInOutline = NSRect(
            x: 0,
            y: targetY,
            width: sidebar.outline.bounds.width,
            height: drag.model.draggedHeight
        )
        let landingRect = drag.overlay.convert(landingInOutline, from: sidebar.outline)

        let performCommit: () -> Void = { [weak self] in
            guard let self, self.sessionGeneration == expected else {
                return
            }
            self.pendingSettleCompletion = nil
            if commit && drag.model.hasOrderChanged,
               let controller = sidebar.controller,
               let model = sidebar.model {
                let remainingVisibleIDs = model.sections
                    .map(\.group.id)
                    .filter { $0 != drag.group.id }
                let insertion = SidebarGroupDragModel.insertionIndex(
                    allGroupIDs: controller.manager.groups.map(\.id),
                    visibleRemainingIDs: remainingVisibleIDs,
                    targetIndex: drag.model.targetIndex
                )
                controller.manager.reorderGroup(drag.group, insertion: insertion)
            }
            self.finishCleanup()
        }

        let preferences = TabStripPreferences()
        let motion = TabAnimationPolicy.layout(
            reduceMotion: reduceMotionProvider(),
            style: preferences.animationStyle
        )
        guard animated && motion != .immediate else {
            performCommit()
            return
        }

        var settlingDrag = drag
        settlingDrag.isSettlingPhysics = true
        activeGroup = settlingDrag

        pendingSettleCompletion = performCommit
        let snappy = preferences.animationStyle == "snappy"
        settlingDrag.liftView.setElevated(
            false,
            appearance: sidebar.effectiveAppearance,
            motion: motion,
            snappy: snappy,
            animated: true
        )
        let duration: TimeInterval = motion == .moving
            ? (snappy ? 0.16 : 0.21)
            : 0.10
        NSAnimationContext.runAnimationGroup { context in
            context.duration = duration
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            settlingDrag.liftView.animator().frame = landingRect
        } completionHandler: {
            Task { @MainActor in
                performCommit()
            }
        }
    }

    private func flushPendingSettle() {
        let completion = pendingSettleCompletion
        pendingSettleCompletion = nil
        completion?()
    }

    private func commitTarget(
        _ target: SidebarDragTarget,
        tab: TerminalTab,
        sourceGroup: TerminalTabGroup,
        in sidebar: SidebarTabBarView
    ) -> Bool {
        guard let controller = sidebar.controller, let model = sidebar.model else {
            return false
        }
        switch target {
        case .slot(let targetGroupID, let targetIndex):
            guard let section = model.sections.first(where: { $0.group.id == targetGroupID }) else {
                return false
            }
            let targetGroup = section.group
            let remainingVisible = section.tabs.filter { $0 !== tab }
            let insertion = SidebarTabDragModel.insertionIndex(
                allTabIDs: targetGroup.tabs.map(\.id),
                visibleRemainingIDs: remainingVisible.map(\.id),
                targetIndex: targetIndex
            )
            if sourceGroup === targetGroup {
                controller.manager.reorder(tab, in: sourceGroup, insertion: insertion)
            } else {
                controller.manager.move(tab, from: sourceGroup, to: targetGroup, insertion: insertion)
            }
            return true

        case .collapsedGroup(let targetGroupID):
            guard let targetGroup = controller.manager.groups.first(where: { $0.id == targetGroupID }),
                  sourceGroup !== targetGroup
            else {
                return false
            }
            controller.manager.move(tab, from: sourceGroup, to: targetGroup, insertion: targetGroup.tabs.count)
            return true

        case .detached:
            return false
        }
    }

    private func finishCleanup() {
        sessionGeneration += 1
        pendingSettleCompletion = nil
        removeMonitors()
        stopAutoscrollTimer()
        stopGroupDisplayLink()
        tearOffPreview.tearDown()

        if let drag = active {
            drag.liftedRow.removeFromSuperview()
            drag.placeholderView.removeFromSuperview()
            sidebar?.restoreCellOpacity(for: drag.tab.id)
        }
        if let groupDrag = activeGroup {
            groupDrag.liftView.removeFromSuperview()
        }
        active = nil
        activeGroup = nil
        mode = .idle
        sawPressedMouseButton = false
        mouseButtonReleasedTimestamp = nil

        guard let sidebar else {
            return
        }
        clearCollapsedHighlight()
        clearAllRowTransforms(in: sidebar)
        sidebar.setHoverSuppressed(false)
        (sidebar.window as? TerminalWindow)?.finishTabPointerGesture()
        sidebar.finishDragLifecycle()
    }

    // MARK: - Incoming External Preview (Cross-Window Sidebar & Horizontal Tab Bar Drops)

    func updateExternalPreview(
        tab: TerminalTab,
        sourceGroup: TerminalTabGroup,
        screenPoint: NSPoint,
        showsLiftedRow: Bool
    ) {
        guard let sidebar, let window = sidebar.window, let sidebarModel = sidebar.model else {
            return
        }
        if external == nil || external?.tab !== tab {
            clearExternalViews()
            let sections = Self.dragSections(from: sidebarModel)
            // Every Tecolot sidebar lists all live groups, so the dragged tab may already
            // appear in `sections`. When it does, treat it as an existing row (remove it
            // from its resting slot and hide its original cell) so preview and commit agree.
            let alreadyListed = sections.contains { $0.tabIDs.contains(tab.id) }
            let dragModel = SidebarTabDragModel(
                sections: sections,
                draggedTabID: tab.id,
                sourceGroupID: sourceGroup.id,
                isExternal: !alreadyListed
            )
            if alreadyListed {
                sidebar.setCellAlpha(0, for: tab.id)
            }
            let lifted: TabItemView?
            if showsLiftedRow {
                let view = TabItemView(tab: tab, controller: sidebar.controller)
                view.sidebar = sidebar
                view.isHoverSuppressed = true
                view.showDivider(false)
                view.configure(
                    selected: true,
                    key: true,
                    chrome: sidebar.currentChrome(),
                    preferences: TabStripPreferences(),
                    windowPresence: .current
                )
                view.setDragLifted(true, animated: false)
                sidebar.dragOverlay.addSubview(view)
                lifted = view
            } else {
                lifted = nil
            }
            sidebar.setHoverSuppressed(true)
            external = ExternalDrag(
                tab: tab,
                sourceGroup: sourceGroup,
                model: dragModel,
                liftedRow: lifted,
                grabOffsetY: SidebarTabDragModel.tabHeight / 2
            )
            startAutoscrollTimer()
        }

        lastScreenPoint = screenPoint
        guard var ext = external else {
            return
        }
        let pointerInOverlay = sidebar.dragOverlay.convert(window.convertPoint(fromScreen: screenPoint), from: nil)
        let rowWidth = max(0, sidebar.outline.bounds.width - SidebarTabDragModel.tabHorizontalInset * 2)
        let clampedOriginY = min(
            max(0, sidebar.dragOverlay.bounds.height - SidebarTabDragModel.tabHeight),
            max(0, pointerInOverlay.y - ext.grabOffsetY)
        )
        ext.liftedRow?.frame = NSRect(
            x: SidebarTabDragModel.tabHorizontalInset,
            y: clampedOriginY,
            width: rowWidth,
            height: SidebarTabDragModel.tabHeight
        )
        ext.liftedRow?.layoutSubtreeIfNeeded()

        let pointerInOutline = sidebar.outline.convert(window.convertPoint(fromScreen: screenPoint), from: nil)
        _ = ext.model.updateTarget(forPointerCenterY: pointerInOutline.y)
        external = ext
        applyDisplacements(for: ext.model, animated: true)
        updateCollapsedHighlight(for: ext.model)
    }

    @discardableResult
    func endExternalPreview(commit: Bool) -> Bool {
        stopAutoscrollTimer()
        guard let sidebar, let ext = external else {
            return false
        }
        let committed: Bool
        if commit && ext.model.hasOrderChanged {
            committed = commitTarget(ext.model.target, tab: ext.tab, sourceGroup: ext.sourceGroup, in: sidebar)
        } else {
            committed = false
        }
        clearExternalViews()
        external = nil
        clearCollapsedHighlight()
        clearAllRowTransforms(in: sidebar)
        sidebar.setHoverSuppressed(false)
        sidebar.finishDragLifecycle()
        return committed
    }

    func commitFallbackDrop(tab: TerminalTab, from sourceGroup: TerminalTabGroup, at screenPoint: NSPoint) {
        guard sourceGroup.tabs.contains(where: { $0 === tab }) else {
            return
        }
        updateExternalPreview(tab: tab, sourceGroup: sourceGroup, screenPoint: screenPoint, showsLiftedRow: false)
        _ = endExternalPreview(commit: true)
    }

    private func clearExternalViews() {
        if let ext = external {
            ext.liftedRow?.removeFromSuperview()
            sidebar?.restoreCellOpacity(for: ext.tab.id)
        }
    }

    // MARK: - Row Displacement & Autoscroll

    func applyCurrentDisplacement(to rowView: NSTableRowView, forRow row: Int) {
        guard let sidebar, let id = sidebar.outlineItemID(at: row) else {
            return
        }
        if let groupDrag = activeGroup {
            if groupDrag.model.draggedRowIDs.contains(id) {
                rowView.alphaValue = 0
                return
            }
            let deltaY = groupDrag.model.rowDisplacements()[id] ?? 0
            rowView.wantsLayer = true
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            rowView.layer?.removeAnimation(forKey: "dragRowDisplacement")
            rowView.layer?.transform = CATransform3DMakeTranslation(0, deltaY, 0)
            CATransaction.commit()
            return
        }
        guard let model = active?.model ?? external?.model else {
            return
        }
        if !model.isExternal && id == model.draggedTabID {
            (rowView.view(atColumn: 0) as? TabItemView)?.alphaValue = 0
            return
        }
        let deltaY = model.rowDisplacements()[id] ?? 0
        rowView.wantsLayer = true
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        rowView.layer?.removeAnimation(forKey: "dragRowDisplacement")
        rowView.layer?.transform = CATransform3DMakeTranslation(0, deltaY, 0)
        CATransaction.commit()
    }

    private func applyDisplacements(for model: SidebarTabDragModel, animated: Bool) {
        let excluded: Set<UUID> = model.isExternal ? [] : [model.draggedTabID]
        applyDisplacements(model.rowDisplacements(), excluding: excluded, animated: animated)
    }

    private func applyDisplacements(_ displacements: [UUID: CGFloat], excluding excludedIDs: Set<UUID>, animated: Bool) {
        guard let sidebar else {
            return
        }
        let motion = TabAnimationPolicy.layout(
            reduceMotion: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
            style: TabStripPreferences().animationStyle
        )
        let shouldSpring = animated && motion == .moving
        let snappy = TabStripPreferences().animationStyle == "snappy"

        // Enumerate all available row views (including prepared overdraw rows outside
        // `visibleRect`) so rows scrolling into view never carry stale displacements.
        sidebar.outline.enumerateAvailableRowViews { rowView, row in
            guard row >= 0,
                  let id = sidebar.outlineItemID(at: row),
                  !excludedIDs.contains(id)
            else {
                return
            }
            let targetY = displacements[id] ?? 0
            rowView.wantsLayer = true
            guard let layer = rowView.layer else {
                return
            }
            let currentY = layer.presentation()?.transform.m42 ?? layer.transform.m42
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.transform = CATransform3DMakeTranslation(0, targetY, 0)
            CATransaction.commit()

            if shouldSpring && abs(currentY - targetY) > 0.25 {
                let spring = CASpringAnimation(keyPath: "transform.translation.y")
                let response: Double = snappy ? 0.18 : 0.28
                let dampingRatio: Double = snappy ? 1.0 : 0.90
                spring.mass = 1
                spring.stiffness = pow(2 * .pi / response, 2)
                spring.damping = 2 * dampingRatio * sqrt(spring.stiffness)
                spring.fromValue = currentY
                spring.toValue = targetY
                spring.duration = spring.settlingDuration
                layer.add(spring, forKey: "dragRowDisplacement")
            } else {
                layer.removeAnimation(forKey: "dragRowDisplacement")
            }
        }
    }

    private func clearAllRowTransforms(in sidebar: SidebarTabBarView) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for row in 0..<sidebar.outline.numberOfRows {
            if let rowView = sidebar.outline.rowView(atRow: row, makeIfNecessary: false) {
                rowView.alphaValue = 1
                rowView.layer?.removeAnimation(forKey: "dragRowDisplacement")
                rowView.layer?.transform = CATransform3DIdentity
            }
        }
        CATransaction.commit()
    }

    private func updateCollapsedHighlight(for model: SidebarTabDragModel) {
        let nextID: UUID?
        if case .collapsedGroup(let groupID) = model.target {
            nextID = groupID
        } else {
            nextID = nil
        }
        guard nextID != highlightedCollapsedGroupID else {
            return
        }
        highlightedCollapsedGroupID = nextID
        sidebar?.setDropHighlightedGroup(nextID)
    }

    private func clearCollapsedHighlight() {
        highlightedCollapsedGroupID = nil
        sidebar?.setDropHighlightedGroup(nil)
    }

    private func positionPlaceholder(for drag: ActiveDrag) {
        guard let sidebar, let originY = drag.model.originalSlotOriginY else {
            return
        }
        let rowWidth = max(0, sidebar.outline.bounds.width - SidebarTabDragModel.tabHorizontalInset * 2)
        let rectInOutline = NSRect(
            x: SidebarTabDragModel.tabHorizontalInset,
            y: originY,
            width: rowWidth,
            height: SidebarTabDragModel.tabHeight
        )
        drag.placeholderView.frame = sidebar.placeholderOverlay.convert(rectInOutline, from: sidebar.outline)
    }

    private func rectInDragOverlay(for target: SidebarDragTarget, model: SidebarTabDragModel) -> NSRect? {
        guard let sidebar, let y = model.slotOriginY(for: target) else {
            return nil
        }
        let rowWidth = max(0, sidebar.outline.bounds.width - SidebarTabDragModel.tabHorizontalInset * 2)
        let height: CGFloat
        if case .collapsedGroup = target {
            height = 25
        } else {
            height = SidebarTabDragModel.tabHeight
        }
        let yAdjust: CGFloat
        if case .collapsedGroup = target {
            yAdjust = 7
        } else {
            yAdjust = 0
        }
        let rectInOutline = NSRect(
            x: SidebarTabDragModel.tabHorizontalInset,
            y: y + yAdjust,
            width: rowWidth,
            height: height
        )
        return sidebar.dragOverlay.convert(rectInOutline, from: sidebar.outline)
    }

    private func autoscrollTick() {
        if activeGroup != nil {
            stepGroupPhysics()
        }
        if (active != nil || activeGroup != nil) && !isSettling {
            let pressed = (mouseButtonsProvider() & 1) != 0
            if pressed {
                sawPressedMouseButton = true
                mouseButtonReleasedTimestamp = nil
            } else if sawPressedMouseButton {
                // NSEvent.pressedMouseButtons polls HID state ahead of the AppKit event queue.
                // Skip if a .leftMouseUp is already queued, and otherwise wait through a brief
                // grace period so a normal drop during a main-thread hitch is never cancelled.
                let hasQueuedMouseUp = NSApp.nextEvent(
                    matching: .leftMouseUp,
                    until: .distantPast,
                    inMode: .default,
                    dequeue: false
                ) != nil
                if hasQueuedMouseUp {
                    mouseButtonReleasedTimestamp = nil
                } else {
                    let now = nowProvider()
                    if let releasedAt = mouseButtonReleasedTimestamp {
                        if now - releasedAt >= Self.lostMouseUpGracePeriod {
                            cancel(animated: false)
                            return
                        }
                    } else {
                        mouseButtonReleasedTimestamp = now
                    }
                }
            }
        }
        guard let sidebar, let window = sidebar.window else {
            return
        }
        let shouldScroll: Bool
        if active != nil, case .local = mode {
            shouldScroll = true
        } else if activeGroup != nil, case .localGroup = mode {
            shouldScroll = true
        } else if external != nil {
            shouldScroll = true
        } else {
            shouldScroll = false
        }
        guard shouldScroll else {
            return
        }

        let pointInScroll = sidebar.scroll.convert(window.convertPoint(fromScreen: lastScreenPoint), from: nil)
        let scrollHeight = sidebar.scroll.bounds.height
        let margin = Self.autoscrollMargin
        let delta: CGFloat
        if pointInScroll.y < margin {
            let fraction = max(0, min(1, (margin - pointInScroll.y) / margin))
            delta = -(2 + fraction * 8)
        } else if pointInScroll.y > scrollHeight - margin {
            let fraction = max(0, min(1, (pointInScroll.y - (scrollHeight - margin)) / margin))
            delta = 2 + fraction * 8
        } else {
            return
        }

        let clip = sidebar.scroll.contentView
        let maxY = max(0, sidebar.outline.frame.height - clip.bounds.height)
        guard maxY > 0 else {
            return
        }
        let nextY = min(maxY, max(0, clip.bounds.minY + delta))
        guard abs(nextY - clip.bounds.minY) > 0.1 else {
            return
        }
        clip.scroll(to: NSPoint(x: 0, y: nextY))
        sidebar.scroll.reflectScrolledClipView(clip)

        if active != nil {
            updateLocalPosition(screenPoint: lastScreenPoint)
        } else if activeGroup != nil {
            updateGroupPosition(screenPoint: lastScreenPoint, recordVelocity: false)
        } else if let ext = external {
            updateExternalPreview(
                tab: ext.tab,
                sourceGroup: ext.sourceGroup,
                screenPoint: lastScreenPoint,
                showsLiftedRow: ext.liftedRow != nil
            )
        }
    }

    /// Recomputes the active drag target when the user scrolls the sidebar via wheel or trackpad mid-drag.
    func handleScrollBoundsDidChange() {
        guard !isSettling else {
            return
        }
        if let drag = active {
            switch mode {
            case .local:
                updateLocalPosition(screenPoint: lastScreenPoint)
            case .detached, .crossWindowSidebar, .crossWindowHorizontal:
                positionPlaceholder(for: drag)
            case .idle, .localGroup, .settling:
                break
            }
        } else if activeGroup != nil {
            updateGroupPosition(screenPoint: lastScreenPoint, recordVelocity: false)
        } else if let ext = external {
            updateExternalPreview(
                tab: ext.tab,
                sourceGroup: ext.sourceGroup,
                screenPoint: lastScreenPoint,
                showsLiftedRow: ext.liftedRow != nil
            )
        }
    }

    // MARK: - Cross-Window Hit Testing

    nonisolated struct WindowHitCandidate: Equatable, Sendable {
        let isSourceWindow: Bool
        /// Floating/transient panels (tear-off preview, ActivityPanel, GroupSwitcherPanel, popovers, etc.)
        /// that should not occlude normal windows beneath them during drag hit-testing.
        let isFloatingPanel: Bool
        let isVisible: Bool
        let isMiniaturized: Bool
        let isOnActiveSpace: Bool
        let isTecolotWindow: Bool
        let frame: NSRect
    }

    /// Resolves the frontmost non-occluded Tecolot window index at `screenPoint`.
    /// Source windows and standard non-Tecolot windows occlude windows beneath them;
    /// inactive Spaces and floating/utility panels are ignored.
    nonisolated static func frontmostCandidateIndex(
        at screenPoint: NSPoint,
        candidates: [WindowHitCandidate]
    ) -> Int? {
        for (index, candidate) in candidates.enumerated() {
            if candidate.isFloatingPanel {
                continue
            }
            guard candidate.isVisible,
                  !candidate.isMiniaturized,
                  candidate.isOnActiveSpace,
                  candidate.frame.contains(screenPoint)
            else {
                continue
            }
            if candidate.isSourceWindow || !candidate.isTecolotWindow {
                return nil
            }
            return index
        }
        return nil
    }

    /// Returns `true` when another visible standard window on the active Space sits in front of
    /// `sourceWindow` at `screenPoint`, preventing reattachment into an occluded bar or sidebar.
    /// Small transient utility panels (`NSPanel` / non-normal level) do not block reattachment.
    nonisolated static func isSourceWindowOccluded(
        at screenPoint: NSPoint,
        candidates: [WindowHitCandidate]
    ) -> Bool {
        for candidate in candidates {
            if candidate.isFloatingPanel {
                continue
            }
            guard candidate.isVisible,
                  !candidate.isMiniaturized,
                  candidate.isOnActiveSpace,
                  candidate.frame.contains(screenPoint)
            else {
                continue
            }
            return !candidate.isSourceWindow
        }
        return false
    }

    /// Builds hit-test candidates for `orderedWindows`. Terminal windows (even if pinned/floating
    /// above `.normal` level) are never marked as `isFloatingPanel` so they remain valid drop
    /// targets and occluders; only non-terminal utility panels / non-normal windows are skipped.
    static func makeHitCandidates(
        orderedWindows: [NSWindow],
        sourceWindow: NSWindow,
        tecolotWindowIDs: Set<ObjectIdentifier>
    ) -> [WindowHitCandidate] {
        orderedWindows.map { window in
            let isTecolot = tecolotWindowIDs.contains(ObjectIdentifier(window))
            return WindowHitCandidate(
                isSourceWindow: window === sourceWindow,
                isFloatingPanel: !isTecolot && (window is NSPanel || window.level != .normal),
                isVisible: window.isVisible,
                isMiniaturized: window.isMiniaturized,
                isOnActiveSpace: window.isOnActiveSpace,
                isTecolotWindow: isTecolot,
                frame: window.frame
            )
        }
    }

    private func isSourceWindowOccluded(at screenPoint: NSPoint, sourceWindow: NSWindow) -> Bool {
        if let provider = sourceWindowOccludedProvider {
            return provider(screenPoint, sourceWindow)
        }
        guard let manager = sidebar?.controller?.manager else {
            return false
        }
        let tecolotWindowIDs = Set(
            manager.windows.compactMap { ($0 as? TerminalWindowController)?.window.map(ObjectIdentifier.init) }
        )
        let candidates = Self.makeHitCandidates(
            orderedWindows: NSApp.orderedWindows,
            sourceWindow: sourceWindow,
            tecolotWindowIDs: tecolotWindowIDs
        )
        return Self.isSourceWindowOccluded(at: screenPoint, candidates: candidates)
    }

    private enum CrossWindowTarget {
        case sidebar(SidebarTabBarView)
        case horizontal(HorizontalTabBarView)
    }

    private func hasOtherVisibleWindow(excluding sourceWindow: NSWindow) -> Bool {
        guard let manager = sidebar?.controller?.manager else {
            return false
        }
        return manager.windows.contains { candidate in
            guard let wc = candidate as? TerminalWindowController,
                  let win = wc.window,
                  win !== sourceWindow,
                  win.isVisible,
                  !win.isMiniaturized,
                  win.isOnActiveSpace
            else {
                return false
            }
            return true
        }
    }

    private func hitTestOtherWindowTarget(at screenPoint: NSPoint, excluding sourceWindow: NSWindow) -> CrossWindowTarget? {
        guard let manager = sidebar?.controller?.manager else {
            return nil
        }
        let controllersByWindow: [ObjectIdentifier: TerminalWindowController] = Dictionary(
            uniqueKeysWithValues: manager.windows.compactMap { candidate in
                guard let wc = candidate as? TerminalWindowController, let win = wc.window else {
                    return nil
                }
                return (ObjectIdentifier(win), wc)
            }
        )

        let ordered = NSApp.orderedWindows
        let candidates = Self.makeHitCandidates(
            orderedWindows: ordered,
            sourceWindow: sourceWindow,
            tecolotWindowIDs: Set(controllersByWindow.keys)
        )
        guard let hitIndex = Self.frontmostCandidateIndex(at: screenPoint, candidates: candidates) else {
            return nil
        }
        let window = ordered[hitIndex]
        guard let wc = controllersByWindow[ObjectIdentifier(window)] else {
            return nil
        }
        let pointInWindow = window.convertPoint(fromScreen: screenPoint)
        if !wc.sidebar.isHidden {
            let pt = wc.sidebar.convert(pointInWindow, from: nil)
            if wc.sidebar.bounds.contains(pt) {
                return .sidebar(wc.sidebar)
            }
        }
        if !wc.tabBar.isHidden {
            let pt = wc.tabBar.convert(pointInWindow, from: nil)
            if wc.tabBar.bounds.insetBy(dx: 0, dy: -6).contains(pt) {
                return .horizontal(wc.tabBar)
            }
        }
        return nil
    }

    // MARK: - Helpers

    private static func dragSections(from model: SidebarModel) -> [SidebarDragSection] {
        model.sections.map { section in
            SidebarDragSection(
                groupID: section.group.id,
                isCollapsed: section.group.isCollapsed,
                tabIDs: section.tabs.map(\.id)
            )
        }
    }
}

/// Non-hit-testing flipped container inside `SidebarGroupLiftView`.
@MainActor
private final class FlippedGroupDragContainer: NSView {
    override var isFlipped: Bool {
        true
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }
}

/// Floating Liquid Glass section card lifted into the window-level `groupDragOverlay`
/// while reordering a group/session section. Matches Rex's 1.00× crisp layout, 20 pt continuous
/// corner radius (clamped to capsule radius for collapsed headers), outer-only elevation shadow,
/// and grab-pivot wobble transform.
@MainActor
private final class SidebarGroupLiftView: NSView {
    private static let horizontalInset: CGFloat = 6
    private static let maxCornerRadius: CGFloat = 20
    private static let shadowSpreadPadding: CGFloat = 48

    private let cardHost = FlippedGroupDragContainer()
    private let shadowCutout = FlippedGroupDragContainer()
    private let shadowCutoutMask = CAShapeLayer()
    private let shadowView = FlippedGroupDragContainer()
    private let glassContainer = FlippedGroupDragContainer()
    private var glassView: NSView?
    private var fallbackRimLayer: CALayer?
    private let contentContainer = FlippedGroupDragContainer()
    private var headerView: SidebarGroupHeader?
    private var tabViews: [TabItemView] = []

    override var isFlipped: Bool {
        true
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.masksToBounds = false
        setAccessibilityElement(false)

        cardHost.wantsLayer = true
        cardHost.layer?.masksToBounds = false
        cardHost.setAccessibilityElement(false)
        addSubview(cardHost)

        // Outer-only shadow wrapper: masks out the rounded card interior so drop shadow
        // never muddies the translucent Liquid Glass backdrop.
        shadowCutout.wantsLayer = true
        shadowCutout.layer?.masksToBounds = false
        shadowCutout.alphaValue = 0
        shadowCutout.setAccessibilityElement(false)
        cardHost.addSubview(shadowCutout)

        shadowView.wantsLayer = true
        shadowView.layer?.masksToBounds = false
        shadowView.layer?.backgroundColor = NSColor.black.cgColor
        shadowView.setAccessibilityElement(false)
        shadowCutout.addSubview(shadowView)

        glassContainer.wantsLayer = true
        glassContainer.layer?.masksToBounds = false
        glassContainer.alphaValue = 0
        glassContainer.setAccessibilityElement(false)
        cardHost.addSubview(glassContainer)

        if #available(macOS 26.0, *) {
            let glass = NSGlassEffectView(frame: .zero)
            glass.wantsLayer = true
            glass.style = .regular
            glass.cornerRadius = Self.maxCornerRadius
            glass.setAccessibilityElement(false)
            glassContainer.addSubview(glass)
            glassView = glass
        } else {
            let material = NSVisualEffectView(frame: .zero)
            material.material = .popover
            material.blendingMode = .withinWindow
            material.state = .active
            material.wantsLayer = true
            material.layer?.cornerRadius = Self.maxCornerRadius
            material.layer?.cornerCurve = .continuous
            material.layer?.masksToBounds = true
            material.setAccessibilityElement(false)
            glassContainer.addSubview(material)
            glassView = material

            let rim = CALayer()
            rim.cornerRadius = Self.maxCornerRadius
            rim.cornerCurve = .continuous
            rim.borderWidth = 1
            glassContainer.layer?.addSublayer(rim)
            fallbackRimLayer = rim
        }

        // Content stays a sibling above `glassContainer` so fading the glass shell in/out
        // during pop-out and settle never blinks or fades the session title and tab rows.
        contentContainer.wantsLayer = true
        contentContainer.layer?.masksToBounds = false
        contentContainer.setAccessibilityElement(false)
        cardHost.addSubview(contentContainer)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    func configure(
        group: TerminalTabGroup,
        visibleTabs: [TerminalTab],
        sidebar: SidebarTabBarView,
        controller: TerminalWindowController,
        chrome: TabStripChrome,
        preferences: TabStripPreferences,
        key: Bool,
        appearance: NSAppearance
    ) {
        self.appearance = appearance
        headerView?.removeFromSuperview()
        tabViews.forEach { $0.removeFromSuperview() }
        tabViews = []

        let dark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        if #available(macOS 26.0, *), let glass = glassView as? NSGlassEffectView {
            glass.tintColor = chrome.bar.withAlphaComponent(dark ? 0.14 : 0.10)
        } else if let rim = fallbackRimLayer {
            rim.borderColor = NSColor.white.withAlphaComponent(dark ? 0.18 : 0.65).cgColor
        }

        shadowView.layer?.shadowColor = NSColor.black.cgColor
        shadowView.layer?.shadowOpacity = dark ? 0.36 : 0.18
        shadowView.layer?.shadowRadius = 14
        shadowView.layer?.shadowOffset = CGSize(width: 0, height: 6)

        let header = SidebarGroupHeader(group: group, sidebar: sidebar)
        header.isHoverSuppressed = true
        header.setAccessibilityElement(false)
        contentContainer.addSubview(header)
        headerView = header

        for tab in visibleTabs {
            let cell = TabItemView(tab: tab, controller: controller)
            cell.sidebar = sidebar
            cell.isHoverSuppressed = true
            cell.showDivider(false)
            cell.setAccessibilityElement(false)
            let presence = sidebar.windowPresence(for: tab, in: group)
            cell.configure(
                selected: controller.group === group && group.selection == tab.id,
                key: key,
                chrome: chrome,
                preferences: preferences,
                windowPresence: presence
            )
            contentContainer.addSubview(cell)
            tabViews.append(cell)
        }
        needsLayout = true
        layoutSubtreeIfNeeded()
    }

    func applyTilt(_ transform: CATransform3D) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        cardHost.layer?.transform = transform
        CATransaction.commit()
    }

    func setElevated(
        _ elevated: Bool,
        appearance: NSAppearance,
        motion: TabAnimationPolicy,
        snappy: Bool,
        animated: Bool
    ) {
        let dark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        shadowView.layer?.shadowOpacity = dark ? 0.36 : 0.18

        let targetAlpha: CGFloat = elevated ? 1 : 0
        guard animated && motion != .immediate else {
            glassContainer.alphaValue = targetAlpha
            shadowCutout.alphaValue = targetAlpha
            return
        }

        let duration: TimeInterval
        if elevated {
            duration = motion == .moving ? (snappy ? 0.10 : 0.12) : 0.10
        } else {
            duration = motion == .moving ? (snappy ? 0.16 : 0.21) : 0.10
        }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = duration
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            glassContainer.animator().alphaValue = targetAlpha
            shadowCutout.animator().alphaValue = targetAlpha
        }
    }

    override func layout() {
        super.layout()
        cardHost.frame = bounds
        contentContainer.frame = bounds

        let cardRect = NSRect(
            x: Self.horizontalInset,
            y: 2,
            width: max(0, bounds.width - Self.horizontalInset * 2),
            height: max(0, bounds.height - 2)
        )
        let radius = min(Self.maxCornerRadius, max(0, floor(cardRect.height / 2)))

        glassContainer.frame = cardRect
        glassView?.frame = glassContainer.bounds
        if #available(macOS 26.0, *), let glass = glassView as? NSGlassEffectView {
            glass.cornerRadius = radius
        } else {
            glassView?.layer?.cornerRadius = radius
            fallbackRimLayer?.frame = glassContainer.bounds
            fallbackRimLayer?.cornerRadius = radius
        }

        let pad = Self.shadowSpreadPadding
        shadowCutout.frame = bounds.insetBy(dx: -pad, dy: -pad)
        let cardInCutout = NSRect(
            x: cardRect.minX + pad,
            y: cardRect.minY + pad,
            width: cardRect.width,
            height: cardRect.height
        )
        shadowView.frame = cardInCutout
        shadowView.layer?.cornerRadius = radius
        shadowView.layer?.cornerCurve = .continuous
        if cardRect.width > 0, cardRect.height > 0 {
            let shadowPath = CGPath(
                roundedRect: shadowView.bounds,
                cornerWidth: radius,
                cornerHeight: radius,
                transform: nil
            )
            shadowView.layer?.shadowPath = shadowPath

            let maskPath = CGMutablePath()
            maskPath.addRect(shadowCutout.bounds)
            maskPath.addRoundedRect(in: cardInCutout, cornerWidth: radius, cornerHeight: radius)
            shadowCutoutMask.frame = shadowCutout.bounds
            shadowCutoutMask.path = maskPath
            shadowCutoutMask.fillRule = .evenOdd
            shadowCutout.layer?.mask = shadowCutoutMask
        }

        headerView?.frame = NSRect(x: 10, y: 7, width: max(0, bounds.width - 20), height: 25)
        let rowWidth = max(0, bounds.width - SidebarTabDragModel.tabHorizontalInset * 2)
        for (index, cell) in tabViews.enumerated() {
            cell.frame = NSRect(
                x: SidebarTabDragModel.tabHorizontalInset,
                y: SidebarTabDragModel.headerHeight + CGFloat(index) * SidebarTabDragModel.tabHeight,
                width: rowWidth,
                height: SidebarTabDragModel.tabHeight
            )
        }
    }
}
