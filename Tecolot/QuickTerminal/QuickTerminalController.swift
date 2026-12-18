//
//  QuickTerminalController.swift
//  Tecolot
//
//  Owns the Quick Terminal overlay panel, binds it to the dedicated "Quick Terminal"
//  group on TerminalWindowManager, manages global hotkey registration, live
//  preferences, animations, focus restoration, and persistent/remote split restore.
//

import AppKit
import Observation
import QuartzCore
import TecolotSessionDirectory

@Observable
@MainActor
final class QuickTerminalController {
    static let shared = QuickTerminalController()

    private enum VisibilityTransition {
        case idle
        case showing
        case hiding
    }

    private(set) var isVisible = false
    private(set) var settings: QuickTerminalSettings

    /// True when the Quick Terminal group currently holds a live terminal tab.
    var hasLiveSession: Bool {
        activeTab?.loadedWorkspace != nil
    }

    /// The dedicated Quick Terminal panel (lazily created on first show).
    private(set) var panel: QuickTerminalPanel?
    @ObservationIgnored lazy var commandPalettePresenter: any CommandPalettePresenting = CommandPalettePanel(
        defaults: defaults,
        appModel: appModel
    )

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let manager: TerminalWindowManager
    @ObservationIgnored private let hotkeyManager: any GlobalHotkeyManaging
    @ObservationIgnored private let startsProcesses: Bool
    @ObservationIgnored private let appModel: AppModel
    @ObservationIgnored private let confirmClose: @MainActor ([TerminalSessionController], String, NSWindow?, @escaping () -> Void) -> Void
    @ObservationIgnored private let runningLocalSessions: @MainActor () -> Set<String>
    @ObservationIgnored private let inUsePersistentSessions: @MainActor (String?) -> Set<String>
    @ObservationIgnored private let blockingModalCheck: (@MainActor (QuickTerminalPanel?) -> Bool)?

    @ObservationIgnored private var settingsObserver: DefaultsValueObserver<QuickTerminalSettings>?
    @ObservationIgnored private var globalAppearancePreferences: TerminalWindowPreferences?
    @ObservationIgnored private var screenObserver: NSObjectProtocol?
    @ObservationIgnored private var accessibilityObserver: NSObjectProtocol?
    @ObservationIgnored private var observationGeneration = 0
    @ObservationIgnored private var visibilityTransition: VisibilityTransition = .idle
    @ObservationIgnored private var transitionGeneration: UInt64 = 0
    @ObservationIgnored private var didStart = false
    @ObservationIgnored private var didConsumeSavedTab = false
    /// The host setting under which `activeTab` was actually launched, so changing Host
    /// in Settings without restarting never saves the old host's panes under the new host.
    @ObservationIgnored private var activeTabHost: QuickTerminalHostTarget?
    @ObservationIgnored private weak var previousTecolotWindow: NSWindow?
    @ObservationIgnored private var activeScreenGeometry: QuickTerminalScreenGeometry?
    @ObservationIgnored private let confirmationSheets = NSHashTable<NSWindow>.weakObjects()

    init(
        defaults: UserDefaults = .standard,
        manager: TerminalWindowManager? = nil,
        hotkeyManager: (any GlobalHotkeyManaging)? = nil,
        appModel: AppModel? = nil,
        startsProcesses: Bool = true,
        confirmClose: (@MainActor ([TerminalSessionController], String, NSWindow?, @escaping () -> Void) -> Void)? = nil,
        runningLocalSessions: (@MainActor () -> Set<String>)? = nil,
        inUsePersistentSessions: (@MainActor (String?) -> Set<String>)? = nil,
        blockingModalCheck: (@MainActor (QuickTerminalPanel?) -> Bool)? = nil
    ) {
        self.defaults = defaults
        self.manager = manager ?? .shared
        self.hotkeyManager = hotkeyManager ?? GlobalHotkeyManager.shared
        self.appModel = appModel ?? .shared
        self.startsProcesses = startsProcesses
        self.confirmClose = confirmClose ?? { controllers, title, window, close in
            TabCloseConfirmation.confirm(controllers: controllers, title: title, in: window, close: close)
        }
        self.runningLocalSessions = runningLocalSessions ?? {
            Set(PersistentSessions.list().map(\.id))
        }
        self.inUsePersistentSessions = inUsePersistentSessions ?? { destination in
            TerminalSessionRegistry.shared.persistentSessionIDsInUse(destination: destination)
        }
        self.blockingModalCheck = blockingModalCheck
        settings = QuickTerminalSettings(defaults: defaults)
        self.manager.onReleaseQuickTerminalToRegularWindow = { [weak self] in
            self?.releaseToRegularWindow()
        }
    }

    deinit {
        if let screenObserver {
            NotificationCenter.default.removeObserver(screenObserver)
        }
        if let accessibilityObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(accessibilityObserver)
        }
    }

    var activeTab: TerminalTab? {
        manager.quickTerminalGroup?.selectedTab
    }

    var activeWorkspace: TerminalPaneWorkspace? {
        activeTab?.loadedWorkspace
    }

    var focusedController: TerminalSessionController? {
        activeWorkspace?.focusedController
    }

    /// True while a sheet is attached to the Quick Terminal panel or an app-modal prompt is active.
    private var hasBlockingModalOrSheet: Bool {
        if let blockingModalCheck {
            return blockingModalCheck(panel)
        }
        return panel?.attachedSheet != nil || NSApp.modalWindow != nil
    }

    /// Starts observing preferences, screen changes, and registers the global hotkey.
    func start() {
        guard !didStart else {
            return
        }
        didStart = true

        hotkeyManager.onHotKeyPressed = { [weak self] in
            self?.toggle()
        }
        settings = QuickTerminalSettings(defaults: defaults)
        _ = hotkeyManager.register(settings.hotkey)

        settingsObserver = DefaultsValueObserver(
            defaults: defaults,
            keys: QuickTerminalSettings.observedKeys,
            read: QuickTerminalSettings.init(defaults:)
        )
        settingsObserver?.onChange = { [weak self] next in
            self?.applySettingsChange(next)
        }

        let globalPrefs = TerminalWindowPreferences(defaults: defaults)
        globalPrefs.onChange = { [weak self] in
            self?.refreshAppearance()
        }
        globalAppearancePreferences = globalPrefs

        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.repositionPanelIfVisible()
            }
        }
        accessibilityObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.refreshAppearance()
            }
        }
    }

    /// Called before app termination to persist persistent/remote splits and unregister hotkey.
    func shutdown() {
        persistPersistentTabIfNeeded()
        hotkeyManager.unregister()
    }

    // MARK: - Toggle / Show / Hide

    /// 3-state toggle:
    /// 1. Visible & interactive (or has an open sheet/modal) -> hide (or focus open sheet)
    /// 2. Visible & not key -> re-anchor if needed & focus
    /// 3. Hidden -> show
    func toggle() {
        if isVisible {
            if hasBlockingModalOrSheet {
                focusBlockingModalOrSheet()
                return
            }
            if let panel, AppFocusState.isInteractive(panel) {
                hide(restoreFocus: true)
            } else {
                focusExistingVisiblePanel()
            }
        } else {
            show()
        }
    }

    /// Command Palette toggle: if visible (for example when Hide on Focus Loss is off),
    /// hides it rather than merely focusing it; if hidden, shows it.
    func toggleFromCommandPalette() {
        if isVisible {
            if hasBlockingModalOrSheet {
                focusBlockingModalOrSheet()
                return
            }
            hide(restoreFocus: true)
        } else {
            show()
        }
    }

    /// Resolves the regular Tecolot window to restore focus to when Quick Terminal closes,
    /// skipping transient panels such as Command Palette, Group Switcher, or Quick Terminal itself.
    static func restorablePreviousWindow(keyWindow: NSWindow?, mainWindow: NSWindow?) -> NSWindow? {
        if let keyWindow {
            if !(keyWindow is NSPanel) && keyWindow.canBecomeMain {
                return keyWindow
            }
            if let parent = keyWindow.parent, !(parent is NSPanel), parent.canBecomeMain {
                return parent
            }
        }
        if let mainWindow, !(mainWindow is QuickTerminalPanel), !(mainWindow is NSPanel) {
            return mainWindow
        }
        return nil
    }

    func show() {
        if NSApp.isActive {
            previousTecolotWindow = Self.restorablePreviousWindow(
                keyWindow: NSApp.keyWindow,
                mainWindow: NSApp.mainWindow
            )
        } else {
            previousTecolotWindow = nil
        }

        let panel = ensurePanel()
        let tab = ensureActiveTab()
        // If a regular window is currently showing the Quick Terminal group, blank its
        // display and detach tab.hostView before mounting it into QuickTerminalPanel.
        manager.setBorrowedQuickTerminalTab(tab.id)
        wireOverlayHooks(for: tab)
        let host = tab.hostView
        panel.rootView.mount(host: host)

        let screen = QuickTerminalLayout.resolveScreen(for: settings.screenTarget)
        let geometry = screen.map(QuickTerminalScreenGeometry.init(screen:))
            ?? QuickTerminalScreenGeometry(
                frame: NSRect(x: 0, y: 0, width: 1440, height: 900),
                visibleFrame: NSRect(x: 0, y: 0, width: 1440, height: 875)
            )
        activeScreenGeometry = geometry

        let frame = QuickTerminalLayout.panelFrame(
            edge: settings.edge,
            widthFraction: settings.widthFraction,
            heightFraction: settings.heightFraction,
            in: geometry
        )
        panel.setFrame(frame, display: false)
        panel.rootView.applyEdgeGeometry(
            edge: settings.edge,
            widthFraction: settings.widthFraction,
            heightFraction: settings.heightFraction
        )

        let wasVisible = isVisible
        isVisible = true
        refreshAppearance()

        for controller in tab.loadedWorkspace?.controllers ?? [] {
            controller.setProgramStatusDrawingVisible(true)
        }
        tab.loadedWorkspace?.updateProcessInspection()

        transitionGeneration += 1
        let generation = transitionGeneration
        visibilityTransition = .showing

        panel.orderFrontRegardless()
        panel.makeKey()
        focusTerminalSurface(in: tab, panel: panel)

        let duration = wasVisible ? 0 : animationDuration()
        panel.animateIn(from: settings.edge, duration: duration) { [weak self] in
            guard let self, self.transitionGeneration == generation else {
                return
            }
            self.visibilityTransition = .idle
        }
        RemoteHosts.shared.resumePendingPrompts()
    }

    func hide(restoreFocus: Bool = true, force: Bool = false, animated: Bool = true) {
        guard isVisible, let panel else {
            return
        }
        if !force, hasBlockingModalOrSheet {
            focusBlockingModalOrSheet()
            return
        }
        isVisible = false
        commandPalettePresenter.dismiss(restoreFocus: false)
        transitionGeneration += 1
        let generation = transitionGeneration
        visibilityTransition = .hiding

        if let workspace = activeWorkspace {
            for controller in workspace.controllers {
                controller.setProgramStatusDrawingVisible(false)
            }
            workspace.updateProcessInspection()
        }

        let targetRestoreWindow = restoreFocus && NSApp.isActive ? previousTecolotWindow : nil
        previousTecolotWindow = nil

        let duration = animated ? animationDuration() : 0
        panel.animateOut(toward: settings.edge, duration: duration) { [weak self, weak panel] in
            guard let self, self.transitionGeneration == generation else {
                return
            }
            self.visibilityTransition = .idle
            guard !self.isVisible else {
                return
            }
            panel?.orderOut(nil)
            self.returnBorrowedTabIfShownInRegularWindow()
            if let targetRestoreWindow, targetRestoreWindow.isVisible {
                targetRestoreWindow.makeKeyAndOrderFront(nil)
            }
        }
    }

    /// Releases the Quick Terminal tab back to a regular `TerminalWindowController`
    /// when the user manually opens the Quick Terminal group from the sidebar/switcher.
    func releaseToRegularWindow() {
        commandPalettePresenter.dismiss(restoreFocus: false)
        dismissStaleConfirmationSheets()
        if let tab = activeTab {
            unwireOverlayHooks(for: tab)
        }
        panel?.rootView.mount(host: nil)
        manager.setBorrowedQuickTerminalTab(nil)
        transitionGeneration += 1
        visibilityTransition = .idle
        isVisible = false
        panel?.orderOut(nil)
    }

    /// `⇧⌘W` (Close Window): closes the Quick Terminal window while keeping its live
    /// terminal intact inside the dedicated Quick Terminal group.
    func closeWindow() {
        hide(restoreFocus: true)
    }

    func toggleCommandPalette(initialScope: PaletteScope = .root) {
        guard isVisible, panel != nil, !hasBlockingModalOrSheet else {
            return
        }
        commandPalettePresenter.present(for: self, manager: manager, initialScope: initialScope)
    }

    func openCommandPalette(scope: PaletteScope) {
        guard isVisible, panel != nil, !hasBlockingModalOrSheet else {
            return
        }
        commandPalettePresenter.present(for: self, manager: manager, initialScope: scope)
    }

    func handleCommandPaletteDidDismiss() {
        guard isVisible, settings.hideOnFocusLoss, visibilityTransition != .hiding else {
            return
        }
        DispatchQueue.main.async { [weak self] in
            guard let self,
                  self.isVisible,
                  self.settings.hideOnFocusLoss,
                  self.visibilityTransition != .hiding,
                  let panel = self.panel
            else {
                return
            }
            guard panel.attachedSheet == nil,
                  (panel.childWindows ?? []).isEmpty,
                  NSApp.modalWindow == nil,
                  !AppFocusState.isInteractive(panel)
            else {
                return
            }
            self.hide(restoreFocus: false)
        }
    }

    /// Reveals and focuses a specific pane inside the Quick Terminal (e.g. from a notification
    /// or Activity Popover row click).
    func reveal(_ controller: TerminalSessionController) {
        show()
        if let workspace = activeWorkspace, workspace.contains(controller) {
            workspace.zoomSelectedSplit(controller)
            workspace.markFocused(controller)
            if let surface = controller.surface, let panel {
                panel.makeFirstResponder(surface)
            }
            controller.didBecomeFocused()
        }
    }

    /// Restarts the Quick Terminal session after confirming via `TerminalClosePolicy`
    /// if any running local process requires confirmation.
    func restartSession(confirmingIn window: NSWindow? = nil) {
        guard let targetTab = activeTab, let workspace = targetTab.loadedWorkspace else {
            return
        }
        let targetWindow = window ?? (isVisible ? panel : NSApp.keyWindow)
        let sheetBefore = targetWindow?.attachedSheet
        confirmClose(workspace.controllers, "Restart Quick Terminal?", targetWindow) { [weak self, weak targetTab] in
            guard let self, let targetTab, self.activeTab === targetTab else {
                return
            }
            let wasVisible = self.isVisible
            self.teardownActiveTab(clearSavedTab: true)
            if wasVisible {
                self.show()
            }
        }
        if let targetWindow, let sheet = targetWindow.attachedSheet, sheet !== sheetBefore {
            confirmationSheets.add(sheet)
        }
    }

    /// Closes the last pane of the Quick Terminal (`⌘W` / `exit`), terminating local shells
    /// or detaching persistent/remote sessions, clearing saved split state, and hiding the panel.
    func closeActiveTab() {
        teardownActiveTab(clearSavedTab: true)
        if isVisible {
            hide(restoreFocus: true, force: true, animated: false)
        } else if let panel, panel.isVisible {
            transitionGeneration += 1
            visibilityTransition = .idle
            panel.orderOut(nil)
        }
    }

    /// `⌘W` on the last pane matches Rex: hides the Quick Terminal window while
    /// keeping the live shell running inside the Quick Terminal group.
    func requestCloseLastPane() {
        closeWindow()
    }

    /// Invoked when the last pane's shell exits naturally (`exit` / `Ctrl+D`).
    private func handleLastPaneExited(for tab: TerminalTab?) {
        guard tab == nil || tab === activeTab else {
            return
        }
        closeActiveTab()
    }

    // MARK: - Appearance & Observation

    /// True when the active Quick Terminal tab's host view is currently mounted inside
    /// `QuickTerminalPanel` rather than inside a regular `TerminalWindowController`.
    private var isHostingActiveTabInPanel: Bool {
        guard let panel, let host = activeTab?.loadedHostView else {
            return false
        }
        return host.superview === panel.rootView.hostContainer
    }

    func refreshAppearance(
        affectedControllers: Set<UUID> = [],
        systemAppearanceChanged: Bool = false
    ) {
        let global = globalAppearancePreferences?.value ?? GlobalAppearanceSettings(defaults: defaults)
        let resolvedAppearance = settings.resolvedAppearance(global: global)
        let opacityOverride = settings.resolvedBackgroundOpacityOverride
        let hostingTab = isHostingActiveTabInPanel

        if hostingTab, let workspace = activeWorkspace {
            for controller in workspace.controllers {
                controller.setBackgroundOpacityOverride(opacityOverride)
            }
            if let host = activeTab?.loadedHostView {
                host.usesWindowBackdrop = true
                host.synchronize(revision: workspace.revision, settings: resolvedAppearance)
            }
        }

        guard let panel else {
            return
        }
        let pane = hostingTab ? (activeWorkspace?.focusedController ?? activeWorkspace?.controllers.first) : nil
        let effectiveTheme = pane?.effectiveTheme ?? appModel.themes.theme(
            named: appModel.resolveProfile(for: makeFreshLaunchSpec()).themeName(isDark: appModel.systemAppearance.isDark)
        )
        let windowTheme = pane?.profile.useThemeColorsForWindowChrome == false ? nil : effectiveTheme
        panel.appearance = windowTheme.flatMap {
            NSAppearance(named: $0.isDark ? .darkAqua : .aqua)
        }
        let chromeColor = TabStripChrome(
            theme: windowTheme,
            opacity: pane?.effectiveBackgroundOpacity ?? 1,
            key: panel.isKeyWindow,
            appearance: panel.effectiveAppearance
        ).bar
        let backdropUsesCards = hostingTab
            && activeTab?.loadedHostView?.cardsEnabled == true
            && resolvedAppearance.paneStyle == .comfortable
        let backdropMode: GlobalAppearanceSettings.Backdrop =
            settings.styleMode == .custom
                ? resolvedAppearance.paneCardsBackdrop
                : (backdropUsesCards ? resolvedAppearance.paneCardsBackdrop : .chrome)
        panel.rootView.chromeBackdrop.update(
            visible: true,
            backdrop: backdropMode,
            appearance: ResolvedWorkspaceAppearance(theme: effectiveTheme),
            opacity: pane?.effectiveBackgroundOpacity ?? 1,
            chromeColor: chromeColor
        )
        if hostingTab, let host = activeTab?.loadedHostView {
            host.windowShowsDesktopBlur = panel.rootView.chromeBackdrop.showsDesktopBlur
            panel.rootView.updateCardChrome(for: host)
        } else {
            panel.rootView.chromeBackdrop.excludeCards([])
        }
        panel.rootView.refreshBorderColor()
        if hostingTab {
            activeWorkspace?.updateWindowTransparency()
        }
        _ = (affectedControllers, systemAppearanceChanged)
    }

    /// Captures the active tab's persistent/remote split layout (regardless of whether
    /// persistence came from the Host setting or the profile's Shell Session setting)
    /// tagged with the host that actually launched the tab.
    func persistPersistentTabIfNeeded() {
        guard let tab = activeTab else {
            return
        }
        var texts: [ScrollbackSnapshot.Pending] = []
        var caches: [RemoteRowCopy] = []
        guard var captured = RestoreStore.capture(tab, limit: 0, texts: &texts, caches: &caches),
              let filtered = captured.root.filter({ $0.kind != .local })
        else {
            QuickTerminalSettings.storeSavedTab(nil, defaults: defaults)
            return
        }
        captured.root = filtered
        let host = activeTabHost ?? settings.host
        QuickTerminalSettings.storeSavedTab(
            QuickTerminalSavedTab(host: host, tab: captured, savedAt: Date()),
            defaults: defaults
        )
    }

    // MARK: - Testable Internal Hooks

    /// Exposed for unit testing resign-key handling directly (including mid-slide).
    func handlePanelDidResignKey() {
        refreshAppearance()
        guard isVisible, settings.hideOnFocusLoss, visibilityTransition != .hiding, let panel else {
            return
        }
        // Keep the Quick Terminal open while a confirmation sheet, SSH askpass modal,
        // or child popover is presented on top of it.
        guard panel.attachedSheet == nil,
              (panel.childWindows ?? []).isEmpty,
              NSApp.modalWindow == nil
        else {
            return
        }
        hide(restoreFocus: false)
    }

    // MARK: - Private Helpers

    private func focusBlockingModalOrSheet() {
        panel?.orderFrontRegardless()
        if let sheet = panel?.attachedSheet {
            sheet.makeKeyAndOrderFront(nil)
        } else if let modal = NSApp.modalWindow {
            modal.makeKeyAndOrderFront(nil)
        }
    }

    private func focusExistingVisiblePanel() {
        guard let panel else {
            show()
            return
        }
        transitionGeneration += 1
        visibilityTransition = .idle
        repositionPanelIfVisible()
        panel.snapToVisible(edge: settings.edge)
        panel.orderFrontRegardless()
        panel.makeKey()
        if let tab = activeTab {
            focusTerminalSurface(in: tab, panel: panel)
        }
        RemoteHosts.shared.resumePendingPrompts()
    }

    private func ensurePanel() -> QuickTerminalPanel {
        if let panel {
            return panel
        }
        let panel = QuickTerminalPanel()
        panel.onDidBecomeKey = { [weak self] in
            self?.handlePanelDidBecomeKey()
        }
        panel.onDidResignKey = { [weak self] in
            self?.handlePanelDidResignKey()
        }
        panel.onInteractiveResize = { [weak self] delta in
            self?.handleInteractiveResize(delta: delta)
        }
        panel.onInteractiveResizeEnded = { [weak self] in
            self?.persistResizedFractions()
        }
        panel.onToggleCommandPalette = { [weak self] in
            self?.toggleCommandPalette()
        }
        panel.onOpenGoToDirectory = { [weak self] in
            self?.openCommandPalette(scope: .directoryPicker(initialPath: nil))
        }
        self.panel = panel
        return panel
    }

    private func ensureActiveTab() -> TerminalTab {
        if let existing = activeTab {
            if existing.isDormant {
                existing.start()
            }
            if activeTabHost == nil {
                activeTabHost = settings.host
            }
            observeActiveTab(existing)
            return existing
        }
        let spec = makeLaunchSpecForNextSession()
        let tab = TerminalTab(spec: spec, startsProcesses: startsProcesses)
        activeTabHost = settings.host
        manager.ensureQuickTerminalGroup(tab: tab)
        observeActiveTab(tab)
        return tab
    }

    private func wireOverlayHooks(for tab: TerminalTab) {
        let workspace = tab.workspace
        workspace.windowManager = manager
        workspace.onCloseLastPane = { [weak self, weak tab] in
            self?.handleLastPaneExited(for: tab)
        }
        workspace.onRequestCloseLastPane = { [weak self] in
            self?.requestCloseLastPane()
        }
        workspace.onReveal = { [weak self] controller in
            self?.reveal(controller)
        }
        workspace.isStandaloneVisible = { [weak self] in
            self?.isVisible == true && self?.panel?.isVisible == true
        }
        let opacityOverride = settings.resolvedBackgroundOpacityOverride
        for controller in workspace.controllers {
            controller.setBackgroundOpacityOverride(opacityOverride)
        }
    }

    private func unwireOverlayHooks(for tab: TerminalTab) {
        guard let workspace = tab.loadedWorkspace else {
            return
        }
        workspace.onCloseLastPane = nil
        workspace.onRequestCloseLastPane = nil
        workspace.onReveal = nil
        workspace.isStandaloneVisible = nil
        for controller in workspace.controllers {
            controller.setBackgroundOpacityOverride(nil)
        }
    }

    private func returnBorrowedTabIfShownInRegularWindow() {
        guard let group = manager.quickTerminalGroup,
              manager.window(showing: group) != nil
        else {
            manager.setBorrowedQuickTerminalTab(nil)
            return
        }
        if let tab = activeTab {
            unwireOverlayHooks(for: tab)
        }
        panel?.rootView.mount(host: nil)
        manager.setBorrowedQuickTerminalTab(nil)
        activeTab?.loadedWorkspace?.updateProcessInspection()
    }

    private func observeActiveTab(_ tab: TerminalTab) {
        observationGeneration += 1
        let generation = observationGeneration
        withObservationTracking {
            guard let workspace = tab.loadedWorkspace else {
                return
            }
            _ = workspace.revision
            _ = workspace.focusedControllerID
            _ = workspace.zoomedControllerID
            for pane in workspace.controllers {
                _ = pane.profile
                _ = pane.themeOverride
                _ = pane.effectiveBackgroundOpacity
                _ = pane.persistentSessionID
            }
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.observationGeneration == generation, self.activeTab === tab else {
                    return
                }
                self.refreshAppearance()
                if tab.loadedWorkspace?.controllers.contains(where: \.isPersistent) == true {
                    self.persistPersistentTabIfNeeded()
                }
                self.observeActiveTab(tab)
            }
        }
    }

    private func dismissStaleConfirmationSheets() {
        for sheet in confirmationSheets.allObjects {
            sheet.sheetParent?.endSheet(sheet, returnCode: .cancel)
        }
        confirmationSheets.removeAllObjects()
    }

    private func teardownActiveTab(clearSavedTab: Bool) {
        commandPalettePresenter.dismiss(restoreFocus: false)
        observationGeneration += 1
        activeTabHost = nil
        if clearSavedTab {
            QuickTerminalSettings.storeSavedTab(nil, defaults: defaults)
        }
        if let tab = activeTab {
            tab.loadedWorkspace?.terminateAll()
        }
        dismissStaleConfirmationSheets()
        panel?.rootView.mount(host: nil)
        manager.clearQuickTerminalGroupTabs()
    }

    /// Resolves the launch spec for a new Quick Terminal session, reattaching saved
    /// persistent/remote splits only when they match the configured host, are still alive
    /// (for local persistent), and are not already attached in another window.
    func makeLaunchSpecForNextSession() -> LaunchSpec {
        if !didConsumeSavedTab,
           let saved = QuickTerminalSettings.loadSavedTab(defaults: defaults),
           saved.host == settings.host
        {
            didConsumeSavedTab = true
            let runningLocal = runningLocalSessions()
            let filteredRoot = saved.tab.root.filter { pane in
                guard pane.kind != .local else {
                    return false
                }
                if let sessionID = pane.sessionID {
                    let inUse = inUsePersistentSessions(pane.remoteDestination)
                    if inUse.contains(sessionID) {
                        return false
                    }
                    if pane.kind == .persistent && !runningLocal.contains(sessionID) {
                        return false
                    }
                } else if pane.kind == .persistent {
                    return false
                }
                return true
            }

            if let filteredRoot {
                var restoredTab = saved.tab
                restoredTab.root = filteredRoot
                let panes = Dictionary(uniqueKeysWithValues: filteredRoot.panes.map { pane in
                    let isRunning = pane.kind == .persistent
                        ? (pane.sessionID.map(runningLocal.contains) ?? false)
                        : false
                    return (pane.id, PaneRestoration(
                        pane: pane,
                        savedAt: saved.savedAt,
                        macRestarted: false,
                        textURL: nil,
                        sessionRunning: isRunning,
                        restoresScrollback: false
                    ))
                })
                var spec = RestoreStore.launchSpec(for: RestoredTab(tab: restoredTab, panes: panes))
                if spec.profileID == nil {
                    spec.profileID = settings.profileID
                }
                spec.activate = false
                return spec
            }
            // All saved panes were already claimed or ended; discard stale record.
            QuickTerminalSettings.storeSavedTab(nil, defaults: defaults)
        }
        didConsumeSavedTab = true
        return makeFreshLaunchSpec()
    }

    private func makeFreshLaunchSpec() -> LaunchSpec {
        var spec = LaunchSpec()
        spec.profileID = settings.profileID
        spec.activate = false
        switch settings.host {
        case .local:
            spec.persistent = false
            spec.remoteDestination = nil
        case .localPersistent:
            spec.persistent = true
            spec.remoteDestination = nil
        case .remote(let destination):
            spec.persistent = true
            spec.remoteDestination = destination
        }
        return spec
    }

    private func focusTerminalSurface(in tab: TerminalTab, panel: QuickTerminalPanel) {
        guard let controller = tab.loadedWorkspace?.focusedController else {
            return
        }
        if let surface = controller.surface {
            panel.makeFirstResponder(surface)
            controller.didBecomeFocused()
        } else {
            controller.requestFocus()
        }
    }

    private func handlePanelDidBecomeKey() {
        refreshAppearance()
        for pane in activeWorkspace?.controllers ?? [] {
            pane.markProgramActivitySeenIfVisible()
        }
        RemoteHosts.shared.resumePendingPrompts()
    }

    private func applySettingsChange(_ next: QuickTerminalSettings) {
        let previous = settings
        settings = next

        if previous.hotkey != next.hotkey {
            _ = hotkeyManager.register(next.hotkey)
        }
        if previous.host != next.host, activeTab == nil {
            QuickTerminalSettings.storeSavedTab(nil, defaults: defaults)
        }
        if previous.edge != next.edge
            || previous.widthFraction != next.widthFraction
            || previous.heightFraction != next.heightFraction
            || previous.screenTarget != next.screenTarget
        {
            repositionPanelIfVisible()
        }
        if previous.styleMode != next.styleMode
            || previous.customPaneStyle != next.customPaneStyle
            || previous.customShowPaneHeaders != next.customShowPaneHeaders
            || previous.customBackdrop != next.customBackdrop
            || previous.customBackgroundOpacity != next.customBackgroundOpacity
        {
            refreshAppearance()
        }
    }

    private func repositionPanelIfVisible() {
        guard isVisible, let panel else {
            return
        }
        guard let screen = QuickTerminalLayout.resolveScreen(for: settings.screenTarget) else {
            return
        }
        let geometry = QuickTerminalScreenGeometry(screen: screen)
        activeScreenGeometry = geometry
        let frame = QuickTerminalLayout.panelFrame(
            edge: settings.edge,
            widthFraction: settings.widthFraction,
            heightFraction: settings.heightFraction,
            in: geometry
        )
        panel.setFrame(frame, display: true)
        panel.rootView.applyEdgeGeometry(
            edge: settings.edge,
            widthFraction: settings.widthFraction,
            heightFraction: settings.heightFraction
        )
        panel.invalidateShadow()
    }

    private func handleInteractiveResize(delta: CGFloat) {
        guard let panel else {
            return
        }
        let geometry = activeScreenGeometry
            ?? panel.screen.map(QuickTerminalScreenGeometry.init(screen:))
            ?? NSScreen.main.map(QuickTerminalScreenGeometry.init(screen:))
        guard let geometry else {
            return
        }
        var proposed = panel.frame
        if settings.edge.isHorizontal {
            proposed.size.height += delta
        } else {
            proposed.size.width += delta
        }
        let anchored = QuickTerminalLayout.anchorFrame(proposed, edge: settings.edge, in: geometry)
        if anchored != panel.frame {
            panel.setFrame(anchored, display: true)
        }
    }

    private func persistResizedFractions() {
        guard let panel else {
            return
        }
        let geometry = activeScreenGeometry
            ?? panel.screen.map(QuickTerminalScreenGeometry.init(screen:))
            ?? NSScreen.main.map(QuickTerminalScreenGeometry.init(screen:))
        guard let geometry else {
            return
        }
        let fractions = QuickTerminalLayout.fractions(from: panel.frame, in: geometry)
        if settings.edge.isHorizontal {
            settings.heightFraction = fractions.height
            defaults.set(fractions.height, forKey: QuickTerminalSettings.heightFractionKey)
        } else {
            settings.widthFraction = fractions.width
            defaults.set(fractions.width, forKey: QuickTerminalSettings.widthFractionKey)
        }
    }

    func resolvedAnimationDuration(
        reduceMotion: Bool = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    ) -> TimeInterval {
        guard settings.animateTransition, !reduceMotion else {
            return 0
        }
        let style = TabStripPreferences(defaults: defaults).animationStyle
        switch style {
        case "off":
            return 0
        case "snappy":
            return 0.14
        default:
            return 0.20
        }
    }

    private func animationDuration() -> TimeInterval {
        resolvedAnimationDuration()
    }
}
