import AppKit
import Foundation
import Observation

/// Layout constants measured from Rex's Insert Path popover and adapted for Tecolot.
nonisolated enum InsertPathMetrics {
    static let width: CGFloat = 300
    static let maxHeight: CGFloat = 288
    static let cornerRadius: CGFloat = 13
    static let outerInset: CGFloat = 5
    static let inputHeight: CGFloat = 26
    static let inputCornerRadius: CGFloat = 8
    static let headerBottomSpacing: CGFloat = 4
    static let rowHeight: CGFloat = 23
    static let rowSpacing: CGFloat = 2
    static let rowCornerRadius: CGFloat = 6
    static let listTopPadding: CGFloat = 1
    static let listBottomPadding: CGFloat = 5
    static let emptyMessageHeight: CGFloat = 30
    static let cursorGap: CGFloat = 4
}

/// Snapshot of the focused terminal pane's cursor location, working directory, and partial token.
struct InsertPathAnchorContext: Equatable {
    let workingDirectory: String
    let cursorToken: InsertPathCursorToken
    let cursorScreenRect: NSRect
}

/// Observable state machine for the Insert Path (⌃⌘I) cursor-anchored file browser.
@MainActor
@Observable
final class InsertPathModel {
    @ObservationIgnored let history: InsertPathHistory
    @ObservationIgnored private(set) var workingDirectory: String
    @ObservationIgnored private(set) var homeDirectory: String
    @ObservationIgnored private(set) var cursorToken: InsertPathCursorToken

    private(set) var query: String
    private(set) var placeholder: String
    private(set) var entries: [InsertPathEntry] = []
    private(set) var selectedIndex: Int?
    private(set) var statusMessage: String?
    private(set) var ghostSuffix: String?
    private(set) var isLoadPending = false

    /// Incremented on keyboard selection changes so the list reveals the selected row.
    private(set) var revealCount = 0
    /// Incremented when the input field should acquire first responder.
    private(set) var fieldFocusCount = 0
    /// Incremented when the input field should move its caret to the end of `query`.
    private(set) var caretToEndCount = 0

    private enum PendingCommit {
        case selection
        case entryID(String)
    }

    @ObservationIgnored private var isCaretAtEnd = true
    @ObservationIgnored private var pointerMovedSinceLastChange = false
    @ObservationIgnored private var directoryNamesCache: [String: [String]] = [:]
    @ObservationIgnored private var iconCache: [String: NSImage] = [:]
    @ObservationIgnored private(set) var loadTask: Task<Void, Never>?
    @ObservationIgnored private var loadGeneration: UInt64 = 0
    @ObservationIgnored private var preferFirstChildAfterLoad = false
    @ObservationIgnored private var preferredIndexAfterLoad: Int?
    @ObservationIgnored private var pendingCommit: PendingCommit?

    @ObservationIgnored var onLayoutNeedsUpdate: (() -> Void)?
    @ObservationIgnored var onCommit: ((String) -> Void)?
    @ObservationIgnored var onCancel: (() -> Void)?

    var selectedEntry: InsertPathEntry? {
        guard let selectedIndex, entries.indices.contains(selectedIndex) else {
            return nil
        }
        return entries[selectedIndex]
    }

    var selectedEntryID: String? {
        selectedEntry?.id
    }

    init(
        workingDirectory: String,
        cursorToken: InsertPathCursorToken = .empty,
        history: InsertPathHistory? = nil,
        homeDirectory: String = NSHomeDirectory()
    ) {
        self.history = history ?? InsertPathHistory()
        let normalizedWD = InsertPathEngine.normalizeDirectory(workingDirectory, fallback: homeDirectory)
        self.workingDirectory = normalizedWD
        self.homeDirectory = InsertPathEngine.normalizeDirectory(homeDirectory, fallback: homeDirectory)
        self.cursorToken = cursorToken
        self.query = cursorToken.query
        self.placeholder = InsertPathEngine.placeholder(for: normalizedWD, homeDirectory: self.homeDirectory)
    }

    func start() {
        requestFieldFocus(moveCaretToEnd: !query.isEmpty)
        reloadEntries()
    }

    func cancelLoad() {
        loadTask?.cancel()
        loadTask = nil
        isLoadPending = false
        loadGeneration &+= 1
    }

    /// Awaits any in-flight directory listing task (primarily for deterministic tests).
    func waitForLoad() async {
        await loadTask?.value
    }

    func icon(forPath path: String) -> NSImage {
        if let cached = iconCache[path] {
            return cached
        }
        let image = NSWorkspace.shared.icon(forFile: path)
        if iconCache.count > 512 {
            iconCache.removeAll(keepingCapacity: true)
        }
        iconCache[path] = image
        return image
    }

    // MARK: - Query & Caret Updates

    func updateQueryFromTyping(_ newQuery: String) {
        guard newQuery != query else {
            return
        }
        query = newQuery
        preferFirstChildAfterLoad = false
        preferredIndexAfterLoad = nil
        pendingCommit = nil
        recomputeGhostSuffix()
        reloadEntries()
    }

    func setQueryProgrammatically(_ newQuery: String, preferFirstChild: Bool = false) {
        let changed = newQuery != query
        query = newQuery
        isCaretAtEnd = true
        preferFirstChildAfterLoad = preferFirstChild
        preferredIndexAfterLoad = nil
        pendingCommit = nil
        caretToEndCount += 1
        recomputeGhostSuffix()
        if changed {
            reloadEntries()
        } else {
            onLayoutNeedsUpdate?()
        }
    }

    func setCaretAtEnd(_ atEnd: Bool) {
        guard isCaretAtEnd != atEnd else {
            return
        }
        isCaretAtEnd = atEnd
        recomputeGhostSuffix()
    }

    func requestFieldFocus(moveCaretToEnd: Bool = false) {
        if moveCaretToEnd {
            isCaretAtEnd = true
            caretToEndCount += 1
        }
        fieldFocusCount += 1
    }

    // MARK: - Navigation & Pointer Guard

    func pointerMoved() {
        pointerMovedSinceLastChange = true
    }

    func hoverIndex(_ index: Int) {
        guard pointerMovedSinceLastChange, entries.indices.contains(index) else {
            return
        }
        pointerMovedSinceLastChange = false
        guard selectedIndex != index else {
            return
        }
        selectedIndex = index
        recomputeGhostSuffix()
    }

    func hover(entryID: String) {
        guard let index = entries.firstIndex(where: { $0.id == entryID }) else {
            return
        }
        hoverIndex(index)
    }

    func moveSelection(by delta: Int) {
        guard !entries.isEmpty else {
            selectedIndex = nil
            recomputeGhostSuffix()
            return
        }
        let next: Int
        if let current = selectedIndex {
            next = max(0, min(entries.count - 1, current + delta))
        } else {
            next = delta >= 0 ? 0 : entries.count - 1
        }
        pointerMovedSinceLastChange = false
        selectedIndex = next
        recomputeGhostSuffix()
        revealCount += 1
    }

    func moveSelectionByPage(_ direction: Int) {
        guard direction != 0, !entries.isEmpty else {
            return
        }
        let pageRows = 8
        moveSelection(by: direction > 0 ? pageRows : -pageRows)
    }

    // MARK: - Completion, Folder Navigation & History Removal

    /// Accepts the selected item's completion into the search field (Tab).
    @discardableResult
    func tabComplete() -> Bool {
        guard !isLoadPending, let entry = selectedEntry else {
            return false
        }
        guard entry.completionPath != query else {
            return false
        }
        setQueryProgrammatically(entry.completionPath, preferFirstChild: false)
        return true
    }

    /// Navigates down into the selected folder when the user presses Right Arrow at the end of the field.
    @discardableResult
    func navigateRightIntoFolder() -> Bool {
        guard !isLoadPending, isCaretAtEnd, let entry = selectedEntry, entry.isDirectory else {
            return false
        }
        if entry.isCurrentDirectory {
            if entries.count > 1 {
                pointerMovedSinceLastChange = false
                selectedIndex = 1
                recomputeGhostSuffix()
                revealCount += 1
            }
            return true
        }
        let targetQuery = entry.completionPath.hasSuffix("/")
            ? entry.completionPath
            : entry.completionPath + "/"
        setQueryProgrammatically(targetQuery, preferFirstChild: true)
        return true
    }

    /// Removes the currently selected recent path from history (⌘⌫).
    /// Returns `true` when a recent entry was removed and the key event was consumed.
    @discardableResult
    func removeSelectedFromRecents() -> Bool {
        guard !isLoadPending, let entry = selectedEntry, entry.isRecent else {
            return false
        }
        guard history.remove(entry.fullPath) else {
            return false
        }
        preferredIndexAfterLoad = selectedIndex
        preferFirstChildAfterLoad = false
        reloadEntries()
        return true
    }

    // MARK: - Commit & Cancel

    func commitSelection() {
        if isLoadPending {
            pendingCommit = .selection
            return
        }
        if let selectedIndex, entries.indices.contains(selectedIndex) {
            commit(at: selectedIndex)
            return
        }
        if !query.isEmpty {
            let payload = InsertPathEngine.insertionPayload(
                chosenPath: query,
                replacing: cursorToken,
                usesTildeExpansion: InsertPathEngine.isTildeExpandedPrefix(query),
                homeDirectory: homeDirectory
            )
            onCommit?(payload)
        } else {
            onCancel?()
        }
    }

    func commit(at index: Int) {
        if isLoadPending {
            if entries.indices.contains(index) {
                pendingCommit = .entryID(entries[index].id)
            }
            return
        }
        guard entries.indices.contains(index) else {
            return
        }
        let entry = entries[index]
        if history.showsRecentPaths {
            history.record(entry.fullPath)
        }
        let payload = InsertPathEngine.insertionPayload(
            chosenPath: entry.insertPath,
            replacing: cursorToken,
            usesTildeExpansion: entry.usesTildeExpansion,
            homeDirectory: homeDirectory
        )
        onCommit?(payload)
    }

    func commit(entryID: String) {
        if isLoadPending {
            pendingCommit = .entryID(entryID)
            return
        }
        guard let index = entries.firstIndex(where: { $0.id == entryID }) else {
            return
        }
        commit(at: index)
    }

    func cancel() {
        pendingCommit = nil
        cancelLoad()
        onCancel?()
    }

    // MARK: - Layout Sizing

    func desiredPanelHeight() -> CGFloat {
        let headerHeight = InsertPathMetrics.outerInset
            + InsertPathMetrics.inputHeight
            + InsertPathMetrics.headerBottomSpacing
        let bodyHeight: CGFloat
        if !entries.isEmpty {
            let rowsHeight = CGFloat(entries.count) * InsertPathMetrics.rowHeight
                + CGFloat(max(0, entries.count - 1)) * InsertPathMetrics.rowSpacing
            bodyHeight = InsertPathMetrics.listTopPadding + rowsHeight + InsertPathMetrics.listBottomPadding
        } else if statusMessage != nil {
            bodyHeight = InsertPathMetrics.emptyMessageHeight + InsertPathMetrics.listBottomPadding
        } else {
            bodyHeight = InsertPathMetrics.listBottomPadding
        }
        return min(InsertPathMetrics.maxHeight, headerHeight + bodyHeight)
    }

    // MARK: - Directory Loading

    private func reloadEntries() {
        cancelLoad()
        let resolved = InsertPathEngine.resolveQuery(
            query,
            workingDirectory: workingDirectory,
            homeDirectory: homeDirectory
        )
        let recentPaths = history.paths
        let showsRecents = history.showsRecentPaths
        let cachedNames = directoryNamesCache[resolved.searchDirectory]
        let generation = loadGeneration
        let preferFirstChild = preferFirstChildAfterLoad
        let preferredIndex = preferredIndexAfterLoad

        isLoadPending = true

        loadTask = Task { [weak self] in
            let result = await Task.detached(priority: .userInitiated) {
                InsertPathEngine.listItems(
                    resolved: resolved,
                    recentPaths: recentPaths,
                    showsRecentPaths: showsRecents,
                    cachedDirectoryNames: cachedNames
                )
            }.value

            guard !Task.isCancelled, let self, self.loadGeneration == generation else {
                return
            }

            self.isLoadPending = false
            self.loadTask = nil
            self.preferFirstChildAfterLoad = false
            self.preferredIndexAfterLoad = nil

            if let allNames = result.allDirectoryNames {
                self.directoryNamesCache[resolved.searchDirectory] = allNames
            }

            self.entries = result.entries
            self.statusMessage = result.errorMessage

            if result.entries.isEmpty {
                self.selectedIndex = nil
            } else if preferFirstChild, result.entries.count > 1, result.entries[0].isCurrentDirectory {
                self.selectedIndex = 1
            } else if let preferredIndex {
                self.selectedIndex = max(0, min(result.entries.count - 1, preferredIndex))
            } else {
                self.selectedIndex = 0
            }

            self.pointerMovedSinceLastChange = false
            self.recomputeGhostSuffix()
            self.revealCount += 1
            self.onLayoutNeedsUpdate?()

            if let pending = self.pendingCommit {
                self.pendingCommit = nil
                switch pending {
                case .selection:
                    self.commitSelection()
                case .entryID(let id):
                    if let idx = self.entries.firstIndex(where: { $0.id == id }) {
                        self.commit(at: idx)
                    }
                }
            }
        }
    }

    private func recomputeGhostSuffix() {
        guard isCaretAtEnd else {
            ghostSuffix = nil
            return
        }
        ghostSuffix = InsertPathEngine.ghostSuffix(
            query: query,
            completionPath: selectedEntry?.completionPath
        )
    }
}
