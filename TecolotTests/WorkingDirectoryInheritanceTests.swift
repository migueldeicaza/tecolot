//
//  WorkingDirectoryInheritanceTests.swift
//  TecolotTests
//

import AppKit
import Darwin
import Foundation
import SwiftTerm
import Testing
@testable import Tecolot

@MainActor
@Suite(.serialized)
struct WorkingDirectoryInheritanceTests {
    private final class SpyProcessInspector: TerminalProcessInspecting {
        var foregroundGroupCalls = 0
        var workingDirectoryCalls = 0
        var foregroundGroup: pid_t?
        var executablePathsByPID: [pid_t: String] = [:]
        var argumentsByPID: [pid_t: [String]] = [:]
        var directoriesByPID: [pid_t: String] = [:]
        var pidsWithChildren: Set<pid_t> = []

        func foregroundProcessGroup(for fileDescriptor: Int32) -> pid_t? {
            foregroundGroupCalls += 1
            return foregroundGroup
        }

        func executablePath(for processID: pid_t) -> String? {
            executablePathsByPID[processID]
        }

        func processArguments(for processID: pid_t) -> [String]? {
            argumentsByPID[processID]
        }

        func hasChildren(_ processID: pid_t) -> Bool {
            pidsWithChildren.contains(processID)
        }

        func workingDirectory(for processID: pid_t) -> String? {
            workingDirectoryCalls += 1
            return directoriesByPID[processID]
        }
    }

    private func makeTempDir(_ prefix: String = "tecolot-cwd") throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// Returns the kernel canonical path (matching `PROC_PIDVNODEPATHINFO`, including `/private`).
    private func canonicalPath(_ url: URL) throws -> String {
        let resolved = try #require(realpath(url.path, nil))
        defer { free(resolved) }
        return String(cString: resolved)
    }

    private func waitUntil(_ what: String, timeout: TimeInterval = 10, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() {
                return
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        Issue.record("Timed out waiting for: \(what)")
    }

    private func plainShProfile(persistent: Bool = false) -> TerminalProfile {
        var profile = TerminalProfile(name: "cwd-test")
        profile.sessionPersistence = persistent ? .persistent : .standard
        profile.shell = .command("/bin/sh", runInShell: false)
        return profile
    }

    private func startPlainShPane(in directory: String? = nil) async throws -> (TerminalSessionController, AppTerminalView) {
        let pane = TerminalSessionController(startsProcess: true)
        let profile = plainShProfile(persistent: false)
        // Resolve directly with a local standard profile so the test never depends on the machine's default profile.
        pane.resolveLaunchIfNeeded(spec: LaunchSpec(workingDirectory: directory), profile: profile)
        let terminal = try #require(pane.makeTerminalView() as? AppTerminalView)
        try await waitUntil("sh process running") {
            terminal.process.running && terminal.process.shellPid > 0
        }
        return (pane, terminal)
    }

    // MARK: - WindowOpener.inheritedWindowSpec

    @Test func inheritedWindowSpecHonorsDirectorySettingAndProfile() throws {
        let suite = "WorkingDirectoryInheritanceTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let local = WindowOpener.inheritedWindowSpec(
            workingDirectory: "/Users/me/project",
            remoteDestination: nil,
            defaults: defaults
        )
        #expect(local.workingDirectory == "/Users/me/project")
        #expect(local.profileID == nil)
        #expect(local.remoteDestination == nil)
        #expect(!local.persistent)

        let explicitProfile = UUID()
        let withProfile = WindowOpener.inheritedWindowSpec(
            profileID: explicitProfile,
            workingDirectory: "/Users/me/project",
            remoteDestination: nil,
            defaults: defaults
        )
        #expect(withProfile.profileID == explicitProfile)
        #expect(withProfile.workingDirectory == "/Users/me/project")

        defaults.set(false, forKey: WindowOpener.newTabsUseCurrentDirectoryKey)
        let disabled = WindowOpener.inheritedWindowSpec(
            profileID: explicitProfile,
            workingDirectory: "/Users/me/project",
            remoteDestination: nil,
            defaults: defaults
        )
        #expect(disabled.profileID == explicitProfile)
        #expect(disabled.workingDirectory == nil)
    }

    @Test func inheritedWindowSpecDoesNotLeakRemoteDirectoryToLocalWindow() throws {
        let suite = "WorkingDirectoryInheritanceTests-remote-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let spec = WindowOpener.inheritedWindowSpec(
            workingDirectory: "/home/remote/repo",
            remoteDestination: "build-host",
            defaults: defaults
        )
        #expect(spec.workingDirectory == nil)
        #expect(spec.remoteDestination == nil)
        #expect(!spec.persistent)
    }

    // MARK: - Symlink matching, remote guard, and unstarted fallback

    @Test func refersToSameDirectoryPreservesSymlinksAndRejectsDifferentPaths() throws {
        let root = try makeTempDir("tecolot-symlink")
        defer { try? FileManager.default.removeItem(at: root) }

        let realDir = root.appendingPathComponent("real", isDirectory: true)
        let otherDir = root.appendingPathComponent("other", isDirectory: true)
        let linkDir = root.appendingPathComponent("link", isDirectory: true)
        try FileManager.default.createDirectory(at: realDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: otherDir, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: linkDir, withDestinationURL: realDir)

        let canonicalReal = try canonicalPath(realDir)
        #expect(TerminalSessionController.refersToSameDirectory(canonicalReal, as: canonicalReal))
        #expect(TerminalSessionController.refersToSameDirectory(realDir.path, as: canonicalReal))
        #expect(TerminalSessionController.refersToSameDirectory(linkDir.path, as: canonicalReal))
        #expect(TerminalSessionController.refersToSameDirectory("/tmp", as: "/private/tmp"))
        #expect(!TerminalSessionController.refersToSameDirectory(otherDir.path, as: canonicalReal))
    }

    @Test func remotePaneUsesOSC7AndNeverInspectsLocalProcesses() {
        let controller = TerminalSessionController(startsProcess: false)
        controller.resolveLaunchIfNeeded(spec: LaunchSpec(remoteDestination: "example-host"), profile: plainShProfile())
        let spy = SpyProcessInspector()
        spy.foregroundGroup = 1234
        spy.directoriesByPID[1234] = "/local/should-not-be-used"

        #expect(controller.resolvedWorkingDirectory(processInspector: spy) == nil)
        #expect(spy.foregroundGroupCalls == 0)
        #expect(spy.workingDirectoryCalls == 0)

        controller.noteDirectoryReport("file://example-host/srv/app")
        #expect(controller.resolvedWorkingDirectory(processInspector: spy) == "/srv/app")
        #expect(spy.foregroundGroupCalls == 0)
        #expect(spy.workingDirectoryCalls == 0)
    }

    @Test func unstartedLocalPaneFallsBackToOSC7ThenLaunchDirectory() {
        let controller = TerminalSessionController(startsProcess: false)
        controller.resolveLaunchIfNeeded(
            spec: LaunchSpec(workingDirectory: "/Users/me/launching"),
            profile: plainShProfile()
        )
        let spy = SpyProcessInspector()
        #expect(controller.resolvedWorkingDirectory(processInspector: spy) == "/Users/me/launching")

        controller.noteDirectoryReport("file://localhost/Users/me/work")
        #expect(controller.resolvedWorkingDirectory(processInspector: spy) == "/Users/me/work")
    }

    // MARK: - Foreground program & root-owned shell edge cases

    @Test func nonShellForegroundProgramAndSudoDoNotOverrideShellOrOSC7Directory() async throws {
        let root = try makeTempDir("tecolot-fg-filter")
        defer { try? FileManager.default.removeItem(at: root) }
        let realRoot = try canonicalPath(root)

        let (pane, terminal) = try await startPlainShPane(in: realRoot)
        defer { pane.terminate() }

        let shellPID = terminal.process.shellPid
        let gitPID: pid_t = shellPID + 1000
        let scriptPID: pid_t = shellPID + 2000
        let nestedShellPID: pid_t = shellPID + 3000
        let sudoPID: pid_t = shellPID + 4000

        // 1. Non-shell foreground leader (git log moved to repo root):
        //    must NOT override OSC 7 or the shell's subdirectory.
        let gitSpy = SpyProcessInspector()
        gitSpy.foregroundGroup = gitPID
        gitSpy.executablePathsByPID[gitPID] = "/usr/bin/git"
        gitSpy.argumentsByPID[gitPID] = ["git", "log"]
        gitSpy.directoriesByPID[gitPID] = "/repo"
        gitSpy.directoriesByPID[shellPID] = "/repo/src/deep"

        #expect(pane.resolvedWorkingDirectory(processInspector: gitSpy) == "/repo/src/deep")
        pane.noteDirectoryReport("file://localhost/repo/src/deep")
        #expect(pane.resolvedWorkingDirectory(processInspector: gitSpy) == "/repo/src/deep")

        // 2. Non-interactive shell script (`sh -c ...`) is also not treated as an interactive shell.
        let scriptSpy = SpyProcessInspector()
        scriptSpy.foregroundGroup = scriptPID
        scriptSpy.executablePathsByPID[scriptPID] = "/bin/sh"
        scriptSpy.argumentsByPID[scriptPID] = ["sh", "-c", "cd /tmp && sleep 5"]
        scriptSpy.directoriesByPID[scriptPID] = "/tmp"
        scriptSpy.directoriesByPID[shellPID] = "/repo/src/deep"
        #expect(pane.resolvedWorkingDirectory(processInspector: scriptSpy) == "/repo/src/deep")

        // 3. Unreadable root-owned foreground leader (for example `sudo -E -s` + `cd /etc` emitting OSC 7):
        //    liveLocalWorkingDirectory returns nil (no shellPID fallback), and both resolvedWorkingDirectory
        //    and insertPathWorkingDirectory keep OSC 7 `/etc`.
        pane.noteDirectoryReport("file://localhost/etc")
        let sudoSpy = SpyProcessInspector()
        sudoSpy.foregroundGroup = sudoPID
        sudoSpy.directoriesByPID[shellPID] = "/Users/me/work"
        #expect(pane.liveLocalWorkingDirectory(using: sudoSpy) == nil)
        #expect(pane.resolvedWorkingDirectory(processInspector: sudoSpy) == "/etc")
        #expect(pane.insertPathWorkingDirectory(processInspector: sudoSpy) == "/etc")

        // 4. Readable interactive nested shell overrides stale OSC 7.
        let nestedSpy = SpyProcessInspector()
        nestedSpy.foregroundGroup = nestedShellPID
        nestedSpy.executablePathsByPID[nestedShellPID] = "/bin/bash"
        nestedSpy.argumentsByPID[nestedShellPID] = ["-bash"]
        nestedSpy.directoriesByPID[nestedShellPID] = "/Users/me/nested"
        nestedSpy.directoriesByPID[shellPID] = "/Users/me/work"
        #expect(pane.resolvedWorkingDirectory(processInspector: nestedSpy) == "/Users/me/nested")

        // 5. Insert Path uses foreground-first lookup so editors like vim after `:cd` complete
        //    against the editor's directory, while resolvedWorkingDirectory keeps the shell directory.
        let vimPID: pid_t = shellPID + 5000
        let vimSpy = SpyProcessInspector()
        vimSpy.foregroundGroup = vimPID
        vimSpy.executablePathsByPID[vimPID] = "/usr/bin/vim"
        vimSpy.argumentsByPID[vimPID] = ["vim", "file.swift"]
        vimSpy.directoriesByPID[vimPID] = "/Users/me/vim-dir"
        vimSpy.directoriesByPID[shellPID] = "/repo/src/deep"
        pane.noteDirectoryReport("file://localhost/repo/src/deep")
        #expect(pane.resolvedWorkingDirectory(processInspector: vimSpy) == "/repo/src/deep")
        #expect(pane.insertPathWorkingDirectory(processInspector: vimSpy) == "/Users/me/vim-dir")
    }

    // MARK: - Persistent pane idle override, child OSC 7 precedence, and exit guard

    @Test func persistentPaneOverridesStaleOSC7WhenIdleAndHonorsOSC7WithChildren() async throws {
        guard PersistentSessions.helperPath != nil else {
            return
        }
        // Keep the runtime directory path short so Unix domain socket paths stay under macOS's 104-byte limit.
        let runtimeDir = URL(fileURLWithPath: "/tmp/tecolot-cwd-rt-\(getpid())", isDirectory: true)
        try FileManager.default.createDirectory(at: runtimeDir, withIntermediateDirectories: true)
        let oldRuntimeDir = ProcessInfo.processInfo.environment["TECOLOT_RUNTIME_DIR"]
        setenv("TECOLOT_RUNTIME_DIR", runtimeDir.path, 1)
        defer {
            if let oldRuntimeDir {
                setenv("TECOLOT_RUNTIME_DIR", oldRuntimeDir, 1)
            } else {
                unsetenv("TECOLOT_RUNTIME_DIR")
            }
            try? FileManager.default.removeItem(at: runtimeDir)
        }

        let dirA = try makeTempDir("tecolot-persist-cwd")
        defer { try? FileManager.default.removeItem(at: dirA) }
        let realA = try canonicalPath(dirA)

        var spec = LaunchSpec(workingDirectory: realA)
        spec.persistent = true
        let pane = TerminalSessionController(startsProcess: true)
        pane.resolveLaunchIfNeeded(spec: spec, profile: plainShProfile(persistent: true))
        let view = try #require(pane.makePersistentView())
        try await waitUntil("persistent session created and connected") {
            pane.persistentSessionID != nil && view.session.state.connected && pane.persistentShellPID > 0
        }
        let sessionID = try #require(pane.persistentSessionID)
        defer {
            pane.terminate()
            try? PersistentSessions.directory().terminate(sessionID, signal: SIGKILL)
        }

        // Without OSC 7, live process inspection returns the persistent shell's live cwd.
        try await waitUntil("persistent shell cwd reaches dirA") {
            pane.resolvedWorkingDirectory() == realA
        }

        // When the persistent shell is idle (no children), live shell cwd overrides a stale OSC 7 report
        // (for example, after `mc` emitted OSC 7 and exited).
        pane.noteDirectoryReport("file://localhost/Users/me/stale-mc")
        #expect(pane.resolvedWorkingDirectory() == realA)

        // When the persistent shell has child processes, OSC 7 takes precedence over polled foreground info.
        pane.noteDirectoryReport("file://localhost/Users/me/newer-osc7")
        let childSpy = SpyProcessInspector()
        childSpy.pidsWithChildren.insert(pane.persistentShellPID)
        childSpy.directoriesByPID[pane.persistentShellPID] = realA
        #expect(pane.resolvedWorkingDirectory(processInspector: childSpy) == "/Users/me/newer-osc7")
        #expect(childSpy.workingDirectoryCalls == 0)

        // After the persistent session exits, neither liveLocalWorkingDirectory nor insertPathWorkingDirectory
        // inspects the old PID.
        pane.sendLiteralText("exit\n")
        try await waitUntil("persistent session exits") {
            view.session.state.exitStatus != nil
        }
        let postExitSpy = SpyProcessInspector()
        postExitSpy.directoriesByPID[pane.persistentShellPID] = "/recycled/other-process"
        #expect(pane.liveLocalWorkingDirectory(using: postExitSpy) == nil)
        #expect(pane.insertPathWorkingDirectory(processInspector: postExitSpy) == "/Users/me/newer-osc7")
        #expect(postExitSpy.workingDirectoryCalls == 0)
    }

    // MARK: - Live PTY integration

    @Test func liveShellWithoutOSC7ResolvesCwdTracksSubshellAndOverridesStaleOSC7() async throws {
        let root = try makeTempDir("tecolot-live-cwd")
        defer { try? FileManager.default.removeItem(at: root) }

        let dirA = root.appendingPathComponent("dirA", isDirectory: true)
        let dirB = root.appendingPathComponent("dirB", isDirectory: true)
        let linkA = root.appendingPathComponent("linkA", isDirectory: true)
        try FileManager.default.createDirectory(at: dirA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dirB, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: linkA, withDestinationURL: dirA)

        let realA = try canonicalPath(dirA)
        let realB = try canonicalPath(dirB)

        let (pane, terminal) = try await startPlainShPane(in: realA)
        defer { pane.terminate() }

        // 1. Shell without OSC 7: currentWorkingDirectory is nil, resolvedWorkingDirectory uses live process cwd.
        try await waitUntil("live cwd reaches dirA") {
            pane.resolvedWorkingDirectory() == realA
        }
        #expect(pane.currentWorkingDirectory == nil)
        #expect(pane.resolvedWorkingDirectory() == realA)

        // Split pane inherits the live working directory even without OSC 7.
        let split = TerminalSessionController(startsProcess: false)
        split.prepareForSplit(from: pane)
        #expect(split.launchDirectory == realA)

        // 2. Shell cd's to dirB without emitting OSC 7.
        terminal.send(txt: "cd '\(realB)'\n")
        try await waitUntil("live cwd reaches dirB after cd") {
            pane.resolvedWorkingDirectory() == realB
        }
        #expect(pane.currentWorkingDirectory == nil)

        // 3. Stale OSC 7 (for example, mc emitted OSC 7 for dirA and exited while shell is in dirB):
        //    live-first overrides the stale OSC 7 path.
        let staleURL = URL(fileURLWithPath: realA).absoluteString
        pane.noteDirectoryReport(staleURL)
        #expect(pane.currentWorkingDirectory == dirA.standardizedFileURL.path)
        #expect(pane.resolvedWorkingDirectory() == realB)

        // 4. Symlink preservation: when OSC 7 points to a symlink to the live directory, keep the symlink path.
        terminal.send(txt: "cd '\(realA)'\n")
        try await waitUntil("live cwd returns to dirA") {
            pane.liveLocalWorkingDirectory() == realA
        }
        pane.noteDirectoryReport("file://localhost\(linkA.path)")
        #expect(pane.resolvedWorkingDirectory() == linkA.path)

        // 5. Foreground process group leader (`tcgetpgrp`): launch an interactive foreground subshell
        //    that cd's to dirB while the parent shell stays in dirA, then exit it.
        terminal.send(txt: "/bin/sh -i\n")
        let parentPID = terminal.process.shellPid
        try await waitUntil("foreground process group changes to nested subshell") {
            let group = SystemTerminalProcessInspector().foregroundProcessGroup(for: terminal.process.childfd)
            return group != nil && group != parentPID
        }
        terminal.send(txt: "cd '\(realB)'\n")
        try await waitUntil("tcgetpgrp leader cwd reflects subshell dirB") {
            pane.resolvedWorkingDirectory() == realB
        }

        // Exit nested subshell: control returns to parent shell in dirA (with linkA OSC 7 matching dirA).
        terminal.send(txt: "exit\n")
        try await waitUntil("cwd reverts to parent shell after subshell exits") {
            pane.liveLocalWorkingDirectory() == realA
        }
        #expect(pane.resolvedWorkingDirectory() == linkA.path)
    }
}
