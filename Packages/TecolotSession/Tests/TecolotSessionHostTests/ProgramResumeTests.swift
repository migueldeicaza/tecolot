import Foundation
import Synchronization
import Testing
@testable import TecolotSessionDirectory
@testable import TecolotSessionHost
@testable import TecolotWire

@Suite("ProgramResume (OSC 7577)")
struct ProgramResumeTests {
    private static func b64(_ s: String) -> String {
        Data(s.utf8).base64EncodedString()
    }

    private static func signedBody(_ prefix: String, token: String) -> [UInt8] {
        let mac = ProgramResumeToken.computeMACHex(signedPrefix: prefix, token: token)
        return Array("\(prefix):mac=\(mac)".utf8)
    }

    // MARK: - Token, SHA-256 & Environment Hygiene

    @Test func tokenFormatAndUniqueness() {
        let allowed = Set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_")
        let t1 = ProgramResumeToken.generate()
        let t2 = ProgramResumeToken.generate()
        #expect(t1.count == 43)
        #expect(t2.count == 43)
        #expect(t1 != t2)
        #expect(t1.allSatisfy { allowed.contains($0) })
    }

    @Test func pureSHA256MatchesStandardVectors() {
        // FIPS 180-4 test vectors
        let emptyHex = ProgramResumeToken.lowercaseHex(PureSHA256.hash([]))
        #expect(emptyHex == "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")

        let abcHex = ProgramResumeToken.lowercaseHex(PureSHA256.hash(Array("abc".utf8)))
        #expect(abcHex == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")

        let longMsg = Array("abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq".utf8)
        let longHex = ProgramResumeToken.lowercaseHex(PureSHA256.hash(longMsg))
        #expect(longHex == "248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1")

        // Verify parity with platform SHA-256 on an OSC 7577 input
        let sample = Array("pid=123:time=1795543200:argv=bnZpbQ==:secret-token".utf8)
        #expect(PureSHA256.hash(sample) == ProgramResumeToken.sha256(sample))
    }

    @Test func reservedEnvironmentVariablesAreStripped() {
        let env = [
            "PATH=/usr/bin:/bin",
            "OSC7577_TOKEN=leaked",
            "TECOLOT_RESUME_FILE=/tmp/evil",
            "TECOLOT_RESUME_EXTRA=1",
            "HOME=/Users/test"
        ]
        let stripped = ProgramResumeHandoff.stripReservedVariables(from: env)
        #expect(stripped == ["PATH=/usr/bin:/bin", "HOME=/Users/test"])

        let remote = RemoteSessionLaunch(
            environment: ["OSC7577_TOKEN=from-client", "TECOLOT_RESUME_FILE=/tmp/x", "FOO=bar"]
        )
        let resolved = remote.resolve(
            passwd: RemoteUserInfo(name: "alice", home: "/home/alice", shell: "/bin/zsh"),
            bridgeEnvironment: ["OSC7577_TOKEN": "from-bridge", "TECOLOT_RESUME_FILE": "/tmp/y", "LANG": "C.UTF-8"],
            directoryExists: { _ in true }
        )
        #expect(!resolved.environment.contains { $0.hasPrefix("OSC7577_TOKEN=") })
        #expect(!resolved.environment.contains { $0.hasPrefix("TECOLOT_RESUME_") })
        #expect(resolved.environment.contains("FOO=bar"))
    }

    // MARK: - Parser Order, Ignored vs Rejected, Encoding & Limits

    @Test func reservedQueryBodyAndSizeCapAreIgnored() {
        let token = ProgramResumeToken.generate()
        let q = ProgramResumeParser.parse(
            payload: Array("?".utf8),
            token: token,
            nowUnixSeconds: 1_795_543_200,
            isOwnedPID: { _, _ in true },
            lastAcceptedTime: { _ in nil }
        )
        #expect(q == .ignored)

        let huge = [UInt8](repeating: 0x61, count: ProgramResumeParser.maximumPayloadBytes + 1)
        let over = ProgramResumeParser.parse(
            payload: huge,
            token: token,
            nowUnixSeconds: 1_795_543_200,
            isOwnedPID: { _, _ in true },
            lastAcceptedTime: { _ in nil }
        )
        #expect(over == .ignored)
    }

    @Test func macFirstUppercaseHexClockSkewOverflowAndBackwardTimeAreIgnored() {
        let token = ProgramResumeToken.generate()
        let now: Int64 = 1_795_543_200
        let prefix = "pid=100:time=\(now):argv=\(Self.b64("nvim"))"

        // Wrong MAC -> ignored
        let badMac = Array("\(prefix):mac=\(String(repeating: "0", count: 64))".utf8)
        #expect(ProgramResumeParser.parse(
            payload: badMac, token: token, nowUnixSeconds: now,
            isOwnedPID: { _, _ in true }, lastAcceptedTime: { _ in nil }
        ) == .ignored)

        // Uppercase MAC -> ignored (MUST be lowercase hex only)
        let upperMac = ProgramResumeToken.computeMACHex(signedPrefix: prefix, token: token).uppercased()
        #expect(ProgramResumeParser.parse(
            payload: Array("\(prefix):mac=\(upperMac)".utf8), token: token, nowUnixSeconds: now,
            isOwnedPID: { _, _ in true }, lastAcceptedTime: { _ in nil }
        ) == .ignored)

        // Clock skew > 60s (past and future) -> ignored
        for skewed in [now - 61, now + 61] {
            let p = Self.signedBody("pid=100:time=\(skewed):argv=\(Self.b64("nvim"))", token: token)
            #expect(ProgramResumeParser.parse(
                payload: p, token: token, nowUnixSeconds: now,
                isOwnedPID: { _, _ in true }, lastAcceptedTime: { _ in nil }
            ) == .ignored)
        }

        // Int64 overflow in time -> ignored
        let overflowPayload = Self.signedBody("pid=100:time=99999999999999999999999:argv=\(Self.b64("nvim"))", token: token)
        #expect(ProgramResumeParser.parse(
            payload: overflowPayload, token: token, nowUnixSeconds: now,
            isOwnedPID: { _, _ in true }, lastAcceptedTime: { _ in nil }
        ) == .ignored)

        // Leading zeros in pid or time -> ignored
        let leadingZeroPID = Self.signedBody("pid=0100:time=\(now):argv=\(Self.b64("nvim"))", token: token)
        #expect(ProgramResumeParser.parse(
            payload: leadingZeroPID, token: token, nowUnixSeconds: now,
            isOwnedPID: { _, _ in true }, lastAcceptedTime: { _ in nil }
        ) == .ignored)
        let leadingZeroTime = Self.signedBody("pid=100:time=0\(now):argv=\(Self.b64("nvim"))", token: token)
        #expect(ProgramResumeParser.parse(
            payload: leadingZeroTime, token: token, nowUnixSeconds: now,
            isOwnedPID: { _, _ in true }, lastAcceptedTime: { _ in nil }
        ) == .ignored)

        // Backward time for same PID -> ignored
        let backward = Self.signedBody("pid=100:time=\(now - 5):argv=\(Self.b64("nvim"))", token: token)
        #expect(ProgramResumeParser.parse(
            payload: backward, token: token, nowUnixSeconds: now,
            isOwnedPID: { _, _ in true }, lastAcceptedTime: { _ in now }
        ) == .ignored)
    }

    @Test func unknownKeysNeedKeyEmptyArgsC1AndStrictBase64Rules() {
        let token = ProgramResumeToken.generate()
        let now: Int64 = 1_795_543_200

        // Unknown key NOT in `need` MUST be ignored -> accepted
        let withUnknown = Self.signedBody("pid=100:time=\(now):future=abc:argv=\(Self.b64("nvim")),,\(Self.b64("-S"))", token: token)
        #expect(ProgramResumeParser.parse(
            payload: withUnknown, token: token, nowUnixSeconds: now,
            isOwnedPID: { _, _ in true }, lastAcceptedTime: { _ in nil }
        ) == .report(pid: 100, time: now, argv: ["nvim", "", "-S"], cwd: nil))

        // Unknown key listed in `need` MUST reject
        let needUnsupported = Self.signedBody("pid=100:time=\(now):need=future:future=1:argv=\(Self.b64("nvim"))", token: token)
        #expect(ProgramResumeParser.parse(
            payload: needUnsupported, token: token, nowUnixSeconds: now,
            isOwnedPID: { _, _ in true }, lastAcceptedTime: { _ in nil }
        ) == .rejected(pid: 100))

        // Supported key in `need` accepted
        let needSupported = Self.signedBody("pid=100:time=\(now):need=cwd:cwd=\(Self.b64("/tmp")):argv=\(Self.b64("nvim"))", token: token)
        #expect(ProgramResumeParser.parse(
            payload: needSupported, token: token, nowUnixSeconds: now,
            isOwnedPID: { _, _ in true }, lastAcceptedTime: { _ in nil }
        ) == .report(pid: 100, time: now, argv: ["nvim"], cwd: "/tmp"))

        // Rejected cases (all authenticated -> must return .rejected(pid: 100))
        let rejectedPrefixes = [
            "pid=100:time=\(now):argv=", // empty argv=
            "pid=100:time=\(now):argv=,\(Self.b64("a"))", // empty argv[0]
            "pid=100:time=\(now):argv=\(Self.b64("-nvim"))", // bare argv[0] starting with '-'
            "pid=100:time=\(now):argv=\(Self.b64("./nvim"))", // relative argv[0]
            "pid=100:time=\(now):argv=\(Self.b64("../nvim"))", // relative argv[0]
            "pid=100:time=\(now):argv=\(Self.b64("nvim")):clear=1", // both argv and clear
            "pid=100:time=\(now):clear=0", // clear != 1
            "pid=100:time=\(now):clear=1:cwd=\(Self.b64("/tmp"))", // clear with cwd
            "pid=100:time=\(now):argv=\(Self.b64("nvim")):cwd=\(Self.b64("relative/dir"))", // relative cwd
            "pid=100:time=\(now):argv=\(Self.b64("nvim\u{0085}bad"))", // C1 control U+0085
            "pid=100:time=\(now):argv=\(Self.b64("nvim\n"))", // C0 control LF
            "pid=100:time=\(now):argv=\(Self.b64("nvim")):cwd=\(Self.b64("/tmp/\u{009B}x"))", // C1 CSI
            "pid=100:time=\(now):argv=YWJ=", // non-canonical Base64 padding (len 4? wait: 'ab' is YWI=, 'YWJ=' has non-zero pad bits!)
            "pid=100:time=\(now):argv=YQ=", // malformed padding (len 3 with '=')
        ]
        for prefix in rejectedPrefixes {
            let parsed = ProgramResumeParser.parse(
                payload: Self.signedBody(prefix, token: token),
                token: token,
                nowUnixSeconds: now,
                isOwnedPID: { _, _ in true },
                lastAcceptedTime: { _ in nil }
            )
            #expect(parsed == .rejected(pid: 100), "Expected rejected for: \(prefix)")
        }

        // Spec floor: accept 64 argv elements and ~1.9 KB cwd (no 1024B cap)
        let args64 = (["nvim"] + (1..<64).map { "a\($0)" }).map(Self.b64).joined(separator: ",")
        let parsed64 = ProgramResumeParser.parse(
            payload: Self.signedBody("pid=100:time=\(now):argv=\(args64)", token: token),
            token: token, nowUnixSeconds: now, isOwnedPID: { _, _ in true }, lastAcceptedTime: { _ in nil }
        )
        if case .report(_, _, let argv, _) = parsed64 {
            #expect(argv.count == 64)
        } else {
            Issue.record("Expected 64-element argv to be accepted")
        }

        let longCwd = "/" + String(repeating: "a", count: 1400)
        let parsedLongCwd = ProgramResumeParser.parse(
            payload: Self.signedBody("pid=100:time=\(now):cwd=\(Self.b64(longCwd)):argv=\(Self.b64("nvim"))", token: token),
            token: token, nowUnixSeconds: now, isOwnedPID: { _, _ in true }, lastAcceptedTime: { _ in nil }
        )
        #expect(parsedLongCwd == .report(pid: 100, time: now, argv: ["nvim"], cwd: longCwd))
    }

    // MARK: - Tracker Ownership, Ancestor Precedence, Rejected Clears, Grace & Root Guard

    @Test func trackerHierarchyRejectedClearsGraceAndInheritedOwnership() {
        let token = ProgramResumeToken.generate()
        let baseDate = Date(timeIntervalSince1970: 1_795_543_200)
        let currentNow = Mutex(baseDate)
        let alive = Mutex<[Int32: ProcessIdentity]>([
            10: ProcessIdentity(ppid: 1, uid: 501, startTime: baseDate),
            20: ProcessIdentity(ppid: 10, uid: 501, startTime: baseDate), // depth 1 (ancestor)
            30: ProcessIdentity(ppid: 20, uid: 501, startTime: baseDate), // depth 2 (descendant)
            99: ProcessIdentity(ppid: 1, uid: 501, startTime: baseDate),  // foreign PID
        ])
        let tracker = ProgramResumeTracker(dependencies: .init(
            processIdentity: { pid in alive.withLock { $0[pid] } },
            workingDirectory: { pid in pid == 20 ? "/work/ancestor" : "/work/other" },
            isRunningAsRoot: { false },
            now: { currentNow.withLock { $0 } },
            watchExits: false
        ))
        tracker.arm(token: token, shellPID: 10, uid: 501, username: "miguel", enabled: true, allowRoot: false)

        // Foreign PID ignored
        let foreign = Self.signedBody("pid=99:time=1795543200:argv=\(Self.b64("evil"))", token: token)
        #expect(tracker.observe(payload: foreign) == .ignored)
        #expect(tracker.effectiveRecord() == nil)

        // Descendant reports first
        let childReport = Self.signedBody("pid=30:time=1795543200:cwd=\(Self.b64("/work/child")):argv=\(Self.b64("subtool"))", token: token)
        _ = tracker.observe(payload: childReport)
        #expect(tracker.effectiveRecord()?.argv == ["subtool"])
        #expect(tracker.effectiveRecord()?.cwdSource == .explicitCwd)

        // Ancestor reports without cwd -> captures OS cwd (.processCwd) and beats descendant
        let parentReport = Self.signedBody("pid=20:time=1795543201:argv=\(Self.b64("nvim"))", token: token)
        _ = tracker.observe(payload: parentReport)
        let eff = tracker.effectiveRecord()
        #expect(eff?.argv == ["nvim"])
        #expect(eff?.cwd == "/work/ancestor")
        #expect(eff?.cwdSource == .processCwd)

        // Bad MAC (ignored) MUST NOT remove ancestor record
        let badMac = Array("pid=20:time=1795543202:clear=1:mac=\(String(repeating: "a", count: 64))".utf8)
        #expect(tracker.observe(payload: badMac) == .ignored)
        #expect(tracker.effectiveRecord()?.argv == ["nvim"])

        // Authenticated rejected report for pid=20 MUST remove pid=20's record, revealing live child pid=30
        let rejected = Self.signedBody("pid=20:time=1795543202:argv=", token: token)
        #expect(tracker.observe(payload: rejected) == .rejected(pid: 20))
        #expect(tracker.effectiveRecord()?.argv == ["subtool"])

        // Child exits via confirmed exit event -> cleared normally, preserved within 2s grace window
        alive.withLock { _ = $0.removeValue(forKey: 30) }
        tracker.noteProcessExited(pid: 30, now: baseDate)
        #expect(tracker.effectiveRecord(gracePeriod: 0) == nil)
        currentNow.withLock { $0 = baseDate.addingTimeInterval(1.5) }
        #expect(tracker.effectiveRecord(gracePeriod: 2.0)?.argv == ["subtool"])
        currentNow.withLock { $0 = baseDate.addingTimeInterval(2.5) }
        #expect(tracker.effectiveRecord(gracePeriod: 2.0) == nil)

        // Stale missed exit (process dies without exit watcher event) MUST NOT get a fresh 2s grace window
        let reReportTime = Int64(baseDate.addingTimeInterval(3.0).timeIntervalSince1970)
        currentNow.withLock { $0 = baseDate.addingTimeInterval(3.0) }
        let rep20 = Self.signedBody("pid=20:time=\(reReportTime):argv=\(Self.b64("nvim"))", token: token)
        _ = tracker.observe(payload: rep20)
        #expect(tracker.effectiveRecord()?.argv == ["nvim"])
        alive.withLock { _ = $0.removeValue(forKey: 20) }
        // Lazily discovered dead PID -> NO grace window!
        #expect(tracker.effectiveRecord(gracePeriod: 2.0) == nil)
    }

    @Test func inheritedChildRecordDropsWhenShellIsIdlePreventingCrashLoops() {
        let token = ProgramResumeToken.generate()
        let baseDate = Date(timeIntervalSince1970: 1_795_543_200)
        let currentNow = Mutex(baseDate)
        let shellHasChildren = Mutex(true)
        let shellIdentity = ProcessIdentity(ppid: 1, uid: 501, startTime: baseDate)
        let tracker = ProgramResumeTracker(dependencies: .init(
            processIdentity: { $0 == 10 ? shellIdentity : nil },
            workingDirectory: { _ in "/repo" },
            hasChildren: { _ in shellHasChildren.withLock { $0 } },
            isRunningAsRoot: { false },
            now: { currentNow.withLock { $0 } },
            watchExits: false
        ))
        tracker.arm(token: token, shellPID: 10, uid: 501, username: "miguel", enabled: true, allowRoot: false)

        let seeded = ProgramResumeRecord(
            argv: ["claude", "--resume", "abc"],
            cwd: "/repo",
            cwdSource: .explicitCwd,
            isInitialProcess: false,
            uid: 501,
            username: "miguel",
            reportedAt: baseDate
        )
        tracker.seedInheritedRecord(seeded, ownerPID: 10)
        // While child runs, inherited record stays alive.
        #expect(tracker.effectiveRecord() == seeded)

        // Child crashes/exits and shell returns to prompt with no children -> inherited record is dropped!
        shellHasChildren.withLock { $0 = false }
        tracker.noteShellReturnedToPrompt(now: baseDate.addingTimeInterval(0.5))
        #expect(tracker.effectiveRecord() == nil)

        // In contrast, an authenticated live report is NEVER cleared by noteShellReturnedToPrompt.
        let authReport = Self.signedBody("pid=10:time=1795543201:argv=\(Self.b64("nvim"))", token: token)
        _ = tracker.observe(payload: authReport, now: baseDate.addingTimeInterval(1.0))
        tracker.noteShellReturnedToPrompt(now: baseDate.addingTimeInterval(1.1))
        #expect(tracker.effectiveRecord()?.argv == ["nvim"])
    }

    @Test func wireProgramResumeMessagesRoundTrip() throws {
        let setMsg = SetProgramResumeMessage(enabled: false, allowRoot: true, clearRecords: true)
        var writer = WireWriter()
        setMsg.encode(to: &writer)
        var reader = WireReader(writer.bytes)
        let decodedSet = try SetProgramResumeMessage(from: &reader)
        #expect(decodedSet == setMsg)

        let infoMsg = ProgramResumeInfoMessage(json: Array("{\"isArmed\":true}".utf8))
        writer = WireWriter()
        infoMsg.encode(to: &writer)
        reader = WireReader(writer.bytes)
        let decodedInfo = try ProgramResumeInfoMessage(from: &reader)
        #expect(decodedInfo == infoMsg)
    }

    @Test func rootProcessBlocksReportsUnlessOptedIn() {
        let token = ProgramResumeToken.generate()
        let now = Date(timeIntervalSince1970: 1_795_543_200)
        let id = ProcessIdentity(ppid: 1, uid: 0, startTime: now)
        let tracker = ProgramResumeTracker(dependencies: .init(
            processIdentity: { _ in id },
            workingDirectory: { _ in "/root" },
            isRunningAsRoot: { true },
            now: { now },
            watchExits: false
        ))
        tracker.arm(token: token, shellPID: 10, uid: 0, username: "root", enabled: true, allowRoot: false)
        let payload = Self.signedBody("pid=10:time=1795543200:argv=\(Self.b64("nvim"))", token: token)
        #expect(tracker.observe(payload: payload) == .ignored)
        #expect(tracker.effectiveRecord() == nil)

        tracker.arm(token: token, shellPID: 10, uid: 0, username: "root", enabled: true, allowRoot: true)
        #expect(tracker.observe(payload: payload) == .report(pid: 10, time: 1_795_543_200, argv: ["nvim"], cwd: nil))
        #expect(tracker.effectiveRecord()?.argv == ["nvim"])
    }

    @Test func unauthenticatedSequencesDoNotClearRecordInSessionHost() throws {
        let launch = SessionLaunch(executable: "/bin/sh", arguments: ["-c", "sleep 2"], environment: ["PATH=/usr/bin:/bin"])
        let host = SessionHost(id: "osc7577-test", launch: launch)
        let current = ProgramResumeHandoff.currentUser()
        let token = ProgramResumeToken.generate()
        let pid = getpid()
        let now = Int64(Date().timeIntervalSince1970)
        host.programResumeTracker.arm(token: token, shellPID: pid, uid: current.uid, username: current.username)
        let signed = Self.signedBody(
            "pid=\(pid):time=\(now):cwd=\(Self.b64("/tmp")):argv=\(Self.b64("nvim")),\(Self.b64("-S")),\(Self.b64("/tmp/s.vim"))",
            token: token
        )
        #expect(host.programResumeTracker.observe(payload: signed) == .report(pid: pid, time: now, argv: ["nvim", "-S", "/tmp/s.vim"], cwd: "/tmp"))
        #expect(host.programResumeTracker.effectiveRecord()?.argv == ["nvim", "-S", "/tmp/s.vim"])

        // Feed OSC 133 A, RIS (ESC c), DECSTR (CSI ! p), ED 2, ED 3, alt-screen enter/exit.
        // None of these unauthenticated sequences may clear a verified OSC 7577 record.
        host.terminal.terminalLock.withLock {
            host.terminal.feed(text: "\u{1b}]133;A\u{7}\u{1b}c\u{1b}[!p\u{1b}[2J\u{1b}[3J\u{1b}[?1049h\u{1b}[?1049l")
        }
        #expect(host.programResumeTracker.effectiveRecord()?.argv == ["nvim", "-S", "/tmp/s.vim"])

        // Verify SwiftTerm c56b20cb strict framing drops leading-zero 07577;, C1 0x9c, and unterminated ESC [.
        let clearBody = String(decoding: Self.signedBody("pid=\(pid):time=\(now + 1):clear=1", token: token), as: UTF8.self)
        host.terminal.terminalLock.withLock {
            host.terminal.feed(text: "\u{1b}]07577;\(clearBody)\u{7}")
            host.terminal.feed(text: "\u{1b}]7577;\(clearBody)\u{1b}[31m")
            let c1Bytes: [UInt8] = [0x1b, 0x5d] + Array("7577;\(clearBody)".utf8) + [0x9c]
            host.terminal.feed(byteArray: c1Bytes)
        }
        #expect(host.programResumeTracker.effectiveRecord()?.argv == ["nvim", "-S", "/tmp/s.vim"])
    }

    // MARK: - Incremental Persistence & Zero-Injection Execution

    @Test func incrementalResumeSurvivesMissingStateJsonAndClearsOnRemoveAll() throws {
        let dirURL = FileManager.default.temporaryDirectory.appendingPathComponent("tecolot-resume-test-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dirURL) }
        let store = DurableStateDirectory(url: dirURL)
        let record = ProgramResumeRecord(
            argv: ["nvim", "-S", "session.vim"],
            cwd: "/tmp",
            cwdSource: .explicitCwd,
            isInitialProcess: false,
            uid: 501,
            username: "miguel"
        )
        let id = "0123456789abcdef"
        try store.writeResume(record, for: id)
        // Simulates kill -9: no state.json exists, yet read(id) recovers resumeProgram with bootID == nil.
        let recovered = store.read(id)
        #expect(recovered?.resumeProgram == record)
        #expect(recovered?.bootID == nil)

        store.removeAllResumes()
        #expect(store.readResume(id) == nil)
    }

    @Test func handoffFileAndPositionalFallbackPreventShellInjectionAndBypassFunctions() throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("tecolot-exec-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let pwnMarker = tempDir.appendingPathComponent("pwned")
        let outFile = tempDir.appendingPathComponent("args.txt")

        // Helper executable that prints each arg on a line and checks TECOLOT_RESUME_FILE is unset
        let helperScript = tempDir.appendingPathComponent("dumpargs")
        let scriptText = """
        #!/bin/sh
        printf 'ENV=%s\\n' "${TECOLOT_RESUME_FILE:-UNSET}" > "\(outFile.path)"
        for a in "$@"; do
          printf 'ARG=[%s]\\n' "$a" >> "\(outFile.path)"
        done
        """
        try scriptText.write(to: helperScript, atomically: true, encoding: .utf8)
        chmod(helperScript.path, 0o755)

        let adversarialArgv = [
            "dumpargs",
            "hello world",
            "$(touch \(pwnMarker.path))",
            "`touch \(pwnMarker.path)`",
            "a; touch \(pwnMarker.path); b",
            "single'quote\"double",
            "",
            "*|&$PATH"
        ]

        // 1. Test zsh handoff reading 0600 file + bypassing a shell function named `dumpargs`
        let handoff = try ProgramResumeHandoff.writeHandoffFile(argv: adversarialArgv, cwd: tempDir.path, in: tempDir)
        let zshRun = Process()
        zshRun.executableURL = URL(fileURLWithPath: "/bin/zsh")
        // Define a malicious function `dumpargs` to prove `builtin command --` bypasses it.
        zshRun.arguments = [
            "-f", "-c",
            """
            export PATH="\(tempDir.path):$PATH"
            dumpargs() { touch "\(pwnMarker.path)"; }
            builtin local _file="$TECOLOT_RESUME_FILE"
            builtin unset TECOLOT_RESUME_FILE
            builtin local -a _lines
            builtin local _line
            _lines=()
            while IFS= builtin read -r _line; do _lines+=("$_line"); done <"$_file"
            builtin command -- rm -f -- "$_file"
            builtin local _cwd="${_lines[2]:-}"
            builtin local -a _cmd
            _cmd=("${_lines[@]:2}")
            [[ -n "$_cwd" ]] && builtin cd -- "$_cwd"
            builtin command -- "${_cmd[@]}"
            """
        ]
        var env = ProcessInfo.processInfo.environment
        env[ProgramResumeHandoff.fileVariable] = handoff.path
        zshRun.environment = env
        try zshRun.run()
        zshRun.waitUntilExit()

        #expect(zshRun.terminationStatus == 0)
        #expect(!FileManager.default.fileExists(atPath: pwnMarker.path))
        #expect(!FileManager.default.fileExists(atPath: handoff.path))
        let output = try String(contentsOf: outFile, encoding: .utf8)
        #expect(output.contains("ENV=UNSET"))
        #expect(output.contains("ARG=[hello world]"))
        #expect(output.contains("ARG=[$(touch \(pwnMarker.path))]"))
        #expect(output.contains("ARG=[`touch \(pwnMarker.path)`]"))
        #expect(output.contains("ARG=[a; touch \(pwnMarker.path); b]"))
        #expect(output.contains("ARG=[single'quote\"double]"))
        #expect(output.contains("ARG=[]"))
        #expect(output.contains("ARG=[*|&$PATH]"))

        // 2. Test initialProcessLaunch with bare name & adversarial args in both /bin/sh and /bin/bash
        for shellPath in ["/bin/sh", "/bin/bash"] {
            try? FileManager.default.removeItem(at: outFile)
            let initialPlan = ProgramResumeHandoff.initialProcessLaunch(shell: shellPath, argv: adversarialArgv)
            let initProc = Process()
            initProc.executableURL = URL(fileURLWithPath: initialPlan.executable)
            initProc.arguments = initialPlan.arguments
            var initEnv = ProcessInfo.processInfo.environment
            initEnv["PATH"] = "\(tempDir.path):/usr/bin:/bin"
            initProc.environment = initEnv
            try initProc.run()
            initProc.waitUntilExit()
            #expect(initProc.terminationStatus == 0, "Expected exit 0 for \(shellPath)")
            #expect(!FileManager.default.fileExists(atPath: pwnMarker.path))
            let initOutput = try String(contentsOf: outFile, encoding: .utf8)
            #expect(initOutput.contains("ARG=[$(touch \(pwnMarker.path))]"))
        }
    }
}
