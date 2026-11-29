import AppKit
import Sparkle
import SwiftUI

/// App-level (non-profile) settings, persisted via AppStorage
struct GeneralSettingsView: View {
    @EnvironmentObject private var profiles: ProfileStore
    private let groups: TerminalWindowManager
    @Bindable private var secureKeyboardEntry: SecureKeyboardEntry
    @AppStorage(WindowOpener.newTabsUseCurrentDirectoryKey) private var newTabsUseCurrentDirectory = WindowOpener.newTabsUseCurrentDirectoryDefault
    @AppStorage(WindowOpener.newTabsUseCurrentProfileKey) private var newTabsUseCurrentProfile = WindowOpener.newTabsUseCurrentProfileDefault
    @AppStorage(RestoreStore.restoredRowsLimitKey) private var restoredRowsLimit = RestoreStore.restoredRowsLimitDefault
    @AppStorage(ProgramResumePreferences.modeKey) private var programResumeModeRaw = ProgramResumePreferences.defaultMode.rawValue
    @AppStorage(ProgramResumePreferences.useOsc7FallbackKey) private var programResumeUseOsc7 = ProgramResumePreferences.defaultUseOsc7Fallback
    @AppStorage(ProgramResumePreferences.allowRootKey) private var programResumeAllowRoot = ProgramResumePreferences.defaultAllowRoot
    @State private var showingTrustedResumePrograms = false
    @AppStorage(StartupGroups.startupModeKey) private var startupMode = StartupGroups.startupModeDefault
    @AppStorage(StartupGroups.startupProfileIDKey) private var startupProfileID = StartupGroups.startupProfileIDDefault
    @State private var startupSelectionRevision = 0
    @AppStorage(TerminalSessionController.useMetalRendererKey) private var useMetalRenderer = TerminalSessionController.useMetalRendererDefault
    @AppStorage(TerminalSessionController.copyOnSelectKey) private var copyOnSelect = TerminalSessionController.copyOnSelectDefault
    @AppStorage(TabStripPreferences.trackRunningProgramsKey) private var trackRunningPrograms = TabStripPreferences.trackRunningProgramsDefault
    @AppStorage(InsertPathHistory.showsRecentPathsKey) private var showInsertPathRecentPaths = InsertPathHistory.showsRecentPathsDefault
    @State private var errorMessage: String?
    @State private var siblingAppURL: URL?

    @MainActor
    init(groups: TerminalWindowManager? = nil, secureKeyboardEntry: SecureKeyboardEntry? = nil) {
        self.groups = groups ?? .shared
        self.secureKeyboardEntry = secureKeyboardEntry ?? .shared
    }

    private func startupBinding(for group: TerminalTabGroup) -> Binding<Bool> {
        Binding(get: { _ = startupSelectionRevision
            return StartupGroups.ids().contains(group.id)
        }, set: { selected in
            var ids = StartupGroups.ids()
            if selected {
                ids.insert(group.id)
            } else {
                ids.remove(group.id)
            }
            StartupGroups.set(ids, orderedBy: groups.groups.map(\.id))
            startupSelectionRevision += 1
        })
    }

    var body: some View {
        Form {
            Section(SettingID.generalSectionStartup.title) {
                Picker(SettingID.generalStartupOpen.title, selection: $startupMode) {
                    Text("A new group with the default profile").tag("default")
                    Text("A new group with this profile").tag("profile")
                    Text("These groups").tag("groups")
                }
                .settingsAnchor(.generalStartupOpen)
                if startupMode == "profile" {
                    Picker(SettingID.generalStartupProfile.title, selection: $startupProfileID) {
                        ForEach(profiles.profiles) { profile in
                            Text(profile.name).tag(profile.id.uuidString)
                        }
                    }
                    .settingsAnchor(.generalStartupProfile)
                } else if startupMode == "groups" {
                    ForEach(groups.groups) { group in
                        Toggle(group.name, isOn: startupBinding(for: group))
                            .settingsAnchor(.generalStartupGroups)
                    }
                }
                Text("Used only when there is no group to show.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Stepper(
                    "Restore up to \(restoredRowsLimit) rows when a saved session opens",
                    value: $restoredRowsLimit,
                    in: 0...100_000,
                    step: 100
                )
                .settingsAnchor(.generalRestoreRows)
                Text("Set the value to 0 to restore no terminal text.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .settingsAnchor(.generalRestoreRows)

                Picker("Program resume", selection: programResumeModeBinding) {
                    ForEach(ProgramResumeMode.allCases) { mode in
                        Text(mode.title).tag(mode)
                    }
                }
                .settingsAnchor(.generalProgramResume)
                HStack {
                    Text("Lets programs that support OSC 7577 register how to resume after a quit or restart.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Trusted Programs…") {
                        showingTrustedResumePrograms = true
                    }
                    .controlSize(.small)
                }
                .settingsAnchor(.generalProgramResume)
                Toggle("Use shell working directory (OSC 7) when a program omits its directory", isOn: $programResumeUseOsc7)
                    .settingsAnchor(.generalProgramResumeUseOsc7)
                Toggle("Allow program resume when running as root", isOn: $programResumeAllowRoot)
                    .settingsAnchor(.generalProgramResumeAllowRoot)
            }

            Section(SettingID.generalSectionNewWindows.title) {
                if profiles.profiles.isEmpty {
                    LabeledContent(SettingID.generalDefaultProfile.title) {
                        Text("Built-in defaults")
                    }
                    .settingsAnchor(.generalDefaultProfile)
                } else {
                    Picker(SettingID.generalDefaultProfile.title, selection: defaultProfileBinding) {
                        ForEach(profiles.profiles) { profile in
                            Text(profile.name).tag(profile.id)
                        }
                    }
                    .help("Used for new windows, and wherever no explicit profile is chosen")
                    .settingsAnchor(.generalDefaultProfile)
                }

                Toggle(SettingID.generalNewTabsCurrentDirectory.title, isOn: $newTabsUseCurrentDirectory)
                    .settingsAnchor(.generalNewTabsCurrentDirectory)
                Toggle(SettingID.generalNewTabsCurrentProfile.title, isOn: $newTabsUseCurrentProfile)
                    .settingsAnchor(.generalNewTabsCurrentProfile)
            }
            Section("Input") {
                Toggle(SettingID.generalSecureKeyboardEntry.title, isOn: $secureKeyboardEntry.isEnabled)
                    .settingsAnchor(.generalSecureKeyboardEntry)
                Text("Prevents other apps from reading what you type.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .settingsAnchor(.generalSecureKeyboardEntry)
                Toggle(SettingID.generalInsertPathRecentPaths.title, isOn: $showInsertPathRecentPaths)
                    .settingsAnchor(.generalInsertPathRecentPaths)
                Text("Lists recently chosen paths first in Insert Path.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .settingsAnchor(.generalInsertPathRecentPaths)
            }
            Section("Selection") {
                Toggle(SettingID.generalCopyOnSelection.title, isOn: $copyOnSelect)
                    .settingsAnchor(.generalCopyOnSelection)
                Text("Copies the selected text to the clipboard when you complete a selection.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .settingsAnchor(.generalCopyOnSelection)
            }
            Section("Rendering") {
                Toggle(SettingID.generalUseMetal.title, isOn: metalRendererBinding)
                    .settingsAnchor(.generalUseMetal)
            }
            Section("Running programs") {
                Toggle(SettingID.generalTrackRunningPrograms.title, isOn: $trackRunningPrograms)
                    .settingsAnchor(.generalTrackRunningPrograms)
                Text("Checks which program runs in each pane. Tab icons, generated tab titles, pane headers, the Sessions window and the busy check when you close a group use it. When it is off, these do not show the program, and Tecolot uses less CPU on this Mac and on remote hosts.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .settingsAnchor(.generalTrackRunningPrograms)
            }
            if UpdaterModel.shared.updatesEnabled {
                let channel = ReleaseChannel.current
                Section(SettingID.generalSectionUpdates.title) {
                    Toggle(SettingID.generalCheckForUpdates.title, isOn: automaticUpdateChecksBinding)
                        .settingsAnchor(.generalCheckForUpdates)
                    Toggle(SettingID.generalDownloadUpdates.title, isOn: automaticUpdateDownloadsBinding)
                        .disabled(!updater.automaticallyChecksForUpdates)
                        .settingsAnchor(.generalDownloadUpdates)
                    LabeledContent(SettingID.generalReleaseChannel.title) {
                        HStack(spacing: 12) {
                            Text(channel.displayName)
                                .foregroundStyle(.secondary)
                            if let sibling = channel.sibling {
                                Button(siblingAppURL != nil ? "Open \(sibling.appDisplayName)" : "Install \(sibling.appDisplayName)…") {
                                    channel.openOrInstallSibling()
                                }
                            }
                        }
                    }
                    .settingsAnchor(.generalReleaseChannel)
                    Text(
                        channel == .preview
                            ? "You are running a preview build. Stable Tecolot installs alongside it with separate settings."
                            : "Tecolot Preview installs alongside Tecolot with separate settings so you can try early changes safely."
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .settingsAnchor(.generalReleaseChannel)
                }
            }
        }
        .formStyle(.grouped)
        .padding()
        .onAppear {
            refreshSiblingChannelState()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            refreshSiblingChannelState()
        }
        .alert("Could Not Change Default Profile", isPresented: errorPresentation) {
            Button("OK") {
                errorMessage = nil
            }
        } message: {
            Text(errorMessage ?? "An unknown error occurred.")
        }
        .sheet(isPresented: $showingTrustedResumePrograms) {
            ManageTrustedResumeProgramsView(trustStore: ResumeTrustStore.shared)
        }
    }

    private var programResumeModeBinding: Binding<ProgramResumeMode> {
        Binding(
            get: {
                ProgramResumeMode(rawValue: programResumeModeRaw) ?? ProgramResumePreferences.defaultMode
            },
            set: { newMode in
                programResumeModeRaw = newMode.rawValue
                ProgramResumePreferences.handleModeChange(to: newMode)
            }
        )
    }

    private var defaultProfileBinding: Binding<TerminalProfile.ID> {
        Binding(
            get: {
                profiles.defaultProfileID
            },
            set: { id in
                do {
                    try profiles.setDefault(id)
                } catch {
                    errorMessage = error.localizedDescription
                }
            }
        )
    }

    // Sparkle keeps these in UserDefaults itself, so they are read straight from
    // the updater rather than mirrored through @AppStorage.
    private var updater: SPUUpdater {
        UpdaterModel.shared.updater
    }

    private var automaticUpdateChecksBinding: Binding<Bool> {
        Binding(
            get: {
                updater.automaticallyChecksForUpdates
            },
            set: {
                updater.automaticallyChecksForUpdates = $0
            }
        )
    }

    private var automaticUpdateDownloadsBinding: Binding<Bool> {
        Binding(
            get: {
                updater.automaticallyDownloadsUpdates
            },
            set: {
                updater.automaticallyDownloadsUpdates = $0
            }
        )
    }

    private var metalRendererBinding: Binding<Bool> {
        Binding(
            get: {
                useMetalRenderer
            },
            set: { enabled in
                useMetalRenderer = enabled
                TerminalSessionRegistry.shared.setUseMetalRenderer(enabled)
            }
        )
    }

    private func refreshSiblingChannelState() {
        siblingAppURL = ReleaseChannel.current.siblingApplicationURL()
    }

    private var errorPresentation: Binding<Bool> {
        Binding(
            get: {
                errorMessage != nil
            },
            set: {
                if !$0 {
                    errorMessage = nil
                }
            }
        )
    }
}

#Preview("General") {
    GeneralSettingsView(
        groups: TerminalWindowManager(registry: TerminalSessionRegistry()),
        secureKeyboardEntry: SecureKeyboardEntry(isEnabled: false)
    )
    .environmentObject(SettingsPreviewData.profiles)
    .defaultAppStorage(SettingsPreviewData.defaults)
    .frame(width: 640, height: 520)
}
