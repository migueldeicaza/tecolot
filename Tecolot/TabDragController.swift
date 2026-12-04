import AppKit
import QuartzCore

/// Coordinates direct pointer-tracked horizontal tab dragging:
/// - Lifts a live `TabItemView` with elevated capsule shadow into the strip's drag overlay.
/// - Reflows neighboring tabs smoothly in real time with horizontal boundary hysteresis.
/// - Shows the dimmed `↩` return placeholder and floating `TabTearOffPreviewController`
///   terminal preview card when pulled outside the tab bar, with seamless reattachment.
/// - Routes cross-window drops into other active-Space horizontal tab bars or sidebars
///   while respecting source-window occlusion.
@MainActor
final class TabDragController: NSObject {
    static let detachThreshold: CGFloat = 28
    static let reattachInset: CGFloat = 8
    static let autoscrollMargin: CGFloat = 28
    static let lostMouseUpGracePeriod: Double = 0.20
    nonisolated static let slotBoundaryHysteresis: CGFloat = 4

    private enum Mode {
        case idle
        case local
        case detached
        case crossWindowHorizontal(HorizontalTabBarView)
        case crossWindowSidebar(SidebarTabBarView)
        case settling
    }

    private struct ActiveDrag {
        let tab: TerminalTab
        let sourceGroup: TerminalTabGroup
        let snapshotTabIDs: [UUID]
        let originalIndex: Int
        var targetSlot: Int
        let startPointerXInOverlay: CGFloat
        let startOriginXInOverlay: CGFloat
        let grabFractionX: CGFloat
        let liftedTab: TabItemView
        let placeholderView: DetachedTabPlaceholderView
    }

    private struct ExternalDrag {
        let tab: TerminalTab
        let sourceGroup: TerminalTabGroup
        let snapshotTabIDs: [UUID]
        let alreadyInBar: Bool
        var targetInsertion: Int
        let liftedTab: TabItemView?
        let grabOffsetX: CGFloat
    }

    private weak var bar: HorizontalTabBarView?
    private var mode: Mode = .idle
    private var active: ActiveDrag?
    private var external: ExternalDrag?
    private var eventMonitor: Any?
    private var notificationObservers: [NSObjectProtocol] = []
    private var autoscrollTimer: Timer?
    private var lastScreenPoint: NSPoint = .zero
    private let tearOffPreview = TabTearOffPreviewController()
    private var sessionGeneration = 0
    private var pendingSettleCompletion: (() -> Void)?
    private var sawPressedMouseButton = false
    private var mouseButtonReleasedTimestamp: Double?
    /// Overridable in tests to simulate lost mouse-up recovery.
    var mouseButtonsProvider: () -> Int = { NSEvent.pressedMouseButtons }
    /// Overridable in tests to drive deterministic lost-mouse-up grace period timing.
    var nowProvider: () -> Double = { CACurrentMediaTime() }
    /// Overridable in tests to isolate reattachment from live host window stacking.
    var sourceWindowOccludedProvider: ((NSPoint, NSWindow) -> Bool)?

    init(bar: HorizontalTabBarView) {
        self.bar = bar
    }

    deinit {
        if let eventMonitor {
            NSEvent.removeMonitor(eventMonitor)
        }
        for observer in notificationObservers {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    var isActive: Bool {
        active != nil || external != nil || isSettling
    }

    private var isSettling: Bool {
        if case .settling = mode {
            return true
        }
        return false
    }

    var isShowingTearOffPreview: Bool {
        tearOffPreview.isVisible
    }

    var isShowingWindowTearOffPreview: Bool {
        tearOffPreview.isShowingWindowPreview
    }

    var draggedTabID: UUID? {
        active?.tab.id
    }

    func draggedTabStillExists() -> Bool {
        if let active {
            guard let groups = bar?.controller?.manager.groups else {
                return false
            }
            return groups.contains { group in
                group === active.sourceGroup && group.tabs.contains { $0 === active.tab }
            }
        }
        if let external {
            guard let groups = bar?.controller?.manager.groups else {
                return false
            }
            return groups.contains { group in
                group === external.sourceGroup && group.tabs.contains { $0 === external.tab }
            }
        }
        return true
    }

    // MARK: - Pure Horizontal Reorder Math

    nonisolated static func targetSlot(
        forCenterX x: CGFloat,
        currentSlot: Int,
        count: Int,
        step: CGFloat,
        hysteresis: CGFloat = slotBoundaryHysteresis
    ) -> Int {
        guard count > 1, step > 0 else {
            return 0
        }
        let clampedCurrent = max(0, min(count - 1, currentSlot))
        let currentMin = CGFloat(clampedCurrent) * step
        let currentMax = currentMin + step
        if x >= currentMin - hysteresis && x <= currentMax + hysteresis {
            return clampedCurrent
        }
        return max(0, min(count - 1, Int(floor(x / step))))
    }

    nonisolated static func reorderInsertion(sourceIndex: Int, targetSlot: Int) -> Int {
        targetSlot > sourceIndex ? targetSlot + 1 : targetSlot
    }

    /// Translates `targetSlot` (computed against `snapshotIDs` while `configure` was deferred)
    /// into a live `manager.reorder` insertion index against `liveIDs`.
    /// Returns `nil` when `draggedID` is no longer present or no position change is needed.
    nonisolated static func liveReorderInsertion(
        draggedID: UUID,
        snapshotIDs: [UUID],
        targetSlot: Int,
        liveIDs: [UUID]
    ) -> Int? {
        guard let liveSource = liveIDs.firstIndex(of: draggedID) else {
            return nil
        }
        let snapshotRemaining = snapshotIDs.filter { $0 != draggedID }
        let liveRemaining = liveIDs.filter { $0 != draggedID }
        let clampedSlot = max(0, min(snapshotRemaining.count, targetSlot))
        let liveTargetSlot: Int
        if let anchorIndex = snapshotRemaining[clampedSlot...].lazy.compactMap({ liveRemaining.firstIndex(of: $0) }).first {
            liveTargetSlot = anchorIndex
        } else {
            liveTargetSlot = liveRemaining.count
        }
        guard liveTargetSlot != liveSource else {
            return nil
        }
        return reorderInsertion(sourceIndex: liveSource, targetSlot: liveTargetSlot)
    }

    /// Translates an external preview's `targetInsertion` (computed against `snapshotIDs` while
    /// `HorizontalTabBarView.configure` was deferred) into a live insertion index in `liveIDs`.
    nonisolated static func liveExternalInsertion(
        draggedID: UUID,
        snapshotIDs: [UUID],
        targetInsertion: Int,
        liveIDs: [UUID],
        isSameGroup: Bool
    ) -> Int? {
        if isSameGroup {
            guard let snapshotSource = snapshotIDs.firstIndex(of: draggedID) else {
                return nil
            }
            let targetSlot = TabStripLayout.reorderIndex(
                source: snapshotSource,
                insertion: targetInsertion,
                count: snapshotIDs.count
            )
            return liveReorderInsertion(
                draggedID: draggedID,
                snapshotIDs: snapshotIDs,
                targetSlot: targetSlot,
                liveIDs: liveIDs
            )
        }
        let clamped = max(0, min(snapshotIDs.count, targetInsertion))
        if let anchorIndex = snapshotIDs[clamped...].lazy.compactMap({ liveIDs.firstIndex(of: $0) }).first {
            return anchorIndex
        }
        return liveIDs.count
    }

    // MARK: - Starting an Interactive Drag

    func begin(tab: TerminalTab, cell: TabItemView, event: NSEvent) {
        begin(tab: tab, cell: cell, downEvent: event, currentEvent: event)
    }

    func begin(tab: TerminalTab, cell: TabItemView, downEvent: NSEvent, currentEvent: NSEvent) {
        if isSettling {
            flushPendingSettle()
        }
        guard let bar,
              let owner = bar.controller,
              let window = bar.window,
              active == nil,
              !isSettling,
              let originalIndex = owner.group.tabs.firstIndex(where: { $0 === tab })
        else {
            return
        }

        sessionGeneration += 1
        let chrome = bar.currentChrome()
        let preferences = bar.currentPreferences
        let startRectInOverlay = bar.dragOverlay.convert(cell.bounds, from: cell)
        let downInOverlay = bar.dragOverlay.convert(downEvent.locationInWindow, from: nil)
        let grabFractionX = startRectInOverlay.width > 1
            ? min(1, max(0, (downInOverlay.x - startRectInOverlay.minX) / startRectInOverlay.width))
            : 0.5

        let lifted = TabItemView(tab: tab, controller: owner)
        lifted.bar = bar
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
            x: startRectInOverlay.minX,
            y: 0,
            width: startRectInOverlay.width,
            height: 32
        )
        lifted.layoutSubtreeIfNeeded()
        bar.dragOverlay.addSubview(lifted)

        let placeholder = DetachedTabPlaceholderView(frame: lifted.frame)
        placeholder.configure(
            tab: tab,
            preferences: preferences,
            appearance: bar.effectiveAppearance,
            scale: window.backingScaleFactor
        )
        placeholder.isHidden = true
        bar.placeholderOverlay.addSubview(placeholder)

        bar.setHoverSuppressed(true)
        bar.showDrop(at: originalIndex, tabID: tab.id, showsIndicator: false, hidesDraggedCell: true)

        active = ActiveDrag(
            tab: tab,
            sourceGroup: owner.group,
            snapshotTabIDs: bar.cells.map(\.tab.id),
            originalIndex: originalIndex,
            targetSlot: originalIndex,
            startPointerXInOverlay: downInOverlay.x,
            startOriginXInOverlay: startRectInOverlay.minX,
            grabFractionX: grabFractionX,
            liftedTab: lifted,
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

    // MARK: - Event Monitors & Autoscroll

    private func installMonitors(for window: NSWindow) {
        removeMonitors()
        eventMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDragged, .leftMouseUp, .keyDown]) { [weak self] event in
            guard let self, self.active != nil else {
                return event
            }
            switch event.type {
            case .leftMouseDragged:
                if (self.mouseButtonsProvider() & 1) != 0 {
                    self.sawPressedMouseButton = true
                    self.mouseButtonReleasedTimestamp = nil
                }
                self.handlePointerMoved(to: NSEvent.mouseLocation)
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

    // MARK: - Pointer Tracking

    func handlePointerMoved(to screenPoint: NSPoint) {
        guard let bar, let window = bar.window, active != nil else {
            return
        }
        lastScreenPoint = screenPoint

        let pointInWindow = window.convertPoint(fromScreen: screenPoint)
        let localInBar = bar.convert(pointInWindow, from: nil)
        let windowBounds = window.contentView?.bounds ?? NSRect(origin: .zero, size: window.frame.size)
        let canTearOff = (active?.sourceGroup.tabs.count ?? 0) > 1
        let otherWindowExists = hasOtherVisibleWindow(excluding: window)

        switch mode {
        case .local:
            let dyOutsideBar = max(
                0,
                bar.bounds.minY - localInBar.y,
                localInBar.y - bar.bounds.maxY
            )
            let dxOutsideWindow = max(
                0,
                windowBounds.minX - pointInWindow.x,
                pointInWindow.x - windowBounds.maxX
            )
            if (dyOutsideBar >= Self.detachThreshold || dxOutsideWindow >= Self.detachThreshold)
                && (canTearOff || otherWindowExists) {
                transitionFromLocalToDetached(screenPoint: screenPoint)
            } else {
                updateLocalPosition(screenPoint: screenPoint)
            }

        case .detached, .crossWindowHorizontal, .crossWindowSidebar:
            let reattachBounds = bar.bounds.insetBy(dx: 0, dy: -Self.reattachInset)
            let insideWindowX = pointInWindow.x >= windowBounds.minX - Self.reattachInset
                && pointInWindow.x <= windowBounds.maxX + Self.reattachInset
            let canReattach = !window.isMiniaturized
                && !bar.isHidden
                && reattachBounds.contains(localInBar)
                && insideWindowX
                && !isSourceWindowOccluded(at: screenPoint, sourceWindow: window)
            if canReattach {
                transitionToLocal(screenPoint: screenPoint)
            } else {
                updateDetachedOrCrossWindow(screenPoint: screenPoint)
            }

        case .idle, .settling:
            break
        }
    }

    private func updateLocalPosition(screenPoint: NSPoint) {
        guard let bar, let window = bar.window, var drag = active else {
            return
        }
        let geometry = bar.stripLayout
        let tabWidth = max(1, geometry.cellWidth)
        let pointerInOverlay = bar.dragOverlay.convert(window.convertPoint(fromScreen: screenPoint), from: nil)
        let rawOriginX = drag.startOriginXInOverlay + (pointerInOverlay.x - drag.startPointerXInOverlay)
        let maxOriginX = max(0, bar.dragOverlay.bounds.width - tabWidth)
        let clampedOriginX = min(maxOriginX, max(0, rawOriginX))

        drag.liftedTab.frame = NSRect(x: clampedOriginX, y: 0, width: tabWidth, height: 32)
        drag.liftedTab.layoutSubtreeIfNeeded()

        let liftedCenterScreen = window.convertPoint(
            toScreen: bar.dragOverlay.convert(NSPoint(x: drag.liftedTab.frame.midX, y: 16), to: nil)
        )
        if let centerXInTrack = bar.xInTrack(fromScreen: liftedCenterScreen) {
            let nextSlot = Self.targetSlot(
                forCenterX: centerXInTrack,
                currentSlot: drag.targetSlot,
                count: bar.cells.count,
                step: geometry.step
            )
            if nextSlot != drag.targetSlot {
                drag.targetSlot = nextSlot
                bar.showDrop(at: nextSlot, tabID: drag.tab.id, showsIndicator: false, hidesDraggedCell: true)
            }
        }
        active = drag
    }

    private func transitionFromLocalToDetached(screenPoint: NSPoint) {
        guard let bar, let window = bar.window, var drag = active else {
            return
        }
        drag.targetSlot = drag.originalIndex
        active = drag

        // Restore neighboring tabs to their resting slots and display the dimmed `↩` return placeholder.
        bar.showDrop(at: drag.originalIndex, tabID: drag.tab.id, showsIndicator: false, hidesDraggedCell: true)
        positionPlaceholder(for: drag)
        drag.placeholderView.isHidden = false

        let liftedRectInWindow = drag.liftedTab.convert(drag.liftedTab.bounds, to: nil)
        let liftedScreenFrame = window.convertToScreen(liftedRectInWindow)
        drag.liftedTab.isHidden = true

        mode = .detached

        if !routeToCrossWindowTarget(screenPoint: screenPoint, showTearOffIfNone: false) {
            let previewStyle: TabTearOffPreviewController.Style = drag.sourceGroup.tabs.count > 1
                ? .windowPreview
                : .tabChip
            tearOffPreview.show(
                tab: drag.tab,
                chrome: bar.currentChrome(),
                theme: bar.currentTheme,
                appearance: bar.effectiveAppearance,
                preferences: bar.currentPreferences,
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
        guard let bar, let window = bar.window, let drag = active else {
            return
        }
        clearCurrentCrossWindowTarget(commit: false)

        let geometry = bar.stripLayout
        let tabWidth = max(1, geometry.cellWidth)
        let pointerInOverlay = bar.dragOverlay.convert(window.convertPoint(fromScreen: screenPoint), from: nil)
        let rawOriginX = drag.startOriginXInOverlay + (pointerInOverlay.x - drag.startPointerXInOverlay)
        let maxOriginX = max(0, bar.dragOverlay.bounds.width - tabWidth)
        let clampedOriginX = min(maxOriginX, max(0, rawOriginX))
        let reentryRect = NSRect(x: clampedOriginX, y: 0, width: tabWidth, height: 32)
        let reentryScreenRect = window.convertToScreen(bar.dragOverlay.convert(reentryRect, to: nil))
        tearOffPreview.dismiss(toScreenFrame: reentryScreenRect, animated: false)

        drag.placeholderView.isHidden = true
        drag.liftedTab.frame = reentryRect
        drag.liftedTab.isHidden = false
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

    @discardableResult
    private func routeToCrossWindowTarget(screenPoint: NSPoint, showTearOffIfNone: Bool) -> Bool {
        guard let bar, let sourceWindow = bar.window, let drag = active else {
            return false
        }

        if let target = hitTestOtherWindowTarget(at: screenPoint, excluding: sourceWindow) {
            switch target {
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

            case .sidebar(let targetSidebar):
                if case .crossWindowSidebar(let existing) = mode, existing !== targetSidebar {
                    clearCurrentCrossWindowTarget(commit: false)
                } else if case .crossWindowHorizontal = mode {
                    clearCurrentCrossWindowTarget(commit: false)
                }
                tearOffPreview.dismiss(animated: false)
                mode = .crossWindowSidebar(targetSidebar)
                targetSidebar.dragCoordinator.updateExternalPreview(
                    tab: drag.tab,
                    sourceGroup: drag.sourceGroup,
                    screenPoint: screenPoint,
                    showsLiftedRow: true
                )
                return true
            }
        }

        if case .crossWindowHorizontal = mode {
            clearCurrentCrossWindowTarget(commit: false)
        } else if case .crossWindowSidebar = mode {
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
                    chrome: bar.currentChrome(),
                    theme: bar.currentTheme,
                    appearance: bar.effectiveAppearance,
                    preferences: bar.currentPreferences,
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
        case .crossWindowHorizontal(let targetBar):
            targetBar.dragController.endExternalPreview(commit: commit)
        case .crossWindowSidebar(let targetSidebar):
            targetSidebar.dragCoordinator.endExternalPreview(commit: commit)
        case .idle, .local, .detached, .settling:
            break
        }
    }

    // MARK: - Pointer Release & Cancel

    func handlePointerReleased(at screenPoint: NSPoint, animated: Bool = true) {
        guard let bar, let drag = active else {
            return
        }
        removeMonitors()
        stopAutoscrollTimer()

        switch mode {
        case .local:
            settleAndFinishLocal(drag: drag, commit: true, animated: animated)

        case .crossWindowHorizontal(let targetBar):
            if !targetBar.dragController.endExternalPreview(commit: true) {
                targetBar.dragController.commitFallbackDrop(tab: drag.tab, from: drag.sourceGroup, at: screenPoint)
            }
            tearOffPreview.tearDown()
            finishCleanup(suppressNextReflow: false)

        case .crossWindowSidebar(let targetSidebar):
            if !targetSidebar.dragCoordinator.endExternalPreview(commit: true) {
                targetSidebar.dragCoordinator.commitFallbackDrop(tab: drag.tab, from: drag.sourceGroup, at: screenPoint)
            }
            tearOffPreview.tearDown()
            finishCleanup(suppressNextReflow: false)

        case .detached:
            guard let owner = bar.controller,
                  drag.sourceGroup.tabs.count > 1,
                  drag.sourceGroup.tabs.contains(where: { $0 === drag.tab })
            else {
                cancel(animated: animated)
                return
            }
            let grabOffset = tearOffPreview.grabOffsetX
            tearOffPreview.dismiss(animated: false)
            if let detached = owner.manager.moveToNewWindow(drag.tab, from: drag.sourceGroup, activate: true) as? TerminalWindowController,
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
            finishCleanup(suppressNextReflow: false)

        case .idle, .settling:
            finishCleanup(suppressNextReflow: false)
        }
    }

    func cancel(animated: Bool) {
        removeMonitors()
        stopAutoscrollTimer()
        let wasCrossWindow: Bool
        switch mode {
        case .crossWindowHorizontal, .crossWindowSidebar:
            wasCrossWindow = true
        default:
            wasCrossWindow = false
        }
        clearCurrentCrossWindowTarget(commit: false)
        if wasCrossWindow {
            mode = .detached
        }

        if external != nil {
            endExternalPreview(commit: false)
            return
        }

        guard let bar, var drag = active else {
            tearOffPreview.tearDown()
            finishCleanup(suppressNextReflow: false)
            return
        }

        if case .detached = mode {
            let returnScreenRect: NSRect?
            if let window = bar.window {
                positionPlaceholder(for: drag)
                returnScreenRect = window.convertToScreen(
                    bar.placeholderOverlay.convert(drag.placeholderView.frame, to: nil)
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
                self.finishCleanup(suppressNextReflow: false)
            }
            pendingSettleCompletion = finishDismiss
            tearOffPreview.dismiss(toScreenFrame: returnScreenRect, animated: animated) {
                finishDismiss()
            }
            return
        }

        drag.targetSlot = drag.originalIndex
        active = drag
        bar.showDrop(at: drag.originalIndex, tabID: drag.tab.id, showsIndicator: false, hidesDraggedCell: true)
        settleAndFinishLocal(drag: drag, commit: false, animated: animated)
    }

    private func settleAndFinishLocal(drag: ActiveDrag, commit: Bool, animated: Bool) {
        guard let bar else {
            finishCleanup(suppressNextReflow: false)
            return
        }
        mode = .settling
        let expected = sessionGeneration
        let targetSlot = commit ? drag.targetSlot : drag.originalIndex
        let landingRect = bar.slotFrameInOverlay(at: targetSlot, in: bar.dragOverlay)

        let performCommit: () -> Void = { [weak self] in
            guard let self, self.sessionGeneration == expected else {
                return
            }
            self.pendingSettleCompletion = nil
            var moved = false
            let liveBefore = drag.sourceGroup.tabs.map(\.id)
            if commit,
               let owner = bar.controller,
               let insertion = Self.liveReorderInsertion(
                   draggedID: drag.tab.id,
                   snapshotIDs: drag.snapshotTabIDs,
                   targetSlot: drag.targetSlot,
                   liveIDs: liveBefore
               ) {
                owner.manager.reorder(drag.tab, in: drag.sourceGroup, insertion: insertion)
                moved = true
            }
            // Only suppress reflow when the group's membership didn't change mid-drag.
            let membershipUnchanged = Set(drag.snapshotTabIDs) == Set(drag.sourceGroup.tabs.map(\.id))
            self.finishCleanup(suppressNextReflow: moved && membershipUnchanged)
        }

        let motion = TabAnimationPolicy.layout(
            reduceMotion: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
            style: bar.currentPreferences.animationStyle
        )
        guard animated && motion != .immediate else {
            performCommit()
            return
        }

        pendingSettleCompletion = performCommit
        drag.liftedTab.setDragLifted(false, animated: true)
        let duration: TimeInterval = motion == .moving
            ? (bar.currentPreferences.animationStyle == "snappy" ? 0.14 : 0.19)
            : 0.10
        NSAnimationContext.runAnimationGroup { context in
            context.duration = duration
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            drag.liftedTab.animator().frame = landingRect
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

    private func finishCleanup(suppressNextReflow: Bool) {
        sessionGeneration += 1
        pendingSettleCompletion = nil
        removeMonitors()
        stopAutoscrollTimer()
        tearOffPreview.tearDown()

        if let drag = active {
            drag.liftedTab.removeFromSuperview()
            drag.placeholderView.removeFromSuperview()
        }
        active = nil
        mode = .idle
        sawPressedMouseButton = false
        mouseButtonReleasedTimestamp = nil

        guard let bar else {
            return
        }
        bar.showDrop(at: nil)
        bar.setHoverSuppressed(false)
        (bar.window as? TerminalWindow)?.finishTabPointerGesture()
        bar.finishDragLifecycle(suppressNextReflow: suppressNextReflow)
    }

    // MARK: - Incoming External Preview (Cross-Window Horizontal & Sidebar Drops)

    func updateExternalPreview(
        tab: TerminalTab,
        sourceGroup: TerminalTabGroup,
        screenPoint: NSPoint,
        showsLiftedTab: Bool
    ) {
        guard let bar, let window = bar.window else {
            return
        }
        let isNewExternal = external == nil || external?.tab !== tab
        if isNewExternal {
            clearExternalViews()
            let alreadyInBar = bar.cells.contains { $0.tab.id == tab.id }
            let geometry = bar.stripLayout
            let tabWidth = max(65, geometry.cellWidth)
            let lifted: TabItemView?
            if showsLiftedTab {
                let view = TabItemView(tab: tab, controller: bar.controller)
                view.bar = bar
                view.isHoverSuppressed = true
                view.showDivider(false)
                view.configure(
                    selected: true,
                    key: true,
                    chrome: bar.currentChrome(),
                    preferences: bar.currentPreferences,
                    windowPresence: .current
                )
                view.setDragLifted(true, animated: false)
                view.frame = NSRect(x: 0, y: 0, width: tabWidth, height: 32)
                bar.dragOverlay.addSubview(view)
                lifted = view
            } else {
                lifted = nil
            }
            bar.setHoverSuppressed(true)
            external = ExternalDrag(
                tab: tab,
                sourceGroup: sourceGroup,
                snapshotTabIDs: bar.cells.map(\.tab.id),
                alreadyInBar: alreadyInBar,
                targetInsertion: bar.cells.count,
                liftedTab: lifted,
                grabOffsetX: tabWidth / 2
            )
            startAutoscrollTimer()
        }

        lastScreenPoint = screenPoint
        guard var ext = external else {
            return
        }
        let geometry = bar.stripLayout
        let tabWidth = max(65, geometry.cellWidth)
        let pointerInOverlay = bar.dragOverlay.convert(window.convertPoint(fromScreen: screenPoint), from: nil)
        let maxOriginX = max(0, bar.dragOverlay.bounds.width - tabWidth)
        let clampedOriginX = min(maxOriginX, max(0, pointerInOverlay.x - ext.grabOffsetX))
        ext.liftedTab?.frame = NSRect(x: clampedOriginX, y: 0, width: tabWidth, height: 32)
        ext.liftedTab?.layoutSubtreeIfNeeded()

        let insertion = bar.dropIndex(screenPoint: screenPoint)
        let displayIndex: Int
        if ext.alreadyInBar, let old = bar.cells.firstIndex(where: { $0.tab === tab }) {
            displayIndex = TabStripLayout.reorderIndex(source: old, insertion: insertion, count: bar.cells.count)
        } else {
            displayIndex = insertion
        }
        let previousInsertion = ext.targetInsertion
        ext.targetInsertion = insertion
        external = ext
        if isNewExternal || previousInsertion != insertion {
            bar.showDrop(at: displayIndex, tabID: tab.id, showsIndicator: !showsLiftedTab, hidesDraggedCell: ext.alreadyInBar)
        }
    }

    @discardableResult
    func endExternalPreview(commit: Bool) -> Bool {
        stopAutoscrollTimer()
        guard let bar, let ext = external else {
            return false
        }
        let committed: Bool
        if commit, let owner = bar.controller {
            let liveIDs = owner.group.tabs.map(\.id)
            let isSameGroup = ext.sourceGroup === owner.group
            if let insertion = Self.liveExternalInsertion(
                draggedID: ext.tab.id,
                snapshotIDs: ext.snapshotTabIDs,
                targetInsertion: ext.targetInsertion,
                liveIDs: liveIDs,
                isSameGroup: isSameGroup
            ) {
                if isSameGroup {
                    owner.manager.reorder(ext.tab, in: ext.sourceGroup, insertion: insertion)
                } else {
                    owner.manager.move(ext.tab, from: ext.sourceGroup, to: owner.group, insertion: insertion)
                }
            }
            committed = true
        } else {
            committed = false
        }
        clearExternalViews()
        external = nil
        bar.showDrop(at: nil)
        bar.setHoverSuppressed(false)
        bar.finishDragLifecycle(suppressNextReflow: false)
        return committed
    }

    func commitFallbackDrop(tab: TerminalTab, from sourceGroup: TerminalTabGroup, at screenPoint: NSPoint) {
        guard let bar,
              let owner = bar.controller,
              sourceGroup.tabs.contains(where: { $0 === tab })
        else {
            return
        }
        let insertion = bar.dropIndex(screenPoint: screenPoint)
        if sourceGroup === owner.group {
            owner.manager.reorder(tab, in: sourceGroup, insertion: insertion)
        } else {
            owner.manager.move(tab, from: sourceGroup, to: owner.group, insertion: insertion)
        }
    }

    private func clearExternalViews() {
        external?.liftedTab?.removeFromSuperview()
    }

    // MARK: - Scroll & Autoscroll

    func handleScrollChanged() {
        guard !isSettling else {
            return
        }
        if let drag = active {
            switch mode {
            case .local:
                updateLocalPosition(screenPoint: lastScreenPoint)
            case .detached, .crossWindowHorizontal, .crossWindowSidebar:
                positionPlaceholder(for: drag)
            case .idle, .settling:
                break
            }
        } else if let ext = external {
            updateExternalPreview(
                tab: ext.tab,
                sourceGroup: ext.sourceGroup,
                screenPoint: lastScreenPoint,
                showsLiftedTab: ext.liftedTab != nil
            )
        }
    }

    private func autoscrollTick() {
        if active != nil && !isSettling {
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
        guard let bar, let window = bar.window else {
            return
        }
        let shouldScroll: Bool
        if active != nil, case .local = mode {
            shouldScroll = true
        } else if external != nil {
            shouldScroll = true
        } else {
            shouldScroll = false
        }
        guard shouldScroll else {
            return
        }

        let pointInScroll = bar.scroll.convert(window.convertPoint(fromScreen: lastScreenPoint), from: nil)
        let width = bar.scroll.bounds.width
        let margin = Self.autoscrollMargin
        let delta: CGFloat
        if pointInScroll.x < margin {
            let fraction = max(0, min(1, (margin - pointInScroll.x) / margin))
            delta = -(2 + fraction * 8)
        } else if pointInScroll.x > width - margin {
            let fraction = max(0, min(1, (pointInScroll.x - (width - margin)) / margin))
            delta = 2 + fraction * 8
        } else {
            return
        }
        _ = bar.scrollHorizontally(by: delta)
    }

    private func positionPlaceholder(for drag: ActiveDrag) {
        guard let bar else {
            return
        }
        drag.placeholderView.frame = bar.slotFrameInOverlay(at: drag.originalIndex, in: bar.placeholderOverlay)
    }

    // MARK: - Cross-Window Hit Testing

    private enum CrossWindowTarget {
        case horizontal(HorizontalTabBarView)
        case sidebar(SidebarTabBarView)
    }

    private func hasOtherVisibleWindow(excluding sourceWindow: NSWindow) -> Bool {
        guard let manager = bar?.controller?.manager else {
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

    private func isSourceWindowOccluded(at screenPoint: NSPoint, sourceWindow: NSWindow) -> Bool {
        if let provider = sourceWindowOccludedProvider {
            return provider(screenPoint, sourceWindow)
        }
        guard let manager = bar?.controller?.manager else {
            return false
        }
        let tecolotWindowIDs = Set(
            manager.windows.compactMap { ($0 as? TerminalWindowController)?.window.map(ObjectIdentifier.init) }
        )
        let candidates = SidebarTabDragCoordinator.makeHitCandidates(
            orderedWindows: NSApp.orderedWindows,
            sourceWindow: sourceWindow,
            tecolotWindowIDs: tecolotWindowIDs
        )
        return SidebarTabDragCoordinator.isSourceWindowOccluded(at: screenPoint, candidates: candidates)
    }

    private func hitTestOtherWindowTarget(at screenPoint: NSPoint, excluding sourceWindow: NSWindow) -> CrossWindowTarget? {
        guard let manager = bar?.controller?.manager else {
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
        let candidates = SidebarTabDragCoordinator.makeHitCandidates(
            orderedWindows: ordered,
            sourceWindow: sourceWindow,
            tecolotWindowIDs: Set(controllersByWindow.keys)
        )
        guard let hitIndex = SidebarTabDragCoordinator.frontmostCandidateIndex(at: screenPoint, candidates: candidates) else {
            return nil
        }
        let window = ordered[hitIndex]
        guard let wc = controllersByWindow[ObjectIdentifier(window)] else {
            return nil
        }
        let pointInWindow = window.convertPoint(fromScreen: screenPoint)
        if !wc.tabBar.isHidden {
            let pt = wc.tabBar.convert(pointInWindow, from: nil)
            if wc.tabBar.bounds.insetBy(dx: 0, dy: -6).contains(pt) {
                return .horizontal(wc.tabBar)
            }
        }
        if !wc.sidebar.isHidden {
            let pt = wc.sidebar.convert(pointInWindow, from: nil)
            if wc.sidebar.bounds.contains(pt) {
                return .sidebar(wc.sidebar)
            }
        }
        return nil
    }
}
