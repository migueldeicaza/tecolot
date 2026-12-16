import Carbon.HIToolbox
import Foundation
import Testing
@testable import Tecolot

@Suite("QuickTerminalPreferences")
struct QuickTerminalPreferencesTests {
    private func freshDefaults(_ name: String = UUID().uuidString) -> UserDefaults {
        let suite = "com.tirania.Tecolot.tests.quickterminal.\(name)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return defaults
    }

    @Test func defaultsHaveExpectedValues() {
        let defaults = freshDefaults()
        let settings = QuickTerminalSettings(defaults: defaults)
        #expect(settings.hotkey == nil)
        #expect(settings.host == .local)
        #expect(settings.profileID == nil)
        #expect(settings.hideOnFocusLoss == true)
        #expect(settings.animateTransition == true)
        #expect(settings.edge == .top)
        #expect(settings.screenTarget == .mouse)
        #expect(settings.widthFraction == 1.0)
        #expect(settings.heightFraction == 0.45)
        #expect(settings.styleMode == .inherit)
        #expect(settings.resolvedBackgroundOpacityOverride == nil)
    }

    @Test func roundTripsHotkeyHostProfileAndSavedTab() throws {
        let defaults = freshDefaults()
        let hotkey = QuickTerminalHotkey(keyCode: UInt16(kVK_ANSI_Grave), modifiers: [.control], key: .character("`"))
        let profileID = UUID()

        QuickTerminalSettings.storeHotkey(hotkey, defaults: defaults)
        QuickTerminalSettings.storeHost(.remote("dev@prod.example"), defaults: defaults)
        QuickTerminalSettings.storeProfileID(profileID, defaults: defaults)
        defaults.set(false, forKey: QuickTerminalSettings.hideOnFocusLossKey)
        defaults.set(false, forKey: QuickTerminalSettings.animateTransitionKey)
        defaults.set(QuickTerminalEdge.right.rawValue, forKey: QuickTerminalSettings.edgeKey)
        defaults.set(QuickTerminalScreenTarget.primary.rawValue, forKey: QuickTerminalSettings.screenTargetKey)
        defaults.set(0.35, forKey: QuickTerminalSettings.widthFractionKey)
        defaults.set(0.90, forKey: QuickTerminalSettings.heightFractionKey)
        defaults.set(QuickTerminalStyleMode.custom.rawValue, forKey: QuickTerminalSettings.styleModeKey)
        defaults.set(0.75, forKey: QuickTerminalSettings.customBackgroundOpacityKey)

        let loaded = QuickTerminalSettings(defaults: defaults)
        #expect(loaded.hotkey == hotkey)
        #expect(loaded.host == .remote("dev@prod.example"))
        #expect(loaded.profileID == profileID)
        #expect(loaded.hideOnFocusLoss == false)
        #expect(loaded.animateTransition == false)
        #expect(loaded.edge == .right)
        #expect(loaded.screenTarget == .primary)
        #expect(loaded.widthFraction == 0.35)
        #expect(loaded.heightFraction == 0.90)
        #expect(loaded.styleMode == .custom)
        #expect(loaded.resolvedBackgroundOpacityOverride == 0.75)

        let savedTab = QuickTerminalSavedTab(
            host: .remote("dev@prod.example"),
            tab: RestoreTab(
                root: .split(
                    .vertical,
                    fraction: 0.5,
                    first: .pane(RestorePane(id: UUID(), kind: .remote, sessionID: "s1", remoteDestination: "dev@prod.example")),
                    second: .pane(RestorePane(id: UUID(), kind: .remote, sessionID: "s2", remoteDestination: "dev@prod.example"))
                )
            ),
            savedAt: Date(timeIntervalSince1970: 1_700_000_000)
        )
        QuickTerminalSettings.storeSavedTab(savedTab, defaults: defaults)
        #expect(QuickTerminalSettings.loadSavedTab(defaults: defaults) == savedTab)

        QuickTerminalSettings.storeSavedTab(nil, defaults: defaults)
        #expect(QuickTerminalSettings.loadSavedTab(defaults: defaults) == nil)
    }

    @Test func clampsOutOfRangeFractionsAndOpacity() {
        let defaults = freshDefaults()
        defaults.set(0.01, forKey: QuickTerminalSettings.widthFractionKey)
        defaults.set(5.0, forKey: QuickTerminalSettings.heightFractionKey)
        defaults.set(0.05, forKey: QuickTerminalSettings.customBackgroundOpacityKey)
        let loaded = QuickTerminalSettings(defaults: defaults)
        #expect(loaded.widthFraction == QuickTerminalSettings.minSizeFraction)
        #expect(loaded.heightFraction == QuickTerminalSettings.maxSizeFraction)
        #expect(loaded.customBackgroundOpacity == QuickTerminalSettings.minOpacity)
    }

    @Test func resolvedAppearanceInheritsOrOverridesGlobal() {
        var global = GlobalAppearanceSettings()
        global.paneStyle = .comfortable
        global.paneCardsEnabled = true
        global.paneCardsBackdrop = .chrome

        var settings = QuickTerminalSettings()
        settings.styleMode = .inherit
        #expect(settings.resolvedAppearance(global: global) == global)

        settings.styleMode = .custom
        settings.customPaneStyle = .compact
        settings.customShowPaneHeaders = false
        settings.customBackdrop = .desktopBlur
        let resolved = settings.resolvedAppearance(global: global)
        #expect(resolved.paneStyle == .compact)
        #expect(resolved.paneCardsEnabled == false)
        #expect(resolved.paneCardsBackdrop == .desktopBlur)
        #expect(resolved.terminalPadding == global.terminalPadding)
    }

    @Test func globalHotkeyValidationAcceptsSafeQuakeShortcuts() {
        let accepted: [(UInt16, ShortcutModifiers, ShortcutKey)] = [
            (UInt16(kVK_ANSI_Grave), [.control], .character("`")),
            (UInt16(kVK_Space), [.option], .special(.space)),
            (UInt16(kVK_Space), [.control], .special(.space)),
            (UInt16(kVK_F12), [], .special(.f12)),
            (UInt16(kVK_ANSI_T), [.control, .option], .character("t")),
            (UInt16(kVK_ANSI_Grave), [.option, .command], .character("`"))
        ]
        for (code, mods, key) in accepted {
            let result = QuickTerminalHotkey.validate(keyCode: code, modifiers: mods, key: key)
            guard case .valid = result else {
                Issue.record("Expected \(mods.displayString)\(key.displaySymbol) to be valid, got \(result)")
                continue
            }
        }
    }

    @Test func globalHotkeyValidationRejectsReservedAndUnsafeCombos() {
        let rejected: [(UInt16, ShortcutModifiers, ShortcutKey)] = [
            // Bare letters / bare Shift
            (UInt16(kVK_ANSI_A), [], .character("a")),
            (UInt16(kVK_ANSI_A), [.shift], .character("a")),
            // System & menu reserved
            (UInt16(kVK_ANSI_Q), [.command], .character("q")),
            (UInt16(kVK_ANSI_H), [.command], .character("h")),
            (UInt16(kVK_Tab), [.command], .special(.tab)),
            (UInt16(kVK_Space), [.command], .special(.space)),
            (UInt16(kVK_ANSI_C), [.command], .character("c")),
            (UInt16(kVK_ANSI_V), [.command], .character("v")),
            // Bare Command + any single character
            (UInt16(kVK_ANSI_S), [.command], .character("s")),
            (UInt16(kVK_ANSI_W), [.command], .character("w")),
            (UInt16(kVK_ANSI_T), [.command], .character("t")),
            (UInt16(kVK_ANSI_N), [.command], .character("n")),
            // Terminal control keys & ⌃[ / ⌃\
            (UInt16(kVK_ANSI_C), [.control], .character("c")),
            (UInt16(kVK_ANSI_D), [.control], .character("d")),
            (UInt16(kVK_ANSI_Z), [.control], .character("z")),
            (UInt16(kVK_ANSI_LeftBracket), [.control], .character("[")),
            (UInt16(kVK_ANSI_Backslash), [.control], .character("\\")),
            // Bare Option + letter
            (UInt16(kVK_ANSI_A), [.option], .character("a")),
            (UInt16(kVK_ANSI_F), [.option], .character("f"))
        ]
        for (code, mods, key) in rejected {
            let result = QuickTerminalHotkey.validate(keyCode: code, modifiers: mods, key: key)
            guard case .rejected = result else {
                Issue.record("Expected \(mods.displayString)\(key.displaySymbol) to be rejected, got \(result)")
                continue
            }
        }
    }
}
