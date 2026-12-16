//
//  QuickTerminalPreferences.swift
//  Tecolot
//
//  Persisted settings, hotkey representation, host targets, and saved split state
//  for the Quick Terminal overlay.
//

import AppKit
import Carbon.HIToolbox
import Foundation

/// Screen edge the Quick Terminal pins against and slides from.
nonisolated enum QuickTerminalEdge: String, CaseIterable, Codable, Hashable, Sendable, Identifiable {
    case top
    case bottom
    case left
    case right

    var id: Self { self }

    var title: String {
        switch self {
        case .top:
            "Top"
        case .bottom:
            "Bottom"
        case .left:
            "Left"
        case .right:
            "Right"
        }
    }

    var isHorizontal: Bool {
        self == .top || self == .bottom
    }
}

/// Display selection rule when summoning the Quick Terminal.
nonisolated enum QuickTerminalScreenTarget: String, CaseIterable, Codable, Hashable, Sendable, Identifiable {
    case mouse
    case activeWindow
    case primary

    var id: Self { self }

    var title: String {
        switch self {
        case .mouse:
            "Display with mouse pointer"
        case .activeWindow:
            "Active window's display"
        case .primary:
            "Primary display"
        }
    }
}

/// Where new Quick Terminal sessions launch.
nonisolated enum QuickTerminalHostTarget: Codable, Equatable, Hashable, Sendable {
    case local
    case localPersistent
    case remote(String)

    private enum Kind: String, Codable {
        case local
        case localPersistent
        case remote
    }

    private enum CodingKeys: String, CodingKey {
        case kind
        case destination
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let kind = try container.decode(Kind.self, forKey: .kind)
        switch kind {
        case .local:
            self = .local
        case .localPersistent:
            self = .localPersistent
        case .remote:
            let destination = try container.decode(String.self, forKey: .destination)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            self = destination.isEmpty ? .local : .remote(destination)
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .local:
            try container.encode(Kind.local, forKey: .kind)
        case .localPersistent:
            try container.encode(Kind.localPersistent, forKey: .kind)
        case .remote(let destination):
            try container.encode(Kind.remote, forKey: .kind)
            try container.encode(destination, forKey: .destination)
        }
    }

    var title: String {
        switch self {
        case .local:
            "This Mac"
        case .localPersistent:
            "This Mac (Persistent)"
        case .remote(let destination):
            destination
        }
    }

    var isPersistent: Bool {
        switch self {
        case .local:
            false
        case .localPersistent, .remote:
            true
        }
    }

    var remoteDestination: String? {
        if case .remote(let destination) = self {
            return destination
        }
        return nil
    }
}

/// Whether the Quick Terminal inherits workspace pane styling or uses its own look.
nonisolated enum QuickTerminalStyleMode: String, CaseIterable, Codable, Hashable, Sendable, Identifiable {
    case inherit
    case custom

    var id: Self { self }

    var title: String {
        switch self {
        case .inherit:
            "Match workspace windows"
        case .custom:
            "Custom"
        }
    }
}

/// Validation result when capturing a global Quick Terminal hotkey.
nonisolated enum GlobalHotkeyCaptureResult: Equatable, Sendable {
    case valid(QuickTerminalHotkey)
    case rejected(String)
}

/// System-wide hotkey registered via Carbon `RegisterEventHotKey`.
nonisolated struct QuickTerminalHotkey: Codable, Equatable, Hashable, Sendable {
    let keyCode: UInt16
    let modifiers: ShortcutModifiers
    let key: ShortcutKey

    init(keyCode: UInt16, modifiers: ShortcutModifiers, key: ShortcutKey) {
        self.keyCode = keyCode
        self.modifiers = modifiers
        self.key = key
    }

    var keyCombo: KeyCombo {
        KeyCombo(key, modifiers: modifiers)
    }

    var displayString: String {
        "\(modifiers.displayString)\(key.displaySymbol)"
    }

    var accessibilityLabel: String {
        (modifiers.accessibilityNames + [key.accessibilityName]).joined(separator: " ")
    }

    /// Carbon modifier bitmask expected by `RegisterEventHotKey`.
    var carbonModifiers: UInt32 {
        var mask: UInt32 = 0
        if modifiers.contains(.command) {
            mask |= UInt32(cmdKey)
        }
        if modifiers.contains(.option) {
            mask |= UInt32(optionKey)
        }
        if modifiers.contains(.control) {
            mask |= UInt32(controlKey)
        }
        if modifiers.contains(.shift) {
            mask |= UInt32(shiftKey)
        }
        return mask
    }

    /// Validates and captures a global hotkey from a keyDown `NSEvent`.
    static func capture(from event: NSEvent) -> GlobalHotkeyCaptureResult {
        let modifiers = ShortcutModifiers(nsModifierFlags: event.modifierFlags)
        let key: ShortcutKey

        if let special = ShortcutSpecialKey.from(keyCode: event.keyCode) {
            key = .special(special)
        } else if let raw = KeyCombo.character(from: event) {
            key = .character(raw)
        } else {
            return .rejected("That key cannot be used as a global shortcut.")
        }

        return validate(keyCode: event.keyCode, modifiers: modifiers, key: key)
    }

    /// Pure validator exposed for unit testing without fabricating `NSEvent` keyboard layouts.
    static func validate(keyCode: UInt16, modifiers: ShortcutModifiers, key: ShortcutKey) -> GlobalHotkeyCaptureResult {
        let combo = KeyCombo(key, modifiers: modifiers)

        if KeyCombo.systemReserved.contains(combo) {
            return .rejected("macOS reserves \(combo.displayString) for system use.")
        }
        if let owner = KeyCombo.menuReserved[combo] {
            return .rejected("\(combo.displayString) is reserved by \(owner) across apps.")
        }

        switch key {
        case .special(let special):
            if !special.isFunctionKey && !modifiers.hasPrimaryModifier {
                return .rejected("Include Command, Control, or Option with navigation and editing keys.")
            }

        case .character(let ch):
            if !modifiers.hasPrimaryModifier {
                return .rejected("Include Control, Option, or Command with character keys.")
            }
            // Reject bare Command + any single character (e.g. ⌘S, ⌘W, ⌘T, ⌘N) so a
            // global hotkey cannot steal standard single-Command shortcuts from every app.
            if modifiers == [.command] {
                return .rejected("Add Control, Option, or Shift when using Command so other apps' shortcuts keep working.")
            }
            // Reject bare Control + ASCII letter (⌃C, ⌃D, ⌃Z, ...) plus ⌃[ (Escape) and ⌃\ (SIGQUIT).
            if modifiers == [.control] {
                if isASCIILetter(ch) || ch == "[" || ch == "\\"
                    || Int(keyCode) == kVK_ANSI_LeftBracket || Int(keyCode) == kVK_ANSI_Backslash {
                    return .rejected("\(combo.displayString) is a standard terminal control sequence. Add another modifier or pick a different key.")
                }
            }
            // Reject bare Option + ASCII letter (macOS diacritics and Meta navigation).
            if modifiers == [.option], isASCIILetter(ch) {
                return .rejected("\(combo.displayString) is used for typing accented characters and Meta navigation. Add another modifier or pick a different key.")
            }
        }

        return .valid(QuickTerminalHotkey(keyCode: keyCode, modifiers: modifiers, key: key))
    }

    private static func isASCIILetter(_ value: String) -> Bool {
        guard value.count == 1, let scalar = value.unicodeScalars.first else {
            return false
        }
        return (scalar.value >= 0x61 && scalar.value <= 0x7A)
            || (scalar.value >= 0x41 && scalar.value <= 0x5A)
    }
}

/// Persisted split tree for a persistent/remote Quick Terminal tab across app relaunches.
nonisolated struct QuickTerminalSavedTab: Codable, Equatable, Sendable {
    var host: QuickTerminalHostTarget
    var tab: RestoreTab
    var savedAt: Date
}

/// Snapshot of all Quick Terminal preferences stored in `UserDefaults`.
nonisolated struct QuickTerminalSettings: Equatable, Sendable {
    static let hotkeyKey = "quickTerminalHotkey"
    static let hostKey = "quickTerminalHost"
    static let profileIDKey = "quickTerminalProfileID"
    static let hideOnFocusLossKey = "quickTerminalHideOnFocusLoss"
    static let animateTransitionKey = "quickTerminalAnimateTransition"
    static let edgeKey = "quickTerminalEdge"
    static let screenTargetKey = "quickTerminalScreenTarget"
    static let widthFractionKey = "quickTerminalWidthFraction"
    static let heightFractionKey = "quickTerminalHeightFraction"
    static let styleModeKey = "quickTerminalStyleMode"
    static let customPaneStyleKey = "quickTerminalCustomPaneStyle"
    static let customShowPaneHeadersKey = "quickTerminalCustomShowPaneHeaders"
    static let customBackdropKey = "quickTerminalCustomBackdrop"
    static let customBackgroundOpacityKey = "quickTerminalCustomBackgroundOpacity"
    static let savedTabKey = "quickTerminalSavedTab"

    static let hideOnFocusLossDefault = true
    static let animateTransitionDefault = true
    static let edgeDefault = QuickTerminalEdge.top
    static let screenTargetDefault = QuickTerminalScreenTarget.mouse
    static let widthFractionDefault = 1.0
    static let heightFractionDefault = 0.45
    static let styleModeDefault = QuickTerminalStyleMode.inherit
    static let customPaneStyleDefault = GlobalAppearanceSettings.PaneStyle.compact
    static let customShowPaneHeadersDefault = false
    static let customBackdropDefault = GlobalAppearanceSettings.Backdrop.desktopBlur
    static let customBackgroundOpacityDefault = 0.92

    static let minSizeFraction = 0.20
    static let maxSizeFraction = 1.0
    static let minOpacity = 0.20
    static let maxOpacity = 1.0

    /// All dot-free defaults keys observed by `QuickTerminalController`.
    static let observedKeys: [String] = [
        hotkeyKey,
        hostKey,
        profileIDKey,
        hideOnFocusLossKey,
        animateTransitionKey,
        edgeKey,
        screenTargetKey,
        widthFractionKey,
        heightFractionKey,
        styleModeKey,
        customPaneStyleKey,
        customShowPaneHeadersKey,
        customBackdropKey,
        customBackgroundOpacityKey
    ]

    static let defaultRegistration: [String: Any] = [
        hideOnFocusLossKey: hideOnFocusLossDefault,
        animateTransitionKey: animateTransitionDefault,
        edgeKey: edgeDefault.rawValue,
        screenTargetKey: screenTargetDefault.rawValue,
        widthFractionKey: widthFractionDefault,
        heightFractionKey: heightFractionDefault,
        styleModeKey: styleModeDefault.rawValue,
        customPaneStyleKey: customPaneStyleDefault.rawValue,
        customShowPaneHeadersKey: customShowPaneHeadersDefault,
        customBackdropKey: customBackdropDefault.rawValue,
        customBackgroundOpacityKey: customBackgroundOpacityDefault
    ]

    var hotkey: QuickTerminalHotkey?
    var host: QuickTerminalHostTarget = .local
    var profileID: UUID?
    var hideOnFocusLoss: Bool = Self.hideOnFocusLossDefault
    var animateTransition: Bool = Self.animateTransitionDefault
    var edge: QuickTerminalEdge = Self.edgeDefault
    var screenTarget: QuickTerminalScreenTarget = Self.screenTargetDefault
    var widthFraction: Double = Self.widthFractionDefault
    var heightFraction: Double = Self.heightFractionDefault
    var styleMode: QuickTerminalStyleMode = Self.styleModeDefault
    var customPaneStyle: GlobalAppearanceSettings.PaneStyle = Self.customPaneStyleDefault
    var customShowPaneHeaders: Bool = Self.customShowPaneHeadersDefault
    var customBackdrop: GlobalAppearanceSettings.Backdrop = Self.customBackdropDefault
    var customBackgroundOpacity: Double = Self.customBackgroundOpacityDefault

    init() {}

    init(defaults: UserDefaults) {
        hotkey = Self.decode(QuickTerminalHotkey.self, forKey: Self.hotkeyKey, defaults: defaults)
        host = Self.decode(QuickTerminalHostTarget.self, forKey: Self.hostKey, defaults: defaults) ?? .local
        profileID = defaults.string(forKey: Self.profileIDKey).flatMap(UUID.init(uuidString:))
        hideOnFocusLoss = defaults.object(forKey: Self.hideOnFocusLossKey) as? Bool ?? Self.hideOnFocusLossDefault
        animateTransition = defaults.object(forKey: Self.animateTransitionKey) as? Bool ?? Self.animateTransitionDefault
        edge = defaults.string(forKey: Self.edgeKey).flatMap(QuickTerminalEdge.init(rawValue:)) ?? Self.edgeDefault
        screenTarget = defaults.string(forKey: Self.screenTargetKey)
            .flatMap(QuickTerminalScreenTarget.init(rawValue:)) ?? Self.screenTargetDefault

        let rawWidth = defaults.object(forKey: Self.widthFractionKey) as? Double ?? Self.widthFractionDefault
        let rawHeight = defaults.object(forKey: Self.heightFractionKey) as? Double ?? Self.heightFractionDefault
        widthFraction = Self.clampFraction(rawWidth)
        heightFraction = Self.clampFraction(rawHeight)

        styleMode = defaults.string(forKey: Self.styleModeKey)
            .flatMap(QuickTerminalStyleMode.init(rawValue:)) ?? Self.styleModeDefault
        customPaneStyle = defaults.string(forKey: Self.customPaneStyleKey)
            .flatMap(GlobalAppearanceSettings.PaneStyle.init(rawValue:)) ?? Self.customPaneStyleDefault
        customShowPaneHeaders = defaults.object(forKey: Self.customShowPaneHeadersKey) as? Bool
            ?? Self.customShowPaneHeadersDefault
        customBackdrop = defaults.string(forKey: Self.customBackdropKey)
            .flatMap(GlobalAppearanceSettings.Backdrop.init(rawValue:)) ?? Self.customBackdropDefault
        let rawOpacity = defaults.object(forKey: Self.customBackgroundOpacityKey) as? Double
            ?? Self.customBackgroundOpacityDefault
        customBackgroundOpacity = Self.clampOpacity(rawOpacity)
    }

    static func clampFraction(_ value: Double) -> Double {
        guard value.isFinite else {
            return widthFractionDefault
        }
        return min(maxSizeFraction, max(minSizeFraction, value))
    }

    static func clampOpacity(_ value: Double) -> Double {
        guard value.isFinite else {
            return customBackgroundOpacityDefault
        }
        return min(maxOpacity, max(minOpacity, value))
    }

    /// Resolves pane appearance settings for the Quick Terminal host.
    func resolvedAppearance(global: GlobalAppearanceSettings) -> GlobalAppearanceSettings {
        guard styleMode == .custom else {
            return global
        }
        var custom = global
        custom.paneStyle = customPaneStyle
        custom.paneCardsEnabled = customShowPaneHeaders
        custom.paneCardsBackdrop = customBackdrop
        return custom
    }

    /// Per-session opacity override when Custom style is enabled; nil inherits the profile.
    var resolvedBackgroundOpacityOverride: Double? {
        styleMode == .custom ? customBackgroundOpacity : nil
    }

    // MARK: - Typed UserDefaults Helpers

    static func storeHotkey(_ hotkey: QuickTerminalHotkey?, defaults: UserDefaults = .standard) {
        if let hotkey, let data = try? JSONEncoder().encode(hotkey) {
            defaults.set(data, forKey: hotkeyKey)
        } else {
            defaults.removeObject(forKey: hotkeyKey)
        }
    }

    static func storeHost(_ host: QuickTerminalHostTarget, defaults: UserDefaults = .standard) {
        if let data = try? JSONEncoder().encode(host) {
            defaults.set(data, forKey: hostKey)
        }
    }

    static func storeProfileID(_ id: UUID?, defaults: UserDefaults = .standard) {
        if let id {
            defaults.set(id.uuidString, forKey: profileIDKey)
        } else {
            defaults.removeObject(forKey: profileIDKey)
        }
    }

    static func loadSavedTab(defaults: UserDefaults = .standard) -> QuickTerminalSavedTab? {
        decode(QuickTerminalSavedTab.self, forKey: savedTabKey, defaults: defaults)
    }

    static func storeSavedTab(_ saved: QuickTerminalSavedTab?, defaults: UserDefaults = .standard) {
        if let saved, let data = try? JSONEncoder().encode(saved) {
            defaults.set(data, forKey: savedTabKey)
        } else {
            defaults.removeObject(forKey: savedTabKey)
        }
    }

    private static func decode<T: Decodable>(_ type: T.Type, forKey key: String, defaults: UserDefaults) -> T? {
        guard let data = defaults.data(forKey: key) else {
            return nil
        }
        return try? JSONDecoder().decode(type, from: data)
    }
}
