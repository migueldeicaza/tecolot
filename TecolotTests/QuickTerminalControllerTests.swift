import AppKit
import Foundation
import Testing
@testable import Tecolot

@MainActor
private final class MockHotkeyManager: GlobalHotkeyManaging {
    var onHotKeyPressed: (() -> Void)?
    var lastRegistrationError: String?
    private(set) var registered: QuickTerminalHotkey?
    private(set) var isSuspended = false

    @discardableResult
    func register(_ hotkey: QuickTerminalHotkey?) -> OSStatus {
        registered = hotkey
        return noErr
    }

    func unregister() {
        registered = nil
    }

    func setSuspended(_ suspended: Bool, reason: String) {
        isSuspended = suspended
    }
}

@MainActor
@Suite("QuickTerminalController", .serialized)
struct QuickTerminalControllerTests {
    private func makeFixture(
        animationStyle: String = "off",
        confirmClose: (@MainActor @Sendable ([TerminalSessionController], String, NSWindow?, @escaping () -> Void) -> Void)? = nil,
        runningLocalSessions: (@MainActor @Sendable () -> Set<String>)? = nil,
        inUsePersistentSessions: (@MainActor @Sendable (String?) -> Set<String>)? = nil,
        blockingModalCheck: (@MainActor @Sendable (QuickTerminalPanel?) -> Bool)? = nil
    ) -> (
        controller: QuickTerminalController,
        manager: TerminalWindowManager,
        defaults: UserDefaults,
        hotkeys: MockHotkeyManager
    ) {
        let suite = "com.tirania.Tecolot.tests.qtcontroller.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        defaults.set(animationStyle, forKey: TabStripPreferences.animationStyleKey)

        let manager = TerminalWindowManager(registry: .shared)
        let hotkeys = MockHotkeyManager()
        let controller = QuickTerminalController(
            defaults: defaults,
            manager: manager,
            hotkeyManager: hotkeys,
            startsProcesses: false,
            confirmClose: confirmClose,
            runningLocalSessions: runningLocalSessions,
            inUsePersistentSessions: inUsePersistentSessions,
            blockingModalCheck: blockingModalCheck
        )
        return (controller, manager, defaults, hotkeys)
    }

    @Test func lazyCreationListsQuickTerminalInGroupsAndExcludesAutomaticFallback() throws {
        let (controller, manager, _, _) = makeFixture()
        defer { controller.closeActiveTab() }

        #expect(!controller.isVisible)
        #expect(!controller.hasLiveSession)
        #expect(manager.quickTerminalGroup == nil)
        #expect(manager.groups.isEmpty)

        controller.toggle()
        #expect(controller.isVisible)
        #expect(controller.hasLiveSession)
        #expect(controller.panel?.rootView.slideContainer.layer?.maskedCorners == QuickTerminalLayout.allCorners)
        #expect(controller.panel?.rootView.slideContainer.layer?.cornerCurve == .continuous)
        #expect(controller.panel?.rootView.slideContainer.layer?.cornerRadius == QuickTerminalLayout.comfortableCornerRadius)

        let qtGroup = try #require(manager.quickTerminalGroup)
        #expect(qtGroup.isQuickTerminal)
        #expect(qtGroup.name == "Quick Terminal")
        // Listed in manager.groups (sidebar, group switcher, Command Palette) and activityGroups.
        #expect(manager.groups.contains { $0 === qtGroup })
        #expect(manager.activityGroups.contains { $0 === qtGroup })
        // Excluded from automatic Dock-reopen fallback when hidden in the background.
        qtGroup.lastShownAt = Date()
        #expect(manager.mostRecentBackgroundGroup == nil)

        let pane = try #require(controller.focusedController)
        #expect(TerminalSessionRegistry.shared.allControllers.contains { $0 === pane })
        #expect(manager.group(containing: pane) === qtGroup)
    }

    @Test func commandWAndCloseWindowKeepGroupAliveAndRetriggerFetchesSameTerminal() throws {
        let (controller, manager, _, _) = makeFixture()
        defer { controller.closeActiveTab() }

        controller.show()
        let originalTab = try #require(controller.activeTab)
        let originalPane = try #require(controller.focusedController)

        // ⌘W on the last pane matches Rex: hides the panel without killing the shell.
        originalPane.requestClose()
        #expect(!controller.isVisible)
        #expect(controller.hasLiveSession)
        #expect(manager.quickTerminalGroup?.selectedTab === originalTab)
        // Host view remains mounted across orderOut so surface.window stays valid.
        #expect(originalPane.surface?.window === controller.panel)
        // Hidden pane must not count as shown or inspect processes.
        #expect(!originalPane.isProgramTabShown)
        #expect(originalTab.loadedWorkspace?.needsProcessInspection == false)
        // Regression test: hidden Quick Terminal pane remains tracked in TerminalSessionRegistry.
        #expect(TerminalSessionRegistry.shared.allControllers.contains { $0 === originalPane })

        // Re-triggering fetches the exact same tab/pane back from the group.
        controller.toggle()
        #expect(controller.isVisible)
        #expect(controller.activeTab === originalTab)
        #expect(controller.focusedController === originalPane)

        // ⇧⌘W (Close Window) also keeps the live terminal intact in the group.
        controller.closeWindow()
        #expect(!controller.isVisible)
        #expect(controller.hasLiveSession)
        #expect(manager.quickTerminalGroup?.selectedTab === originalTab)
    }

    @Test func manualSidebarOpenShowsRegularWindowAndHotkeyBlanksItAndReturnsOnHide() throws {
        let (controller, manager, defaults, _) = makeFixture()
        defer { controller.closeActiveTab() }

        defaults.set(QuickTerminalStyleMode.custom.rawValue, forKey: QuickTerminalSettings.styleModeKey)
        defaults.set(0.75, forKey: QuickTerminalSettings.customBackgroundOpacityKey)
        controller.start()

        controller.show()
        let qtGroup = try #require(manager.quickTerminalGroup)
        let tab = try #require(controller.activeTab)
        let pane = try #require(controller.focusedController)
        #expect(abs(pane.effectiveBackgroundOpacity - 0.75) < 0.001)

        // User manually clicks "Quick Terminal" in the sidebar -> dismisses overlay, clears
        // overlay opacity override, and opens it as a regular TerminalWindowController window.
        let owner = try #require(manager.openWindow(group: qtGroup) as? TerminalWindowController)
        defer { manager.closeWindow(owner) }
        #expect(!controller.isVisible)
        #expect(manager.borrowedQuickTerminalTabID == nil)
        #expect(tab.hostView.superview === owner.window?.contentView)
        #expect(abs(pane.effectiveBackgroundOpacity - pane.profile.backgroundOpacity) < 0.001)

        // User presses the Quick Terminal hotkey while the regular window is open ->
        // blanks the regular window's display and pops the terminal up in QuickTerminalPanel.
        controller.toggle()
        #expect(controller.isVisible)
        #expect(manager.borrowedQuickTerminalTabID == tab.id)
        #expect(tab.hostView.superview === controller.panel?.rootView.hostContainer)
        #expect(tab.hostView.windowCardInsets == nil)
        #expect(tab.hostView.visibleCards.allSatisfy { !$0.integratedWindowHeader && $0.windowLeadingInset == 0 })
        #expect(controller.panel?.rootView.slideContainer.layer?.maskedCorners == QuickTerminalLayout.allCorners)
        #expect(controller.panel?.rootView.slideContainer.layer?.cornerCurve == .continuous)
        #expect(controller.panel?.rootView.slideContainer.layer?.cornerRadius == QuickTerminalLayout.cornerRadius)
        #expect(abs(pane.effectiveBackgroundOpacity - 0.75) < 0.001)

        // User dismisses Quick Terminal (⌘W / toggle) -> un-blanks the regular window and
        // returns tab.hostView seamlessly back to the regular window.
        controller.requestCloseLastPane()
        #expect(!controller.isVisible)
        #expect(manager.borrowedQuickTerminalTabID == nil)
        #expect(tab.hostView.superview === owner.window?.contentView)
        #expect(abs(pane.effectiveBackgroundOpacity - pane.profile.backgroundOpacity) < 0.001)
    }

    @Test func lastPaneCloseClearsGroupAndNextTriggerStartsFresh() throws {
        let (controller, manager, _, _) = makeFixture()
        defer { controller.closeActiveTab() }

        controller.show()
        let firstPane = try #require(controller.focusedController)
        let workspace = try #require(controller.activeWorkspace)

        // Split pane -> closing one pane keeps Quick Terminal open.
        workspace.split(firstPane, direction: .right)
        #expect(workspace.paneCount == 2)
        #expect(workspace.close(firstPane))
        #expect(controller.isVisible)
        #expect(workspace.paneCount == 1)

        // Closing the last pane invokes workspace.onCloseLastPane -> hides panel and empties group.
        let lastPane = try #require(controller.focusedController)
        var profile = lastPane.profile
        profile.whenShellExits = .closeWindow
        lastPane.applyProfile(profile)
        lastPane.processTerminated(source: nil, exitCode: 0)

        #expect(!controller.isVisible)
        #expect(!controller.hasLiveSession)
        #expect(manager.quickTerminalGroup == nil)

        // Next trigger creates a fresh terminal.
        controller.show()
        let nextPane = try #require(controller.focusedController)
        #expect(nextPane !== lastPane)
    }

    @Test func revealRoutesThroughQuickTerminalController() throws {
        let (controller, _, _, _) = makeFixture()
        defer { controller.closeActiveTab() }

        controller.show()
        let pane = try #require(controller.focusedController)
        controller.hide(restoreFocus: false)
        #expect(!controller.isVisible)

        pane.reveal()
        #expect(controller.isVisible)
    }

    @Test func opacityOverrideSurvivesPreviewSliderAndCopiesToSplits() throws {
        let (controller, _, defaults, _) = makeFixture()
        defer { controller.closeActiveTab() }

        defaults.set(QuickTerminalStyleMode.custom.rawValue, forKey: QuickTerminalSettings.styleModeKey)
        defaults.set(0.72, forKey: QuickTerminalSettings.customBackgroundOpacityKey)
        controller.start()
        controller.show()

        let first = try #require(controller.focusedController)
        #expect(abs(first.effectiveBackgroundOpacity - 0.72) < 0.001)

        // Dragging and releasing the Settings profile opacity preview slider must not clear the override.
        first.previewBackgroundOpacity(0.50)
        #expect(abs(first.effectiveBackgroundOpacity - 0.50) < 0.001)
        first.previewBackgroundOpacity(nil)
        #expect(abs(first.effectiveBackgroundOpacity - 0.72) < 0.001)

        // New splits inherit the Quick Terminal's custom opacity override.
        let workspace = try #require(controller.activeWorkspace)
        workspace.split(first, direction: .right)
        let second = try #require(workspace.controllers.first { $0 !== first })
        #expect(abs(second.effectiveBackgroundOpacity - 0.72) < 0.001)
    }

    @Test func inactiveAppFocusAndRemotePromptEligibility() {
        let panel = QuickTerminalPanel()
        let regular = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 300, height: 200),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        panel.orderFrontRegardless()
        defer { panel.orderOut(nil) }

        // While app is inactive, a visible key QuickTerminalPanel IS interactive,
        // whereas a regular window is NOT.
        #expect(AppFocusState.isInteractive(panel, keyWindow: panel, appActive: false))
        #expect(!AppFocusState.isInteractive(regular, keyWindow: regular, appActive: false))
        #expect(AppFocusState.isInteractive(regular, keyWindow: regular, appActive: true))

        // RemoteAppActivity permits prompts for a link observed by a key QuickTerminalPanel
        // without enabling prompts for background regular-window links.
        let activity = RemoteAppActivity()
        let qtToken = NSObject()
        let bgToken = NSObject()
        let qtID = ObjectIdentifier(qtToken)
        let bgID = ObjectIdentifier(bgToken)

        activity.set(false)
        activity.setVisibleLinks([qtID, bgID])
        activity.setInteractiveNonActivatingLinks([qtID])

        #expect(activity.canPrompt(link: qtID))
        #expect(!activity.canPrompt(link: bgID))

        // Clearing interactive non-activating links disables it while app remains inactive.
        activity.setInteractiveNonActivatingLinks([])
        #expect(!activity.canPrompt(link: qtID))
    }

    @Test func frontTerminalWindowExcludesQuickTerminalPanel() {
        let panel = QuickTerminalPanel()
        let regular = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 300, height: 200),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        #expect(WindowOpener.frontTerminalWindow(in: [panel]) == nil)
        #expect(WindowOpener.frontTerminalWindow(in: [panel, regular]) == nil)
    }

    @Test func toggleFromCommandPaletteHidesWhenVisible() {
        let (controller, _, _, _) = makeFixture()
        defer { controller.closeActiveTab() }

        controller.toggleFromCommandPalette()
        #expect(controller.isVisible)
        controller.toggleFromCommandPalette()
        #expect(!controller.isVisible)
    }

    @Test func restartSessionRequiresConfirmationAndStaleRestartPromptCannotCloseNewSession() throws {
        var pendingCallbacks: [() -> Void] = []
        var promptTitles: [String] = []
        let (controller, _, _, _) = makeFixture(confirmClose: { _, title, _, close in
            promptTitles.append(title)
            pendingCallbacks.append(close)
        })
        defer { controller.closeActiveTab() }

        controller.show()
        let firstTab = try #require(controller.activeTab)

        // Item 1: Restart must consult confirmClose before killing the active session.
        controller.restartSession()
        #expect(promptTitles == ["Restart Quick Terminal?"])
        #expect(controller.activeTab === firstTab)

        // Item 3: A second restart prompt opened for firstTab must be ignored after firstTab
        // has already been replaced.
        controller.restartSession()
        #expect(promptTitles == ["Restart Quick Terminal?", "Restart Quick Terminal?"])
        let firstConfirm = pendingCallbacks[0]
        let staleConfirm = pendingCallbacks[1]

        firstConfirm()
        let secondTab = try #require(controller.activeTab)
        #expect(secondTab !== firstTab)

        // Answering the stale prompt from firstTab must NOT restart secondTab.
        staleConfirm()
        #expect(controller.activeTab === secondTab)
        #expect(controller.isVisible)
    }

    @Test func hostChangeWithoutRestartSavesUnderLaunchedHostNotNewHost() throws {
        let (controller, _, defaults, _) = makeFixture()
        defer { controller.closeActiveTab() }

        QuickTerminalSettings.storeHost(.remote("dev@host-a"), defaults: defaults)
        controller.start()
        controller.show()

        // Switch Host in Settings to host-b without restarting the running host-a session.
        QuickTerminalSettings.storeHost(.remote("dev@host-b"), defaults: defaults)
        // Re-read settings via a fresh controller simulating quit + relaunch.
        controller.persistPersistentTabIfNeeded()

        let saved = try #require(QuickTerminalSettings.loadSavedTab(defaults: defaults))
        #expect(saved.host == .remote("dev@host-a"))

        // Next launch configured for host-b must NOT reconnect to host-a's saved tab.
        let relaunched = QuickTerminalController(
            defaults: defaults,
            manager: TerminalWindowManager(registry: .shared),
            hotkeyManager: MockHotkeyManager(),
            startsProcesses: false
        )
        let spec = relaunched.makeLaunchSpecForNextSession()
        #expect(spec.restoredTab == nil)
        #expect(spec.remoteDestination == "dev@host-b")
    }

    @Test func localHostWithPersistentProfileSavesAndRestoresWithoutDoubleAttach() throws {
        let suite = "com.tirania.Tecolot.tests.qtpersist.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)

        // Item 4: Host == .local with a persistent pane saved under .local.
        let paneA = RestorePane(id: UUID(), kind: .persistent, sessionID: "sess-a")
        let paneB = RestorePane(id: UUID(), kind: .persistent, sessionID: "sess-b")
        let saved = QuickTerminalSavedTab(
            host: .local,
            tab: RestoreTab(root: .split(.vertical, fraction: 0.5, first: .pane(paneA), second: .pane(paneB))),
            savedAt: Date()
        )
        QuickTerminalSettings.storeSavedTab(saved, defaults: defaults)

        // Item 5: sess-a is already attached in another window; only sess-b should be restored.
        let partialRestore = QuickTerminalController(
            defaults: defaults,
            manager: TerminalWindowManager(registry: .shared),
            hotkeyManager: MockHotkeyManager(),
            startsProcesses: false,
            runningLocalSessions: { ["sess-a", "sess-b"] },
            inUsePersistentSessions: { _ in ["sess-a"] }
        )
        let partialSpec = partialRestore.makeLaunchSpecForNextSession()
        let restoredPanes = try #require(partialSpec.restoredTab?.tab.root.panes)
        #expect(restoredPanes.map(\.sessionID) == ["sess-b"])

        // When ALL saved sessions are already in use elsewhere, fall back to a fresh spec.
        QuickTerminalSettings.storeSavedTab(saved, defaults: defaults)
        let allClaimed = QuickTerminalController(
            defaults: defaults,
            manager: TerminalWindowManager(registry: .shared),
            hotkeyManager: MockHotkeyManager(),
            startsProcesses: false,
            runningLocalSessions: { ["sess-a", "sess-b"] },
            inUsePersistentSessions: { _ in ["sess-a", "sess-b"] }
        )
        let freshSpec = allClaimed.makeLaunchSpecForNextSession()
        #expect(freshSpec.restoredTab == nil)
        #expect(QuickTerminalSettings.loadSavedTab(defaults: defaults) == nil)
    }

    @Test func focusLossMidSlideAndInterruptedAnimationStillHideCleanly() {
        // Use animated mode ("natural") so show() is mid-transition when resignKey fires.
        let (controller, _, _, _) = makeFixture(animationStyle: "natural")
        defer { controller.closeActiveTab() }

        // Item 6: Losing focus while sliding in must hide the panel immediately.
        controller.show()
        #expect(controller.isVisible)
        controller.handlePanelDidResignKey()
        #expect(!controller.isVisible)

        // Item 7: Re-showing while an out-animation is still in flight and then losing focus
        // must never leave visibility transition stuck.
        controller.show()
        #expect(controller.isVisible)
        controller.hide(restoreFocus: false)
        controller.show()
        #expect(controller.isVisible)
        controller.handlePanelDidResignKey()
        #expect(!controller.isVisible)
    }

    @Test func restorablePreviousWindowSkipsTransientPanels() {
        let regular = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 400, height: 300),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        let transientPanel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 300, height: 200),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        regular.addChildWindow(transientPanel, ordered: .above)
        defer { regular.removeChildWindow(transientPanel) }

        #expect(QuickTerminalController.restorablePreviousWindow(keyWindow: transientPanel, mainWindow: regular) === regular)
        #expect(QuickTerminalController.restorablePreviousWindow(keyWindow: regular, mainWindow: regular) === regular)
        #expect(QuickTerminalController.restorablePreviousWindow(keyWindow: QuickTerminalPanel(), mainWindow: nil) == nil)
    }

    @Test func panelPropertiesStayTransparentCanHideFalseAndUsesWindowBackdrop() throws {
        let (controller, _, _, _) = makeFixture()
        defer { controller.closeActiveTab() }

        controller.show()
        let panel = try #require(controller.panel)
        let host = try #require(controller.activeTab?.loadedHostView)

        // Item 10: Panel survives ⌘H (NSApp.hide).
        #expect(panel.canHide == false)
        // Item 12: Host defers backdrop drawing to the panel's single chromeBackdrop.
        #expect(host.usesWindowBackdrop == true)
        // Item 11: TerminalWindowTransparency must never turn QuickTerminalPanel opaque.
        TerminalWindowTransparency.apply(to: panel, isEnabled: false)
        #expect(panel.isOpaque == false)
        #expect(panel.backgroundColor == .clear)
    }

    @Test func toggleAndHideRefuseToHidePanelWithAttachedSheet() {
        final class Flag { var value = true }
        let hasSheet = Flag()
        let (controller, _, _, _) = makeFixture(blockingModalCheck: { _ in hasSheet.value })
        defer { controller.closeActiveTab() }

        controller.show()
        #expect(controller.isVisible)

        controller.toggle()
        #expect(controller.isVisible)
        controller.toggleFromCommandPalette()
        #expect(controller.isVisible)
        controller.closeWindow()
        #expect(controller.isVisible)
        controller.hide(restoreFocus: false)
        #expect(controller.isVisible)

        // Once the sheet closes, hiding works again.
        hasSheet.value = false
        controller.hide(restoreFocus: false)
        #expect(!controller.isVisible)
    }

    @Test(.enabled(
        if: ProcessInfo.processInfo.environment["TECOLOT_KEYBOARD_SHEET_TEST"] == "1",
        "Run this real-sheet test in isolation with TEST_RUNNER_TECOLOT_KEYBOARD_SHEET_TEST=1"
    ))
    func realRestartConfirmationSheetIsDismissedOnShellExitAndSecondRestart() throws {
        // Use the real TabCloseConfirmation.present(required: true, ...) so a real NSAlert
        // sheet attaches to QuickTerminalPanel.
        let (controller, _, _, _) = makeFixture(confirmClose: { _, title, window, close in
            TabCloseConfirmation.present(required: true, title: title, in: window, close: close)
        })
        defer { controller.closeActiveTab() }

        func drainRunLoop(timeout: TimeInterval = 2.0, until condition: () -> Bool) {
            let deadline = Date(timeIntervalSinceNow: timeout)
            while !condition(), Date() < deadline {
                RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.01))
            }
        }

        controller.show()
        let panel = try #require(controller.panel)
        let firstTab = try #require(controller.activeTab)
        let firstPane = try #require(controller.focusedController)

        // Open a real restart-confirmation sheet on the Quick Terminal panel.
        controller.restartSession(confirmingIn: panel)
        let sheet = try #require(panel.attachedSheet)

        // While the real sheet is attached, toggle/closeWindow/hide must NOT hide the panel.
        controller.toggle()
        #expect(controller.isVisible)
        controller.closeWindow()
        #expect(controller.isVisible)
        controller.hide(restoreFocus: false)
        #expect(controller.isVisible)
        #expect(panel.attachedSheet === sheet)

        // Simulate shell exit while the restart prompt is still up: teardown must end the sheet
        // so no stale prompt lingers on the panel.
        var profile = firstPane.profile
        profile.whenShellExits = .closeWindow
        firstPane.applyProfile(profile)
        firstPane.processTerminated(source: nil, exitCode: 0)

        drainRunLoop { panel.attachedSheet == nil }
        #expect(panel.attachedSheet == nil)
        #expect(!controller.isVisible)

        // Re-open, attach a restart sheet on the panel, then confirm restart from a separate
        // Settings window: verify the stale tracked sheet on the panel is dismissed cleanly.
        controller.show()
        let secondTab = try #require(controller.activeTab)
        #expect(secondTab !== firstTab)
        controller.restartSession(confirmingIn: panel)
        let secondSheet = try #require(panel.attachedSheet)
        #expect(panel.attachedSheet === secondSheet)

        let settingsWindow = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 240),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        settingsWindow.orderFront(nil)
        defer { settingsWindow.orderOut(nil) }

        controller.restartSession(confirmingIn: settingsWindow)
        let restartSheet = try #require(settingsWindow.attachedSheet)
        settingsWindow.endSheet(restartSheet, returnCode: .alertFirstButtonReturn)

        drainRunLoop {
            panel.attachedSheet == nil && settingsWindow.attachedSheet == nil && controller.activeTab !== secondTab
        }
        #expect(panel.attachedSheet == nil)
        #expect(settingsWindow.attachedSheet == nil)
        #expect(controller.activeTab != nil && controller.activeTab !== secondTab)
        #expect(controller.isVisible)
    }

    @Test(.enabled(
        if: ProcessInfo.processInfo.environment["TECOLOT_KEYBOARD_SHEET_TEST"] == "1",
        "Run this real-sheet test in isolation with TEST_RUNNER_TECOLOT_KEYBOARD_SHEET_TEST=1"
    ))
    func restartDoesNotDismissUnrelatedSheetOnPanel() throws {
        // Simulate a non-confirming restart (no local process running) while an unrelated
        // sheet (such as a shared RemoteHosts SSH sign-in prompt) is attached to the panel.
        let (controller, _, _, _) = makeFixture(confirmClose: { _, _, _, close in
            close()
        })
        defer { controller.closeActiveTab() }

        controller.show()
        let panel = try #require(controller.panel)
        let originalTab = try #require(controller.activeTab)

        let unrelatedSheet = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 220, height: 110),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        panel.beginSheet(unrelatedSheet)
        defer {
            if panel.attachedSheet === unrelatedSheet {
                panel.endSheet(unrelatedSheet, returnCode: .cancel)
                let deadline = Date(timeIntervalSinceNow: 2.0)
                while panel.attachedSheet != nil, Date() < deadline {
                    RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.01))
                }
            }
        }

        #expect(panel.attachedSheet === unrelatedSheet)
        controller.restartSession()

        // Restart replaced the tab, but left the unrelated sheet intact.
        #expect(controller.activeTab != nil && controller.activeTab !== originalTab)
        #expect(panel.attachedSheet === unrelatedSheet)
    }

    @Test func appShortcutRecorderSuspendsAndResumesGlobalHotkey() {
        let manager = GlobalHotkeyManager.shared
        let store = AppShortcutStore(defaults: UserDefaults(suiteName: "com.tirania.Tecolot.tests.recorder.\(UUID().uuidString)")!)
        let recorder = ShortcutRecorderController()

        #expect(!manager.isSuspended)
        recorder.beginRecording(for: .newTab, store: store)
        #expect(manager.isSuspended)
        // A second reason keeps suspension active until both release.
        manager.setSuspended(true, reason: "quickTerminalRecorder")
        recorder.stopRecording()
        #expect(manager.isSuspended)
        manager.setSuspended(false, reason: "quickTerminalRecorder")
        #expect(!manager.isSuspended)
    }

    @Test func quickTerminalGroupPersistsAndRestoresThroughRestoreStore() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("qt-restore-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }

        let defaults = UserDefaults(suiteName: "com.tirania.Tecolot.tests.qt-restore.\(UUID().uuidString)")!
        let registry1 = TerminalSessionRegistry()
        let manager1 = TerminalWindowManager(registry: registry1)
        let regularGroup = manager1.newGroup(tab: TerminalTab(startsProcesses: false))
        _ = regularGroup.selectedTab?.hostView
        let controller1 = QuickTerminalController(
            defaults: defaults,
            manager: manager1,
            startsProcesses: false
        )
        defer {
            controller1.closeActiveTab()
            for group in manager1.groups {
                manager1.closeGroup(group)
            }
        }
        controller1.show()
        let qtGroup = try #require(manager1.quickTerminalGroup)
        let savedGroupID = qtGroup.id
        #expect(manager1.groups.count == 2)
        #expect(regularGroup.isQuickTerminal == false)

        let restoreDir = root.appendingPathComponent("Restore")
        let store1 = RestoreStore(
            directory: restoreDir,
            manager: manager1,
            defaults: defaults,
            issueCenter: PersistenceIssueCenter(),
            debounceInterval: 0.05,
            startsProcesses: false
        )
        _ = store1.restore()
        await withCheckedContinuation { continuation in
            store1.saveForTermination {
                continuation.resume()
            }
        }

        // Restore into a brand-new manager and controller. No regular window was open,
        // so restore() returns false (Quick Terminal does not auto-open as a regular window)
        // while still restoring the listed Quick Terminal group into manager2.groups.
        let registry2 = TerminalSessionRegistry()
        let manager2 = TerminalWindowManager(registry: registry2)
        let store2 = RestoreStore(
            directory: restoreDir,
            manager: manager2,
            defaults: defaults,
            issueCenter: PersistenceIssueCenter(),
            debounceInterval: 0.05,
            startsProcesses: false
        )
        #expect(!store2.restore())
        #expect(manager2.groups.count == 2)

        let restoredQT = try #require(manager2.quickTerminalGroup)
        #expect(restoredQT.id == savedGroupID)
        #expect(restoredQT.isQuickTerminal)
        #expect(restoredQT.name == "Quick Terminal")
        #expect(manager2.groups.contains { $0 === restoredQT })

        let controller2 = QuickTerminalController(
            defaults: defaults,
            manager: manager2,
            startsProcesses: false
        )
        defer {
            controller2.closeActiveTab()
            for window in manager2.windows {
                manager2.closeWindow(window)
            }
            for group in manager2.groups {
                manager2.closeGroup(group)
            }
        }
        controller2.show()
        #expect(controller2.isVisible)
        #expect(controller2.activeTab === restoredQT.selectedTab)
        #expect(restoredQT.selectedTab?.isDormant == false)
    }

    @Test func animateTransitionToggleControlsAnimationDuration() {
        let (controller, _, defaults, _) = makeFixture(animationStyle: "snappy")
        defer { controller.closeActiveTab() }

        defaults.set(true, forKey: QuickTerminalSettings.animateTransitionKey)
        controller.start()
        #expect(controller.resolvedAnimationDuration(reduceMotion: false) == 0.14)
        #expect(controller.resolvedAnimationDuration(reduceMotion: true) == 0)

        let (instantController, _, instantDefaults, _) = makeFixture(animationStyle: "snappy")
        defer { instantController.closeActiveTab() }
        instantDefaults.set(false, forKey: QuickTerminalSettings.animateTransitionKey)
        instantController.start()
        #expect(instantController.resolvedAnimationDuration(reduceMotion: false) == 0)
    }

    @Test func commandPaletteActivatesFromQuickTerminalAndConfiguresFloatingPanel() throws {
        let (controller, manager, defaults, _) = makeFixture()
        defer { controller.closeActiveTab() }

        controller.show()
        let qtPanel = try #require(controller.panel)
        let palette = CommandPalettePanel(defaults: defaults)
        controller.commandPalettePresenter = palette
        defer { palette.dismiss(restoreFocus: false) }

        // Pressing ⇧⌘P on the Quick Terminal panel while inactive activates the Command Palette.
        let cmdShiftP = try #require(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [.command, .shift],
            timestamp: 0,
            windowNumber: qtPanel.windowNumber,
            context: nil,
            characters: "P",
            charactersIgnoringModifiers: "p",
            isARepeat: false,
            keyCode: 35
        ))
        #expect(qtPanel.performKeyEquivalent(with: cmdShiftP))
        #expect(palette.isVisible)
        #expect(palette.parent === qtPanel)
        #expect(palette.isFloatingPanel)
        #expect(palette.level == qtPanel.level)
        #expect(!palette.hidesOnDeactivate)
        #expect(!palette.canHide)
        #expect(palette.collectionBehavior.contains(.canJoinAllSpaces))
        #expect(palette.collectionBehavior.contains(.fullScreenAuxiliary))

        // Quick Terminal must stay visible when it resigns key to its child Command Palette.
        controller.handlePanelDidResignKey()
        #expect(controller.isVisible)

        // AppFocusState treats Quick Terminal as interactive while its child palette is key.
        #expect(AppFocusState.isInteractive(qtPanel, keyWindow: palette, appActive: false))

        // Escape dismisses the palette cleanly without hiding Quick Terminal.
        let esc = try #require(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: palette.windowNumber,
            context: nil,
            characters: "\u{1B}",
            charactersIgnoringModifiers: "\u{1B}",
            isARepeat: false,
            keyCode: 53
        ))
        #expect(palette.handleKeyDown(esc))
        #expect(!palette.isVisible)
        #expect(controller.isVisible)

        // Pressing ⇧⌘G opens the palette directly in Go to Directory scope.
        let cmdShiftG = try #require(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [.command, .shift],
            timestamp: 0,
            windowNumber: qtPanel.windowNumber,
            context: nil,
            characters: "G",
            charactersIgnoringModifiers: "g",
            isARepeat: false,
            keyCode: 5
        ))
        #expect(qtPanel.performKeyEquivalent(with: cmdShiftG))
        #expect(palette.isVisible)
        #expect(palette.activeModel?.currentScope.chipTitle == "Go to Directory")

        // Hiding Quick Terminal also dismisses the open Command Palette.
        controller.hide(restoreFocus: false)
        #expect(!controller.isVisible)
        #expect(!palette.isVisible)
        _ = manager
    }

    @Test func commandPaletteCatalogSupportsQuickTerminalActionsAndOmitsRegularWindowOnlyCommands() throws {
        let (controller, manager, defaults, _) = makeFixture()
        defer { controller.closeActiveTab() }

        controller.show()
        let catalog = CommandPaletteCatalog(
            owner: nil,
            quickTerminal: controller,
            manager: manager,
            defaults: defaults
        )
        let commandIDs = Set(catalog.commandRows().map(\.id))

        // Pane, appearance, and Quick Terminal commands are available.
        #expect(commandIDs.contains("cmd.pane.splitRight"))
        #expect(commandIDs.contains("cmd.pane.close"))
        #expect(commandIDs.contains("cmd.pane.find"))
        #expect(commandIDs.contains("cmd.appearance.theme"))
        #expect(commandIDs.contains("cmd.window.close"))
        #expect(commandIDs.contains("cmd.app.quickTerminal.toggle"))

        // Regular-window-only commands are excluded.
        #expect(!commandIDs.contains("cmd.group.rename"))
        #expect(!commandIDs.contains("cmd.group.close"))
        #expect(!commandIDs.contains("cmd.tab.close"))
        #expect(!commandIDs.contains("cmd.tab.moveToGroup"))
        #expect(!commandIDs.contains("cmd.window.fullScreen"))
        #expect(!commandIDs.contains("cmd.pane.insertPath"))
        #expect(!commandIDs.contains("cmd.activity.toggle"))

        // Selecting the Quick Terminal group itself stays in Quick Terminal instead of detaching.
        let qtGroup = try #require(manager.quickTerminalGroup)
        let qtGroupRow = try #require(catalog.groupRows().first { $0.id == "entity.group.\(qtGroup.id.uuidString)" })
        if case .dismiss(let restoreFocus) = qtGroupRow.onExecute() {
            #expect(restoreFocus)
        } else {
            Issue.record("Expected selecting active Quick Terminal group to dismiss and restore focus")
        }
        #expect(controller.isVisible)
        #expect(manager.window(showing: qtGroup) == nil)

        // Split Pane Right splits the Quick Terminal workspace and keeps host window key.
        let splitRow = try #require(catalog.commandRows().first { $0.id == "cmd.pane.splitRight" })
        if case .dismissKeepingHostKey = splitRow.onExecute() {
            // Expected
        } else {
            Issue.record("Expected Split Pane Right to return .dismissKeepingHostKey")
        }
        #expect(controller.activeWorkspace?.paneCount == 2)

        // Close Window hides Quick Terminal while keeping the live session alive.
        let closeWindowRow = try #require(catalog.commandRows().first { $0.id == "cmd.window.close" })
        _ = closeWindowRow.onExecute()
        #expect(!controller.isVisible)
        #expect(controller.hasLiveSession)
    }

    @Test func quickTerminalCatalogOmitsTabSelectionRowsAndPublishesTabChanges() throws {
        let (controller, manager, defaults, _) = makeFixture()
        defer { controller.closeActiveTab() }

        controller.show()
        let qtGroup = try #require(manager.quickTerminalGroup)
        let visibleTab = try #require(controller.activeTab)
        // A second tab can enter the Quick Terminal group (for example by Move Tab to Group).
        manager.addTab(TerminalTab(startsProcesses: false), to: qtGroup)
        manager.select(visibleTab, in: qtGroup)
        #expect(qtGroup.tabs.count == 2)

        let catalog = CommandPaletteCatalog(
            owner: nil,
            quickTerminal: controller,
            manager: manager,
            defaults: defaults
        )
        let commandIDs = Set(catalog.commandRows().map(\.id))

        // Quick Terminal mounts one tab, so rows that change the selection or need a window are absent.
        #expect(!commandIDs.contains("cmd.tab.previous"))
        #expect(!commandIDs.contains("cmd.tab.next"))
        #expect(!commandIDs.contains("cmd.tab.closeOthers"))
        #expect(!commandIDs.contains("cmd.tab.moveToNewWindow"))

        // Mute Tab saves the change and tells the activity center, also without a window controller.
        let counter = TabChangeCounter()
        manager.persistenceDidChange = { _ in counter.persisted += 1 }
        let observer = NotificationCenter.default.addObserver(
            forName: .programActivityDidChange,
            object: nil,
            queue: nil
        ) { _ in counter.activityPosts += 1 }
        defer { NotificationCenter.default.removeObserver(observer) }

        let muteRow = try #require(catalog.commandRows().first { $0.id == "cmd.tab.mute" })
        _ = muteRow.onExecute()
        #expect(visibleTab.isMuted)
        #expect(counter.persisted >= 1)
        #expect(counter.activityPosts >= 1)
        #expect(controller.activeTab === visibleTab)
    }
}

private final class TabChangeCounter: @unchecked Sendable {
    var persisted = 0
    var activityPosts = 0
}
