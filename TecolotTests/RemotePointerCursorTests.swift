//
//  RemotePointerCursorTests.swift
//  TecolotTests
//
//  Pointer cursors and OSC 8 link hover feedback in RemoteTerminalView.
//

import AppKit
import Foundation
import Synchronization
import Testing
@testable import SwiftTerm
@testable import Tecolot
import TecolotSessionClient
import TecolotTransport
import TecolotWire

private final class PointerTestServer: @unchecked Sendable {
    let channel: MessageChannel
    let mouseMessages = Mutex<[MouseMessage]>([])
    private var sequence: UInt64 = 0
    private let columns: Int
    private let rows: Int

    init(socket: Int32, columns: Int = 20, rows: Int = 6) {
        self.columns = columns
        self.rows = rows
        channel = MessageChannel(socket: socket)
        channel.onMessage = { [weak self] envelope in
            self?.handle(envelope)
        }
        channel.start()
    }

    func close() {
        channel.close()
    }

    private func handle(_ envelope: Envelope) {
        switch envelope.kind {
        case .hello:
            channel.send(
                HelloReplyMessage(
                    version: SessionProtocol.version,
                    build: "pointer-test",
                    capabilities: .helper,
                    sessionID: "pointer-test"
                ),
                requestID: envelope.requestID
            )
        case .attach:
            sendFrameOnQueue(pointerModes: 0, changedRows: [], firstLine: 0, endLine: nil, viewTop: nil)
        case .mouse:
            if let message = try? envelope.decode(MouseMessage.self) {
                mouseMessages.withLock {
                    $0.append(message)
                }
            }
        default:
            break
        }
    }

    func defineLinks(_ links: [UInt32: String]) {
        channel.queue.sync {
            channel.send(DefineLinksMessage(links: links))
        }
    }

    func sendFrame(
        pointerModes: UInt32 = 0,
        changedRows: [WireRowRecord] = [],
        firstLine: UInt64 = 0,
        endLine: UInt64? = nil,
        viewTop: UInt64? = nil
    ) {
        channel.queue.sync {
            sendFrameOnQueue(
                pointerModes: pointerModes,
                changedRows: changedRows,
                firstLine: firstLine,
                endLine: endLine,
                viewTop: viewTop
            )
        }
    }

    private func sendFrameOnQueue(
        pointerModes: UInt32,
        changedRows: [WireRowRecord],
        firstLine: UInt64,
        endLine: UInt64?,
        viewTop: UInt64?
    ) {
        sequence += 1
        let resolvedEnd = endLine ?? (firstLine + UInt64(rows))
        let resolvedTop = viewTop ?? firstLine
        channel.send(FrameMessage(
            sequence: sequence,
            snapshotSequence: sequence,
            buffer: .normal,
            epoch: 0,
            firstLine: firstLine,
            endLine: resolvedEnd,
            viewTop: resolvedTop,
            columns: columns,
            rows: rows,
            cursor: WireCursor(line: resolvedTop, column: 0, visible: true, blink: false, style: 0),
            modes: WireModes(input: 0, pointer: pointerModes),
            changedRows: changedRows
        ))
    }

    func makeRow(
        line: UInt64,
        text: String,
        linkID: UInt32 = 0,
        linkColumns: Range<Int>? = nil,
        isWrapped: Bool = false
    ) -> WireRowRecord {
        var encoder = RowEncoder()
        encoder.begin(WireRowHeader(columns: columns, isWrapped: isWrapped))
        let bytes = Array(text.utf8)
        for col in 0 ..< columns {
            let content: WireCellContent = col < bytes.count ? .ascii(bytes[col]) : .null
            let hasLink = linkID != 0 && (linkColumns?.contains(col) ?? (col < bytes.count))
            let style = WireCellStyle(link: hasLink ? linkID : 0)
            encoder.append(content, style: style)
        }
        return WireRowRecord(line: line, payload: encoder.finish())
    }

    func makeWideRow(line: UInt64, characters: [String], linkID: UInt32) -> WireRowRecord {
        var encoder = RowEncoder()
        encoder.begin(WireRowHeader(columns: columns, isWrapped: false))
        var col = 0
        for character in characters where col + 1 < columns {
            encoder.append(.grapheme(character, width: 2), style: WireCellStyle(link: linkID))
            encoder.append(.spacer, style: WireCellStyle(link: 0))
            col += 2
        }
        while col < columns {
            encoder.append(.null, style: .plain)
            col += 1
        }
        return WireRowRecord(line: line, payload: encoder.finish())
    }
}

@MainActor
private final class PointerCursorBox {
    var current: NSCursor = .arrow
}

@MainActor
@Suite(.serialized)
struct RemotePointerCursorTests {
    private func makeFixture(
        columns: Int = 20,
        rows: Int = 6
    ) async throws -> (server: PointerTestServer, session: RemoteSession, view: RemoteTerminalView, window: NSWindow, cursor: PointerCursorBox) {
        RemoteTerminalView.ignoresSystemFlagsMonitor = true
        var fds: [Int32] = [0, 0]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0 else {
            throw POSIXError(.EIO)
        }
        let server = PointerTestServer(socket: fds[1], columns: columns, rows: rows)
        let session = RemoteSession(socket: fds[0], clientName: "pointer-test", build: "test")
        let font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
        let view = RemoteTerminalView(session: session, font: font)
        let cursor = PointerCursorBox()
        view.heldModifierFlags = { [] }
        view.currentPointerCursor = { cursor.current }
        view.applyPointerCursor = { cursor.current = $0 }
        let size = NSSize(
            width: view.cellSize.width * CGFloat(columns),
            height: view.cellSize.height * CGFloat(rows)
        )
        view.setFrameSize(size)
        let window = NSWindow(
            contentRect: NSRect(origin: NSPoint(x: -30_000, y: -30_000), size: size),
            styleMask: .borderless,
            backing: .buffered,
            defer: false
        )
        window.contentView = view
        window.orderFront(nil)
        session.start(size: WireGridSize(columns: columns, rows: rows), focused: true)
        try await wait("attached") {
            session.state.connected && session.state.lastFrameSequence >= 1
        }
        await flushMainQueue()
        return (server, session, view, window, cursor)
    }

    private func wait(_ what: String, timeout: TimeInterval = 5, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() {
                return
            }
            try await Task.sleep(for: .milliseconds(5))
        }
        Issue.record("timed out: \(what)")
    }

    private func flushMainQueue() async {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async {
                continuation.resume()
            }
        }
    }

    private func pointInWindow(view: RemoteTerminalView, column: Int, row: Int) -> NSPoint {
        let local = NSPoint(
            x: (CGFloat(column) + 0.5) * view.cellSize.width,
            y: view.bounds.height - (CGFloat(row) + 0.5) * view.cellSize.height
        )
        return view.convert(local, to: nil)
    }

    private func mouseEvent(
        type: NSEvent.EventType,
        location: NSPoint,
        modifiers: NSEvent.ModifierFlags = [],
        window: NSWindow,
        eventNumber: Int = 1,
        clickCount: Int = 1
    ) throws -> NSEvent {
        try #require(NSEvent.mouseEvent(
            with: type,
            location: location,
            modifierFlags: modifiers,
            timestamp: 0,
            windowNumber: window.windowNumber,
            context: nil,
            eventNumber: eventNumber,
            clickCount: clickCount,
            pressure: type == .leftMouseUp || type == .mouseMoved ? 0 : 1
        ))
    }

    @Test func mouseReportingAndShiftCaptureUpdateStationaryPointer() async throws {
        let (server, session, view, window, cursor) = try await makeFixture()
        defer {
            window.orderOut(nil)
            session.close()
            server.close()
            RemoteTerminalView.ignoresSystemFlagsMonitor = false
        }
        let center = pointInWindow(view: view, column: 2, row: 1)
        view.pointerLocationInTopmostWindow = { _ in center }
        cursor.current = .arrow

        // 1. Plain output shows I-beam.
        view.refreshPointer()
        #expect(cursor.current === NSCursor.iBeam)

        // Mouse reporting (bit 0) updates the stationary pointer to arrow.
        server.sendFrame(pointerModes: 1)
        try await wait("mouse reporting arrow") {
            session.state.mouseReporting && cursor.current === NSCursor.arrow
        }
        #expect(cursor.current === NSCursor.arrow)

        // 2. Shift bypasses mouse reporting when mouseShiftCapture is false.
        #expect(!session.state.mouseShiftCapture)
        view.refreshPointer(modifiers: .shift)
        #expect(cursor.current === NSCursor.iBeam)

        // With bit 6 (mouseShiftCapture) set, Shift keeps the arrow.
        server.sendFrame(pointerModes: 1 | (1 << 6))
        try await wait("shift capture enabled") {
            session.state.mouseShiftCapture
        }
        await flushMainQueue()
        view.refreshPointer(modifiers: .shift)
        #expect(cursor.current === NSCursor.arrow)

        // 3. False values for allowMouseReporting or remoteInputEnabled restore I-beam.
        view.heldModifierFlags = { [] }
        view.refreshPointer()
        #expect(cursor.current === NSCursor.arrow)

        view.allowMouseReporting = false
        #expect(cursor.current === NSCursor.iBeam)
        view.allowMouseReporting = true
        #expect(cursor.current === NSCursor.arrow)

        view.remoteInputEnabled = false
        #expect(cursor.current === NSCursor.iBeam)
        view.remoteInputEnabled = true
        #expect(cursor.current === NSCursor.arrow)
    }

    @Test func osc8HoverShowsPointingHandHighlightsWrappedSpanAndRespectsPolicy() async throws {
        let (server, session, view, window, cursor) = try await makeFixture(columns: 12, rows: 4)
        defer {
            window.orderOut(nil)
            session.close()
            server.close()
            RemoteTerminalView.ignoresSystemFlagsMonitor = false
        }
        let missing = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString + ".txt")
        server.defineLinks([
            1: ";https://example.com",
            2: ";\(missing.absoluteString)",
            3: ";https:///no-host",
        ])
        let row0 = server.makeRow(line: 0, text: "    wrapped-", linkID: 1, linkColumns: 4 ..< 12, isWrapped: false)
        let row1 = server.makeRow(line: 1, text: "link  ", linkID: 1, linkColumns: 0 ..< 4, isWrapped: true)
        let row2 = server.makeRow(line: 2, text: "dead  ", linkID: 2, linkColumns: 0 ..< 4, isWrapped: false)
        let row3 = server.makeRow(line: 3, text: "bad   ", linkID: 3, linkColumns: 0 ..< 3, isWrapped: false)
        server.sendFrame(pointerModes: 0, changedRows: [row0, row1, row2, row3])
        try await wait("link rows cached") {
            session.withState { state, cache in
                state.links[1] != nil && state.links[2] != nil && state.links[3] != nil
                    && cache[0] != nil && cache[1] != nil && cache[2] != nil && cache[3] != nil
            }
        }
        await flushMainQueue()

        let allowedPoint = pointInWindow(view: view, column: 6, row: 0)
        view.pointerLocationInTopmostWindow = { _ in allowedPoint }
        cursor.current = .iBeam

        // 4. Command-hover over an allowed wrapped OSC 8 link shows hand and both wrapped ranges.
        view.refreshPointer(modifiers: .command)
        #expect(cursor.current === NSCursor.pointingHand)
        #expect(view.linkHighlightRanges == [
            TerminalExternalLinkRange(line: 0, range: 4 ..< 12),
            TerminalExternalLinkRange(line: 1, range: 0 ..< 4),
        ])

        // Command release restores I-beam and clears linkHighlightRanges.
        view.refreshPointer(modifiers: [])
        #expect(cursor.current === NSCursor.iBeam)
        #expect(view.linkHighlightRanges == nil)

        // 6. Setting allowsOsc8Links to false during Command-hover restores I-beam and clears highlight.
        view.heldModifierFlags = { .command }
        view.refreshPointer()
        #expect(cursor.current === NSCursor.pointingHand)
        #expect(view.linkHighlightRanges != nil)

        view.allowsOsc8Links = false
        #expect(cursor.current === NSCursor.iBeam)
        #expect(view.linkHighlightRanges == nil)
        view.allowsOsc8Links = true
        #expect(cursor.current === NSCursor.pointingHand)
        #expect(view.linkHighlightRanges != nil)

        // 5. Policy-blocked OSC 8 links keep I-beam (both sync non-file and async missing file).
        let badWebPoint = pointInWindow(view: view, column: 1, row: 3)
        view.pointerLocationInTopmostWindow = { _ in badWebPoint }
        view.refreshPointer(modifiers: .command)
        #expect(cursor.current === NSCursor.iBeam)

        let blockedFilePoint = pointInWindow(view: view, column: 1, row: 2)
        view.pointerLocationInTopmostWindow = { _ in blockedFilePoint }
        view.refreshPointer(modifiers: .command)
        try await wait("missing file check finishes") {
            !view.hasPendingFileLinkChecks
        }
        await flushMainQueue()
        #expect(cursor.current === NSCursor.iBeam)
    }

    @Test func selectionDragKeepsIBeamOverLinkAndResignKeyClearsStuckDrag() async throws {
        let (server, session, view, window, cursor) = try await makeFixture(columns: 20, rows: 4)
        defer {
            window.orderOut(nil)
            session.close()
            server.close()
            RemoteTerminalView.ignoresSystemFlagsMonitor = false
        }
        server.defineLinks([1: ";https://example.com"])
        let row0 = server.makeRow(line: 0, text: "hello world link", linkID: 1, linkColumns: 12 ..< 16)
        server.sendFrame(pointerModes: 0, changedRows: [row0])
        try await wait("row cached") {
            session.withState { _, cache in cache[0] != nil }
        }
        await flushMainQueue()

        let start = pointInWindow(view: view, column: 1, row: 0)
        let linkPoint = pointInWindow(view: view, column: 13, row: 0)
        view.pointerLocationInTopmostWindow = { _ in linkPoint }
        view.heldModifierFlags = { .command }

        view.refreshPointer()
        #expect(cursor.current === NSCursor.pointingHand)

        // Start a local selection drag across the link.
        view.mouseDown(with: try mouseEvent(type: .leftMouseDown, location: start, window: window, eventNumber: 1))
        view.mouseDragged(with: try mouseEvent(
            type: .leftMouseDragged, location: linkPoint, modifiers: .command, window: window, eventNumber: 2
        ))
        #expect(cursor.current === NSCursor.iBeam)
        #expect(view.linkHighlightRanges == nil)

        // Simulate a lost mouseUp when the window resigns key: the stuck drag clears.
        NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: window)
        view.refreshPointer(modifiers: .command)
        #expect(cursor.current === NSCursor.pointingHand)
    }

    @Test func overlaysLeavePointerAloneAndClearHoverHighlight() async throws {
        let (server, session, view, window, cursor) = try await makeFixture(columns: 30, rows: 10)
        defer {
            window.orderOut(nil)
            session.close()
            server.close()
            RemoteTerminalView.ignoresSystemFlagsMonitor = false
        }
        server.defineLinks([1: ";https://example.com"])
        let row0 = server.makeRow(line: 0, text: "link", linkID: 1, linkColumns: 0 ..< 4)
        server.sendFrame(pointerModes: 0, changedRows: [row0], firstLine: 0, endLine: 40, viewTop: 30)
        try await wait("scrollable frame") {
            session.state.endLine == 40 && session.withState { _, cache in cache[0] != nil }
        }
        // Put row0 at displayTop (30) too so we can hover it.
        let topRow = server.makeRow(line: 30, text: "link", linkID: 1, linkColumns: 0 ..< 4)
        server.sendFrame(pointerModes: 0, changedRows: [topRow], firstLine: 0, endLine: 40, viewTop: 30)
        try await wait("top link cached") {
            session.withState { _, cache in cache[30] != nil }
        }
        await flushMainQueue()

        let linkPoint = pointInWindow(view: view, column: 1, row: 0)
        view.pointerLocationInTopmostWindow = { _ in linkPoint }
        view.refreshPointer(modifiers: .command)
        #expect(cursor.current === NSCursor.pointingHand)
        #expect(view.linkHighlightRanges != nil)

        // Moving onto the FindBar leaves cursor alone and clears linkHighlightRanges.
        view.performFind(.showFindInterface)
        window.contentView?.layoutSubtreeIfNeeded()
        let findBar = try #require(view.subviews.first { $0 is FindBar })
        #expect(!findBar.isHidden && !findBar.frame.isEmpty)
        for rect in view.pointerCursorRects() {
            #expect(rect.intersection(findBar.frame).isEmpty)
        }
        let findCenter = findBar.convert(NSPoint(x: findBar.bounds.midX, y: findBar.bounds.midY), to: nil)
        cursor.current = .arrow
        view.mouseMoved(with: try mouseEvent(type: .mouseMoved, location: findCenter, modifiers: .command, window: window))
        #expect(cursor.current === NSCursor.arrow)
        #expect(view.linkHighlightRanges == nil)

        // Re-establish hover, then verify Banner overlay clears hover and is excluded from cursor rects.
        view.performFind(.hideFindInterface)
        view.refreshPointer(modifiers: .command)
        #expect(view.linkHighlightRanges != nil)

        view.showBanner("Disconnected", actionTitle: "Retry", action: {})
        window.contentView?.layoutSubtreeIfNeeded()
        let banner = try #require(view.subviews.first { $0 is RemoteSessionBanner })
        for rect in view.pointerCursorRects() {
            #expect(rect.intersection(banner.frame).isEmpty)
        }
        let bannerCenter = banner.convert(NSPoint(x: banner.bounds.midX, y: banner.bounds.midY), to: nil)
        cursor.current = .arrow
        view.mouseMoved(with: try mouseEvent(type: .mouseMoved, location: bannerCenter, modifiers: .command, window: window))
        #expect(cursor.current === NSCursor.arrow)
        #expect(view.linkHighlightRanges == nil)

        // Visible scroller leaves pointer alone, clears hover, and is excluded from cursor rects.
        view.hideBanner()
        view.refreshPointer(modifiers: .command)
        #expect(view.linkHighlightRanges != nil)
        let scroller = try #require(view.subviews.first { $0 is NSScroller } as? NSScroller)
        scroller.isHidden = false
        scroller.isEnabled = true
        scroller.alphaValue = 1
        for rect in view.pointerCursorRects() {
            #expect(rect.intersection(scroller.frame).isEmpty)
        }
        let scrollerCenter = scroller.convert(NSPoint(x: scroller.bounds.midX, y: scroller.bounds.midY), to: nil)
        cursor.current = .arrow
        view.mouseMoved(with: try mouseEvent(type: .mouseMoved, location: scrollerCenter, modifiers: .command, window: window))
        #expect(cursor.current === NSCursor.arrow)
        #expect(view.linkHighlightRanges == nil)

        // When hidden again, the scroller area is back in terminal cursor rects.
        scroller.isHidden = true
        #expect(view.pointerCursorRects() == [view.bounds])

        // Any interactive host overlay (such as ProgramResumeBanner) leaves cursor rects.
        let resumeOverlay = NSButton(title: "Resume", target: nil, action: nil)
        resumeOverlay.frame = NSRect(x: 20, y: 20, width: 100, height: 30)
        view.addSubview(resumeOverlay)
        for rect in view.pointerCursorRects() {
            #expect(rect.intersection(resumeOverlay.frame).isEmpty)
        }
        resumeOverlay.removeFromSuperview()
    }

    @Test func unfocusedSplitPaneUpdatesPointerOnSharedFlagsMonitor() async throws {
        RemoteTerminalView.ignoresSystemFlagsMonitor = true
        var fdsA: [Int32] = [0, 0]
        var fdsB: [Int32] = [0, 0]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &fdsA) == 0,
              socketpair(AF_UNIX, SOCK_STREAM, 0, &fdsB) == 0 else {
            throw POSIXError(.EIO)
        }
        let serverA = PointerTestServer(socket: fdsA[1], columns: 20, rows: 6)
        let serverB = PointerTestServer(socket: fdsB[1], columns: 20, rows: 6)
        let sessionA = RemoteSession(socket: fdsA[0], clientName: "pane-a", build: "test")
        let sessionB = RemoteSession(socket: fdsB[0], clientName: "pane-b", build: "test")
        let font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
        let paneA = RemoteTerminalView(session: sessionA, font: font)
        let paneB = RemoteTerminalView(session: sessionB, font: font)
        let cursor = PointerCursorBox()
        paneA.heldModifierFlags = { [] }
        paneB.heldModifierFlags = { [] }
        paneA.currentPointerCursor = { cursor.current }
        paneA.applyPointerCursor = { cursor.current = $0 }
        paneB.currentPointerCursor = { cursor.current }
        paneB.applyPointerCursor = { cursor.current = $0 }

        let paneSize = NSSize(width: paneA.cellSize.width * 20, height: paneA.cellSize.height * 6)
        let container = NSView(frame: NSRect(x: 0, y: 0, width: paneSize.width * 2, height: paneSize.height))
        paneA.frame = NSRect(origin: .zero, size: paneSize)
        paneB.frame = NSRect(x: paneSize.width, y: 0, width: paneSize.width, height: paneSize.height)
        container.addSubview(paneA)
        container.addSubview(paneB)

        let window = NSWindow(
            contentRect: NSRect(origin: NSPoint(x: -30_000, y: -30_000), size: container.bounds.size),
            styleMask: .borderless,
            backing: .buffered,
            defer: false
        )
        window.contentView = container
        window.orderFront(nil)
        defer {
            window.orderOut(nil)
            sessionA.close()
            sessionB.close()
            serverA.close()
            serverB.close()
            RemoteTerminalView.ignoresSystemFlagsMonitor = false
        }

        sessionA.start(size: WireGridSize(columns: 20, rows: 6), focused: true)
        sessionB.start(size: WireGridSize(columns: 20, rows: 6), focused: false)
        try await wait("both panes attached") {
            sessionA.state.connected && sessionB.state.connected
        }

        serverB.defineLinks([1: ";https://example.com"])
        let linkRow = serverB.makeRow(line: 0, text: "click", linkID: 1, linkColumns: 0 ..< 5)
        serverB.sendFrame(pointerModes: 0, changedRows: [linkRow])
        try await wait("pane B link row cached") {
            sessionB.withState { state, cache in state.links[1] != nil && cache[0] != nil }
        }
        await flushMainQueue()

        // Pane A is first responder; pointer hovers over unfocused Pane B's link.
        #expect(window.makeFirstResponder(paneA))
        #expect(paneA.followsPointerFlags && paneB.followsPointerFlags)
        let paneBLinkPoint = pointInWindow(view: paneB, column: 2, row: 0)
        paneA.pointerLocationInTopmostWindow = { _ in paneBLinkPoint }
        paneB.pointerLocationInTopmostWindow = { _ in paneBLinkPoint }
        cursor.current = .iBeam

        RemoteTerminalView.handlePointerFlagsChanged(.command)
        #expect(cursor.current === NSCursor.pointingHand)
        #expect(paneB.linkHighlightRanges == [TerminalExternalLinkRange(line: 0, range: 0 ..< 5)])
        #expect(paneA.linkHighlightRanges == nil)

        RemoteTerminalView.handlePointerFlagsChanged([])
        #expect(cursor.current === NSCursor.iBeam)
        #expect(paneB.linkHighlightRanges == nil)
    }

    @Test func localFileHoverChecksOffMainThreadAndRemotePaneBlocksFileLinks() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let existing = dir.appendingPathComponent("note.txt")
        try Data("hi".utf8).write(to: existing)

        let (server, session, view, window, cursor) = try await makeFixture(columns: 16, rows: 3)
        defer {
            window.orderOut(nil)
            session.close()
            server.close()
            RemoteTerminalView.ignoresSystemFlagsMonitor = false
        }
        var opened: [String] = []
        view.openLinkHandler = { opened.append($0.link) }

        server.defineLinks([1: ";\(existing.absoluteString)"])
        let row0 = server.makeRow(line: 0, text: "filelink", linkID: 1, linkColumns: 0 ..< 8)
        server.sendFrame(pointerModes: 0, changedRows: [row0])
        try await wait("file link row cached") {
            session.withState { state, cache in state.links[1] != nil && cache[0] != nil }
        }
        await flushMainQueue()

        let linkPoint = pointInWindow(view: view, column: 2, row: 0)
        view.pointerLocationInTopmostWindow = { _ in linkPoint }
        view.heldModifierFlags = { .command }
        cursor.current = .iBeam

        // Local persistent pane: first synchronous hover does not block main.
        // Leaving and returning during the in-flight check still resolves to pointing hand.
        view.refreshPointer(modifiers: .command)
        #expect(cursor.current === NSCursor.iBeam)
        view.refreshPointer(modifiers: [])
        view.refreshPointer(modifiers: .command)
        try await wait("async file link check resolves to pointing hand") {
            cursor.current === NSCursor.pointingHand
        }

        // A remote SSH destination blocks file: links on hover and passes Command-clicks to mouse reporting.
        server.sendFrame(pointerModes: 1, changedRows: [row0])
        try await wait("mouse reporting enabled") {
            session.state.mouseReporting
        }
        view.remoteDestination = "user@example.com"
        #expect(cursor.current === NSCursor.arrow)
        #expect(view.linkHighlightRanges == nil)
        view.mouseDown(with: try mouseEvent(type: .leftMouseDown, location: linkPoint, modifiers: .command, window: window, eventNumber: 1))
        view.mouseUp(with: try mouseEvent(type: .leftMouseUp, location: linkPoint, modifiers: .command, window: window, eventNumber: 2))
        #expect(opened.isEmpty)
        try await wait("SSH Command-click on file: link reaches mouse reporting") {
            server.mouseMessages.withLock { $0.count == 2 }
        }
    }

    @Test func commandClickOpensAcrossCellsOfSameLinkHandlesWideCharsAndCancelsOutside() async throws {
        let (server, session, view, window, cursor) = try await makeFixture(columns: 16, rows: 3)
        defer {
            window.orderOut(nil)
            session.close()
            server.close()
            RemoteTerminalView.ignoresSystemFlagsMonitor = false
        }
        var opened: [String] = []
        view.openLinkHandler = { opened.append($0.link) }

        server.defineLinks([
            1: ";https://example.com",
            2: ";https://example.jp",
        ])
        let row0 = server.makeRow(line: 0, text: "    example.com ", linkID: 1, linkColumns: 4 ..< 15)
        let row1 = server.makeWideRow(line: 1, characters: ["日", "本", "語"], linkID: 2)
        server.sendFrame(pointerModes: 0, changedRows: [row0, row1])
        try await wait("link rows cached") {
            session.withState { state, cache in
                state.links[1] != nil && state.links[2] != nil && cache[0] != nil && cache[1] != nil
            }
        }
        await flushMainQueue()

        let startCell = pointInWindow(view: view, column: 5, row: 0)
        let otherLinkCell = pointInWindow(view: view, column: 10, row: 0)
        let outsideCell = pointInWindow(view: view, column: 1, row: 0)
        let outsideRight = NSPoint(x: view.bounds.maxX + 40, y: startCell.y)

        // A press on one cell and a release on another cell of the same link open the link.
        view.mouseDown(with: try mouseEvent(type: .leftMouseDown, location: startCell, modifiers: .command, window: window, eventNumber: 1))
        view.mouseUp(with: try mouseEvent(type: .leftMouseUp, location: otherLinkCell, modifiers: .command, window: window, eventNumber: 2))
        #expect(opened == ["https://example.com"])

        // A release outside the link or outside view bounds cancels the click.
        view.mouseDown(with: try mouseEvent(type: .leftMouseDown, location: startCell, modifiers: .command, window: window, eventNumber: 3))
        view.mouseUp(with: try mouseEvent(type: .leftMouseUp, location: outsideCell, modifiers: .command, window: window, eventNumber: 4))
        view.mouseDown(with: try mouseEvent(type: .leftMouseDown, location: startCell, modifiers: .command, window: window, eventNumber: 5))
        view.mouseUp(with: try mouseEvent(type: .leftMouseUp, location: outsideRight, modifiers: .command, window: window, eventNumber: 6))
        #expect(opened == ["https://example.com"])

        // Wide characters include their spacer cells in hover spans and Command-clicks.
        let wideLead = pointInWindow(view: view, column: 0, row: 1)
        let wideSpacer = pointInWindow(view: view, column: 1, row: 1)
        view.pointerLocationInTopmostWindow = { _ in wideSpacer }
        view.refreshPointer(modifiers: .command)
        #expect(cursor.current === NSCursor.pointingHand)
        #expect(view.linkHighlightRanges == [TerminalExternalLinkRange(line: 1, range: 0 ..< 6)])

        view.mouseDown(with: try mouseEvent(type: .leftMouseDown, location: wideLead, modifiers: .command, window: window, eventNumber: 7))
        view.mouseUp(with: try mouseEvent(type: .leftMouseUp, location: wideSpacer, modifiers: .command, window: window, eventNumber: 8))
        #expect(opened == ["https://example.com", "https://example.jp"])
    }

    @Test func mode1003DeduplicatesCellMotionIgnoresCoveredWindowAndResignKeyClearsPressedButton() async throws {
        let (server, session, view, window, _) = try await makeFixture(columns: 20, rows: 6)
        defer {
            window.orderOut(nil)
            session.close()
            server.close()
            RemoteTerminalView.ignoresSystemFlagsMonitor = false
        }
        // Enable DECSET 1003 any-event tracking (mode 4, cell-based).
        let row0 = server.makeRow(line: 0, text: "hello world")
        server.sendFrame(pointerModes: 0, changedRows: [row0])
        try await wait("initial row cached") {
            session.withState { _, cache in cache[0] != nil }
        }
        await flushMainQueue()

        let cellA1 = pointInWindow(view: view, column: 2, row: 0)
        let cellA2 = NSPoint(x: cellA1.x + 1, y: cellA1.y)
        let cellB = pointInWindow(view: view, column: 5, row: 0)

        // Create a prior text selection, then turn on mode 1003.
        view.mouseDown(with: try mouseEvent(type: .leftMouseDown, location: cellA1, window: window, eventNumber: 1))
        view.mouseDragged(with: try mouseEvent(type: .leftMouseDragged, location: cellB, window: window, eventNumber: 2))
        view.mouseUp(with: try mouseEvent(type: .leftMouseUp, location: cellB, window: window, eventNumber: 3))
        #expect(view.selectionActive)

        server.sendFrame(pointerModes: 4, changedRows: [row0])
        try await wait("mode 1003 active") {
            session.state.pointerModes & 0x7 == 4
        }
        await flushMainQueue()
        view.pointerLocationInTopmostWindow = { _ in cellA1 }

        // Two moves inside the same cell send only one motion report.
        view.mouseMoved(with: try mouseEvent(type: .mouseMoved, location: cellA1, window: window, eventNumber: 4))
        view.mouseMoved(with: try mouseEvent(type: .mouseMoved, location: cellA2, window: window, eventNumber: 5))
        view.mouseMoved(with: try mouseEvent(type: .mouseMoved, location: cellB, window: window, eventNumber: 6))
        try await wait("two deduplicated motion reports") {
            server.mouseMessages.withLock { $0.count == 2 }
        }
        let reportedCols = server.mouseMessages.withLock { $0.map(\.column) }
        #expect(reportedCols == [2, 5])

        // When another window covers this view, mouseMoved ignores motion.
        view.pointerLocationInTopmostWindow = { _ in nil }
        view.mouseMoved(with: try mouseEvent(type: .mouseMoved, location: pointInWindow(view: view, column: 7, row: 0), window: window, eventNumber: 7))
        await flushMainQueue()
        #expect(server.mouseMessages.withLock { $0.count } == 2)

        // Press left button during mouse reporting, lose key without mouseUp:
        // resign-key sends a release report; continued mouseDragged does not extend the old selection.
        view.pointerLocationInTopmostWindow = { _ in cellA1 }
        view.mouseDown(with: try mouseEvent(type: .leftMouseDown, location: cellA1, window: window, eventNumber: 8))
        try await wait("press reported") {
            server.mouseMessages.withLock { $0.count == 3 }
        }
        NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: window)
        try await wait("release reported on resign key") {
            server.mouseMessages.withLock { $0.count == 4 }
        }
        let release = try #require(server.mouseMessages.withLock { $0.last })
        #expect(release.action == UInt8(TerminalMouseAction.release.rawValue))
        #expect(release.button == UInt8(TerminalMouseButton.left.rawValue))
        #expect(release.column == 2 && release.row == 0)

        let selectionBeforeDrag = view.source.selection
        view.mouseDragged(with: try mouseEvent(type: .leftMouseDragged, location: pointInWindow(view: view, column: 9, row: 0), window: window, eventNumber: 9))
        #expect(view.source.selection == selectionBeforeDrag)

        // A new Shift-drag selects text cleanly without sending mouse reports.
        view.mouseDown(with: try mouseEvent(type: .leftMouseDown, location: cellA1, modifiers: .shift, window: window, eventNumber: 10))
        view.mouseDragged(with: try mouseEvent(type: .leftMouseDragged, location: cellB, modifiers: .shift, window: window, eventNumber: 11))
        #expect(view.selectionActive)
        #expect(server.mouseMessages.withLock { $0.count } == 4)

        // replaceSession clears the old selection.
        let replacement = RemoteSession(socket: -1, clientName: "replacement", build: "test")
        view.replaceSession(replacement)
        #expect(!view.selectionActive)
        #expect(view.source.selection == nil)
        replacement.close()

        // Mode 1003 shutdown keeps window.acceptsMouseMovedEvents enabled on macOS 26+.
        if #available(macOS 26, *) {
            #expect(window.acceptsMouseMovedEvents)
        }
    }

    @Test func simultaneousMouseButtonsReleaseIndependentlyAndCoveredMoveResetsMotionCache() async throws {
        let (server, session, view, window, _) = try await makeFixture(columns: 20, rows: 6)
        defer {
            window.orderOut(nil)
            session.close()
            server.close()
            RemoteTerminalView.ignoresSystemFlagsMonitor = false
        }
        let row0 = server.makeRow(line: 0, text: "hello world")
        server.sendFrame(pointerModes: 4, changedRows: [row0])
        try await wait("mode 1003 active") {
            session.state.pointerModes & 0x7 == 4
        }
        await flushMainQueue()

        let cellA = pointInWindow(view: view, column: 2, row: 0)
        let cellB = pointInWindow(view: view, column: 5, row: 0)

        // Move to cellA, move onto a covered window, then return to cellA.
        // The second visit sends a new motion report because the covered move clears the cache.
        view.pointerLocationInTopmostWindow = { _ in cellA }
        view.mouseMoved(with: try mouseEvent(type: .mouseMoved, location: cellA, window: window, eventNumber: 1))
        try await wait("first motion report") {
            server.mouseMessages.withLock { $0.count == 1 }
        }
        view.pointerLocationInTopmostWindow = { _ in nil }
        view.mouseMoved(with: try mouseEvent(type: .mouseMoved, location: cellB, window: window, eventNumber: 2))
        view.pointerLocationInTopmostWindow = { _ in cellA }
        view.mouseMoved(with: try mouseEvent(type: .mouseMoved, location: cellA, window: window, eventNumber: 3))
        try await wait("motion report after return") {
            server.mouseMessages.withLock { $0.count == 2 }
        }

        // Hold the right button, click and release the left button, then release the right button.
        // The program receives both releases.
        view.rightMouseDown(with: try mouseEvent(type: .rightMouseDown, location: cellA, window: window, eventNumber: 4))
        view.mouseDown(with: try mouseEvent(type: .leftMouseDown, location: cellB, window: window, eventNumber: 5))
        view.mouseUp(with: try mouseEvent(type: .leftMouseUp, location: cellB, window: window, eventNumber: 6))
        view.rightMouseUp(with: try mouseEvent(type: .rightMouseUp, location: cellA, window: window, eventNumber: 7))
        try await wait("all four press and release reports arrive") {
            server.mouseMessages.withLock { $0.count == 6 }
        }
        let buttonEvents = server.mouseMessages.withLock { messages in
            Array(messages.dropFirst(2)).map { ($0.action, $0.button) }
        }
        #expect(buttonEvents.map(\.0) == [
            UInt8(TerminalMouseAction.press.rawValue),
            UInt8(TerminalMouseAction.press.rawValue),
            UInt8(TerminalMouseAction.release.rawValue),
            UInt8(TerminalMouseAction.release.rawValue),
        ])
        #expect(buttonEvents.map(\.1) == [
            UInt8(TerminalMouseButton.right.rawValue),
            UInt8(TerminalMouseButton.left.rawValue),
            UInt8(TerminalMouseButton.left.rawValue),
            UInt8(TerminalMouseButton.right.rawValue),
        ])
    }

    @Test func mouseCellHandlesNonFiniteAndExtremePoints() async throws {
        #expect(RemoteTerminalView.sanitizedPixelCoordinate(.nan, scale: 2) == 0)
        #expect(RemoteTerminalView.sanitizedPixelCoordinate(.infinity, scale: 2) == 0)
        #expect(RemoteTerminalView.sanitizedPixelCoordinate(-.infinity, scale: 2) == 0)
        #expect(RemoteTerminalView.sanitizedPixelCoordinate(.greatestFiniteMagnitude, scale: 2) == Int.max)

        let (server, session, view, window, _) = try await makeFixture(columns: 20, rows: 6)
        defer {
            window.orderOut(nil)
            session.close()
            server.close()
            RemoteTerminalView.ignoresSystemFlagsMonitor = false
        }

        let badPoints: [NSPoint] = [
            NSPoint(x: CGFloat.nan, y: CGFloat.nan),
            NSPoint(x: CGFloat.infinity, y: -CGFloat.infinity),
            NSPoint(x: -CGFloat.infinity, y: CGFloat.infinity),
            NSPoint(x: CGFloat.greatestFiniteMagnitude, y: -CGFloat.greatestFiniteMagnitude),
        ]
        for point in badPoints {
            let hit = view.mouseCell(at: point)
            #expect(hit.column >= 0 && hit.column < 20)
            #expect(hit.row >= 0 && hit.row < 6)
            #expect(hit.pixelX >= 0 && hit.pixelY >= 0)
        }
    }
}
