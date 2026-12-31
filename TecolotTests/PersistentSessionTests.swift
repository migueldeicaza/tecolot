//
//  PersistentSessionTests.swift
//  TecolotTests
//
//  End to end: the embedded tecolot-sessiond runs the shell, the remote view
//  draws it, and the session survives a detach.
//

import AppKit
import Metal
import Foundation
import Testing
@testable import SwiftTerm
@testable import Tecolot
import TecolotSessionClient
import TecolotSessionDirectory
import TecolotWire

@MainActor
@Suite(.serialized)
struct PersistentSessionTests {
    /// Uses a private runtime directory, so the test never sees real sessions.
    private static let runtimeDirectory: String = {
        let path = "/tmp/tecolot-tests-\(getpid())"
        setenv("TECOLOT_RUNTIME_DIR", path, 1)
        return path
    }()

    private func profile() -> TerminalProfile {
        var profile = TerminalProfile(name: "Persistent Test")
        profile.shell = .command("/bin/sh", runInShell: false)
        profile.columns = 60
        profile.rows = 12
        return profile
    }

    private func screenText(_ session: RemoteSession) -> String {
        session.withState { state, cache in
            (0 ..< Int64(state.rows)).compactMap { offset -> String? in
                let line = state.displayTop + offset
                guard let row = cache[line] else {
                    return nil
                }
                return cache.text(from: (line, 0), to: (line, row.cells.count - 1))
            }.joined(separator: "\n")
        }
    }

    private func wait(_ what: String, timeout: TimeInterval = 10, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() {
                return
            }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        Issue.record("timed out: \(what)")
    }

    @Test func helperIsEmbedded() {
        #expect(PersistentSessions.helperPath != nil)
    }

    @Test func persistentZshPaneUsesLiveSysctlForegroundAndAcceptsDropsAndFinderPaste() async throws {
        _ = Self.runtimeDirectory
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("tecolot-live-drop-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        var zshProfile = TerminalProfile(name: "Persistent Zsh Drop Test")
        zshProfile.shell = .command("/bin/zsh -f -i", runInShell: false)
        zshProfile.columns = 80
        zshProfile.rows = 24
        zshProfile.environmentVariables = [
            TerminalEnvironmentVariable(name: "ZDOTDIR", value: tempDir.path),
            TerminalEnvironmentVariable(name: "TERM", value: "xterm-256color"),
            TerminalEnvironmentVariable(name: "LC_ALL", value: "en_US.UTF-8"),
        ]

        let record = try PersistentSessions.create(
            profile: zshProfile,
            workingDirectory: tempDir.path,
            columns: 80,
            rows: 24,
            cellWidth: 0,
            cellHeight: 0
        )
        let directory = try PersistentSessions.directory()
        defer { try? directory.terminate(record.id, signal: SIGKILL) }

        let session = RemoteSession(socket: try directory.connect(record.id), clientName: "live-drop", build: "test")
        defer { session.close() }
        let controller = TerminalSessionController(startsProcess: false)
        defer { controller.terminate() }
        let view = RemoteTerminalView(session: session, font: .monospacedSystemFont(ofSize: 12, weight: .regular))
        view.sessionController = controller
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 400),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.contentView = view
        session.start(size: WireGridSize(columns: 80, rows: 24), focused: true)
        try await wait("connected with shell PID") {
            session.state.connected && (session.state.info?.shellPID ?? 0) > 0
        }
        let shellPID = pid_t(try #require(session.state.info?.shellPID))
        controller.persistentShellPID = shellPID
        // Turn helper info polling off so dialect resolution depends strictly on live kernel sysctl.
        controller.setRemoteInfoMode(.off)

        let liveInspector = SystemTerminalProcessInspector()
        try await wait("zsh interactive prompt ready") {
            liveInspector.ttyForegroundProcessGroup(for: shellPID) == shellPID
        }
        #expect(view.resolvedFileDropDialect() == .zsh)

        let readyZsh = tempDir.appendingPathComponent("ready-zsh")
        session.send(text: "/usr/bin/touch \(readyZsh.path)\r")
        try await wait("zsh ran command") {
            FileManager.default.fileExists(atPath: readyZsh.path)
        }

        // Real Finder-shaped file with an apostrophe + space in its name.
        let sampleFile = tempDir.appendingPathComponent("it's a photo.png")
        try Data().write(to: sampleFile)
        let expectedBytes = Data((sampleFile.path + "\0").utf8)

        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        let finderItem = NSPasteboardItem()
        #expect(finderItem.setString(sampleFile.absoluteString, forType: .fileURL))
        #expect(finderItem.setString(sampleFile.lastPathComponent, forType: .string))
        #expect(pasteboard.writeObjects([finderItem]))
        view.pastePasteboard = pasteboard

        // 1. Live drop into persistent zsh pane via insertDroppedFiles (uses real sysctl + real session.paste).
        let dropOutputZsh = tempDir.appendingPathComponent("drop-zsh")
        session.send(text: "/usr/bin/printf '%s\\0' ")
        #expect(view.insertDroppedFiles(from: pasteboard))
        try await Task.sleep(for: .milliseconds(100))
        session.send(text: "> \(dropOutputZsh.path)\r")
        try await wait("zsh drop wrote exact bytes") {
            (try? Data(contentsOf: dropOutputZsh)) == expectedBytes
        }

        // 2. Live Finder Cmd+V into persistent zsh pane pastes the full path, not bare "it's a photo.png".
        let pasteOutputZsh = tempDir.appendingPathComponent("paste-zsh")
        session.send(text: "/usr/bin/printf '%s\\0' ")
        view.paste(self)
        try await Task.sleep(for: .milliseconds(100))
        session.send(text: "> \(pasteOutputZsh.path)\r")
        try await wait("zsh Finder paste wrote full path") {
            (try? Data(contentsOf: pasteOutputZsh)) == expectedBytes
        }

        // 3. Start nested /bin/bash and then /bin/dash inside zsh while remoteInfoMode == .off:
        //    real kernel sysctl e_tpgid must detect each foreground child with zero helper polling.
        session.send(text: "/bin/bash --noprofile --norc -i\r")
        try await wait("sysctl observed child bash foreground PGID") {
            guard let pgid = liveInspector.ttyForegroundProcessGroup(for: shellPID) else {
                return false
            }
            return pgid != shellPID && view.resolvedFileDropDialect() == .bash
        }
        let bashPGID = try #require(liveInspector.ttyForegroundProcessGroup(for: shellPID))

        session.send(text: "/bin/dash -i\r")
        try await wait("sysctl observed nested dash foreground PGID") {
            guard let pgid = liveInspector.ttyForegroundProcessGroup(for: shellPID) else {
                return false
            }
            return pgid != shellPID && pgid != bashPGID && view.resolvedFileDropDialect() == .unknown
        }
        let readyDash = tempDir.appendingPathComponent("ready-dash")
        session.send(text: "/usr/bin/touch \(readyDash.path)\r")
        try await wait("dash ran command") {
            FileManager.default.fileExists(atPath: readyDash.path)
        }
        let dropOutputDash = tempDir.appendingPathComponent("drop-dash")
        session.send(text: "/usr/bin/printf '%s\\0' ")
        #expect(view.insertDroppedFiles(from: pasteboard))
        try await Task.sleep(for: .milliseconds(100))
        session.send(text: "> \(dropOutputDash.path)\r")
        try await wait("dash drop wrote exact bytes") {
            (try? Data(contentsOf: dropOutputDash)) == expectedBytes
        }

        // 4. Exiting dash returns to bash, and exiting bash returns to zsh immediately via sysctl.
        session.send(text: "exit\r")
        try await wait("sysctl returned to bash PGID") {
            liveInspector.ttyForegroundProcessGroup(for: shellPID) == bashPGID
                && view.resolvedFileDropDialect() == .bash
        }
        session.send(text: "exit\r")
        try await wait("sysctl returned to zsh PGID") {
            liveInspector.ttyForegroundProcessGroup(for: shellPID) == shellPID
                && view.resolvedFileDropDialect() == .zsh
        }
    }

    @Test func closingBeforeHelperCreationCompletesDoesNotLeaveAnOrphan() async throws {
        _ = Self.runtimeDirectory
        let directory = try PersistentSessions.directory()
        let label = UUID().uuidString
        defer {
            for record in directory.list() where record.labels["review"] == label {
                try? directory.terminate(record.id, signal: SIGKILL)
            }
        }
        let controller = TerminalSessionController(startsProcess: false)
        var attached = false
        let launch = SessionLaunch(executable: "/bin/sh", environment: ["PATH=/usr/bin:/bin"], labels: ["review": label])
        let task = controller.createSession(launch, helperPath: try #require(PersistentSessions.helperPath)) {
            attached = true
        }
        controller.terminate()
        await task.value
        #expect(!attached)
        try await wait("canceled creation ends its new helper") {
            !directory.list().contains {
                $0.labels["review"] == label && !$0.exited
            }
        }
    }

    @Test func plainCloseGroupKeepsSessionRunningAndExplicitEndTerminatesIt() async throws {
        _ = Self.runtimeDirectory
        let record = try PersistentSessions.create(profile: profile(), workingDirectory: "/tmp", columns: 60, rows: 12, cellWidth: 0, cellHeight: 0)
        let directory = try PersistentSessions.directory()
        defer { try? directory.terminate(record.id, signal: SIGKILL) }
        let manager = TerminalWindowManager(registry: TerminalSessionRegistry())
        let saved = RestoreTab(root: .pane(RestorePane(id: UUID(), kind: .persistent, sessionID: record.id)))
        let tab = TerminalTab(dormant: RestoreStore.launchSpec(for: RestoredTab(tab: saved, panes: [:])), startsProcesses: false)
        let group = manager.newGroup(tab: tab)
        manager.closeGroup(group)
        #expect(tab.isDormant)
        #expect(directory.list().contains {
            $0.id == record.id && !$0.exited
        })
        try await SessionTermination.end(SessionRef(id: record.id, destination: nil))
        try await wait("explicit group end terminates helper") {
            !directory.list().contains {
                $0.id == record.id && !$0.exited
            }
        }
    }

    /// Copy on selection in a remote pane: a click with a small pointer
    /// movement and a gesture that changes nothing do not copy, and a
    /// triple-click copies the row without the empty cells.
    @Test func remotePaneCopiesOnSelection() async throws {
        _ = Self.runtimeDirectory
        let record = try PersistentSessions.create(
            profile: profile(),
            workingDirectory: "/tmp",
            columns: 60,
            rows: 12,
            cellWidth: 0,
            cellHeight: 0
        )
        let directory = try PersistentSessions.directory()
        defer { try? directory.terminate(record.id, signal: SIGKILL) }
        let session = RemoteSession(socket: try directory.connect(record.id), clientName: "test", build: "test")
        defer { session.close() }
        let view = RemoteTerminalView(session: session, font: .monospacedSystemFont(ofSize: 12, weight: .regular))
        session.start(size: WireGridSize(columns: 60, rows: 12), focused: true)
        try await wait("attached") {
            session.state.connected
        }
        session.send(text: "echo copy-$((40+2))\r")
        func outputRow() -> Int? {
            session.withState { state, cache in
                (0 ..< state.rows).first {
                    let line = state.displayTop + Int64($0)
                    return cache.text(from: (line, 0), to: (line, 59)) == "copy-42"
                }
            }
        }
        try await wait("output") {
            outputRow() != nil
        }
        let row = try #require(outputRow())

        let size = NSSize(width: view.cellSize.width * 60, height: view.cellSize.height * 12)
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: .borderless, backing: .buffered, defer: true)
        window.contentView = view
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        var enabled = true
        view.selectionPasteboard = pasteboard
        view.copyOnSelectEnabled = {
            enabled
        }

        func point(column: Int, row: Int, dx: CGFloat = 0) -> NSPoint {
            let local = NSPoint(
                x: (CGFloat(column) + 0.5) * view.cellSize.width + dx,
                y: view.bounds.height - (CGFloat(row) + 0.5) * view.cellSize.height
            )
            return view.convert(local, to: nil)
        }
        func event(_ type: NSEvent.EventType, _ location: NSPoint, clicks: Int = 1) throws -> NSEvent {
            try #require(NSEvent.mouseEvent(
                with: type, location: location, modifierFlags: [], timestamp: 0,
                windowNumber: window.windowNumber, context: nil, eventNumber: 0,
                clickCount: clicks, pressure: 1
            ))
        }
        func click(column: Int, row: Int, clicks: Int) throws {
            let location = point(column: column, row: row)
            view.mouseDown(with: try event(.leftMouseDown, location, clicks: clicks))
            view.mouseUp(with: try event(.leftMouseUp, location, clicks: clicks))
        }

        // A click with a 1 point movement is not a selection.
        view.mouseDown(with: try event(.leftMouseDown, point(column: 2, row: row)))
        view.mouseDragged(with: try event(.leftMouseDragged, point(column: 2, row: row, dx: 1)))
        view.mouseUp(with: try event(.leftMouseUp, point(column: 2, row: row, dx: 1)))
        #expect(!view.selectionActive)
        #expect(pasteboard.string(forType: .string) == nil)

        // A drag to a different cell copies the range.
        view.mouseDown(with: try event(.leftMouseDown, point(column: 0, row: row)))
        view.mouseDragged(with: try event(.leftMouseDragged, point(column: 3, row: row)))
        view.mouseUp(with: try event(.leftMouseUp, point(column: 3, row: row)))
        #expect(pasteboard.string(forType: .string) == "copy")

        // A double-click copies the word.
        try click(column: 2, row: row, clicks: 1)
        try click(column: 2, row: row, clicks: 2)
        #expect(pasteboard.string(forType: .string) == "copy-42")

        // A double-click on an empty cell changes nothing, thus the old
        // selection is not copied again.
        pasteboard.clearContents()
        pasteboard.setString("other", forType: .string)
        try click(column: 40, row: row, clicks: 2)
        #expect(pasteboard.string(forType: .string) == "other")

        // A triple-click copies the row without the empty cells.
        try click(column: 2, row: row, clicks: 3)
        #expect(pasteboard.string(forType: .string) == "copy-42")

        // The setting is read at the end of each gesture.
        enabled = false
        pasteboard.clearContents()
        try click(column: 2, row: row, clicks: 1)
        try click(column: 2, row: row, clicks: 2)
        #expect(view.selectionActive)
        #expect(pasteboard.string(forType: .string) == nil)

        // Copy uses the same pasteboard.
        view.copy(nil)
        #expect(pasteboard.string(forType: .string) == "copy-42")
        session.terminate(signal: SIGHUP)
    }

    @Test func sessionRunsInTheHelperAndSurvivesDetach() async throws {
        _ = Self.runtimeDirectory
        let record = try PersistentSessions.create(
            profile: profile(),
            workingDirectory: "/tmp",
            columns: 60,
            rows: 12,
            cellWidth: 0,
            cellHeight: 0
        )
        let directory = try PersistentSessions.directory()
        defer { try? directory.terminate(record.id, signal: SIGKILL) }
        #expect(directory.url.path == Self.runtimeDirectory)

        // First client: type a command and see its output.
        let first = RemoteSession(socket: try directory.connect(record.id), clientName: "test", build: "test")
        let view = RemoteTerminalView(session: first, font: .monospacedSystemFont(ofSize: 12, weight: .regular))
        first.start(size: WireGridSize(columns: 60, rows: 12), focused: true)
        try await wait("attached") {
            first.state.connected
        }
        first.send(text: "echo persistent-$((40+2))\r")
        try await wait("output") {
            screenText(first).contains("persistent-42")
        }

        // The remote view paints the cached rows.
        view.nativeBackgroundColor = .black
        view.nativeForegroundColor = .white
        view.setFrameSize(NSSize(width: view.cellSize.width * 60, height: view.cellSize.height * 12))
        view.frameTick()
        let bitmap = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        var lit = 0
        for y in stride(from: 0, to: bitmap.pixelsHigh, by: 2) {
            for x in stride(from: 0, to: bitmap.pixelsWide, by: 2) {
                if
                    let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB),
                    color.redComponent > 0.5 {
                    lit += 1
                }
            }
        }
        #expect(lit > 0)

        // Detach: the session keeps running.
        first.detach()
        try await Task.sleep(nanoseconds: 200_000_000)
        let listed = PersistentSessions.list()
        #expect(listed.contains {
            $0.id == record.id && !$0.exited
        })

        // Second client: the same screen comes back.
        let second = RemoteSession(socket: try directory.connect(record.id), clientName: "test", build: "test")
        second.start(size: WireGridSize(columns: 60, rows: 12), focused: true)
        try await wait("reattached screen") {
            screenText(second).contains("persistent-42")
        }

        // Terminate ends the session and its helper.
        second.terminate(signal: SIGHUP)
        try await wait("exit") {
            second.state.exitStatus != nil
        }
        second.close()
        try await wait("helper gone") {
            !PersistentSessions.list().contains {
                $0.id == record.id
            }
        }
    }

    @Test func runtimeResourcesAreCopiedOutOfTheBundle() throws {
        let runtime = try #require(PersistentRuntimeResources.prepare())
        #expect(FileManager.default.fileExists(atPath: runtime.appendingPathComponent("terminfo").path))
        let launch = PersistentSessions.makeLaunch(
            profile: profile(),
            workingDirectory: "/tmp",
            columns: 80,
            rows: 24,
            cellWidth: 0,
            cellHeight: 0
        )
        let bundle = try #require(Bundle.main.resourceURL?.path)
        #expect(!launch.environment.contains {
            $0.contains(bundle)
        })
        #expect(launch.environment.contains {
            $0.hasPrefix("TERMINFO=\(runtime.path)")
        })
        #expect(launch.labels["profile"] == "Persistent Test")
        #expect(launch.kittyGraphicsLocalMedia == KittyGraphicsConfiguration.LocalMediaPolicy.all.rawValue)
    }
}

/// The pane path: a workspace whose launch asks for a persistent session
/// shows a RemoteTerminalView, takes key events, follows window resizes and
/// detaches when it closes.
@MainActor
@Suite(.serialized)
struct PersistentPaneTests {
    private func wait(_ what: String, timeout: TimeInterval = 10, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() {
                return
            }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        Issue.record("timed out: \(what)")
    }

    private func waitForSelection(
        _ what: String,
        in view: RemoteTerminalView,
        _ condition: (String?) -> Bool
    ) async throws {
        let deadline = Date().addingTimeInterval(10)
        while Date() < deadline {
            let text = await withCheckedContinuation { continuation in
                view.selectedText {
                    continuation.resume(returning: $0)
                }
            }
            if condition(text) {
                return
            }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        Issue.record("timed out: \(what)")
    }

    /// True when a visible row is exactly `text` (trailing blanks aside).
    private func screenHasRow(_ session: RemoteSession, _ text: String) -> Bool {
        screen(session).split(separator: "\n").contains {
            $0.trimmingCharacters(in: .whitespaces) == text
        }
    }

    private func screen(_ session: RemoteSession) -> String {
        session.withState { state, cache in
            (0 ..< Int64(state.rows)).compactMap { offset -> String? in
                let line = state.displayTop + offset
                guard let row = cache[line] else {
                    return nil
                }
                return cache.text(from: (line, 0), to: (line, row.cells.count - 1))
            }.joined(separator: "\n")
        }
    }

    private func key(_ characters: String, keyCode: UInt16, in window: NSWindow) throws -> NSEvent {
        try #require(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: window.windowNumber,
            context: nil,
            characters: characters,
            charactersIgnoringModifiers: characters,
            isARepeat: false,
            keyCode: keyCode
        ))
    }

    @Test func findLocatesMatchesInScrollback() async throws {
        setenv("TECOLOT_RUNTIME_DIR", "/tmp/tecolot-tests-\(getpid())", 1)
        let profile = AppModel.shared.profiles.defaultProfile
        var spec = LaunchSpec(profileID: profile.id, workingDirectory: "/tmp")
        spec.persistent = true
        let workspace = TerminalPaneWorkspace(spec: spec)
        let controller = try #require(workspace.focusedController)
        let hostView = TerminalPaneHostView(workspace: workspace)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 300),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.contentView = hostView
        hostView.synchronize(revision: workspace.revision)
        hostView.layoutSubtreeIfNeeded()
        let view = try #require(controller.persistentView)
        view.findPasteboard = NSPasteboard.withUniqueName()
        defer { view.findPasteboard.releaseGlobally() }
        // Bootstrap completes on the main queue. Concurrent rendering suites can
        // occupy the main actor for over ten seconds on a cold full-suite run.
        try await wait("session created", timeout: 30) {
            controller.persistentSessionID != nil
        }
        let session = view.session
        let sessionID = try #require(controller.persistentSessionID)
        defer { try? PersistentSessions.directory().terminate(sessionID, signal: SIGKILL) }
        try await wait("attached") {
            session.state.connected
        }

        // A unique word far above the visible screen.
        session.send(text: "echo zebra-$((1+1)); seq 1 400\r")
        // The command line also holds "400"; wait for the output row.
        try await wait("output") {
            screenHasRow(session, "400")
        }
        view.search(query: "zebra-2", backward: true)
        try await wait("match selected") {
            view.selectionActive
        }
        #expect(view.findStatus == "")
        #expect(!session.state.follow)
        // The view scrolled to the match; its rows arrive from the helper.
        try await wait("match shown") {
            screen(session).contains("zebra-2")
        }

        view.search(query: "no-such-word", backward: false)
        try await wait("not found") {
            view.findStatus == "Not found"
        }

        // The find bar: typing searches, Return goes to the next match and
        // Escape closes the bar.
        view.performFind(.showFindInterface)
        let bar = try #require(view.subviews.compactMap {
            $0 as? FindBar
        }.first)
        bar.searchText = "seq 1 4"
        bar.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: bar.field))
        try await waitForSelection("typed match", in: view) {
            $0 == "seq 1 4"
        }
        bar.searchText = "no-such-word"
        bar.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: bar.field))
        try await wait("typed miss") {
            view.findStatus == "Not found" && !view.selectionActive
        }
        bar.searchText = "zebra-2"
        bar.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: bar.field))
        try await waitForSelection("typed zebra", in: view) {
            $0 == "zebra-2"
        }
        #expect(bar.control(bar.field, textView: NSTextView(), doCommandBy: #selector(NSResponder.insertNewline(_:))))
        try await waitForSelection("next match", in: view) {
            $0 == "zebra-2"
        }
        #expect(bar.control(bar.field, textView: NSTextView(), doCommandBy: #selector(NSResponder.cancelOperation(_:))))
        #expect(bar.isHidden)
        // The bar that comes back is the same one, so its options are kept,
        // and a closed bar no longer drives the search.
        bar.searchText = "no-such-word"
        bar.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: bar.field))
        view.performFind(.showFindInterface)
        #expect(!bar.isHidden)
        #expect(view.subviews.compactMap { $0 as? FindBar }.count == 1)
        #expect(view.findStatus != "Not found")
        try await wait("query from the selection") {
            bar.searchText == "zebra-2"
        }
        view.performFind(.hideFindInterface)
        #expect(bar.isHidden)
        // A bar that comes back with the query it kept searches again.
        view.search(query: "no-such-word", backward: false)
        try await wait("selection dropped") {
            view.findStatus == "Not found" && !view.selectionActive
        }
        view.performFind(.showFindInterface)
        try await waitForSelection("search on reopening", in: view) {
            $0 == "zebra-2"
        }
        #expect(bar.searchText == "zebra-2")
        view.performFind(.hideFindInterface)
        workspace.terminateAll()
    }

    @Test func promptNavigationScrollsToMarks() async throws {
        setenv("TECOLOT_RUNTIME_DIR", "/tmp/tecolot-tests-\(getpid())", 1)
        let profile = AppModel.shared.profiles.defaultProfile
        var spec = LaunchSpec(profileID: profile.id, workingDirectory: "/tmp")
        spec.persistent = true
        let workspace = TerminalPaneWorkspace(spec: spec)
        let controller = try #require(workspace.focusedController)
        let hostView = TerminalPaneHostView(workspace: workspace)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 300),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.contentView = hostView
        hostView.synchronize(revision: workspace.revision)
        hostView.layoutSubtreeIfNeeded()
        let view = try #require(controller.persistentView)
        // The helper starts off the main thread; the pane shows at once.
        try await wait("session created") {
            controller.persistentSessionID != nil
        }
        let session = view.session
        let sessionID = try #require(controller.persistentSessionID)
        defer { try? PersistentSessions.directory().terminate(sessionID, signal: SIGKILL) }
        try await wait("attached") {
            session.state.connected
        }

        // A row that OSC 133 marks as a prompt, far above the screen.
        session.send(text: "printf '\\033]133;A\\007MARK-ONE\\033]133;B\\007\\n'; seq 1 100\r")
        try await wait("output") {
            screenHasRow(session, "100")
        }
        #expect(controller.scrollToPreviousPrompt())
        try await wait("prompt at the top") {
            screen(session).hasPrefix("MARK-ONE")
        }
        #expect(!session.state.follow)

        // The Use Metal Renderer setting reaches persistent panes.
        controller.setUseMetalRenderer(false)
        #expect(!view.isUsingMetalRenderer)
        #expect(!controller.useMetalRenderer)
        controller.setUseMetalRenderer(true)
        #expect(view.isUsingMetalRenderer == (MTLCreateSystemDefaultDevice() != nil))
        #expect(view.metalBufferingMode == .perFrameAggregated)
        workspace.terminateAll()
    }

    @Test func imagesAndBidiDrawInPersistentPanes() async throws {
        setenv("TECOLOT_RUNTIME_DIR", "/tmp/tecolot-tests-\(getpid())", 1)
        let profile = AppModel.shared.profiles.defaultProfile
        var spec = LaunchSpec(profileID: profile.id, workingDirectory: "/tmp")
        spec.persistent = true
        let workspace = TerminalPaneWorkspace(spec: spec)
        let controller = try #require(workspace.focusedController)
        let hostView = TerminalPaneHostView(workspace: workspace)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 400),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.contentView = hostView
        hostView.synchronize(revision: workspace.revision)
        hostView.layoutSubtreeIfNeeded()
        let view = try #require(controller.persistentView)
        // The helper starts off the main thread; the pane shows at once.
        try await wait("session created") {
            controller.persistentSessionID != nil
        }
        let session = view.session
        let sessionID = try #require(controller.persistentSessionID)
        defer { try? PersistentSessions.directory().terminate(sessionID, signal: SIGKILL) }
        try await wait("attached") {
            session.state.connected
        }

        // A red Sixel image, a green Kitty image, and a Hebrew line.
        session.send(text: "clear; printf '\\033Pq#0;2;100;0;0#0!41~-!41~-!41~\\033\\\\'; " +
            "printf '\\033_Gi=5,f=24,s=2,v=2,a=T,q=2,c=4,r=2;AP8AAP8AAP8AAP8A\\033\\\\'; " +
            "printf '\\nשלום abc\\n'\r")
        try await wait("hebrew") {
            screen(session).contains("abc")
        }
        // The renderers draw from the view's snapshot (pixel parity with local
        // panes is tested in SwiftTerm): it has the Sixel slice and the Kitty
        // placement with its pixels once they arrive.
        let owner = try #require(Mirror(reflecting: view).superclassMirror?.descendant("owner") as? ExternalRenderOwner)
        try await wait("sixel slice") {
            view.frameTick()
            return owner.snapshot.rows.contains {
                !$0.images.isEmpty
            }
        }
        try await wait("kitty image") {
            view.frameTick()
            let kitty = owner.snapshot.kitty.renderSnapshot
            return kitty.placements.contains {
                $0.imageId == 5
            } && kitty.imagesById[5]?.width == 2
        }
        let slice = try #require(owner.snapshot.rows.lazy.compactMap(\.images.first).first)
        let scale = window.backingScaleFactor
        // 41 × 18 device pixels, shown at the display's density. The width is
        // 20.5 points on Retina: it must not change to whole points.
        #expect(slice.pixelWidth == 41)
        #expect(abs(slice.size.width - 41 / scale) < 0.001)
        let imageHeight = owner.snapshot.rows.flatMap(\.images).reduce(0) {
            $0 + $1.size.height
        }
        #expect(abs(imageHeight - 18 / scale) < 0.001)
        #expect(slice.col == 0)
        // The Hebrew row is reordered: its first visual column is not column 0.
        let hebrewRow = try #require(screen(session).split(separator: "\n", omittingEmptySubsequences: false)
            .firstIndex {
                $0.contains("abc")
            })
        view.frameTick()
        #expect(view.baseDirection(row: hebrewRow) == .rightToLeft)
        #expect(view.logicalColumn(forVisualColumn: 0, row: hebrewRow) != 0)
        workspace.terminateAll()
    }

    @Test func slicePreservesFractionalPointWidthAtRetinaScale() throws {
        let session = RemoteSession(socket: -1, clientName: "test", build: "test")
        defer { session.close() }
        let source = RemoteFrameSource(session: session)
        source.displayScale = 2

        let image = RemoteImage(
            id: 1,
            width: 41,
            height: 18,
            rgba: [UInt8](repeating: 255, count: 41 * 18 * 4)
        )
        let wireSlice = WireRowImage(
            imageID: 1,
            column: 0,
            width: 41,
            height: 18,
            sourceY: 0,
            sourceHeight: 18
        )
        var missing: [UInt64] = []
        let external = try #require(source.slice(wireSlice, lookup: { $0 == 1 ? image : nil }, missing: &missing))
        #expect(missing.isEmpty)
        #expect(external.size.width == 20.5)
        #expect(external.size.height == 9.0)
    }

    @Test func progressAndNotificationsReachPersistentPanes() async throws {
        setenv("TECOLOT_RUNTIME_DIR", "/tmp/tecolot-tests-\(getpid())", 1)
        // The notifier is shared. Hold its defaults so that a parallel test
        // which turns program notifications off cannot swallow this one.
        let domain = "persistent-pane-notifications-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: domain))
        let oldDefaults = try await TestNotifications.useDefaults(defaults)
        defer {
            TestNotifications.restoreDefaults(oldDefaults)
            defaults.removePersistentDomain(forName: domain)
        }
        TestNotifications.install()
        let profile = AppModel.shared.profiles.defaultProfile
        var spec = LaunchSpec(profileID: profile.id, workingDirectory: "/tmp")
        spec.persistent = true
        let workspace = TerminalPaneWorkspace(spec: spec)
        let controller = try #require(workspace.focusedController)
        let hostView = TerminalPaneHostView(workspace: workspace)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 300),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.contentView = hostView
        hostView.synchronize(revision: workspace.revision)
        hostView.layoutSubtreeIfNeeded()
        let view = try #require(controller.persistentView)
        // The helper starts off the main thread; the pane shows at once.
        try await wait("session created") {
            controller.persistentSessionID != nil
        }
        let session = view.session
        let sessionID = try #require(controller.persistentSessionID)
        defer { try? PersistentSessions.directory().terminate(sessionID, signal: SIGKILL) }
        try await wait("attached") {
            session.state.connected
        }

        session.send(text: "printf '\\033]9;4;1;40\\a\\033]777;notify;Build;Done\\a'\r")
        try await wait("progress") {
            view.progressReport == Terminal.ProgressReport(state: .set, progress: 40)
        }
        try await wait("notification") {
            !TestNotifications.contents(for: controller).isEmpty
        }
        let content = try #require(TestNotifications.contents(for: controller).first)
        #expect(content.title == "Build")
        #expect(content.body == "Done")
        session.send(text: "printf '\\033]9;4;0\\a'\r")
        try await wait("progress removed") {
            view.progressReport == nil
        }
        workspace.terminateAll()
    }

    private func mouseEvent(
        _ type: NSEvent.EventType,
        in window: NSWindow,
        at point: NSPoint,
        modifiers: NSEvent.ModifierFlags = []
    ) throws -> NSEvent {
        try #require(NSEvent.mouseEvent(
            with: type,
            location: point,
            modifierFlags: modifiers,
            timestamp: 0,
            windowNumber: window.windowNumber,
            context: nil,
            eventNumber: 0,
            clickCount: 1,
            pressure: 1
        ))
    }

    /// The Terminal menu, the program's colors, the opacity, the mouse
    /// buttons and OSC 8 links work in a persistent pane as in a local pane.
    @Test func persistentPaneMatchesLocalPaneFeatures() async throws {
        setenv("TECOLOT_RUNTIME_DIR", "/tmp/tecolot-tests-\(getpid())", 1)
        let profile = AppModel.shared.profiles.defaultProfile
        var spec = LaunchSpec(profileID: profile.id, workingDirectory: "/tmp")
        spec.persistent = true
        let workspace = TerminalPaneWorkspace(spec: spec)
        let controller = try #require(workspace.focusedController)
        let hostView = TerminalPaneHostView(workspace: workspace)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 400),
            styleMask: [.titled, .resizable],
            backing: .buffered,
            defer: false
        )
        window.contentView = hostView
        hostView.synchronize(revision: workspace.revision)
        hostView.layoutSubtreeIfNeeded()
        let view = try #require(controller.persistentView)
        try await wait("session created") {
            controller.persistentSessionID != nil
        }
        let sessionID = try #require(controller.persistentSessionID)
        defer {
            workspace.terminateAll()
            try? PersistentSessions.directory().terminate(sessionID, signal: SIGKILL)
        }
        let session = view.session
        try await wait("attached") {
            session.state.connected
        }
        #expect(window.makeFirstResponder(view))

        // Font size: the view's font changes, and the helper follows its grid.
        let size = view.font.pointSize
        controller.biggerFont()
        controller.biggerFont()
        #expect(view.font.pointSize == size + 2)
        try await wait("grid after Bigger Font") {
            session.state.columns == view.gridSize.columns
        }
        controller.smallerFont()
        #expect(view.font.pointSize == size + 1)
        controller.applyThemeColors()
        #expect(view.font.pointSize == size + 1)
        controller.defaultFontSize()
        #expect(view.font.pointSize == CGFloat(controller.profile.fontSize))

        // Terminal menu toggles.
        let meta = controller.optionAsMetaKey
        #expect(meta == view.optionAsMetaKey)
        controller.optionAsMetaKey = !meta
        #expect(view.optionAsMetaKey == !meta)
        #expect(controller.optionAsMetaKey == !meta)
        controller.optionAsMetaKey = meta
        #expect(controller.allowMouseReporting)

        // Right clicks go to a program that reads the mouse, and show the
        // context menu when Allow Mouse Reporting is off.
        let point = NSPoint(x: 20, y: 20)
        let rightClick = try mouseEvent(.rightMouseDown, in: window, at: point)
        // The menu focuses its pane, as text input services use the
        // first responder.
        window.makeFirstResponder(nil)
        #expect(view.menu(for: rightClick) != nil)
        #expect(window.firstResponder === view)
        session.send(text: "printf '\\033[?1000h'; cat -v\r")
        try await wait("mouse reporting") {
            session.state.mouseReporting
        }
        #expect(view.menu(for: rightClick) == nil)
        view.rightMouseDown(with: rightClick)
        view.rightMouseUp(with: try mouseEvent(.rightMouseUp, in: window, at: point))
        // X10 encoding: ESC [ M, then 32 + 2 for the right button.
        try await wait("right button report") {
            screen(session).contains("^[[M\"")
        }
        controller.allowMouseReporting = false
        #expect(!view.allowMouseReporting)
        #expect(view.menu(for: rightClick) != nil)
        let titles = try #require(view.menu(for: rightClick)).items.map(\.title)
        #expect(titles.contains("Split Right") && titles.contains("Reset Terminal"))
        controller.allowMouseReporting = true
        session.send(bytes: [3])
        session.send(text: "printf '\\033[?1000l'\r")
        try await wait("mouse reporting off") {
            !session.state.mouseReporting
        }

        // Default colors that the program sets (OSC 11), and reverse video.
        session.send(text: "printf '\\033]11;rgb:ffff/0000/0000\\033\\\\'\r")
        try await wait("program background") {
            let background = view.defaultColors.background
            return background.red > 0xf000 && background.green < 0x1000 && background.blue < 0x1000
        }
        let red = view.nativeBackgroundColor.usingColorSpace(.sRGB)
        #expect((red?.redComponent ?? 0) > 0.9 && (red?.greenComponent ?? 1) < 0.1)
        session.send(text: "printf '\\033[?5h'\r")
        try await wait("reverse video") {
            view.defaultColors.reversed
        }
        #expect(view.nativeForegroundColor.usingColorSpace(.sRGB)?.redComponent ?? 0 > 0.9)
        session.send(text: "printf '\\033[?5l'\r")
        try await wait("reverse video off") {
            !view.defaultColors.reversed
        }

        // The profile's opacity, and the Settings preview.
        controller.previewBackgroundOpacity(0.5)
        #expect(abs(view.nativeBackgroundColor.alphaComponent - 0.5) < 0.01)
        #expect(!window.isOpaque)
        controller.previewBackgroundOpacity(nil)
        #expect(abs(view.nativeBackgroundColor.alphaComponent - CGFloat(controller.profile.backgroundOpacity)) < 0.01)

        // OSC 8 hyperlinks.
        session.send(text: "printf '\\033]8;;https://example.com/x\\033\\\\LINKTEXT\\033]8;;\\033\\\\\\n'\r")
        try await wait("link row") {
            screenHasRow(session, "LINKTEXT")
        }
        let line: Int64? = session.withState { state, cache in
            (state.displayTop ..< state.displayTop + Int64(state.rows)).first { line in
                guard let row = cache[line] else {
                    return false
                }
                return cache.text(from: (line, 0), to: (line, row.cells.count - 1))?
                    .trimmingCharacters(in: .whitespaces) == "LINKTEXT"
            }
        }
        let linkLine = try #require(line)
        #expect(view.hyperlink(line: linkLine, column: 0) == "https://example.com/x")
        #expect(view.hyperlink(line: linkLine, column: 20) == nil)
        view.allowsOsc8Links = false
        #expect(view.hyperlink(line: linkLine, column: 0) == nil)
        view.allowsOsc8Links = true
        #expect(RemoteTerminalView.hyperlinkTarget(payload: "id=1;file:///tmp/a;b") == "file:///tmp/a;b")
        #expect(RemoteTerminalView.hyperlinkTarget(payload: "nosemicolon") == nil)
    }

    @Test func persistentPaneTypesResizesAndDetaches() async throws {
        setenv("TECOLOT_RUNTIME_DIR", "/tmp/tecolot-tests-\(getpid())", 1)
        let profile = AppModel.shared.profiles.defaultProfile
        var spec = LaunchSpec(profileID: profile.id, workingDirectory: "/tmp")
        spec.persistent = true

        let workspace = TerminalPaneWorkspace(spec: spec)
        let controller = try #require(workspace.focusedController)
        let hostView = TerminalPaneHostView(workspace: workspace)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 400),
            styleMask: [.titled, .resizable],
            backing: .buffered,
            defer: false
        )
        window.contentView = hostView
        hostView.synchronize(revision: workspace.revision)
        hostView.layoutSubtreeIfNeeded()

        let view = try #require(controller.persistentView)
        #expect(controller.terminal == nil)
        #expect(controller.isPersistent)
        // The helper starts off the main thread; the pane shows at once.
        try await wait("session created") {
            controller.persistentSessionID != nil
        }
        let session = view.session
        let sessionID = try #require(controller.persistentSessionID)
        try await wait("attached") {
            session.state.connected
        }
        #expect(window.makeFirstResponder(view))

        // Typing goes through keyDown and the input method to the helper.
        for character in "echo ui-$((1+1))" {
            view.keyDown(with: try key(String(character), keyCode: 0, in: window))
        }
        view.keyDown(with: try key("\r", keyCode: 36, in: window))
        try await wait("command output") {
            screen(session).contains("ui-2")
        }

        // The helper follows the view's grid.
        window.setContentSize(NSSize(width: 900, height: 500))
        hostView.layoutSubtreeIfNeeded()
        let grid = view.gridSize
        try await wait("resize") {
            session.state.columns == grid.columns && session.state.rows == grid.rows
        }

        // Export text comes from the helper and includes scrollback.
        view.keyDown(with: try key("\r", keyCode: 36, in: window))
        for character in "seq 1 300" {
            view.keyDown(with: try key(String(character), keyCode: 0, in: window))
        }
        view.keyDown(with: try key("\r", keyCode: 36, in: window))
        // The command line also holds "300"; wait for the output row.
        try await wait("seq output") {
            screenHasRow(session, "300")
        }
        var exported: String?
        view.bufferText {
            exported = $0
        }
        try await wait("buffer text") {
            exported != nil
        }
        #expect(exported?.contains("\n1\n2\n3\n") == true)
        #expect(exported?.contains("ui-2") == true)

        // Clear to Start empties the screen and the scrollback.
        controller.clearToStart()
        try await wait("cleared") {
            let state = session.state
            return state.endLine - state.firstLine == Int64(state.rows) && !screen(session).contains("300")
        }

        // A dropped connection offers Reconnect; reconnecting shows the session again.
        for character in "echo again-$((2+3))" {
            view.keyDown(with: try key(String(character), keyCode: 0, in: window))
        }
        view.keyDown(with: try key("\r", keyCode: 36, in: window))
        try await wait("again") {
            screen(session).contains("again-5")
        }
        session.close()
        try await wait("disconnect banner") {
            view.bannerText == "Disconnected from the session."
        }
        controller.reconnectPersistentSession()
        #expect(view.bannerText == nil)
        #expect(view.session !== session)
        try await wait("reconnected screen") {
            screen(view.session).contains("again-5")
        }

        // Closing the pane detaches; the session keeps running.
        workspace.terminateAll()
        try await Task.sleep(nanoseconds: 300_000_000)
        #expect(PersistentSessions.list().contains {
            $0.id == sessionID && !$0.exited
        })
        #expect(view.bannerText == nil)
        try PersistentSessions.directory().terminate(sessionID, signal: SIGKILL)
        try await wait("ended") {
            !PersistentSessions.list().contains {
                $0.id == sessionID
            }
        }
    }
}
