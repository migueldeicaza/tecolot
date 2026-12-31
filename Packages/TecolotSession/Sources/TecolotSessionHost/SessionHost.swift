//
// SessionHost.swift
// TecolotSessionHost
//
// Owns one terminal session: the PTY, the child process and a headless
// SwiftTerm `Terminal`. Clients attach over message channels and receive
// frames that hold only the rows that changed in their viewport.
//
// Threads and locks:
// - The PTY delivery queue feeds the terminal under `terminal.terminalLock`.
//   Terminal delegate callbacks run there, with the lock held; they only
//   record state in `events` and signal the tick source.
// - The session queue (`queue`) owns all client state, the line table and
//   the numbering. It takes the terminal lock to read rows and to encode
//   input. Client channels deliver their messages on this queue.
// - Lock order: terminal lock, then the events lock.
//

import Foundation
import Synchronization
import SwiftTerm
import TecolotProcessInfo
import TecolotTransport
import TecolotWire
import TecolotSessionDirectory
#if canImport(Darwin)
    import Darwin
#elseif canImport(Glibc)
    import Glibc
#endif

/// State that terminal callbacks record for the session queue.
struct HostEvents {
    enum Edge {
        case bell
        case clipboardCopy([UInt8])
        case clipboardRead(UInt64, String)
        case exited(Int32?)
        case notification(NotificationMessage)
    }

    var latched: UInt64 = 0
    var title = ""
    var titleVersion: UInt64 = 0
    var iconTitle = ""
    var iconTitleVersion: UInt64 = 0
    var directory = ""
    var directoryVersion: UInt64 = 0
    /// The last progress report (OSC 9;4) and when it came. The continuous
    /// clock counts the time that the Mac sleeps.
    var progress: WireProgress?
    var progressVersion: UInt64 = 0
    var programStatusVersion: UInt64 = 0
    var progressTime = ContinuousClock.Instant.now
    /// When the recent notifications came, for the rate limit.
    var notificationTimes: [ContinuousClock.Instant] = []
    var colorsVersion: UInt64 = 0
    var paletteOverrides = Set<UInt8>()
    var cursorVisible = true
    var reverseVideo = false
    var reverseVideoProbe = false
    var edges: [Edge] = []
    var droppedBells = 0
    var nextClipboardRequest: UInt64 = 1
    var hasAttachedClients = false
    var cellSize: (width: Int, height: Int)?
    /// The size owner's device pixels per point.
    var scale: Double = 2
    var windowSize = (columns: 80, rows: 24, cellWidth: 0, cellHeight: 0)

    mutating func bumpLatched() {
        latched &+= 1
    }

    /// Records a notification that came at `now`, unless `limit` came in
    /// the `window` before it.
    mutating func admitNotification(at now: ContinuousClock.Instant, limit: Int, window: Duration) -> Bool {
        notificationTimes.removeAll {
            now - $0 >= window
        }
        guard notificationTimes.count < limit else {
            return false
        }
        notificationTimes.append(now)
        return true
    }
}

/// Points in the life of a keystroke, for latency measurements.
public enum SessionTraceEvent: Sendable {
    /// Input from a client went to the terminal.
    case input
    /// The terminal parsed one batch of output.
    case fed(ArraySlice<UInt8>)
    /// A frame left for a client. It shows the first `feed` parsed batches.
    case frameSent(sequence: UInt64, feed: UInt64)
    /// A client has a frame to get but no credit (frames await acks).
    case waitingForCredit
    /// A client has a frame to get but its frame-rate slot is not open.
    case waitingForSlot
    /// Bytes that the terminal wrote to the child (encoded keys, replies).
    case childInput(ArraySlice<UInt8>)
}

public final class SessionHost: @unchecked Sendable {
    private let programStatus = ProgramStatusTracker()
    /// Development only (tecolot-latency): set before `start()`. Called on
    /// the thread where the event happens.
    public var trace: (@Sendable (SessionTraceEvent) -> Void)?

    /// How long a progress report stays current, as in TerminalView.
    static let progressLifetime: Duration = .seconds(15)
    /// At most this many notifications in `notificationWindow`, so that a
    /// program that prints them in a loop does not flood the clients. The
    /// app has the same limit for each pane.
    static let notificationLimit = 5
    static let notificationWindow: Duration = .seconds(30)

    public let id: String
    public let build: String
    /// The launch without its replay text, which can be large.
    public let launch: SessionLaunch
    /// `launch.replay`, until it is fed to the terminal.
    let pendingReplay: Mutex<String?>
    public let queue: DispatchQueue
    let ptyQueue: DispatchQueue
    let rasterImages = RasterImageTable()
    private let kittyImages = KittyImageTable()

    public private(set) var terminal: Terminal!
    private(set) var process: LocalProcess!

    let events = Mutex(HostEvents())
    let feedSequence = Atomic<UInt64>(0)
    private let terminationRequested = Atomic<Bool>(false)

    /// True after a client or the owner asked the session to end.
    public var wasTerminationRequested: Bool {
        terminationRequested.load(ordering: .relaxed)
    }

    // Session queue state.
    private var clients: [ObjectIdentifier: SessionClient] = [:]
    private let lineTable = LineTable()
    private var lineEncoder = LineEncoder()
    private let links = LinkTable()
    private var normalNumbering = BufferNumbering()
    private var alternateNumbering = BufferNumbering()
    private var wasAlternate = false
    private var normalResizedDuringAlternate = false
    private var forceDiscontinuity = false
    private var sizeOwner: SessionClient?
    private var tickSource: DispatchSourceUserDataOr!
    private var frameTimer: DispatchSourceTimer?
    private var frameTimerDeadline: DispatchTime?
    private var animationTimer: DispatchSourceTimer?
    private var animationTimerDeadline: UInt64?
    private var infoTimer: DispatchSourceTimer?
    private var infoTimerDeadline: DispatchTime?
    private var lastSessionInfo: SessionInfoMessage?
    /// Stops foreground-process polls when the session is quiet and re-arms
    /// them on output or input. Session queue only.
    private var pollGate = ForegroundPollGate()
    private var seenInfoFeed: UInt64 = 0
    private var wasInfoReportingEnabled = false
    private var hadLiveInfoClient = false
    #if canImport(Darwin)
    private var jobSelector = ForegroundJobSelector()
    private var lastForegroundIdentity: (pid: Int32, startTime: UInt64)?
    private var lastLiveCandidates: [ProcessFacts] = []
    private var racedProbeRetries = 0
    #endif
    private var backgroundChildWatcher: ProcessExitWatcher?
    private var watchedBackgroundChildPID: Int32 = 0
    private var exitedBackgroundChildPIDs: Set<Int32> = []
    /// Fallback interval (seconds) when the shell is foreground with a
    /// background child (used only if OS exit watching is unavailable). Overridable by tests.
    var infoFallbackSeconds = 5
    private var pendingPastes: [UInt64: String] = [:]
    private var nextPasteToken: UInt64 = 1
    private var clipboardReaders: [UInt64: SessionClient] = [:]
    private var started = false
    private var notifiedTitleVersion: UInt64 = 0
    private var oscObservation: TerminalOscObservation?
    private var notifiedDirectoryVersion: UInt64 = 0
    /// The directory reports of the shell, for restoration.
    let directoryTracker: Mutex<PaneDirectoryTracker>
    let hostNames = HostNames.current()
    /// Verified OSC 7577 program resume state for this session.
    public let programResumeTracker = ProgramResumeTracker()
    private let pendingInitialResume: Mutex<ProgramResumeRecord?>
    private let pendingResumeHandoffPath: Mutex<String?>

    /// The exit status once the child process ended.
    public private(set) var exitStatus: Int32??

    /// Called on the session queue when the child process ended.
    public var onExit: ((Int32?) -> Void)?
    /// Called on the session queue when the last client detached.
    public var onIdle: (() -> Void)?
    /// Called on the session queue with the number of attached clients when it changes.
    public var onAttachmentChange: ((Int) -> Void)?
    /// Called on the session queue when the foreground process or the child state changes.
    public var onSessionInfo: ((SessionInfoMessage) -> Void)?
    /// Called on the session queue when the grid size changes.
    public var onGridChange: ((_ columns: Int, _ rows: Int) -> Void)?
    /// Called on the session queue when the title or directory changed.
    public var onMetadataChange: ((_ title: String, _ directory: String) -> Void)?
    /// Called on the session queue with a notification (OSC 9 or OSC 777)
    /// that came while no client was attached.
    public var onDetachedNotification: ((NotificationMessage) -> Void)?
    /// Called on the session queue when the effective OSC 7577 resume record changes.
    public var onResumeRecordChange: ((ProgramResumeRecord?) -> Void)?

    public init(id: String, launch: SessionLaunch, build: String = "dev") {
        self.id = id
        var stored = launch
        stored.replay = nil
        stored.initialResumeRecord = nil
        stored.resumeHandoffPath = nil
        stored.environment = ProgramResumeHandoff.stripReservedVariables(from: stored.environment)
        self.launch = stored
        pendingReplay = Mutex(launch.replay)
        pendingInitialResume = Mutex(launch.initialResumeRecord)
        pendingResumeHandoffPath = Mutex(launch.resumeHandoffPath)
        self.build = build
        directoryTracker = Mutex(PaneDirectoryTracker(launch: launch.workingDirectory))
        queue = DispatchQueue(label: "tecolot.session.\(id)", qos: .userInitiated)
        ptyQueue = DispatchQueue(label: "tecolot.session.\(id).pty", qos: .userInitiated)

        var options = TerminalOptions.default
        options.cols = max(2, launch.columns)
        options.rows = max(2, launch.rows)
        options.scrollback = max(0, launch.scrollback)
        options.termName = launch.termName
        options.cursorStyle = WireMapping.cursorStyle(launch.cursorStyle)
        options.featureReport = launch.featureReport
        options.enableRectangularAreaChecksum = launch.screenChecksumReports ?? false
        options.enableSixelReported = launch.reportSixel ?? false
        if let limit = launch.kittyGraphicsStorageLimit {
            // Only the host that runs the shell can select its trusted directory.
            let media = KittyGraphicsConfiguration.LocalMediaPolicy(rawValue: launch.kittyGraphicsLocalMedia ?? 0)
            options.kittyGraphics = KittyGraphicsConfiguration(
                storageLimitBytesPerScreen: limit,
                localMediaPolicy: media,
                trustedTemporaryDirectory: media.contains(.temporaryFiles) ? FileManager.default.temporaryDirectory : nil
            )
        }
        events.withLock {
            $0.windowSize = (options.cols, options.rows, launch.cellWidth, launch.cellHeight)
            if launch.cellWidth > 0 {
                $0.cellSize = (launch.cellWidth, launch.cellHeight)
            }
        }
        terminal = Terminal(delegate: self, options: options)
        process = LocalProcess(delegate: self, dispatchQueue: ptyQueue, directDelivery: false)
        // Notifications: SwiftTerm does not report OSC 9, so read both
        // forms here.
        // OSC 1337 CurrentDir and OSC 633 P;Cwd are directory reports.
        programStatus.initializeBuffer(terminal)
        programResumeTracker.setOnEffectiveRecordChanged { [weak self] record in
            guard let self else { return }
            self.queue.async { [weak self] in
                self?.onResumeRecordChange?(record)
            }
        }
        oscObservation = terminal.observeOscEvents(codes: [9, 777, 633, 1337, 133, 7501, 7577]) { [weak self] event in
            guard let self else {
                return
            }
            if event.code == 7577 {
                // OSC 7577 is evaluated strictly (MAC first, then time/ownership, then validation).
                // Unauthenticated events such as OSC 133 A MUST NOT clear OSC 7577 records.
                self.programResumeTracker.observe(payload: event.payload)
                return
            }
            if event.code == 133, event.payload.first == 65 {
                programStatus.dropTransient()
                programStatusDidChange()
                // Only drops an unconfirmed inherited child record when the shell has no children.
                programResumeTracker.noteShellReturnedToPrompt()
                return
            }
            if event.code == 7501 {
                // Reconcile under the feed lock so a delayed OSC observer cannot
                // replace a newer state with the records it read before the next feed.
                let accepted = terminal.terminalLock.withLock {
                    programStatus.observeReport(event.payload, records: terminal.programStatusRecords, touchReport: false)
                }
                if accepted {
                    programStatusDidChange()
                }
                return
            }
            if event.code == 633 || event.code == 1337 {
                // OSC 1337 also carries inline images of many megabytes: decode only directory reports.
                if PaneDirectory.isOtherReport(code: event.code, payload: event.payload) {
                    noteOtherDirectoryReport(code: event.code, payload: String(decoding: event.payload, as: UTF8.self))
                }
                return
            }
            guard let message = NotificationMessage(oscCode: event.code, payload: event.payload) else {
                return
            }
            let admitted = events.withLock { state in
                guard
                    state.admitNotification(
                        at: .now, limit: Self.notificationLimit,
                        window: Self.notificationWindow
                    )
                else {
                    return false
                }
                state.edges.append(.notification(message))
                return true
            }
            if admitted {
                signal()
            }
        }

        let source = DispatchSource.makeUserDataOrSource(queue: queue)
        source.setEventHandler { [weak self] in
            self?.tick()
        }
        tickSource = source
        source.activate()
    }

    public struct LaunchError: Error, CustomStringConvertible {
        public let description: String
    }

    /// Resolves `launch.executable` like execvp: a path with a slash must be
    /// executable; a bare name is searched in the launch PATH.
    static func resolveExecutable(_ launch: SessionLaunch) -> String? {
        let executable = launch.executable
        if executable.contains("/") {
            return access(executable, X_OK) == 0 ? executable : nil
        }
        let path =
            launch.environment.first {
                $0.hasPrefix("PATH=")
            }.map {
                String($0.dropFirst(5))
            }
            ?? "/usr/bin:/bin:/usr/sbin:/sbin"
        for directory in path.split(separator: ":") where !directory.isEmpty {
            let candidate = "\(directory)/\(executable)"
            if access(candidate, X_OK) == 0 {
                return candidate
            }
        }
        return nil
    }

    /// Starts the child process.
    public func start() throws {
        guard Self.resolveExecutable(launch) != nil else {
            throw LaunchError(description: "cannot run \(launch.executable)")
        }
        let theme = launch.theme
        terminal.terminalLock.withLock {
            if let theme {
                applyThemeLocked(theme)
            }
            if launch.cellWidth > 0 {
                terminal.updatePixelGeometry(cellWidth: launch.cellWidth, cellHeight: launch.cellHeight)
            }
        }
        feedReplayIfNeeded()
        // Final spawn-time environment hygiene: strip any OSC7577_TOKEN / TECOLOT_RESUME_*
        // and inject a fresh in-memory per-PTY token without mutating self.launch.
        var spawnEnvironment = ProgramResumeHandoff.stripReservedVariables(from: launch.environment)
        let resumeEnabled = launch.enableProgramResume ?? true
        let allowRoot = launch.allowRootProgramResume ?? false
        let rootBlocked = ProgramResumeHandoff.isRunningAsRootOrElevated() && !allowRoot
        let currentUser = ProgramResumeHandoff.currentUser()
        if resumeEnabled && !rootBlocked {
            let token = ProgramResumeToken.generate()
            programResumeTracker.arm(
                token: token,
                shellPID: 0,
                uid: currentUser.uid,
                username: currentUser.username,
                enabled: true,
                allowRoot: allowRoot
            )
            spawnEnvironment.append("\(ProgramResumeHandoff.tokenVariable)=\(token)")
        } else {
            programResumeTracker.arm(
                token: nil,
                shellPID: 0,
                uid: currentUser.uid,
                username: currentUser.username,
                enabled: false,
                allowRoot: allowRoot
            )
        }
        if let handoffPath = pendingResumeHandoffPath.withLock({ value in defer { value = nil }; return value }) {
            spawnEnvironment.append("\(ProgramResumeHandoff.fileVariable)=\(handoffPath)")
        }
        let result = process.startProcessChecked(
            executable: launch.executable, args: launch.arguments,
            environment: spawnEnvironment, execName: launch.argv0,
            currentDirectory: launch.workingDirectory
        )
        if case .failure(let error) = result {
            throw error
        }
        let spawnedPID = process.shellPid
        programResumeTracker.setShellPID(spawnedPID)
        if let inherited = pendingInitialResume.withLock({ value in defer { value = nil }; return value }) {
            programResumeTracker.seedInheritedRecord(inherited, ownerPID: spawnedPID)
        }
        queue.async {
            self.started = true
            self.pollGate.noteActivity()
            self.pollGate.requestImmediateProbe()
            self.updateInfoTimer()
        }
    }

    /// Sends a signal to the child process. A second call after the child
    /// ignored the first one escalates to SIGKILL.
    public func terminate(signal: Int32 = SIGHUP) {
        terminationRequested.store(true, ordering: .relaxed)
        programResumeTracker.clearAll()
        let pid = process.shellPid
        guard pid > 0, process.running else {
            return
        }
        kill(pid, signal)
        queue.asyncAfter(deadline: .now() + 3) { [weak self] in
            guard let self, process.running else {
                return
            }
            kill(pid, SIGKILL)
        }
    }

    /// Wakes the tick handler. Safe from any thread.
    func signal() {
        tickSource.or(data: 1)
    }

    // MARK: - Clients

    /// Takes ownership of a connected socket and serves one client on it.
    public func accept(socket fd: Int32) {
        accept(channel: MessageChannel(socket: fd, queue: queue))
    }

    /// Serves one client on `channel`. The channel must use `queue`.
    public func accept(channel: MessageChannel) {
        precondition(channel.queue === queue, "client channels must use the session queue")
        let client = SessionClient(channel: channel)
        channel.onMessage = { [weak self, weak client] envelope in
            guard let self, let client else {
                return
            }
            handle(envelope, from: client)
        }
        channel.onDrained = { [weak self, weak client] in
            guard let self, let client else {
                return
            }
            pumpBulk(client)
        }
        channel.onClose = { [weak self, weak client] _ in
            guard let self, let client else {
                return
            }
            remove(client)
        }
        queue.async {
            self.clients[ObjectIdentifier(client)] = client
            channel.start()
        }
    }

    private func remove(_ client: SessionClient) {
        dispatchPrecondition(condition: .onQueue(queue))
        clients[ObjectIdentifier(client)] = nil
        if client.attached {
            client.attached = false
            attachmentChanged()
        }
    }

    private var attachedClients: [SessionClient] {
        clients.values.filter(\.attached)
    }

    private func attachmentChanged() {
        let attached = attachedClients
        events.withLock {
            $0.hasAttachedClients = !attached.isEmpty
        }
        if let owner = sizeOwner, !owner.attached {
            sizeOwner = nil
        }
        if
            sizeOwner == nil, let next = attached.first(where: {
                !$0.viewer
            }) {
            sizeOwner = next
            applySize(next.size)
        }
        updateFocus()
        updateInfoTimer()
        onAttachmentChange?(attached.count)
        if attached.isEmpty {
            onIdle?()
        }
    }

    // MARK: - Messages

    private func handle(_ envelope: Envelope, from client: SessionClient) {
        dispatchPrecondition(condition: .onQueue(queue))
        do {
            switch envelope.kind {
            case .hello:
                try handleHello(envelope.decode(HelloMessage.self), from: client, requestID: envelope.requestID)
                return
            case .ping:
                let ping = try envelope.decode(PingMessage.self)
                client.channel.send(PongMessage(nonce: ping.nonce), requestID: envelope.requestID)
                return
            default:
                break
            }
            guard client.negotiatedVersion != nil else {
                fail(client, .badRequest, envelope, "hello required")
                return
            }
            switch envelope.kind {
            case .attach:
                handleAttach(try envelope.decode(AttachMessage.self), from: client)
            case .detach:
                if client.attached {
                    client.attached = false
                    attachmentChanged()
                }
            case .resize:
                handleResize(try envelope.decode(ResizeMessage.self), from: client)
            case .setViewport:
                handleViewport(try envelope.decode(SetViewportMessage.self), from: client)
            case .frameAck:
                handleAck(try envelope.decode(FrameAckMessage.self), from: client)
            case .fetchRows:
                handleFetch(
                    try envelope.decode(FetchRowsMessage.self), from: client,
                    requestID: envelope.requestID
                )
            case .key:
                handleKey(try envelope.decode(KeyMessage.self), from: client)
            case .text:
                let text = try envelope.decode(TextMessage.self).text
                noteInput(from: client)
                terminal.terminalLock.withLock {
                    _ = terminal.sendHostText(text)
                }
                trace?(.input)
            case .input:
                let bytes = try envelope.decode(InputMessage.self).bytes
                noteInput(from: client)
                terminal.terminalLock.withLock {
                    terminal.sendUserInput(bytes[...])
                }
                trace?(.input)
            case .mouse:
                handleMouse(try envelope.decode(MouseMessage.self), from: client)
            case .paste:
                handlePaste(
                    try envelope.decode(PasteMessage.self), from: client,
                    requestID: envelope.requestID
                )
            case .pasteApprove:
                let approval = try envelope.decode(PasteApproveMessage.self)
                if let text = pendingPastes.removeValue(forKey: approval.token), approval.approved {
                    noteInput(from: client)
                    terminal.terminalLock.withLock {
                        _ = terminal.sendHostTextPaste(text, allowUnsafe: true)
                    }
                }
            case .focus:
                client.focused = try envelope.decode(FocusMessage.self).focused
                updateFocus()
            case .getText:
                handleGetText(
                    try envelope.decode(GetTextMessage.self), from: client,
                    requestID: envelope.requestID
                )
            case .clipboardReply:
                handleClipboardReply(try envelope.decode(ClipboardReplyMessage.self))
            case .setFrameRate:
                let rate = try envelope.decode(SetFrameRateMessage.self).maximumFramesPerSecond
                if rate == 0, client.maximumFramesPerSecond != 0 {
                    client.seenActivityFeed = feedSequence.load(ordering: .acquiring)
                }
                client.maximumFramesPerSecond = max(0, min(rate, 240))
                client.needsFrame = true
                signal()
            case .setInfoReports:
                let mode = try envelope.decode(SetInfoReportsMessage.self).mode
                let wasOff = client.infoMode == .off
                client.infoMode = mode
                // The timer sends nothing new while the information is the same.
                if wasOff, mode != .off, client.attached, let lastSessionInfo {
                    client.channel.send(lastSessionInfo)
                }
                updateInfoTimer()
            case .clearProgramStatus:
                programStatus.clearSeen(try envelope.decode(ClearProgramStatusMessage.self).records)
                programStatusDidChange()
            case .setProgramResume:
                let request = try envelope.decode(SetProgramResumeMessage.self)
                programResumeTracker.setEnabled(request.enabled, allowRoot: request.allowRoot)
                if request.clearRecords {
                    programResumeTracker.clearAll()
                }
            case .getProgramResume:
                _ = try envelope.decode(GetProgramResumeMessage.self)
                let snapshot = programResumeTracker.snapshot()
                let encoder = JSONEncoder()
                encoder.dateEncodingStrategy = .iso8601
                let data = (try? encoder.encode(snapshot)) ?? Data()
                client.channel.send(
                    ProgramResumeInfoMessage(json: Array(data)),
                    requestID: envelope.requestID
                )
            case .setTheme:
                handleTheme(try envelope.decode(SetThemeMessage.self))
            case .setScreenChecksumReports:
                let setting = try envelope.decode(SetScreenChecksumReportsMessage.self)
                terminal.terminalLock.withLock {
                    terminal.enableRectangularAreaChecksum = setting.enabled
                }
            case .terminate:
                terminate(signal: try envelope.decode(TerminateMessage.self).signal)
            case .reset:
                handleReset(try envelope.decode(ResetMessage.self).action)
            case .search:
                handleSearch(
                    try envelope.decode(SearchMessage.self), from: client,
                    requestID: envelope.requestID
                )
            case .findPrompt:
                handleFindPrompt(
                    try envelope.decode(FindPromptMessage.self), from: client,
                    requestID: envelope.requestID
                )
            case .fetchImage:
                handleFetchImage(
                    try envelope.decode(FetchImageMessage.self), from: client,
                    requestID: envelope.requestID
                )
            default:
                if envelope.flags.contains(.required) {
                    fail(client, .unsupported, envelope, "unsupported message")
                }
            }
        } catch {
            fail(client, .badRequest, envelope, "\(error)")
        }
    }

    private func fail(_ client: SessionClient, _ code: SessionErrorCode, _ envelope: Envelope, _ message: String) {
        client.channel.send(
            ErrorMessage(code: code, failedKind: envelope.kind, message: message),
            requestID: envelope.requestID
        )
    }

    private func handleHello(_ hello: HelloMessage, from client: SessionClient, requestID: UInt64?) {
        let version = min(hello.maximumVersion, SessionProtocol.version)
        guard version >= hello.minimumVersion, version >= SessionProtocol.minimumVersion else {
            client.channel.send(
                ErrorMessage(
                    code: .versionMismatch, failedKind: .hello,
                    message: "helper speaks \(SessionProtocol.minimumVersion)...\(SessionProtocol.version)"
                ),
                requestID: requestID
            )
            client.channel.closeWhenDrained()
            return
        }
        client.negotiatedVersion = version
        client.capabilities = hello.capabilities
        client.clientInstance = hello.clientInstance
        if !hello.clientInstance.isEmpty {
            let older = attachedClients.filter {
                $0 !== client && $0.clientInstance == hello.clientInstance
            }
            for previous in older {
                remove(previous)
                previous.channel.close()
            }
        }
        client.retainMargin = max(0, min(hello.retainMargin, 4096))
        client.channel.send(
            HelloReplyMessage(
                version: version, build: build, capabilities: .helper,
                sessionID: id
            ), requestID: requestID
        )
    }

    private func handleAttach(_ attach: AttachMessage, from client: SessionClient) {
        client.size = attach.size
        client.scale = attach.scale
        client.maximumFramesPerSecond = max(0, min(attach.maximumFramesPerSecond, 240))
        client.viewer = attach.viewer
        client.focused = attach.focused
        client.follow = true
        client.attached = true
        client.needsFrame = true
        client.credits = SessionClient.maximumCredits
        client.inFlight.removeAll()
        client.rowVersions.removeAll()
        client.rowsEpoch = .max
        client.sentLinks.removeAll()
        client.lastCursor = nil
        client.lastModes = nil
        client.lastGeometry = nil
        client.seenTitle = 0
        client.seenIconTitle = 0
        client.seenDirectory = 0
        client.seenColors = 0
        client.seenProgress = 0
        client.seenProgramStatus = .max
        client.seenActivityFeed = feedSequence.load(ordering: .acquiring)
        client.lastStatusKey = nil
        client.seenReverse = nil
        client.lastKitty = nil
        client.sentParagraphRows = nil
        if !attach.viewer {
            // The newest interactive client takes the size.
            sizeOwner = client
            client.lastInput = .now()
        }
        attachmentChanged()
        // The timer sends nothing new while the information is the same.
        if client.infoMode != .off, let lastSessionInfo {
            client.channel.send(lastSessionInfo)
        }
        if sizeOwner === client {
            applySize(client.size)
        }
        // Replay the exit status for late clients.
        if let status = exitStatus {
            client.channel.send(ProcessExitedMessage(exitCode: status))
        }
        signal()
    }

    private func handleResize(_ resize: ResizeMessage, from client: SessionClient) {
        client.size = resize.size
        if resize.scale > 0 {
            client.scale = resize.scale
        }
        if sizeOwner === client {
            applySize(resize.size)
        }
        client.needsFrame = true
        signal()
    }

    private func handleViewport(_ message: SetViewportMessage, from client: SessionClient) {
        client.follow = message.follow
        client.anchor = Int64(clamping: message.top)
        if !message.known.isEmpty && message.buffer == client.rowsBuffer {
            for known in message.known {
                client.rowVersions[Int64(clamping: known.line)] = known.version
            }
        }
        client.needsFrame = true
        signal()
    }

    private func handleAck(_ ack: FrameAckMessage, from client: SessionClient) {
        if
            let index = client.inFlight.firstIndex(where: {
                $0.sequence == ack.sequence
            }) {
            client.inFlight.removeSubrange(0...index)
        }
        client.credits = SessionClient.maximumCredits - client.inFlight.count
        signal()
    }

    /// Records input from `client`: it gets an input boost and, unless it is
    /// a viewer, becomes the size owner when the current owner is quiet.
    private func noteInput(from client: SessionClient) {
        let now = DispatchTime.now()
        client.boostUntil = now + .milliseconds(100)
        client.lastInput = now
        notePollActivity()
        guard !client.viewer, sizeOwner !== client else {
            return
        }
        let ownerQuiet = sizeOwner.map {
            now.uptimeNanoseconds - $0.lastInput.uptimeNanoseconds > 250_000_000
        } ?? true
        if ownerQuiet {
            sizeOwner = client
            applySize(client.size)
        }
    }

    private func handleKey(_ key: KeyMessage, from client: SessionClient) {
        noteInput(from: client)
        terminal.terminalLock.withLock {
            // The client's bytes are right while the terminal has the modes
            // that the client used; else the key gets the modes of now.
            if let bytes = key.bytes, key.bytesApply(to: terminal.hostInputModes) {
                terminal.sendUserInput(bytes[...])
                return
            }
            let result = terminal.sendHostKey(
                key: key.key, code: key.code, modifiers: key.modifiers,
                eventType: key.eventType, text: key.text,
                shiftedKey: key.shiftedKey, baseLayoutKey: key.baseLayoutKey,
                composing: key.composing,
                backspaceSendsControlH: key.backspaceSendsControlH
            )
            if result == 0, let text = key.text, !text.isEmpty, key.eventType != 3 {
                _ = terminal.sendHostText(text)
            }
        }
    }

    private func handleMouse(_ mouse: MouseMessage, from client: SessionClient) {
        guard
            let action = TerminalMouseAction(rawValue: UInt32(mouse.action)),
            let button = TerminalMouseButton(rawValue: UInt32(mouse.button))
        else {
            return
        }
        if action != .move {
            noteInput(from: client)
        }
        terminal.terminalLock.withLock {
            _ = terminal.sendHostMouse(
                action: action, button: button, modifiers: UInt32(mouse.modifiers),
                col: mouse.column, row: mouse.row,
                pixelX: mouse.pixelX, pixelY: mouse.pixelY
            )
        }
    }

    private func handlePaste(_ paste: PasteMessage, from client: SessionClient, requestID: UInt64?) {
        noteInput(from: client)
        let sent = terminal.terminalLock.withLock {
            terminal.sendHostTextPaste(paste.text, allowUnsafe: paste.allowUnsafe)
        }
        if sent {
            client.channel.send(PasteResultMessage(status: .sent), requestID: requestID)
        } else {
            let token = nextPasteToken
            nextPasteToken &+= 1
            pendingPastes[token] = paste.text
            if pendingPastes.count > 8, let oldest = pendingPastes.keys.min() {
                pendingPastes[oldest] = nil
            }
            client.channel.send(PasteResultMessage(status: .needsApproval, token: token), requestID: requestID)
        }
    }

    private func updateFocus() {
        let focused = attachedClients.contains {
            $0.focused
        }
        terminal.terminalLock.withLock {
            terminal.setTerminalFocus(focused)
        }
    }

    private func handleTheme(_ theme: SetThemeMessage) {
        let sessionTheme = SessionTheme(
            palette: theme.palette.prefix(16).map(WireRGBCodable.init),
            foreground: WireRGBCodable(theme.foreground),
            background: WireRGBCodable(theme.background),
            cursor: theme.cursor.map(WireRGBCodable.init)
        )
        terminal.terminalLock.withLock {
            applyThemeLocked(sessionTheme)
        }
        signal()
    }

    private func applyThemeLocked(_ theme: SessionTheme) {
        if theme.palette.count == 16 {
            terminal.installPalette(colors: theme.palette.map {
                WireMapping.color($0.wire)
            })
        }
        terminal.foregroundColor = WireMapping.color(theme.foreground.wire)
        terminal.backgroundColor = WireMapping.color(theme.background.wire)
        terminal.cursorColor = theme.cursor.map {
            WireMapping.color($0.wire)
        }
        events.withLock {
            $0.colorsVersion &+= 1
            $0.bumpLatched()
        }
    }

    private func handleClipboardReply(_ reply: ClipboardReplyMessage) {
        guard clipboardReaders.removeValue(forKey: reply.request) != nil else {
            return
        }
        let selection = pendingClipboardSelections.removeValue(forKey: reply.request) ?? "c"
        terminal.terminalLock.withLock {
            terminal.completeClipboardRead(selection: selection, content: reply.allowed ? reply.data : [])
        }
    }

    private var pendingClipboardSelections: [UInt64: String] = [:]

    private var searchIndex = SearchIndex()

    /// Searches the whole buffer. The index is rebuilt only after new output,
    /// in chunks so that the parser is never held up for long.
    private func handleSearch(_ request: SearchMessage, from client: SessionClient, requestID: UInt64?) {
        let feed = feedSequence.load(ordering: .acquiring)
        let (live, needsBuild) = terminal.terminalLock.withLock { () -> (LiveState, Bool) in
            let live = updateNumberingLocked()
            let stale =
                searchIndex.feed != feed || searchIndex.epoch != live.epoch || searchIndex.buffer != live.buffer
                    || searchIndex.columns != live.columns
            return (live, stale)
        }
        guard request.buffer == live.buffer else {
            client.channel.send(SearchResultMessage(found: false), requestID: requestID)
            return
        }
        if needsBuild {
            searchIndex.reset(feed: feed, epoch: live.epoch, buffer: live.buffer, columns: live.columns)
            var ring = 0
            while true {
                let done = terminal.terminalLock.withLock { () -> Bool in
                    let current = updateNumberingLocked()
                    let end = min(current.lineCount, ring + 2000)
                    guard ring < end else {
                        return true
                    }
                    searchIndex.append(terminal: terminal, ringIndices: ring..<end) { index in
                        current.numbering.line(ringIndex: index, trimmed: current.trimmed)
                    }
                    ring = end
                    return false
                }
                if done {
                    break
                }
            }
            searchIndex.finish()
        }
        client.channel.send(searchIndex.search(request), requestID: requestID)
    }

    /// Finds the nearest prompt row (OSC 133) above or below a line. The scan
    /// takes the lock for one chunk of rows at a time and follows absolute
    /// line numbers, so output between chunks does not lose its place.
    private func handleFindPrompt(_ request: FindPromptMessage, from client: SessionClient, requestID: UInt64?) {
        let chunk = 4096
        var line = Int64(clamping: request.line)
        var epoch: UInt64?
        var found: Int64?
        var done = false
        while !done {
            terminal.terminalLock.withLock {
                let live = updateNumberingLocked()
                guard !live.alternate, live.buffer == request.buffer, epoch == nil || epoch == live.epoch else {
                    done = true
                    return
                }
                epoch = live.epoch
                let ring = live.numbering.ringIndex(line: line, trimmed: live.trimmed)
                let start = Int(clamping: request.upward ? ring - 1 : max(ring + 1, 0))
                let rows =
                    request.upward
                        ? Array(stride(from: min(start, live.lineCount - 1), through: max(0, start - chunk + 1), by: -1))
                        : Array(start..<max(start, min(live.lineCount, start + chunk)))
                guard let last = rows.last else {
                    done = true
                    return
                }
                if
                    let row = rows.first(where: {
                        terminal.semanticRowKind(at: $0) == .initial
                    }) {
                    found = live.numbering.line(ringIndex: row, trimmed: live.trimmed)
                    done = true
                    return
                }
                line = live.numbering.line(ringIndex: last, trimmed: live.trimmed)
                done = request.upward ? last == 0 : last == live.lineCount - 1
            }
        }
        client.channel.send(
            PromptResultMessage(found: found != nil, line: UInt64(max(0, found ?? 0))),
            requestID: requestID
        )
    }

    private func handleReset(_ action: ResetAction) {
        terminal.terminalLock.withLock {
            switch action {
            case .soft:
                terminal.softReset()
            case .hard:
                terminal.resetToInitialState()
            case .clearScrollback:
                terminal.clearScrollback()
            case .clearToStart:
                terminal.feed(buffer: Array("\u{1b}[H\u{1b}[2J".utf8)[...])
                terminal.clearScrollback()
            }
            // The scrollback changed under the line numbers.
            forceDiscontinuity = true
        }
        for client in attachedClients {
            client.needsFrame = true
        }
        signal()
    }

    // MARK: - Size

    /// Applies the size owner's grid. Column changes reflow the scrollback,
    /// so they start a new epoch.
    private func applySize(_ size: WireGridSize) {
        let columns = max(2, min(size.columns, 4096))
        let rows = max(2, min(size.rows, 2048))
        var changed = false
        terminal.terminalLock.withLock {
            if terminal.cols != columns || terminal.rows != rows {
                if terminal.cols != columns {
                    forceDiscontinuity = true
                    if terminal.isCurrentBufferAlternate {
                        normalResizedDuringAlternate = true
                    }
                }
                terminal.resize(cols: columns, rows: rows)
                changed = true
            }
            if size.cellWidth > 0 && size.cellHeight > 0 {
                terminal.updatePixelGeometry(cellWidth: size.cellWidth, cellHeight: size.cellHeight)
            }
        }
        let scale = sizeOwner?.scale ?? 0
        var cellSizeChanged = false
        events.withLock {
            let previousCellSize = $0.cellSize
            $0.windowSize = (columns, rows, size.cellWidth, size.cellHeight)
            if size.cellWidth > 0 {
                if size.cellHeight > 0 {
                    cellSizeChanged =
                        previousCellSize?.width != size.cellWidth ||
                        previousCellSize?.height != size.cellHeight
                }
                $0.cellSize = (size.cellWidth, size.cellHeight)
            }
            if scale > 0 {
                $0.scale = Double(scale) / 100
            }
        }
        if changed || cellSizeChanged {
            var window = makeWindowSize()
            process.updateWindowSize(&window)
            for client in attachedClients {
                client.needsFrame = true
            }
            signal()
            if changed {
                onGridChange?(columns, rows)
            }
        }
    }

    private func makeWindowSize() -> winsize {
        let size = events.withLock {
            $0.windowSize
        }
        return winsize(
            ws_row: UInt16(clamping: size.rows), ws_col: UInt16(clamping: size.columns),
            ws_xpixel: UInt16(clamping: size.columns * size.cellWidth),
            ws_ypixel: UInt16(clamping: size.rows * size.cellHeight)
        )
    }

    // MARK: - Frames

    private struct LiveState {
        var alternate: Bool
        var buffer: WireBuffer
        var columns: Int
        var rows: Int
        var scrollbackRows: Int
        var lineCount: Int
        var trimmed: Int
        var epoch: UInt64
        var numbering: BufferNumbering
    }

    private func tick() {
        dispatchPrecondition(condition: .onQueue(queue))
        drainEdges()
        let statusVersion = events.withLock {
            $0.programStatusVersion
        }
        let activityFeed = feedSequence.load(ordering: .acquiring)
        if activityFeed != seenInfoFeed {
            seenInfoFeed = activityFeed
            notePollActivity()
        }
        let activityNow = DispatchTime.now()
        var currentStatus: ProgramStatusMessage?
        for client in attachedClients where client.capabilities.contains(.programStatus) {
            let changed = client.seenProgramStatus != statusVersion
            let output = client.maximumFramesPerSecond == 0 && client.seenActivityFeed != activityFeed
            guard changed || output else {
                continue
            }
            let status = currentStatus ?? programStatus.snapshot
            currentStatus = status
            let key = ProgramStatusDeliveryKey(status)
            if client.lastStatusKey == key && activityNow < client.nextActivityAt {
                armFrameTimer(client.nextActivityAt)
                continue
            }
            client.seenProgramStatus = statusVersion
            client.seenActivityFeed = activityFeed
            client.nextActivityAt = activityNow + .milliseconds(250)
            client.lastStatusKey = key
            var snapshot = status
            snapshot.outputSerial = activityFeed
            client.channel.send(snapshot)
        }
        let metadata = events.withLock {
            ($0.title, $0.titleVersion, $0.iconTitle, $0.iconTitleVersion, $0.directory, $0.directoryVersion)
        }
        for client in attachedClients where client.capabilities.contains(.metadata) {
            guard client.seenTitle != metadata.1 || client.seenIconTitle != metadata.3 || client.seenDirectory != metadata.5 else {
                continue
            }
            client.channel.send(MetadataMessage(title: metadata.0, iconTitle: metadata.2, directory: metadata.4))
            client.seenTitle = metadata.1
            client.seenIconTitle = metadata.3
            client.seenDirectory = metadata.5
        }
        notifyMetadataIfNeeded()
        if
            events.withLock({
                $0.reverseVideoProbe
            }) {
            probeReverseVideo()
        }

        let now = DispatchTime.now()
        let feed = feedSequence.load(ordering: .acquiring)
        let latched = events.withLock {
            $0.latched
        }
        var candidates: [SessionClient] = []
        var earliest: DispatchTime?
        for client in attachedClients where client.maximumFramesPerSecond > 0 {
            let pending = client.needsFrame || client.seenFeed != feed || client.seenLatched != latched
            guard pending else {
                continue
            }
            guard client.credits > 0, client.bytesInFlight < SessionClient.byteBudget else {
                trace?(.waitingForCredit)
                continue
            }
            if now < client.nextFrameAt && now >= client.boostUntil {
                trace?(.waitingForSlot)
                earliest = min(earliest ?? client.nextFrameAt, client.nextFrameAt)
                continue
            }
            candidates.append(client)
        }
        if let earliest {
            armFrameTimer(earliest)
        }
        guard !candidates.isEmpty else {
            return
        }

        var outgoing: [(SessionClient, FrameMessage, DefineLinksMessage?)] = []
        var animationDeadline: UInt64?
        terminal.terminalLock.withLock {
            guard !terminal.synchronizedOutputActive else {
                return
            }
            let live = updateNumberingLocked()
            let snapshot = events.withLock {
                $0
            }
            // Kitty animations advance on SwiftTerm's own timer, which does not
            // tell the helper. Advance them here and come back at the next
            // frame's deadline.
            animationDeadline = terminal.kittyGraphicsAdvanceAnimations(
                monotonicNanoseconds: DispatchTime.now().uptimeNanoseconds
            )
            let kitty = terminal.kittyGraphicsRenderSnapshot()
            for client in candidates {
                client.seenFeed = feed
                client.seenLatched = latched
                if let frame = buildFrameLocked(for: client, live: live, events: snapshot, kitty: kitty) {
                    outgoing.append(frame)
                }
                client.needsFrame = false
            }
        }
        if let animationDeadline {
            armAnimationTimer(animationDeadline)
        }

        for (client, frame, linkDefinitions) in outgoing {
            if let linkDefinitions {
                client.channel.send(linkDefinitions)
            }
            let bytes = EnvelopeCodec.encode(frame)
            client.channel.sendEncoded(bytes)
            client.inFlight.append((frame.sequence, bytes.count))
            client.credits -= 1
            client.nextFrameAt = now + .nanoseconds(1_000_000_000 / client.maximumFramesPerSecond)
            client.channel.flushPending()
            trace?(.frameSent(sequence: frame.sequence, feed: feed))
        }
        // Housekeeping after the frames left, so that it does not delay them.
        lineTable.trim()
        kittyImages.prune(keeping: Set(attachedClients.flatMap {
            $0.lastKitty?.images.map(\.imageID) ?? []
        }))
    }

    /// Reads the live buffer state and updates the numbering. Hold the lock.
    private func updateNumberingLocked() -> LiveState {
        let alternate = terminal.isCurrentBufferAlternate
        let buffer = terminal.buffer
        let rows = terminal.rows
        // The helper never scrolls the terminal's own viewport, so
        // `yDisp` equals the top of the live screen.
        let scrollbackRows = buffer.yDisp
        let lineCount = scrollbackRows + rows
        var force = forceDiscontinuity
        forceDiscontinuity = false
        if alternate != wasAlternate {
            if alternate {
                force = true
            } else if normalResizedDuringAlternate {
                // SwiftTerm reflows the normal buffer when the alternate screen ends.
                force = true
                normalResizedDuringAlternate = false
            }
            wasAlternate = alternate
        }
        if alternate {
            alternateNumbering.update(
                terminal: terminal, buffer: buffer, lineCount: lineCount,
                scrollbackRows: 0, force: force
            )
        } else {
            normalNumbering.update(
                terminal: terminal, buffer: buffer, lineCount: lineCount,
                scrollbackRows: scrollbackRows, force: force
            )
        }
        let numbering = alternate ? alternateNumbering : normalNumbering
        return LiveState(
            alternate: alternate, buffer: alternate ? .alternate : .normal,
            columns: terminal.cols, rows: rows, scrollbackRows: scrollbackRows,
            lineCount: lineCount, trimmed: buffer.totalLinesTrimmed,
            epoch: numbering.epoch, numbering: numbering
        )
    }

    private func buildFrameLocked(
        for client: SessionClient, live: LiveState, events: HostEvents,
        kitty: KittyGraphicsRenderSnapshot
    ) -> (SessionClient, FrameMessage, DefineLinksMessage?)? {
        let numbering = live.numbering
        let first = numbering.line(ringIndex: 0, trimmed: live.trimmed)
        let end = numbering.line(ringIndex: live.lineCount, trimmed: live.trimmed)
        let liveTop = numbering.line(ringIndex: live.scrollbackRows, trimmed: live.trimmed)
        let viewTop: Int64
        if client.follow || live.alternate {
            viewTop = liveTop
        } else {
            viewTop = max(first, min(client.anchor, max(first, end - Int64(live.rows))))
        }
        client.resetRowsIfNeeded(buffer: live.buffer, epoch: live.epoch)

        var changed: [WireRowRecord] = []
        var newLinks: [UInt32: String] = [:]
        /// Encodes the row at `ring` and adds it when the client lacks this
        /// version. Returns whether the row may need bidi layout.
        @discardableResult
        func sendRow(ring: Int) -> Bool {
            guard ring >= 0, ring < live.lineCount, let line = terminal.bufferLine(atRow: ring) else {
                return false
            }
            let lineNumber = numbering.line(ringIndex: ring, trimmed: live.trimmed)
            let entry = lineTable.row(
                for: line, ringIndex: ring, columns: live.columns,
                terminal: terminal, links: links, encoder: &lineEncoder
            )
            if client.rowVersions[lineNumber] != entry.version {
                client.rowVersions[lineNumber] = entry.version
                changed.append(
                    WireRowRecord(
                        line: UInt64(lineNumber), version: entry.version,
                        payload: entry.payload
                    )
                )
                for link in entry.links where !client.sentLinks.contains(link) {
                    client.sentLinks.insert(link)
                    newLinks[link] = links.value(for: link)
                }
            }
            return (entry.payload.first ?? 0) & RowFlags.rightToLeft.rawValue != 0
        }
        let topRing = Int(clamping: numbering.ringIndex(line: viewTop, trimmed: live.trimmed))
        var visibleRightToLeft = false
        for offset in 0..<live.rows where sendRow(ring: topRing + offset) {
            visibleRightToLeft = true
        }
        sendParagraphContextLocked(
            topRing: topRing, live: live, retainMargin: client.retainMargin,
            visibleRightToLeft: visibleRightToLeft, sendRow: sendRow
        )
        client.pruneRows(viewTop: viewTop, rows: live.rows)

        let buffer = terminal.buffer
        let cursorRing = live.scrollbackRows + buffer.y
        let cursorLine = numbering.line(ringIndex: cursorRing, trimmed: live.trimmed)
        let style = terminal.options.cursorStyle
        let cursor = WireCursor(
            line: UInt64(max(0, cursorLine)), column: min(buffer.x, live.columns - 1),
            visible: events.cursorVisible, blink: WireMapping.cursorBlinks(style),
            style: WireMapping.cursorStyle(style)
        )
        // Bit 16: swap the arrow keys in right-to-left paragraphs (DECSET 1243).
        let modes = WireModes(
            input: terminal.hostInputModes | (terminal.bidiArrowKeySwap ? 1 << 16 : 0),
            pointer: terminal.hostPointerModes
        )
        let geometry = SessionClient.Geometry(
            buffer: live.buffer, epoch: live.epoch, first: first, end: end,
            viewTop: viewTop, columns: live.columns, rows: live.rows
        )

        var frame = FrameMessage(
            sequence: client.sequence + 1, snapshotSequence: feedSequence.load(ordering: .relaxed),
            buffer: live.buffer, epoch: live.epoch, firstLine: UInt64(max(0, first)),
            endLine: UInt64(max(0, end)), viewTop: UInt64(max(0, viewTop)),
            columns: live.columns, rows: live.rows, cursor: cursor,
            changedRows: changed
        )
        var meaningful = !changed.isEmpty || client.lastGeometry != geometry || client.lastCursor != cursor
        if client.lastModes != modes {
            frame.modes = modes
            meaningful = true
        }
        if client.seenTitle != events.titleVersion {
            frame.title = events.title
            client.seenTitle = events.titleVersion
            meaningful = true
        }
        if client.seenIconTitle != events.iconTitleVersion {
            frame.iconTitle = events.iconTitle
            client.seenIconTitle = events.iconTitleVersion
            meaningful = true
        }
        if client.seenDirectory != events.directoryVersion {
            frame.directory = events.directory
            client.seenDirectory = events.directoryVersion
            meaningful = true
        }
        if client.seenProgress != events.progressVersion {
            client.seenProgress = events.progressVersion
            // A client that attaches late gets a report only while it is
            // current: a terminal removes the bar 15 seconds after the last
            // one. The age tells the client the time that is left.
            let age = ContinuousClock.now - events.progressTime
            if var progress = events.progress, age < Self.progressLifetime {
                progress.age = UInt32(max(0, age / .milliseconds(1)))
                frame.progress = progress
                meaningful = true
            }
        }
        if client.seenColors != events.colorsVersion {
            var overrides: [UInt8: WireRGB] = [:]
            for index in events.paletteOverrides {
                if let color = terminal.paletteColor(index: Int(index)) {
                    overrides[index] = WireMapping.rgb(color)
                }
            }
            frame.colors = WireColorState(
                foreground: WireMapping.rgb(terminal.foregroundColor),
                background: WireMapping.rgb(terminal.backgroundColor),
                cursor: terminal.cursorColor.map(WireMapping.rgb),
                paletteOverrides: overrides
            )
            client.seenColors = events.colorsVersion
            meaningful = true
        }
        if client.seenReverse != events.reverseVideo {
            frame.reverseVideo = events.reverseVideo
            client.seenReverse = events.reverseVideo
            meaningful = true
        }
        let paragraphRows = terminal.options.maximumBidiParagraphRows
        if client.sentParagraphRows != paragraphRows {
            frame.maximumBidiParagraphRows = paragraphRows
            client.sentParagraphRows = paragraphRows
            meaningful = true
        }
        let kittyState = kittyStateLocked(kitty, live: live, viewTop: viewTop)
        if client.lastKitty != kittyState {
            frame.kitty = kittyState
            client.lastKitty = kittyState
            meaningful = true
        }
        guard meaningful || client.needsFrame else {
            return nil
        }
        client.sequence += 1
        client.lastCursor = cursor
        client.lastModes = modes
        client.lastGeometry = geometry
        let definitions = newLinks.isEmpty ? nil : DefineLinksMessage(links: newLinks)
        return (client, frame, definitions)
    }

    /// Adds the rows outside the view that belong to the soft-wrapped
    /// paragraphs of the first and last visible rows, when bidi layout may
    /// need them: the client lays out each paragraph as a whole.
    private func sendParagraphContextLocked(
        topRing: Int, live: LiveState, retainMargin: Int,
        visibleRightToLeft: Bool, sendRow: (Int) -> Bool
    ) {
        let limit = min(max(1, terminal.options.maximumBidiParagraphRows), max(1, retainMargin))
        var above: [Int] = []
        var ring = topRing
        while above.count < limit, ring > 0, terminal.bufferLine(atRow: ring)?.isWrapped == true {
            ring -= 1
            above.append(ring)
        }
        var below: [Int] = []
        ring = topRing + live.rows
        while below.count < limit, ring < live.lineCount, terminal.bufferLine(atRow: ring)?.isWrapped == true {
            below.append(ring)
            ring += 1
        }
        guard !above.isEmpty || !below.isEmpty else {
            return
        }
        // Rows that need no bidi layout are drawn the same without them.
        func needsContext(_ rings: [Int], start: Int?) -> Bool {
            if
                let start, let state = terminal.bufferLine(atRow: start)?.bidiState,
                state.supportMode == .implicit, state.fallbackDirection == .rightToLeft {
                return true
            }
            if visibleRightToLeft {
                return true
            }
            return rings.contains { ring in
                guard let line = terminal.bufferLine(atRow: ring) else {
                    return false
                }
                return lineEncoder.mayNeedBidi(line, columns: live.columns)
            }
        }
        if !above.isEmpty && needsContext(above, start: above.last) {
            for ring in above {
                _ = sendRow(ring)
            }
        }
        if !below.isEmpty && needsContext(below, start: nil) {
            for ring in below {
                _ = sendRow(ring)
            }
        }
    }

    /// The Kitty placements that touch the client's rows, with absolute
    /// lines, plus every virtual placement, and the images they use.
    private func kittyStateLocked(
        _ kitty: KittyGraphicsRenderSnapshot, live: LiveState,
        viewTop: Int64
    ) -> WireKittyState {
        var placements: [WireKittyPlacement] = []
        var used = Set<UInt32>()
        let bottom = viewTop + Int64(live.rows)
        for placement in kitty.placements {
            let geometry = placement.geometry
            // Rows are relative to the live screen (the helper never scrolls).
            let line = live.numbering.line(ringIndex: live.scrollbackRows + geometry.row, trimmed: live.trimmed)
            if !placement.isVirtual {
                guard line < bottom, line + Int64(max(1, geometry.rows)) > viewTop else {
                    continue
                }
            }
            used.insert(placement.imageId)
            let source = placement.visibleSource
            placements.append(
                WireKittyPlacement(
                    token: placement.token, placementID: placement.placementId, kittyID: placement.imageId,
                    sourceX: source.x, sourceY: source.y, sourceWidth: source.width, sourceHeight: source.height,
                    line: placement.isVirtual ? 0 : line, column: geometry.column,
                    columns: geometry.columns, rows: geometry.rows,
                    pixelOffsetX: placement.pixelOffsetX, pixelOffsetY: placement.pixelOffsetY,
                    pixelWidth: placement.pixelWidth, pixelHeight: placement.pixelHeight,
                    zIndex: placement.zIndex, isVirtual: placement.isVirtual,
                    insertionOrder: placement.insertionOrder
                )
            )
        }
        var images: [WireKittyImage] = []
        for kittyID in used.sorted() {
            guard let image = kitty.imagesById[kittyID] else {
                continue
            }
            images.append(
                WireKittyImage(
                    kittyID: kittyID, imageNumber: image.imageNumber,
                    imageID: kittyImages.wireID(for: image, alternate: live.alternate),
                    width: image.width, height: image.height
                )
            )
        }
        return WireKittyState(
            generation: placements.isEmpty ? 0 : kitty.storageGeneration,
            images: images,
            placements: placements,
            cellWidth: placements.isEmpty ? 0 : kitty.cellWidth,
            cellHeight: placements.isEmpty ? 0 : kitty.cellHeight
        )
    }

    /// Sends the pixels of an image in chunks on the bulk queue, so that
    /// frames go first.
    private func handleFetchImage(_ request: FetchImageMessage, from client: SessionClient, requestID: UInt64?) {
        var pixels: KittyImageTable.Pixels?
        if request.imageID < 1 << 32 {
            if let image = rasterImages.image(UInt32(request.imageID)) {
                pixels = terminal.terminalLock.withLock {
                    image.rgba.isEmpty
                        ? nil
                        : KittyImageTable.Pixels(
                            width: image.width, height: image.height,
                            rgba: image.rgba
                        )
                }
            }
        } else {
            pixels = kittyImages.pixels[request.imageID]
        }
        guard
            let pixels, pixels.rgba.count == pixels.width * pixels.height * 4,
            pixels.width * pixels.height <= ImageDataMessage.maximumPixels
        else {
            client.channel.send(
                ImageDataMessage(imageID: request.imageID, width: 0, height: 0),
                priority: .bulk, requestID: requestID
            )
            return
        }
        let chunk = 1 << 20
        var offset = 0
        repeat {
            let end = min(pixels.rgba.count, offset + chunk)
            client.channel.send(
                ImageDataMessage(
                    imageID: request.imageID, width: pixels.width, height: pixels.height,
                    offset: offset, bytes: Array(pixels.rgba[offset..<end])
                ),
                priority: .bulk, requestID: requestID
            )
            offset = end
        } while offset < pixels.rgba.count
    }

    /// Wakes the frame builder when the next Kitty animation frame is due.
    private func armAnimationTimer(_ deadline: UInt64) {
        if let current = animationTimerDeadline, current <= deadline, animationTimer != nil {
            return
        }
        animationTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: DispatchTime(uptimeNanoseconds: deadline), leeway: .milliseconds(1))
        timer.setEventHandler { [weak self] in
            guard let self else {
                return
            }
            animationTimer?.cancel()
            animationTimer = nil
            animationTimerDeadline = nil
            for client in attachedClients {
                client.needsFrame = true
            }
            tick()
        }
        animationTimer = timer
        animationTimerDeadline = deadline
        timer.resume()
    }

    private func armFrameTimer(_ deadline: DispatchTime) {
        if let current = frameTimerDeadline, current <= deadline, frameTimer != nil {
            return
        }
        frameTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: deadline, leeway: .milliseconds(1))
        timer.setEventHandler { [weak self] in
            guard let self else {
                return
            }
            frameTimer?.cancel()
            frameTimer = nil
            frameTimerDeadline = nil
            tick()
        }
        frameTimer = timer
        frameTimerDeadline = deadline
        timer.resume()
    }

    /// Reverse video (DECSCNM) has no public getter; the portable snapshot carries it.
    private func probeReverseVideo() {
        let snapshot = terminal.makeRenderSnapshot(scope: .dirty)
        events.withLock {
            $0.reverseVideoProbe = false
            if $0.reverseVideo != snapshot.reverseVideo {
                $0.reverseVideo = snapshot.reverseVideo
                $0.bumpLatched()
            }
        }
    }

    // MARK: - Edge events

    private func drainEdges() {
        let edges: [HostEvents.Edge] = events.withLock { state in
            defer { state.edges.removeAll(keepingCapacity: true) }
            return state.edges
        }
        guard !edges.isEmpty else {
            return
        }
        let attached = attachedClients
        for edge in edges {
            switch edge {
            case .bell:
                for client in attached {
                    client.channel.send(BellMessage())
                }
            case .clipboardCopy(let data):
                for client in attached {
                    client.channel.send(ClipboardCopyMessage(data: data))
                }
            case .notification(let message):
                if attached.isEmpty {
                    onDetachedNotification?(message)
                } else {
                    for client in attached {
                        client.channel.send(message)
                    }
                }
            case .clipboardRead(let request, let selection):
                let reader = sizeOwner ?? attached.first
                if let reader {
                    clipboardReaders[request] = reader
                    pendingClipboardSelections[request] = selection
                    reader.channel.send(ClipboardReadRequestMessage(request: request, selection: selection))
                } else {
                    terminal.terminalLock.withLock {
                        terminal.completeClipboardRead(selection: selection, content: [])
                    }
                }
            case .exited(let code):
                exitStatus = .some(code)
                for client in clients.values where client.negotiatedVersion != nil {
                    client.channel.send(ProcessExitedMessage(exitCode: code))
                }
                updateInfoTimer()
                onExit?(code)
            }
        }
    }

    /// Reports title and directory changes to the owner (for session metadata).
    private func notifyMetadataIfNeeded() {
        let state = events.withLock {
            ($0.titleVersion, $0.directoryVersion, $0.title, $0.directory)
        }
        guard state.0 != notifiedTitleVersion || state.1 != notifiedDirectoryVersion else {
            return
        }
        notifiedTitleVersion = state.0
        notifiedDirectoryVersion = state.1
        onMetadataChange?(state.2, state.3)
    }

    // MARK: - Bulk requests

    private func handleFetch(_ fetch: FetchRowsMessage, from client: SessionClient, requestID: UInt64?) {
        let start = Int64(clamping: fetch.start)
        let count = max(0, min(fetch.count, 100_000))
        client.bulk.append(.fetch(fetch, requestID: requestID, next: start, end: start + Int64(count)))
        pumpBulk(client)
    }

    /// Sends the next chunk of the oldest bulk request when the channel is idle.
    private func pumpBulk(_ client: SessionClient) {
        dispatchPrecondition(condition: .onQueue(queue))
        guard client.channel.queuedBytes == 0, let request = client.bulk.first else {
            return
        }
        switch request {
        case .fetch(let fetch, let requestID, let next, let end):
            let (message, reached) = buildRowsChunk(fetch, from: next, to: end)
            if reached >= end {
                client.bulk.removeFirst()
            } else {
                client.bulk[0] = .fetch(fetch, requestID: requestID, next: reached, end: end)
            }
            client.channel.send(message, priority: .bulk, requestID: requestID)
        }
    }

    /// Encodes rows for a fetch, holding the lock for a bounded time.
    private func buildRowsChunk(_ fetch: FetchRowsMessage, from start: Int64, to end: Int64) -> (RowsMessage, Int64) {
        let known = Dictionary(
            fetch.known.map {
                (Int64(clamping: $0.line), $0.version)
            },
            uniquingKeysWith: { first, _ in
                first
            }
        )
        let budgetBytes = 64 * 1024
        let deadline = DispatchTime.now() + .milliseconds(2)
        var records: [WireRowRecord] = []
        var confirmed: [WireLineRange] = []
        var unavailable: [WireLineRange] = []
        var reached = start
        var epoch: UInt64 = 0
        var buffer = WireBuffer.normal
        terminal.terminalLock.withLock {
            let live = updateNumberingLocked()
            epoch = live.epoch
            buffer = live.buffer
            guard fetch.buffer == live.buffer else {
                unavailable.append(WireLineRange(start: UInt64(max(0, start)), count: Int(end - start)))
                reached = end
                return
            }
            let first = live.numbering.line(ringIndex: 0, trimmed: live.trimmed)
            let lineEnd = live.numbering.line(ringIndex: live.lineCount, trimmed: live.trimmed)
            var bytes = 0
            var lineNumber = start
            while lineNumber < end {
                if lineNumber < first || lineNumber >= lineEnd {
                    let stop = lineNumber < first ? min(first, end) : end
                    Self.appendRange(&unavailable, lineNumber, stop)
                    lineNumber = stop
                    continue
                }
                let ring = live.numbering.ringIndex(line: lineNumber, trimmed: live.trimmed)
                guard let line = terminal.bufferLine(atRow: Int(ring)) else {
                    Self.appendRange(&unavailable, lineNumber, lineNumber + 1)
                    lineNumber += 1
                    continue
                }
                let entry = lineTable.row(
                    for: line, ringIndex: Int(ring), columns: live.columns,
                    terminal: terminal, links: links, encoder: &lineEncoder
                )
                if known[lineNumber] == entry.version {
                    Self.appendRange(&confirmed, lineNumber, lineNumber + 1)
                } else {
                    records.append(
                        WireRowRecord(
                            line: UInt64(lineNumber), version: entry.version,
                            payload: entry.payload
                        )
                    )
                    bytes += entry.payload.count + 12
                }
                lineNumber += 1
                if bytes >= budgetBytes || (lineNumber & 63 == 0 && DispatchTime.now() >= deadline) {
                    break
                }
            }
            reached = lineNumber
        }
        lineTable.trim()
        let message = RowsMessage(
            snapshotSequence: feedSequence.load(ordering: .relaxed), buffer: buffer,
            epoch: epoch, final: reached >= end, records: records,
            confirmed: confirmed, unavailable: unavailable
        )
        return (message, reached)
    }

    private static func appendRange(_ ranges: inout [WireLineRange], _ start: Int64, _ end: Int64) {
        guard end > start else {
            return
        }
        if let last = ranges.last, Int64(last.start) + Int64(last.count) == start {
            ranges[ranges.count - 1].count += Int(end - start)
        } else {
            ranges.append(WireLineRange(start: UInt64(max(0, start)), count: Int(end - start)))
        }
    }

    private func handleGetText(_ request: GetTextMessage, from client: SessionClient, requestID: UInt64?) {
        let text: String = terminal.terminalLock.withLock {
            let live = updateNumberingLocked()
            guard request.buffer == live.buffer else {
                return ""
            }
            let first = live.numbering.line(ringIndex: 0, trimmed: live.trimmed)
            let lastLine = live.numbering.line(ringIndex: live.lineCount - 1, trimmed: live.trimmed)
            let startLine = max(first, min(Int64(clamping: request.startLine), lastLine))
            let endLine = max(first, min(Int64(clamping: request.endLine), lastLine))
            guard startLine <= endLine else {
                return ""
            }
            let startRing = Int(live.numbering.ringIndex(line: startLine, trimmed: live.trimmed))
            let endRing = Int(live.numbering.ringIndex(line: endLine, trimmed: live.trimmed))
            return terminal.getText(
                start: Position(col: request.startColumn, row: startRing),
                end: Position(col: request.endColumn + 1, row: endRing)
            )
        }
        client.channel.send(TextResultMessage(text: text), priority: .bulk, requestID: requestID)
    }

    // MARK: - Session information

    /// The probe delay in seconds after activity, or nil when reports are off.
    /// A client sets its mode with `SetInfoReportsMessage`. A detached session
    /// uses a five-second delay for the session records and the busy check.
    private var infoInterval: Int? {
        let attached = attachedClients
        guard !attached.isEmpty else {
            return 5
        }
        if attached.contains(where: { $0.infoMode == .live }) {
            return 1
        }
        if attached.contains(where: { $0.infoMode == .background }) {
            return 5
        }
        return nil
    }

    /// Records terminal output or user input and re-arms the info probe.
    private func notePollActivity() {
        dispatchPrecondition(condition: .onQueue(queue))
        pollGate.noteActivity()
        updateInfoTimer()
    }

    private func cancelInfoTimer() {
        infoTimer?.cancel()
        infoTimer = nil
        infoTimerDeadline = nil
    }

    /// Arms a one-shot info timer for `deadline`. Keeps an earlier deadline so
    /// continuous output does not delay the next probe.
    private func armInfoTimer(_ deadline: DispatchTime) {
        if let current = infoTimerDeadline, current <= deadline, infoTimer != nil {
            return
        }
        infoTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: deadline, leeway: .milliseconds(200))
        timer.setEventHandler { [weak self] in
            guard let self else {
                return
            }
            cancelInfoTimer()
            publishSessionInfo()
        }
        infoTimer = timer
        infoTimerDeadline = deadline
        timer.resume()
    }

    private var hasLiveInfoClient: Bool {
        attachedClients.contains { $0.infoMode == .live }
    }

    private func cancelBackgroundChildWatch(resetExited: Bool = false) {
        backgroundChildWatcher?.cancel()
        backgroundChildWatcher = nil
        watchedBackgroundChildPID = 0
        if resetExited {
            exitedBackgroundChildPIDs.removeAll()
        }
    }

    /// Watches one live, non-zombie child of the foreground shell with `EVFILT_PROC`
    /// `NOTE_EXIT` so quiet sessions with background jobs (`sleep 3600 &`) use 0 timer
    /// wakeups (§10). Never re-watches an unreaped zombie or a PID whose exit handler
    /// already fired — falls back to `infoFallbackSeconds` until the parent reaps it.
    private func updateBackgroundChildWatch(
        shellPID: Int32,
        hasBackgroundChildren: Bool,
        childPIDs: [Int32]
    ) -> Bool {
        guard hasBackgroundChildren else {
            cancelBackgroundChildWatch(resetExited: true)
            return false
        }
        #if canImport(Darwin)
        exitedBackgroundChildPIDs = exitedBackgroundChildPIDs.intersection(childPIDs)
        let system = DarwinProcessSystemAccess()
        guard let childPID = childPIDs.first(where: { pid in
            guard !exitedBackgroundChildPIDs.contains(pid) else {
                return false
            }
            guard let info = system.bsdInfo(of: pid), !info.isZombie else {
                exitedBackgroundChildPIDs.insert(pid)
                return false
            }
            return true
        }) else {
            cancelBackgroundChildWatch(resetExited: false)
            return true
        }
        if watchedBackgroundChildPID == childPID, backgroundChildWatcher != nil {
            return false
        }
        cancelBackgroundChildWatch(resetExited: false)
        guard let watcher = ProcessExitWatcher(pid: childPID, queue: queue, onExit: { [weak self] in
            guard let self, self.exitStatus == nil else {
                return
            }
            self.exitedBackgroundChildPIDs.insert(childPID)
            self.cancelBackgroundChildWatch(resetExited: false)
            guard self.infoInterval != nil else {
                return
            }
            self.pollGate.requestImmediateProbe()
            self.updateInfoTimer()
        }) else {
            return true
        }
        backgroundChildWatcher = watcher
        watchedBackgroundChildPID = childPID
        // Guard against the child exiting or becoming a zombie right as we attached.
        let currentChildren = system.childProcessIDs(of: shellPID)
        if !currentChildren.contains(childPID) {
            cancelBackgroundChildWatch(resetExited: false)
            queue.async { [weak self] in
                guard let self, self.exitStatus == nil, self.infoInterval != nil else {
                    return
                }
                self.pollGate.requestImmediateProbe()
                self.updateInfoTimer()
            }
            return false
        }
        if system.bsdInfo(of: childPID)?.isZombie == true {
            exitedBackgroundChildPIDs.insert(childPID)
            cancelBackgroundChildWatch(resetExited: false)
            return true
        }
        return false
        #else
        return true
        #endif
    }

    /// Starts, reschedules, or cancels the foreground-process probe timer.
    private func updateInfoTimer() {
        dispatchPrecondition(condition: .onQueue(queue))
        guard exitStatus == nil, let interval = infoInterval else {
            cancelInfoTimer()
            cancelBackgroundChildWatch(resetExited: true)
            if exitStatus != nil {
                #if canImport(Darwin)
                lastForegroundIdentity = nil
                lastLiveCandidates = []
                racedProbeRetries = 0
                #endif
            }
            if infoInterval == nil {
                wasInfoReportingEnabled = false
                hadLiveInfoClient = false
                #if canImport(Darwin)
                racedProbeRetries = 0
                #endif
            }
            return
        }
        guard started else {
            return
        }
        let isLive = hasLiveInfoClient
        if !wasInfoReportingEnabled {
            wasInfoReportingEnabled = true
            hadLiveInfoClient = isLive
            pollGate.requestImmediateProbe()
        } else if isLive, !hadLiveInfoClient {
            hadLiveInfoClient = true
            pollGate.requestImmediateProbe()
        } else if !isLive {
            hadLiveInfoClient = false
        }
        switch pollGate.schedule {
        case .idle:
            cancelInfoTimer()
        case .immediate:
            cancelInfoTimer()
            publishSessionInfo()
        case .active:
            armInfoTimer(DispatchTime.now() + .seconds(interval))
        case .fallback:
            armInfoTimer(DispatchTime.now() + .seconds(max(interval, infoFallbackSeconds)))
        }
    }

    /// The number of foreground-process polls, for tests. Session queue only.
    private(set) var infoProbes = 0

    /// True when the session currently holds an active background-child exit watch (for tests).
    var hasActiveBackgroundChildWatch: Bool {
        backgroundChildWatcher != nil
    }

    /// True when the session currently holds an active info poll timer (for tests).
    var hasActiveInfoTimer: Bool {
        infoTimer != nil
    }

    private func publishSessionInfo() {
        dispatchPrecondition(condition: .onQueue(queue))
        infoProbes += 1
        let token = pollGate.beginProbe()
        let pid = process.shellPid
        let isLive = hasLiveInfoClient

        #if canImport(Darwin)
        let childPIDs = pid > 0 ? DarwinProcessSystemAccess().childProcessIDs(of: pid) : []
        let hasChildren = !childPIDs.isEmpty
        #else
        let childPIDs: [Int32] = []
        let hasChildren = ProcessInspector.hasChildren(pid)
        #endif

        let foreground: WireProcess?
        let candidates: [ProcessFacts]
        var pendingExec = false
        var racedProbe = false

        #if canImport(Darwin)
        let system = DarwinProcessSystemAccess()
        if isLive {
            if let selection = jobSelector.select(descriptor: process.childfd, shellPID: pid) {
                racedProbeRetries = 0
                if let leader = selection.leader {
                    foreground = WireProcess(pid: leader.pid, name: leader.name, path: leader.path ?? "")
                    lastForegroundIdentity = (leader.pid, leader.startTime)
                } else {
                    foreground = ProcessInspector.foreground(ptyDescriptor: process.childfd)
                    if let fg = foreground, let bsd = system.bsdInfo(of: fg.pid) {
                        lastForegroundIdentity = (fg.pid, bsd.startTime)
                    } else {
                        lastForegroundIdentity = nil
                    }
                }
                candidates = Array(selection.candidates.prefix(ProcessFacts.maxCandidates))
                    .map { $0.boundedForWire() }
                lastLiveCandidates = candidates
                pendingExec = selection.hasPendingExec
            } else {
                // Raced mid-inspection: keep previous foreground/candidates and schedule a bounded retry.
                racedProbe = true
                foreground = lastSessionInfo?.foreground
                candidates = lastSessionInfo?.candidates ?? []
                pendingExec = false
            }
        } else {
            foreground = ProcessInspector.foreground(ptyDescriptor: process.childfd)
            // Keep previously detected `.live` candidates while the foreground leader
            // `(pid, startTime)` is unchanged, avoiding downgrading interpreter/wrapped
            // programs in `.background` mode without running `KERN_PROCARGS2`.
            if
                let fg = foreground,
                let prev = lastForegroundIdentity,
                prev.pid == fg.pid,
                let bsd = system.bsdInfo(of: fg.pid),
                bsd.startTime == prev.startTime {
                candidates = lastLiveCandidates
            } else {
                lastForegroundIdentity = nil
                lastLiveCandidates = []
                candidates = []
            }
            if let foreground, foreground.pid != pid {
                let shellPath = ProcessInspector.executablePath(pid)
                let pathsMatch = shellPath != nil && foreground.path == shellPath
                let leaderDidExec = pathsMatch ? ProcessInspector.didExec(foreground.pid) : nil
                let checkChild = pathsMatch && leaderDidExec != true
                pendingExec = ForegroundPollGate.isPendingExec(
                    shellPID: pid,
                    shellPath: shellPath,
                    shellName: checkChild ? ProcessInspector.processName(pid) : nil,
                    leaderPID: foreground.pid,
                    leaderPath: foreground.path,
                    leaderName: foreground.name,
                    leaderHasChildren: checkChild && ProcessInspector.hasChildren(foreground.pid),
                    leaderDidExec: leaderDidExec
                )
            }
        }
        #else
        foreground = ProcessInspector.foreground(ptyDescriptor: process.childfd)
        candidates = []
        if let foreground, foreground.pid != pid {
            let shellPath = ProcessInspector.executablePath(pid)
            let pathsMatch = shellPath != nil && foreground.path == shellPath
            let leaderDidExec = pathsMatch ? ProcessInspector.didExec(foreground.pid) : nil
            let checkChild = pathsMatch && leaderDidExec != true
            pendingExec = ForegroundPollGate.isPendingExec(
                shellPID: pid,
                shellPath: shellPath,
                shellName: checkChild ? ProcessInspector.processName(pid) : nil,
                leaderPID: foreground.pid,
                leaderPath: foreground.path,
                leaderName: foreground.name,
                leaderHasChildren: checkChild && ProcessInspector.hasChildren(foreground.pid),
                leaderDidExec: leaderDidExec
            )
        }
        #endif

        let info = SessionInfoMessage(
            shellPID: pid,
            shellName: (launch.executable as NSString).lastPathComponent,
            foreground: foreground,
            hasChildren: hasChildren,
            candidates: candidates
        )
        let hasBackgroundChildren = pid > 0 && info.foreground?.pid == pid && info.hasChildren
        let needsBackgroundFallback = updateBackgroundChildWatch(
            shellPID: pid,
            hasBackgroundChildren: hasBackgroundChildren,
            childPIDs: childPIDs
        )
        pollGate.record(token, hasBackgroundChildren: needsBackgroundFallback, pendingExec: pendingExec)
        #if canImport(Darwin)
        if racedProbe, racedProbeRetries < 2 {
            racedProbeRetries += 1
            pollGate.noteActivity()
        }
        #endif
        if info != lastSessionInfo {
            lastSessionInfo = info
            for client in attachedClients where client.infoMode != .off {
                client.channel.send(info)
            }
            onSessionInfo?(info)
        }
        updateInfoTimer()
    }

    /// The process ID of the shell, or 0 before it starts.
    public var shellPID: Int32 {
        process.shellPid
    }

    /// The current grid size.
    public var gridSize: (columns: Int, rows: Int) {
        terminal.terminalLock.withLock {
            (terminal.cols, terminal.rows)
        }
    }

    /// The current session information (computed now). For tests and `list`.
    public func currentInfo() -> SessionInfoMessage {
        let pid = process.shellPid
        #if canImport(Darwin)
        var selector = ForegroundJobSelector()
        let selection = selector.select(descriptor: process.childfd, shellPID: pid)
        let foreground: WireProcess?
        if let leader = selection?.leader {
            foreground = WireProcess(pid: leader.pid, name: leader.name, path: leader.path ?? "")
        } else {
            foreground = ProcessInspector.foreground(ptyDescriptor: process.childfd)
        }
        let candidates = Array((selection?.candidates ?? []).prefix(ProcessFacts.maxCandidates))
            .map { $0.boundedForWire() }
        return SessionInfoMessage(
            shellPID: pid,
            shellName: (launch.executable as NSString).lastPathComponent,
            foreground: foreground,
            hasChildren: ProcessInspector.hasChildren(pid),
            candidates: candidates
        )
        #else
        return SessionInfoMessage(
            shellPID: pid,
            shellName: (launch.executable as NSString).lastPathComponent,
            foreground: ProcessInspector.foreground(ptyDescriptor: process.childfd),
            hasChildren: ProcessInspector.hasChildren(pid)
        )
        #endif
    }
}

// MARK: - Terminal callbacks (terminal lock held)

extension SessionHost: TerminalDelegate {
    public func send(source: Terminal, data: ArraySlice<UInt8>) {
        trace?(.childInput(data))
        process.send(data: data)
    }

    public func setTerminalTitle(source: Terminal, title: String) {
        events.withLock {
            $0.title = title
            $0.titleVersion &+= 1
            $0.bumpLatched()
        }
        signal()
    }

    public func setTerminalIconTitle(source: Terminal, title: String) {
        events.withLock {
            $0.iconTitle = title
            $0.iconTitleVersion &+= 1
            $0.bumpLatched()
        }
        signal()
    }

    /// Versions status independently of frame credits and wakes attached clients.
    private func programStatusDidChange() {
        events.withLock {
            $0.programStatusVersion &+= 1
        }
        signal()
    }

    /// Reconciles native program records for both foreground and status-only clients.
    public func programStatusChanged(source: Terminal, records: [TerminalProgramStatus]) {
        let pgrp: Int32
        #if canImport(Darwin)
        pgrp = DarwinProcessSystemAccess().foregroundProcessGroup(for: process.childfd) ?? 0
        #else
        pgrp = 0
        #endif
        programStatus.receive(records, foregroundGroup: pgrp)
        programStatusDidChange()
    }

    public func progressReport(source: Terminal, report: Terminal.ProgressReport) {
        let progress = WireProgress(state: UInt8(report.state.rawValue), progress: report.progress)
        events.withLock { state in
            // Identical reports are heartbeats and may rearm a cleared status.
            state.progressTime = .now
            state.progress = progress
            state.progressVersion &+= 1
            state.bumpLatched()
        }
        programStatus.progress(progress)
        programStatusDidChange()
    }

    public func hostCurrentDirectoryUpdated(source: Terminal) {
        let directory = source.hostCurrentDirectory ?? ""
        noteDirectoryReport(directory)
        events.withLock {
            $0.directory = directory
            $0.directoryVersion &+= 1
            $0.bumpLatched()
        }
        signal()
    }

    public func bell(source: Terminal) {
        events.withLock { state in
            let pending = state.edges.reduce(0) { count, edge in
                if case .bell = edge {
                    return count + 1
                }
                return count
            }
            if pending < 4 {
                state.edges.append(.bell)
            } else {
                state.droppedBells += 1
            }
        }
        signal()
    }

    public func clipboardCopy(source: Terminal, content: TerminalData) {
        let bytes = [UInt8](content)
        events.withLock {
            $0.edges.append(.clipboardCopy(bytes))
        }
        signal()
    }

    public func clipboardReadRequest(source: Terminal, selection: String) -> Bool {
        let accepted = events.withLock { state -> Bool in
            guard state.hasAttachedClients else {
                return false
            }
            let request = state.nextClipboardRequest
            state.nextClipboardRequest &+= 1
            state.edges.append(.clipboardRead(request, selection))
            return true
        }
        if accepted {
            signal()
        }
        return accepted
    }

    public func colorChanged(source: Terminal, idx: Int?) {
        events.withLock {
            if let idx {
                if idx >= 0 && idx < 256 {
                    $0.paletteOverrides.insert(UInt8(idx))
                }
            } else {
                $0.reverseVideoProbe = true
            }
            $0.colorsVersion &+= 1
            $0.bumpLatched()
        }
        signal()
    }

    public func setForegroundColor(source: Terminal, color: Color) {
        colorsChanged()
    }
    public func setBackgroundColor(source: Terminal, color: Color) {
        colorsChanged()
    }
    public func setCursorColor(source: Terminal, color: Color?) {
        colorsChanged()
    }

    private func colorsChanged() {
        events.withLock {
            $0.colorsVersion &+= 1
            $0.bumpLatched()
        }
        signal()
    }

    public func showCursor(source: Terminal) {
        events.withLock {
            $0.cursorVisible = true
            $0.bumpLatched()
        }
        signal()
    }

    public func hideCursor(source: Terminal) {
        events.withLock {
            $0.cursorVisible = false
            $0.bumpLatched()
        }
        signal()
    }

    public func cursorStyleChanged(source: Terminal, newStyle: CursorStyle) {
        events.withLock {
            $0.bumpLatched()
        }
        signal()
    }

    public func bufferActivated(source: Terminal) {
        if programStatus.bufferActivated(source) {
            programStatusDidChange()
        }
        signal()
    }

    public func synchronizedOutputChanged(source: Terminal, active: Bool) {
        if !active {
            signal()
        }
    }

    public func isProcessTrusted(source: Terminal) -> Bool {
        true
    }

    public func cellSizeInPixels(source: Terminal) -> (width: Int, height: Int)? {
        events.withLock {
            $0.cellSize
        }
    }

    public func terminalControlBytesForPaste(source: Terminal) -> Set<UInt8> {
        process.terminalControlBytesForPaste() ?? TerminalPasteControls.approximateTerminalControlBytes
    }

    public func mouseModeChanged(source: Terminal) {}
    public func sizeChanged(source: Terminal) {}
}

// MARK: - Process callbacks (PTY delivery queue)

extension SessionHost: LocalProcessDelegate {
    public func dataReceived(slice: ArraySlice<UInt8>) {
        terminal.terminalLock.withLock {
            terminal.feed(buffer: slice)
        }
        feedSequence.add(1, ordering: .releasing)
        trace?(.fed(slice))
        signal()
    }

    public func processTerminated(_ source: LocalProcess, exitCode: Int32?) {
        terminal.terminalLock.withLock {
            terminal.programStatusProcessExited()
        }
        programStatus.processExited()
        programStatusDidChange()
        events.withLock {
            $0.edges.append(.exited(exitCode))
        }
        signal()
    }

    public func processFailedToStart(_ source: LocalProcess, error: LocalProcessError) {
        dataReceived(slice: Array("\r\nProcess launch failed: \(error)\r\n".utf8)[...])
        events.withLock {
            $0.edges.append(.exited(nil))
        }
        signal()
    }

    public func getWindowSize() -> winsize {
        makeWindowSize()
    }
}
