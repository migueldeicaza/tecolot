import Foundation
import Synchronization
import Testing
import TecolotSessionDirectory
import TecolotTransport
import TecolotWire
@testable import TecolotSessionClient
@testable import TecolotSessionHost
#if canImport(Darwin)
    import Darwin
#endif

func makeHost(rows: Int = 10, columns: Int = 40, scrollback: Int = 5000) -> SessionHost {
    let launch = SessionLaunch(
        executable: "/bin/sh",
        environment: ["PATH=/usr/bin:/bin"],
        columns: columns,
        rows: rows,
        scrollback: scrollback
    )
    return SessionHost(id: "client\(UInt32.random(in: 0 ... .max))", launch: launch, build: "test")
}

extension SessionHost {
    func inject(_ text: String) {
        let bytes = Array(text.utf8)
        ptyQueue.sync {
            dataReceived(slice: bytes[...])
        }
    }
}

func connect(
    _ host: SessionHost,
    rows: Int = 10,
    columns: Int = 40,
    clientInstance: String = ""
) throws -> RemoteSession {
    var fds: [Int32] = [0, 0]
    guard socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0 else {
        throw POSIXError(.EIO)
    }
    host.accept(socket: fds[1])
    let session = RemoteSession(socket: fds[0], clientName: "test", build: "test", clientInstance: clientInstance)
    session.start(size: WireGridSize(columns: columns, rows: rows), focused: true)
    return session
}

func eventually(_ what: String, timeout: TimeInterval = 5, _ condition: () -> Bool) async throws {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if condition() {
            return
        }
        try await Task.sleep(nanoseconds: 2_000_000)
    }
    Issue.record("timed out: \(what)")
}

func screen(_ session: RemoteSession) -> [String] {
    session.withState { state, cache in
        (0 ..< Int64(state.rows)).map { offset in
            let line = state.displayTop + offset
            guard let row = cache[line] else {
                return "<missing>"
            }
            return cache.text(from: (line, 0), to: (line, row.cells.count - 1))?
                .replacingOccurrences(of: "\\s+$", with: "", options: .regularExpression) ?? ""
        }
    }
}

final class EventLog: @unchecked Sendable {
    let events = Mutex<[RemoteSessionEvent]>([])
    func add(_ event: RemoteSessionEvent) {
        events.withLock {
            $0.append(event)
        }
    }
    var titles: [String] {
        events.withLock {
            $0.compactMap {
                if case .title(let title) = $0 {
                    return title
                } else {
                    return nil
                }
            }
        }
    }
}

final class Inbox: Sendable {
    let items = Mutex<[Envelope]>([])
    var all: [Envelope] {
        items.withLock {
            $0
        }
    }
}

/// A helper that answers Hello, keeps what the client sends and passes
/// each message to `handle`.
func fakeHelper(_ handle: @escaping @Sendable (Envelope, MessageChannel) -> Void) throws
-> (MessageChannel, Inbox, RemoteSession) {
    var fds: [Int32] = [0, 0]
    guard socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0 else {
        throw POSIXError(.EIO)
    }
    let helper = MessageChannel(readFD: fds[1], writeFD: fds[1])
    let received = Inbox()
    helper.onMessage = { [unowned helper] envelope in
        received.items.withLock {
            $0.append(envelope)
        }
        if envelope.kind == .hello {
            helper.send(HelloReplyMessage(
                version: SessionProtocol.version,
                build: "fake",
                capabilities: [],
                sessionID: "fake"
            ), requestID: envelope.requestID)
        }
        handle(envelope, helper)
    }
    helper.start()
    let session = RemoteSession(socket: fds[0], clientName: "test", build: "test")
    session.start(size: WireGridSize(columns: 40, rows: 10), focused: true)
    return (helper, received, session)
}

/// Passes the messages between a real helper and a session, and damages the
/// line numbers of as many frames as `damage` asks for.
final class FrameDamager: Sendable {
    let session: RemoteSession
    private let helperChannel: MessageChannel
    private let clientChannel: MessageChannel
    private let state = Mutex<(remaining: Int, attaches: Int, viewTop: UInt64)>((0, 0, 0))

    init(hostSocket: Int32, proxySocket: Int32, clientSocket: Int32) {
        let queue = DispatchQueue(label: "test.frame-damager")
        helperChannel = MessageChannel(readFD: hostSocket, writeFD: hostSocket, queue: queue)
        clientChannel = MessageChannel(readFD: proxySocket, writeFD: proxySocket, queue: queue)
        session = RemoteSession(socket: clientSocket, clientName: "test", build: "test")
        helperChannel.onMessage = { [weak self] envelope in
            self?.fromHelper(envelope)
        }
        clientChannel.onMessage = { [weak self] envelope in
            guard let self else {
                return
            }
            if envelope.kind == .attach {
                state.withLock {
                    $0.attaches += 1
                }
            }
            helperChannel.sendEncoded(Self.encode(envelope))
        }
        clientChannel.onClose = { [helperChannel] _ in
            helperChannel.close()
        }
        helperChannel.start()
        clientChannel.start()
        session.start(size: WireGridSize(columns: 40, rows: 10), focused: true)
    }

    var attachCount: Int {
        state.withLock {
            $0.attaches
        }
    }
    var lastViewTop: UInt64 {
        state.withLock {
            $0.viewTop
        }
    }
    func damage(_ count: Int) {
        state.withLock {
            $0.remaining = count
        }
    }
    func close() {
        session.close()
        clientChannel.close()
        helperChannel.close()
    }

    private func fromHelper(_ envelope: Envelope) {
        if envelope.kind == .frame, var frame = try? envelope.decode(FrameMessage.self) {
            let damaged = state.withLock { state in
                state.viewTop = frame.viewTop
                guard state.remaining > 0 else {
                    return false
                }
                state.remaining -= 1
                return true
            }
            if damaged {
                frame.firstLine = .max
                clientChannel.send(frame)
                return
            }
        }
        clientChannel.sendEncoded(Self.encode(envelope))
    }

    /// Encodes the envelope again without a change.
    private static func encode(_ envelope: Envelope) -> [UInt8] {
        let payload = envelope.payload
        var body = WireWriter()
        body.varint(UInt64(envelope.kind.rawValue))
        body.u8(envelope.flags.rawValue)
        if let request = envelope.requestID {
            body.varint(request)
        }
        body.raw(payload.bytes[payload.offset ..< payload.end])
        var writer = WireWriter()
        writer.u32(UInt32(body.bytes.count))
        writer.raw(body.bytes)
        return writer.bytes
    }
}

struct RemoteSessionTests {
    @Test func settersQueuedAfterStartUpdateLegacyReattach() async throws {
        var fds: [Int32] = [0, 0]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0 else {
            throw POSIXError(.EIO)
        }
        let helper = MessageChannel(readFD: fds[1], writeFD: fds[1])
        let attaches = Mutex<[AttachMessage]>([])
        helper.onMessage = { envelope in
            if envelope.kind == .attach, let attach = try? envelope.decode(AttachMessage.self) {
                attaches.withLock {
                    $0.append(attach)
                }
            }
        }
        helper.start()
        let session = RemoteSession(socket: fds[0], clientName: "test", build: "test")
        defer { session.close()
            helper.close()
        }
        // Hold start on its queue so the setters deterministically arrive first.
        session.queue.suspend()
        session.start(size: WireGridSize(columns: 80, rows: 24), focused: true, scale: 100)
        let currentSize = WireGridSize(columns: 132, rows: 43)
        session.resize(currentSize, scale: 200)
        session.setFocus(false)
        session.setFramesEnabled(false)
        session.queue.resume()
        try await eventually("initial attach") {
            attaches.withLock {
                $0.count == 1
            }
        }
        helper.send(HelloReplyMessage(version: 1, build: "old helper", capabilities: [], sessionID: "test"))
        try await eventually("legacy reattach") {
            attaches.withLock {
                $0.count == 2
            }
        }
        let attach = try #require(attaches.withLock {
            $0.last
        })
        #expect(attach.size == currentSize)
        #expect(attach.scale == 200)
        #expect(!attach.focused)
        #expect(attach.maximumFramesPerSecond == 1)
    }

    @Test(arguments: [SessionCapabilities(), [.statusOnly, .metadata]])
    func frameVisibilityWaitsForHelloAndAppliesLatestRequest(capabilities: SessionCapabilities) async throws {
        var fds: [Int32] = [0, 0]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0 else {
            throw POSIXError(.EIO)
        }
        let helper = MessageChannel(readFD: fds[1], writeFD: fds[1])
        let attaches = Mutex<[Int]>([])
        let rates = Mutex<[Int]>([])
        helper.onMessage = { envelope in
            if envelope.kind == .attach, let attach = try? envelope.decode(AttachMessage.self) {
                attaches.withLock {
                    $0.append(attach.maximumFramesPerSecond)
                }
            } else if envelope.kind == .setFrameRate, let rate = try? envelope.decode(SetFrameRateMessage.self) {
                rates.withLock {
                    $0.append(rate.maximumFramesPerSecond)
                }
            }
        }
        helper.start()
        let session = RemoteSession(socket: fds[0], clientName: "test", build: "test")
        defer { session.close()
            helper.close()
        }
        session.start(size: WireGridSize(columns: 80, rows: 24), focused: true)
        try await eventually("initial attach") {
            attaches.withLock {
                $0.count == 1
            }
        }
        session.setFramesEnabled(false)
        session.setFramesEnabled(true)
        session.setFramesEnabled(false)
        await withCheckedContinuation { c in
            session.queue.async {
                c.resume()
            }
        }
        // No premature legacy reattach while hello is delayed.
        #expect(attaches.withLock {
            $0
        } == [120])
        helper.send(HelloReplyMessage(version: 1, build: "helper", capabilities: capabilities, sessionID: "test"))
        if capabilities.contains([.statusOnly, .metadata]) {
            try await eventually("suspend after hello") {
                rates.withLock {
                    $0.last == 0
                }
            }
            #expect(attaches.withLock {
                $0
            } == [120])
            #expect(rates.withLock {
                $0
            } == [0])
        } else {
            try await eventually("legacy fallback after hello") {
                attaches.withLock {
                    $0.last == 1
                }
            }
            #expect(attaches.withLock {
                $0
            } == [120, 1])
            #expect(rates.withLock {
                $0.isEmpty
            })
        }
    }

    @Test(arguments: [SessionCapabilities(), [.infoReports]])
    func infoReportsWaitForHelloAndSendOnlyChanges(capabilities: SessionCapabilities) async throws {
        var fds: [Int32] = [0, 0]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0 else {
            throw POSIXError(.EIO)
        }
        let helper = MessageChannel(readFD: fds[1], writeFD: fds[1])
        let attaches = Mutex(0)
        let requests = Mutex<[InfoReportMode]>([])
        helper.onMessage = { envelope in
            if envelope.kind == .attach {
                attaches.withLock {
                    $0 += 1
                }
            } else if envelope.kind == .setInfoReports, let message = try? envelope.decode(SetInfoReportsMessage.self) {
                requests.withLock {
                    $0.append(message.mode)
                }
            }
        }
        helper.start()
        let session = RemoteSession(socket: fds[0], clientName: "test", build: "test")
        defer { session.close()
            helper.close()
        }
        session.start(size: WireGridSize(columns: 80, rows: 24), focused: true)
        try await eventually("initial attach") {
            attaches.withLock {
                $0 == 1
            }
        }
        session.setInfoReportMode(.live)
        session.setInfoReportMode(.off)
        helper.send(HelloReplyMessage(version: 1, build: "helper", capabilities: capabilities, sessionID: "test"))
        try await eventually("hello reply") {
            session.state.connected
        }
        // The helper got off at hello; off again is no change.
        session.setInfoReportMode(.off)
        session.setInfoReportMode(.background)
        await withCheckedContinuation { c in
            session.queue.async {
                c.resume()
            }
        }
        if capabilities.contains(.infoReports) {
            try await eventually("requests after hello") {
                requests.withLock {
                    $0 == [.off, .background]
                }
            }
        } else {
            try await Task.sleep(for: .milliseconds(100))
            #expect(requests.withLock {
                $0.isEmpty
            })
        }
    }

    @Test(arguments: [SessionCapabilities(), [.statusOnly]])
    func oldHelperReattachAndHistoryFetchDoNotReportNewOutput(capabilities: SessionCapabilities) async throws {
        var fds: [Int32] = [0, 0]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0 else {
            throw POSIXError(.EIO)
        }
        let old = MessageChannel(readFD: fds[1], writeFD: fds[1])
        let rates = Mutex<[Int]>([])
        let changes = Mutex<[RemoteSessionChange]>([])
        func row(_ text: String, line: UInt64 = 0, version: UInt64) -> WireRowRecord {
            var encoder = RowEncoder()
            encoder.begin(WireRowHeader(columns: 40))
            for byte in text.utf8 {
                encoder.append(.ascii(byte), style: .plain)
            }
            return WireRowRecord(line: line, version: version, payload: encoder.finish())
        }
        let initialRow = row("existing", version: 1)
        old.onMessage = { envelope in
            switch envelope.kind {
            case .hello:
                old.send(HelloReplyMessage(version: SessionProtocol.version, build: "old", capabilities: capabilities, sessionID: "old"), requestID: envelope.requestID)
            case .attach:
                guard let attach = try? envelope.decode(AttachMessage.self) else {
                    return
                }
                let sequence = rates.withLock { values in
                    values.append(attach.maximumFramesPerSecond)
                    return UInt64(values.count)
                }
                old.send(FrameMessage(
                    sequence: sequence,
                    snapshotSequence: 1,
                    buffer: .normal,
                    epoch: 1,
                    firstLine: 0,
                    endLine: 10,
                    viewTop: 0,
                    columns: 40,
                    rows: 10,
                    cursor: WireCursor(line: 0, column: 0, visible: true, blink: false, style: 0),
                    changedRows: [initialRow]
                ))
            default:
                break
            }
        }
        old.start()
        let session = RemoteSession(socket: fds[0], clientName: "test", build: "test")
        session.onChange = { change in
            changes.withLock {
                $0.append(change)
            }
        }
        defer { session.close()
            old.close()
        }
        session.start(size: WireGridSize(columns: 40, rows: 10), focused: true)
        try await eventually("initial frame") {
            session.state.lastFrameSequence == 1
        }
        #expect(!changes.withLock {
            $0.contains {
                $0.contains(.output)
            }
        })
        changes.withLock {
            $0.removeAll()
        }
        session.setFramesEnabled(false)
        try await eventually("one fps reattach") {
            session.state.lastFrameSequence == 2
        }
        #expect(rates.withLock {
            $0.last
        } == 1)
        #expect(!changes.withLock {
            $0.contains {
                $0.contains(.rows) || $0.contains(.output)
            }
        })
        old.send(RowsMessage(snapshotSequence: 1, buffer: .normal, epoch: 1, final: true, records: [row("history", line: 9, version: 1)]))
        try await eventually("history fetch") {
            session.withState { _, cache in
                cache[9] != nil
            }
        }
        #expect(!changes.withLock {
            $0.contains {
                $0.contains(.output)
            }
        })
        old.send(FrameMessage(
            sequence: 3,
            snapshotSequence: 2,
            buffer: .normal,
            epoch: 1,
            firstLine: 0,
            endLine: 10,
            viewTop: 0,
            columns: 40,
            rows: 10,
            cursor: WireCursor(line: 0, column: 0, visible: true, blink: false, style: 0),
            changedRows: [row("new output", version: 2)]
        ))
        try await eventually("actual output") {
            changes.withLock {
                $0.contains {
                    $0.contains(.output)
                }
            }
        }
    }

    /// A restored pane preloads its saved rows into the session that it
    /// opens. The rows can have the versions of the helper's rows, so the
    /// first frame must replace all of them, also the rows above the screen.
    @Test func firstFrameReplacesPreloadedRows() async throws {
        let host = makeHost()
        host.inject((0 ..< 30).map {
            "line \($0)\r\n"
        }.joined())
        // The versions of the helper's rows, as a new session restored from an ended one can have.
        let probe = try connect(host)
        try await eventually("probe frame") {
            probe.state.lastFrameSequence > 0
        }
        probe.scroll(toTop: 0)
        try await eventually("probe scrollback") {
            screen(probe).first == "line 0"
        }
        let versions = probe.withState { _, cache in
            (0 ..< 31).map {
                cache[Int64($0)]?.version ?? 0
            }
        }
        probe.close()

        var fds: [Int32] = [0, 0]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0 else {
            throw POSIXError(.EIO)
        }
        let session = RemoteSession(socket: fds[0], clientName: "test", build: "test")
        defer { session.close() }
        let saved = (0 ..< 31).map { line -> RemoteRowSnapshot.Row in
            var encoder = RowEncoder()
            encoder.begin(WireRowHeader(columns: 40))
            for byte in "stale".utf8 {
                encoder.append(.ascii(byte), style: .plain)
            }
            return RemoteRowSnapshot.Row(line: Int64(line), version: versions[line], payload: encoder.finish())
        }
        session.preload(RemoteRowSnapshot(
            sessionID: "old",
            savedAt: Date(),
            columns: 40,
            rows: 10,
            firstLine: 0,
            endLine: 31,
            savedRows: saved
        ))
        try await eventually("preloaded") {
            screen(session).first == "stale"
        }
        host.accept(socket: fds[1])
        session.start(size: WireGridSize(columns: 40, rows: 10), focused: true)
        try await eventually("first frame") {
            session.state.lastFrameSequence > 0
        }
        session.scroll(toTop: 0)
        try await eventually("scrollback from the helper") {
            screen(session).first == "line 0"
        }
        #expect(!screen(session).contains("stale"))
    }

    /// The app saves the rows at quit, the helper writes while no client is
    /// attached, and the next launch preloads the saved rows. The view keeps
    /// converted rows by line and stamp: the first frame stores the rows in
    /// a new cache, and a stamp of that cache must not be a stamp of a
    /// preloaded row, or the view shows the saved row.
    @Test func outputWhileDetachedReplacesPreloadedRows() async throws {
        let host = makeHost()
        host.inject("one\r\ntwo\r\n")
        let first = try connect(host)
        try await eventually("first attach") {
            screen(first).prefix(2) == ["one", "two"]
        }
        let pending = try #require(RemoteRowSnapshot.capture(first, sessionID: "s", limit: 100))
        let saved = try RemoteRowSnapshot.decode(pending.encode(savedAt: Date()))
        first.close()
        host.inject("detached\r\n")

        var fds: [Int32] = [0, 0]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0 else {
            throw POSIXError(.EIO)
        }
        let session = RemoteSession(socket: fds[0], clientName: "test", build: "test")
        defer { session.close() }
        session.preload(saved)
        try await eventually("preloaded") {
            screen(session).prefix(2) == ["one", "two"]
        }
        let preloaded = session.withState { state, cache in
            Set((state.firstLine ..< state.endLine).compactMap {
                cache[$0]?.stamp
            })
        }
        host.accept(socket: fds[1])
        session.start(size: WireGridSize(columns: 40, rows: 10), focused: true)
        try await eventually("detached output") {
            screen(session).prefix(3) == ["one", "two", "detached"]
        }
        let attached = session.withState { state, cache in
            Set((state.firstLine ..< state.endLine).compactMap {
                cache[$0]?.stamp
            })
        }
        #expect(preloaded.isDisjoint(with: attached))
    }

    @Test func newerClientInstanceClosesTheOlderConnection() async throws {
        let host = makeHost()
        let first = try connect(host, clientInstance: "same-pane")
        defer { first.close() }
        try await eventually("first attached") {
            first.state.connected
        }
        let log = EventLog()
        first.onEvent = {
            log.add($0)
        }
        let second = try connect(host, clientInstance: "same-pane")
        defer { second.close() }
        try await eventually("second attached") {
            second.state.connected
        }
        try await eventually("first closed") {
            log.events.withLock { $0.contains {
                if case .closed = $0 {
                    return true
                }
                return false
            } }
        }
        #expect(!first.state.connected)
        #expect(second.state.connected)
    }

    @Test func emptyInstanceAllowsTwoConnections() async throws {
        let host = makeHost()
        let first = try connect(host)
        defer { first.close() }
        try await eventually("first attached") {
            first.state.connected
        }
        let second = try connect(host)
        defer { second.close() }
        try await eventually("second attached") {
            second.state.connected
        }
        #expect(first.state.connected)
    }

    @Test func attachShowsTheLiveScreen() async throws {
        let host = makeHost()
        host.inject("alpha\r\nbeta\r\n\u{1b}]0;hello title\u{07}")
        let session = try connect(host)
        let log = EventLog()
        session.onEvent = {
            log.add($0)
        }
        try await eventually("screen") {
            screen(session).first == "alpha"
        }
        #expect(screen(session)[1] == "beta")
        let state = session.state
        #expect(state.connected)
        #expect(state.follow)
        #expect(state.cursor?.line == UInt64(state.displayTop + 2))
        try await eventually("title") {
            log.titles.contains("hello title")
        }
        session.close()
    }

    @Test func scrollingFetchesAndShowsScrollback() async throws {
        let host = makeHost(rows: 10)
        var output = ""
        for index in 1 ... 1000 {
            output += "line \(index)\r\n"
        }
        host.inject(output)
        let session = try connect(host)
        try await eventually("live") {
            screen(session).contains("line 1000")
        }
        let before = session.state
        #expect(before.endLine - before.firstLine == 1001)

        let top = session.scroll(by: -500)
        #expect(!session.state.follow)
        try await eventually("rows above") {
            screen(session).first == "line \(top - before.firstLine + 1)"
        }
        // Prefetch fills more than the viewport.
        try await eventually("prefetch") {
            session.withState { _, cache in
                cache.count
            } > 30
        }

        // New output does not move the anchored view.
        host.inject("line 1001\r\n")
        try await eventually("extent") {
            session.state.endLine == before.endLine + 1
        }
        #expect(session.state.displayTop == top)

        session.followLive()
        try await eventually("follow") {
            screen(session).contains("line 1001")
        }
        session.close()
    }

    @Test func scrollingToTheBottomFollowsAgain() async throws {
        let host = makeHost(rows: 10)
        var output = ""
        for index in 1 ... 100 {
            output += "row \(index)\r\n"
        }
        host.inject(output)
        let session = try connect(host)
        try await eventually("live") {
            screen(session).contains("row 100")
        }
        session.scroll(by: -20)
        #expect(!session.state.follow)
        session.scroll(by: 1000)
        #expect(session.state.follow)
        session.close()
    }

    @Test func textComesFromTheCacheOrTheHelper() async throws {
        let host = makeHost(rows: 5, columns: 20)
        host.inject("one two three four five six\r\nshort")
        let session = try connect(host, rows: 5, columns: 20)
        try await eventually("screen") {
            screen(session).contains("short")
        }
        let top = session.state.displayTop
        let cached = session.withState { _, cache in
            cache.text(from: (top, 0), to: (top + 2, 4))
        }
        #expect(cached == "one two three four five six\nshort")

        let box = Mutex<String?>(nil)
        session.text(from: (top, 0), to: (top + 2, 4)) { text in
            box.withLock {
                $0 = text
            }
        }
        try await eventually("helper text") {
            box.withLock {
                $0
            } != nil
        }
        #expect(box.withLock {
            $0
        }?.contains("short") == true)
        session.close()
    }

    /// A selection can reach past the cells of a cached row: a row from a
    /// narrower grid, or an empty row. The text stops at the row's end.
    @Test func textPastTheEndOfACachedRowIsEmpty() async throws {
        let host = makeHost(rows: 5, columns: 20)
        host.inject("short\r\nnext")
        let session = try connect(host, rows: 5, columns: 20)
        try await eventually("screen") {
            screen(session).contains("next")
        }
        let top = session.state.displayTop
        let width = session.withState { _, cache in
            cache[top]?.cells.count ?? 0
        }
        let past = session.withState { _, cache in
            cache.text(from: (top, width + 5), to: (top, width + 10))
        }
        #expect(past == "")
        let spanning = session.withState { _, cache in
            cache.text(from: (top, width + 5), to: (top + 1, 3))
        }
        #expect(spanning == "\nnext")
        session.close()
    }

    /// A selection to the last column (a triple-click) does not copy the
    /// empty cells after the text. A space that the program wrote stays.
    @Test func textDropsEmptyCellsAtTheEndOfTheSelection() async throws {
        let host = makeHost(rows: 5, columns: 20)
        host.inject("ls -la\r\nword  \r\nnext")
        let session = try connect(host, rows: 5, columns: 20)
        try await eventually("screen") {
            screen(session).contains("next")
        }
        let top = session.state.displayTop
        let texts = session.withState { _, cache in
            [
                cache.text(from: (top, 0), to: (top, 19)),
                cache.text(from: (top + 1, 0), to: (top + 1, 19)),
                cache.text(from: (top + 1, 0), to: (top + 1, 4)),
                cache.text(from: (top + 3, 0), to: (top + 3, 19))
            ]
        }
        #expect(texts == ["ls -la", "word  ", "word ", ""])
        session.close()
    }

    @Test func floodEndsWithTheLatestScreen() async throws {
        let host = makeHost(rows: 10)
        let session = try connect(host)
        try await eventually("attached") {
            session.state.connected
        }
        for chunk in 0 ..< 100 {
            var output = ""
            for index in 0 ..< 100 {
                output += "flood \(chunk * 100 + index)\r\n"
            }
            host.inject(output)
        }
        try await eventually("latest") {
            screen(session).contains("flood 9999")
        }
        session.close()
    }

    @Test func pasteReportsItsStatus() async throws {
        let host = makeHost()
        let session = try connect(host)
        try await eventually("attached") {
            session.state.connected
        }
        let result = Mutex<PasteResultMessage?>(nil)
        session.paste("echo hi") { value in
            result.withLock {
                $0 = value
            }
        }
        try await eventually("paste result") {
            result.withLock {
                $0
            } != nil
        }
        #expect(result.withLock {
            $0
        }?.status == .sent)
        session.close()
    }

    @Test func helperAdvertisesWhatItHandles() async throws {
        let host = makeHost()
        let session = try connect(host)
        try await eventually("attached") {
            session.state.connected
        }
        #expect(session.state.helperCapabilities.contains([.search, .reset]))
        session.close()
    }

    /// An older helper does not know Search. It answers a required message
    /// that it does not know with Error(unsupported), and the search must
    /// end with a reason instead of waiting forever.
    @Test func searchOnAnOlderHelperEndsWithAProblem() async throws {
        var fds: [Int32] = [0, 0]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0 else {
            throw POSIXError(.EIO)
        }
        let old = MessageChannel(readFD: fds[1], writeFD: fds[1])
        old.onMessage = { envelope in
            switch envelope.kind {
            case .hello:
                old.send(HelloReplyMessage(
                    version: SessionProtocol.version,
                    build: "old",
                    capabilities: [],
                    sessionID: "old"
                ), requestID: envelope.requestID)
            default:
                if envelope.flags.contains(.required) {
                    old.send(
                        ErrorMessage(code: .unsupported, failedKind: envelope.kind, message: "unsupported"),
                        requestID: envelope.requestID
                    )
                }
            }
        }
        old.start()
        let session = RemoteSession(socket: fds[0], clientName: "test", build: "test")
        session.start(size: WireGridSize(columns: 40, rows: 10), focused: true)
        try await eventually("attached") {
            session.state.connected
        }
        #expect(session.state.helperCapabilities.isEmpty)
        let result = Mutex<SearchResultMessage?>(nil)
        session.search("x", options: [], from: (0, 0)) { value in
            result.withLock {
                $0 = value
            }
        }
        try await eventually("search answer") {
            result.withLock {
                $0
            } != nil
        }
        #expect(result.withLock {
            $0
        }?.found == false)
        #expect(result.withLock {
            $0
        }?.problem.isEmpty == false)
        session.close()
        old.close()
    }

    /// A frame whose row does not decode still returns its credit: the
    /// helper holds the next frame until the ack comes.
    @Test func frameWithABadRowIsAcknowledged() async throws {
        let (helper, received, session) = try fakeHelper { _, _ in }
        try await eventually("attached") {
            session.state.connected
        }
        helper.send(FrameMessage(
            sequence: 7,
            snapshotSequence: 7,
            buffer: .normal,
            epoch: 1,
            firstLine: 0,
            endLine: 10,
            viewTop: 0,
            columns: 40,
            rows: 10,
            cursor: WireCursor(line: 0, column: 0, visible: true, blink: false, style: 0),
            changedRows: [WireRowRecord(line: 0, payload: [0xFF, 0xFF, 0xFF])]
        ))
        try await eventually("frame ack") {
            received.all.contains { envelope in
                envelope.kind == .frameAck && (try? envelope.decode(FrameAckMessage.self))?.sequence == 7
            }
        }
        session.close()
        helper.close()
    }

    /// An error reply to a row fetch frees its slot, so that later fetches
    /// go out.
    @Test func failedFetchFreesItsSlot() async throws {
        let (helper, received, session) = try fakeHelper { envelope, helper in
            guard envelope.kind == .fetchRows else {
                return
            }
            helper.send(
                ErrorMessage(code: .badRequest, failedKind: envelope.kind, message: "no"),
                requestID: envelope.requestID
            )
        }
        try await eventually("attached") {
            session.state.connected
        }
        let fetches = {
            received.all.filter {
                $0.kind == .fetchRows
            }.count
        }
        helper.send(FrameMessage(
            sequence: 1,
            snapshotSequence: 1,
            buffer: .normal,
            epoch: 1,
            firstLine: 0,
            endLine: 5000,
            viewTop: 4990,
            columns: 40,
            rows: 10,
            cursor: WireCursor(line: 4990, column: 0, visible: true, blink: false, style: 0)
        ))
        try await eventually("first fetches") {
            fetches() > 0
        }
        // Each scroll to a new place fetches a new chunk. Without a free
        // slot for each failed fetch, the fifth place gets no fetch.
        for top in stride(from: Int64(0), through: 4000, by: 1000) {
            // Let the error replies arrive.
            try await Task.sleep(nanoseconds: 100_000_000)
            let before = fetches()
            _ = session.scroll(toTop: top)
            try await eventually("fetch at \(top)") {
                fetches() > before
            }
        }
        session.close()
        helper.close()
    }

    @Test func oversizedImagesAreRefused() {
        #expect(ImageDataMessage(imageID: 1, width: 8192, height: 8192).hasAcceptableSize)
        #expect(!ImageDataMessage(imageID: 1, width: 65_535, height: 65_535).hasAcceptableSize)
        #expect(!ImageDataMessage(imageID: 1, width: 0, height: 10).hasAcceptableSize)
    }

    @Test func imagesArriveWithoutAsking() async throws {
        let host = makeHost(rows: 10, columns: 40)
        let session = try connect(host, rows: 10, columns: 40)
        try await eventually("attached") {
            session.state.connected
        }
        #expect(session.state.maximumBidiParagraphRows == 500)
        // A red Sixel image and a green Kitty image.
        let green = Data([0, 255, 0, 0, 255, 0, 0, 255, 0, 0, 255, 0]).base64EncodedString()
        host.inject("A\u{1b}Pq#0;2;100;0;0#0!20~-!20~\u{1b}\\\r\nB\u{1b}_Gi=3,f=24,s=2,v=2,a=T,c=2,r=1;\(green)\u{1b}\\")
        var sliceID: UInt64?
        try await eventually("slice") {
            sliceID = session.withState { state, cache in
                (state.firstLine ..< state.endLine).lazy.compactMap {
                    cache[$0]?.header.images.first?.imageID
                }.first
            }
            return sliceID != nil
        }
        let id = try #require(sliceID)
        try await eventually("sixel pixels") {
            session.image(id) != nil
        }
        #expect(session.image(id)?.width == 20)
        #expect(Array(session.image(id)?.rgba.prefix(4) ?? []) == [255, 0, 0, 255])

        let kitty = try #require(session.state.kitty)
        let kittyImage = try #require(kitty.images.first)
        #expect(kittyImage.kittyID == 3)
        try await eventually("kitty pixels") {
            session.image(kittyImage.imageID) != nil
        }
        #expect(session.image(kittyImage.imageID)?.rgba.count == 16)
        session.close()
    }

    @Test func mouseShiftCaptureReflectsPointerModeBit6() async throws {
        let host = makeHost()
        let session = try connect(host)
        defer { session.close() }
        try await eventually("attached") {
            session.state.connected
        }
        #expect(!session.state.mouseReporting)
        #expect(!session.state.mouseShiftCapture)

        host.inject("\u{1b}[?1000h\u{1b}[>1s")
        try await eventually("mouse reporting and shift capture enabled") {
            session.state.mouseReporting && session.state.mouseShiftCapture
        }

        host.inject("\u{1b}[>0s")
        try await eventually("shift capture disabled") {
            session.state.mouseReporting && !session.state.mouseShiftCapture
        }
    }

    /// Such a frame made the line arithmetic of the client overflow, which
    /// stopped the app.
    @Test(arguments: [(UInt64.max, UInt64.max), (UInt64(0), UInt64.max)])
    func frameWithHugeLineNumbersReportsErrorAcksFrameAndKeepsSessionConnected(first: UInt64, end: UInt64) async throws {
        let (helper, received, session) = try fakeHelper { _, _ in }
        defer {
            session.close()
            helper.close()
        }
        let log = EventLog()
        session.onEvent = {
            log.add($0)
        }
        try await eventually("attached") {
            session.state.connected
        }
        func frame(sequence: UInt64, first: UInt64, end: UInt64) -> FrameMessage {
            FrameMessage(
                sequence: sequence, snapshotSequence: sequence, buffer: .normal, epoch: 1,
                firstLine: first, endLine: end, viewTop: 0, columns: 40, rows: 10,
                cursor: WireCursor(line: 0, column: 0, visible: true, blink: false, style: 0)
            )
        }
        helper.send(frame(sequence: 1, first: first, end: end))
        try await eventually("bad frame error") {
            log.events.withLock { events in
                events.contains { event in
                    if case .error(let message) = event {
                        return message.failedKind == .frame
                    }
                    return false
                }
            }
        }
        try await eventually("bad frame acknowledged") {
            received.all.contains { envelope in
                envelope.kind == .frameAck
                    && (try? envelope.decode(FrameAckMessage.self).sequence) == 1
            }
        }
        #expect(session.state.connected)
        #expect(session.state.endLine == 0)

        helper.send(frame(sequence: 2, first: 0, end: 10))
        try await eventually("subsequent valid frame applied") {
            session.state.endLine == 10
        }
    }

    /// Connects a session to `host` through a proxy that can damage the
    /// frames of the helper.
    private func connectDamaged(_ host: SessionHost) throws -> FrameDamager {
        var hostSide: [Int32] = [0, 0]
        var clientSide: [Int32] = [0, 0]
        guard
            socketpair(AF_UNIX, SOCK_STREAM, 0, &hostSide) == 0,
            socketpair(AF_UNIX, SOCK_STREAM, 0, &clientSide) == 0 else {
            throw POSIXError(.EIO)
        }
        host.accept(socket: hostSide[1])
        return FrameDamager(hostSocket: hostSide[0], proxySocket: clientSide[1], clientSocket: clientSide[0])
    }

    /// The helper has two credits, and it does not send a row again that it
    /// believes the client has. Lost frames must not freeze the session or
    /// leave old rows on the screen.
    @Test(arguments: [1, 2])
    func damagedFramesAreRepaired(count: Int) async throws {
        let host = makeHost()
        let proxy = try connectDamaged(host)
        let session = proxy.session
        defer { proxy.close() }
        host.inject("one\r\n")
        try await eventually("first row") {
            screen(session).first == "one"
        }
        proxy.damage(count)
        host.inject("two\r\n")
        // No more output: only a repaint can bring the lost row.
        try await eventually("lost row") {
            Array(screen(session).prefix(2)) == ["one", "two"]
        }
        host.inject("three\r\n")
        try await eventually("next row") {
            Array(screen(session).prefix(3)) == ["one", "two", "three"]
        }
        #expect(session.state.connected)
    }

    @Test func damagedFrameKeepsTheScrollPosition() async throws {
        let host = makeHost()
        let proxy = try connectDamaged(host)
        let session = proxy.session
        defer { proxy.close() }
        host.inject((0 ..< 100).map {
            "row \($0)\r\n"
        }.joined())
        try await eventually("output") {
            session.state.endLine >= 100
        }
        #expect(session.scroll(toTop: 20) == 20)
        try await eventually("scrolled") {
            screen(session).first == "row 20"
        }
        let attaches = proxy.attachCount
        proxy.damage(1)
        host.inject("more\r\n")
        try await eventually("attached again") {
            proxy.attachCount > attaches
        }
        host.inject("again\r\n")
        try await eventually("frame after the repair") {
            session.state.endLine >= 102
        }
        #expect(session.state.displayTop == 20)
        #expect(screen(session).first == "row 20")
        try await eventually("helper viewport") {
            proxy.lastViewTop == 20
        }
    }

    @Test func damagedFrameDoesNotStartSuspendedFrames() async throws {
        let (helper, received, session) = try fakeHelper { envelope, helper in
            if envelope.kind == .hello {
                helper.send(HelloReplyMessage(
                    version: SessionProtocol.version, build: "fake",
                    capabilities: [.statusOnly, .metadata], sessionID: "fake"
                ))
            }
        }
        defer {
            session.close()
            helper.close()
        }
        try await eventually("capabilities") {
            session.state.helperCapabilities.contains(.statusOnly)
        }
        session.setFramesEnabled(false)
        try await eventually("frames suspended") {
            received.all.contains {
                $0.kind == .setFrameRate && (try? $0.decode(SetFrameRateMessage.self).maximumFramesPerSecond) == 0
            }
        }
        helper.send(FrameMessage(
            sequence: 1, snapshotSequence: 1, buffer: .normal, epoch: 1,
            firstLine: .max, endLine: .max, viewTop: 0, columns: 40, rows: 10,
            cursor: WireCursor(line: 0, column: 0, visible: true, blink: false, style: 0)
        ))
        func attaches() -> [AttachMessage] {
            received.all.filter {
                $0.kind == .attach
            }.compactMap {
                try? $0.decode(AttachMessage.self)
            }
        }
        try await eventually("attached again") {
            attaches().count == 2
        }
        #expect(attaches().map(\.maximumFramesPerSecond) == [120, 0])
    }

    @Test func framesThatStayDamagedCloseTheSession() async throws {
        let host = makeHost()
        let proxy = try connectDamaged(host)
        let session = proxy.session
        defer { proxy.close() }
        let log = EventLog()
        session.onEvent = {
            log.add($0)
        }
        host.inject("one\r\n")
        try await eventually("first row") {
            screen(session).first == "one"
        }
        proxy.damage(.max)
        host.inject("two\r\n")
        try await eventually("closed") {
            log.events.withLock { events in
                events.contains {
                    if case .closed = $0 {
                        return true
                    }
                    return false
                }
            }
        }
        #expect(!session.state.connected)
    }

    @Test func unreadableRowRepliesFreeTheirFetchSlots() async throws {
        let (helper, received, session) = try fakeHelper { envelope, helper in
            if envelope.kind == .fetchRows {
                helper.send(RowsMessage(
                    snapshotSequence: 1, buffer: .normal, epoch: 1, final: true,
                    records: [WireRowRecord(line: .max, payload: [])]
                ), requestID: envelope.requestID)
            }
        }
        defer {
            session.close()
            helper.close()
        }
        func fetches() -> Int {
            received.all.count {
                $0.kind == .fetchRows
            }
        }
        try await eventually("attached") {
            session.state.connected
        }
        helper.send(FrameMessage(
            sequence: 1, snapshotSequence: 1, buffer: .normal, epoch: 1,
            firstLine: 0, endLine: 5000, viewTop: 4990, columns: 40, rows: 10,
            cursor: WireCursor(line: 4990, column: 0, visible: true, blink: false, style: 0)
        ))
        try await eventually("first fetches") {
            fetches() > 0
        }
        // More places than fetch slots.
        for top in stride(from: Int64(0), through: 4000, by: 1000) {
            try await Task.sleep(nanoseconds: 100_000_000)
            let before = fetches()
            _ = session.scroll(toTop: top)
            try await eventually("fetch at \(top)") {
                fetches() > before
            }
        }
    }

    @Test func unreadableSearchAndPromptRepliesComplete() async throws {
        let (helper, _, session) = try fakeHelper { envelope, helper in
            if envelope.kind == .search {
                helper.send(SearchResultMessage(found: true, line: .max), requestID: envelope.requestID)
            } else if envelope.kind == .findPrompt {
                helper.send(PromptResultMessage(found: true, line: .max), requestID: envelope.requestID)
            }
        }
        defer {
            session.close()
            helper.close()
        }
        try await eventually("attached") {
            session.state.connected
        }
        let search = Mutex<SearchResultMessage??>(nil)
        let prompt = Mutex<Int64??>(nil)
        session.search("x", options: [], from: (0, 0)) { result in
            search.withLock {
                $0 = .some(result)
            }
        }
        session.findPrompt(from: 0, upward: true) { line in
            prompt.withLock {
                $0 = .some(line)
            }
        }
        try await eventually("search completed") {
            search.withLock {
                $0 != nil
            }
        }
        try await eventually("prompt completed") {
            prompt.withLock {
                $0 != nil
            }
        }
        let result = try #require(search.withLock {
            $0 ?? nil
        })
        #expect(!result.found && !result.problem.isEmpty)
        #expect(prompt.withLock {
            $0 ?? nil
        } == nil)
        #expect(session.state.connected)
    }

    @Test func badImageRowReportsErrorAcksFrameAndKeepsSessionConnected() async throws {
        let (helper, received, session) = try fakeHelper { _, _ in }
        defer {
            session.close()
            helper.close()
        }
        let log = EventLog()
        session.onEvent = {
            log.add($0)
        }
        try await eventually("attached") {
            session.state.connected
        }

        func encodeRow(_ text: String, images: [WireRowImage] = []) -> [UInt8] {
            var encoder = RowEncoder()
            encoder.begin(WireRowHeader(columns: 40, images: images))
            for byte in text.utf8 {
                encoder.append(.ascii(byte), style: .plain)
            }
            return encoder.finish()
        }

        let badRow = WireRowRecord(
            line: 0,
            version: 1,
            payload: encodeRow(
                "bad",
                images: [WireRowImage(imageID: 1, column: 0, width: 10, height: 10, sourceY: .nan, sourceHeight: 10)]
            )
        )
        helper.send(FrameMessage(
            sequence: 1,
            snapshotSequence: 1,
            buffer: .normal,
            epoch: 1,
            firstLine: 0,
            endLine: 10,
            viewTop: 0,
            columns: 40,
            rows: 10,
            cursor: WireCursor(line: 0, column: 0, visible: true, blink: false, style: 0),
            changedRows: [badRow]
        ))

        try await eventually("bad frame error") {
            log.events.withLock { events in
                events.contains { event in
                    if case .error(let message) = event {
                        return message.failedKind == .frame
                    }
                    return false
                }
            }
        }
        try await eventually("bad frame acknowledged") {
            received.all.contains { envelope in
                envelope.kind == .frameAck
                    && (try? envelope.decode(FrameAckMessage.self).sequence) == 1
            }
        }
        #expect(session.state.connected)

        let goodRow = WireRowRecord(line: 0, version: 2, payload: encodeRow("still alive"))
        helper.send(FrameMessage(
            sequence: 2,
            snapshotSequence: 2,
            buffer: .normal,
            epoch: 1,
            firstLine: 0,
            endLine: 10,
            viewTop: 0,
            columns: 40,
            rows: 10,
            cursor: WireCursor(line: 0, column: 0, visible: true, blink: false, style: 0),
            changedRows: [goodRow]
        ))

        try await eventually("subsequent valid frame applied") {
            screen(session).first == "still alive"
        }
        #expect(session.state.connected)
    }
}

struct ProgramStatusClientTests {
    @Test func programStatusEventsArriveWithoutFramesAndResume() async throws {
        let host = makeHost()
        var fds: [Int32] = [0, 0]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0 else {
            throw POSIXError(.EIO)
        }
        let session = RemoteSession(socket: fds[0], clientName: "status test", build: "test")
        let log = EventLog()
        session.onEvent = {
            log.add($0)
        }
        defer { session.close() }
        host.accept(socket: fds[1])
        session.start(size: WireGridSize(columns: 40, rows: 10), focused: false, framesEnabled: false)
        host.inject("background\u{1b}]7501;state=done\u{7}\u{1b}]0;hidden metadata\u{7}\u{1b}]1;hidden icon\u{7}\u{1b}]7;file://localhost/tmp/m15\u{7}")
        try await eventually("program status event") {
            log.events.withLock { events in events.contains { event in
                if case .programStatus(let snapshot) = event {
                    return snapshot.records.first?.state == .done
                }
                return false
            } }
        }
        try await eventually("metadata received while paused") {
            session.state.title == "hidden metadata" && session.state.iconTitle == "hidden icon" && session.state.directory == "file://localhost/tmp/m15"
        }
        #expect(session.state.title == "hidden metadata")
        #expect(session.state.iconTitle == "hidden icon")
        #expect(session.state.directory == "file://localhost/tmp/m15")
        #expect(session.state.lastFrameSequence == 0)
        session.setFramesEnabled(true)
        try await eventually("frames resumed") {
            session.state.lastFrameSequence > 0
        }
        #expect(screen(session).contains {
            $0.contains("background")
        })
    }
}

extension ProgramStatusClientTests {
    @Test(arguments: [SessionCapabilities(), [.statusOnly]])
    func initiallyHiddenClientKeepsMetadataFallbackForOlderHelpers(capabilities: SessionCapabilities) async throws {
        var fds: [Int32] = [0, 0]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0 else {
            throw POSIXError(.EIO)
        }
        let helper = MessageChannel(socket: fds[1])
        let rates = Mutex<[Int]>([])
        helper.onMessage = { envelope in
            if envelope.kind == .hello {
                helper.send(HelloReplyMessage(version: 1, build: "old", capabilities: capabilities, sessionID: "old"))
            } else if envelope.kind == .attach, let attach = try? envelope.decode(AttachMessage.self) {
                rates.withLock {
                    $0.append(attach.maximumFramesPerSecond)
                }
            } else if envelope.kind == .setFrameRate {
                Issue.record("metadata-incapable helper must use legacy attach fallback")
            }
        }
        helper.start()
        let session = RemoteSession(socket: fds[0], clientName: "test", build: "test")
        defer { session.close()
            helper.close()
        }
        session.start(size: .init(columns: 40, rows: 10), focused: false, framesEnabled: false)
        try await eventually("hidden initial attach falls back to one fps") {
            rates.withLock {
                $0.last == 1
            }
        }
        session.setFramesEnabled(true)
        try await eventually("visible original rate restored") {
            rates.withLock {
                $0.last == 120
            }
        }
    }
}
