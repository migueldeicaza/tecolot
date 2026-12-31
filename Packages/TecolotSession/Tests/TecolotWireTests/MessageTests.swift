import Testing
@testable import TecolotWire

struct MessageTests {
    func roundTrip<M: WireMessage & Equatable>(_ message: M) throws {
        let bytes = EnvelopeCodec.encode(message, requestID: 3)
        var decoder = EnvelopeStreamDecoder()
        decoder.append(bytes)
        let envelope = try #require(try decoder.next())
        #expect(envelope.kind == M.kind)
        #expect(envelope.requestID == 3)
        #expect(try envelope.decode(M.self) == message)
    }

    static let sampleRow: WireRowRecord = {
        var encoder = RowEncoder()
        encoder.begin(WireRowHeader(columns: 10))
        for byte in "row".utf8 {
            encoder.append(.ascii(byte), style: .plain)
        }
        return WireRowRecord(line: 1234, payload: encoder.finish())
    }()

    static let samples: [any WireMessage] = [
        HelloMessage(build: "1.0 (42)", capabilities: [.search], clientName: "Tecolot"),
        HelloReplyMessage(version: 1, build: "1.0", capabilities: [.images], sessionID: "abc"),
        AttachMessage(
            size: WireGridSize(columns: 80, rows: 24, cellWidth: 8, cellHeight: 17),
            maximumFramesPerSecond: 120,
            viewer: true,
            focused: false
        ),
        DetachMessage(),
        ResizeMessage(size: WireGridSize(columns: 132, rows: 50)),
        SetViewportMessage(
            buffer: .normal,
            follow: false,
            top: 99,
            known: [WireKnownVersion(line: 99, version: 0xFEED)]
        ),
        FrameAckMessage(sequence: 77),
        FetchRowsMessage(
            buffer: .alternate,
            epoch: 3,
            start: 10,
            count: 128,
            known: [WireKnownVersion(line: 10, version: 1)]
        ),
        KeyMessage(key: "ArrowUp", code: "ArrowUp", modifiers: 5, eventType: 1, text: nil),
        KeyMessage(key: "a", code: "KeyA", text: "a", shiftedKey: 65, baseLayoutKey: 97),
        KeyMessage(key: "Shift", code: "ShiftLeft", modifiers: 1, composing: true),
        KeyMessage(key: "Backspace", code: "Backspace", backspaceSendsControlH: true),
        KeyMessage(key: "w", code: "", modifiers: 4, bytes: [0x17], modes: 0x0101),
        KeyMessage(key: "Enter", code: "Enter", bytes: [], modes: 0x1f03),
        TextMessage(text: "こんにちは"),
        InputMessage(bytes: [0x1b, 0x5b, 0x41]),
        MouseMessage(action: 1, button: 0, modifiers: 4, column: 3, row: 4, pixelX: 30, pixelY: 70),
        PasteMessage(text: "echo hi\n", allowUnsafe: true),
        PasteApproveMessage(token: 5, approved: true),
        FocusMessage(focused: true),
        GetTextMessage(buffer: .normal, startLine: 1, startColumn: 2, endLine: 3, endColumn: 4),
        TextResultMessage(text: "copied"),
        ClipboardReplyMessage(request: 8, allowed: true, data: Array("clip".utf8)),
        SetThemeMessage(
            palette: (0 ..< 16).map {
                WireRGB(red: UInt16($0), green: 2, blue: 3)
            },
            foreground: WireRGB(red: 1, green: 1, blue: 1),
            background: WireRGB(red: 0, green: 0, blue: 0),
            cursor: WireRGB(red: 9, green: 9, blue: 9)
        ),
        PingMessage(nonce: 1),
        PongMessage(nonce: 1),
        TerminateMessage(signal: 15),
        ResetMessage(action: .clearToStart),
        SearchMessage(
            query: "needle",
            options: [.caseSensitive, .backward],
            buffer: .normal,
            startLine: 40,
            startColumn: 3
        ),
        SearchResultMessage(found: true, line: 10, column: 2, endLine: 11, endColumn: 4),
        SearchResultMessage(found: false, problem: "bad pattern"),
        FindPromptMessage(buffer: .normal, line: 1234, upward: true),
        PromptResultMessage(found: true, line: 99),
        PromptResultMessage(found: false),
        AttachMessage(size: WireGridSize(columns: 80, rows: 24, cellWidth: 16, cellHeight: 34), scale: 200),
        ResizeMessage(size: WireGridSize(columns: 100, rows: 30), scale: 150),
        FetchImageMessage(imageID: 1 << 40),
        ImageDataMessage(imageID: 7, width: 2, height: 1, offset: 4, bytes: [1, 2, 3, 4]),
        ImageDataMessage(imageID: 8, width: 0, height: 0),
        FrameMessage(
            sequence: 3,
            snapshotSequence: 4,
            buffer: .normal,
            epoch: 0,
            firstLine: 0,
            endLine: 24,
            viewTop: 0,
            columns: 80,
            rows: 24,
            cursor: WireCursor(line: 0, column: 0, visible: true, blink: false, style: 0),
            changedRows: [sampleRow],
            maximumBidiParagraphRows: 500,
            kitty: WireKittyState(
                generation: 12,
                images: [
                    WireKittyImage(kittyID: 1, imageNumber: 0, imageID: 99, width: 640, height: 480),
                    WireKittyImage(kittyID: 2, imageID: 100, width: 1, height: 1)
                ],
                placements: [
                    WireKittyPlacement(
                        token: 5,
                        placementID: 0,
                        kittyID: 1,
                        sourceX: 0,
                        sourceY: 10,
                        sourceWidth: 640,
                        sourceHeight: 470,
                        line: -3,
                        column: 2,
                        columns: 40,
                        rows: 12,
                        pixelOffsetX: 3,
                        pixelOffsetY: -1,
                        pixelWidth: 640,
                        pixelHeight: 470,
                        zIndex: -1_073_741_825,
                        isVirtual: false,
                        insertionOrder: 9
                    ),
                    WireKittyPlacement(
                        token: 6,
                        placementID: 4,
                        kittyID: 2,
                        sourceX: 0,
                        sourceY: 0,
                        sourceWidth: 1,
                        sourceHeight: 1,
                        line: 0,
                        column: 0,
                        columns: 2,
                        rows: 1,
                        pixelOffsetX: 0,
                        pixelOffsetY: 0,
                        zIndex: 0,
                        isVirtual: true,
                        insertionOrder: 10
                    )
                ],
                cellWidth: 16,
                cellHeight: 34
            )
        ),
        FrameMessage(
            sequence: 4,
            snapshotSequence: 5,
            buffer: .normal,
            epoch: 0,
            firstLine: 0,
            endLine: 24,
            viewTop: 0,
            columns: 80,
            rows: 24,
            cursor: WireCursor(line: 0, column: 0, visible: true, blink: false, style: 0),
            kitty: WireKittyState(generation: 13)
        ),
        FrameMessage(
            sequence: 5,
            snapshotSequence: 6,
            buffer: .normal,
            epoch: 0,
            firstLine: 0,
            endLine: 24,
            viewTop: 0,
            columns: 80,
            rows: 24,
            cursor: WireCursor(line: 0, column: 0, visible: true, blink: false, style: 0),
            progress: WireProgress(state: 1, progress: 40)
        ),
        FrameMessage(
            sequence: 6,
            snapshotSequence: 7,
            buffer: .normal,
            epoch: 0,
            firstLine: 0,
            endLine: 24,
            viewTop: 0,
            columns: 80,
            rows: 24,
            cursor: WireCursor(line: 0, column: 0, visible: true, blink: false, style: 0),
            maximumBidiParagraphRows: 500,
            progress: WireProgress(state: 3, progress: nil, age: 14_250)
        ),
        NotificationMessage(title: "Build", body: "Done"),
        FrameMessage(
            sequence: 1,
            snapshotSequence: 2,
            buffer: .normal,
            epoch: 0,
            firstLine: 0,
            endLine: 24,
            viewTop: 0,
            columns: 80,
            rows: 24,
            cursor: WireCursor(line: 3, column: 2, visible: true, blink: false, style: 4),
            modes: WireModes(input: 0x105, pointer: 0x12),
            title: "vim",
            iconTitle: "icon",
            directory: "file:///tmp",
            colors: WireColorState(
                foreground: WireRGB(red: 1, green: 2, blue: 3),
                background: WireRGB(red: 4, green: 5, blue: 6),
                cursor: nil,
                paletteOverrides: [1: WireRGB(red: 7, green: 8, blue: 9)]
            ),
            reverseVideo: true,
            changedRows: [sampleRow]
        ),
        FrameMessage(
            sequence: 2,
            snapshotSequence: 3,
            buffer: .alternate,
            epoch: 1,
            firstLine: 5,
            endLine: 29,
            viewTop: 5,
            columns: 80,
            rows: 24,
            cursor: WireCursor(line: 5, column: 0, visible: false, blink: true, style: 0)
        ),
        RowsMessage(
            snapshotSequence: 4,
            buffer: .normal,
            epoch: 2,
            final: true,
            records: [sampleRow],
            confirmed: [WireLineRange(start: 0, count: 10)],
            unavailable: [WireLineRange(start: 100, count: 5)]
        ),
        DefineLinksMessage(links: [1: "id=x;https://example.com", 2: ";file:///etc/hosts"]),
        BellMessage(),
        ClipboardCopyMessage(data: [1, 2, 3]),
        ClipboardReadRequestMessage(request: 4, selection: "c"),
        ProcessExitedMessage(exitCode: 0),
        ProcessExitedMessage(exitCode: nil),
        PasteResultMessage(status: .needsApproval, token: 12),
        SessionInfoMessage(
            shellPID: 123,
            shellName: "zsh",
            foreground: WireProcess(pid: 456, name: "vim", path: "/usr/bin/vim"),
            hasChildren: true
        ),
        SessionInfoMessage(
            shellPID: 123,
            shellName: "zsh",
            foreground: WireProcess(pid: 456, name: "node", path: "/opt/homebrew/bin/node"),
            hasChildren: true,
            candidates: [
                ProcessFacts(
                    pid: 456,
                    startTime: 1_700_000_000_000_123,
                    name: "node",
                    path: "/opt/homebrew/Cellar/node/25.2.1/bin/node",
                    invokedPath: "/opt/homebrew/bin/node",
                    argv0: "node",
                    script: "/opt/homebrew/lib/node_modules/@google/gemini-cli/dist/index.js",
                    pythonModule: nil
                ),
                ProcessFacts(
                    pid: 457,
                    startTime: 1_700_000_000_000_456,
                    name: "python3.12",
                    path: "/opt/bin/python3.12",
                    invokedPath: nil,
                    argv0: "python3",
                    script: nil,
                    pythonModule: "aider"
                ),
            ]
        ),
        ErrorMessage(code: .unsupported, failedKind: .getText, message: "no"),
    ]

    /// Fields added at the end decode as their defaults from older peers.
    @Test func olderMessagesDecodeWithDefaults() throws {
        var attach = WireWriter()
        WireGridSize(columns: 80, rows: 24).encode(to: &attach)
        attach.varint(60)
        attach.bool(false)
        attach.bool(true)
        var reader = WireReader(attach.bytes)
        #expect(try AttachMessage(from: &reader).scale == 0)

        let old = FrameMessage(
            sequence: 1,
            snapshotSequence: 1,
            buffer: .normal,
            epoch: 0,
            firstLine: 0,
            endLine: 1,
            viewTop: 0,
            columns: 10,
            rows: 1,
            cursor: WireCursor(line: 0, column: 0, visible: true, blink: false, style: 0)
        )
        var frame = WireWriter()
        old.encode(to: &frame)
        var frameReader = WireReader(frame.bytes)
        let decoded = try FrameMessage(from: &frameReader)
        #expect(decoded.kitty == nil)
        #expect(decoded.maximumBidiParagraphRows == nil)
        #expect(decoded.progress == nil)
    }

    /// An older decoder reads the extensions it knows and skips the rest.
    @Test func newFrameExtensionsDoNotDisturbOlderOnes() throws {
        let frame = FrameMessage(
            sequence: 1,
            snapshotSequence: 1,
            buffer: .normal,
            epoch: 0,
            firstLine: 0,
            endLine: 1,
            viewTop: 0,
            columns: 10,
            rows: 1,
            cursor: WireCursor(line: 0, column: 0, visible: true, blink: false, style: 0),
            maximumBidiParagraphRows: 300,
            kitty: WireKittyState(generation: 2),
            progress: WireProgress(state: 2, progress: 100)
        )
        var writer = WireWriter()
        frame.encode(to: &writer)
        var reader = WireReader(writer.bytes)
        let decoded = try FrameMessage(from: &reader)
        #expect(decoded.maximumBidiParagraphRows == 300)
        #expect(decoded.kitty == WireKittyState(generation: 2))
        #expect(decoded.progress == WireProgress(state: 2, progress: 100))
    }

    /// The bytes of a key apply only while the terminal has the modes that
    /// the client used; other mode bits do not count.
    @Test func keyBytesFollowTheKeyboardModes() throws {
        let key = KeyMessage(key: "w", code: "", modifiers: 4, bytes: [0x17], modes: 0x0001 | 0x4 | 1 << 16)
        #expect(key.modes == 0x0001)
        #expect(key.bytesApply(to: 0x0001))
        // Bracketed paste and the bidi bit do not change a key.
        #expect(key.bytesApply(to: 0x0001 | 0x4 | 1 << 16))
        // Application keypad or kitty flags do.
        #expect(!key.bytesApply(to: 0x0003))
        #expect(!key.bytesApply(to: 0x0101))
        #expect(!KeyMessage(key: "w", code: "").bytesApply(to: 0))

        // A key from an older client has no options and no bytes.
        var writer = WireWriter()
        writer.string("a")
        writer.string("KeyA")
        writer.varint(UInt32(0))
        writer.varint(UInt32(1))
        writer.optionalString(nil)
        writer.varint(UInt32(0))
        writer.varint(UInt32(0))
        var reader = WireReader(writer.bytes)
        let older = try KeyMessage(from: &reader)
        #expect(older.bytes == nil && !older.composing && !older.backspaceSendsControlH)
    }

    @Test func notificationsComeFromOSC9And777() {
        func parse(_ code: Int, _ text: String) -> NotificationMessage? {
            NotificationMessage(oscCode: code, payload: Array(text.utf8))
        }
        #expect(parse(9, "Build finished") == NotificationMessage(title: "", body: "Build finished"))
        #expect(parse(9, "3 tests failed") == NotificationMessage(title: "", body: "3 tests failed"))
        // ConEmu commands: progress, a working directory, a bare number.
        #expect(parse(9, "4;1;50") == nil)
        #expect(parse(9, "9;/tmp") == nil)
        #expect(parse(9, "12") == nil)
        #expect(parse(9, "") == nil)
        #expect(parse(777, "notify;Build;Done; all 3") == NotificationMessage(title: "Build", body: "Done; all 3"))
        #expect(parse(777, "notify;Only a title") == NotificationMessage(title: "Only a title", body: ""))
        #expect(parse(777, "preexec;x") == nil)
        #expect(parse(777, "notify;;") == nil)
        #expect(parse(99, "hello") == nil)
        // Control characters go; long texts are cut.
        #expect(parse(9, "a\u{1b}[31mb\tc\n") == NotificationMessage(title: "", body: "a[31mbc"))
        let long = parse(9, String(repeating: "x", count: 10_000))
        #expect(long?.body.count == NotificationMessage.bodyLimit)
    }

    @Test func everyMessageRoundTrips() throws {
        for sample in Self.samples {
            try roundTripAny(sample)
        }
    }

    func roundTripAny(_ message: some WireMessage) throws {
        func open<M: WireMessage>(_ message: M) throws {
            let bytes = EnvelopeCodec.encode(message)
            var decoder = EnvelopeStreamDecoder()
            decoder.append(bytes)
            let envelope = try #require(try decoder.next())
            #expect(envelope.kind == M.kind)
            let decoded = try envelope.decode(M.self)
            var original = WireWriter()
            message.encode(to: &original)
            var again = WireWriter()
            decoded.encode(to: &again)
            #expect(original.bytes == again.bytes, "\(M.self) did not round trip")
        }
        try open(message)
    }

    /// Every prefix of every message must fail cleanly, never crash.
    @Test func truncatedMessagesThrow() throws {
        for sample in Self.samples {
            try truncate(sample)
        }
    }

    func truncate(_ message: some WireMessage) throws {
        func open<M: WireMessage>(_ message: M) {
            var writer = WireWriter()
            message.encode(to: &writer)
            let bytes = writer.bytes
            guard !bytes.isEmpty else {
                return
            }
            for length in 0 ..< bytes.count {
                var reader = WireReader(Array(bytes.prefix(length)))
                _ = try? M(from: &reader)
            }
        }
        open(message)
    }

    /// Random bytes must never crash a decoder.
    @Test func randomBytesNeverCrash() {
        var generator = SplitMix64(seed: 0x7EC0_107)
        let decoders: [(inout WireReader) throws -> Void] = [
            {
                _ = try FrameMessage(from: &$0)
            },
            {
                _ = try RowsMessage(from: &$0)
            },
            {
                _ = try HelloMessage(from: &$0)
            },
            {
                _ = try SetThemeMessage(from: &$0)
            },
            {
                _ = try KeyMessage(from: &$0)
            },
            { reader in
                _ = try RowDecoder.decodeCells(Array(reader.bytes))
            },
        ]
        for _ in 0 ..< 2000 {
            let length = Int(generator.next() % 64)
            let bytes = (0 ..< length).map { _ in
                UInt8(truncatingIfNeeded: generator.next())
            }
            for decode in decoders {
                var reader = WireReader(bytes)
                _ = try? decode(&reader)
            }
        }
    }

    @Test func frameRowsRoundTripThroughTheRowDecoder() throws {
        let frame = FrameMessage(
            sequence: 1,
            snapshotSequence: 1,
            buffer: .normal,
            epoch: 0,
            firstLine: 0,
            endLine: 1,
            viewTop: 0,
            columns: 10,
            rows: 1,
            cursor: WireCursor(line: 0, column: 3, visible: true, blink: true, style: 0),
            changedRows: [Self.sampleRow]
        )
        let bytes = EnvelopeCodec.encode(frame)
        var decoder = EnvelopeStreamDecoder()
        decoder.append(bytes)
        let decoded = try #require(try decoder.next()).decode(FrameMessage.self)
        let row = try #require(decoded.changedRows.first)
        #expect(row.version == WireHash.hash64(row.payload))
        let (_, cells) = try RowDecoder.decodeCells(row.payload)
        #expect(cells.prefix(3).map(\.content) == [.ascii(0x72), .ascii(0x6f), .ascii(0x77)])
    }

    /// Encodes `message` and decodes it again, as the client does.
    private func decoded<M: WireMessage>(_ message: M) throws -> M {
        var writer = WireWriter()
        message.encode(to: &writer)
        var reader = WireReader(writer.bytes)
        return try M(from: &reader)
    }

    private func frame(
        firstLine: UInt64 = 0,
        endLine: UInt64 = 0,
        viewTop: UInt64 = 0,
        cursorLine: UInt64 = 0,
        rowLine: UInt64 = 0,
        kittyLine: Int64 = 0
    ) -> FrameMessage {
        FrameMessage(
            sequence: 1, snapshotSequence: 1, buffer: .normal, epoch: 0,
            firstLine: firstLine, endLine: endLine, viewTop: viewTop, columns: 10, rows: 5,
            cursor: WireCursor(line: cursorLine, column: 0, visible: true, blink: false, style: 0),
            changedRows: [WireRowRecord(line: rowLine, payload: Self.sampleRow.payload)],
            kitty: WireKittyState(generation: 1, placements: [
                WireKittyPlacement(
                    token: 1, placementID: 1, kittyID: 1,
                    sourceX: 0, sourceY: 0, sourceWidth: 1, sourceHeight: 1,
                    line: kittyLine, column: 0, columns: 1, rows: 1,
                    pixelOffsetX: 0, pixelOffsetY: 0, zIndex: 0, isVirtual: false, insertionOrder: 1
                )
            ])
        )
    }

    /// The client adds and subtracts these numbers, and converts them to
    /// `Int`. A helper must not be able to make that overflow.
    @Test(arguments: [WireReader.maximumLine + 1, UInt64(Int64.max), UInt64.max])
    func lineNumbersAboveTheLimitThrow(line: UInt64) {
        let frames = [
            frame(firstLine: line), frame(endLine: line), frame(viewTop: line),
            frame(cursorLine: line), frame(rowLine: line)
        ]
        for message in frames {
            #expect(throws: WireError.invalidValue("line number")) { try decoded(message) }
        }
        let range = [WireLineRange(start: line, count: 1)]
        for message in [
            RowsMessage(
                snapshotSequence: 1, buffer: .normal, epoch: 0, final: true,
                records: [WireRowRecord(line: line, payload: [])]
            ),
            RowsMessage(snapshotSequence: 1, buffer: .normal, epoch: 0, final: true, confirmed: range),
            RowsMessage(snapshotSequence: 1, buffer: .normal, epoch: 0, final: true, unavailable: range)
        ] {
            #expect(throws: WireError.invalidValue("line number")) { try decoded(message) }
        }
        for message in [SearchResultMessage(found: true, line: line), SearchResultMessage(found: true, endLine: line)] {
            #expect(throws: WireError.invalidValue("line number")) { try decoded(message) }
        }
        #expect(throws: WireError.invalidValue("line number")) {
            try decoded(PromptResultMessage(found: true, line: line))
        }
    }

    @Test(arguments: [
        Int64(WireReader.maximumLine) + 1, -Int64(WireReader.maximumLine) - 1, Int64.max, Int64.min
    ])
    func kittyLinesOutsideTheLimitThrow(line: Int64) {
        #expect(throws: WireError.invalidValue("line number")) { try decoded(frame(kittyLine: line)) }
    }

    @Test func lineNumbersAtTheLimitDecode() throws {
        let limit = WireReader.maximumLine
        // An image that starts above the first line has a negative line.
        for kittyLine in [Int64(limit), -Int64(limit), -3] {
            let message = frame(
                firstLine: limit, endLine: limit, viewTop: limit, cursorLine: limit,
                rowLine: limit, kittyLine: kittyLine
            )
            #expect(try decoded(message) == message)
        }
        let result = SearchResultMessage(found: true, line: limit, endLine: limit)
        #expect(try decoded(result) == result)
        let prompt = PromptResultMessage(found: true, line: limit)
        #expect(try decoded(prompt) == prompt)
    }

    @Test func sessionInfoCandidatesCompatibilityAndBounds() throws {
        // Older helper (no trailing bytes): decodes with empty candidates.
        var oldWriter = WireWriter()
        oldWriter.svarint(123)
        oldWriter.string("zsh")
        oldWriter.bool(true)
        oldWriter.svarint(456)
        oldWriter.string("vim")
        oldWriter.string("/usr/bin/vim")
        oldWriter.bool(false)
        var oldReader = WireReader(oldWriter.bytes)
        let fromOld = try SessionInfoMessage(from: &oldReader)
        #expect(fromOld.shellPID == 123)
        #expect(fromOld.foreground == WireProcess(pid: 456, name: "vim", path: "/usr/bin/vim"))
        #expect(fromOld.candidates.isEmpty)

        // Older app ignoring trailing bytes: prefix through hasChildren matches.
        let withCandidates = SessionInfoMessage(
            shellPID: 123,
            shellName: "zsh",
            foreground: WireProcess(pid: 456, name: "vim", path: "/usr/bin/vim"),
            hasChildren: false,
            candidates: [
                ProcessFacts(pid: 456, startTime: 99, name: "vim", path: "/usr/bin/vim", argv0: "vim")
            ]
        )
        var newWriter = WireWriter()
        withCandidates.encode(to: &newWriter)
        #expect(newWriter.bytes.starts(with: oldWriter.bytes))
        #expect(newWriter.bytes.count > oldWriter.bytes.count)

        // Truncated trailing candidate bytes fail cleanly.
        for cut in (oldWriter.bytes.count + 1) ..< newWriter.bytes.count {
            var reader = WireReader(Array(newWriter.bytes.prefix(cut)))
            #expect(throws: WireError.self) {
                _ = try SessionInfoMessage(from: &reader)
            }
        }

        // Oversized strings bounded before encode round-trip cleanly.
        let multiByte = String(repeating: "é", count: 200) // 400 UTF-8 bytes
        let oversizedPath = "/" + String(repeating: "a", count: 5000)
        let bounded = ProcessFacts(
            pid: 77,
            startTime: 5,
            name: multiByte,
            path: oversizedPath,
            invokedPath: oversizedPath,
            argv0: multiByte,
            script: oversizedPath,
            pythonModule: multiByte
        ).boundedForWire()
        #expect(bounded.name.utf8.count <= ProcessFacts.maxShortStringBytes)
        #expect(bounded.name.utf8.count == 256) // 128 x 2-byte scalar
        #expect(bounded.argv0?.utf8.count == 256)
        #expect(bounded.pythonModule?.utf8.count == 256)
        #expect(bounded.path == nil)
        #expect(bounded.invokedPath == nil)
        #expect(bounded.script == nil)

        let msg = SessionInfoMessage(
            shellPID: 10,
            shellName: "zsh",
            foreground: nil,
            hasChildren: false,
            candidates: [bounded]
        )
        try roundTripAny(msg)

        // Raw unbounded strings exceeding limits fail decode with lengthTooLarge.
        let unbounded = SessionInfoMessage(
            shellPID: 10,
            shellName: "zsh",
            foreground: nil,
            hasChildren: false,
            candidates: [ProcessFacts(pid: 77, startTime: 5, name: String(repeating: "x", count: 300))]
        )
        var rawWriter = WireWriter()
        unbounded.encode(to: &rawWriter)
        var rawReader = WireReader(rawWriter.bytes)
        #expect(throws: WireError.lengthTooLarge(300)) {
            _ = try SessionInfoMessage(from: &rawReader)
        }

        // ProgramStatusMessage.foregroundGroup round-trips and defaults to 0 when omitted.
        let withGroup = ProgramStatusMessage(
            records: [WireProgramStatus(state: .working, app: "claude-code", reportTime: 7)],
            foregroundGroup: 4321
        )
        try roundTripAny(withGroup)
        let withoutGroup = ProgramStatusMessage(
            records: [WireProgramStatus(state: .working, app: "claude-code", reportTime: 7)]
        )
        var oldStatusWriter = WireWriter()
        withoutGroup.encode(to: &oldStatusWriter)
        var oldStatusReader = WireReader(oldStatusWriter.bytes)
        let decodedOldStatus = try ProgramStatusMessage(from: &oldStatusReader)
        #expect(decodedOldStatus.foregroundGroup == 0)
    }
}

struct SplitMix64 {
    var state: UInt64
    init(seed: UInt64) {
        state = seed
    }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
