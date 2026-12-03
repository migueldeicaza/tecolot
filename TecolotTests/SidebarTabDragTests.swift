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

    // MARK: - Review Regression Tests

    @Test func crossWindowHitTestingRespectsSourceOcclusionAndActiveSpace() {
        let pt = NSPoint(x: 300, y: 300)
        let overlappingFrame = NSRect(x: 100, y: 100, width: 600, height: 500)

        // 1. Source window occludes a lower Tecolot window at the same point.
        let occludedBySource = SidebarTabDragCoordinator.frontmostCandidateIndex(at: pt, candidates: [
            .init(isSourceWindow: false, isTearOffPanel: true, isVisible: true, isMiniaturized: false, isOnActiveSpace: true, isTecolotWindow: false, frame: overlappingFrame),
            .init(isSourceWindow: true, isTearOffPanel: false, isVisible: true, isMiniaturized: false, isOnActiveSpace: true, isTecolotWindow: true, frame: overlappingFrame),
            .init(isSourceWindow: false, isTearOffPanel: false, isVisible: true, isMiniaturized: false, isOnActiveSpace: true, isTecolotWindow: true, frame: overlappingFrame),
        ])
        #expect(occludedBySource == nil)

        // 2. A Tecolot window on an inactive Space is never hit-tested.
        let inactiveSpace = SidebarTabDragCoordinator.frontmostCandidateIndex(at: pt, candidates: [
            .init(isSourceWindow: false, isTearOffPanel: true, isVisible: true, isMiniaturized: false, isOnActiveSpace: true, isTecolotWindow: false, frame: overlappingFrame),
            .init(isSourceWindow: false, isTearOffPanel: false, isVisible: true, isMiniaturized: false, isOnActiveSpace: false, isTecolotWindow: true, frame: overlappingFrame),
        ])
        #expect(inactiveSpace == nil)

        // 3. Tear-off panel does not occlude a visible active-Space target Tecolot window underneath.
        let validTarget = SidebarTabDragCoordinator.frontmostCandidateIndex(at: pt, candidates: [
            .init(isSourceWindow: false, isTearOffPanel: true, isVisible: true, isMiniaturized: false, isOnActiveSpace: true, isTecolotWindow: false, frame: overlappingFrame),
            .init(isSourceWindow: false, isTearOffPanel: false, isVisible: true, isMiniaturized: false, isOnActiveSpace: true, isTecolotWindow: true, frame: overlappingFrame),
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
}
