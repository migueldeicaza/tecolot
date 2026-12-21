import AppKit
import Darwin
import TecolotProcessInfo
import TecolotWire
import Testing
@testable import Tecolot

struct TerminalForegroundJobIconResolverTests {
    @Test func inspectorFindsCurrentProcessInItsGroup() {
        let processes = SystemTerminalProcessInspector().foregroundProcesses(in: getpgrp())
        #expect(processes.contains {
            $0.processID == getpid() && $0.startSeconds > 0 && $0.executablePath != nil && $0.didExec == true
        })
        #expect(SystemTerminalProcessInspector().foregroundProcesses(in: -1).isEmpty)
    }

    @Test func unprobedPanePollsAtActiveRateWhileProbedDeletedBinarySettles() {
        #expect(
            TerminalPaneWorkspace.localProcessSchedule(
                wantsProgramInfo: true,
                panes: [(schedule: .idle, hasProbed: false)]
            ) == .active
        )
        // Once probed (even if executable path was nil because binary was deleted), settles to .idle!
        #expect(
            TerminalPaneWorkspace.localProcessSchedule(
                wantsProgramInfo: true,
                panes: [(schedule: .idle, hasProbed: true)]
            ) == .idle
        )
        #expect(
            TerminalPaneWorkspace.localProcessSchedule(
                wantsProgramInfo: true,
                panes: [(schedule: .immediate, hasProbed: false)]
            ) == .immediate
        )
        #expect(
            TerminalPaneWorkspace.localProcessSchedule(
                wantsProgramInfo: false,
                panes: [(schedule: .immediate, hasProbed: false)]
            ) == .idle
        )
    }

    @Test func localProcessSchedulePrioritizesImmediateOverActiveOverFallback() {
        #expect(
            TerminalPaneWorkspace.localProcessSchedule(
                wantsProgramInfo: true,
                panes: [(schedule: .fallback, hasProbed: true)]
            ) == .fallback
        )
        #expect(
            TerminalPaneWorkspace.localProcessSchedule(
                wantsProgramInfo: true,
                panes: [
                    (schedule: .fallback, hasProbed: true),
                    (schedule: .active, hasProbed: true),
                ]
            ) == .active
        )
        #expect(
            TerminalPaneWorkspace.localProcessSchedule(
                wantsProgramInfo: true,
                panes: [(schedule: .fallback, hasProbed: false)]
            ) == .active
        )
        #expect(
            TerminalPaneWorkspace.localProcessSchedule(
                wantsProgramInfo: true,
                panes: [
                    (schedule: .fallback, hasProbed: true),
                    (schedule: .immediate, hasProbed: true),
                ]
            ) == .immediate
        )
    }

    @Test func wakeDeadlineMatchesSchedule() {
        let now = ContinuousClock.now
        #expect(TerminalPaneWorkspace.wakeDeadline(for: .idle, now: now) == nil)
        #expect(TerminalPaneWorkspace.wakeDeadline(for: .immediate, now: now) == now)
        #expect(TerminalPaneWorkspace.wakeDeadline(for: .active, now: now) == now + .seconds(1))
        #expect(TerminalPaneWorkspace.wakeDeadline(for: .fallback, now: now) == now + .seconds(5))
    }

    @Test func earlierDeadlineWinsForTaskRestart() {
        let now = ContinuousClock.now
        #expect(
            TerminalPaneWorkspace.nextTaskStartWake(
                schedule: .active, hasTask: false, currentWake: nil,
                probeActiveImmediately: true, now: now
            ) == now
        )
        #expect(
            TerminalPaneWorkspace.nextTaskStartWake(
                schedule: .fallback, hasTask: false, currentWake: nil,
                probeActiveImmediately: true, now: now
            ) == now
        )
        #expect(
            TerminalPaneWorkspace.nextTaskStartWake(
                schedule: .fallback, hasTask: false, currentWake: nil,
                probeActiveImmediately: false, now: now
            ) == now + .seconds(5)
        )
        #expect(
            TerminalPaneWorkspace.nextTaskStartWake(
                schedule: .fallback, hasTask: true, currentWake: now + .seconds(4),
                probeActiveImmediately: true, now: now
            ) == nil
        )
        #expect(
            TerminalPaneWorkspace.nextTaskStartWake(
                schedule: .active, hasTask: true, currentWake: now + .seconds(4),
                probeActiveImmediately: false, now: now
            ) == now + .seconds(1)
        )
        #expect(
            TerminalPaneWorkspace.nextTaskStartWake(
                schedule: .active, hasTask: true, currentWake: now + .milliseconds(400),
                probeActiveImmediately: false, now: now
            ) == nil
        )
        #expect(
            TerminalPaneWorkspace.nextTaskStartWake(
                schedule: .immediate, hasTask: true, currentWake: now + .milliseconds(400),
                probeActiveImmediately: false, now: now
            ) == now
        )
        #expect(
            TerminalPaneWorkspace.nextTaskStartWake(
                schedule: .immediate, hasTask: true, currentWake: nil,
                probeActiveImmediately: true, now: now
            ) == nil
        )
    }

    @MainActor
    @Test func osc7501AppClaimFallsThroughWorksWithDisabledIdleAndClearsOnDropTransientAndGroupChange() throws {
        let controller = TerminalSessionController(startsProcess: false)
        defer { controller.terminate() }

        // Process is vim in group 200.
        let vimFacts = ProcessFacts(pid: 200, startTime: 1, name: "vim", path: "/usr/bin/vim")
        controller.updateForegroundSelection(
            ForegroundSelection(group: 200, leader: vimFacts, candidates: [vimFacts], hasPendingExec: false)
        )
        #expect(controller.panePresentation.program?.id == "vim")
        #expect(controller.windowPresentation.program?.id == "vim")

        // Unknown `app=foo` falls through to vim.
        controller.programStatus.receive(ProgramStatusMessage(records: [
            WireProgramStatus(state: .working, app: "foo", reportTime: 1),
        ]))
        #expect(controller.panePresentation.program?.id == "vim")

        // `state=idle:app=claude-code` sets icon even when `idle` badges are disabled in Activity preferences.
        let key = ProgramActivityPreferences.idleKey
        let previousIdle = UserDefaults.standard.object(forKey: key)
        UserDefaults.standard.set(false, forKey: key)
        ProgramActivitySettings.shared.refresh()
        defer {
            if let previousIdle {
                UserDefaults.standard.set(previousIdle, forKey: key)
            } else {
                UserDefaults.standard.removeObject(forKey: key)
            }
            ProgramActivitySettings.shared.refresh()
        }
        controller.programStatus.receive(ProgramStatusMessage(records: [
            WireProgramStatus(state: .idle, app: "claude-code", reportTime: 2),
        ]))
        #expect(controller.programStatus.tabStatus.app == nil)
        #expect(controller.panePresentation.program?.id == "claude")
        #expect(controller.windowPresentation.program?.id == "claude")

        // `state=done:app=claude-code` keeps icon while open, then clears on `dropTransient()` (OSC 133 A)
        // while keeping the `done` record intact.
        controller.programStatus.receive(ProgramStatusMessage(records: [
            WireProgramStatus(state: .done, app: "claude-code", reportTime: 3),
        ]))
        #expect(controller.panePresentation.program?.id == "claude")
        controller.programStatus.dropTransient()
        #expect(controller.programStatus.activeAppClaim == nil)
        #expect(controller.panePresentation.program?.id == "vim")

        // Re-sending the same `done` report (e.g. outputSerial bump) does not resurrect the cleared icon claim.
        controller.programStatus.receive(ProgramStatusMessage(records: [
            WireProgramStatus(state: .done, app: "claude-code", reportTime: 3),
        ]))
        #expect(controller.panePresentation.program?.id == "vim")

        // New `state=done:app=codex` in group 200 clears on pgrp change to group 100 (shell without OSC 133).
        controller.programStatus.receive(ProgramStatusMessage(records: [
            WireProgramStatus(state: .done, app: "codex", reportTime: 4),
        ]))
        #expect(controller.panePresentation.program?.id == "codex")
        let zshFacts = ProcessFacts(pid: 100, startTime: 1, name: "zsh", path: "/bin/zsh")
        controller.updateForegroundSelection(
            ForegroundSelection(group: 100, leader: zshFacts, candidates: [zshFacts], hasPendingExec: false)
        )
        #expect(controller.programStatus.activeAppClaim == nil)
        #expect(controller.panePresentation.program?.id == nil)
        #expect(controller.panePresentation.program?.label == "Terminal")

        // Clearing OS process facts ("Track running programs" off) still lets OSC 7501 `app=` work.
        controller.clearDetectedProgramFacts()
        controller.programStatus.receive(ProgramStatusMessage(records: [
            WireProgramStatus(state: .working, app: "claude-code", reportTime: 5),
        ]))
        #expect(controller.panePresentation.program?.id == "claude")
    }

    @MainActor
    @Test func racedNilSelectionKeepsPreviousProgramAndAppClaim() {
        let controller = TerminalSessionController(startsProcess: false)
        defer { controller.terminate() }

        let vimFacts = ProcessFacts(pid: 200, startTime: 1, name: "vim", path: "/usr/bin/vim")
        controller.updateForegroundSelection(
            ForegroundSelection(group: 200, leader: vimFacts, candidates: [vimFacts], hasPendingExec: false)
        )
        controller.programStatus.receive(ProgramStatusMessage(records: [
            WireProgramStatus(state: .working, app: "claude-code", reportTime: 10),
        ]))
        #expect(controller.panePresentation.program?.id == "claude")

        // A raced probe returns `nil` — must NOT wipe candidates or the active app claim (review #2).
        controller.updateForegroundSelection(nil)
        #expect(controller.programStatus.activeAppClaim == "claude-code")
        #expect(controller.panePresentation.program?.id == "claude")

        // Dropping the claim reveals vim is still intact.
        controller.programStatus.dropTransient()
        #expect(controller.panePresentation.program?.id == "vim")
    }

    @MainActor
    @Test func persistentPaneAppClaimUsesHelperForegroundGroupAcrossStaleAndFastTransitions() {
        let controller = TerminalSessionController(startsProcess: false)
        defer { controller.terminate() }

        // Previous command in persistent pane was vim (pid 200).
        let vimInfo = SessionInfoMessage(
            shellPID: 100,
            shellName: "zsh",
            foreground: WireProcess(pid: 200, name: "vim", path: "/usr/bin/vim"),
            hasChildren: true,
            candidates: [ProcessFacts(pid: 200, startTime: 1, name: "vim", path: "/usr/bin/vim")]
        )
        controller.handlePersistentEvent(.info(vimInfo))
        #expect(controller.panePresentation.program?.id == "vim")

        // Case 1 (stale previous group): claude (pid 300) emits OSC 7501 `app=claude-code`
        // BEFORE `SessionInfo(300)` arrives; helper includes `foregroundGroup: 300`.
        controller.programStatus.receive(ProgramStatusMessage(
            records: [WireProgramStatus(state: .working, app: "claude-code", reportTime: 20)],
            foregroundGroup: 300
        ))
        #expect(controller.panePresentation.program?.id == "claude")

        // Next `SessionInfo(300)` matches `foregroundGroup: 300` -> keeps the claim.
        let claudeInfo = SessionInfoMessage(
            shellPID: 100,
            shellName: "zsh",
            foreground: WireProcess(pid: 300, name: "node", path: "/opt/bin/node"),
            hasChildren: true,
            candidates: [ProcessFacts(pid: 300, startTime: 2, name: "node", path: "/opt/bin/node")]
        )
        controller.handlePersistentEvent(.info(claudeInfo))
        #expect(controller.programStatus.activeAppClaim == "claude-code")
        #expect(controller.panePresentation.program?.id == "claude")

        // Case 2 (fast `claude; vim` without probe seeing shell): claude emits `done` at pgrp 300,
        // exits, and vim (pid 400) starts immediately before any shell probe runs.
        controller.programStatus.receive(ProgramStatusMessage(
            records: [WireProgramStatus(state: .done, app: "claude-code", reportTime: 21)],
            foregroundGroup: 300
        ))
        #expect(controller.panePresentation.program?.id == "claude")

        let nextVimInfo = SessionInfoMessage(
            shellPID: 100,
            shellName: "zsh",
            foreground: WireProcess(pid: 400, name: "vim", path: "/usr/bin/vim"),
            hasChildren: true,
            candidates: [ProcessFacts(pid: 400, startTime: 3, name: "vim", path: "/usr/bin/vim")]
        )
        controller.handlePersistentEvent(.info(nextVimInfo))
        // `400 != 300` -> clears Claude's claim immediately; vim does NOT inherit Claude's icon!
        #expect(controller.programStatus.activeAppClaim == nil)
        #expect(controller.panePresentation.program?.id == "vim")

        // Case 3 (host `dropTransient()` on plain ssh OSC 133 A): `foregroundGroup` drops to 0
        // for the same `done` record -> clears icon claim while preserving completion state.
        controller.programStatus.receive(ProgramStatusMessage(
            records: [WireProgramStatus(state: .done, app: "codex", reportTime: 22)],
            foregroundGroup: 400
        ))
        #expect(controller.panePresentation.program?.id == "codex")
        controller.programStatus.receive(ProgramStatusMessage(
            records: [WireProgramStatus(state: .done, app: "codex", reportTime: 22)],
            foregroundGroup: 0
        ))
        #expect(controller.programStatus.activeAppClaim == nil)
        #expect(controller.panePresentation.program?.id == "vim")
    }

    @MainActor
    @Test func tabTitleReadsFocusedPaneProgramWithoutCrossPaneLeak() throws {
        let workspace = TerminalPaneWorkspace(startsProcesses: false)
        let first = try #require(workspace.focusedController)
        workspace.split(first, direction: .right)
        let second = try #require(workspace.focusedController)
        let tab = TerminalTab(workspace: workspace)

        let vimFacts = ProcessFacts(pid: 200, startTime: 1, name: "vim", path: "/usr/bin/vim")
        first.updateForegroundSelection(
            ForegroundSelection(group: 200, leader: vimFacts, candidates: [vimFacts], hasPendingExec: false)
        )
        // Unfocused pane emits OSC 7501 app=claude-code; focused pane (`second`) has no app claim.
        first.programStatus.receive(ProgramStatusMessage(records: [
            WireProgramStatus(state: .working, app: "claude-code", reportTime: 1),
        ]))
        let nodeScript = ProcessFacts(
            pid: 300,
            startTime: 1,
            name: "node",
            path: "/opt/bin/node",
            argv0: "node",
            script: "/Users/a/src/j/dist/cli.js"
        )
        second.updateForegroundSelection(
            ForegroundSelection(group: 300, leader: nodeScript, candidates: [nodeScript], hasPendingExec: false)
        )
        if tab.prefersGeneratedTitle {
            #expect(tab.titleParts.primary == "j")
            workspace.markFocused(first)
            #expect(tab.titleParts.primary == "Claude Code")
        }
    }

    private final class VisibleTestWindow: NSWindow {
        override var isVisible: Bool { true }
        override var occlusionState: NSWindow.OcclusionState { [.visible] }
    }

    @MainActor
    @Test func backgroundGroupTabNeedsProcessInspectionWhenVisibleInSidebar() throws {
        let suite = "BackgroundSidebarInspection-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(SidebarPreferences.Style.left.rawValue, forKey: ProgramActivityPreferences.tabStyleKey)

        let manager = TerminalWindowManager(registry: TerminalSessionRegistry())
        manager.makeWindow = {
            TerminalWindowController(group: $0, manager: manager, defaults: defaults)
        }
        let activeTab = TerminalTab(startsProcesses: false)
        let activeGroup = manager.newGroup(tab: activeTab)
        let backgroundTab = TerminalTab(startsProcesses: false)
        let backgroundGroup = manager.newGroup(tab: backgroundTab)
        let owner = try #require(manager.openWindow(group: activeGroup) as? TerminalWindowController)

        // Model a visible, unoccluded window independently of WindowServer state.
        let testWindow = VisibleTestWindow(
            contentRect: NSRect(x: 0, y: 0, width: 900, height: 600),
            styleMask: [.titled, .resizable, .closable],
            backing: .buffered,
            defer: false
        )
        testWindow.isReleasedWhenClosed = false
        let originalContent = owner.window?.contentView
        owner.window?.orderOut(nil)
        testWindow.contentView = originalContent
        owner.window = testWindow
        defer {
            testWindow.orderOut(nil)
            owner.close()
            manager.closeGroup(backgroundGroup)
            manager.closeGroup(activeGroup)
        }

        // Background group has no owning window.
        #expect(manager.window(showing: backgroundGroup) == nil)
        owner.sidebar.isHidden = false
        owner.sidebar.reload()
        testWindow.layoutIfNeeded()
        owner.sidebar.layoutSubtreeIfNeeded()

        #expect(owner.sidebar.hasVisibleCell(for: backgroundTab))
        #expect(backgroundTab.workspace.needsProcessInspection)

        // Once the background group is collapsed/hidden out of visibleRect, inspection stops.
        manager.setCollapsed(true, group: backgroundGroup)
        owner.sidebar.reload()
        owner.sidebar.layoutSubtreeIfNeeded()
        #expect(!owner.sidebar.hasVisibleCell(for: backgroundTab))
        #expect(!backgroundTab.workspace.needsProcessInspection)
    }

    @Test func darwinIntegrationDeletedBinaryAndCustomArgv0UnderPTY() throws {
        // Compile a tiny sleep helper binary in a temp directory so macOS code signing permits execution.
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("pfacts-int-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let sourceURL = tempDir.appendingPathComponent("sleeper.c")
        let binaryURL = tempDir.appendingPathComponent("sleeper")
        let source = """
        #include <unistd.h>
        int main(void) {
            write(1, "READY\\n", 6);
            sleep(30);
            return 0;
        }
        """
        try source.write(to: sourceURL, atomically: true, encoding: .utf8)

        let compile = Process()
        compile.executableURL = URL(fileURLWithPath: "/usr/bin/clang")
        compile.arguments = [sourceURL.path, "-o", binaryURL.path]
        try compile.run()
        compile.waitUntilExit()
        guard compile.terminationStatus == 0 else {
            return
        }

        // Create a PTY pair and fork/exec our helper with custom argv0 = "claude".
        var master: Int32 = -1
        var slave: Int32 = -1
        guard openpty(&master, &slave, nil, nil, nil) == 0 else {
            return
        }
        defer {
            close(master)
            close(slave)
        }

        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_adddup2(&actions, slave, STDIN_FILENO)
        posix_spawn_file_actions_adddup2(&actions, slave, STDOUT_FILENO)
        posix_spawn_file_actions_adddup2(&actions, slave, STDERR_FILENO)

        var attr: posix_spawnattr_t?
        posix_spawnattr_init(&attr)
        defer { posix_spawnattr_destroy(&attr) }
        posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETSID))

        var childPID: pid_t = 0
        let argv0 = strdup("claude")
        defer { free(argv0) }
        var argv: [UnsafeMutablePointer<CChar>?] = [argv0, nil]
        let spawnStatus = posix_spawn(&childPID, binaryURL.path, &actions, &attr, &argv, environ)
        guard spawnStatus == 0, childPID > 0 else {
            return
        }
        defer {
            kill(childPID, SIGKILL)
            var status: Int32 = 0
            waitpid(childPID, &status, 0)
        }

        // Wait for "READY\n" so the child has finished exec.
        var readyBuf = [UInt8](repeating: 0, count: 16)
        _ = read(master, &readyBuf, readyBuf.count)

        // Make the child's session/pgrp foreground on the PTY (or inspect directly via reader).
        var reader = ProcessFactsReader()
        var seen: Set<ProcessFactsReader.CacheKey> = []
        let now = reader.system.nowMicroseconds()
        let beforeDelete = try #require(
            reader.readProcess(pid: childPID, expectedGroup: nil, nowMicroseconds: now, seenKeys: &seen)
        )
        #expect(beforeDelete.facts.argv0 == "claude")
        #expect(beforeDelete.facts.invokedPath == binaryURL.path)
        #expect(ProgramGlyphCatalog.matcher.match(candidates: [beforeDelete.facts], isLocal: true).id == "claude")

        // Delete the binary while the process is still running; argv0 + invokedPath still match Claude.
        try FileManager.default.removeItem(at: binaryURL)
        reader.clearCache()
        seen.removeAll()
        let afterDelete = try #require(
            reader.readProcess(pid: childPID, expectedGroup: nil, nowMicroseconds: now, seenKeys: &seen)
        )
        #expect(afterDelete.facts.argv0 == "claude")
        let match = ProgramGlyphCatalog.matcher.match(candidates: [afterDelete.facts], isLocal: true)
        #expect(match.id == "claude")
    }
}
