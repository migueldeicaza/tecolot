//
//  SettingsView.swift
//  Tecolot
//
//  Settings window: App pages edit shared preferences. Profile pages edit
//  the profile selected in the Settings sidebar.
//
import Combine
import AppKit
import SwiftUI

struct SettingsView: View {
    @ObservedObject var issueCenter: PersistenceIssueCenter
    let recovery: DataRecoveryCoordinator
    @EnvironmentObject private var profiles: ProfileStore
    private let secureKeyboardEntry: SecureKeyboardEntry

    @State private var destination: SettingsDestination? = .general
    @State private var detailPath: [SettingsSubpage] = []
    @State private var history = SettingsNavigationHistory(initial: SettingsLocation(destination: .general))
    /// True until the Settings window has opened its first destination of the
    /// session, so pending opens reinitialize history instead of stacking on General.
    @State private var isFreshSession = true
    static let selectedProfileIDKey = "settingsSelectedProfileID"
    static let selectedProfileIDDefault = ""

    @AppStorage(selectedProfileIDKey) private var selectedProfileID = SettingsView.selectedProfileIDDefault
    @State private var profileErrorMessage: String?
    @State private var navigator = SettingsNavigator.shared

    @State private var query = ""
    /// The page that limits the search results, or nil for all pages.
    @State private var searchScope: SettingsDestination?
    /// False after the user opens a result, while the query stays typed.
    @State private var showsSearchResults = false
    @State private var revealRequest: SettingsRevealRequest?
    @State private var revealSerial = 0
    @FocusState private var searchIsFocused: Bool

    @MainActor
    init(
        issueCenter: PersistenceIssueCenter,
        recovery: DataRecoveryCoordinator,
        secureKeyboardEntry: SecureKeyboardEntry? = nil
    ) {
        self.issueCenter = issueCenter
        self.recovery = recovery
        self.secureKeyboardEntry = secureKeyboardEntry ?? .shared
    }

    var body: some View {
        // Search once for the sidebar and the results list.
        let results = isSearching ? searchResults : []
        NavigationSplitView {
            Group {
                if isSearching {
                    searchSidebar(pages: SettingsSearchEngine.pages(in: results))
                } else {
                    pageSidebar
                }
            }
            .navigationTitle("Settings")
            // Wide enough for "Keyboard and Mouse" without truncation.
            .navigationSplitViewColumnWidth(min: 205, ideal: 215)
        } detail: {
            if isSearching && showsSearchResults {
                SettingsSearchResultsView(
                    query: query.trimmingCharacters(in: .whitespaces),
                    scope: searchScope,
                    results: scoped(results),
                    open: { reveal($0) }
                )
                .toolbar {
                    historyToolbar
                }
            } else {
                detail
            }
        }
        // The search field reads this action from inside the searchable view.
        .onSubmit(of: .search, openFirstSearchResult)
        .searchable(text: $query, placement: .sidebar, prompt: "Search Settings")
        .searchFocused($searchIsFocused)
        .frame(minWidth: 800, minHeight: 560)
        .background(SettingsKeyHandler(
            focusSearch: {
                searchIsFocused = true
            },
            goBack: goBack,
            goForward: goForward,
            shouldIgnoreKeys: {
                AppShortcutStore.shared.isRecording
            }
        ))
        .background(SettingsWindowCloseObserver(windowWillClose: handleWindowWillClose))
        .background(SettingsSpotlightHost(request: revealRequest))
        .onAppear {
            repairActiveProfileSelection()
            if navigator.pendingDestination == nil && navigator.pendingSetting == nil {
                isFreshSession = false
            }
        }
        .onChange(of: navigator.pendingDestination, initial: true) {
            if let pending = navigator.pendingDestination {
                // A search would hide the page that the caller asked for.
                let resettingHistory = isFreshSession
                isFreshSession = false
                resetSearch()
                let repaired = SettingsDestination.repairedDestination(
                    pending,
                    profilesAreEmpty: profiles.profiles.isEmpty
                )
                let target = SettingsLocation(destination: repaired)
                if resettingHistory {
                    history = SettingsNavigationHistory.seeded(for: target)
                } else {
                    history.visit(target)
                }
                destination = repaired
                detailPath = []
                navigator.pendingDestination = nil
            }
        }
        .onChange(of: navigator.pendingSetting, initial: true) {
            if let pending = navigator.pendingSetting {
                let resettingHistory = isFreshSession
                isFreshSession = false
                navigator.pendingSetting = nil
                resetSearch()
                reveal(pending, resettingHistory: resettingHistory)
            }
        }
        .onChange(of: query) {
            showsSearchResults = isSearching
            if let searchScope, !SettingsSearchEngine.pages(in: searchResults).contains(searchScope) {
                self.searchScope = nil
            }
        }
        .onChange(of: destination) {
            if let topParent = detailPath.first?.parent, topParent != destination {
                detailPath = []
            }
            // The spotlight is for a row of the page that search opened.
            if let revealRequest, revealRequest.id.entry.destination != destination {
                self.revealRequest = nil
            }
        }
        .onChange(of: detailPath) {
            if let revealRequest, revealRequest.id.entry.navigationPath != detailPath {
                self.revealRequest = nil
            }
        }
        .onChange(of: currentLocation) { _, newLocation in
            history.visit(newLocation)
        }
        .onChange(of: profiles.profiles.map(\.id)) {
            repairActiveProfileSelection()
        }
        .onChange(of: activeProfileID) {
            repairActiveProfileSelection()
        }
        .alert("Could Not Change Profile", isPresented: profileErrorPresentation) {
            Button("OK") {
                profileErrorMessage = nil
            }
        } message: {
            Text(profileErrorMessage ?? "An unknown error occurred.")
        }
    }

    // MARK: - Search

    private enum SearchSidebarItem: Hashable {
        case allSettings
        case page(SettingsDestination)
    }

    private var isSearching: Bool {
        !query.trimmingCharacters(in: .whitespaces).isEmpty
    }

    private var searchResults: [SettingsSearchResult] {
        SettingsSearchEngine.search(
            query,
            context: SettingsSearchContext(
                profilesAreEmpty: profiles.profiles.isEmpty,
                updatesEnabled: UpdaterModel.shared.updatesEnabled
            )
        )
    }

    /// The results of the page chosen in the sidebar, or all of them.
    private func scoped(_ results: [SettingsSearchResult]) -> [SettingsSearchResult] {
        guard let searchScope else {
            return results
        }
        return results.filter { $0.entry.destination == searchScope }
    }

    private var searchSidebarSelection: Binding<SearchSidebarItem?> {
        Binding(get: {
            guard showsSearchResults else {
                return nil
            }
            return searchScope.map(SearchSidebarItem.page) ?? .allSettings
        }, set: { item in
            switch item {
            case .allSettings:
                searchScope = nil
            case .page(let page):
                searchScope = page
            case nil:
                return
            }
            showsSearchResults = true
        })
    }

    /// Replaces the page list while a query is typed: all results, then
    /// each page that has results.
    private func searchSidebar(pages: [SettingsDestination]) -> some View {
        List(selection: searchSidebarSelection) {
            SettingsSidebarRow(
                title: "All Settings",
                systemImage: "magnifyingglass",
                style: .systemGray
            )
            .tag(SearchSidebarItem.allSettings)
            Section {
                ForEach(pages) { page in
                    SettingsSidebarRow(
                        title: page.title,
                        systemImage: page.systemImage,
                        style: page.iconStyle
                    )
                    .tag(SearchSidebarItem.page(page))
                }
            }
        }
        // A precaution: each keystroke can change the rows, and a new
        // outline view for each set of pages does not update old rows.
        // SwiftUI stopped once at an "unexpected type" assertion in
        // HeterogeneousViewIDs during an outline list update. The cause
        // is not known, and this line is not a confirmed fix.
        .id(pages)
    }

    private func openFirstSearchResult() {
        if let first = scoped(searchResults).first {
            reveal(first.id)
        }
    }

    /// A closed Settings window opens again at the root of its page without
    /// the last search or history.
    private func handleWindowWillClose() {
        resetSearch()
        detailPath = []
        history = SettingsNavigationHistory(initial: SettingsLocation(destination: currentDestination))
        isFreshSession = true
    }

    private func resetSearch() {
        query = ""
        searchScope = nil
        showsSearchResults = false
        revealRequest = nil
    }

    private var canGoBackAction: Bool {
        (isSearching && showsSearchResults) || history.canGoBack || !detailPath.isEmpty
    }

    private var canGoForwardAction: Bool {
        !(isSearching && showsSearchResults) && history.canGoForward
    }

    private func goBack() {
        if isSearching && showsSearchResults {
            resetSearch()
            return
        }
        if let target = history.goBack() {
            navigateToHistoryLocation(target)
        } else if !detailPath.isEmpty {
            detailPath.removeLast()
        }
    }

    private func goForward() {
        guard canGoForwardAction, let target = history.goForward() else {
            return
        }
        navigateToHistoryLocation(target)
    }

    private func navigateToHistoryLocation(_ location: SettingsLocation) {
        revealRequest = nil
        let targetDestination = SettingsDestination.repairedDestination(
            location.destination,
            profilesAreEmpty: profiles.profiles.isEmpty
        )
        let targetPath = targetDestination == location.destination ? location.path : []
        let animate = targetDestination == currentDestination && !showsSearchResults
        var transaction = Transaction()
        transaction.disablesAnimations = !animate
        withTransaction(transaction) {
            destination = targetDestination
            detailPath = targetPath
            showsSearchResults = false
        }
    }

    /// Opens the page (and any nested subpage) of a setting and puts the
    /// spotlight on its row.
    private func reveal(_ id: SettingID, resettingHistory: Bool = false) {
        let entry = id.entry
        let targetDestination = SettingsDestination.repairedDestination(
            entry.destination,
            profilesAreEmpty: profiles.profiles.isEmpty
        )
        let canOpenEntry = targetDestination == entry.destination
        let targetPath = canOpenEntry ? entry.navigationPath : []
        let targetLocation = SettingsLocation(destination: targetDestination, path: targetPath)
        if resettingHistory {
            history = SettingsNavigationHistory.seeded(for: targetLocation)
        } else {
            history.visitWithAncestors(targetLocation)
        }
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            destination = targetDestination
            detailPath = targetPath
            showsSearchResults = false
        }
        revealSerial += 1
        revealRequest = canOpenEntry && !id.revealTargets.isEmpty
            ? SettingsRevealRequest(id: id, serial: revealSerial)
            : nil
    }

    // MARK: - Pages

    private func sidebarRow(for page: SettingsDestination, title: String) -> some View {
        SettingsSidebarRow(
            title: title,
            systemImage: page.systemImage,
            style: page.iconStyle
        )
        .tag(page)
    }

    private var pageSidebar: some View {
        List(selection: $destination) {
            Section("App") {
                ForEach(SettingsDestination.appPages) { page in
                    sidebarRow(for: page, title: sidebarTitle(for: page))
                }
            }
            Section("Profile") {
                ProfilePickerRow(
                    profiles: profiles.profiles,
                    defaultProfileID: profiles.defaultProfileID,
                    selection: activeProfileSelection,
                    createProfile: createProfile,
                    duplicateProfile: duplicateProfile,
                    makeProfileDefault: makeProfileDefault,
                    manageProfiles: {
                        destination = .manageProfiles
                    }
                )
                .selectionDisabled()
                ForEach(SettingsDestination.visibleProfileEditingPages(profilesAreEmpty: profiles.profiles.isEmpty)) { page in
                    sidebarRow(for: page, title: page.title)
                }
                Divider()
                sidebarRow(for: .manageProfiles, title: SettingsDestination.manageProfiles.title)
            }
            Section {
                ForEach(SettingsDestination.bottomPages) { page in
                    sidebarRow(for: page, title: sidebarTitle(for: page))
                }
            }
        }
    }

    private var dataTabTitle: String {
        issueCenter.issues.isEmpty ? "Data" : "Data (\(issueCenter.issues.count))"
    }

    private func sidebarTitle(for destination: SettingsDestination) -> String {
        destination == .data ? dataTabTitle : destination.title
    }

    private var currentDestination: SettingsDestination {
        destination ?? .general
    }

    private var currentLocation: SettingsLocation {
        let validPath = detailPath.first?.parent == currentDestination ? detailPath : []
        return SettingsLocation(destination: currentDestination, path: validPath)
    }

    private var activeProfile: TerminalProfile? {
        activeProfileID.flatMap {
            profiles.profile(withID: $0)
        }
    }

    @ToolbarContentBuilder
    private var historyToolbar: some ToolbarContent {
        ToolbarItemGroup(placement: .navigation) {
            Button("Back", systemImage: "chevron.backward", action: goBack)
                .disabled(!canGoBackAction)
                .help("Back")
            Button("Forward", systemImage: "chevron.forward", action: goForward)
                .disabled(!canGoForwardAction)
                .help("Forward")
        }
    }

    private var detail: some View {
        NavigationStack(path: $detailPath) {
            rootDetail
                .toolbar {
                    historyToolbar
                }
                .navigationDestination(for: SettingsSubpage.self) { subpage in
                    subpageDetail(for: subpage)
                        .toolbar {
                            historyToolbar
                        }
                }
        }
    }

    @ViewBuilder
    private var rootDetail: some View {
        switch currentDestination {
        case .general:
            GeneralSettingsView(secureKeyboardEntry: secureKeyboardEntry)
                .navigationTitle(SettingsDestination.general.title)
        case .tabs:
            TabsSettingsView()
        case .panes:
            PanesSettingsView()
        case .quickTerminal:
            QuickTerminalSettingsView()
        case .notifications:
            NotificationsSettingsView()
        case .shortcuts:
            ShortcutsSettingsView()
        case .manageProfiles:
            ManageProfilesSettingsView(activeProfileID: activeProfileSelection)
                .navigationTitle(SettingsDestination.manageProfiles.title)
        case .appearance, .window, .shell, .keyboardAndMouse, .terminal:
            profileSettingsDetail(for: currentDestination)
        case .data:
            DataRecoveryView(issueCenter: issueCenter, recovery: recovery)
                .navigationTitle(SettingsDestination.data.title)
        case .crashReports:
            CrashReportsView()
                .navigationTitle(SettingsDestination.crashReports.title)
        }
    }

    @ViewBuilder
    private func subpageDetail(for subpage: SettingsSubpage) -> some View {
        Group {
            switch subpage {
            case .advancedFontSettings:
                if let profile = activeProfile {
                    AdvancedFontSettingsView(profile: profile, update: { mutate in
                        _ = updateProfile(profile.id, mutate)
                    })
                    .navigationTitle(subpage.title)
                    .navigationSubtitle("\(profile.name) profile")
                } else {
                    noProfilePlaceholder
                }
            }
        }
        // The window toolbar always provides unified Back/Forward history controls.
        .navigationBarBackButtonHidden(true)
    }

    @ViewBuilder
    private func profileSettingsDetail(for destination: SettingsDestination) -> some View {
        if
            let section = ProfileSettingsSection(destination: destination),
            let profile = activeProfile {
            ProfileSettingsPage(section: section, profile: profile, update: { mutate in
                updateProfile(profile.id, mutate)
            })
                .navigationSubtitle("\(profile.name) profile")
        } else {
            noProfilePlaceholder
        }
    }

    private var noProfilePlaceholder: some View {
        ContentUnavailableView {
            Label("No Profile to Edit", systemImage: "person.crop.circle.badge.plus")
        } description: {
            Text("Create a profile before you change these settings.")
        } actions: {
            Button("New Profile", action: createProfile)
        }
    }

    private var activeProfileID: TerminalProfile.ID? {
        get { UUID(uuidString: selectedProfileID) }
        nonmutating set {
            selectedProfileID = newValue?.uuidString ?? SettingsView.selectedProfileIDDefault
        }
    }

    private var activeProfileSelection: Binding<TerminalProfile.ID?> {
        Binding(get: {
            activeProfileID
        }, set: {
            activeProfileID = $0
        })
    }

    static func repairedProfileID(
        selectedID: TerminalProfile.ID?,
        profileIDs: [TerminalProfile.ID],
        defaultID: TerminalProfile.ID
    ) -> TerminalProfile.ID? {
        if let selectedID, profileIDs.contains(selectedID) {
            return selectedID
        }
        return profileIDs.isEmpty ? nil : defaultID
    }

    private func repairActiveProfileSelection() {
        activeProfileID = Self.repairedProfileID(
            selectedID: activeProfileID,
            profileIDs: profiles.profiles.map(\.id),
            defaultID: profiles.defaultProfileID
        )
        let repaired = SettingsDestination.repairedDestination(
            currentDestination,
            profilesAreEmpty: profiles.profiles.isEmpty
        )
        destination = repaired
        if let topParent = detailPath.first?.parent, topParent != repaired {
            detailPath = []
        }
        if profiles.profiles.isEmpty {
            history.prune(
                where: { !$0.destination.isProfileDriven },
                fallback: SettingsLocation(destination: repaired)
            )
        }
    }

    private func createProfile() {
        do {
            activeProfileID = try profiles.addNewProfile().id
            destination = SettingsDestination.destinationAfterCreatingProfile(from: currentDestination)
        } catch {
            profileErrorMessage = error.localizedDescription
        }
    }

    private func duplicateProfile() {
        guard let activeProfileID else {
            return
        }
        do {
            self.activeProfileID = try profiles.duplicate(activeProfileID).id
            destination = SettingsDestination.destinationAfterCreatingProfile(from: currentDestination)
        } catch {
            profileErrorMessage = error.localizedDescription
        }
    }

    private func makeProfileDefault() {
        guard let activeProfileID else {
            return
        }
        do {
            try profiles.setDefault(activeProfileID)
        } catch {
            profileErrorMessage = error.localizedDescription
        }
    }

    /// Returns false when the change could not be stored, so callers that
    /// coordinate multi-step operations (theme forking) can roll back.
    private func updateProfile(
        _ id: TerminalProfile.ID,
        _ mutate: (inout TerminalProfile) -> Void
    ) -> Bool {
        guard var profile = profiles.profile(withID: id) else {
            return false
        }
        mutate(&profile)
        do {
            try profiles.update(profile)
            return true
        } catch {
            profileErrorMessage = error.localizedDescription
            return false
        }
    }

    private var profileErrorPresentation: Binding<Bool> {
        Binding(
            get: {
                profileErrorMessage != nil
            },
            set: {
                if !$0 {
                    profileErrorMessage = nil
                }
            }
        )
    }
}

/// Handles the keys of the Settings window that must not depend on which
/// view has focus: Escape closes the window, Command-F starts a search, and
/// Command-[ / Command-] move through page history.
struct SettingsKeyHandler: NSViewRepresentable {
    /// Moves the keyboard focus to the search field.
    var focusSearch: () -> Void = {}
    var goBack: () -> Void = {}
    var goForward: () -> Void = {}
    /// Returns true while a shortcut recorder owns keyDown events.
    var shouldIgnoreKeys: () -> Bool = { false }

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context: Context) -> WindowReaderView {
        let view = WindowReaderView(coordinator: context.coordinator)
        context.coordinator.startMonitoring()
        return view
    }

    func updateNSView(_ nsView: WindowReaderView, context: Context) {
        context.coordinator.window = nsView.window
        context.coordinator.focusSearch = focusSearch
        context.coordinator.goBack = goBack
        context.coordinator.goForward = goForward
        context.coordinator.shouldIgnoreKeys = shouldIgnoreKeys
    }

    static func dismantleNSView(_ nsView: WindowReaderView, coordinator: Coordinator) {
        coordinator.stopMonitoring()
    }

    final class WindowReaderView: NSView {
        weak var coordinator: Coordinator?

        init(coordinator: Coordinator) {
            self.coordinator = coordinator
            super.init(frame: .zero)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) {
            fatalError("init(coder:) is not available")
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            coordinator?.window = window
        }
    }

    @MainActor
    final class Coordinator {
        weak var window: NSWindow?
        var closeWindow: (NSWindow) -> Void = { window in
            window.performClose(nil)
        }
        var focusSearch: () -> Void = {}
        var goBack: () -> Void = {}
        var goForward: () -> Void = {}
        var shouldIgnoreKeys: () -> Bool = { false }
        private var monitor: Any?

        func startMonitoring() {
            guard monitor == nil else {
                return
            }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard
                    let self,
                    let window,
                    event.window === window,
                    window.attachedSheet == nil,
                    !self.shouldIgnoreKeys() else {
                    return event
                }
                // The monitor runs before the main menu, so Command-F does
                // not reach the Find command of the terminal.
                // Caps Lock changes the letter and adds a flag of its own.
                let modifiers = event.modifierFlags
                    .intersection(.deviceIndependentFlagsMask)
                    .subtracting(.capsLock)
                if modifiers == .command {
                    let character = event.charactersIgnoringModifiers?.lowercased()
                    if character == "f" {
                        focusSearch()
                        return nil
                    }
                    // Match both the character (Dvorak/Colemak) and the physical
                    // bracket key codes (German/Spanish/French layouts where
                    // typing '[' or ']' otherwise requires Option), without
                    // hijacking Dvorak's '/' and '=' on those physical keys.
                    if character == "[" || (event.keyCode == 33 && character != "/") {
                        goBack()
                        return nil
                    }
                    if character == "]" || (event.keyCode == 30 && character != "=") {
                        goForward()
                        return nil
                    }
                }
                guard event.keyCode == 53 else {
                    return event
                }

                if let editor = window.firstResponder as? NSTextView {
                    // Some text is being edited. Do not close the window, let
                    // the text view handle the escape button. This includes
                    // a search field with a query or with text that an
                    // input method has not finished. An empty search field
                    // has nothing to cancel, so Escape closes from it.
                    let isEmptySearch = editor.delegate is NSSearchField
                        && editor.string.isEmpty
                        && !editor.hasMarkedText()
                    if !isEmptySearch {
                        return event
                    }
                }

                closeWindow(window)
                return nil
            }
        }

        func stopMonitoring() {
            if let monitor {
                NSEvent.removeMonitor(monitor)
                self.monitor = nil
            }
        }

        deinit {
            if let monitor {
                NSEvent.removeMonitor(monitor)
            }
        }
    }
}

struct SettingsLocation: Equatable, Hashable {
    var destination: SettingsDestination
    var path: [SettingsSubpage] = []
}

/// Linear back/forward navigation history for the Settings window.
struct SettingsNavigationHistory: Equatable {
    private(set) var entries: [SettingsLocation]
    private(set) var index: Int

    init(initial: SettingsLocation) {
        entries = [initial]
        index = 0
    }

    /// Creates history seeded at `location`, including any ancestor pages so
    /// opening directly into a nested subpage can step back to its parent page.
    static func seeded(for location: SettingsLocation) -> SettingsNavigationHistory {
        var history = SettingsNavigationHistory(initial: SettingsLocation(destination: location.destination))
        history.visitWithAncestors(location)
        return history
    }

    var current: SettingsLocation {
        entries[index]
    }

    var canGoBack: Bool {
        index > 0
    }

    var canGoForward: Bool {
        index + 1 < entries.count
    }

    /// Appends `location` and clears any forward history. Ignores redundant
    /// visits to the current location.
    mutating func visit(_ location: SettingsLocation) {
        guard location != current else {
            return
        }
        if index + 1 < entries.count {
            entries.removeSubrange((index + 1)...)
        }
        entries.append(location)
        index = entries.count - 1
    }

    /// Records any ancestor pages of a nested `location` before `location`
    /// itself so Back can always reach the parent page.
    mutating func visitWithAncestors(_ location: SettingsLocation) {
        if !location.path.isEmpty {
            visit(SettingsLocation(destination: location.destination))
            for depth in 1..<location.path.count {
                visit(SettingsLocation(
                    destination: location.destination,
                    path: Array(location.path.prefix(depth))
                ))
            }
        }
        visit(location)
    }

    @discardableResult
    mutating func goBack() -> SettingsLocation? {
        guard canGoBack else {
            return nil
        }
        index -= 1
        return current
    }

    @discardableResult
    mutating func goForward() -> SettingsLocation? {
        guard canGoForward else {
            return nil
        }
        index += 1
        return current
    }

    /// Removes entries that fail `shouldKeep` (deduplicating adjacent entries)
    /// while preserving the relative order of back and forward entries around
    /// the current position.
    mutating func prune(where shouldKeep: (SettingsLocation) -> Bool, fallback: SettingsLocation) {
        let currentKept = shouldKeep(current)
        var before: [SettingsLocation] = []
        var after: [SettingsLocation] = []

        for (offset, entry) in entries.enumerated() where shouldKeep(entry) {
            if offset < index {
                if before.last != entry {
                    before.append(entry)
                }
            } else if offset > index {
                if after.last != entry {
                    after.append(entry)
                }
            }
        }

        let center = currentKept ? current : fallback
        var result = before
        if result.last != center {
            result.append(center)
        }
        let centerIndex = result.count - 1
        for entry in after where result.last != entry {
            result.append(entry)
        }

        entries = result
        index = centerIndex
    }
}

enum SettingsDestination: CaseIterable, Hashable, Identifiable {
    case general
    case tabs
    case panes
    case quickTerminal
    case notifications
    case shortcuts
    case data
    case crashReports

    case appearance
    case window
    case shell
    case keyboardAndMouse
    case terminal
    case manageProfiles

    static let appPages: [Self] = [.general, .tabs, .panes, .quickTerminal, .notifications, .shortcuts]
    static let profilePages: [Self] = [.appearance, .window, .shell, .keyboardAndMouse, .terminal, .manageProfiles]
    static let bottomPages: [Self] = [.data, .crashReports]
    static var sidebarPages: [Self] {
        appPages + profilePages + bottomPages
    }

    static func destinationAfterCreatingProfile(from destination: Self) -> Self {
        destination.isProfileDriven || destination == .manageProfiles ? destination : .appearance
    }

    static func repairedDestination(_ destination: Self, profilesAreEmpty: Bool) -> Self {
        profilesAreEmpty && destination.isProfileDriven ? .manageProfiles : destination
    }

    static func visibleProfileEditingPages(profilesAreEmpty: Bool) -> [Self] {
        profilesAreEmpty ? [] : profilePages.filter(\.isProfileDriven)
    }

    var id: Self {
        self
    }

    var title: String {
        switch self {
        case .general:
            return "General"
        case .tabs:
            return "Tabs"
        case .panes:
            return "Panes"
        case .quickTerminal:
            return "Quick Terminal"
        case .notifications:
            return "Notifications"
        case .shortcuts:
            return "Shortcuts"
        case .manageProfiles:
            return "Manage Profiles"
        case .appearance:
            return "Appearance"
        case .window:
            return "Window"
        case .shell:
            return "Session"
        case .keyboardAndMouse:
            return "Keyboard and Mouse"
        case .terminal:
            return "Terminal"
        case .data:
            return "Data"
        case .crashReports:
            return "Crash Reports"
        }
    }

    var systemImage: String {
        switch self {
        case .general:
            return "gearshape.fill"
        case .tabs:
            return "rectangle.topthird.inset.filled"
        case .panes:
            return "rectangle.split.2x1"
        case .quickTerminal:
            return "bolt.horizontal.fill"
        case .notifications:
            return "bell.fill"
        case .shortcuts:
            return "command"
        case .manageProfiles:
            return "person.2.badge.gearshape.fill"
        case .appearance:
            return "paintpalette.fill"
        case .window:
            return "macwindow"
        case .shell:
            return "switch.2"
        case .keyboardAndMouse:
            return "keyboard.fill"
        case .terminal:
            return "apple.terminal.fill"
        case .data:
            return "externaldrive.fill.badge.checkmark"
        case .crashReports:
            return "exclamationmark.triangle.fill"
        }
    }

    var iconStyle: SettingsIconStyle {
        switch self {
        case .general, .shell:
            return .systemGray
        case .tabs, .panes, .quickTerminal, .window, .manageProfiles:
            return .systemBlue
        case .appearance:
            return .appleIntelligenceSpectrum
        case .notifications:
            return .notificationRed
        case .shortcuts:
            return .silverGradient
        case .data, .crashReports:
            return .aboutGray
        case .keyboardAndMouse:
            return .keyboardGray
        case .terminal:
            return .terminalDarkGreen
        }
    }

    var isProfileDriven: Bool {
        switch self {
        case .appearance, .window, .shell, .keyboardAndMouse, .terminal:
            return true
        case .general, .tabs, .panes, .quickTerminal, .notifications, .shortcuts, .manageProfiles, .data, .crashReports:
            return false
        }
    }
}

#Preview("Settings") {
    SettingsView(
        issueCenter: SettingsPreviewData.issueCenter,
        recovery: SettingsPreviewData.recovery,
        secureKeyboardEntry: SecureKeyboardEntry(isEnabled: false)
    )
    .environmentObject(SettingsPreviewData.profiles)
    .environmentObject(SettingsPreviewData.themes)
    .environmentObject(SettingsPreviewData.themeIndex)
    .environmentObject(SystemAppearance(isDark: false))
    .defaultAppStorage(SettingsPreviewData.defaults)
    .frame(width: 960, height: 640)
}
