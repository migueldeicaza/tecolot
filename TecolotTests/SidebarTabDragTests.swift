import AppKit
import Testing
@testable import Tecolot

@MainActor
@Suite(.serialized)
struct SidebarTabDragTests {
    private func live(_ name: String) -> TerminalTab {
        let tab = TerminalTab(startsProcesses: false)
        tab.customName = name
        return tab
    }

    private func dormant(_ name: String = "Saved") -> TerminalTab {
        let saved = RestoreTab(name: name, root: .pane(RestorePane(id: UUID(), kind: .local)))
        return TerminalTab(dormant: RestoreStore.launchSpec(for: RestoredTab(tab: saved, panes: [:])), startsProcesses: false)
    }

    private func stop(_ manager: TerminalWindowManager) {
        for window in manager.windows {
            manager.closeWindow(window)
        }
        for group in manager.groups {
            manager.closeGroup(group)
        }
        manager.makeWindow = nil
    }

    private func mouseEvent(
        _ type: NSEvent.EventType,
        location: NSPoint,
        window: NSWindow,
        clickCount: Int = 1
    ) throws -> NSEvent {
        try #require(NSEvent.mouseEvent(
            with: type,
            location: location,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: window.windowNumber,
            context: nil,
            eventNumber: 1,
            clickCount: clickCount,
            pressure: type == .leftMouseUp ? 0 : 1
        ))
    }

    // MARK: - Pure Drag Model Tests

    @Test func sameGroupReorderComputesExactDisplacementsAndHysteresis() {
        let g = UUID()
        let (t0, t1, t2, t3) = (UUID(), UUID(), UUID(), UUID())
        var model = SidebarTabDragModel(
            sections: [SidebarDragSection(groupID: g, isCollapsed: false, tabIDs: [t0, t1, t2, t3])],
            draggedTabID: t0,
            sourceGroupID: g
        )

        #expect(model.target == .slot(groupID: g, index: 0))
        #expect(!model.hasOrderChanged)
        #expect(model.slotOriginY() == 34)
        #expect(model.rowDisplacements()[t1] == 0)

        // Within ±4 pt hysteresis of slot 0 (34..66) -> stays at index 0.
        let stayedAtZero = model.updateTarget(forPointerCenterY: 69)
        #expect(!stayedAtZero)
        #expect(model.target == .slot(groupID: g, index: 0))

        // Crossing past 66 + 4 -> moves to index 1; t1 slides up by -32.
        let movedToOne = model.updateTarget(forPointerCenterY: 71)
        #expect(movedToOne)
        #expect(model.target == .slot(groupID: g, index: 1))
        #expect(model.hasOrderChanged)
        #expect(model.rowDisplacements()[t1] == -32)
        #expect(model.rowDisplacements()[t2] == 0)
        #expect(model.slotOriginY() == 66)

        // Staying inside hysteresis band of index 1 (66..98 -> 62..102) does not oscillate.
        let stayedAtOne = model.updateTarget(forPointerCenterY: 64)
        #expect(!stayedAtOne)
        #expect(model.target == .slot(groupID: g, index: 1))

        // Dragging down to index 3 -> t1, t2, t3 all shift up by -32.
        let movedToThree = model.updateTarget(forPointerCenterY: 145)
        #expect(movedToThree)
        #expect(model.target == .slot(groupID: g, index: 3))
        let deltas = model.rowDisplacements()
        #expect(deltas[t1] == -32)
        #expect(deltas[t2] == -32)
        #expect(deltas[t3] == -32)
        #expect(model.slotOriginY() == 130)

        // Reset restores resting layout.
        let didReset = model.resetToOriginal()
        #expect(didReset)
        #expect(!model.hasOrderChanged)
        #expect(model.rowDisplacements()[t1] == 0)
    }

    @Test func crossGroupExpandedAndCollapsedTargetsKeepCollapsedHeaderStationary() {
        let gA = UUID()
        let gB = UUID()
        let gC = UUID()
        let (a0, a1, c0) = (UUID(), UUID(), UUID())

        // Group A (0..98): header 0..34, a0 34..66, a1 66..98
        // Group B collapsed (98..132): header 98..132
        // Group C expanded (132..198): header 132..166, c0 166..198
        var model = SidebarTabDragModel(
            sections: [
                SidebarDragSection(groupID: gA, isCollapsed: false, tabIDs: [a0, a1]),
                SidebarDragSection(groupID: gB, isCollapsed: true, tabIDs: []),
                SidebarDragSection(groupID: gC, isCollapsed: false, tabIDs: [c0]),
            ],
            draggedTabID: a0,
            sourceGroupID: gA
        )

        // Approach collapsed Group B from above (y = 115, inside 98..132).
        let enteredBFromAbove = model.updateTarget(forPointerCenterY: 115)
        #expect(enteredBFromAbove)
        #expect(model.target == .collapsedGroup(groupID: gB))
        #expect(model.hasOrderChanged)
        // Collapsed Group B stays stationary (dy == 0) so it never jumps away from the pointer.
        #expect(model.rowDisplacements()[gB] == 0)
        // Next pointer move inside 98..132 stays stably on Group B.
        let stayedOnBFromAbove = model.updateTarget(forPointerCenterY: 116)
        #expect(!stayedOnBFromAbove)
        #expect(model.target == .collapsedGroup(groupID: gB))

        // Drag further down past Group C header midpoint into Group C expanded.
        let enteredC = model.updateTarget(forPointerCenterY: 160)
        #expect(enteredC)
        #expect(model.target == .slot(groupID: gC, index: 0))
        // Now Group A shrank by 32 -> a1, gB, gC all shifted up by -32.
        let deltasC = model.rowDisplacements()
        #expect(deltasC[a1] == -32)
        #expect(deltasC[gB] == -32)
        #expect(deltasC[gC] == -32)
        #expect(deltasC[c0] == 0)

        // Now approach collapsed Group B from BELOW (currently at 66..100).
        let enteredBFromBelow = model.updateTarget(forPointerCenterY: 82)
        #expect(enteredBFromBelow)
        #expect(model.target == .collapsedGroup(groupID: gB))
        // Group B STILL stays at -32 (stationary under cursor!) on subsequent ticks!
        #expect(model.rowDisplacements()[gB] == -32)
        let stayedOnBFromBelow = model.updateTarget(forPointerCenterY: 83)
        #expect(!stayedOnBFromBelow)
        #expect(model.target == .collapsedGroup(groupID: gB))
    }

    @Test func detachedKeepsOriginalPlaceholderSlotAndExternalShiftsDownward() {
        let g = UUID()
        let (t0, t1, t2) = (UUID(), UUID(), UUID())
        var local = SidebarTabDragModel(
            sections: [SidebarDragSection(groupID: g, isCollapsed: false, tabIDs: [t0, t1, t2])],
            draggedTabID: t0,
            sourceGroupID: g
        )
        _ = local.updateTarget(forPointerCenterY: 110)
        #expect(local.target == .slot(groupID: g, index: 2))
        let didDetach = local.setDetached()
        #expect(didDetach)
        #expect(local.target == .detached)
        #expect(!local.hasOrderChanged)
        // Original slot is reserved for the dimmed return placeholder; neighbors return to dy == 0.
        #expect(local.rowDisplacements()[t1] == 0)
        #expect(local.rowDisplacements()[t2] == 0)
        #expect(local.originalSlotOriginY == 34)
        #expect(local.slotOriginY(for: .detached) == 34)

        // External arriving tab inserts at index 0 -> existing rows shift down by +32.
        let incoming = UUID()
        let external = SidebarTabDragModel(
            sections: [SidebarDragSection(groupID: g, isCollapsed: false, tabIDs: [t0, t1])],
            draggedTabID: incoming,
            sourceGroupID: UUID(),
            isExternal: true
        )
        #expect(external.target == .slot(groupID: g, index: 0))
        #expect(external.hasOrderChanged)
        #expect(external.rowDisplacements()[t0] == 32)
        #expect(external.rowDisplacements()[t1] == 32)
    }

    @Test func filteredInsertionIndexMapsBackToFullGroupArray() {
        let (a, b, c, d) = (UUID(), UUID(), UUID(), UUID())
        let all = [a, b, c, d]
        // Dragging `b` after `d` when only `[b, d]` are visible -> remaining visible is `[d]`, targetIndex = 1.
        let afterD = SidebarTabDragModel.insertionIndex(allTabIDs: all, visibleRemainingIDs: [d], targetIndex: 1)
        #expect(afterD == 4)
        #expect(TabStripLayout.reorderIndex(source: 1, insertion: afterD, count: 4) == 3)

        // Dragging `d` before `b` -> remaining visible is `[b]`, targetIndex = 0.
        let beforeB = SidebarTabDragModel.insertionIndex(allTabIDs: all, visibleRemainingIDs: [b], targetIndex: 0)
        #expect(beforeB == 1)
        #expect(TabStripLayout.reorderIndex(source: 3, insertion: beforeB, count: 4) == 1)
    }

    // MARK: - View, Other-Window Treatment & Tear-Off Preview Tests

    @Test func hoverSuppressionBlocksHoverUntilReleased() throws {
        let tab = live("Shell")
        let cell = TabItemView(tab: tab, controller: nil)
        cell.frame = NSRect(x: 0, y: 0, width: 220, height: 32)
        let event = try #require(NSEvent.mouseEvent(
            with: .mouseMoved,
            location: .zero,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            eventNumber: 1,
            clickCount: 0,
            pressure: 0
        ))

        cell.mouseEntered(with: event)
        #expect(cell.isHovered)

        cell.isHoverSuppressed = true
        #expect(!cell.isHovered)

        cell.mouseEntered(with: event)
        #expect(!cell.isHovered)

        cell.isHoverSuppressed = false
        cell.mouseEntered(with: event)
        #expect(cell.isHovered)
    }

    @Test func otherWindowTabsReceiveDistinctTreatmentAndUpdateWhenOtherWindowSwitches() throws {
        let suite = "SidebarOtherWindow-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        SidebarPreferences.setStyle(.left, defaults: defaults)

        let manager = TerminalWindowManager(registry: TerminalSessionRegistry())
        manager.makeWindow = {
            TerminalWindowController(group: $0, manager: manager, defaults: defaults)
        }
        defer { stop(manager) }

        let aTab = live("Window A Tab")
        let groupA = manager.newGroup(tab: aTab)
        let winA = try #require(manager.openWindow(group: groupA) as? TerminalWindowController)

        let bTab1 = live("Window B First")
        let bTab2 = live("Window B Second")
        let groupB = manager.newGroup(tab: bTab1)
        manager.addTab(bTab2, to: groupB)
        manager.select(bTab1, in: groupB)
        _ = try #require(manager.openWindow(group: groupB) as? TerminalWindowController)

        winA.sidebar.reload()
        winA.window?.contentView?.layoutSubtreeIfNeeded()

        let cellA = try #require(winA.sidebar.outline.view(
            atColumn: 0,
            row: winA.sidebar.outline.row(forItem: aTab),
            makeIfNecessary: true
        ) as? TabItemView)
        let cellB1 = try #require(winA.sidebar.outline.view(
            atColumn: 0,
            row: winA.sidebar.outline.row(forItem: bTab1),
            makeIfNecessary: true
        ) as? TabItemView)
        let cellB2 = try #require(winA.sidebar.outline.view(
            atColumn: 0,
            row: winA.sidebar.outline.row(forItem: bTab2),
            makeIfNecessary: true
        ) as? TabItemView)

        #expect(cellA.windowPresence == .current)
        #expect(cellA.otherWindowGlyph.isHidden)

        #expect(cellB1.windowPresence == .otherWindow(isSelectedThere: true))
        #expect(!cellB1.otherWindowGlyph.isHidden)
        #expect(cellB1.toolTip == "Shown in another window")

        #expect(cellB2.windowPresence == .otherWindow(isSelectedThere: false))
        #expect(!cellB2.otherWindowGlyph.isHidden)
        #expect(cellB2.otherWindowGlyph.alphaValue < cellB1.otherWindowGlyph.alphaValue)

        // Switching the active tab in Window B updates Window A's sidebar presence.
        manager.select(bTab2, in: groupB)
        winA.sidebar.reload()
        #expect(cellB1.windowPresence == .otherWindow(isSelectedThere: false))
        #expect(cellB2.windowPresence == .otherWindow(isSelectedThere: true))
    }

    @Test func crossGroupMouseDownDefersNavigationUntilMouseUp() throws {
        let suite = "SidebarDeferredSelect-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        SidebarPreferences.setStyle(.left, defaults: defaults)

        let manager = TerminalWindowManager(registry: TerminalSessionRegistry())
        manager.makeWindow = {
            TerminalWindowController(group: $0, manager: manager, defaults: defaults)
        }
        defer { stop(manager) }

        let currentGroup = manager.newGroup(tab: live("Current"))
        let owner = try #require(manager.openWindow(group: currentGroup) as? TerminalWindowController)
        let window = try #require(owner.window)

        let bgTab = live("Background")
        let bgGroup = manager.newGroup(tab: bgTab)
        owner.sidebar.reload()
        window.contentView?.layoutSubtreeIfNeeded()

        let bgRow = owner.sidebar.outline.row(forItem: bgTab)
        let bgCell = try #require(owner.sidebar.outline.view(atColumn: 0, row: bgRow, makeIfNecessary: true) as? TabItemView)

        let down = try mouseEvent(.leftMouseDown, location: .zero, window: window)
        bgCell.mouseDown(with: down)
        // Group did NOT switch prematurely on mouseDown.
        #expect(owner.group === currentGroup)

        let up = try mouseEvent(.leftMouseUp, location: .zero, window: window)
        bgCell.mouseUp(with: up)
        // Now that mouseUp happened without a drag, navigation completes.
        #expect(owner.group === bgGroup)
    }

    @Test func tearOffSnapshotRendersLiveTerminalContentAndSplits() throws {
        let tab = live("Rendered")
        // Materialize the terminal view and feed visible colored text into its buffer.
        let host = tab.hostView
        host.frame = NSRect(x: 0, y: 0, width: 640, height: 420)
        host.layoutSubtreeIfNeeded()
        let focused = try #require(tab.loadedWorkspace?.focusedController)
        let terminal = try #require(focused.terminal)
        // Fill 6 consecutive rows with solid blue background to verify zero horizontal seams between rows.
        let blueBlock = (0..<6).map { _ in "\u{1b}[44;97m                    \u{1b}[0m" }.joined(separator: "\r\n")
        terminal.feed(text: "\u{1b}[41;97m HELLO TECOLOT PREVIEW \u{1b}[0m\r\n" + blueBlock + "\r\n")

        let snapshot = try #require(TabTearOffPreviewController.captureSnapshot(
            for: tab,
            targetBodySize: NSSize(width: 320, height: 240),
            scale: 2
        ))
        let cgImage = try #require(snapshot.cgImage(forProposedRect: nil, context: nil, hints: nil))
        #expect(cgImage.width == 640)
        #expect(cgImage.height == 480)

        // Verify the rendered image contains actual bright red ANSI background pixels from row 0
        // and continuous blue pixels across multiple consecutive rows with zero white seams.
        let rep = NSBitmapImageRep(cgImage: cgImage)
        var foundRedCellPixel = false
        var blueRowsY: [Int] = []
        for y in 20..<240 {
            if let c = rep.colorAt(x: 40, y: y)?.usingColorSpace(.sRGB) {
                if c.redComponent > 0.65 && c.greenComponent < 0.35 && c.blueComponent < 0.35 {
                    foundRedCellPixel = true
                }
                if c.blueComponent > 0.5 && c.redComponent < 0.3 {
                    blueRowsY.append(y)
                }
            }
        }
        #expect(foundRedCellPixel)
        #expect(blueRowsY.count >= 20)
        if let firstBlue = blueRowsY.first, let lastBlue = blueRowsY.last {
            // Every pixel vertically between the top and bottom of the solid blue block must be blue (no white row seams).
            #expect(blueRowsY.count == (lastBlue - firstBlue + 1))
        }

        // Verify TabTearOffPreviewView places the tab header ABOVE the terminal body (flipped card layout).
        let preview = TabTearOffPreviewView(frame: NSRect(x: 0, y: 0, width: 340, height: 320))
        preview.configure(
            tab: tab,
            snapshot: snapshot,
            chrome: TabStripChrome(theme: nil, opacity: 1, key: true, appearance: .currentDrawing()),
            theme: nil,
            appearance: .currentDrawing(),
            preferences: TabStripPreferences(),
            scale: 2
        )
        preview.layoutSubtreeIfNeeded()
        #expect(preview.titleField.frame.maxY < preview.bodyContainer.frame.minY)
        #expect(preview.convert(preview.titleField.bounds, from: preview.titleField).minY < preview.convert(preview.bodyContainer.bounds, from: preview.bodyContainer).minY)
    }

    @Test func tearOffSnapshotDoesNotWakeDormantTabAndClampsPreviewAndDropBounds() {
        let saved = dormant("Asleep")
        #expect(saved.isDormant)
        let snapshot = TabTearOffPreviewController.captureSnapshot(for: saved)
        #expect(snapshot == nil)
        #expect(saved.isDormant)

        let size = TabTearOffPreviewController.previewSize(for: NSRect(x: 0, y: 0, width: 1156, height: 1103))
        #expect(size.width >= 280 && size.width <= 380)
        #expect(size.height >= 220 && size.height <= 440)

        let screen = NSRect(x: 0, y: 0, width: 1440, height: 900)
        let clamped = TabTearOffPreviewController.detachedWindowTopLeft(
            forDropScreenPoint: NSPoint(x: 1430, y: 50),
            windowSize: NSSize(width: 800, height: 600),
            grabOffsetX: 100,
            visibleScreenFrame: screen
        )
        #expect(clamped.x <= screen.maxX - 800)
        #expect(clamped.y >= screen.minY + 600)
    }

    @Test func interactiveDragReordersOnReleaseCancelsOnEscapeAndHandlesExternalClose() async throws {
        let suite = "SidebarDragLifecycle-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        SidebarPreferences.setStyle(.left, defaults: defaults)

        let manager = TerminalWindowManager(registry: TerminalSessionRegistry())
        manager.makeWindow = {
            TerminalWindowController(group: $0, manager: manager, defaults: defaults)
        }
        defer { stop(manager) }

        let t0 = live("First")
        let t1 = live("Second")
        let t2 = live("Third")
        let group = manager.newGroup(tab: t0)
        manager.addTab(t1, to: group)
        manager.addTab(t2, to: group)

        let owner = try #require(manager.openWindow(group: group) as? TerminalWindowController)
        let window = try #require(owner.window)
        window.setFrame(NSRect(x: 200, y: 200, width: 1000, height: 700), display: false)
        window.contentView?.layoutSubtreeIfNeeded()
        owner.sidebar.reload()
        window.contentView?.layoutSubtreeIfNeeded()
        owner.sidebar.dragCoordinator.sourceWindowOccludedProvider = { _, _ in false }

        let row0 = owner.sidebar.outline.row(forItem: t0)
        let cell0 = try #require(owner.sidebar.outline.view(atColumn: 0, row: row0, makeIfNecessary: true) as? TabItemView)
        let cell0InWindow = cell0.convert(NSPoint(x: cell0.bounds.midX, y: cell0.bounds.midY), to: nil)
        let down = try mouseEvent(.leftMouseDown, location: cell0InWindow, window: window)
        let draggedStart = try mouseEvent(.leftMouseDragged, location: NSPoint(x: cell0InWindow.x, y: cell0InWindow.y - 6), window: window)

        // 1. Start drag and verify lifted row + hover suppression + hidden source cell.
        owner.sidebar.beginInteractiveDrag(tab: t0, cell: cell0, downEvent: down, currentEvent: draggedStart)
        #expect(owner.sidebar.dragCoordinator.isActive)
        #expect(cell0.alphaValue == 0)
        #expect(owner.sidebar.dragOverlay.subviews.count == 1)

        // Dragging horizontally past detach threshold shows the dimmed return placeholder.
        let detachedScreen = NSPoint(
            x: window.frame.minX + owner.sidebar.frame.maxX + SidebarTabDragCoordinator.detachThreshold + 24,
            y: window.convertPoint(toScreen: cell0InWindow).y
        )
        owner.sidebar.dragCoordinator.handlePointerMoved(to: detachedScreen)
        let placeholder = try #require(owner.sidebar.placeholderOverlay.subviews.first as? DetachedTabPlaceholderView)
        #expect(!placeholder.isHidden)

        // Dragging back into the sidebar hides the placeholder and resumes local reorder.
        let row2 = owner.sidebar.outline.row(forItem: t2)
        let cell2 = try #require(owner.sidebar.outline.view(atColumn: 0, row: row2, makeIfNecessary: true) as? TabItemView)
        let cell2Screen = window.convertPoint(toScreen: cell2.convert(NSPoint(x: cell2.bounds.midX, y: cell2.bounds.midY), to: nil))
        owner.sidebar.dragCoordinator.handlePointerMoved(to: cell2Screen)
        #expect(placeholder.isHidden)

        // Escape cancels without mutating order.
        owner.sidebar.dragCoordinator.cancel(animated: false)
        #expect(!owner.sidebar.dragCoordinator.isActive)
        #expect(cell0.alphaValue == 1)
        #expect(group.tabs.map(\.id) == [t0.id, t1.id, t2.id])

        // 2. Drag again and commit with animated settle -> order updates to [t1, t2, t0].
        owner.sidebar.beginInteractiveDrag(tab: t0, cell: cell0, downEvent: down, currentEvent: draggedStart)
        owner.sidebar.dragCoordinator.handlePointerMoved(to: cell2Screen)
        owner.sidebar.dragCoordinator.handlePointerReleased(at: cell2Screen, animated: true)
        let deadline = ContinuousClock.now + .seconds(2)
        while owner.sidebar.dragCoordinator.isActive, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(!owner.sidebar.dragCoordinator.isActive)
        #expect(group.tabs.map(\.id) == [t1.id, t2.id, t0.id])

        // 3. External closure of the dragged tab mid-drag cancels cleanly on reload.
        owner.sidebar.reload()
        window.contentView?.layoutSubtreeIfNeeded()
        let newRow = owner.sidebar.outline.row(forItem: t0)
        let newCell = try #require(owner.sidebar.outline.view(atColumn: 0, row: newRow, makeIfNecessary: true) as? TabItemView)
        let newOrigin = newCell.convert(NSPoint(x: newCell.bounds.midX, y: newCell.bounds.midY), to: nil)
        let down2 = try mouseEvent(.leftMouseDown, location: newOrigin, window: window)
        let drag2 = try mouseEvent(.leftMouseDragged, location: NSPoint(x: newOrigin.x, y: newOrigin.y + 6), window: window)
        owner.sidebar.beginInteractiveDrag(tab: t0, cell: newCell, downEvent: down2, currentEvent: drag2)
        #expect(owner.sidebar.dragCoordinator.isActive)
        manager.closeTab(t0, in: group)
        owner.sidebar.reload()
        #expect(!owner.sidebar.dragCoordinator.isActive)
        #expect(group.tabs.map(\.id) == [t1.id, t2.id])
    }

    // MARK: - Group / Session Section Dragging Tests

    @Test func groupDragModelReordersMixedHeightSectionsWithZeroOscillation() {
        let (gA, gB, gC) = (UUID(), UUID(), UUID())
        let (a0, a1, a2, b0) = (UUID(), UUID(), UUID(), UUID())

        // gA: expanded with 3 tabs -> height 34 + 96 = 130 (0..130)
        // gB: expanded with 1 tab  -> height 34 + 32 = 66  (130..196, mid 163)
        // gC: collapsed            -> height 34            (196..230, mid 213)
        var model = SidebarGroupDragModel(
            sections: [
                SidebarDragSection(groupID: gA, isCollapsed: false, tabIDs: [a0, a1, a2]),
                SidebarDragSection(groupID: gB, isCollapsed: false, tabIDs: [b0]),
                SidebarDragSection(groupID: gC, isCollapsed: true, tabIDs: []),
            ],
            draggedGroupID: gA
        )

        #expect(model.targetIndex == 0)
        #expect(!model.hasOrderChanged)
        #expect(model.draggedHeight == 130)

        // Down-swap over gB triggers when originY + 130 > 163 + 4  => originY > 37.
        let stayedBeforeMid = model.updateTarget(forLiftedOriginY: 36)
        #expect(!stayedBeforeMid)
        #expect(model.targetIndex == 0)

        let swappedPastB = model.updateTarget(forLiftedOriginY: 38)
        #expect(swappedPastB)
        #expect(model.targetIndex == 1)
        #expect(model.hasOrderChanged)
        // gB header AND b0 both shift up by -130 as one cohesive unit.
        let deltas1 = model.rowDisplacements()
        #expect(deltas1[gB] == -130)
        #expect(deltas1[b0] == -130)
        #expect(deltas1[gC] == 0)

        // Hysteresis deadzone: gB is now 0..66 (mid 33), up-swap requires originY < 29.
        let noBounce = model.updateTarget(forLiftedOriginY: 31)
        #expect(!noBounce)
        #expect(model.targetIndex == 1)

        // Step down past collapsed gC (196..230, mid 213 -> originY > 87).
        let swappedPastC = model.updateTarget(forLiftedOriginY: 90)
        #expect(swappedPastC)
        #expect(model.targetIndex == 2)
        let deltas2 = model.rowDisplacements()
        #expect(deltas2[gB] == -130)
        #expect(deltas2[b0] == -130)
        #expect(deltas2[gC] == -130)
        #expect(model.currentSlotOriginY == 100)

        // Reset restores resting order.
        let didReset = model.resetToOriginal()
        #expect(didReset)
        #expect(model.targetIndex == 0)
        #expect(model.rowDisplacements()[gB] == 0)
    }

    @Test func groupHeaderMouseDownDoesNotFoldAndDraggingReordersSections() async throws {
        let suite = "SidebarGroupDrag-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        SidebarPreferences.setStyle(.left, defaults: defaults)

        let manager = TerminalWindowManager(registry: TerminalSessionRegistry())
        manager.makeWindow = {
            TerminalWindowController(group: $0, manager: manager, defaults: defaults)
        }
        defer { stop(manager) }

        let g0 = manager.newGroup(tab: live("G0 Tab"))
        manager.rename(g0, to: "First Group")
        let g1 = manager.newGroup(tab: live("G1 Tab"))
        manager.rename(g1, to: "Second Group")
        let g2 = manager.newGroup(tab: live("G2 Tab"))
        manager.rename(g2, to: "Third Group")

        let owner = try #require(manager.openWindow(group: g0) as? TerminalWindowController)
        let window = try #require(owner.window)
        window.setFrame(NSRect(x: 200, y: 200, width: 1000, height: 700), display: false)
        window.contentView?.layoutSubtreeIfNeeded()
        owner.sidebar.reload()
        window.contentView?.layoutSubtreeIfNeeded()
        owner.sidebar.dragCoordinator.sourceWindowOccludedProvider = { _, _ in false }

        let header0Row = owner.sidebar.outline.row(forItem: g0)
        let header0 = try #require(owner.sidebar.outline.view(atColumn: 0, row: header0Row, makeIfNecessary: true) as? SidebarGroupHeader)
        let header0Mid = header0.convert(NSPoint(x: header0.bounds.midX, y: header0.bounds.midY), to: nil)

        // 1. Pressing mouseDown on a group header does NOT immediately collapse it.
        let down = try mouseEvent(.leftMouseDown, location: header0Mid, window: window)
        header0.mouseDown(with: down)
        #expect(!g0.isCollapsed)

        // 2. Dragging >= 4 pt starts a live group section drag without folding.
        let draggedStart = try mouseEvent(.leftMouseDragged, location: NSPoint(x: header0Mid.x, y: header0Mid.y - 8), window: window)
        header0.mouseDragged(with: draggedStart)
        #expect(!g0.isCollapsed)
        #expect(owner.sidebar.dragCoordinator.isActive)
        #expect(owner.sidebar.dragCoordinator.draggedGroupID == g0.id)

        // Move downward past g1 and g2, then release -> g0 moves to the end!
        let header2Row = owner.sidebar.outline.row(forItem: g2)
        let header2 = try #require(owner.sidebar.outline.view(atColumn: 0, row: header2Row, makeIfNecessary: true) as? SidebarGroupHeader)
        let header2Screen = window.convertPoint(
            toScreen: header2.convert(NSPoint(x: header2.bounds.midX, y: header2.bounds.midY), to: nil)
        )
        owner.sidebar.dragCoordinator.handlePointerMoved(to: header2Screen)
        owner.sidebar.dragCoordinator.handlePointerReleased(at: header2Screen, animated: true)

        let deadline = ContinuousClock.now + .seconds(2)
        while owner.sidebar.dragCoordinator.isActive, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(!owner.sidebar.dragCoordinator.isActive)
        #expect(!g0.isCollapsed)
        #expect(manager.groups.map(\.id) == [g1.id, g2.id, g0.id])

        // 3. A clean click (mouseDown + mouseUp without dragging) still toggles collapse!
        owner.sidebar.reload()
        window.contentView?.layoutSubtreeIfNeeded()
        let g1Row = owner.sidebar.outline.row(forItem: g1)
        let g1Header = try #require(owner.sidebar.outline.view(atColumn: 0, row: g1Row, makeIfNecessary: true) as? SidebarGroupHeader)
        let g1Mid = g1Header.convert(NSPoint(x: g1Header.bounds.midX, y: g1Header.bounds.midY), to: nil)
        g1Header.mouseDown(with: try mouseEvent(.leftMouseDown, location: g1Mid, window: window))
        #expect(!g1.isCollapsed)
        g1Header.mouseUp(with: try mouseEvent(.leftMouseUp, location: g1Mid, window: window))
        #expect(g1.isCollapsed)
    }

    @Test func groupDragPhysicsRespondsToHorizontalVelocityAndRingsDownWithOvershoot() {
        var physics = SidebarGroupDragPhysics(style: .natural, pivotFractionX: 0.5, pivotFractionY: 0.25)
        var t: Double = 0
        var x: CGFloat = 100
        let dt = 1.0 / 120.0
        physics.recordPointer(screenPoint: CGPoint(x: x, y: 300), timestamp: t)

        // Whip right at +4800 pt/s for 0.12 s -> clockwise tilt peaks ~2..5 deg.
        var maxPositiveDeg: CGFloat = 0
        for _ in 0..<15 {
            t += dt
            x += 4800 * CGFloat(dt)
            physics.recordPointer(screenPoint: CGPoint(x: x, y: 300), timestamp: t)
            physics.step(dt: dt, now: t, isSettling: false)
            maxPositiveDeg = max(maxPositiveDeg, physics.angleDegrees)
        }
        #expect(maxPositiveDeg > 2.0 && maxPositiveDeg < 5.0)

        // Stop dead for 0.65 s -> underdamped spring crosses zero with opposite-side overshoot, then settles to 0.
        var minOvershootDeg: CGFloat = 0
        for _ in 0..<78 {
            t += dt
            physics.step(dt: dt, now: t, isSettling: false)
            minOvershootDeg = min(minOvershootDeg, physics.angleDegrees)
        }
        #expect(minOvershootDeg < -0.05)
        #expect(abs(physics.angleDegrees) < 0.05)

        // Whip left -> counter-clockwise tilt, and extreme speed stays bounded within ±maxAngleDegrees.
        var minLeftDeg: CGFloat = 0
        for _ in 0..<24 {
            t += dt
            x -= 9000 * CGFloat(dt)
            physics.recordPointer(screenPoint: CGPoint(x: x, y: 300), timestamp: t)
            physics.step(dt: dt, now: t, isSettling: false)
            minLeftDeg = min(minLeftDeg, physics.angleDegrees)
        }
        #expect(minLeftDeg < -2.5)
        #expect(abs(minLeftDeg) <= physics.maxAngleDegrees + 0.5)
    }

    @Test func groupDragPhysicsAppliesOffCenterVerticalTorqueAndPivotTransform() {
        // Pure downward vertical drag (vx = 0, vy = +400 pt/s):
        // - Left-of-center grab tilts counter-clockwise (< 0)
        // - Right-of-center grab tilts clockwise (> 0)
        // - Centered grab stays flat (== 0)
        let leftGrab = SidebarGroupDragPhysics(style: .natural, pivotFractionX: 0.2, pivotFractionY: 0.2)
        let rightGrab = SidebarGroupDragPhysics(style: .natural, pivotFractionX: 0.8, pivotFractionY: 0.2)
        let centerGrab = SidebarGroupDragPhysics(style: .natural, pivotFractionX: 0.5, pivotFractionY: 0.2)

        #expect(leftGrab.targetAngleRadians(velocityX: 0, velocityY: 400) < -0.005)
        #expect(rightGrab.targetAngleRadians(velocityX: 0, velocityY: 400) > 0.005)
        #expect(abs(centerGrab.targetAngleRadians(velocityX: 0, velocityY: 400)) < 1e-6)

        // Grab pivot point remains invariant under rotationTransform(in:).
        var tilted = SidebarGroupDragPhysics(style: .natural, pivotFractionX: 0.25, pivotFractionY: 0.20)
        tilted.recordPointer(screenPoint: CGPoint(x: 0, y: 0), timestamp: 0)
        for i in 1...6 {
            let t = Double(i) * 0.016
            tilted.recordPointer(screenPoint: CGPoint(x: CGFloat(i) * 64, y: 0), timestamp: t)
            tilted.step(dt: 0.016, now: t, isSettling: false)
        }
        #expect(tilted.angleDegrees > 0.5)

        let bounds = CGRect(x: 0, y: 0, width: 260, height: 130)
        let pivot = CGPoint(x: bounds.width * tilted.pivotFractionX, y: bounds.height * tilted.pivotFractionY)
        let affine = CATransform3DGetAffineTransform(tilted.rotationTransform(in: bounds))
        let transformedPivot = pivot.applying(affine)
        #expect(abs(transformedPivot.x - pivot.x) < 1e-4)
        #expect(abs(transformedPivot.y - pivot.y) < 1e-4)

        // Disabled style (Reduce Motion / animation off) keeps angle strictly 0.
        var disabled = SidebarGroupDragPhysics(style: .disabled, pivotFractionX: 0.2, pivotFractionY: 0.2)
        disabled.recordPointer(screenPoint: CGPoint(x: 0, y: 0), timestamp: 0)
        disabled.recordPointer(screenPoint: CGPoint(x: 200, y: -100), timestamp: 0.02)
        disabled.step(dt: 0.02, now: 0.02, isSettling: false)
        #expect(disabled.angleRadians == 0)
        #expect(CATransform3DIsIdentity(disabled.rotationTransform(in: bounds)))
    }

    @Test func groupDragHostsLiftViewInWindowOverlayTiltsOnWhipAndRespectsReduceMotion() async throws {
        let suite = "SidebarGroupWobble-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        SidebarPreferences.setStyle(.left, defaults: defaults)

        let manager = TerminalWindowManager(registry: TerminalSessionRegistry())
        manager.makeWindow = {
            TerminalWindowController(group: $0, manager: manager, defaults: defaults)
        }
        defer { stop(manager) }

        let g0 = manager.newGroup(tab: live("G0 Tab 1"))
        manager.addTab(live("G0 Tab 2"), to: g0)
        _ = manager.newGroup(tab: live("G1 Tab"))
        let owner = try #require(manager.openWindow(group: g0) as? TerminalWindowController)
        let window = try #require(owner.window)
        window.setFrame(NSRect(x: 200, y: 200, width: 1000, height: 700), display: false)
        window.contentView?.layoutSubtreeIfNeeded()
        owner.sidebar.reload()
        window.contentView?.layoutSubtreeIfNeeded()
        owner.sidebar.dragCoordinator.sourceWindowOccludedProvider = { _, _ in false }

        var clock: Double = 10.0
        var reduceMotion = false
        let coordinator = owner.sidebar.dragCoordinator
        coordinator.nowProvider = { clock }
        coordinator.reduceMotionProvider = { reduceMotion }

        let row0 = owner.sidebar.outline.row(forItem: g0)
        let header0 = try #require(owner.sidebar.outline.view(atColumn: 0, row: row0, makeIfNecessary: true) as? SidebarGroupHeader)
        let headerMid = header0.convert(NSPoint(x: header0.bounds.midX, y: header0.bounds.midY), to: nil)
        let down = try mouseEvent(.leftMouseDown, location: headerMid, window: window)
        let dragStart = try mouseEvent(.leftMouseDragged, location: NSPoint(x: headerMid.x, y: headerMid.y - 6), window: window)

        // 1. Lifted card mounts in window-level `groupDragOverlay` (above terminal pane, unclipped).
        owner.sidebar.beginGroupDrag(group: g0, header: header0, downEvent: down, currentEvent: dragStart)
        #expect(coordinator.currentGroupLiftSuperview === owner.groupDragOverlay)
        let initialFrame = try #require(coordinator.currentGroupLiftFrame)

        // 2. Whip rapidly +400 pt horizontally off-axis -> card stays locked to sidebar X and tilts clockwise.
        let startScreen = window.convertPoint(toScreen: headerMid)
        for i in 1...8 {
            clock += 0.016
            coordinator.handlePointerMoved(to: NSPoint(x: startScreen.x + CGFloat(i) * 50, y: startScreen.y))
        }
        let farRightFrame = try #require(coordinator.currentGroupLiftFrame)
        #expect(abs(farRightFrame.minX - initialFrame.minX) < 0.5)
        #expect(coordinator.currentGroupTiltDegrees > 1.0)

        // 3. Releasing mid-whip settles and cleans up the window overlay cleanly.
        coordinator.handlePointerReleased(at: NSPoint(x: startScreen.x + 400, y: startScreen.y), animated: true)
        let deadline = ContinuousClock.now + .seconds(2)
        while coordinator.isActive, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(!coordinator.isActive)
        #expect(owner.groupDragOverlay.subviews.isEmpty)

        // 4. With Reduce Motion enabled, fast horizontal whips keep tilt strictly 0°.
        reduceMotion = true
        clock += 1.0
        owner.sidebar.beginGroupDrag(group: g0, header: header0, downEvent: down, currentEvent: dragStart)
        for i in 1...8 {
            clock += 0.016
            coordinator.handlePointerMoved(to: NSPoint(x: startScreen.x + CGFloat(i) * 60, y: startScreen.y))
        }
        #expect(coordinator.currentGroupTiltDegrees == 0)
        coordinator.cancel(animated: false)
        #expect(!coordinator.isActive)
        #expect(owner.groupDragOverlay.subviews.isEmpty)
    }

    // MARK: - Review Regression Tests

    @Test func crossWindowHitTestingRespectsSourceOcclusionAndActiveSpace() {
        let pt = NSPoint(x: 300, y: 300)
        let overlappingFrame = NSRect(x: 100, y: 100, width: 600, height: 500)

        // 1. Source window occludes a lower Tecolot window at the same point.
        let occludedBySource = SidebarTabDragCoordinator.frontmostCandidateIndex(at: pt, candidates: [
            .init(isSourceWindow: false, isFloatingPanel: true, isVisible: true, isMiniaturized: false, isOnActiveSpace: true, isTecolotWindow: false, frame: overlappingFrame),
            .init(isSourceWindow: true, isFloatingPanel: false, isVisible: true, isMiniaturized: false, isOnActiveSpace: true, isTecolotWindow: true, frame: overlappingFrame),
            .init(isSourceWindow: false, isFloatingPanel: false, isVisible: true, isMiniaturized: false, isOnActiveSpace: true, isTecolotWindow: true, frame: overlappingFrame),
        ])
        #expect(occludedBySource == nil)

        // 2. A Tecolot window on an inactive Space is never hit-tested.
        let inactiveSpace = SidebarTabDragCoordinator.frontmostCandidateIndex(at: pt, candidates: [
            .init(isSourceWindow: false, isFloatingPanel: true, isVisible: true, isMiniaturized: false, isOnActiveSpace: true, isTecolotWindow: false, frame: overlappingFrame),
            .init(isSourceWindow: false, isFloatingPanel: false, isVisible: true, isMiniaturized: false, isOnActiveSpace: false, isTecolotWindow: true, frame: overlappingFrame),
        ])
        #expect(inactiveSpace == nil)

        // 3. Floating/utility panels do not occlude a visible active-Space target Tecolot window underneath.
        let validTarget = SidebarTabDragCoordinator.frontmostCandidateIndex(at: pt, candidates: [
            .init(isSourceWindow: false, isFloatingPanel: true, isVisible: true, isMiniaturized: false, isOnActiveSpace: true, isTecolotWindow: false, frame: overlappingFrame),
            .init(isSourceWindow: false, isFloatingPanel: false, isVisible: true, isMiniaturized: false, isOnActiveSpace: true, isTecolotWindow: true, frame: overlappingFrame),
        ])
        #expect(validTarget == 1)
    }

    @Test func externalPreviewIntoAlreadyListedGroupCommitsExactSlotAndRestoresCell() throws {
        let suite = "SidebarCrossWindowSameGroup-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        SidebarPreferences.setStyle(.left, defaults: defaults)

        let manager = TerminalWindowManager(registry: TerminalSessionRegistry())
        manager.makeWindow = {
            TerminalWindowController(group: $0, manager: manager, defaults: defaults)
        }
        defer { stop(manager) }

        let tabA = live("A")
        let tabB = live("B")
        let tabC = live("C")
        let group1 = manager.newGroup(tab: tabA)
        manager.addTab(tabB, to: group1)
        manager.addTab(tabC, to: group1)
        _ = try #require(manager.openWindow(group: group1) as? TerminalWindowController)

        let group2 = manager.newGroup(tab: live("Other"))
        let win2 = try #require(manager.openWindow(group: group2) as? TerminalWindowController)
        let window2 = try #require(win2.window)
        window2.setFrame(NSRect(x: 200, y: 200, width: 1000, height: 700), display: false)
        window2.contentView?.layoutSubtreeIfNeeded()
        win2.sidebar.reload()
        window2.contentView?.layoutSubtreeIfNeeded()

        let rowA = win2.sidebar.outline.row(forItem: tabA)
        let cellA = try #require(win2.sidebar.outline.view(atColumn: 0, row: rowA, makeIfNecessary: true) as? TabItemView)
        let rowB = win2.sidebar.outline.row(forItem: tabB)
        let cellB = try #require(win2.sidebar.outline.view(atColumn: 0, row: rowB, makeIfNecessary: true) as? TabItemView)
        let rowBScreen = window2.convertPoint(
            toScreen: cellB.convert(NSPoint(x: cellB.bounds.midX, y: cellB.bounds.midY), to: nil)
        )

        // Hover A over B's row in Window 2's sidebar (which already lists [A, B, C]).
        win2.sidebar.dragCoordinator.updateExternalPreview(
            tab: tabA,
            sourceGroup: group1,
            screenPoint: rowBScreen,
            showsLiftedRow: true
        )
        // Original cell A is hidden while previewing, avoiding a duplicate/hole.
        #expect(cellA.alphaValue == 0)

        // Cancel restores A's opacity and preserves order.
        _ = win2.sidebar.dragCoordinator.endExternalPreview(commit: false)
        #expect(cellA.alphaValue == 1)
        #expect(group1.tabs.map(\.id) == [tabA.id, tabB.id, tabC.id])

        // Re-hover A over B's row and commit -> lands at index 1 ([B, A, C]), NOT off-by-one [B, C, A].
        win2.sidebar.dragCoordinator.updateExternalPreview(
            tab: tabA,
            sourceGroup: group1,
            screenPoint: rowBScreen,
            showsLiftedRow: true
        )
        let committed = win2.sidebar.dragCoordinator.endExternalPreview(commit: true)
        #expect(committed)
        #expect(cellA.alphaValue == 1)
        #expect(group1.tabs.map(\.id) == [tabB.id, tabA.id, tabC.id])
    }

    @Test func closingOtherWindowResetsShownInAnotherWindowTooltip() throws {
        let suite = "SidebarTooltipReset-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        SidebarPreferences.setStyle(.left, defaults: defaults)

        let manager = TerminalWindowManager(registry: TerminalSessionRegistry())
        manager.makeWindow = {
            TerminalWindowController(group: $0, manager: manager, defaults: defaults)
        }
        defer { stop(manager) }

        let groupA = manager.newGroup(tab: live("Tab A"))
        let winA = try #require(manager.openWindow(group: groupA) as? TerminalWindowController)

        let tabB = live("Tab B")
        let groupB = manager.newGroup(tab: tabB)
        let winB = try #require(manager.openWindow(group: groupB) as? TerminalWindowController)

        winA.sidebar.reload()
        winA.window?.contentView?.layoutSubtreeIfNeeded()
        let cellB = try #require(winA.sidebar.outline.view(
            atColumn: 0,
            row: winA.sidebar.outline.row(forItem: tabB),
            makeIfNecessary: true
        ) as? TabItemView)
        #expect(cellB.toolTip == "Shown in another window")

        // Closing Window B moves Group B to background -> cached cell's tooltip resets to tab title.
        manager.closeWindow(winB)
        winA.sidebar.reload()
        #expect(cellB.windowPresence == .background)
        #expect(cellB.toolTip == "Tab B")
    }

    @Test func tearOffMorphTracksUpdatedPointerPosition() async throws {
        let tab = live("Morph")
        let controller = TabTearOffPreviewController()
        defer { controller.tearDown() }

        let initialPoint = NSPoint(x: 400, y: 400)
        let movedPoint = NSPoint(x: 680, y: 520)
        controller.show(
            tab: tab,
            chrome: TabStripChrome(theme: nil, opacity: 1, key: true, appearance: .currentDrawing()),
            theme: nil,
            appearance: .currentDrawing(),
            preferences: TabStripPreferences(),
            sourceWindowFrame: NSRect(x: 0, y: 0, width: 1100, height: 760),
            initialRowScreenFrame: NSRect(x: 100, y: 380, width: 220, height: 32),
            pointerScreenPoint: initialPoint,
            grabFractionX: 0.5,
            scale: 2,
            animated: true
        )
        // Pointer moves immediately while the 0.20 s morph animation is in flight.
        controller.update(pointerScreenPoint: movedPoint)

        try await Task.sleep(for: .milliseconds(320))
        let expected = controller.panelFrame(for: movedPoint)
        let finalFrame = try #require(controller.currentFrame)
        #expect(abs(finalFrame.origin.x - expected.origin.x) < 1)
        #expect(abs(finalFrame.origin.y - expected.origin.y) < 1)
    }

    // MARK: - Horizontal Tab Bar Drag & Tear-Off Preview Tests

    @Test func horizontalTargetSlotHysteresisAndInsertionMapping() {
        let step: CGFloat = 120
        // Staying within ±4 pt of slot 0 (0..120 -> -4..124) does not jump.
        #expect(TabDragController.targetSlot(forCenterX: 123, currentSlot: 0, count: 3, step: step) == 0)
        // Crossing past 124 advances to slot 1.
        #expect(TabDragController.targetSlot(forCenterX: 125, currentSlot: 0, count: 3, step: step) == 1)
        // Staying within ±4 pt of slot 1 (116..244) does not bounce back.
        #expect(TabDragController.targetSlot(forCenterX: 118, currentSlot: 1, count: 3, step: step) == 1)
        #expect(TabDragController.targetSlot(forCenterX: 250, currentSlot: 1, count: 3, step: step) == 2)

        // Verify reorderInsertion matches TabStripLayout.reorderIndex for both directions.
        let forwardInsertion = TabDragController.reorderInsertion(sourceIndex: 0, targetSlot: 2)
        #expect(TabStripLayout.reorderIndex(source: 0, insertion: forwardInsertion, count: 3) == 2)
        let backwardInsertion = TabDragController.reorderInsertion(sourceIndex: 2, targetSlot: 0)
        #expect(TabStripLayout.reorderIndex(source: 2, insertion: backwardInsertion, count: 3) == 0)
    }

    @Test func horizontalTabDragShowsLiveTearOffPreviewReattachesReordersAndTearsOff() async throws {
        let suite = "HorizontalTabDragPreview-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        SidebarPreferences.setStyle(.above, defaults: defaults)

        let manager = TerminalWindowManager(registry: TerminalSessionRegistry())
        manager.makeWindow = {
            TerminalWindowController(group: $0, manager: manager, defaults: defaults)
        }
        defer { stop(manager) }

        let t0 = live("First")
        let t1 = live("Second")
        let t2 = live("Third")
        let group = manager.newGroup(tab: t0)
        manager.addTab(t1, to: group)
        manager.addTab(t2, to: group)

        let owner = try #require(manager.openWindow(group: group) as? TerminalWindowController)
        let window = try #require(owner.window)
        window.setFrame(NSRect(x: 200, y: 200, width: 1000, height: 700), display: false)
        window.contentView?.layoutSubtreeIfNeeded()
        owner.tabBar.configure(group: group)
        window.contentView?.layoutSubtreeIfNeeded()
        owner.tabBar.dragController.sourceWindowOccludedProvider = { _, _ in false }

        let cell0 = try #require(owner.tabBar.cells.first { $0.tab === t0 })
        let cell2 = try #require(owner.tabBar.cells.first { $0.tab === t2 })
        let cell0InWindow = cell0.convert(NSPoint(x: cell0.bounds.midX, y: cell0.bounds.midY), to: nil)
        let down = try mouseEvent(.leftMouseDown, location: cell0InWindow, window: window)
        let draggedStart = try mouseEvent(.leftMouseDragged, location: NSPoint(x: cell0InWindow.x + 6, y: cell0InWindow.y), window: window)

        // 1. Start horizontal drag: live lifted tab appears in dragOverlay and hover is suppressed.
        owner.tabBar.dragController.begin(tab: t0, cell: cell0, downEvent: down, currentEvent: draggedStart)
        #expect(owner.tabBar.dragController.isActive)
        #expect(owner.tabBar.dragOverlay.subviews.count == 1)
        #expect(!owner.tabBar.dragController.isShowingTearOffPreview)

        // 2. Pull vertically downward outside the tab bar -> floating tear-off preview & `↩` placeholder appear.
        let cell0Screen = window.convertPoint(toScreen: cell0InWindow)
        let detachedScreen = NSPoint(
            x: cell0Screen.x,
            y: cell0Screen.y - owner.tabBar.bounds.height - TabDragController.detachThreshold - 24
        )
        owner.tabBar.dragController.handlePointerMoved(to: detachedScreen)
        let placeholder = try #require(owner.tabBar.placeholderOverlay.subviews.first as? DetachedTabPlaceholderView)
        #expect(!placeholder.isHidden)
        #expect(owner.tabBar.dragController.isShowingTearOffPreview)

        // 3. Drag back up into the tab bar over t2 -> preview dismisses, placeholder hides, local reorder resumes.
        let cell2Screen = window.convertPoint(
            toScreen: cell2.convert(NSPoint(x: cell2.bounds.midX, y: cell2.bounds.midY), to: nil)
        )
        owner.tabBar.dragController.handlePointerMoved(to: cell2Screen)
        #expect(placeholder.isHidden)
        #expect(!owner.tabBar.dragController.isShowingTearOffPreview)

        // 4. Release in bar -> animated settle commits reorder to [t1, t2, t0].
        owner.tabBar.dragController.handlePointerReleased(at: cell2Screen, animated: true)
        let deadline = ContinuousClock.now + .seconds(2)
        while owner.tabBar.dragController.isActive, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(!owner.tabBar.dragController.isActive)
        #expect(group.tabs.map(\.id) == [t1.id, t2.id, t0.id])

        // 5. Drag out again and release outside -> tears off into a new window.
        owner.tabBar.configure(group: group)
        window.contentView?.layoutSubtreeIfNeeded()
        let movedCell0 = try #require(owner.tabBar.cells.first { $0.tab === t0 })
        let movedOrigin = movedCell0.convert(NSPoint(x: movedCell0.bounds.midX, y: movedCell0.bounds.midY), to: nil)
        let down2 = try mouseEvent(.leftMouseDown, location: movedOrigin, window: window)
        let drag2 = try mouseEvent(.leftMouseDragged, location: NSPoint(x: movedOrigin.x, y: movedOrigin.y - 6), window: window)
        owner.tabBar.dragController.begin(tab: t0, cell: movedCell0, downEvent: down2, currentEvent: drag2)
        owner.tabBar.dragController.handlePointerMoved(to: detachedScreen)
        #expect(owner.tabBar.dragController.isShowingTearOffPreview)
        owner.tabBar.dragController.handlePointerReleased(at: detachedScreen, animated: false)
        #expect(!owner.tabBar.dragController.isActive)
        #expect(!owner.tabBar.dragController.isShowingTearOffPreview)
        #expect(manager.windows.count == 2)
        #expect(group.tabs.map(\.id) == [t1.id, t2.id])
    }

    @Test func horizontalReorderTranslatesTargetSlotWhenTabsChangeMidDrag() async throws {
        let a = UUID()
        let b = UUID()
        let c = UUID()
        let d = UUID()
        // Snapshot [A, B, C, D]: drag D to slot 1 (before B). A exits mid-drag -> live [B, C, D].
        let insertion = try #require(
            TabDragController.liveReorderInsertion(
                draggedID: d,
                snapshotIDs: [a, b, c, d],
                targetSlot: 1,
                liveIDs: [b, c, d]
            )
        )
        #expect(TabStripLayout.reorderIndex(source: 2, insertion: insertion, count: 3) == 0)

        // End-to-end with deferred configure during drag.
        let suite = "HorizontalMidDragChange-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        SidebarPreferences.setStyle(.above, defaults: defaults)

        let manager = TerminalWindowManager(registry: TerminalSessionRegistry())
        manager.makeWindow = {
            TerminalWindowController(group: $0, manager: manager, defaults: defaults)
        }
        defer { stop(manager) }

        let tA = live("A")
        let tB = live("B")
        let tC = live("C")
        let tD = live("D")
        let group = manager.newGroup(tab: tA)
        manager.addTab(tB, to: group)
        manager.addTab(tC, to: group)
        manager.addTab(tD, to: group)

        let owner = try #require(manager.openWindow(group: group) as? TerminalWindowController)
        let window = try #require(owner.window)
        window.setFrame(NSRect(x: 200, y: 200, width: 1000, height: 700), display: false)
        window.contentView?.layoutSubtreeIfNeeded()
        owner.tabBar.configure(group: group)
        window.contentView?.layoutSubtreeIfNeeded()
        owner.tabBar.dragController.sourceWindowOccludedProvider = { _, _ in false }

        let cellD = try #require(owner.tabBar.cells.first { $0.tab === tD })
        let cellB = try #require(owner.tabBar.cells.first { $0.tab === tB })
        let dInWindow = cellD.convert(NSPoint(x: cellD.bounds.midX, y: cellD.bounds.midY), to: nil)
        let down = try mouseEvent(.leftMouseDown, location: dInWindow, window: window)
        let startDrag = try mouseEvent(.leftMouseDragged, location: NSPoint(x: dInWindow.x - 6, y: dInWindow.y), window: window)

        owner.tabBar.dragController.begin(tab: tD, cell: cellD, downEvent: down, currentEvent: startDrag)
        let bScreen = window.convertPoint(
            toScreen: cellB.convert(NSPoint(x: cellB.bounds.midX, y: cellB.bounds.midY), to: nil)
        )
        owner.tabBar.dragController.handlePointerMoved(to: bScreen)

        // Simulate A's shell exiting mid-drag while configure(group:) is deferred.
        manager.closeTab(tA, in: group)
        #expect(owner.tabBar.dragController.isActive)

        owner.tabBar.dragController.handlePointerReleased(at: bScreen, animated: false)
        #expect(!owner.tabBar.dragController.isActive)
        #expect(group.tabs.map(\.id) == [tD.id, tB.id, tC.id])
    }

    @Test func lostMouseUpAndResignKeyRecoverHorizontalDrag() async throws {
        let suite = "HorizontalLostMouseUp-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        SidebarPreferences.setStyle(.above, defaults: defaults)

        let manager = TerminalWindowManager(registry: TerminalSessionRegistry())
        manager.makeWindow = {
            TerminalWindowController(group: $0, manager: manager, defaults: defaults)
        }
        defer { stop(manager) }

        let t0 = live("One")
        let t1 = live("Two")
        let group = manager.newGroup(tab: t0)
        manager.addTab(t1, to: group)

        let owner = try #require(manager.openWindow(group: group) as? TerminalWindowController)
        let window = try #require(owner.window)
        window.setFrame(NSRect(x: 200, y: 200, width: 900, height: 600), display: false)
        window.contentView?.layoutSubtreeIfNeeded()
        owner.tabBar.configure(group: group)
        window.contentView?.layoutSubtreeIfNeeded()

        var simulatedButtons = 1
        owner.tabBar.dragController.mouseButtonsProvider = { simulatedButtons }

        let cell0 = try #require(owner.tabBar.cells.first { $0.tab === t0 })
        let pt = cell0.convert(NSPoint(x: cell0.bounds.midX, y: cell0.bounds.midY), to: nil)
        let down = try mouseEvent(.leftMouseDown, location: pt, window: window)
        let drag = try mouseEvent(.leftMouseDragged, location: NSPoint(x: pt.x + 6, y: pt.y), window: window)
        owner.tabBar.dragController.begin(tab: t0, cell: cell0, downEvent: down, currentEvent: drag)
        #expect(owner.tabBar.dragController.isActive)

        // Release hardware button without delivering a .leftMouseUp event:
        // must stay active through the grace period (so a normal drop is never prematurely cancelled),
        // then recover cleanly once the grace period elapses.
        simulatedButtons = 0
        try await Task.sleep(for: .milliseconds(50))
        #expect(owner.tabBar.dragController.isActive)
        let deadline = ContinuousClock.now + .seconds(1)
        while owner.tabBar.dragController.isActive, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(!owner.tabBar.dragController.isActive)

        // Start another drag and post NSWindow.didResignKeyNotification -> cancels immediately.
        simulatedButtons = 1
        owner.tabBar.dragController.begin(tab: t0, cell: cell0, downEvent: down, currentEvent: drag)
        #expect(owner.tabBar.dragController.isActive)
        NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: window)
        #expect(!owner.tabBar.dragController.isActive)
    }

    @Test func sourceWindowOcclusionPreventsReattachThroughOverlappingWindow() {
        let pt = NSPoint(x: 350, y: 550)
        let frame = NSRect(x: 200, y: 200, width: 600, height: 500)
        let utilityPanel = SidebarTabDragCoordinator.WindowHitCandidate(
            isSourceWindow: false,
            isFloatingPanel: true,
            isVisible: true,
            isMiniaturized: false,
            isOnActiveSpace: true,
            isTecolotWindow: false,
            frame: frame
        )
        let otherFront = SidebarTabDragCoordinator.WindowHitCandidate(
            isSourceWindow: false,
            isFloatingPanel: false,
            isVisible: true,
            isMiniaturized: false,
            isOnActiveSpace: true,
            isTecolotWindow: true,
            frame: frame
        )
        let settingsFront = SidebarTabDragCoordinator.WindowHitCandidate(
            isSourceWindow: false,
            isFloatingPanel: false,
            isVisible: true,
            isMiniaturized: false,
            isOnActiveSpace: true,
            isTecolotWindow: false,
            frame: frame
        )
        let source = SidebarTabDragCoordinator.WindowHitCandidate(
            isSourceWindow: true,
            isFloatingPanel: false,
            isVisible: true,
            isMiniaturized: false,
            isOnActiveSpace: true,
            isTecolotWindow: true,
            frame: frame
        )
        let otherSpace = SidebarTabDragCoordinator.WindowHitCandidate(
            isSourceWindow: false,
            isFloatingPanel: false,
            isVisible: true,
            isMiniaturized: false,
            isOnActiveSpace: false,
            isTecolotWindow: true,
            frame: frame
        )

        #expect(SidebarTabDragCoordinator.isSourceWindowOccluded(at: pt, candidates: [utilityPanel, otherFront, source]))
        #expect(SidebarTabDragCoordinator.isSourceWindowOccluded(at: pt, candidates: [utilityPanel, settingsFront, source]))
        #expect(!SidebarTabDragCoordinator.isSourceWindowOccluded(at: pt, candidates: [utilityPanel, otherSpace, source, otherFront]))

        // A Tecolot terminal window pinned above .normal level (e.g. .floating) must NOT be skipped
        // as a utility panel: it still receives drops and occludes lower bars.
        let sourceWin = NSWindow(contentRect: frame, styleMask: [.titled], backing: .buffered, defer: false)
        let floatingTerminalWin = NSWindow(contentRect: frame, styleMask: [.titled], backing: .buffered, defer: false)
        floatingTerminalWin.level = .floating
        let panelWin = NSPanel(contentRect: frame, styleMask: [.nonactivatingPanel], backing: .buffered, defer: false)
        panelWin.level = .floating
        let built = SidebarTabDragCoordinator.makeHitCandidates(
            orderedWindows: [panelWin, floatingTerminalWin, sourceWin],
            sourceWindow: sourceWin,
            tecolotWindowIDs: [ObjectIdentifier(floatingTerminalWin), ObjectIdentifier(sourceWin)]
        )
        #expect(built[0].isFloatingPanel)
        #expect(!built[1].isFloatingPanel)
        #expect(built[1].isTecolotWindow)
        #expect(!built[2].isFloatingPanel)
    }

    @Test func escapeCancelTearOffAllowsImmediateRedragFallbackDropAndSingleTabGuard() throws {
        let suite = "HorizontalEdgeCases-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        SidebarPreferences.setStyle(.above, defaults: defaults)

        let manager = TerminalWindowManager(registry: TerminalSessionRegistry())
        manager.makeWindow = {
            TerminalWindowController(group: $0, manager: manager, defaults: defaults)
        }
        defer { stop(manager) }

        let t0 = live("Alpha")
        let t1 = live("Beta")
        let g1 = manager.newGroup(tab: t0)
        manager.addTab(t1, to: g1)

        let s0 = live("Sole")
        let g2 = manager.newGroup(tab: s0)

        let w1 = try #require(manager.openWindow(group: g1) as? TerminalWindowController)
        let w2 = try #require(manager.openWindow(group: g2) as? TerminalWindowController)
        let win1 = try #require(w1.window)
        let win2 = try #require(w2.window)
        win1.setFrame(NSRect(x: 100, y: 200, width: 900, height: 600), display: false)
        win2.setFrame(NSRect(x: 1050, y: 200, width: 900, height: 600), display: false)
        win1.contentView?.layoutSubtreeIfNeeded()
        win2.contentView?.layoutSubtreeIfNeeded()
        w1.tabBar.configure(group: g1)
        w2.tabBar.configure(group: g2)
        win1.contentView?.layoutSubtreeIfNeeded()
        win2.contentView?.layoutSubtreeIfNeeded()

        // 1. Escape-cancelled detached tear-off can be immediately followed by a new drag without waiting.
        let c0 = try #require(w1.tabBar.cells.first { $0.tab === t0 })
        let pt1 = c0.convert(NSPoint(x: c0.bounds.midX, y: c0.bounds.midY), to: nil)
        let down1 = try mouseEvent(.leftMouseDown, location: pt1, window: win1)
        let drag1 = try mouseEvent(.leftMouseDragged, location: NSPoint(x: pt1.x, y: pt1.y - 6), window: win1)
        w1.tabBar.dragController.begin(tab: t0, cell: c0, downEvent: down1, currentEvent: drag1)
        let detachPt1 = NSPoint(
            x: win1.convertPoint(toScreen: pt1).x,
            y: win1.convertPoint(toScreen: pt1).y - w1.tabBar.bounds.height - TabDragController.detachThreshold - 24
        )
        w1.tabBar.dragController.handlePointerMoved(to: detachPt1)
        #expect(w1.tabBar.dragController.isShowingTearOffPreview)
        w1.tabBar.dragController.cancel(animated: true)

        // Immediately start a new drag while the 0.16s dismiss animation would otherwise be settling.
        w1.tabBar.dragController.begin(tab: t0, cell: c0, downEvent: down1, currentEvent: drag1)
        #expect(w1.tabBar.dragController.isActive)
        #expect(w1.tabBar.dragController.draggedTabID == t0.id)
        w1.tabBar.dragController.cancel(animated: false)

        // 2. Single-tab window pulled into empty space shows a compact floating tab chip
        // (so something still tracks the pointer) without showing a full new-window preview card.
        win1.orderBack(nil)
        defer { win1.orderOut(nil) }
        let cs0 = try #require(w2.tabBar.cells.first { $0.tab === s0 })
        let pt2 = cs0.convert(NSPoint(x: cs0.bounds.midX, y: cs0.bounds.midY), to: nil)
        let down2 = try mouseEvent(.leftMouseDown, location: pt2, window: win2)
        let drag2 = try mouseEvent(.leftMouseDragged, location: NSPoint(x: pt2.x, y: pt2.y - 6), window: win2)
        w2.tabBar.dragController.begin(tab: s0, cell: cs0, downEvent: down2, currentEvent: drag2)
        let detachPt2 = NSPoint(
            x: win2.convertPoint(toScreen: pt2).x,
            y: win2.convertPoint(toScreen: pt2).y - w2.tabBar.bounds.height - TabDragController.detachThreshold - 24
        )
        w2.tabBar.dragController.handlePointerMoved(to: detachPt2)
        #expect(w2.tabBar.dragController.isShowingTearOffPreview)
        #expect(!w2.tabBar.dragController.isShowingWindowTearOffPreview)
        w2.tabBar.dragController.cancel(animated: false)

        // 3. Cross-window horizontal commitFallbackDrop moves the tab even if external preview was cleared.
        let targetPt = win2.convertPoint(toScreen: w2.tabBar.convert(NSPoint(x: 10, y: 16), to: nil))
        #expect(!w2.tabBar.dragController.endExternalPreview(commit: true))
        w2.tabBar.dragController.commitFallbackDrop(tab: t0, from: g1, at: targetPt)
        #expect(g2.tabs.contains { $0 === t0 })
        #expect(!g1.tabs.contains { $0 === t0 })
    }

    @Test func tabChipMorphStartRectIsNeverNullAndExternalDropTranslatesLiveTabs() throws {
        // 1. Compact .tabChip (36 pt tall) with .zero initial frame must never produce CGRect.null.
        let chipDest = NSRect(x: 400, y: 400, width: 180, height: 36)
        let chipStart = TabTearOffPreviewController.morphStartRect(
            initialRowScreenFrame: .zero,
            destination: chipDest,
            style: .tabChip
        )
        #expect(!chipStart.isNull)
        #expect(!chipStart.isEmpty)
        #expect(chipStart.width > 100 && chipStart.height > 10)

        let tab = live("SoleChip")
        let preview = TabTearOffPreviewController()
        defer { preview.tearDown() }
        preview.show(
            tab: tab,
            chrome: TabStripChrome(theme: nil, opacity: 1, key: true, appearance: .currentDrawing()),
            theme: nil,
            appearance: .currentDrawing(),
            preferences: TabStripPreferences(),
            sourceWindowFrame: NSRect(x: 0, y: 0, width: 900, height: 600),
            initialRowScreenFrame: .zero,
            pointerScreenPoint: NSPoint(x: 500, y: 420),
            grabFractionX: 0.5,
            scale: 2,
            animated: true,
            style: .tabChip
        )
        let frame = try #require(preview.currentFrame)
        #expect(!frame.isNull && !frame.isEmpty)
        #expect(frame.origin.x.isFinite && frame.origin.y.isFinite)

        // 2. External horizontal drop translates stale targetInsertion when a target tab closes mid-hover.
        let (x, y, z, incoming) = (UUID(), UUID(), UUID(), UUID())
        // Hovering before Z (index 2 in [X, Y, Z]); X closes -> live [Y, Z] -> inserts at 1 (before Z).
        #expect(TabDragController.liveExternalInsertion(
            draggedID: incoming,
            snapshotIDs: [x, y, z],
            targetInsertion: 2,
            liveIDs: [y, z],
            isSameGroup: false
        ) == 1)

        // End-to-end external preview in HorizontalTabBarView while target tab closes mid-hover.
        let suite = "ExternalLiveDrop-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        SidebarPreferences.setStyle(.above, defaults: defaults)

        let manager = TerminalWindowManager(registry: TerminalSessionRegistry())
        manager.makeWindow = {
            TerminalWindowController(group: $0, manager: manager, defaults: defaults)
        }
        defer { stop(manager) }

        let srcTab = live("Incoming")
        let srcGroup = manager.newGroup(tab: srcTab)
        let dstA = live("Dst A")
        let dstB = live("Dst B")
        let dstC = live("Dst C")
        let dstGroup = manager.newGroup(tab: dstA)
        manager.addTab(dstB, to: dstGroup)
        manager.addTab(dstC, to: dstGroup)

        let dstWin = try #require(manager.openWindow(group: dstGroup) as? TerminalWindowController)
        let window = try #require(dstWin.window)
        window.setFrame(NSRect(x: 100, y: 100, width: 900, height: 600), display: false)
        window.contentView?.layoutSubtreeIfNeeded()
        dstWin.tabBar.configure(group: dstGroup)
        window.contentView?.layoutSubtreeIfNeeded()

        // Hover over the leading edge of dstC (index 2 -> insert before dstC).
        let cellC = try #require(dstWin.tabBar.cells.first { $0.tab === dstC })
        let beforeCScreen = window.convertPoint(
            toScreen: cellC.convert(NSPoint(x: 4, y: cellC.bounds.midY), to: nil)
        )
        dstWin.tabBar.dragController.updateExternalPreview(
            tab: srcTab,
            sourceGroup: srcGroup,
            screenPoint: beforeCScreen,
            showsLiftedTab: true
        )
        // dstA closes mid-hover while configure is deferred -> live group is [dstB, dstC].
        manager.closeTab(dstA, in: dstGroup)
        #expect(dstWin.tabBar.dragController.endExternalPreview(commit: true))
        // Incoming tab must land BEFORE dstC ([dstB, srcTab, dstC]), NOT off-by-one at the end.
        #expect(dstGroup.tabs.map(\.id) == [dstB.id, srcTab.id, dstC.id])
    }

    @Test func groupDragPhysicsRejectsSub4msHitchVelocitySpikes() {
        var physics = SidebarGroupDragPhysics(style: .natural, pivotFractionX: 0.5, pivotFractionY: 0.25)
        physics.recordPointer(screenPoint: CGPoint(x: 100, y: 300), timestamp: 1.000)
        // Simulate a main-thread hitch delivering queued drag events 0.2 ms apart covering 10 pt.
        // Without the 4 ms guard, 10 / 0.0002 = 50,000 pt/s would jerk the card straight to max tilt.
        physics.recordPointer(screenPoint: CGPoint(x: 110, y: 300), timestamp: 1.0002)
        physics.step(dt: 0.016, now: 1.016, isSettling: false)
        #expect(physics.velocityX == 0)
        #expect(physics.angleDegrees == 0)

        // Once >= 4 ms elapses with a gentle 10 pt move over 20 ms (500 pt/s), velocity stays modest.
        physics.recordPointer(screenPoint: CGPoint(x: 110, y: 300), timestamp: 1.020)
        physics.step(dt: 0.020, now: 1.040, isSettling: false)
        #expect(physics.velocityX > 0 && physics.velocityX < 600)
        #expect(physics.angleDegrees > 0 && physics.angleDegrees < 1.0)
    }
}
