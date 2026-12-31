//
//  AppTerminalView.swift
//  Tecolot
//

import AppKit
import Foundation
import os
import SwiftTerm
import TecolotSessionHost

enum TerminalClearAction {
    /// Clears the active screen and normal-buffer history without sending data
    /// to the process. The escape sequence also moves the terminal cursor home.
    static func perform(on terminal: LocalProcessTerminalView) {
        terminal.feed(text: "\u{1b}[H\u{1b}[2J")
        terminal.clearScrollback()
    }
}

/// Stores a main-actor callback behind a stable object reference.
///
/// Do not store the function directly in the generic lock. A generic `inout`
/// read can write a new reabstraction thunk back to the stored function. Each
/// read can then add a thunk and create an unbounded call and release chain.
nonisolated final class LockedMainActorCallback<Input: Sendable>: Sendable {
    private final class Callback: Sendable {
        let body: @MainActor @Sendable (Input) -> Void

        init(_ body: @escaping @MainActor @Sendable (Input) -> Void) {
            self.body = body
        }
    }

    private let callback = OSAllocatedUnfairLock<Callback?>(initialState: nil)

    func replace(with body: (@MainActor @Sendable (Input) -> Void)?) {
        let next = body.map(Callback.init)
        callback.withLock {
            $0 = next
        }
    }

    var current: (@MainActor @Sendable (Input) -> Void)? {
        callback.withLock {
            $0
        }?.body
    }
}

private final class TerminalSessionEventDelivery: Sendable {
    private enum Event: Sendable {
        case bell
        case output
        case reset
    }

    private let handler = LockedMainActorCallback<Event>()
    private let lastOutputNotification = OSAllocatedUnfairLock(initialState: Date.distantPast)

    @MainActor
    func setController(_ controller: TerminalSessionController?) {
        handler.replace { [weak controller] event in
            switch event {
            case .bell:
                controller?.noteBell()
            case .output:
                controller?.noteOutputActivity()
            case .reset:
                controller?.programStatusDidReset()
            }
        }
    }

    nonisolated func sendBell() {
        guard let handler = handler.current else {
            return
        }
        Task { @MainActor in
            handler(.bell)
        }
    }

    nonisolated func sendReset() {
        guard let handler = handler.current else {
            return
        }
        Task { @MainActor in
            handler(.reset)
        }
    }

    nonisolated func sendOutput() {
        let shouldNotify = lastOutputNotification.withLock { lastNotification in
            let now = Date()
            guard now.timeIntervalSince(lastNotification) > 0.25 else {
                return false
            }
            lastNotification = now
            return true
        }
        guard shouldNotify, let handler = handler.current else {
            return
        }
        Task { @MainActor in
            handler(.output)
        }
    }
}

final class AppTerminalView: LocalProcessTerminalView, TerminalContextMenuActions {
    weak var sessionController: TerminalSessionController? {
        didSet {
            eventDelivery.setController(sessionController)
            setProcessOutputHandler { [eventDelivery] in
                eventDelivery.sendOutput()
            }
        }
    }

    nonisolated let programStatusTracker = ProgramStatusTracker()
    nonisolated private let eventDelivery = TerminalSessionEventDelivery()

    nonisolated override func showCursor(source: Terminal) {
        programStatusTracker.initializeBuffer(source)
        super.showCursor(source: source)
    }

    nonisolated override func hideCursor(source: Terminal) {
        programStatusTracker.initializeBuffer(source)
        super.hideCursor(source: source)
    }

    nonisolated override func cursorStyleChanged(source: Terminal, newStyle: CursorStyle) {
        programStatusTracker.initializeBuffer(source)
        super.cursorStyleChanged(source: source, newStyle: newStyle)
    }

    nonisolated override func bufferActivated(source: Terminal) {
        super.bufferActivated(source: source)
        if programStatusTracker.bufferActivated(source) {
            eventDelivery.sendReset()
        }
    }

    override func insertText(_ string: Any, replacementRange: NSRange) {
        super.insertText(string, replacementRange: replacementRange)
        sessionController?.noteLocalProcessActivity()
    }

    private struct PasteProbeState {
        var active = false
        var kittyEventSent = false
    }

    nonisolated private static let emptyBracketedPasteBytes =
        EscapeSequences.bracketedPasteStart + EscapeSequences.bracketedPasteEnd
    nonisolated private static let kittyPasteEventPrefix = Array("\u{1b}]5522;".utf8)

    nonisolated private let pasteProbe = OSAllocatedUnfairLock(initialState: PasteProbeState())

    /// The pasteboard checked by `paste(_:)` and menu validation. Tests can override this.
    var pastePasteboard: NSPasteboard = .general

    override func paste(_ sender: Any) {
        let hasFileURLs = TerminalFileDrop.hasFileURLs(in: pastePasteboard)
        let hasText = pastePasteboard.string(forType: .string)?.isEmpty == false
        let shouldInterceptNonKittyPaste = hasFileURLs || (!hasText && TerminalFileDrop.hasImageData(in: pastePasteboard))
        guard shouldInterceptNonKittyPaste else {
            super.paste(sender)
            sessionController?.noteLocalProcessActivity()
            return
        }

        // Let SwiftTerm's mode 5522 Kitty clipboard paste event run first. If mode 5522
        // does not emit an OSC 5522 paste event, suppress SwiftTerm's text fallback
        // (empty string or Finder's bare filename string) and paste full file/image paths.
        pasteProbe.withLock {
            $0 = PasteProbeState(active: true, kittyEventSent: false)
        }
        super.paste(sender)
        let kittyEventSent = pasteProbe.withLock { state -> Bool in
            let sent = state.kittyEventSent
            state = PasteProbeState()
            return sent
        }
        if kittyEventSent {
            sessionController?.noteLocalProcessActivity()
            return
        }
        if !pasteNonTextContent(from: pastePasteboard) {
            sessionController?.noteLocalProcessActivity()
        }
    }

    nonisolated override func send(source: Terminal, data: ArraySlice<UInt8>) {
        if Thread.isMainThread {
            let suppress = pasteProbe.withLock { state -> Bool in
                guard state.active else {
                    return false
                }
                if data.isEmpty || data.elementsEqual(Self.emptyBracketedPasteBytes) {
                    return true
                }
                if source.kittyPasteEventsEnabled && data.starts(with: Self.kittyPasteEventPrefix) {
                    state.kittyEventSent = true
                    return false
                }
                return true
            }
            if suppress {
                return
            }
        }
        super.send(source: source, data: data)
    }

    @discardableResult
    func pasteNonTextContent(from pasteboard: NSPasteboard) -> Bool {
        let dialect = fileDropShellResolver.dialect(for: process?.childfd)
        if TerminalFileDrop.hasFileURLs(in: pasteboard) {
            guard let text = TerminalFileDrop.text(from: pasteboard, dialect: dialect) else {
                return false
            }
            pasteText(text)
            sessionController?.noteLocalProcessActivity()
            return true
        }
        if let text = pasteboard.string(forType: .string), !text.isEmpty {
            return false
        }
        guard TerminalFileDrop.hasImageData(in: pasteboard),
              let text = TerminalFileDrop.imageText(from: pasteboard, dialect: dialect)
        else {
            return false
        }
        pasteText(text)
        sessionController?.noteLocalProcessActivity()
        return true
    }
    var fileDropShellResolver = TerminalShellResolver()

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        sessionController?.surfaceDidMoveToWindow()
        registerForDraggedTypes(TerminalFileDrop.draggedTypes)
    }

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        TerminalFileDrop.dragOperation(for: sender)
    }

    override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
        draggingEntered(sender)
    }

    override func prepareForDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        !draggingEntered(sender).isEmpty
    }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        guard !draggingEntered(sender).isEmpty else {
            return false
        }
        return insertDroppedFiles(from: sender.draggingPasteboard)
    }

    @discardableResult
    func insertDroppedFiles(from pasteboard: NSPasteboard) -> Bool {
        guard TerminalFileDrop.canAcceptDrop(from: pasteboard) else {
            return false
        }
        let dialect = fileDropShellResolver.dialect(for: process?.childfd)
        guard let text = TerminalFileDrop.dropText(from: pasteboard, dialect: dialect) else {
            return false
        }
        if window?.makeFirstResponder(self) == true {
            sessionController?.didBecomeFocused()
        }
        // Paste semantics let applications recognize dropped image paths and
        // apply bracketed-paste framing when the application has enabled it.
        pasteText(text)
        sessionController?.noteLocalProcessActivity()
        return true
    }

    // SwiftTerm's sound delegate is public but not open, so calling super would
    // bypass the shared per-tab sound limit. The controller preserves its visual
    // bell using the app-wide preference while delivering sound once.
    nonisolated override func bell(source: Terminal) {
        programStatusTracker.initializeBuffer(source)
        eventDelivery.sendBell()
    }

    override func mouseDown(with event: NSEvent) {
        focusTerminal()
        super.mouseDown(with: event)
        if isReportingMouseEvents {
            sessionController?.noteLocalProcessActivity()
        }
    }

    override func rightMouseDown(with event: NSEvent) {
        focusTerminal()
        super.rightMouseDown(with: event)
        if isReportingMouseEvents {
            sessionController?.noteLocalProcessActivity()
        }
    }

    override func otherMouseDown(with event: NSEvent) {
        if event.buttonNumber == 2, isReportingMouseEvents {
            focusTerminal()
            super.otherMouseDown(with: event)
            sessionController?.noteLocalProcessActivity()
        } else {
            super.otherMouseDown(with: event)
        }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        guard
            event.type == .rightMouseDown
            || (event.type == .leftMouseDown && event.modifierFlags.contains(.control)),
            !isReportingMouseEvents
        else {
            return nil
        }
        // Auto Fill uses the active text input client.
        focusTerminal()
        return makeContextMenu()
    }

    func makeContextMenu(pasteboard: NSPasteboard = .general) -> NSMenu {
        TerminalContextMenu.make(
            target: self, hasSelection: getSelection()?.isEmpty == false,
            pasteboard: pasteboard
        )
    }

    override func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
        switch item.action {
        case #selector(paste(_:)):
            if TerminalFileDrop.canAcceptDrop(from: pastePasteboard) {
                return true
            }
            return super.validateUserInterfaceItem(item)
        case #selector(splitRight(_:)), #selector(splitLeft(_:)),
             #selector(splitDown(_:)), #selector(splitUp(_:)):
            return sessionController?.workspace != nil
        case #selector(resetTerminal(_:)):
            return true
        default:
            return super.validateUserInterfaceItem(item)
        }
    }

    private var isReportingMouseEvents: Bool {
        allowMouseReporting && currentMouseMode != .off
    }

    @objc func splitRight(_ sender: Any?) {
        split(in: .right)
    }

    @objc func splitLeft(_ sender: Any?) {
        split(in: .left)
    }

    @objc func splitDown(_ sender: Any?) {
        split(in: .down)
    }

    @objc func splitUp(_ sender: Any?) {
        split(in: .up)
    }

    private func split(in direction: TerminalPaneDirection) {
        guard let controller = sessionController else {
            return
        }
        controller.workspace?.split(controller, direction: direction)
    }

    @objc func resetTerminal(_ sender: Any?) {
        resetToInitialState()
    }

    private func focusTerminal() {
        if
            window?.firstResponder !== self,
            window?.makeFirstResponder(self) == true {
            sessionController?.didBecomeFocused()
        }
    }

    /// Uses the current terminal-driver control bytes when SwiftTerm filters
    /// text before it sends a paste to the PTY.
    nonisolated override func terminalControlBytesForPaste(source: Terminal) -> Set<UInt8> {
        process?.terminalControlBytesForPaste()
            ?? TerminalPasteControls.approximateTerminalControlBytes
    }
}

/// The actions of the context menu of a terminal pane, local or persistent.
@MainActor @objc protocol TerminalContextMenuActions {
    func splitRight(_ sender: Any?)
    func splitLeft(_ sender: Any?)
    func splitDown(_ sender: Any?)
    func splitUp(_ sender: Any?)
    func resetTerminal(_ sender: Any?)
}

/// The context menu of a terminal pane: Copy and Paste when they apply,
/// the splits, and Reset Terminal.
enum TerminalContextMenu {
    @MainActor
    static func make(
        target: NSResponder & TerminalContextMenuActions, hasSelection: Bool,
        pasteboard: NSPasteboard,
        allowsDroppedPaste: Bool = true
    ) -> NSMenu {
        let menu = NSMenu()
        // AppKit adds system menu items, including Auto Fill.
        menu.allowsContextMenuPlugIns = true
        func item(_ title: String, _ action: Selector) -> NSMenuItem {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
            item.target = target
            return item
        }
        if hasSelection {
            menu.addItem(item("Copy", #selector(NSText.copy(_:))))
        }
        let hasTextPaste = pasteboard.string(forType: .string)?.isEmpty == false
        let hasDroppedPaste = allowsDroppedPaste && TerminalFileDrop.canAcceptDrop(from: pasteboard)
        if hasTextPaste || hasDroppedPaste {
            menu.addItem(item("Paste", #selector(NSText.paste(_:))))
        }
        if !menu.items.isEmpty {
            menu.addItem(.separator())
        }
        menu.addItem(item("Split Right", #selector(TerminalContextMenuActions.splitRight(_:))))
        menu.addItem(item("Split Left", #selector(TerminalContextMenuActions.splitLeft(_:))))
        menu.addItem(item("Split Down", #selector(TerminalContextMenuActions.splitDown(_:))))
        menu.addItem(item("Split Up", #selector(TerminalContextMenuActions.splitUp(_:))))
        menu.addItem(.separator())
        menu.addItem(item("Reset Terminal", #selector(TerminalContextMenuActions.resetTerminal(_:))))
        return menu
    }
}
