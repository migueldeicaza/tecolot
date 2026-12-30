//
//  ProfileApplier.swift
//  Tecolot
//
//  Bridges the profile/theme models onto a live SwiftTerm TerminalView.
//  Three phases:
//    1. terminalOptions(for:)  - creation-time TerminalOptions
//    2. apply(theme:)/apply(profile:) - live application, safe to repeat
//    3. launchParameters(for:) - what to feed startProcess
//
import Foundation
import SwiftTerm

#if os(macOS)
    import AppKit
    public typealias ProfileNativeFont = NSFont
#elseif os(iOS) || os(visionOS)
    import UIKit
    public typealias ProfileNativeFont = UIFont
#endif

/// Everything a host needs to launch the shell described by a profile
public struct LaunchParameters: Sendable {
    public var executable: String
    public var args: [String]
    public var execName: String?
    public var environment: [String]
    public var currentDirectory: String?
}

public enum ProfileApplier {
    // MARK: Phase 1: creation

    /// Terminal options for creating a TerminalView with this profile
    public static func terminalOptions (for profile: TerminalProfile) -> TerminalOptions {
        var options = TerminalOptions.default
        options.cols = profile.columns
        options.rows = profile.rows
        options.cursorStyle = profile.cursorStyle
        options.termName = profile.termName
        options.enableOsc8Hyperlinks = profile.linkOsc8
        options.enableRectangularAreaChecksum = profile.screenChecksumReports
        options.featureReport = TerminalFeatureReporting.featureString(linkOsc8: profile.linkOsc8)
        // Kitty clipboard protocol, OSC 5522. The library default denies
        // both directions. The session controller serves the standard
        // clipboard and asks the user before each read or write.
        options.kittyClipboardPolicy = .all
        options.kittyGraphics = KittyGraphicsConfiguration(
            storageLimitBytesPerScreen: 320_000_000,
            localMediaPolicy: [.regularFiles]
        )
        if let lines = profile.scrollbackLines {
            options.scrollback = lines
        }
        // "unlimited" (nil) is applied after creation via changeScrollback(nil)
        // in the live-apply phase; the creation default stays in place here
        return options
    }

    // MARK: Phase 2: live application

    #if os(macOS) || os(iOS) || os(visionOS)
        /// Applies just the colors of a theme to a running terminal view;
        /// this is the hot path used while previewing themes in a picker
        @MainActor
        public static func apply (
            theme: TerminalTheme,
            opacity: Double = 1.0,
            paletteStrategy: Ansi256PaletteStrategy,
            to view: TerminalView
        ) {
            guard theme.isValid else {
                return
            }
            // Set the strategy before the colors, so that SwiftTerm builds
            // colors 16-255 from the new theme with the new strategy.
            // The view redraws all of the screen when the strategy changes.
            if view.ansi256PaletteStrategy != paletteStrategy {
                view.ansi256PaletteStrategy = paletteStrategy
            }
            view.installColors (theme.ansi.map {
                $0.terminalColor
            })

            view.nativeBackgroundColor = nativeColor (theme.background)
            view.nativeForegroundColor = nativeColor (theme.foreground)
            view.backgroundOpacity = CGFloat (opacity)

            // Set each optional color, also when the theme does not have it.
            // Otherwise the color of the previous theme stays, for example
            // after the system changes between Light and Dark Mode. The
            // effective colors are the same rules that the editor and the
            // previews show.
            view.caretColor = nativeColor (theme.effectiveCursor)
            view.caretTextColor = nativeColor (theme.effectiveCursorText)
            #if os(macOS)
                // The system selection color depends on the appearance of the view.
                var selection = theme.foreground
                view.effectiveAppearance.performAsCurrentDrawingAppearance {
                    selection = theme.effectiveSelectionBackground
                }
                view.selectedTextBackgroundColor = nativeColor (selection)
            #else
                view.selectedTextBackgroundColor = nativeColor (theme.effectiveSelectionBackground)
            #endif
            view.selectedTextForegroundColor = nativeColor (theme.effectiveSelectionText)
        }

        /// Applies everything in a profile that can change on a live terminal:
        /// theme colors, font, cursor, scrollback and keyboard behavior.
        /// termName, initial cols/rows and the shell settings cannot change on
        /// a running session.
        @MainActor
        public static func apply (
            profile: TerminalProfile,
            themeStore: ThemeStore,
            sessionThemeOverride: String? = nil,
            isDark: Bool,
            to view: TerminalView
        ) {
            let themeName = sessionThemeOverride ?? profile.themeName (isDark: isDark)
            apply (
                theme: themeStore.theme (named: themeName),
                opacity: profile.backgroundOpacity,
                paletteStrategy: profile.ansi256PaletteStrategy (isDark: isDark),
                to: view
            )

            view.font = font (for: profile)
            let fallbacks = fallbackFonts (for: profile)
            if view.fallbackFonts != fallbacks {
                view.fallbackFonts = fallbacks
            }
            applyLineSpacing (from: profile, to: view)
            #if os(macOS)
                view.fontSmoothing = profile.fontSmoothing
            #endif
            view.useBrightColors = profile.useBrightColorsForBold
            view.enableOsc8Hyperlinks = profile.linkOsc8
            view.enableRectangularAreaChecksum = profile.screenChecksumReports
            view.optionAsMetaKey = profile.optionAsMetaKey
            #if os(macOS)
                view.optionAsMetaSide = profile.optionMetaSide.terminalSide
                // While Option is Meta, an Option key that the side excludes
                // stays Meta on the keys that the layout composes nothing for
                // (Backspace, Escape, arrows). While Option is not Meta, no
                // key is Meta, as before the side setting.
                view.optionAsMetaKeyForFunctionalKeys = profile.optionAsMetaKey
            #endif
            view.backspaceSendsControlH = profile.backspaceSendsControlH
            let cursorStyleParameter: Int
            switch profile.cursorStyle {
            case .blinkBlock:
                cursorStyleParameter = 1
            case .steadyBlock:
                cursorStyleParameter = 2
            case .blinkUnderline:
                cursorStyleParameter = 3
            case .steadyUnderline:
                cursorStyleParameter = 4
            case .blinkBar:
                cursorStyleParameter = 5
            case .steadyBar:
                cursorStyleParameter = 6
            }
            view.feed(text: "\u{1b}[\(cursorStyleParameter) q")
            view.changeScrollback (profile.scrollbackLines)
        }

        @MainActor
        public static func applyLineSpacing (from profile: TerminalProfile, to view: TerminalView) {
            let spacing = CGFloat (TerminalProfile.sanitizedLineSpacing (profile.lineSpacing))
            if view.lineSpacing != spacing {
                view.lineSpacing = spacing
            }
        }

        /// The native font described by the profile, falling back to the
        /// system monospaced font
        public static func font (for profile: TerminalProfile) -> ProfileNativeFont {
            let size = CGFloat (profile.fontSize)
            if
                let family = profile.fontFamily,
                let custom = ProfileNativeFont (name: family, size: size) {
                return custom
            }
            #if os(macOS)
                return NSFont.monospacedSystemFont (ofSize: size, weight: .regular)
            #else
                return UIFont.monospacedSystemFont (ofSize: size, weight: .regular)
            #endif
        }

        /// Resolves a stored fallback font name (family name or PostScript name)
        /// to a native font at `size`, returning `nil` if the font is not installed.
        public static func fallbackFont (named name: String, size: CGFloat) -> ProfileNativeFont? {
            let trimmed = name.trimmingCharacters (in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else {
                return nil
            }
            #if os(macOS)
                let manager = NSFontManager.shared
                if let familyFont = manager.font (withFamily: trimmed, traits: [], weight: 5, size: size) {
                    return familyFont
                }
                if
                    let members = manager.availableMembers (ofFontFamily: trimmed),
                    let firstPostScriptName = members.first?.first as? String,
                    let memberFont = NSFont (name: firstPostScriptName, size: size) {
                    return memberFont
                }
                return NSFont (name: trimmed, size: size)
            #else
                if let direct = UIFont (name: trimmed, size: size) {
                    return direct
                }
                if let first = UIFont.fontNames (forFamilyName: trimmed).first {
                    return UIFont (name: first, size: size)
                }
                return nil
            #endif
        }

        /// The ordered fallback fonts configured on `profile`, deduplicated and
        /// skipping any names that are not installed on this device.
        public static func fallbackFonts (for profile: TerminalProfile) -> [ProfileNativeFont] {
            let size = CGFloat (profile.fontSize)
            return TerminalProfile.normalizedFallbackFonts (profile.fallbackFonts).compactMap {
                fallbackFont (named: $0, size: size)
            }
        }

        #if os(macOS)
            static func nativeColor (_ color: ProfileColor, alpha: Double = 1.0) -> NSColor {
                let base = color.terminalColor.nsColor
                return alpha < 1.0 ? base.withAlphaComponent (CGFloat (alpha)) : base
            }
        #else
            static func nativeColor (_ color: ProfileColor, alpha: Double = 1.0) -> UIColor {
                let base = color.terminalColor.uiColor
                return alpha < 1.0 ? base.withAlphaComponent (CGFloat (alpha)) : base
            }
        #endif
    #endif

    // MARK: Phase 3: launch

    /// Resolves the shell command, environment (including TERM) and working
    /// directory to launch a session with this profile
    public static func launchParameters (
        for profile: TerminalProfile,
        initialDirectory: String? = nil,
        processEnvironment: [String: String] = ProcessInfo.processInfo.environment
    ) -> LaunchParameters {
        let environment = TerminalEnvironment.base(
            parentEnvironment: processEnvironment,
            termName: profile.termName,
            linkOsc8: profile.linkOsc8
        )
        let directory = initialDirectory ?? FileManager.default.homeDirectoryForCurrentUser.path

        let parameters: LaunchParameters
        switch profile.shell {
        case .loginShell:
            let shell = LoginShell.current
            parameters = LaunchParameters (
                executable: shell,
                args: [],
                execName: LoginShell.loginArgZero (for: shell),
                environment: environment,
                currentDirectory: directory
            )
        case .command(let commandLine, let runInShell):
            if runInShell {
                let shell = LoginShell.current
                parameters = LaunchParameters (
                    executable: shell,
                    args: ["-lc", commandLine],
                    execName: nil,
                    environment: environment,
                    currentDirectory: directory
                )
            } else {
                var parts = commandLine.split (separator: " ").map (String.init)
                let executable = parts.isEmpty ? LoginShell.current : parts.removeFirst ()
                parameters = LaunchParameters (
                    executable: executable,
                    args: parts,
                    execName: nil,
                    environment: environment,
                    currentDirectory: directory
                )
            }
        }

        let integrated = TecolotShellIntegration.configure(
            parameters,
            automatic: true,
            processEnvironment: processEnvironment
        )
        var result = integrated
        let identified = TerminalEnvironment.applyingTerminalIdentity(
            termName: profile.termName,
            termProgram: profile.termProgram,
            termVersion: profile.termVersion,
            to: integrated.environment
        )
        result.environment = TerminalEnvironment.applying(profile.environmentVariables, to: identified)
        return result
    }
}
