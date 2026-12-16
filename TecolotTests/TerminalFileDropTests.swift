import AppKit
import Darwin
@testable import SwiftTerm
import Testing
@testable import Tecolot
import TecolotSessionClient
import TecolotTransport
import TecolotWire

@MainActor
struct TerminalFileDropTests {
    @Test func droppedFilesPreserveOrderAndUsePaths() throws {
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        let urls = [
            URL(fileURLWithPath: "/tmp/My document.txt"),
            URL(fileURLWithPath: "/tmp/folder", isDirectory: true),
        ]
        #expect(pasteboard.writeObjects(urls as [NSURL]))
        #expect(TerminalFileDrop.hasFileURLs(in: pasteboard))
        #expect(TerminalFileDrop.text(from: pasteboard, dialect: .zsh) == "'/tmp/My document.txt' /tmp/folder ")
        #expect(TerminalFileDrop.text(from: pasteboard, dialect: .nushell) == "\"/tmp/My document.txt\" /tmp/folder ")
    }

    @Test func acceptsLegacyFilenamesPublicURLFileURLsAndFileReferenceURLs() throws {
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }

        // Legacy NSFilenamesPboardType (used by Terminal.app and older/cross-platform drag sources).
        pasteboard.declareTypes([TerminalFileDrop.filenamesPasteboardType], owner: nil)
        #expect(pasteboard.setPropertyList(
            ["/tmp/first file.txt", "/tmp/second.txt"],
            forType: TerminalFileDrop.filenamesPasteboardType
        ))
        #expect(TerminalFileDrop.hasFileURLs(in: pasteboard))
        #expect(TerminalFileDrop.text(from: pasteboard, dialect: .zsh) == "'/tmp/first file.txt' /tmp/second.txt ")

        // File URL provided under public.url.
        pasteboard.clearContents()
        let urlItem = NSPasteboardItem()
        #expect(urlItem.setString(URL(fileURLWithPath: "/tmp/via url.txt").absoluteString, forType: .URL))
        #expect(pasteboard.writeObjects([urlItem]))
        #expect(TerminalFileDrop.hasFileURLs(in: pasteboard))
        #expect(TerminalFileDrop.text(from: pasteboard, dialect: .zsh) == "'/tmp/via url.txt' ")

        // Finder file-reference URL (file:///.file/id=...) resolves to its POSIX path.
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("ref file.txt")
        try Data().write(to: file)
        let referenceURL = try #require(NSURL(fileURLWithPath: file.path).fileReferenceURL() as NSURL?)
        #expect(referenceURL.isFileReferenceURL())
        pasteboard.clearContents()
        let refItem = NSPasteboardItem()
        #expect(refItem.setString(try #require(referenceURL.absoluteString), forType: .fileURL))
        #expect(pasteboard.writeObjects([refItem]))
        #expect(TerminalFileDrop.hasFileURLs(in: pasteboard))
        let resolvedPath = try #require(referenceURL.filePathURL?.path)
        let expected = try #require(TerminalFileDrop.shellQuotedPath(resolvedPath, dialect: .zsh)) + " "
        #expect(TerminalFileDrop.text(from: pasteboard, dialect: .zsh) == expected)
    }

    @Test func rejectsTextAndWebURLs() throws {
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        for dialect in TerminalShellDialect.allCases {
            #expect(TerminalFileDrop.text(from: pasteboard, dialect: dialect) == nil)
        }
        #expect(!TerminalFileDrop.hasFileURLs(in: pasteboard))
        pasteboard.setString("/tmp/not-a-file-drop", forType: .string)
        #expect(!TerminalFileDrop.hasFileURLs(in: pasteboard))
        #expect(TerminalFileDrop.text(from: pasteboard, dialect: .zsh) == nil)
        pasteboard.clearContents()
        let url = try #require(URL(string: "https://example.com/file.txt"))
        pasteboard.writeObjects([url as NSURL])
        #expect(!TerminalFileDrop.hasFileURLs(in: pasteboard))
        #expect(TerminalFileDrop.text(from: pasteboard, dialect: .unknown) == nil)
    }

    @Test(arguments: TerminalShellDialect.allCases)
    func rejectsNULAndNeverEmitsTerminalControls(dialect: TerminalShellDialect) throws {
        #expect(TerminalFileDrop.shellQuotedPath("/tmp/a\0b", dialect: dialect) == nil)
        let controls = String(String.UnicodeScalarView((1...31).map {
            Unicode.Scalar($0)!
        })) + "\u{7f}"
        let quoted = try #require(TerminalFileDrop.shellQuotedPath(controls, dialect: dialect))
        #expect(!quoted.unicodeScalars.contains {
            $0.value < 32 || $0.value == 127
        })
        #expect(TerminalFileDrop.shellQuotedPath("/tmp/abc-XYZ_012.txt:dir", dialect: dialect) == "/tmp/abc-XYZ_012.txt:dir")
    }

    @Test func controlEscapesHaveFixedWidthAndUseTheSelectedDialect() {
        #expect(TerminalFileDrop.shellQuotedPath("a\u{1}fb", dialect: .bash) == "'a'$'\\x01''fb'")
        #expect(TerminalFileDrop.shellQuotedPath("a\u{1}fb", dialect: .zsh) == "'a'$'\\x01''fb'")
        #expect(TerminalFileDrop.shellQuotedPath("a\u{1}fb", dialect: .fish) == "'a'\\x01'fb'")
        #expect(TerminalFileDrop.shellQuotedPath("a\u{1}fb", dialect: .nushell) == "\"a\\u{01}fb\"")
        #expect(TerminalFileDrop.shellQuotedPath("a\u{1}fb", dialect: .elvish) == "\"a\\x01fb\"")
    }

    @Test func nushellQuotesMultiDotComponents() {
        for path in ["/tmp/.../file", "/tmp/..../file", "/tmp/...", ".../file", "..."] {
            #expect(TerminalFileDrop.shellQuotedPath(path, dialect: .nushell) == "\"" + path + "\"")
            #expect(TerminalFileDrop.shellQuotedPath(path, dialect: .zsh) == path)
        }
        for path in ["/tmp/./file", "/tmp/../file", "/tmp/...file", "/tmp/file...", "/tmp/a...b"] {
            #expect(TerminalFileDrop.shellQuotedPath(path, dialect: .nushell) == path)
        }
    }

    @Test func unknownDestinationUsesGhosttyPrintableEscaping() {
        #expect(TerminalFileDrop.shellQuotedPath(
            #"/tmp/ \()[]{}<>"'`!#$&;|*?~=:,é🦉"#, dialect: .unknown
        ) == ##"/tmp/\ \\\(\)\[\]\{\}\<\>\"\'\`\!\#\$\&\;\|\*\?~=:,é🦉"##)
        #expect(TerminalFileDrop.shellQuotedPath(
            "/tmp/line\n\t\r\u{1b}[201~\u{7f}", dialect: .unknown
        ) == ##"/tmp/line\\x0a\\x09\\x0d\\x1b\[201~\\x7f"##)
    }

    @Test(arguments: ShellFixture.installedCases)
    func shellReceivesExactFilenames(shell: ShellFixture) async throws {
        let paths = [
            "", "/tmp/plain.txt", "/tmp/two words", "/tmp/it's a file",
            "/tmp/.../file", "/tmp/..../file", "/tmp/...", ".../file", "...",
            #"/tmp/"quotes" and \\slashes\\\'"#,
            #"/tmp/$(echo injected);`echo bad`&|<>*?[]{}!#~"#,
            "/tmp/café 🦉.txt", "/tmp/cafe\u{301} 🦉.txt", "/tmp/中文",
            "/tmp/line\nbreak\r\ttab", "/tmp/\u{1b}[200~\u{1b}[201~end",
        ] + (1...31).map {
            "/tmp/control" + String(Unicode.Scalar($0)!) + "aF09"
        }
            + ["/tmp/control\u{7f}aF09"]
        try await assertRoundTrip(paths, shell: shell)
    }

    @Test(arguments: ShellFixture.installedCases)
    func injectionNamesRemainOneArgumentAndCannotCreateAMarker(shell: ShellFixture) async throws {
        // Keep the exact reported filename as its own command: no extra output
        // and exactly one argument are allowed.
        try await assertRoundTrip(["'; echo INJECTED; #"], shell: shell)
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let marker = directory.appendingPathComponent("INJECTED")
        let paths = [
            "'; /usr/bin/touch \(marker.path); #",
            "\"; /usr/bin/touch \(marker.path); #",
            "$(/usr/bin/touch \(marker.path))",
            "`/usr/bin/touch \(marker.path)`",
            "(/usr/bin/touch \(marker.path))",
        ]
        try await assertRoundTrip(paths, shell: shell)
        #expect(!FileManager.default.fileExists(atPath: marker.path))
    }

    @Test(arguments: TerminalShellDialect.allCases, [false, true])
    func dropRoutesToCurrentShellAndPreservesPasteFraming(
        dialect: TerminalShellDialect, bracketed: Bool
    ) async throws {
        let terminal = AppTerminalView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
        let inspector = StubProcessInspector()
        inspector.paths[101] = executablePath(for: dialect)
        terminal.fileDropShellResolver = TerminalShellResolver(processInspector: inspector)
        let receiver = PasteReceiver()
        terminal.terminalDelegate = receiver
        terminal.withTerminal {
            $0.feed(text: bracketed ? "\u{1b}[?2004h" : "\u{1b}[?2004l")
        }
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        let urls = [URL(fileURLWithPath: "/tmp/a'b\\c\n"), URL(fileURLWithPath: "/tmp/second file")]
        pasteboard.writeObjects(urls as [NSURL])
        #expect(TerminalFileDrop.hasFileURLs(in: pasteboard))
        #expect(inspector.descriptors.isEmpty)
        #expect(terminal.insertDroppedFiles(from: pasteboard))
        #expect(inspector.descriptors == [terminal.process.childfd])
        #expect(inspector.processIDs == [101])
        let expected = try #require(TerminalFileDrop.text(from: pasteboard, dialect: dialect))
        let framed = bracketed ? "\u{1b}[200~" + expected + "\u{1b}[201~" : expected
        try await waitUntil("paste was not delivered") {
            !receiver.data.isEmpty
        }
        #expect(receiver.data == Data(framed.utf8))

        // The next drop must see a changed executable even with the same PID.
        receiver.data = Data()
        inspector.paths[101] = "/opt/bin/nu"
        #expect(terminal.insertDroppedFiles(from: pasteboard))
        #expect(inspector.processIDs == [101, 101])
        let next = try #require(TerminalFileDrop.text(from: pasteboard, dialect: .nushell))
        try await waitUntil("second paste was not delivered") {
            !receiver.data.isEmpty
        }
        #expect(receiver.data == Data((bracketed ? "\u{1b}[200~" + next + "\u{1b}[201~" : next).utf8))
    }

    @Test func droppingFilesFocusesTheDestinationPane() throws {
        let workspace = TerminalPaneWorkspace(startsProcesses: false)
        let firstController = try #require(workspace.focusedController)
        workspace.split(firstController, orientation: .vertical)
        let secondController = try #require(workspace.focusedController)
        let hostView = TerminalPaneHostView(workspace: workspace)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 600, height: 400),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        window.contentView = hostView
        hostView.synchronize(revision: workspace.revision)
        hostView.layoutSubtreeIfNeeded()
        let firstTerminal = try #require(firstController.terminal as? AppTerminalView)
        let secondTerminal = try #require(secondController.terminal as? AppTerminalView)
        for type in TerminalFileDrop.draggedTypes {
            #expect(firstTerminal.registeredDraggedTypes.contains(type))
        }
        #expect(window.makeFirstResponder(secondTerminal))
        secondController.didBecomeFocused()
        let inspector = StubProcessInspector()
        firstTerminal.fileDropShellResolver = TerminalShellResolver(processInspector: inspector)

        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        #expect(!firstTerminal.insertDroppedFiles(from: pasteboard))
        #expect(inspector.descriptors.isEmpty)
        #expect(workspace.focusedController === secondController)
        pasteboard.writeObjects([URL(fileURLWithPath: "/tmp/file.txt") as NSURL])
        #expect(firstTerminal.insertDroppedFiles(from: pasteboard))
        #expect(window.firstResponder === firstTerminal)
        #expect(workspace.focusedController === firstController)
        #expect(TerminalSessionRegistry.shared.controller(for: window) === firstController)
    }

    @Test func hoverOnlyChecksFileURLsAndCopyPermission() {
        let terminal = AppTerminalView(frame: .zero)
        let inspector = StubProcessInspector()
        terminal.fileDropShellResolver = TerminalShellResolver(processInspector: inspector)
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        let drag = FileDraggingInfo(pasteboard: pasteboard)
        #expect(terminal.draggingEntered(drag).isEmpty)
        pasteboard.writeObjects([URL(fileURLWithPath: "/tmp/file.txt") as NSURL])
        #expect(terminal.draggingEntered(drag) == .copy)
        #expect(terminal.draggingUpdated(drag) == .copy)
        #expect(terminal.prepareForDragOperation(drag))
        #expect(inspector.descriptors.isEmpty)
        drag.draggingSourceOperationMask = .generic
        #expect(terminal.draggingEntered(drag) == .generic)
        #expect(terminal.draggingUpdated(drag) == .generic)
        #expect(terminal.prepareForDragOperation(drag))
        #expect(inspector.descriptors.isEmpty)
        drag.draggingSourceOperationMask = .move
        #expect(terminal.draggingUpdated(drag).isEmpty)
        #expect(!terminal.prepareForDragOperation(drag))
        #expect(!terminal.performDragOperation(drag))
        #expect(inspector.descriptors.isEmpty)
    }

    @Test func containerForwardsFileDropsToTerminal() async throws {
        let terminal = AppTerminalView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        let inspector = StubProcessInspector()
        inspector.paths[101] = "/bin/zsh"
        terminal.fileDropShellResolver = TerminalShellResolver(processInspector: inspector)
        let receiver = PasteReceiver()
        terminal.terminalDelegate = receiver
        let container = TerminalSessionContainerView(terminal: terminal, padding: 12, top: 12)
        for type in TerminalFileDrop.draggedTypes {
            #expect(container.registeredDraggedTypes.contains(type))
        }
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        pasteboard.writeObjects([URL(fileURLWithPath: "/tmp/padded drop.txt") as NSURL])
        let drag = FileDraggingInfo(pasteboard: pasteboard)
        #expect(container.draggingEntered(drag) == .copy)
        #expect(container.prepareForDragOperation(drag))
        #expect(container.performDragOperation(drag))
        try await waitUntil("container did not forward dropped file paste") {
            !receiver.data.isEmpty
        }
        #expect(receiver.data == Data("'/tmp/padded drop.txt' ".utf8))
    }

    @Test func localPersistentPaneAcceptsFilenameDropsAndRemoteRejectsInsert() async throws {
        let controller = TerminalSessionController(startsProcess: false)
        controller.persistentShellPID = 202
        let (server, session, view) = try await makeConnectedPersistentView(controller: controller)
        defer {
            session.close()
            server.close()
            controller.terminate()
        }

        for type in TerminalFileDrop.draggedTypes {
            #expect(view.registeredDraggedTypes.contains(type))
        }

        let inspector = StubProcessInspector()
        inspector.paths[202] = "/opt/homebrew/bin/nu"
        view.fileDropShellResolver = TerminalShellResolver(processInspector: inspector)

        var pasted: [String] = []
        view.fileDropPasteHandler = { pasted.append($0) }

        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        pasteboard.writeObjects([URL(fileURLWithPath: "/tmp/persistent file.txt") as NSURL])
        let drag = FileDraggingInfo(pasteboard: pasteboard)

        #expect(view.draggingEntered(drag) == .copy)
        #expect(view.prepareForDragOperation(drag))
        #expect(view.performDragOperation(drag))
        #expect(pasted == ["\"/tmp/persistent file.txt\" "])

        // Disabled input rejects drops on local persistent panes.
        view.remoteInputEnabled = false
        #expect(view.draggingEntered(drag).isEmpty)
        #expect(!view.performDragOperation(drag))
        view.remoteInputEnabled = true

        // If the shell has unknown children without foreground info, fall back to .unknown escaping.
        inspector.childProcessIDs.insert(202)
        pasted.removeAll()
        #expect(view.performDragOperation(drag))
        #expect(pasted == ["/tmp/persistent\\ file.txt "])

        // Remote panes still accept hover (to show the remote-drop alert on perform) and never insert.
        view.remoteDestination = "user@example.com"
        #expect(view.draggingEntered(drag) == .copy)
        #expect(!view.insertDroppedFiles(from: pasteboard))
    }

    @Test func persistentPaneRejectsDropsAndImagePasteWhenDisconnected() async throws {
        let controller = TerminalSessionController(startsProcess: false)
        controller.persistentShellPID = 202
        let (server, session, view) = try await makeConnectedPersistentView(controller: controller)
        defer {
            session.close()
            server.close()
            controller.terminate()
        }

        let inspector = StubProcessInspector()
        inspector.paths[202] = "/bin/zsh"
        view.fileDropShellResolver = TerminalShellResolver(processInspector: inspector)
        var pasted: [String] = []
        view.fileDropPasteHandler = { pasted.append($0) }

        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        pasteboard.writeObjects([URL(fileURLWithPath: "/tmp/file.txt") as NSURL])
        view.pastePasteboard = pasteboard
        let drag = FileDraggingInfo(pasteboard: pasteboard)
        let pasteItem = NSMenuItem(title: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")

        // Connected: accepted.
        #expect(view.draggingEntered(drag) == .copy)
        #expect(view.validateMenuItem(pasteItem))
        #expect(view.makeContextMenu(pasteboard: pasteboard).items.contains { $0.title == "Paste" })

        // Disconnect the session: drops and non-text pastes must be rejected instead of silently lost.
        server.close()
        try await waitUntil("session did not disconnect") {
            !session.state.connected
        }
        #expect(view.draggingEntered(drag).isEmpty)
        #expect(!view.prepareForDragOperation(drag))
        #expect(!view.performDragOperation(drag))
        #expect(!view.insertDroppedFiles(from: pasteboard))
        #expect(!view.validateMenuItem(pasteItem))
        #expect(!view.makeContextMenu(pasteboard: pasteboard).items.contains { $0.title == "Paste" })
        view.paste(self)
        #expect(pasted.isEmpty)
    }

    @Test func persistentPaneUsesLiveTTYForegroundAndIgnoresStaleInfoWhenTrackingOff() async throws {
        let controller = TerminalSessionController(startsProcess: false)
        controller.persistentShellPID = 202
        let (server, session, view) = try await makeConnectedPersistentView(controller: controller)
        defer {
            session.close()
            server.close()
            controller.terminate()
        }

        let inspector = StubProcessInspector()
        inspector.paths[202] = "/bin/zsh"
        inspector.paths[303] = "/opt/homebrew/bin/nu"
        view.fileDropShellResolver = TerminalShellResolver(processInspector: inspector)

        // Helper reported stale zsh foreground with hasChildren = true.
        server.sendInfo(SessionInfoMessage(
            shellPID: 202,
            shellName: "zsh",
            foreground: WireProcess(pid: 202, name: "zsh", path: "/bin/zsh"),
            hasChildren: true
        ))
        try await waitUntil("session info did not arrive") {
            session.state.info?.shellPID == 202
        }

        // Finding 6: Live kernel TTY PGID (303 -> nu) beats stale helper info (202 -> zsh) with zero lag.
        inspector.ttyGroups[202] = 303
        #expect(view.resolvedFileDropDialect() == .nushell)

        // Finding 5: With tracking off and no TTY PGID, stale info.hasChildren (true) must not override
        // live hasChildren (false) on a Nushell pane.
        inspector.ttyGroups.removeAll()
        inspector.paths[202] = "/opt/homebrew/bin/nu"
        controller.setRemoteInfoMode(.off)
        #expect(view.resolvedFileDropDialect() == .nushell)
        inspector.childProcessIDs.insert(202)
        #expect(view.resolvedFileDropDialect() == .unknown)
    }

    @Test(.enabled(if: ShellFixture.supportsLiveShellSwitchTest))
    func liveShellSwitchesAndExecUseTheCurrentDialect() async throws {
        let nu = try ShellFixture.nu.executable()
        let elvish = try ShellFixture.elvish.executable()
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let terminal = AppTerminalView(frame: NSRect(x: 0, y: 0, width: 800, height: 500))
        terminal.startProcess(executable: "/bin/zsh", args: ["-f", "-i"], environment: [
            "PATH=/usr/bin:/bin:/opt/homebrew/bin", "TERM=xterm-256color", "LC_ALL=en_US.UTF-8",
            "ZDOTDIR=\(directory.path)",
        ], currentDirectory: directory.path)
        defer { terminal.terminate() }
        let receiver = PasteReceiver()
        receiver.forwardTo = terminal
        terminal.terminalDelegate = receiver
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        let urls = [
            directory.appendingPathComponent("'; echo INJECTED; #"),
            directory.appendingPathComponent("two words ' \\\\ \" 🦉")
        ]
        for url in urls {
            try Data().write(to: url)
        }
        pasteboard.writeObjects(urls as [NSURL])
        let expected = Data((urls.map(\.path).joined(separator: "\0") + "\0").utf8)
        let switches: [(String?, TerminalShellDialect)] = [
            (nil, .zsh),
            ("\(nu.path) --no-config-file --no-history", .nushell),
            ("exit", .zsh),
            ("\(elvish.path) -norc", .elvish),
            ("exit", .zsh),
            ("exec \(nu.path) --no-config-file --no-history", .nushell),
        ]
        let initialPID = terminal.process.shellPid
        for (index, step) in switches.enumerated() {
            if let command = step.0 {
                terminal.send(txt: command + "\n")
            }
            try await waitUntil("foreground shell did not become \(step.1)") {
                terminal.fileDropShellResolver.dialect(for: terminal.process.childfd) == step.1
            }
            // A command and a file handshake also wait for the new line editor.
            let ready = directory.appendingPathComponent("ready-\(index)")
            terminal.send(txt: "/usr/bin/touch \(ready.path)\n")
            try await waitUntil("\(step.1) did not accept a command") {
                FileManager.default.fileExists(atPath: ready.path)
            }
            let output = directory.appendingPathComponent("arguments-\(index)")
            receiver.data = Data()
            terminal.send(txt: "/usr/bin/printf '%s\\0' ")
            #expect(terminal.insertDroppedFiles(from: pasteboard))
            // SwiftTerm delivers pasteText through an asynchronous delegate
            // callback. Wait for it before simulating the next keyboard event.
            let pasted = try #require(TerminalFileDrop.text(from: pasteboard, dialect: step.1))
            try await waitUntil("paste was not sent to the live shell") {
                receiver.data.range(of: Data(pasted.utf8)) != nil
            }
            terminal.send(txt: (step.1 == .nushell ? "o> " : "> ") + output.path + "\n")
            try await waitUntil("\(step.1) did not preserve dropped argument bytes") {
                (try? Data(contentsOf: output)) == expected
            }
        }
        let group = try #require(SystemTerminalProcessInspector().foregroundProcessGroup(for: terminal.process.childfd))
        #expect(group == initialPID, "exec must replace the original zsh process")
        terminal.send(txt: "exit\n")
        try await waitUntil("shell did not exit") {
            !terminal.process.running
        }
    }

    private func assertRoundTrip(_ paths: [String], shell: ShellFixture) async throws {
        let arguments = try paths.map {
            try #require(TerminalFileDrop.shellQuotedPath($0, dialect: shell.dialect))
        }
        let script = "/usr/bin/printf '%s\\0' " + arguments.joined(separator: " ") + "\n"
        let result = try await shell.run(script: script)
        #expect(result.status == 0, "\(shell): \(result.stderr)")
        #expect(result.stderr.isEmpty, "\(shell): \(result.stderr)")
        #expect(result.stdout == Data((paths.joined(separator: "\0") + "\0").utf8), "\(shell) changed argument bytes or produced extra output")
    }
}

@MainActor
@Suite(.serialized)
struct TerminalImageDropAndPasteTests {
    private static let pngSignature = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])

    private func makeSampleBitmap() throws -> NSBitmapImageRep {
        let rep = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: 2,
            pixelsHigh: 2,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ))
        rep.setColor(.red, atX: 0, y: 0)
        return rep
    }

    private func withTempImageDirectory<T>(_ body: (URL) async throws -> T) async throws -> T {
        let directory = try makeTemporaryDirectory().resolvingSymlinksInPath()
        let previous = TerminalFileDrop.temporaryImageDirectory
        TerminalFileDrop.temporaryImageDirectory = directory
        defer {
            TerminalFileDrop.temporaryImageDirectory = previous
            try? FileManager.default.removeItem(at: directory)
        }
        return try await body(directory)
    }

    @Test func rawPNGAndTIFFDropsMaterializeTempPNGWithoutWritingOnHover() async throws {
        try await withTempImageDirectory { directory in
            let rep = try makeSampleBitmap()
            let pngData = try #require(rep.representation(using: .png, properties: [:]))
            let tiffData = try #require(rep.tiffRepresentation)

            let pasteboard = NSPasteboard.withUniqueName()
            defer { pasteboard.releaseGlobally() }

            // Drag from a browser: web URL + PNG, no file URL.
            let webURL = try #require(URL(string: "https://example.com/photo.png"))
            pasteboard.writeObjects([webURL as NSURL])
            pasteboard.setData(pngData, forType: .png)

            let terminal = AppTerminalView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
            let inspector = StubProcessInspector()
            inspector.paths[101] = "/bin/zsh"
            terminal.fileDropShellResolver = TerminalShellResolver(processInspector: inspector)
            let receiver = PasteReceiver()
            terminal.terminalDelegate = receiver

            // Hover must accept without creating any temp file.
            let drag = FileDraggingInfo(pasteboard: pasteboard)
            #expect(terminal.draggingEntered(drag) == .copy)
            #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)

            // Drop materializes the PNG and pastes its quoted path.
            #expect(terminal.performDragOperation(drag))
            let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            #expect(files.count == 1)
            let created = try #require(files.first)
            let materialized = try #require(TerminalFileDrop.materializeImage(from: pasteboard))
            #expect(created.resolvingSymlinksInPath() == materialized.resolvingSymlinksInPath())
            #expect(created.pathExtension == "png")
            #expect(try Data(contentsOf: created) == pngData)
            let expected = try #require(TerminalFileDrop.shellQuotedPath(materialized.path, dialect: .zsh)) + " "
            try await waitUntil("PNG drop paste was not delivered") {
                !receiver.data.isEmpty
            }
            #expect(String(decoding: receiver.data, as: UTF8.self) == expected)

            // TIFF-only drop converts to PNG.
            pasteboard.clearContents()
            pasteboard.setData(tiffData, forType: .tiff)
            receiver.data = Data()
            #expect(terminal.performDragOperation(drag))
            let allFiles = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            #expect(allFiles.count == 2)
            let tiffConverted = try #require(allFiles.first { $0 != created })
            let convertedBytes = try Data(contentsOf: tiffConverted)
            #expect(convertedBytes.starts(with: Self.pngSignature))

            // Corrupt TIFF data writes no extra file and returns false.
            pasteboard.clearContents()
            pasteboard.setData(Data("not a tiff".utf8), forType: .tiff)
            #expect(!terminal.insertDroppedFiles(from: pasteboard))
            #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path).count == 2)
        }
    }

    @Test func fileURLTakesPrecedenceOverImageDataAndCachesByChangeCount() async throws {
        try await withTempImageDirectory { directory in
            let rep = try makeSampleBitmap()
            let pngData = try #require(rep.representation(using: .png, properties: [:]))
            let pasteboard = NSPasteboard.withUniqueName()
            defer { pasteboard.releaseGlobally() }

            // Both file URL and PNG present (e.g. dragging a PNG file from Finder): use the real file URL.
            let realURL = URL(fileURLWithPath: "/tmp/real image.png")
            pasteboard.writeObjects([realURL as NSURL])
            pasteboard.setData(pngData, forType: .png)
            #expect(TerminalFileDrop.dropText(from: pasteboard, dialect: .zsh) == "'/tmp/real image.png' ")
            #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)

            // Image-only pasteboard caches temp file for the same changeCount.
            pasteboard.clearContents()
            pasteboard.setData(pngData, forType: .png)
            let first = try #require(TerminalFileDrop.materializeImage(from: pasteboard))
            let second = try #require(TerminalFileDrop.materializeImage(from: pasteboard))
            #expect(first == second)
            #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path).count == 1)

            // Updating the pasteboard produces a fresh temp file.
            pasteboard.clearContents()
            pasteboard.setData(pngData, forType: .png)
            let third = try #require(TerminalFileDrop.materializeImage(from: pasteboard))
            #expect(third != first)
            #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path).count == 2)

            // Finding 4: Modifying a cached temp file in place invalidates the cache on the next paste.
            try Data("edited in place".utf8).write(to: third)
            let refreshed = try #require(TerminalFileDrop.materializeImage(from: pasteboard))
            #expect(refreshed != third)
            #expect(try Data(contentsOf: refreshed) == pngData)
            #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path).count == 3)
        }
    }

    @Test func multipleImageItemsMaterializeOneFilePerItemInOrder() async throws {
        try await withTempImageDirectory { directory in
            let rep1 = try makeSampleBitmap()
            let rep2 = try makeSampleBitmap()
            rep2.setColor(.blue, atX: 1, y: 1)
            let png1 = try #require(rep1.representation(using: .png, properties: [:]))
            let tiff2 = try #require(rep2.tiffRepresentation)
            let expectedPng2 = try #require(NSBitmapImageRep(data: tiff2)?.representation(using: .png, properties: [:]))

            let item1 = NSPasteboardItem()
            #expect(item1.setData(png1, forType: .png))
            let item2 = NSPasteboardItem()
            #expect(item2.setData(tiff2, forType: .tiff))

            let pasteboard = NSPasteboard.withUniqueName()
            defer { pasteboard.releaseGlobally() }
            #expect(pasteboard.writeObjects([item1, item2]))

            let urls = TerminalFileDrop.materializeImages(from: pasteboard)
            #expect(urls.count == 2)
            #expect(try Data(contentsOf: urls[0]) == png1)
            #expect(try Data(contentsOf: urls[1]) == expectedPng2)

            let text = try #require(TerminalFileDrop.dropText(from: pasteboard, dialect: .zsh))
            let expected = (try urls.map { try #require(TerminalFileDrop.shellQuotedPath($0.path, dialect: .zsh)) })
                .joined(separator: " ") + " "
            #expect(text == expected)
            #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path).count == 2)
        }
    }

    @Test func cmdVRespectsKittyMode5522AndPrefersFileURLsOverImageData() async throws {
        try await withTempImageDirectory { directory in
            let rep = try makeSampleBitmap()
            let pngData = try #require(rep.representation(using: .png, properties: [:]))

            // Finding 1: Mode 5522 receives the Kitty clipboard paste event first when clipboard holds only an image.
            let imagePasteboard = NSPasteboard.withUniqueName()
            defer { imagePasteboard.releaseGlobally() }
            imagePasteboard.setData(pngData, forType: .png)

            var kittyOptions = TerminalOptions.default
            kittyOptions.kittyClipboardPolicy = .all
            let kittyTerminal = AppTerminalView(
                frame: NSRect(x: 0, y: 0, width: 600, height: 400),
                font: nil,
                options: kittyOptions
            )
            kittyTerminal.selectionPasteboard = imagePasteboard
            kittyTerminal.pastePasteboard = imagePasteboard
            let kittyReceiver = PasteReceiver()
            kittyReceiver.kittyCapabilities = .standard
            kittyTerminal.terminalDelegate = kittyReceiver
            kittyTerminal.refreshKittyClipboardCapabilities()
            kittyTerminal.withTerminal {
                $0.feed(text: "\u{1b}[?5522h")
            }
            kittyTerminal.paste(self)
            try await waitUntil("mode 5522 paste event was not sent") {
                !kittyReceiver.data.isEmpty
            }
            let sent = String(decoding: kittyReceiver.data, as: UTF8.self)
            #expect(sent.contains("\u{1b}]5522;"))
            #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)

            // Finding 2 & Finder copy: File URL + bare filename text + image data (exact Finder Cmd+C layout)
            // pastes the full file path on Cmd+V, NOT the bare filename and NOT a temp PNG.
            let fileAndImage = NSPasteboard.withUniqueName()
            defer { fileAndImage.releaseGlobally() }
            let realURL = URL(fileURLWithPath: "/tmp/My folder/copied photo.png")
            let finderItem = NSPasteboardItem()
            #expect(finderItem.setString(realURL.absoluteString, forType: .fileURL))
            #expect(finderItem.setString("copied photo.png", forType: .string))
            #expect(finderItem.setData(pngData, forType: .png))
            #expect(fileAndImage.writeObjects([finderItem]))

            let local = AppTerminalView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
            let inspector = StubProcessInspector()
            inspector.paths[101] = "/bin/zsh"
            local.fileDropShellResolver = TerminalShellResolver(processInspector: inspector)
            local.selectionPasteboard = fileAndImage
            local.pastePasteboard = fileAndImage
            let localReceiver = PasteReceiver()
            local.terminalDelegate = localReceiver
            local.paste(self)
            try await waitUntil("file URL paste was not delivered to local view") {
                !localReceiver.data.isEmpty
            }
            #expect(String(decoding: localReceiver.data, as: UTF8.self) == "'/tmp/My folder/copied photo.png' ")
            #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)

            // Multi-file Finder Cmd+C (two file URLs + newline-joined basenames) pastes both full paths.
            let multiFinder = NSPasteboard.withUniqueName()
            defer { multiFinder.releaseGlobally() }
            let urlA = URL(fileURLWithPath: "/tmp/it's first.txt")
            let urlB = URL(fileURLWithPath: "/tmp/second file.txt")
            let itemA = NSPasteboardItem()
            #expect(itemA.setString(urlA.absoluteString, forType: .fileURL))
            #expect(itemA.setString("it's first.txt\nsecond file.txt", forType: .string))
            let itemB = NSPasteboardItem()
            #expect(itemB.setString(urlB.absoluteString, forType: .fileURL))
            #expect(multiFinder.writeObjects([itemA, itemB]))
            local.selectionPasteboard = multiFinder
            local.pastePasteboard = multiFinder
            localReceiver.data = Data()
            local.paste(self)
            try await waitUntil("multi-file Finder paste was not delivered") {
                !localReceiver.data.isEmpty
            }
            #expect(String(decoding: localReceiver.data, as: UTF8.self) == "'/tmp/it'\\''s first.txt' '/tmp/second file.txt' ")

            // Mode 5522 fallback: if mode 5522 was enabled but SwiftTerm cannot send an event
            // (capabilities dropped before paste), Cmd+V falls back to pasting the temp PNG path.
            kittyReceiver.kittyCapabilities = []
            kittyReceiver.data = Data()
            kittyTerminal.withTerminal {
                $0.feed(text: "\u{1b}[?2004h")
            }
            kittyTerminal.fileDropShellResolver = TerminalShellResolver(processInspector: inspector)
            kittyTerminal.paste(self)
            try await waitUntil("fallback image paste was not delivered after mode 5522 disabled") {
                !kittyReceiver.data.isEmpty
            }
            let fallbackURL = try #require(TerminalFileDrop.materializeImage(from: imagePasteboard))
            let expectedFallback = "\u{1b}[200~"
                + (try #require(TerminalFileDrop.shellQuotedPath(fallbackURL.path, dialect: .zsh)))
                + " \u{1b}[201~"
            #expect(String(decoding: kittyReceiver.data, as: UTF8.self) == expectedFallback)

            let controller = TerminalSessionController(startsProcess: false)
            controller.persistentShellPID = 202
            let (server, session, persistent) = try await makeConnectedPersistentView(controller: controller)
            defer {
                session.close()
                server.close()
                controller.terminate()
            }
            inspector.paths[202] = "/opt/homebrew/bin/nu"
            persistent.fileDropShellResolver = TerminalShellResolver(processInspector: inspector)
            persistent.pastePasteboard = fileAndImage
            var pastedTexts: [String] = []
            persistent.fileDropPasteHandler = { pastedTexts.append($0) }
            persistent.paste(self)
            #expect(pastedTexts == ["\"/tmp/My folder/copied photo.png\" "])
            #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path).count == 1)
        }
    }

    @Test func cmdVPasteHandlesClipboardImagesOnLocalAndPersistentPanesOnly() async throws {
        try await withTempImageDirectory { directory in
            let rep = try makeSampleBitmap()
            let pngData = try #require(rep.representation(using: .png, properties: [:]))
            let pasteboard = NSPasteboard.withUniqueName()
            defer { pasteboard.releaseGlobally() }
            pasteboard.setData(pngData, forType: .png)

            // 1. Standard local AppTerminalView
            let local = AppTerminalView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
            let inspector = StubProcessInspector()
            inspector.paths[101] = "/bin/zsh"
            local.fileDropShellResolver = TerminalShellResolver(processInspector: inspector)
            local.selectionPasteboard = pasteboard
            local.pastePasteboard = pasteboard
            let receiver = PasteReceiver()
            local.terminalDelegate = receiver
            local.withTerminal {
                $0.feed(text: "\u{1b}[?2004h")
            }

            let pasteItem = NSMenuItem(title: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
            #expect(local.validateUserInterfaceItem(pasteItem))
            local.paste(self)
            try await waitUntil("clipboard image paste was not delivered to local view") {
                !receiver.data.isEmpty
            }
            let materialized = try #require(TerminalFileDrop.materializeImage(from: pasteboard))
            let expectedLocal = "\u{1b}[200~"
                + (try #require(TerminalFileDrop.shellQuotedPath(materialized.path, dialect: .zsh)))
                + " \u{1b}[201~"
            #expect(receiver.data == Data(expectedLocal.utf8))

            // Text on pasteboard takes precedence over image data in pasteNonTextContent(from:).
            let mixedPasteboard = NSPasteboard.withUniqueName()
            defer { mixedPasteboard.releaseGlobally() }
            mixedPasteboard.setString("plain text", forType: .string)
            mixedPasteboard.setData(pngData, forType: .png)
            #expect(!local.pasteNonTextContent(from: mixedPasteboard))

            // 2. Local persistent RemoteTerminalView (connected)
            let controller = TerminalSessionController(startsProcess: false)
            controller.persistentShellPID = 202
            let (server, session, persistent) = try await makeConnectedPersistentView(controller: controller)
            persistent.pastePasteboard = pasteboard
            defer {
                session.close()
                server.close()
                controller.terminate()
            }
            inspector.paths[202] = "/opt/homebrew/bin/nu"
            persistent.fileDropShellResolver = TerminalShellResolver(processInspector: inspector)
            var pastedTexts: [String] = []
            persistent.fileDropPasteHandler = { pastedTexts.append($0) }

            #expect(persistent.validateMenuItem(pasteItem))
            persistent.paste(self)
            let expectedPersistent = try #require(TerminalFileDrop.shellQuotedPath(materialized.path, dialect: .nushell)) + " "
            #expect(pastedTexts == [expectedPersistent])

            // 3. Remote SSH pane rejects clipboard image paste and omits Paste from context menu.
            persistent.remoteDestination = "user@example.com"
            pastedTexts.removeAll()
            #expect(!persistent.validateMenuItem(pasteItem))
            persistent.paste(self)
            #expect(pastedTexts.isEmpty)
            let remoteMenu = persistent.makeContextMenu(pasteboard: pasteboard)
            #expect(!remoteMenu.items.contains { $0.title == "Paste" })

            // Local context menu includes Paste for image-only clipboard.
            let localMenu = local.makeContextMenu(pasteboard: pasteboard)
            #expect(localMenu.items.contains { $0.title == "Paste" })
            #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path).count == 1)
        }
    }
}

@MainActor
private func waitUntil(_ message: String, condition: () -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(10)
    while !condition() && ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(20))
    }
    try #require(condition(), Comment(rawValue: message))
}

@MainActor
private final class FileDraggingInfo: NSObject, NSDraggingInfo {
    let draggingPasteboard: NSPasteboard
    var draggingSourceOperationMask: NSDragOperation = .copy
    var draggingDestinationWindow: NSWindow? {
        nil
    }
    var draggingLocation: NSPoint {
        .zero
    }
    var draggedImageLocation: NSPoint {
        .zero
    }
    nonisolated var draggedImage: NSImage? {
        nil
    }
    var draggingSource: Any? {
        nil
    }
    var draggingSequenceNumber: Int {
        0
    }
    var draggingFormation: NSDraggingFormation = .default
    var animatesToDestination = false
    var numberOfValidItemsForDrop = 0
    var springLoadingHighlight: NSSpringLoadingHighlight {
        .none
    }

    init(pasteboard: NSPasteboard) {
        draggingPasteboard = pasteboard
    }
    func slideDraggedImage(to screenPoint: NSPoint) {}
    nonisolated override func namesOfPromisedFilesDropped(atDestination dropDestination: URL) -> [String]? {
        nil
    }
    func resetSpringLoading() {}
    func enumerateDraggingItems(
        options enumOpts: NSDraggingItemEnumerationOptions, for view: NSView?, classes classArray: [AnyClass],
        searchOptions: [NSPasteboard.ReadingOptionKey: Any],
        using block: (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void
    ) {}
}

@MainActor
struct TerminalShellResolverTests {
    @Test(arguments: TerminalShellDialect.allCases)
    func mapsForegroundExecutableBasenames(dialect: TerminalShellDialect) {
        let inspector = StubProcessInspector()
        inspector.paths[101] = executablePath(for: dialect)
        let resolver = TerminalShellResolver(processInspector: inspector)
        #expect(resolver.dialect(for: 42) == dialect)
        #expect(inspector.descriptors == [42])
        #expect(inspector.processIDs == [101])
    }

    @Test func observesNestedShellsAndSamePIDExecReplacement() {
        let inspector = StubProcessInspector()
        inspector.paths = [101: "/bin/zsh", 202: "/opt/homebrew/bin/nu", 303: "/opt/homebrew/bin/elvish"]
        let resolver = TerminalShellResolver(processInspector: inspector)
        for (pid, expected) in [(101, TerminalShellDialect.zsh), (202, .nushell), (303, .elvish), (101, .zsh)] {
            inspector.group = pid_t(pid)
            #expect(resolver.dialect(for: 42) == expected)
        }
        inspector.paths[101] = "/opt/homebrew/bin/nu"
        #expect(resolver.dialect(for: 42) == .nushell)
        #expect(inspector.processIDs == [101, 202, 303, 101, 101])
    }

    @Test(arguments: ["/usr/bin/ssh", "/opt/bin/tmux", "/usr/bin/vim", "/bin/sh", "/tmp/not-zsh", "/tmp/nu-wrapper", ""])
    func unsupportedForegroundProcessesUseFallback(path: String) {
        let inspector = StubProcessInspector()
        inspector.paths[101] = path
        #expect(TerminalShellResolver(processInspector: inspector).dialect(for: 42) == .unknown)
        #expect(inspector.processIDs == [101])
    }

    @Test func failedQueriesUseFallbackWithoutInspectingAncestors() {
        let inspector = StubProcessInspector()
        let resolver = TerminalShellResolver(processInspector: inspector)
        #expect(resolver.dialect(for: nil) == .unknown)
        #expect(inspector.descriptors.isEmpty)
        for group in [nil, 0, -1] as [pid_t?] {
            inspector.group = group
            #expect(resolver.dialect(for: 42) == .unknown)
        }
        #expect(inspector.processIDs.isEmpty)
        inspector.group = 101
        inspector.paths = [:]
        #expect(resolver.dialect(for: 42) == .unknown)
        #expect(inspector.processIDs == [101])
        #expect(TerminalShellResolver().dialect(for: -1) == .unknown)
    }
}

private final class StubProcessInspector: TerminalProcessInspecting {
    var group: pid_t? = 101
    var ttyGroups: [pid_t: pid_t] = [:]
    var paths: [pid_t: String] = [101: "/bin/zsh"]
    var childProcessIDs: Set<pid_t> = []
    var descriptors: [Int32] = []
    var processIDs: [pid_t] = []

    func foregroundProcessGroup(for fileDescriptor: Int32) -> pid_t? {
        descriptors.append(fileDescriptor)
        return group
    }

    func ttyForegroundProcessGroup(for processID: pid_t) -> pid_t? {
        ttyGroups[processID]
    }

    func executablePath(for processID: pid_t) -> String? {
        processIDs.append(processID)
        return paths[processID]
    }

    func hasChildren(_ processID: pid_t) -> Bool {
        childProcessIDs.contains(processID)
    }
}

private final class DropTestSessionServer: @unchecked Sendable {
    let channel: MessageChannel

    init(socket: Int32) {
        channel = MessageChannel(socket: socket)
        channel.onMessage = { [weak self] envelope in
            guard let self else {
                return
            }
            if envelope.kind == .hello {
                channel.send(
                    HelloReplyMessage(
                        version: SessionProtocol.version,
                        build: "drop-test",
                        capabilities: .helper,
                        sessionID: "drop-test"
                    ),
                    requestID: envelope.requestID
                )
            }
        }
        channel.start()
    }

    func sendInfo(_ info: SessionInfoMessage) {
        channel.queue.sync {
            channel.send(info)
        }
    }

    func close() {
        channel.close()
    }
}

@MainActor
private func makeConnectedPersistentView(
    controller: TerminalSessionController
) async throws -> (DropTestSessionServer, RemoteSession, RemoteTerminalView) {
    var fds: [Int32] = [0, 0]
    guard socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0 else {
        throw POSIXError(.EIO)
    }
    let server = DropTestSessionServer(socket: fds[1])
    let session = RemoteSession(socket: fds[0], clientName: "drop-test", build: "test")
    let view = RemoteTerminalView(session: session, font: .monospacedSystemFont(ofSize: 12, weight: .regular))
    view.sessionController = controller
    session.start(size: WireGridSize(columns: 80, rows: 24), focused: true)
    try await waitUntil("persistent test session did not connect") {
        session.state.connected
    }
    return (server, session, view)
}

private func executablePath(for dialect: TerminalShellDialect) -> String {
    switch dialect {
    case .bash:
        "/bin/bash"
    case .zsh:
        "/bin/zsh"
    case .fish:
        "/opt/homebrew/bin/fish"
    case .nushell:
        "/opt/bin/nu"
    case .elvish:
        "/usr/local/bin/elvish"
    case .unknown:
        "/usr/bin/ssh"
    }
}

@MainActor
private final class PasteReceiver: TerminalViewDelegate {
    var data = Data()
    var kittyCapabilities: KittyClipboardCapabilities = []
    weak var forwardTo: LocalProcessTerminalView?
    func send(source: TerminalView, data: ArraySlice<UInt8>) {
        self.data.append(contentsOf: data)
        forwardTo?.send(source: source, data: data)
    }
    func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {}
    func setTerminalTitle(source: TerminalView, title: String) {}
    func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}
    func scrolled(source: TerminalView, position: Double) {}
    func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}
    func kittyClipboardCapabilities(source: TerminalView) -> KittyClipboardCapabilities {
        kittyCapabilities
    }
}

private func makeTemporaryDirectory() throws -> URL {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("tecolot-file-drop-" + UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    return directory
}

enum ShellFixture: String, CaseIterable, Sendable {
    case bash, zsh, fish, nu, elvish

    static var installedCases: [Self] {
        allCases.filter(\.isInstalled)
    }

    static var supportsLiveShellSwitchTest: Bool {
        nu.isInstalled && elvish.isInstalled
    }

    var isInstalled: Bool {
        executableURL != nil
    }

    var dialect: TerminalShellDialect {
        switch self {
        case .bash:
            .bash
        case .zsh:
            .zsh
        case .fish:
            .fish
        case .nu:
            .nushell
        case .elvish:
            .elvish
        }
    }

    var configurationArguments: [String] {
        switch self {
        case .bash:
            ["--noprofile", "--norc"]
        case .zsh:
            ["-f"]
        case .fish:
            ["--no-config"]
        case .nu:
            ["--no-config-file", "--no-history"]
        case .elvish:
            ["-norc"]
        }
    }

    func executable() throws -> URL {
        try #require(executableURL, "Incomplete validation: required shell \(rawValue) is not installed")
    }

    private var executableURL: URL? {
        let directories = [
            "/bin",
            "/opt/homebrew/bin",
            "/usr/local/bin",
            FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin").path
        ]
            + (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":").map(String.init)
        return directories.map {
            URL(fileURLWithPath: $0).appendingPathComponent(rawValue)
        }
        .first {
            FileManager.default.isExecutableFile(atPath: $0.path)
        }
    }

    func run(script: String) async throws -> (status: Int32, stdout: Data, stderr: String) {
        let executable = try executable()
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let scriptURL = directory.appendingPathComponent("input-script")
        // UTF-8 script bytes bypass macOS filesystem normalization of argv.
        try Data(script.utf8).write(to: scriptURL)
        let outputURL = directory.appendingPathComponent("stdout")
        let errorURL = directory.appendingPathComponent("stderr")
        FileManager.default.createFile(atPath: outputURL.path, contents: nil)
        FileManager.default.createFile(atPath: errorURL.path, contents: nil)
        let output = try FileHandle(forWritingTo: outputURL)
        let errors = try FileHandle(forWritingTo: errorURL)
        defer { try? output.close()
            try? errors.close()
        }
        let process = Process()
        process.executableURL = executable
        process.arguments = configurationArguments + [scriptURL.path]
        process.environment = ["PATH": "/usr/bin:/bin:/opt/homebrew/bin", "LC_ALL": "en_US.UTF-8", "TERM": "dumb"]
        process.standardInput = FileHandle.nullDevice
        // Files avoid pipe-buffer deadlocks on either stdout or stderr.
        process.standardOutput = output
        process.standardError = errors
        try process.run()
        defer {
            if process.isRunning {
                kill(process.processIdentifier, SIGKILL)
            }
        }
        let deadline = ContinuousClock.now + .seconds(10)
        while process.isRunning && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        let stderr = try String(contentsOf: errorURL, encoding: .utf8)
        try #require(!process.isRunning, "\(self) exceeded 10 seconds; stderr: \(stderr)")
        return (process.terminationStatus, try Data(contentsOf: outputURL), stderr)
    }
}
