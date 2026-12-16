//
//  QuickTerminalSettingsView.swift
//  Tecolot
//
//  Settings → Quick Terminal page: global hotkey recorder, host/profile selection,
//  focus behavior, edge/display/size layout with schematic preview, and custom
//  window appearance.
//

import AppKit
import Observation
import SwiftUI
import TecolotSessionClient

/// Coordinates global hotkey recording inside Settings → Quick Terminal.
@MainActor
@Observable
final class GlobalHotkeyRecorderController {
    private(set) var isRecording = false
    private(set) var liveModifiers: ShortcutModifiers = []
    private(set) var validationMessage: String?

    @ObservationIgnored private var eventMonitor: Any?
    @ObservationIgnored private var resignObserver: NSObjectProtocol?
    @ObservationIgnored private weak var activeRecorderView: NSView?
    @ObservationIgnored private var onCommit: ((QuickTerminalHotkey?) -> Void)?

    func toggleRecording(onCommit: @escaping (QuickTerminalHotkey?) -> Void) {
        if isRecording {
            stopRecording()
        } else {
            beginRecording(onCommit: onCommit)
        }
    }

    func beginRecording(onCommit: @escaping (QuickTerminalHotkey?) -> Void) {
        stopRecording()
        self.onCommit = onCommit
        isRecording = true
        liveModifiers = []
        validationMessage = nil
        AppShortcutStore.shared.isRecording = true
        GlobalHotkeyManager.shared.setSuspended(true, reason: "quickTerminalRecorder")

        if let window = activeRecorderView?.window ?? NSApp.keyWindow, window.firstResponder is NSText {
            window.makeFirstResponder(nil)
        }

        eventMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.keyDown, .flagsChanged, .leftMouseDown, .rightMouseDown, .otherMouseDown]
        ) { [weak self] event in
            guard let self else {
                return event
            }
            return self.handleEvent(event)
        }
        resignObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didResignKeyNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.stopRecording()
            }
        }
    }

    func stopRecording(clearMessage: Bool = false) {
        if let eventMonitor {
            NSEvent.removeMonitor(eventMonitor)
            self.eventMonitor = nil
        }
        if let resignObserver {
            NotificationCenter.default.removeObserver(resignObserver)
            self.resignObserver = nil
        }
        let wasRecording = isRecording
        isRecording = false
        liveModifiers = []
        onCommit = nil
        if wasRecording {
            AppShortcutStore.shared.isRecording = false
            GlobalHotkeyManager.shared.setSuspended(false, reason: "quickTerminalRecorder")
        }
        if clearMessage {
            validationMessage = nil
        }
    }

    func setActiveRecorderView(_ view: NSView?) {
        activeRecorderView = view
    }

    func clearValidationMessage() {
        validationMessage = nil
    }

    @discardableResult
    func handleEvent(_ event: NSEvent) -> NSEvent? {
        guard isRecording else {
            return event
        }
        switch event.type {
        case .leftMouseDown, .rightMouseDown, .otherMouseDown:
            if !isPointInsideActiveRecorder(event) {
                stopRecording()
            }
            return event

        case .flagsChanged:
            liveModifiers = ShortcutModifiers(nsModifierFlags: event.modifierFlags)
            return event

        case .keyDown:
            break

        default:
            return event
        }

        let mods = ShortcutModifiers(nsModifierFlags: event.modifierFlags)

        // Bare Escape cancels recording without closing Settings.
        if event.keyCode == 53, mods.isEmpty {
            stopRecording(clearMessage: true)
            return nil
        }

        // Bare Delete / Forward Delete clears the hotkey.
        if (event.keyCode == 51 || event.keyCode == 117), mods.isEmpty {
            let commit = onCommit
            stopRecording(clearMessage: true)
            commit?(nil)
            return nil
        }

        switch QuickTerminalHotkey.capture(from: event) {
        case .valid(let hotkey):
            let commit = onCommit
            stopRecording(clearMessage: true)
            commit?(hotkey)
        case .rejected(let message):
            validationMessage = message
        }
        return nil
    }

    private func isPointInsideActiveRecorder(_ event: NSEvent) -> Bool {
        guard let view = activeRecorderView,
              let viewWindow = view.window,
              event.window === viewWindow
        else {
            return false
        }
        let point = view.convert(event.locationInWindow, from: nil)
        return view.bounds.contains(point)
    }
}

/// App-level Quick Terminal settings page.
struct QuickTerminalSettingsView: View {
    @EnvironmentObject private var profiles: ProfileStore
    @State private var recorder = GlobalHotkeyRecorderController()
    @State private var quickTerminal = QuickTerminalController.shared
    @State private var hotkeyManager = GlobalHotkeyManager.shared
    @State private var shortcuts = AppShortcutStore.shared

    @AppStorage(QuickTerminalSettings.hotkeyKey) private var hotkeyData: Data?
    @AppStorage(QuickTerminalSettings.hostKey) private var hostData: Data?
    @AppStorage(QuickTerminalSettings.profileIDKey) private var profileIDString = ""
    @AppStorage(QuickTerminalSettings.hideOnFocusLossKey) private var hideOnFocusLoss = QuickTerminalSettings.hideOnFocusLossDefault
    @AppStorage(QuickTerminalSettings.animateTransitionKey) private var animateTransition = QuickTerminalSettings.animateTransitionDefault
    @AppStorage(QuickTerminalSettings.edgeKey) private var edge = QuickTerminalSettings.edgeDefault
    @AppStorage(QuickTerminalSettings.screenTargetKey) private var screenTarget = QuickTerminalSettings.screenTargetDefault
    @AppStorage(QuickTerminalSettings.widthFractionKey) private var widthFraction = QuickTerminalSettings.widthFractionDefault
    @AppStorage(QuickTerminalSettings.heightFractionKey) private var heightFraction = QuickTerminalSettings.heightFractionDefault
    @AppStorage(QuickTerminalSettings.styleModeKey) private var styleMode = QuickTerminalSettings.styleModeDefault
    @AppStorage(QuickTerminalSettings.customPaneStyleKey) private var customPaneStyle = QuickTerminalSettings.customPaneStyleDefault
    @AppStorage(QuickTerminalSettings.customShowPaneHeadersKey) private var customShowPaneHeaders = QuickTerminalSettings.customShowPaneHeadersDefault
    @AppStorage(QuickTerminalSettings.customBackdropKey) private var customBackdrop = QuickTerminalSettings.customBackdropDefault
    @AppStorage(QuickTerminalSettings.customBackgroundOpacityKey) private var customBackgroundOpacity = QuickTerminalSettings.customBackgroundOpacityDefault

    @State private var knownRemoteHosts: [String] = []

    private var currentHotkey: QuickTerminalHotkey? {
        hotkeyData.flatMap { try? JSONDecoder().decode(QuickTerminalHotkey.self, from: $0) }
    }

    private var currentHost: QuickTerminalHostTarget {
        hostData.flatMap { try? JSONDecoder().decode(QuickTerminalHostTarget.self, from: $0) } ?? .local
    }

    private var conflictingAppActions: [AppShortcutDescriptor] {
        guard let combo = currentHotkey?.keyCombo else {
            return []
        }
        return AppShortcutCatalog.all.filter { descriptor in
            shortcuts.shortcut(for: descriptor.id) == combo
        }
    }

    private enum HostSelection: Hashable {
        case local
        case localPersistent
        case remote(String)
        case chooseOther
    }

    private var hostSelection: Binding<HostSelection> {
        Binding(
            get: {
                switch currentHost {
                case .local:
                    return .local
                case .localPersistent:
                    return .localPersistent
                case .remote(let destination):
                    return .remote(destination)
                }
            },
            set: { selection in
                switch selection {
                case .local:
                    storeHost(.local)
                case .localPersistent:
                    storeHost(.localPersistent)
                case .remote(let destination):
                    storeHost(.remote(destination))
                case .chooseOther:
                    if let destination = RemoteDestinationPanel.run() {
                        RecentRemoteDestinations().record(destination)
                        reloadKnownRemoteHosts()
                        storeHost(.remote(destination))
                    }
                }
            }
        )
    }

    private var availableRemoteHosts: [String] {
        var list = knownRemoteHosts
        if case .remote(let active) = currentHost, !list.contains(active) {
            list.insert(active, at: 0)
        }
        return list
    }

    var body: some View {
        Form {
            Section(SettingID.quickTerminalSectionGeneral.title) {
                hotkeyRow
                    .settingsAnchor(.quickTerminalShortcut)

                hostRow
                    .settingsAnchor(.quickTerminalHost)

                Picker(SettingID.quickTerminalProfile.title, selection: $profileIDString) {
                    Text("Default profile").tag("")
                    if !profiles.profiles.isEmpty {
                        Divider()
                        ForEach(profiles.profiles) { profile in
                            Text(profile.name).tag(profile.id.uuidString)
                        }
                    }
                }
                .settingsAnchor(.quickTerminalProfile)

                Toggle(SettingID.quickTerminalHideOnFocusLoss.title, isOn: $hideOnFocusLoss)
                    .settingsAnchor(.quickTerminalHideOnFocusLoss)
                Text("Hides the Quick Terminal when you click another window. Your session keeps running.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .settingsAnchor(.quickTerminalHideOnFocusLoss)

                Toggle(SettingID.quickTerminalAnimate.title, isOn: $animateTransition)
                    .settingsAnchor(.quickTerminalAnimate)
                Text("Slide in and out from the pinned edge. Turn off to appear and hide immediately.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .settingsAnchor(.quickTerminalAnimate)
            }

            Section(SettingID.quickTerminalSectionWindow.title) {
                Picker(SettingID.quickTerminalPinTo.title, selection: $edge) {
                    ForEach(QuickTerminalEdge.allCases) { option in
                        Text(option.title).tag(option)
                    }
                }
                .settingsAnchor(.quickTerminalPinTo)

                Picker(SettingID.quickTerminalOpenOn.title, selection: $screenTarget) {
                    ForEach(QuickTerminalScreenTarget.allCases) { option in
                        Text(option.title).tag(option)
                    }
                }
                .settingsAnchor(.quickTerminalOpenOn)

                LabeledContent(SettingID.quickTerminalWidth.title) {
                    HStack(spacing: 10) {
                        Slider(
                            value: $widthFraction,
                            in: QuickTerminalSettings.minSizeFraction...QuickTerminalSettings.maxSizeFraction,
                            step: 0.05
                        )
                        Text("\(Int(round(widthFraction * 100)))%")
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                            .frame(width: 40, alignment: .trailing)
                    }
                }
                .settingsAnchor(.quickTerminalWidth)

                LabeledContent(SettingID.quickTerminalHeight.title) {
                    HStack(spacing: 10) {
                        Slider(
                            value: $heightFraction,
                            in: QuickTerminalSettings.minSizeFraction...QuickTerminalSettings.maxSizeFraction,
                            step: 0.05
                        )
                        Text("\(Int(round(heightFraction * 100)))%")
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                            .frame(width: 40, alignment: .trailing)
                    }
                }
                .settingsAnchor(.quickTerminalHeight)

                QuickTerminalPlacementPreview(
                    edge: edge,
                    widthFraction: widthFraction,
                    heightFraction: heightFraction
                )
                .frame(height: 112)
                .accessibilityLabel("Quick Terminal placement preview")
            }

            Section(SettingID.quickTerminalSectionAppearance.title) {
                Picker(SettingID.quickTerminalStyle.title, selection: $styleMode) {
                    ForEach(QuickTerminalStyleMode.allCases) { mode in
                        Text(mode.title).tag(mode)
                    }
                }
                .settingsAnchor(.quickTerminalStyle)

                if styleMode == .custom {
                    Picker(SettingID.quickTerminalPaneStyle.title, selection: $customPaneStyle) {
                        ForEach(GlobalAppearanceSettings.PaneStyle.allCases, id: \.self) { option in
                            Text(option.title).tag(option)
                        }
                    }
                    .settingsAnchor(.quickTerminalPaneStyle)

                    Toggle(SettingID.quickTerminalShowHeaders.title, isOn: $customShowPaneHeaders)
                        .settingsAnchor(.quickTerminalShowHeaders)

                    Picker(SettingID.quickTerminalBackground.title, selection: $customBackdrop) {
                        ForEach(GlobalAppearanceSettings.Backdrop.allCases, id: \.self) { option in
                            Text(option.title).tag(option)
                        }
                    }
                    .settingsAnchor(.quickTerminalBackground)

                    LabeledContent(SettingID.quickTerminalOpacity.title) {
                        HStack(spacing: 10) {
                            Slider(
                                value: $customBackgroundOpacity,
                                in: QuickTerminalSettings.minOpacity...QuickTerminalSettings.maxOpacity,
                                step: 0.01
                            )
                            Text("\(Int(round(customBackgroundOpacity * 100)))%")
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                                .frame(width: 40, alignment: .trailing)
                        }
                    }
                    .settingsAnchor(.quickTerminalOpacity)
                }
            }
        }
        .formStyle(.grouped)
        .padding()
        .navigationTitle("Quick Terminal")
        .onAppear {
            reloadKnownRemoteHosts()
        }
        .onDisappear {
            recorder.stopRecording(clearMessage: true)
        }
    }

    @ViewBuilder
    private var hotkeyRow: some View {
        VStack(alignment: .leading, spacing: 6) {
            LabeledContent(SettingID.quickTerminalShortcut.title) {
                HStack(spacing: 6) {
                    Button {
                        recorder.toggleRecording { newHotkey in
                            storeHotkey(newHotkey)
                        }
                    } label: {
                        Text(recorderPillLabel)
                            .font(.system(.body, design: .rounded).weight(.medium))
                            .foregroundStyle(recorderPillForeground)
                            .frame(minWidth: 120)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 4)
                            .background(
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .fill(recorder.isRecording ? Color.accentColor.opacity(0.16) : Color.primary.opacity(0.06))
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .strokeBorder(
                                        recorder.isRecording ? Color.accentColor : Color.secondary.opacity(0.28),
                                        lineWidth: recorder.isRecording ? 1.5 : 1
                                    )
                            )
                    }
                    .buttonStyle(.plain)
                    .background(RecorderViewAnchor { view in
                        recorder.setActiveRecorderView(view)
                    })
                    .accessibilityLabel("Quick Terminal shortcut")
                    .accessibilityValue(currentHotkey?.accessibilityLabel ?? "None")

                    if currentHotkey != nil && !recorder.isRecording {
                        Button {
                            recorder.clearValidationMessage()
                            storeHotkey(nil)
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                        .help("Clear shortcut")
                        .accessibilityLabel("Clear shortcut")
                    }
                }
            }

            if let message = recorder.validationMessage {
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.red)
            } else if let error = hotkeyManager.lastRegistrationError {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.red)
            } else if !conflictingAppActions.isEmpty {
                let names = conflictingAppActions.map(\.title).joined(separator: ", ")
                Text("Also assigned to \(names) inside Tecolot. The global shortcut takes precedence.")
                    .font(.caption)
                    .foregroundStyle(.orange)
            } else {
                Text("Press from any app to show or hide the Quick Terminal. Try Control-` or Option-Space.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder
    private var hostRow: some View {
        VStack(alignment: .leading, spacing: 6) {
            Picker(SettingID.quickTerminalHost.title, selection: hostSelection) {
                Text("This Mac").tag(HostSelection.local)
                Text("This Mac (Persistent)").tag(HostSelection.localPersistent)
                if !availableRemoteHosts.isEmpty {
                    Divider()
                    ForEach(availableRemoteHosts, id: \.self) { host in
                        Text(host).tag(HostSelection.remote(host))
                    }
                }
                Divider()
                Text("Other Remote Host…").tag(HostSelection.chooseOther)
            }

            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(hostCaption)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                if quickTerminal.hasLiveSession {
                    Button("Restart Quick Terminal") {
                        quickTerminal.restartSession(confirmingIn: NSApp.keyWindow)
                    }
                    .controlSize(.small)
                }
            }
        }
    }

    private var hostCaption: String {
        if currentHost.isPersistent {
            return "Applies when a new Quick Terminal session starts. Pressing ⌘W hides the Quick Terminal while keeping your session running in the Quick Terminal group; use Terminal → Terminate Session to end it."
        }
        return "Applies when a new Quick Terminal session starts. Pressing ⌘W hides the Quick Terminal while keeping your shell running in the Quick Terminal group."
    }

    private var recorderPillLabel: String {
        if recorder.isRecording {
            let mods = recorder.liveModifiers.displayString
            return mods.isEmpty ? "Type shortcut…" : "\(mods)…"
        }
        return currentHotkey?.displayString ?? "Record Shortcut"
    }

    private var recorderPillForeground: Color {
        if recorder.isRecording {
            return .accentColor
        }
        return currentHotkey == nil ? .secondary : .primary
    }

    private func storeHotkey(_ hotkey: QuickTerminalHotkey?) {
        if let hotkey, let encoded = try? JSONEncoder().encode(hotkey) {
            hotkeyData = encoded
        } else {
            hotkeyData = nil
        }
    }

    private func storeHost(_ host: QuickTerminalHostTarget) {
        if let encoded = try? JSONEncoder().encode(host) {
            hostData = encoded
        }
    }

    private func reloadKnownRemoteHosts() {
        let recents = RecentRemoteDestinations().destinations
        let aliases = (try? SSHHostAliases.list()) ?? []
        var seen = Set<String>()
        knownRemoteHosts = (recents + aliases).filter { seen.insert($0).inserted }
    }
}

private struct RecorderViewAnchor: NSViewRepresentable {
    let onView: (NSView?) -> Void

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        DispatchQueue.main.async {
            onView(view)
        }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        DispatchQueue.main.async {
            onView(nsView)
        }
    }
}

private struct QuickTerminalPlacementPreview: View {
    let edge: QuickTerminalEdge
    let widthFraction: Double
    let heightFraction: Double

    var body: some View {
        GeometryReader { proxy in
            let outer = proxy.size
            let displayHeight = max(72, outer.height - 8)
            let displayWidth = min(outer.width, displayHeight * 16 / 10)
            let menuBarHeight: CGFloat = 10
            let contentSize = CGSize(width: displayWidth, height: displayHeight - menuBarHeight)

            let rectW = max(16, contentSize.width * QuickTerminalSettings.clampFraction(widthFraction))
            let rectH = max(14, contentSize.height * QuickTerminalSettings.clampFraction(heightFraction))

            let rectX: CGFloat = switch edge {
            case .top, .bottom:
                (contentSize.width - rectW) / 2
            case .left:
                0
            case .right:
                contentSize.width - rectW
            }

            let rectY: CGFloat = switch edge {
            case .top:
                menuBarHeight
            case .bottom:
                displayHeight - rectH
            case .left, .right:
                menuBarHeight + (contentSize.height - rectH) / 2
            }

            ZStack(alignment: .topLeading) {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Color.secondary.opacity(0.10))
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(Color.secondary.opacity(0.32), lineWidth: 1)
                    )

                Rectangle()
                    .fill(Color.secondary.opacity(0.22))
                    .frame(width: displayWidth, height: menuBarHeight)

                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .fill(Color.accentColor.opacity(0.28))
                    .overlay(
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .strokeBorder(Color.accentColor, lineWidth: 1.5)
                    )
                    .frame(width: rectW, height: rectH)
                    .offset(x: rectX, y: rectY)
            }
            .frame(width: displayWidth, height: displayHeight)
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

#Preview("Quick Terminal") {
    QuickTerminalSettingsView()
        .environmentObject(SettingsPreviewData.profiles)
        .defaultAppStorage(SettingsPreviewData.defaults)
        .frame(width: 650, height: 680)
}
