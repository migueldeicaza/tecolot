import AppKit
import Testing
@testable import Tecolot

@MainActor
struct SettingsWindowTests {
    private final class FocusedView: NSView {
        override var acceptsFirstResponder: Bool {
            true
        }
    }

    @Test func escapeClosesSettingsWithAControlAsFirstResponder() {
        let window = NSWindow(
            contentRect: NSRect(x: 100, y: 100, width: 400, height: 300),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        let focusedView = FocusedView()
        window.contentView = focusedView
        window.makeFirstResponder(focusedView)

        let coordinator = SettingsKeyHandler.Coordinator()
        coordinator.window = window
        var didRequestClose = false
        coordinator.closeWindow = { _ in
            didRequestClose = true
        }
        coordinator.startMonitoring()
        defer {
            coordinator.stopMonitoring()
        }

        let event = NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber,
            context: nil,
            characters: "\u{1B}",
            charactersIgnoringModifiers: "\u{1B}",
            isARepeat: false,
            keyCode: 53
        )!
        NSApp.sendEvent(event)

        #expect(didRequestClose)
        #expect(window.firstResponder === focusedView)
    }

    private func keyDown(_ characters: String, keyCode: UInt16, modifiers: NSEvent.ModifierFlags, in window: NSWindow) -> NSEvent {
        NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: modifiers,
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber,
            context: nil,
            characters: characters,
            charactersIgnoringModifiers: characters,
            isARepeat: false,
            keyCode: keyCode
        )!
    }

    /// Sends Escape to a window whose first responder is the editor of a
    /// search field or of a plain text field. Returns true when Settings
    /// asked to close.
    private func escapeCloses(fromFieldOfType type: NSTextField.Type, text: String) -> Bool {
        let window = NSWindow(
            contentRect: NSRect(x: 100, y: 100, width: 400, height: 300),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        let field = type.init(frame: NSRect(x: 20, y: 20, width: 200, height: 24))
        field.stringValue = text
        window.contentView?.addSubview(field)
        window.makeFirstResponder(field)

        let coordinator = SettingsKeyHandler.Coordinator()
        coordinator.window = window
        var closed = false
        coordinator.closeWindow = { _ in
            closed = true
        }
        coordinator.startMonitoring()
        defer {
            coordinator.stopMonitoring()
        }
        NSApp.sendEvent(keyDown("\u{1B}", keyCode: 53, modifiers: [], in: window))
        return closed
    }

    @Test func escapeClosesSettingsFromAnEmptySearchField() {
        #expect(escapeCloses(fromFieldOfType: NSSearchField.self, text: ""))
    }

    @Test func escapeLeavesATypedQueryToTheSearchField() {
        #expect(!escapeCloses(fromFieldOfType: NSSearchField.self, text: "font"))
    }

    @Test func escapeLeavesOtherTextFieldsAlone() {
        #expect(!escapeCloses(fromFieldOfType: NSTextField.self, text: ""))
        #expect(!escapeCloses(fromFieldOfType: NSTextField.self, text: "font"))
    }

    @Test func commandFStartsASearchOnlyInTheSettingsWindow() {
        let window = NSWindow(
            contentRect: NSRect(x: 100, y: 100, width: 400, height: 300),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        let other = NSWindow(
            contentRect: NSRect(x: 100, y: 100, width: 400, height: 300),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        other.isReleasedWhenClosed = false
        let coordinator = SettingsKeyHandler.Coordinator()
        coordinator.window = window
        var focused = 0
        var closed = false
        coordinator.focusSearch = {
            focused += 1
        }
        coordinator.closeWindow = { _ in
            closed = true
        }
        coordinator.startMonitoring()
        defer {
            coordinator.stopMonitoring()
        }
        NSApp.sendEvent(keyDown("f", keyCode: 3, modifiers: .command, in: other))
        #expect(focused == 0)
        NSApp.sendEvent(keyDown("f", keyCode: 3, modifiers: [.command, .shift], in: window))
        #expect(focused == 0)
        NSApp.sendEvent(keyDown("f", keyCode: 3, modifiers: .command, in: window))
        #expect(focused == 1)
        NSApp.sendEvent(keyDown("F", keyCode: 3, modifiers: [.command, .capsLock], in: window))
        #expect(focused == 2)
        #expect(!closed)
    }

    @Test func closingTheWindowTellsTheSettingsView() {
        let window = NSWindow(
            contentRect: NSRect(x: 100, y: 100, width: 400, height: 300),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        let observer = SettingsWindowCloseObserver.ObserverView()
        var closes = 0
        observer.windowWillClose = {
            closes += 1
        }
        window.contentView?.addSubview(observer)
        NotificationCenter.default.post(name: NSWindow.willCloseNotification, object: window)
        #expect(closes == 1)
    }

    @Test func commandBracketsNavigateSettingsHistory() {
        let window = NSWindow(
            contentRect: NSRect(x: 100, y: 100, width: 400, height: 300),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        let coordinator = SettingsKeyHandler.Coordinator()
        coordinator.window = window
        var backCount = 0
        var forwardCount = 0
        coordinator.goBack = { backCount += 1 }
        coordinator.goForward = { forwardCount += 1 }
        coordinator.startMonitoring()
        defer {
            coordinator.stopMonitoring()
        }

        NSApp.sendEvent(keyDown("[", keyCode: 33, modifiers: .command, in: window))
        NSApp.sendEvent(keyDown("]", keyCode: 30, modifiers: .command, in: window))
        // Non-English layouts where key codes 33 / 30 produce other characters (e.g. German ü / +).
        NSApp.sendEvent(keyDown("ü", keyCode: 33, modifiers: .command, in: window))
        NSApp.sendEvent(keyDown("+", keyCode: 30, modifiers: .command, in: window))
        // Layouts like Dvorak where '[' / ']' are on different key codes,
        // and physical keys 33 / 30 produce '/' and '=' which must not hijack.
        NSApp.sendEvent(keyDown("[", keyCode: 27, modifiers: .command, in: window))
        NSApp.sendEvent(keyDown("]", keyCode: 24, modifiers: .command, in: window))
        NSApp.sendEvent(keyDown("/", keyCode: 33, modifiers: .command, in: window))
        NSApp.sendEvent(keyDown("=", keyCode: 30, modifiers: .command, in: window))
        NSApp.sendEvent(keyDown("[", keyCode: 33, modifiers: [.command, .shift], in: window))
        #expect(backCount == 3)
        #expect(forwardCount == 3)
    }

    @Test func navigationHistoryTracksPagesSubpagesAndBranches() {
        let general = SettingsLocation(destination: .general)
        let appearance = SettingsLocation(destination: .appearance)
        let advancedFont = SettingsLocation(destination: .appearance, path: [.advancedFontSettings])
        let tabs = SettingsLocation(destination: .tabs)

        var history = SettingsNavigationHistory(initial: general)
        #expect(!history.canGoBack)
        #expect(!history.canGoForward)

        // Visiting the same location is a no-op.
        history.visit(general)
        #expect(history.entries == [general])

        history.visit(appearance)
        history.visit(advancedFont)
        #expect(history.canGoBack)
        #expect(!history.canGoForward)
        #expect(history.current == advancedFont)

        // Back to Appearance, then Forward back to Advanced Font Settings.
        #expect(history.goBack() == appearance)
        #expect(history.canGoBack)
        #expect(history.canGoForward)
        #expect(history.goForward() == advancedFont)
        #expect(!history.canGoForward)

        // Back twice to General, then branch to Tabs drops forward stack.
        #expect(history.goBack() == appearance)
        #expect(history.goBack() == general)
        #expect(!history.canGoBack)
        #expect(history.canGoForward)

        history.visit(tabs)
        #expect(history.entries == [general, tabs])
        #expect(history.canGoBack)
        #expect(!history.canGoForward)
    }

    @Test func navigationHistorySeedAndAncestorsKeepParentReachable() {
        let general = SettingsLocation(destination: .general)
        let appearance = SettingsLocation(destination: .appearance)
        let advancedFont = SettingsLocation(destination: .appearance, path: [.advancedFontSettings])

        // Seeding directly on a top-level page leaves no unvisited General behind it.
        let seededTop = SettingsNavigationHistory.seeded(for: appearance)
        #expect(seededTop.entries == [appearance])
        #expect(!seededTop.canGoBack)

        // Seeding directly on a nested page keeps only its parent behind it.
        var seededNested = SettingsNavigationHistory.seeded(for: advancedFont)
        #expect(seededNested.entries == [appearance, advancedFont])
        #expect(seededNested.current == advancedFont)
        #expect(seededNested.goBack() == appearance)
        #expect(!seededNested.canGoBack)
        #expect(seededNested.goForward() == advancedFont)

        // Jumping from General to a nested page inserts its parent so Back visits Appearance then General.
        var fromGeneral = SettingsNavigationHistory(initial: general)
        fromGeneral.visitWithAncestors(advancedFont)
        #expect(fromGeneral.entries == [general, appearance, advancedFont])
        #expect(fromGeneral.goBack() == appearance)
        #expect(fromGeneral.goBack() == general)
    }

    @Test func navigationHistoryPrunesRemovedProfileLocations() {
        let general = SettingsLocation(destination: .general)
        let appearance = SettingsLocation(destination: .appearance)
        let advancedFont = SettingsLocation(destination: .appearance, path: [.advancedFontSettings])
        let manageProfiles = SettingsLocation(destination: .manageProfiles)

        var history = SettingsNavigationHistory(initial: general)
        history.visit(appearance)
        history.visit(advancedFont)
        history.prune(where: { !$0.destination.isProfileDriven }, fallback: manageProfiles)

        #expect(history.entries == [general, manageProfiles])
        #expect(history.current == manageProfiles)
        #expect(history.canGoBack)
        #expect(!history.canGoForward)

        // Pruning the current entry when only forward entries survive must keep
        // them as forward entries rather than turning them into back entries.
        var forwardPreserved = SettingsNavigationHistory(initial: appearance)
        forwardPreserved.visit(general)
        _ = forwardPreserved.goBack()
        forwardPreserved.prune(where: { !$0.destination.isProfileDriven }, fallback: manageProfiles)

        #expect(forwardPreserved.entries == [manageProfiles, general])
        #expect(forwardPreserved.current == manageProfiles)
        #expect(!forwardPreserved.canGoBack)
        #expect(forwardPreserved.canGoForward)
        #expect(forwardPreserved.goForward() == general)
    }
}
