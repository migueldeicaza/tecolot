//
//  AppFocusState.swift
//  Tecolot
//
//  Shared interactive-window checks so a non-activating Quick Terminal panel
//  behaves like an active foreground window even while NSApp.isActive is false.
//

import AppKit

@MainActor
enum AppFocusState {
    /// Resolves the logical host window for a key window, following attached sheets
    /// and child panels back to their parent window.
    static func effectiveWindow(for window: NSWindow?) -> NSWindow? {
        guard let window else {
            return nil
        }
        return window.sheetParent ?? window.parent ?? window
    }

    /// True when Tecolot is active OR the Quick Terminal panel (or a sheet attached to it) is key.
    static var isInteractive: Bool {
        if NSApp.isActive {
            return true
        }
        guard let host = effectiveWindow(for: NSApp.keyWindow) else {
            return false
        }
        return (host as? QuickTerminalPanel)?.isVisible == true
    }

    /// True when the user is actively interacting with `window` (or a sheet attached to it).
    static func isInteractive(_ window: NSWindow?) -> Bool {
        isInteractive(window, keyWindow: NSApp.keyWindow, appActive: NSApp.isActive)
    }

    /// Testable core predicate for interactive-window checks.
    static func isInteractive(_ window: NSWindow?, keyWindow: NSWindow?, appActive: Bool) -> Bool {
        guard let window, let keyWindow else {
            return false
        }
        let isWindowOrOwnedKey = (keyWindow === window)
            || (keyWindow.sheetParent === window)
            || (keyWindow.parent === window)
        guard isWindowOrOwnedKey else {
            return false
        }
        if window is QuickTerminalPanel {
            return window.isVisible
        }
        return appActive
    }
}
