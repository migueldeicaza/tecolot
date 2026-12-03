import CoreGraphics
import Foundation

/// Snapshot of a sidebar group section used for deterministic live drag layout.
nonisolated struct SidebarDragSection: Equatable, Sendable {
    let groupID: UUID
    let isCollapsed: Bool
    var tabIDs: [UUID]
}

/// Live drop target during a sidebar tab drag.
nonisolated enum SidebarDragTarget: Equatable, Sendable {
    /// Dragged tab occupies `index` inside expanded group `groupID`.
    case slot(groupID: UUID, index: Int)
    /// Dragged tab hovers over a collapsed group header (appends on drop).
    case collapsedGroup(groupID: UUID)
    /// Dragged tab is detached outside the sidebar; original slot displays a return placeholder.
    case detached
}

/// Pure geometry and live reorder state for sidebar tab dragging.
/// Keeps all slot math, cross-group displacement, hysteresis, and filtered-index
/// mapping independent of AppKit views so it can be unit-tested exhaustively.
nonisolated struct SidebarTabDragModel: Equatable, Sendable {
    static let headerHeight: CGFloat = 34
    static let tabHeight: CGFloat = 32
    static let tabHorizontalInset: CGFloat = 9
    static let slotBoundaryHysteresis: CGFloat = 4

    let originalSections: [SidebarDragSection]
    let draggedTabID: UUID
    let sourceGroupID: UUID
    let originalSourceIndex: Int
    let isExternal: Bool
    private(set) var target: SidebarDragTarget
    /// Preserves the preceding slot layout when hovering a collapsed group header so the
    /// collapsed header stays completely stationary underneath the pointer regardless of
    /// whether the user approached it from above or below.
    private var collapsedAnchorSlot: (groupID: UUID, index: Int)?

    init(
        sections: [SidebarDragSection],
        draggedTabID: UUID,
        sourceGroupID: UUID,
        isExternal: Bool = false
    ) {
        self.originalSections = sections
        self.draggedTabID = draggedTabID
        self.sourceGroupID = sourceGroupID
        self.isExternal = isExternal

        if !isExternal,
           let section = sections.first(where: { $0.groupID == sourceGroupID }),
           let index = section.tabIDs.firstIndex(of: draggedTabID) {
            self.originalSourceIndex = index
            self.target = .slot(groupID: sourceGroupID, index: index)
            self.collapsedAnchorSlot = (sourceGroupID, index)
        } else {
            self.originalSourceIndex = 0
            if let firstExpanded = sections.first(where: { !$0.isCollapsed }) {
                self.target = .slot(groupID: firstExpanded.groupID, index: 0)
                self.collapsedAnchorSlot = (firstExpanded.groupID, 0)
            } else {
                self.target = .detached
                self.collapsedAnchorSlot = nil
            }
        }
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.originalSections == rhs.originalSections
            && lhs.draggedTabID == rhs.draggedTabID
            && lhs.sourceGroupID == rhs.sourceGroupID
            && lhs.originalSourceIndex == rhs.originalSourceIndex
            && lhs.isExternal == rhs.isExternal
            && lhs.target == rhs.target
    }

    /// True if committing `target` would change group membership or order.
    var hasOrderChanged: Bool {
        if isExternal {
            switch target {
            case .slot, .collapsedGroup:
                return true
            case .detached:
                return false
            }
        }
        switch target {
        case .slot(let groupID, let index):
            return groupID != sourceGroupID || index != originalSourceIndex
        case .collapsedGroup(let groupID):
            return groupID != sourceGroupID
        case .detached:
            return false
        }
    }

    /// The resting `minY` for every group header and visible tab in `originalSections`.
    var baseOffsets: [UUID: CGFloat] {
        Self.offsets(for: originalSections)
    }

    /// Sections representing the live visual layout for the current `target`.
    /// - For `.slot(groupID, index)`: moves `draggedTabID` into that slot.
    /// - For `.collapsedGroup`: preserves `collapsedAnchorSlot` layout so the collapsed header
    ///   never jumps away from underneath the pointer while highlighted.
    /// - For `.detached`: holds the dragged tab's original slot for the dimmed return
    ///   placeholder (non-external) or removes the arriving slot (external).
    var previewSections: [SidebarDragSection] {
        switch target {
        case .detached:
            return originalSections
        case .collapsedGroup:
            if let anchor = collapsedAnchorSlot {
                return sectionsWithDragged(in: anchor.groupID, at: anchor.index)
            }
            return originalSections
        case .slot(let targetGroupID, let targetIndex):
            return sectionsWithDragged(in: targetGroupID, at: targetIndex)
        }
    }

    private func sectionsWithDragged(in targetGroupID: UUID, at targetIndex: Int) -> [SidebarDragSection] {
        var result = originalSections.map { section -> SidebarDragSection in
            var copy = section
            if !isExternal {
                copy.tabIDs.removeAll { $0 == draggedTabID }
            }
            return copy
        }
        if let idx = result.firstIndex(where: { $0.groupID == targetGroupID }) {
            let clamped = max(0, min(result[idx].tabIDs.count, targetIndex))
            result[idx].tabIDs.insert(draggedTabID, at: clamped)
        }
        return result
    }

    /// Vertical translation (`previewY - baseY`) for every group header and every
    /// non-dragged visible tab row in `originalSections`.
    func rowDisplacements() -> [UUID: CGFloat] {
        let base = baseOffsets
        let preview = Self.offsets(for: previewSections)
        var deltas: [UUID: CGFloat] = [:]
        deltas.reserveCapacity(base.count)
        for (id, baseY) in base {
            if !isExternal && id == draggedTabID {
                continue
            }
            if let nextY = preview[id] {
                deltas[id] = nextY - baseY
            } else {
                deltas[id] = 0
            }
        }
        return deltas
    }

    /// Exact `minY` in outline coordinates for the dragged tab's current slot or
    /// collapsed target header. Returns `nil` only for an external detached drag.
    func slotOriginY(for queryTarget: SidebarDragTarget? = nil) -> CGFloat? {
        let active = queryTarget ?? target
        switch active {
        case .slot(let groupID, let index):
            var sections = originalSections.map { section -> SidebarDragSection in
                var copy = section
                if !isExternal {
                    copy.tabIDs.removeAll { $0 == draggedTabID }
                }
                return copy
            }
            guard let sectionIdx = sections.firstIndex(where: { $0.groupID == groupID }) else {
                return nil
            }
            let clamped = max(0, min(sections[sectionIdx].tabIDs.count, index))
            sections[sectionIdx].tabIDs.insert(draggedTabID, at: clamped)
            return Self.offsets(for: sections)[draggedTabID]
        case .collapsedGroup(let groupID):
            return Self.offsets(for: previewSections)[groupID]
        case .detached:
            guard !isExternal else {
                return nil
            }
            return baseOffsets[draggedTabID]
        }
    }

    /// Resting `minY` of the dragged tab's original slot (for Escape cancel / return placeholder).
    var originalSlotOriginY: CGFloat? {
        guard !isExternal else {
            return nil
        }
        return baseOffsets[draggedTabID]
    }

    /// Total document height of `previewSections`.
    var previewContentHeight: CGFloat {
        Self.contentHeight(for: previewSections)
    }

    /// Updates `target` for a pointer vertical center `y` in outline coordinates.
    /// Returns `true` if `target` changed.
    @discardableResult
    mutating func updateTarget(forPointerCenterY y: CGFloat) -> Bool {
        let next = computeTarget(forPointerCenterY: y)
        guard next != target else {
            return false
        }
        if case .slot(let groupID, let index) = next {
            collapsedAnchorSlot = (groupID, index)
        }
        target = next
        return true
    }

    /// Explicitly sets `target` to `.detached` (e.g. when dragged horizontally past the sidebar edge).
    @discardableResult
    mutating func setDetached() -> Bool {
        guard target != .detached else {
            return false
        }
        if !isExternal {
            collapsedAnchorSlot = (sourceGroupID, originalSourceIndex)
        }
        target = .detached
        return true
    }

    /// Restores `target` to the original slot (for Escape cancel).
    @discardableResult
    mutating func resetToOriginal() -> Bool {
        let original: SidebarDragTarget = isExternal
            ? .detached
            : .slot(groupID: sourceGroupID, index: originalSourceIndex)
        if !isExternal {
            collapsedAnchorSlot = (sourceGroupID, originalSourceIndex)
        }
        guard target != original else {
            return false
        }
        target = original
        return true
    }

    /// Computes the live target for `y` against the current on-screen layout with
    /// boundary hysteresis so resting on a seam never oscillates.
    func computeTarget(forPointerCenterY y: CGFloat) -> SidebarDragTarget {
        let currentPreview = previewSections
        guard !currentPreview.isEmpty else {
            return .detached
        }

        // Build visual bands for the current preview layout.
        struct VisualBand {
            let groupID: UUID
            let isCollapsed: Bool
            let headerMinY: CGFloat
            let headerMaxY: CGFloat
            let bodyMaxY: CGFloat
            let tabIDs: [UUID]
        }

        var bands: [VisualBand] = []
        var cursorY: CGFloat = 0
        for section in currentPreview {
            let headerMin = cursorY
            let headerMax = cursorY + Self.headerHeight
            let tabCount = section.isCollapsed ? 0 : section.tabIDs.count
            let bodyMax = headerMax + CGFloat(tabCount) * Self.tabHeight
            bands.append(VisualBand(
                groupID: section.groupID,
                isCollapsed: section.isCollapsed,
                headerMinY: headerMin,
                headerMaxY: headerMax,
                bodyMaxY: bodyMax,
                tabIDs: section.isCollapsed ? [] : section.tabIDs
            ))
            cursorY = bodyMax
        }

        // 1. Check collapsed group headers first.
        // Because `.collapsedGroup` keeps `originalSections` layout, check collapsed headers
        // cleanly using the current band geometry (or resting geometry when already on a collapsed group).
        for band in bands where band.isCollapsed {
            if y >= band.headerMinY && y < band.headerMaxY {
                return .collapsedGroup(groupID: band.groupID)
            }
        }

        // 2. Find expanded bands.
        let expandedBands = bands.filter { !$0.isCollapsed }
        guard let firstExpanded = expandedBands.first, let lastExpanded = expandedBands.last else {
            // Every group is collapsed; pick nearest collapsed group header.
            let nearest = bands.min { abs($0.headerMinY + Self.headerHeight / 2 - y) < abs($1.headerMinY + Self.headerHeight / 2 - y) }
            return nearest.map { .collapsedGroup(groupID: $0.groupID) } ?? .detached
        }

        // Pick which expanded band owns `y`.
        // Use each expanded section's header midpoint as the cross-group transition line,
        // giving a full ~33 pt hysteresis gap when moving across group boundaries.
        let chosen: VisualBand
        if y < firstExpanded.headerMaxY {
            chosen = firstExpanded
        } else if y >= lastExpanded.bodyMaxY {
            chosen = lastExpanded
        } else {
            var match = firstExpanded
            for band in expandedBands {
                let headerMid = band.headerMinY + Self.headerHeight / 2
                if y >= headerMid {
                    match = band
                } else {
                    break
                }
            }
            chosen = match
        }

        let remainingCount = chosen.tabIDs.filter { $0 != draggedTabID }.count
        guard remainingCount > 0 else {
            return .slot(groupID: chosen.groupID, index: 0)
        }

        let bodyStart = chosen.headerMaxY
        let rawIndex = max(0, min(remainingCount, Int(floor((y - bodyStart) / Self.tabHeight))))

        // Apply ±4 pt hysteresis when staying within the same expanded group.
        if case .slot(let currentGroupID, let currentIndex) = target, currentGroupID == chosen.groupID {
            let currentMinY = bodyStart + CGFloat(currentIndex) * Self.tabHeight
            let currentMaxY = currentMinY + Self.tabHeight
            if y >= currentMinY - Self.slotBoundaryHysteresis && y <= currentMaxY + Self.slotBoundaryHysteresis {
                return .slot(groupID: currentGroupID, index: currentIndex)
            }
        }

        return .slot(groupID: chosen.groupID, index: rawIndex)
    }

    /// Converts a live target slot index among `visibleRemaining` tabs (excluding the dragged tab)
    /// into an insertion boundary in `group.tabs` suitable for `TerminalWindowManager.reorder`
    /// or `TerminalWindowManager.move`.
    static func insertionIndex(
        allTabIDs: [UUID],
        visibleRemainingIDs: [UUID],
        targetIndex: Int
    ) -> Int {
        let clamped = max(0, min(visibleRemainingIDs.count, targetIndex))
        if clamped < visibleRemainingIDs.count {
            let nextID = visibleRemainingIDs[clamped]
            return allTabIDs.firstIndex(of: nextID) ?? allTabIDs.count
        }
        if let lastID = visibleRemainingIDs.last, let lastIdx = allTabIDs.firstIndex(of: lastID) {
            return lastIdx + 1
        }
        return allTabIDs.count
    }

    static func offsets(for sections: [SidebarDragSection]) -> [UUID: CGFloat] {
        var result: [UUID: CGFloat] = [:]
        var y: CGFloat = 0
        for section in sections {
            result[section.groupID] = y
            y += headerHeight
            if !section.isCollapsed {
                for tabID in section.tabIDs {
                    result[tabID] = y
                    y += tabHeight
                }
            }
        }
        return result
    }

    static func contentHeight(for sections: [SidebarDragSection]) -> CGFloat {
        sections.reduce(CGFloat(0)) { partial, section in
            partial + headerHeight + (section.isCollapsed ? 0 : CGFloat(section.tabIDs.count) * tabHeight)
        }
    }

    static func sectionHeight(_ section: SidebarDragSection) -> CGFloat {
        headerHeight + (section.isCollapsed ? 0 : CGFloat(section.tabIDs.count) * tabHeight)
    }
}

/// Pure geometry and live reorder state for dragging a whole sidebar group/session section.
nonisolated struct SidebarGroupDragModel: Equatable, Sendable {
    static let boundaryHysteresis: CGFloat = 4

    let originalSections: [SidebarDragSection]
    let draggedGroupID: UUID
    let originalIndex: Int
    private(set) var targetIndex: Int

    init(sections: [SidebarDragSection], draggedGroupID: UUID) {
        self.originalSections = sections
        self.draggedGroupID = draggedGroupID
        let index = sections.firstIndex { $0.groupID == draggedGroupID } ?? 0
        self.originalIndex = index
        self.targetIndex = index
    }

    var hasOrderChanged: Bool {
        targetIndex != originalIndex
    }

    var draggedSection: SidebarDragSection? {
        originalSections.indices.contains(originalIndex) ? originalSections[originalIndex] : nil
    }

    var draggedHeight: CGFloat {
        draggedSection.map(SidebarTabDragModel.sectionHeight) ?? SidebarTabDragModel.headerHeight
    }

    var draggedRowIDs: Set<UUID> {
        guard let section = draggedSection else {
            return [draggedGroupID]
        }
        var ids: Set<UUID> = [section.groupID]
        if !section.isCollapsed {
            ids.formUnion(section.tabIDs)
        }
        return ids
    }

    var previewSections: [SidebarDragSection] {
        guard originalSections.indices.contains(originalIndex) else {
            return originalSections
        }
        var result = originalSections
        let moved = result.remove(at: originalIndex)
        let clamped = max(0, min(result.count, targetIndex))
        result.insert(moved, at: clamped)
        return result
    }

    /// Vertical translation (`previewY - baseY`) for every non-dragged group header and visible tab.
    func rowDisplacements() -> [UUID: CGFloat] {
        let base = SidebarTabDragModel.offsets(for: originalSections)
        let preview = SidebarTabDragModel.offsets(for: previewSections)
        let excluded = draggedRowIDs
        var deltas: [UUID: CGFloat] = [:]
        deltas.reserveCapacity(base.count)
        for (id, baseY) in base where !excluded.contains(id) {
            deltas[id] = (preview[id] ?? baseY) - baseY
        }
        return deltas
    }

    /// Exact `minY` in outline coordinates for the dragged section's current slot.
    var currentSlotOriginY: CGFloat {
        SidebarTabDragModel.offsets(for: previewSections)[draggedGroupID] ?? 0
    }

    /// Resting `minY` of the dragged section before the drag started.
    var originalSlotOriginY: CGFloat {
        SidebarTabDragModel.offsets(for: originalSections)[draggedGroupID] ?? 0
    }

    /// Updates `targetIndex` from the lifted section card's top `originY` in outline coordinates.
    /// Uses midpoint-crossing algebra with a constant `2 * boundaryHysteresis` deadzone
    /// regardless of differing heights between collapsed and expanded sections.
    @discardableResult
    mutating func updateTarget(forLiftedOriginY originY: CGFloat) -> Bool {
        let count = originalSections.count
        guard count > 1 else {
            return false
        }
        var candidate = targetIndex
        let draggedH = draggedHeight

        // Step downward while lifted section's bottom crosses the next section's midpoint + hysteresis.
        var movedDown = false
        while candidate + 1 < count {
            let preview = sections(at: candidate)
            let offsets = SidebarTabDragModel.offsets(for: preview)
            let nextSection = preview[candidate + 1]
            let nextTop = offsets[nextSection.groupID] ?? 0
            let nextMid = nextTop + SidebarTabDragModel.sectionHeight(nextSection) / 2
            if originY + draggedH > nextMid + Self.boundaryHysteresis {
                candidate += 1
                movedDown = true
            } else {
                break
            }
        }

        // Only step upward if we did not just step downward.
        if !movedDown {
            while candidate > 0 {
                let preview = sections(at: candidate)
                let offsets = SidebarTabDragModel.offsets(for: preview)
                let prevSection = preview[candidate - 1]
                let prevTop = offsets[prevSection.groupID] ?? 0
                let prevMid = prevTop + SidebarTabDragModel.sectionHeight(prevSection) / 2
                if originY < prevMid - Self.boundaryHysteresis {
                    candidate -= 1
                } else {
                    break
                }
            }
        }

        guard candidate != targetIndex else {
            return false
        }
        targetIndex = candidate
        return true
    }

    @discardableResult
    mutating func resetToOriginal() -> Bool {
        guard targetIndex != originalIndex else {
            return false
        }
        targetIndex = originalIndex
        return true
    }

    private func sections(at index: Int) -> [SidebarDragSection] {
        guard originalSections.indices.contains(originalIndex) else {
            return originalSections
        }
        var result = originalSections
        let moved = result.remove(at: originalIndex)
        result.insert(moved, at: max(0, min(result.count, index)))
        return result
    }

    /// Converts the target index among visible remaining groups into an insertion boundary in `manager.groups`.
    static func insertionIndex(
        allGroupIDs: [UUID],
        visibleRemainingIDs: [UUID],
        targetIndex: Int
    ) -> Int {
        SidebarTabDragModel.insertionIndex(
            allTabIDs: allGroupIDs,
            visibleRemainingIDs: visibleRemainingIDs,
            targetIndex: targetIndex
        )
    }
}
