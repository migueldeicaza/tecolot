import AppKit
import Foundation
import SwiftUI
import Testing
@testable import Tecolot

// MARK: - Search & Highlighting

struct CommandPaletteSearchTests {
    @Test func ranksExactOverPrefixOverWordBoundaryOverSubstringOverFuzzyOverKeyword() throws {
        let exact = try #require(CommandPaletteSearch.match(query: "Close Tab", title: "Close Tab"))
        let prefix = try #require(CommandPaletteSearch.match(query: "Close", title: "Close Tab"))
        let wordBoundary = try #require(CommandPaletteSearch.match(query: "Tab", title: "Close Tab"))
        let substring = try #require(CommandPaletteSearch.match(query: "ose", title: "Close Tab"))
        let fuzzy = try #require(CommandPaletteSearch.match(query: "cltb", title: "Close Tab"))
        let keyword = try #require(CommandPaletteSearch.match(query: "kill", title: "Close Tab", keywords: ["kill"]))

        #expect(exact.score > prefix.score)
        #expect(prefix.score > wordBoundary.score)
        #expect(wordBoundary.score > substring.score)
        #expect(substring.score > fuzzy.score)
        #expect(fuzzy.score >= keyword.score)
    }

    @Test func subsequenceMatchesLikeRex() throws {
        let match = try #require(CommandPaletteSearch.match(query: "cltb", title: "Close Tab"))
        #expect(match.score > 0)
        // Non-contiguous fuzzy matches do not produce scattered letter highlights.
        #expect(match.titleRanges.isEmpty)
    }

    @Test func highlightsContiguousAndMultiTokenMatches() throws {
        let title = "Increase Font Size"
        let single = try #require(CommandPaletteSearch.match(query: "font", title: title))
        #expect(single.titleRanges.count == 1)
        #expect(String(title[single.titleRanges[0]]) == "Font")

        let multi = try #require(CommandPaletteSearch.match(query: "inc size", title: title))
        let matchedSlices = multi.titleRanges.map {
            String(title[$0])
        }
        #expect(matchedSlices == ["Inc", "Size"])
    }

    @Test func matchesSubtitleForTabRows() throws {
        let match = try #require(CommandPaletteSearch.match(query: "cosmic", title: "bash ~", subtitle: "cosmic-river"))
        #expect(match.titleRanges.isEmpty)
        #expect(match.subtitleRanges.count == 1)
        #expect(String("cosmic-river"[match.subtitleRanges[0]]) == "cosmic")
    }

    @Test func returnsNilWhenNoMatch() {
        #expect(CommandPaletteSearch.match(query: "zzzzz", title: "New Tab", keywords: ["shell"]) == nil)
    }
}

// MARK: - MRU Persistence

@MainActor
struct CommandPaletteMRUTests {
    @Test func recordsOrderDeduplicatesAndComputesDecayBoost() {
        let suite = "CommandPaletteMRUTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let mru = CommandPaletteMRU(defaults: defaults)
        #expect(mru.boost(for: "cmd.tab.new") == 0)

        mru.record("cmd.tab.new")
        mru.record("cmd.pane.splitRight")
        mru.record("cmd.tab.new")

        #expect(mru.recentIDs == ["cmd.tab.new", "cmd.pane.splitRight"])
        #expect(mru.boost(for: "cmd.tab.new") > mru.boost(for: "cmd.pane.splitRight"))
        #expect(mru.boost(for: "cmd.pane.splitRight") > 0)
    }
}

// MARK: - Catalog & State Machine

@MainActor
@Suite(.serialized)
struct CommandPaletteModelTests {
    private func makeFixture() -> (
        manager: TerminalWindowManager,
        controller: TerminalWindowController,
        defaults: UserDefaults,
        suiteName: String
    ) {
        let suite = "CommandPaletteTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let manager = TerminalWindowManager(registry: TerminalSessionRegistry())
        let tab = TerminalTab(startsProcesses: false)
        tab.customName = "api-server"
        let group = manager.newGroup(tab: tab)
        manager.rename(group, to: "cosmic-river")
        let controller = TerminalWindowController(group: group, manager: manager, defaults: defaults)
        return (manager, controller, defaults, suite)
    }

    @Test func rootSearchFindsGroupsTabsAndCommands() {
        let fixture = makeFixture()
        defer {
            fixture.controller.closeWindow()
            fixture.defaults.removePersistentDomain(forName: fixture.suiteName)
        }

        let catalog = CommandPaletteCatalog(
            owner: fixture.controller,
            manager: fixture.manager,
            defaults: fixture.defaults
        )
        let model = CommandPaletteModel(catalog: catalog, mru: CommandPaletteMRU(defaults: fixture.defaults))
        model.reset()

        // Empty query shows curated commands including sections.
        let sectionTitles = model.items.compactMap { item -> String? in
            if case .sectionHeader(let title) = item {
                return title
            }
            return nil
        }
        #expect(sectionTitles.contains("Pane"))
        #expect(sectionTitles.contains("Appearance"))
        #expect(sectionTitles.contains("App"))

        // Searching group name finds both the Group row and its Tab row.
        model.setQuery("cosmic")
        let matchingHeaders = model.items.compactMap { item -> String? in
            if case .sectionHeader(let title) = item {
                return title
            }
            return nil
        }
        #expect(matchingHeaders.contains("Groups"))
        #expect(matchingHeaders.contains("Tabs"))

        // Searching tab name finds the Tab row with its group subtitle.
        model.setQuery("api-server")
        let tabRow = model.items.compactMap(\.row).first {
            $0.id.hasPrefix("entity.tab.")
        }
        #expect(tabRow?.title == "api-server")
        #expect(tabRow?.subtitle == "cosmic-river")

        // Unmatched query renders empty hint state and clears selection.
        model.setQuery("zzzz-no-such-command")
        #expect(model.selectedIndex == nil)
        if case .hint(let message) = model.items.first {
            #expect(message == "No Results")
        } else {
            Issue.record("Expected No Results hint item")
        }
    }

    @Test func appSectionHasTecolotHelpRowBeforeAboutAndFindsItByKeyword() throws {
        let suiteName = "CommandPaletteHelpRow-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let catalog = CommandPaletteCatalog(
            owner: nil,
            manager: TerminalWindowManager(registry: TerminalSessionRegistry()),
            defaults: defaults
        )
        let model = CommandPaletteModel(catalog: catalog, mru: CommandPaletteMRU(defaults: defaults))
        model.reset()

        // The App section lists Tecolot Help immediately before About.
        let appRowIDs = model.items.compactMap(\.row).map { $0.id }
        let helpIndex = try #require(appRowIDs.firstIndex(of: "cmd.app.help"), "Expected a Tecolot Help row")
        let nextIndex = appRowIDs.index(after: helpIndex)
        try #require(appRowIDs.indices.contains(nextIndex), "Expected About immediately after Tecolot Help")
        #expect(appRowIDs[nextIndex] == "cmd.app.about")
        #expect(model.items.compactMap(\.row).first { $0.id == "cmd.app.help" }?.title == "Tecolot Help")

        // A documentation keyword finds the row.
        model.setQuery("documentation")
        try #require(model.selectedRow?.id == "cmd.app.help")

        var presentationCount = 0
        var dismissals: [Bool] = []
        model.onRequestDismiss = { restoreFocus in
            #expect(presentationCount == 1, "Expected Help to be presented once before dismissal")
            dismissals.append(restoreFocus)
        }

        // Replace the hosted app's presenter only for this synchronous main-actor action.
        do {
            let originalPresentation = HelpPresentation.open
            defer { HelpPresentation.open = originalPresentation }
            HelpPresentation.open = { presentationCount += 1 }
            model.executeSelected()
        }

        #expect(presentationCount == 1)
        #expect(dismissals == [false])
    }

    @Test func scopeStackPushPopAndTwoStageEscape() {
        let fixture = makeFixture()
        defer {
            fixture.controller.closeWindow()
            fixture.defaults.removePersistentDomain(forName: fixture.suiteName)
        }

        let catalog = CommandPaletteCatalog(
            owner: fixture.controller,
            manager: fixture.manager,
            defaults: fixture.defaults
        )
        let model = CommandPaletteModel(catalog: catalog, mru: CommandPaletteMRU(defaults: fixture.defaults))
        var dismissed = false
        model.onRequestDismiss = { _ in
            dismissed = true
        }
        model.reset()

        model.setQuery("Change Group")
        #expect(model.selectedRow?.id == "cmd.group.change")

        // Execute pushes [ Group ] scope.
        model.executeSelected()
        #expect(model.currentScope.chipTitle == "Group")
        #expect(model.query.isEmpty)
        #expect(!model.isAtRoot)

        // Typing inside sub-view then Escape clears query first (stays in scope).
        model.setQuery("abc")
        model.handleEscape()
        #expect(model.query.isEmpty)
        #expect(model.currentScope.chipTitle == "Group")
        #expect(!dismissed)

        // Backspace on empty sub-view pops scope and restores parent query + selection.
        #expect(model.handleBackspaceOnEmpty())
        #expect(model.isAtRoot)
        #expect(model.query == "Change Group")
        #expect(model.selectedRow?.id == "cmd.group.change")

        // Escape clears root query, second Escape dismisses.
        model.handleEscape()
        #expect(model.query.isEmpty)
        #expect(!dismissed)
        model.handleEscape()
        #expect(dismissed)
    }

    @Test func dynamicTogglesAndEnumPickersMutateState() {
        let fixture = makeFixture()
        defer {
            fixture.controller.closeWindow()
            fixture.defaults.removePersistentDomain(forName: fixture.suiteName)
        }

        let catalog = CommandPaletteCatalog(
            owner: fixture.controller,
            manager: fixture.manager,
            defaults: fixture.defaults
        )
        let model = CommandPaletteModel(catalog: catalog, mru: CommandPaletteMRU(defaults: fixture.defaults))
        model.reset()

        // Mute Tab toggles isMuted and flips label to Unmute Tab.
        model.setQuery("Mute Tab")
        #expect(model.selectedRow?.title == "Mute Tab")
        model.executeSelected()
        #expect(fixture.controller.group.selectedTab?.isMuted == true)

        model.reset()
        model.setQuery("Unmute Tab")
        #expect(model.selectedRow?.title == "Unmute Tab")

        // Terminal Padding enum picker writes UserDefaults.
        model.setQuery("Change Terminal Padding")
        model.executeSelected()
        #expect(model.currentScope.chipTitle == "Terminal Padding")
        model.setQuery("Spacious")
        model.executeSelected()
        #expect(
            fixture.defaults.string(forKey: GlobalAppearanceSettings.terminalPaddingKey)
                == GlobalAppearanceSettings.TerminalPadding.spacious.rawValue
        )
    }

    @Test func numericInputValidatesBounds() {
        let fixture = makeFixture()
        defer {
            fixture.controller.closeWindow()
            fixture.defaults.removePersistentDomain(forName: fixture.suiteName)
        }

        let catalog = CommandPaletteCatalog(
            owner: fixture.controller,
            manager: fixture.manager,
            defaults: fixture.defaults
        )
        let model = CommandPaletteModel(catalog: catalog, mru: CommandPaletteMRU(defaults: fixture.defaults))
        var submitted: Double?
        model.reset(initialScope: .numericInput(
            title: "Terminal Font Size",
            rangeText: "8 pt–64 pt",
            hint: "Type a terminal font size",
            min: 8,
            max: 64,
            unit: "pt",
            onSubmit: {
                submitted = $0
            }
        ))

        // Empty shows hint.
        #expect(model.selectedRow == nil)

        // Out of range shows validation hint.
        model.setQuery("200")
        #expect(model.selectedRow == nil)

        // Valid number enables action row and commits value.
        model.setQuery("18")
        #expect(model.selectedRow?.title == "Set Terminal Font Size to 18 pt")
        model.executeSelected()
        #expect(submitted == 18)
    }

    @Test func directoryPickerListsSubdirectoriesAndCompletes() async throws {
        let fixture = makeFixture()
        defer {
            fixture.controller.closeWindow()
            fixture.defaults.removePersistentDomain(forName: fixture.suiteName)
        }

        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("TecolotDirPicker-\(UUID().uuidString)", isDirectory: true)
        let alpha = tempRoot.appendingPathComponent("alpha", isDirectory: true)
        let beta = tempRoot.appendingPathComponent("beta", isDirectory: true)
        try FileManager.default.createDirectory(at: alpha, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: beta, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let catalog = CommandPaletteCatalog(
            owner: fixture.controller,
            manager: fixture.manager,
            defaults: fixture.defaults
        )
        let model = CommandPaletteModel(catalog: catalog, mru: CommandPaletteMRU(defaults: fixture.defaults))
        model.reset(initialScope: .directoryPicker(initialPath: tempRoot.path + "/"))
        await model.directoryLoadTask?.value

        let titles = model.items.compactMap(\.row).map(\.title)
        #expect(titles.contains("alpha"))
        #expect(titles.contains("beta"))

        // Filter to beta: while async load is pending, selection is cleared and Return/Tab ignore stale rows.
        var dismissedDuringPendingLoad = false
        model.onRequestDismiss = { _ in
            dismissedDuringPendingLoad = true
        }
        model.setQuery(tempRoot.path + "/be")
        #expect(model.isDirectoryLoadPending)
        #expect(model.selectedIndex == nil)
        #expect(!model.tabComplete())
        model.execute(at: 1)
        #expect(!dismissedDuringPendingLoad)

        await model.directoryLoadTask?.value
        #expect(!model.isDirectoryLoadPending)
        #expect(model.selectedRow?.title == "beta")
        #expect(model.tabComplete())
        #expect(model.query == beta.path + "/")
    }

    @Test func shellExecutableDetectionAllowsNestedShellsAndRejectsPrograms() {
        #expect(TerminalSessionController.isShellExecutable("-zsh"))
        #expect(TerminalSessionController.isShellExecutable("/bin/bash"))
        #expect(TerminalSessionController.isShellExecutable("/nix/store/abc-bash-5.2/bin/bash"))
        #expect(TerminalSessionController.isShellExecutable("/opt/homebrew/bin/fish"))
        #expect(TerminalSessionController.isShellExecutable("nu"))
        #expect(!TerminalSessionController.isShellExecutable("/usr/bin/vim"))
        #expect(!TerminalSessionController.isShellExecutable("/usr/bin/python3"))
        #expect(!TerminalSessionController.isShellExecutable("node"))
        #expect(!TerminalSessionController.isShellExecutable("less"))
    }

    @Test func aShellRunningAScriptIsNotAtItsPrompt() throws {
        func interactive(_ arguments: String...) -> Bool {
            TerminalSessionController.isInteractiveShell(arguments: arguments)
        }
        #expect(interactive("-zsh"))
        #expect(interactive("bash"))
        #expect(interactive("bash", "--login", "-i"))
        #expect(interactive("bash", "--rcfile", "/tmp/rc"))
        #expect(interactive("zsh", "-o", "vi"))
        #expect(!interactive("bash", "build.sh"))
        #expect(!interactive("/bin/sh", "./configure", "--prefix=/usr"))
        #expect(!interactive("sh", "-c", "sleep 100"))
        #expect(!interactive("bash", "-lc", "make"))
        #expect(!interactive("bash", "--", "script"))
        #expect(!interactive("bash", "-o", "errexit", "script"))

        // The arguments of a live process: a script that waits for input.
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", "read line"]
        process.standardInput = Pipe()
        try process.run()
        defer { process.terminate() }
        let arguments = try #require(TerminalSessionController.processArguments(of: process.processIdentifier))
        #expect(arguments == ["/bin/sh", "-c", "read line"])
        #expect(!TerminalSessionController.isInteractiveShell(processID: process.processIdentifier))
    }

    @Test func relativeDirectoryQueriesResolveAgainstPaneWorkingDirectory() {
        let resolved = CommandPaletteCatalog.resolveDirectoryQuery("Sources", baseDirectory: "/Users/test/project")
        #expect(resolved.searchDir == "/Users/test/project")
        #expect(resolved.filterPrefix == "Sources")
        #expect(resolved.canonicalCurrent == "/Users/test/project/Sources")

        let nested = CommandPaletteCatalog.resolveDirectoryQuery("Sources/", baseDirectory: "/Users/test/project")
        #expect(nested.searchDir == "/Users/test/project/Sources/")
        #expect(nested.filterPrefix.isEmpty)
        #expect(nested.canonicalCurrent == "/Users/test/project/Sources")

        let parent = CommandPaletteCatalog.resolveDirectoryQuery("../other", baseDirectory: "/Users/test/project")
        #expect(parent.searchDir == "/Users/test")
        #expect(parent.filterPrefix == "other")
    }

    @Test func remotePaneDisablesGoToDirectoryAndCdClearsInputLine() {
        let suite = "CommandPaletteRemote-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let manager = TerminalWindowManager(registry: TerminalSessionRegistry())
        var spec = LaunchSpec()
        spec.remoteDestination = "user@example.com"
        spec.persistent = true
        let tab = TerminalTab(spec: spec, startsProcesses: false)
        let group = manager.newGroup(tab: tab)
        let controller = TerminalWindowController(group: group, manager: manager, defaults: defaults)
        defer { controller.closeWindow() }

        #expect(tab.loadedWorkspace?.focusedController?.canChangeDirectory == false)

        let catalog = CommandPaletteCatalog(owner: controller, manager: manager, defaults: defaults)
        let commandIDs = catalog.commandRows().map(\.id)
        #expect(!commandIDs.contains("cmd.tab.goToDirectory"))

        let model = CommandPaletteModel(catalog: catalog, mru: CommandPaletteMRU(defaults: defaults))
        model.reset(initialScope: .directoryPicker(initialPath: nil))
        #expect(model.selectedRow == nil)
        if case .hint(let message) = model.items.first {
            #expect(message.contains("local shell prompt"))
        } else {
            Issue.record("Expected local-shell hint on remote pane")
        }

        // Verify cd command clears partially typed input line and escapes quotes.
        let cmd = CommandPaletteCatalog.formattedChangeDirectoryCommand(for: "/tmp/it's here")
        #expect(cmd == "\u{05}\u{15}cd '/tmp/it'\\''s here'\r")
    }

    @Test func typingGenericTermsSurfacesCommandsAboveManyTabsAndGroups() {
        let fixture = makeFixture()
        defer {
            fixture.controller.closeWindow()
            fixture.defaults.removePersistentDomain(forName: fixture.suiteName)
        }
        // Create 15 extra tabs and 3 extra groups with unrelated names.
        for i in 1...15 {
            let tab = TerminalTab(startsProcesses: false)
            tab.customName = "worker-\(i)"
            fixture.manager.addTab(tab, to: fixture.controller.group)
        }
        for name in ["alpha-work", "beta-work", "gamma-work"] {
            let g = fixture.manager.newGroup(tab: TerminalTab(startsProcesses: false))
            fixture.manager.rename(g, to: name)
        }

        let catalog = CommandPaletteCatalog(
            owner: fixture.controller,
            manager: fixture.manager,
            defaults: fixture.defaults
        )
        let model = CommandPaletteModel(catalog: catalog, mru: CommandPaletteMRU(defaults: fixture.defaults))
        model.reset()

        for term in ["tab", "group", "session", "workspace"] {
            model.setQuery(term)
            let top = model.selectedRow
            #expect(top != nil, "Expected match for '\(term)'")
            #expect(top?.isCommand == true, "Expected command first for '\(term)', got \(top?.title ?? "nil")")
        }
    }

    @Test func selectionMovementSkipsSectionHeaders() {
        let fixture = makeFixture()
        defer {
            fixture.controller.closeWindow()
            fixture.defaults.removePersistentDomain(forName: fixture.suiteName)
        }

        let catalog = CommandPaletteCatalog(
            owner: fixture.controller,
            manager: fixture.manager,
            defaults: fixture.defaults
        )
        let model = CommandPaletteModel(catalog: catalog, mru: CommandPaletteMRU(defaults: fixture.defaults))
        model.reset()

        let start = model.selectedIndex
        #expect(start != nil)
        for _ in 0..<40 {
            model.moveSelection(by: 1)
            if let idx = model.selectedIndex {
                #expect(model.items[idx].isSelectable)
            }
        }
    }

    @Test func themePickerPreviewsOnNavigationAndRevertsOnCancel() {
        let fixture = makeFixture()
        defer {
            fixture.controller.closeWindow()
            fixture.defaults.removePersistentDomain(forName: fixture.suiteName)
        }
        guard
            let pane = fixture.controller.group.selectedTab?.loadedWorkspace?.focusedController,
            AppModel.shared.themes.themes.count >= 2 else {
            return
        }
        pane.applyThemeOverride(nil)
        let catalog = CommandPaletteCatalog(
            owner: fixture.controller,
            manager: fixture.manager,
            defaults: fixture.defaults
        )
        let model = CommandPaletteModel(catalog: catalog, mru: CommandPaletteMRU(defaults: fixture.defaults))
        model.reset()
        model.setQuery("Change Theme")
        model.executeSelected()
        #expect(model.currentScope.chipTitle == "Theme")

        // Arrow navigation triggers live preview.
        model.moveSelection(by: 1)
        #expect(pane.themeOverride != nil)

        // Popping scope without committing reverts to original (nil).
        #expect(model.pop())
        #expect(pane.themeOverride == nil)
    }

    @Test func textSelectionTracksProgrammaticReplacementWithoutOverridingTyping() {
        let fixture = makeFixture()
        defer {
            fixture.controller.closeWindow()
            fixture.defaults.removePersistentDomain(forName: fixture.suiteName)
        }

        let catalog = CommandPaletteCatalog(
            owner: fixture.controller,
            manager: fixture.manager,
            defaults: fixture.defaults
        )
        let model = CommandPaletteModel(catalog: catalog, mru: CommandPaletteMRU(defaults: fixture.defaults))
        model.reset()

        // Programmatic replacement places caret at endIndex.
        model.setQuery("Change Group")
        #expect(model.textSelection == TextSelection(insertionPoint: model.query.endIndex))

        // Interactive typing leaves the user's mid-string caret intact.
        let midIndex = model.query.index(model.query.startIndex, offsetBy: 3)
        let midSelection = TextSelection(insertionPoint: midIndex)
        model.textSelection = midSelection
        model.updateQueryFromTyping("Change")
        #expect(model.textSelection == midSelection)

        // Pushing and popping scope restores parent query and moves caret to endIndex.
        model.setQuery("Change Group")
        model.executeSelected()
        #expect(model.currentScope.chipTitle == "Group")
        #expect(model.textSelection == TextSelection(insertionPoint: model.query.endIndex))

        #expect(model.pop())
        #expect(model.query == "Change Group")
        #expect(model.textSelection == TextSelection(insertionPoint: model.query.endIndex))

        // Clearing query resets caret to start/end of empty string.
        model.clearQuery()
        #expect(model.query.isEmpty)
        #expect(model.textSelection == TextSelection(insertionPoint: model.query.endIndex))
    }

    @Test func hoverIgnoresStationaryPointerUntilPointerMoves() {
        let fixture = makeFixture()
        defer {
            fixture.controller.closeWindow()
            fixture.defaults.removePersistentDomain(forName: fixture.suiteName)
        }

        let catalog = CommandPaletteCatalog(
            owner: fixture.controller,
            manager: fixture.manager,
            defaults: fixture.defaults
        )
        let model = CommandPaletteModel(catalog: catalog, mru: CommandPaletteMRU(defaults: fixture.defaults))
        model.reset()

        let selectable = model.items.indices.filter {
            model.items[$0].isSelectable
        }
        guard selectable.count >= 3 else {
            return
        }
        let initial = model.selectedIndex
        let other = selectable[2]
        #expect(initial != other)

        // Without pointer movement, hover is ignored.
        model.hoverIndex(other)
        #expect(model.selectedIndex == initial)

        // After pointer movement, hover updates selection without incrementing revealCount.
        let revealsBeforeHover = model.revealCount
        model.pointerMoved()
        model.hoverIndex(other)
        #expect(model.selectedIndex == other)
        #expect(model.revealCount == revealsBeforeHover)

        // Keyboard navigation re-arms the stationary-pointer guard and increments revealCount.
        model.moveSelection(by: -1)
        #expect(model.revealCount == revealsBeforeHover + 1)
        let afterKey = model.selectedIndex
        model.hoverIndex(other)
        #expect(model.selectedIndex == afterKey)
    }

    @Test func pageNavigationAndHomeEndMoveSelectionAndScrollAnchors() throws {
        let fixture = makeFixture()
        defer {
            fixture.controller.closeWindow()
            fixture.defaults.removePersistentDomain(forName: fixture.suiteName)
        }

        let catalog = CommandPaletteCatalog(
            owner: fixture.controller,
            manager: fixture.manager,
            defaults: fixture.defaults
        )
        let model = CommandPaletteModel(catalog: catalog, mru: CommandPaletteMRU(defaults: fixture.defaults))
        model.reset()

        let selectable = model.items.indices.filter {
            model.items[$0].isSelectable
        }
        let first = try #require(selectable.first)
        let last = try #require(selectable.last)
        #expect(selectable.count > 15)
        #expect(model.selectedIndex == first)

        // Page Down advances by multiple rows, skips headers, and advances scrollOffsetY.
        let revealsBeforePageDown = model.revealCount
        model.moveSelectionByPage(1)
        let afterFirstPage = try #require(model.selectedIndex)
        #expect(model.items[afterFirstPage].isSelectable)
        #expect(afterFirstPage > first + 1)
        #expect(afterFirstPage < last)
        #expect(model.scrollOffsetY > 0)
        #expect(model.revealCount == revealsBeforePageDown + 1)

        // Page Up returns cleanly to the top of the list.
        model.moveSelectionByPage(-1)
        #expect(model.selectedIndex == first)
        #expect(model.scrollOffsetY == 0)
        #expect(model.revealAnchor == .top)

        // Repeated Page Down reaches and clamps at the last selectable item.
        for _ in 0..<20 {
            model.moveSelectionByPage(1)
        }
        #expect(model.selectedIndex == last)
        #expect(model.revealAnchor == .bottom)

        // Page Up from the bottom steps back onto an earlier page (still selectable).
        model.moveSelectionByPage(-1)
        let afterPageUpFromBottom = try #require(model.selectedIndex)
        #expect(model.items[afterPageUpFromBottom].isSelectable)
        #expect(afterPageUpFromBottom < last)
        #expect(afterPageUpFromBottom > first)

        // Home jumps to first selectable item; repeating it still bumps revealCount so trackpad scroll resets.
        model.selectFirst()
        #expect(model.selectedIndex == first)
        #expect(model.revealAnchor == .top)
        let revealsAfterHome = model.revealCount
        model.updateScrollViewport(offsetY: 300, height: 418)
        model.selectFirst()
        #expect(model.selectedIndex == first)
        #expect(model.scrollOffsetY == 0)
        #expect(model.revealCount == revealsAfterHome + 1)

        // End jumps to last selectable item; repeating it still bumps revealCount so trackpad scroll resets.
        model.selectLast()
        #expect(model.selectedIndex == last)
        #expect(model.revealAnchor == .bottom)
        let revealsAfterEnd = model.revealCount
        model.updateScrollViewport(offsetY: 0, height: 418)
        model.selectLast()
        #expect(model.selectedIndex == last)
        #expect(model.scrollOffsetY > 0)
        #expect(model.revealCount == revealsAfterEnd + 1)

        // Stationary pointer guard is re-armed by page/home/end navigation.
        model.pointerMoved()
        model.selectFirst()
        model.hoverIndex(selectable[2])
        #expect(model.selectedIndex == first)

        // When user scrolled far down with trackpad while first item is selected,
        // Page Down advances from the visible viewport rather than snapping back near the top.
        model.selectFirst()
        model.updateScrollViewport(offsetY: 450, height: 418)
        model.moveSelectionByPage(1)
        let scrolledTarget = try #require(model.selectedIndex)
        #expect(scrolledTarget > afterFirstPage)

        // When selected row is scrolled offscreen above, Page Up never moves selection downward.
        model.selectFirst()
        model.updateScrollViewport(offsetY: 600, height: 418)
        model.moveSelectionByPage(-1)
        #expect(model.selectedIndex == first)
        #expect(model.scrollOffsetY == 0)

        let earlyRow = selectable[3]
        model.selectIndex(earlyRow, triggerPreview: false)
        model.updateScrollViewport(offsetY: 600, height: 418)
        model.moveSelectionByPage(-1)
        let afterOffscreenPageUp = try #require(model.selectedIndex)
        #expect(afterOffscreenPageUp < earlyRow)

        // When selected row is scrolled offscreen below, Page Down never moves selection upward.
        model.selectLast()
        model.updateScrollViewport(offsetY: 0, height: 418)
        model.moveSelectionByPage(1)
        #expect(model.selectedIndex == last)
        #expect(model.scrollOffsetY > 0)

        // Rebuild that preserves a visible selection keeps the observed scroll offset so the next
        // Page Down still scrolls a full page instead of snapping back toward the top.
        model.selectFirst()
        model.moveSelectionByPage(1)
        let midRow = try #require(model.selectedRow)
        let midScrollOffset = model.scrollOffsetY
        model.updateScrollViewport(offsetY: midScrollOffset, height: 418)
        model.rebuild(preferredSelectionID: midRow.id)
        #expect(model.selectedRow?.id == midRow.id)
        #expect(abs(model.scrollOffsetY - midScrollOffset) <= 1)
        model.moveSelectionByPage(1)
        #expect(model.scrollOffsetY > midScrollOffset + 100)

        // Empty / No Results state handles all four operations safely.
        model.setQuery("zzzz-unmatched-query")
        #expect(model.selectedIndex == nil)
        model.moveSelectionByPage(1)
        model.moveSelectionByPage(-1)
        model.selectFirst()
        model.selectLast()
        #expect(model.selectedIndex == nil)
    }
}

// MARK: - Panel UI, Geometry & Keyboard

@MainActor
@Suite(.serialized)
struct CommandPalettePanelTests {
    private final class SpyPresenter: CommandPalettePresenting {
        var isVisible = false
        var presentedScopes: [PaletteScope] = []
        var dismissCount = 0

        func present(
            for controller: TerminalWindowController,
            manager: TerminalWindowManager,
            initialScope: PaletteScope,
            anchor: NSPoint?
        ) {
            isVisible = true
            presentedScopes.append(initialScope)
        }

        func present(
            for quickTerminal: QuickTerminalController,
            manager: TerminalWindowManager,
            initialScope: PaletteScope,
            anchor: NSPoint?
        ) {
            isVisible = true
            presentedScopes.append(initialScope)
        }

        func dismiss(restoreFocus: Bool) {
            isVisible = false
            dismissCount += 1
        }
    }

    @Test func windowControllerWiresCommandPalettePresenter() {
        let suite = "CommandPaletteWire-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let manager = TerminalWindowManager(registry: TerminalSessionRegistry())
        let group = manager.newGroup(tab: TerminalTab(startsProcesses: false))
        let controller = TerminalWindowController(group: group, manager: manager, defaults: defaults)
        let spy = SpyPresenter()
        controller.commandPalettePresenter = spy

        controller.toggleCommandPalette()
        #expect(spy.isVisible)
        #expect(spy.presentedScopes.count == 1)

        controller.openCommandPalette(scope: .directoryPicker(initialPath: nil))
        #expect(spy.presentedScopes.count == 2)
        #expect(spy.presentedScopes.last?.chipTitle == "Go to Directory")

        controller.closeWindow()
        #expect(spy.dismissCount >= 1)
    }

    @Test func panelResizesFromPinnedTopEdgeAndHandlesKeys() throws {
        let suite = "CommandPalettePanel-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let manager = TerminalWindowManager(registry: TerminalSessionRegistry())
        let group = manager.newGroup(tab: TerminalTab(startsProcesses: false))
        let controller = TerminalWindowController(group: group, manager: manager, defaults: defaults)
        controller.window?.setFrame(NSRect(x: 200, y: 200, width: 900, height: 700), display: false)
        defer { controller.closeWindow() }

        let panel = CommandPalettePanel(defaults: defaults)
        panel.present(for: controller, manager: manager, initialScope: .root)
        #expect(panel.isVisible)
        #expect(panel.frame.width == CommandPaletteMetrics.width)

        let initialTopY = panel.frame.maxY
        let initialHeight = panel.frame.height
        #expect(initialHeight == CommandPaletteMetrics.maxHeight)

        // Filtering to empty shrinks panel height while keeping top edge pinned.
        panel.activeModel?.setQuery("zzzz-unmatched-query")
        #expect(panel.frame.height < initialHeight)
        #expect(abs(panel.frame.maxY - initialTopY) <= 1)

        // Pressing Escape clears query, second Escape dismisses.
        let esc = try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: panel.windowNumber, context: nil, characters: "\u{1B}",
            charactersIgnoringModifiers: "\u{1B}", isARepeat: false, keyCode: 53
        ))
        #expect(panel.handleKeyDown(esc))
        #expect(panel.activeModel?.query == "")
        #expect(panel.isVisible)

        #expect(panel.handleKeyDown(esc))
        #expect(!panel.isVisible)
    }

    @Test func panelConsumesTabShiftTabCmdShiftGAndToolbarMouseUpToggle() throws {
        let suite = "CommandPaletteKeys-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let manager = TerminalWindowManager(registry: TerminalSessionRegistry())
        let group = manager.newGroup(tab: TerminalTab(startsProcesses: false))
        let controller = TerminalWindowController(group: group, manager: manager, defaults: defaults)
        defer { controller.closeWindow() }

        let panel = CommandPalettePanel(defaults: defaults)
        panel.present(for: controller, manager: manager, initialScope: .root)
        #expect(panel.isVisible)

        // Tab with nothing to complete and Shift-Tab are always consumed so focus stays in the search field.
        let tab = try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: panel.windowNumber, context: nil, characters: "\t",
            charactersIgnoringModifiers: "\t", isARepeat: false, keyCode: 48
        ))
        let shiftTab = try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [.shift], timestamp: 0,
            windowNumber: panel.windowNumber, context: nil, characters: "\u{19}",
            charactersIgnoringModifiers: "\t", isARepeat: false, keyCode: 48
        ))
        #expect(panel.handleKeyDown(tab))
        #expect(panel.handleKeyDown(shiftTab))

        // ⇧⌘G switches open palette straight into Go to Directory, and pressing it again closes.
        let cmdShiftG = try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [.command, .shift], timestamp: 0,
            windowNumber: panel.windowNumber, context: nil, characters: "G",
            charactersIgnoringModifiers: "g", isARepeat: false, keyCode: 5
        ))
        #expect(panel.handleKeyDown(cmdShiftG))
        #expect(panel.activeModel?.currentScope.chipTitle == "Go to Directory")
        #expect(panel.handleKeyDown(cmdShiftG))
        #expect(!panel.isVisible)

        // Toolbar button mouse-down dismissal suppresses reopen on the paired mouse-up (even 150ms later),
        // but a new click gesture (different eventNumber) is not suppressed.
        let winNum = controller.window?.windowNumber ?? 1
        let down = try #require(NSEvent.mouseEvent(
            with: .leftMouseDown, location: .zero, modifierFlags: [], timestamp: 100.0,
            windowNumber: winNum, context: nil, eventNumber: 42, clickCount: 1, pressure: 1
        ))
        let pairedUp = try #require(NSEvent.mouseEvent(
            with: .leftMouseUp, location: .zero, modifierFlags: [], timestamp: 100.15,
            windowNumber: winNum, context: nil, eventNumber: 42, clickCount: 1, pressure: 0
        ))
        let nextUp = try #require(NSEvent.mouseEvent(
            with: .leftMouseUp, location: .zero, modifierFlags: [], timestamp: 100.5,
            windowNumber: winNum, context: nil, eventNumber: 43, clickCount: 1, pressure: 0
        ))
        panel.recordClickDismissal(from: down)
        #expect(panel.shouldSuppressReopen(for: pairedUp))
        #expect(!panel.shouldSuppressReopen(for: nextUp))
    }

    @Test func livePanelPlacesCaretAtEndInFieldEditorForDirectoryScope() async throws {
        let suite = "CommandPaletteLiveCaret-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let manager = TerminalWindowManager(registry: TerminalSessionRegistry())
        let group = manager.newGroup(tab: TerminalTab(startsProcesses: false))
        let controller = TerminalWindowController(group: group, manager: manager, defaults: defaults)
        controller.window?.setFrame(NSRect(x: 200, y: 200, width: 900, height: 700), display: false)
        controller.window?.makeKeyAndOrderFront(nil)
        defer { controller.closeWindow() }

        let panel = CommandPalettePanel(defaults: defaults)
        defer { panel.dismiss(restoreFocus: false) }

        let dirPath = "/tmp/"
        panel.present(for: controller, manager: manager, initialScope: .directoryPicker(initialPath: dirPath))
        panel.makeKeyAndOrderFront(nil)

        let deadline = Date().addingTimeInterval(0.6)
        while Date() < deadline {
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01))
            if let editor = panel.firstResponder as? NSTextView, editor.selectedRange() == NSRange(location: dirPath.utf16.count, length: 0) {
                break
            }
            try? await Task.sleep(for: .milliseconds(10))
        }

        if let editor = panel.firstResponder as? NSTextView {
            #expect(editor.selectedRange() == NSRange(location: dirPath.utf16.count, length: 0))
        }
        #expect(panel.activeModel?.textSelection == TextSelection(insertionPoint: dirPath.endIndex))
    }

    @Test func panelHandlesPageUpPageDownHomeAndEndKeys() async throws {
        let suite = "CommandPalettePaging-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let manager = TerminalWindowManager(registry: TerminalSessionRegistry())
        let group = manager.newGroup(tab: TerminalTab(startsProcesses: false))
        let controller = TerminalWindowController(group: group, manager: manager, defaults: defaults)
        controller.window?.setFrame(NSRect(x: 200, y: 200, width: 900, height: 700), display: false)
        controller.window?.makeKeyAndOrderFront(nil)
        defer { controller.closeWindow() }

        let panel = CommandPalettePanel(defaults: defaults)
        defer { panel.dismiss(restoreFocus: false) }

        panel.present(for: controller, manager: manager, initialScope: .root)
        panel.makeKeyAndOrderFront(nil)

        let model = try #require(panel.activeModel)
        let selectable = model.items.indices.filter {
            model.items[$0].isSelectable
        }
        let first = try #require(selectable.first)
        let last = try #require(selectable.last)
        #expect(model.selectedIndex == first)

        func makeKeyEvent(
            keyCode: UInt16,
            characters: String,
            modifiers: NSEvent.ModifierFlags = [.function]
        ) throws -> NSEvent {
            try #require(NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: modifiers,
                timestamp: 0,
                windowNumber: panel.windowNumber,
                context: nil,
                characters: characters,
                charactersIgnoringModifiers: characters,
                isARepeat: false,
                keyCode: keyCode
            ))
        }

        let pageDown = try makeKeyEvent(keyCode: 121, characters: "\u{F72D}")
        let pageUp = try makeKeyEvent(keyCode: 116, characters: "\u{F72C}")
        let home = try makeKeyEvent(keyCode: 115, characters: "\u{F729}")
        let end = try makeKeyEvent(keyCode: 119, characters: "\u{F72B}")
        let shiftHome = try makeKeyEvent(keyCode: 115, characters: "\u{F729}", modifiers: [.function, .shift])

        func waitUntil(_ condition: () -> Bool) async {
            let deadline = Date().addingTimeInterval(0.6)
            while Date() < deadline {
                RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01))
                if condition() {
                    return
                }
                try? await Task.sleep(for: .milliseconds(10))
            }
        }

        // Allow SwiftUI ScrollView initial layout pass.
        await waitUntil {
            model.viewportHeight > 0
        }
        #expect(model.viewportHeight > 0)

        // Page Down moves down a page and actually scrolls the ScrollView.
        #expect(panel.handleKeyDown(pageDown))
        let afterPageDown = try #require(model.selectedIndex)
        #expect(afterPageDown > first + 1)
        await waitUntil {
            model.observedScrollOffsetY > 100
        }
        let pageDownOffset = model.observedScrollOffsetY
        #expect(pageDownOffset > 100)

        // Page Up returns to the top of the ScrollView.
        #expect(panel.handleKeyDown(pageUp))
        #expect(model.selectedIndex == first)
        await waitUntil {
            model.observedScrollOffsetY <= 1
        }
        #expect(model.observedScrollOffsetY <= 1)

        // End jumps to the bottom of the list and scrolls further down than a single page.
        #expect(panel.handleKeyDown(end))
        #expect(model.selectedIndex == last)
        await waitUntil {
            model.observedScrollOffsetY > pageDownOffset
        }
        #expect(model.observedScrollOffsetY > pageDownOffset)

        // Home jumps back to the first item and scrolls to the very top.
        #expect(panel.handleKeyDown(home))
        #expect(model.selectedIndex == first)
        await waitUntil {
            model.observedScrollOffsetY <= 1
        }
        #expect(model.observedScrollOffsetY <= 1)

        // Modified variants (such as Shift+Home) are not intercepted.
        #expect(!panel.handleKeyDown(shiftHome))

        // Home and End pass through to the text field in text-entry scopes (e.g. Go to Directory, Rename),
        // while Page Up / Page Down remain handled for list scrolling.
        model.reset(initialScope: .directoryPicker(initialPath: "/tmp/"))
        #expect(!panel.handleKeyDown(home))
        #expect(!panel.handleKeyDown(end))
        #expect(panel.handleKeyDown(pageDown))
        #expect(panel.handleKeyDown(pageUp))

        model.reset(initialScope: .textInput(
            title: "Rename Tab",
            placeholder: "Tab name…",
            initialText: "api-server",
            emptyActionTitle: nil,
            submitActionPrefix: "Rename to",
            onSubmit: { _ in },
            onEmptyAction: nil
        ))
        #expect(!panel.handleKeyDown(home))
        #expect(!panel.handleKeyDown(end))

        // Keys are still consumed cleanly when the list has no results.
        model.reset(initialScope: .root)
        model.setQuery("zzzz-unmatched-query")
        #expect(model.selectedIndex == nil)
        #expect(panel.handleKeyDown(pageDown))
        #expect(panel.handleKeyDown(pageUp))
        #expect(panel.handleKeyDown(home))
        #expect(panel.handleKeyDown(end))
        #expect(model.selectedIndex == nil)
    }
}
