import Foundation
import Testing
@testable import Tecolot
import TecolotSessionDirectory

@Suite("ProgramResume App Policy & Trust")
struct ProgramResumeAppTests {
    @Test func terminalEnvironmentStripsInheritedResumeVariables() {
        let env = TerminalEnvironment.base(
            parentEnvironment: [
                "HOME": "/Users/test",
                "OSC7577_TOKEN": "outer-rex-token",
                "TECOLOT_RESUME_FILE": "/tmp/outer-resume",
                "TECOLOT_RESUME_CUSTOM": "1",
                "KEEP_ME": "yes"
            ],
            termName: "xterm-256color"
        )
        #expect(!env.contains { $0.hasPrefix("OSC7577_TOKEN=") })
        #expect(!env.contains { $0.hasPrefix("TECOLOT_RESUME_") })
        #expect(env.contains("KEEP_ME=yes"))
    }

    @Test @MainActor func trustStoreMatchesBareNameStrictlyAndEnforcesDenylistAndScope() {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("trust-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: tmp) }
        let store = ResumeTrustStore(fileURL: tmp, persists: false)
        let user = ProgramResumeHandoff.currentUser()

        let bareNvim = ProgramResumeRecord(argv: ["nvim", "-S", "s.vim"], uid: user.uid, username: user.username)
        let spoofedPathNvim = ProgramResumeRecord(argv: ["/tmp/x/nvim", "-S", "s.vim"], uid: user.uid, username: user.username)
        let exactPathNvim = ProgramResumeRecord(argv: ["/opt/homebrew/bin/nvim"], uid: user.uid, username: user.username)

        // Trust bare `nvim` locally
        #expect(store.trust(record: bareNvim, remoteDestination: nil))
        #expect(store.isTrusted(bareNvim, remoteDestination: nil))
        // MUST NOT match `/tmp/x/nvim`!
        #expect(!store.isTrusted(spoofedPathNvim, remoteDestination: nil))
        // MUST NOT match on a remote host!
        #expect(!store.isTrusted(bareNvim, remoteDestination: "alice@example.com"))

        // Trust exact absolute path locally
        #expect(store.trust(record: exactPathNvim, remoteDestination: nil))
        #expect(store.isTrusted(exactPathNvim, remoteDestination: nil))
        #expect(!store.isTrusted(spoofedPathNvim, remoteDestination: nil))

        // Denylisted shells, wrappers, and interpreters cannot be trusted via one-click
        for blocked in ["sh", "bash", "zsh", "fish", "sudo", "env", "osascript", "python3", "python3.12", "node", "perl", "ruby", "curl"] {
            let rec = ProgramResumeRecord(argv: [blocked, "-c", "id"], uid: user.uid, username: user.username)
            #expect(ResumeTrustStore.isDenylisted(blocked))
            #expect(!store.trust(record: rec, remoteDestination: nil))
            #expect(!store.isTrusted(rec, remoteDestination: nil))
        }
    }

    @Test @MainActor func decisionEnforcesSameUserExplicitCwdBlockingAndCrashGuard() {
        let suiteName = "tecolot-resume-decision-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let tmpTrust = FileManager.default.temporaryDirectory.appendingPathComponent("trust-\(UUID().uuidString).json")
        let trust = ResumeTrustStore(fileURL: tmpTrust, persists: false)
        let user = ProgramResumeHandoff.currentUser()

        let rec = ProgramResumeRecord(
            argv: ["nvim", "-S", "s.vim"],
            cwd: "/existing/dir",
            cwdSource: .explicitCwd,
            uid: user.uid,
            username: user.username
        )
        #expect(trust.trust(record: rec, remoteDestination: nil))

        // Default mode is Ask
        if case .ask(let r, let dir) = TerminalSessionController.evaluateLocalResumeDecision(
            record: rec, paneDirectory: "/pane", downgradeToAsk: false, defaults: defaults, trustStore: trust,
            isDirectory: { $0 == "/existing/dir" }
        ) {
            #expect(r == rec && dir == "/existing/dir")
        } else {
            Issue.record("Expected .ask in default mode")
        }

        // Automatic mode with trusted program -> autoResume
        defaults.set(ProgramResumeMode.automatic.rawValue, forKey: ProgramResumePreferences.modeKey)
        if case .autoResume(let r, let dir) = TerminalSessionController.evaluateLocalResumeDecision(
            record: rec, paneDirectory: "/pane", downgradeToAsk: false, defaults: defaults, trustStore: trust,
            isDirectory: { $0 == "/existing/dir" }
        ) {
            #expect(r == rec && dir == "/existing/dir")
        } else {
            Issue.record("Expected .autoResume for trusted program")
        }

        // Crash-loop guard (downgradeToAsk == true) -> downgrades to Ask
        if case .ask = TerminalSessionController.evaluateLocalResumeDecision(
            record: rec, paneDirectory: "/pane", downgradeToAsk: true, defaults: defaults, trustStore: trust,
            isDirectory: { $0 == "/existing/dir" }
        ) {
            // ok
        } else {
            Issue.record("Expected downgrade to .ask when downgradeToAsk is true")
        }

        // Missing explicit cwd -> MUST block resume (never fall back to paneDirectory!)
        if case .blockedMissingExplicitCwd(let prog) = TerminalSessionController.evaluateLocalResumeDecision(
            record: rec, paneDirectory: "/pane", downgradeToAsk: false, defaults: defaults, trustStore: trust,
            isDirectory: { $0 == "/pane" }
        ) {
            #expect(prog == "nvim")
        } else {
            Issue.record("Expected .blockedMissingExplicitCwd when explicit cwd is missing")
        }

        // Different user -> MUST discard (.none)
        var foreignUserRec = rec
        foreignUserRec.username = user.username + "-other"
        if case .none = TerminalSessionController.evaluateLocalResumeDecision(
            record: foreignUserRec, paneDirectory: "/pane", downgradeToAsk: false, defaults: defaults, trustStore: trust,
            isDirectory: { _ in true }
        ) {
            // ok
        } else {
            Issue.record("Expected .none when restoring user differs")
        }

        // Off mode -> .none
        defaults.set(ProgramResumeMode.off.rawValue, forKey: ProgramResumePreferences.modeKey)
        if case .none = TerminalSessionController.evaluateLocalResumeDecision(
            record: rec, paneDirectory: "/pane", downgradeToAsk: false, defaults: defaults, trustStore: trust,
            isDirectory: { _ in true }
        ) {
            // ok
        } else {
            Issue.record("Expected .none when mode is .off")
        }
    }

    @Test @MainActor func remoteDecisionUsesRemoteCwdFlagAndScopedTrust() {
        let suiteName = "tecolot-resume-remote-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let tmpTrust = FileManager.default.temporaryDirectory.appendingPathComponent("trust-\(UUID().uuidString).json")
        let trust = ResumeTrustStore(fileURL: tmpTrust, persists: false)
        let rec = ProgramResumeRecord(
            argv: ["nvim", "-S", "s.vim"],
            cwd: "/srv/project",
            cwdSource: .explicitCwd,
            uid: 1000,
            username: "alice"
        )
        #expect(trust.trust(record: rec, remoteDestination: "alice@host-a"))
        defaults.set(ProgramResumeMode.automatic.rawValue, forKey: ProgramResumePreferences.modeKey)

        // Trusted remote host with existing remote explicit cwd -> autoResume
        let okState = DurableSessionState(
            id: "0123456789abcdef",
            launch: SessionLaunch(executable: "/bin/bash", environment: []),
            resumeProgram: rec,
            resumeExplicitCwdExists: true
        )
        if case .autoResume(let r, _) = TerminalSessionController.evaluateRemoteResumeDecision(
            endedState: okState, remoteDestination: "alice@host-a", downgradeToAsk: false,
            defaults: defaults, trustStore: trust
        ) {
            #expect(r == rec)
        } else {
            Issue.record("Expected .autoResume for trusted remote host")
        }

        // Different remote host -> Ask (not trusted)
        if case .ask = TerminalSessionController.evaluateRemoteResumeDecision(
            endedState: okState, remoteDestination: "alice@host-b", downgradeToAsk: false,
            defaults: defaults, trustStore: trust
        ) {
            // ok
        } else {
            Issue.record("Expected .ask for untrusted remote host")
        }

        // Missing remote explicit cwd -> blockedMissingExplicitCwd
        let missingCwdState = DurableSessionState(
            id: "0123456789abcdef",
            launch: SessionLaunch(executable: "/bin/bash", environment: []),
            resumeProgram: rec,
            resumeExplicitCwdExists: false
        )
        if case .blockedMissingExplicitCwd(let prog) = TerminalSessionController.evaluateRemoteResumeDecision(
            endedState: missingCwdState, remoteDestination: "alice@host-a", downgradeToAsk: false,
            defaults: defaults, trustStore: trust
        ) {
            #expect(prog == "nvim")
        } else {
            Issue.record("Expected .blockedMissingExplicitCwd when remote explicit cwd is missing")
        }
    }

    @Test @MainActor func persistentNonLoginProfileUsesLoginShellForFallback() {
        var profile = TerminalProfile(name: "Test")
        profile.shell = .command("/usr/bin/top", runInShell: false)
        var launch = SessionLaunch(executable: "/usr/bin/top", environment: [])
        let rec = ProgramResumeRecord(
            argv: ["nvim", "-S", "s.vim"],
            cwd: "/tmp",
            cwdSource: .explicitCwd,
            isInitialProcess: false,
            uid: 501,
            username: "miguel"
        )
        TerminalSessionController.applyResumeToSessionLaunch(
            &launch,
            profile: profile,
            record: rec,
            resolvedDirectory: "/tmp"
        )
        #expect(launch.resumeHandoffPath == nil)
        #expect(launch.executable != "/usr/bin/top")
    }

    @Test @MainActor func busyPaneKeepsPendingRecordAndBannerWithBusyNotice() async throws {
        let controller = TerminalSessionController(startsProcess: false)
        _ = controller.makeTerminalView()
        let user = ProgramResumeHandoff.currentUser()
        let rec = ProgramResumeRecord(
            argv: ["nvim", "-S", "s.vim"],
            cwd: "/tmp",
            cwdSource: .explicitCwd,
            uid: user.uid,
            username: user.username
        )
        controller.showProgramResumeBanner(for: rec, resolvedDirectory: "/tmp")
        let originalText = controller.programResumeBanner?.text
        #expect(controller.pendingResumeRecord == rec)
        #expect(controller.programResumeBanner != nil)

        // Simulate clicking Resume while a foreground command is running.
        controller.resumePendingProgram(alwaysTrust: false, isIdleOverride: false)

        // Record and banner MUST remain intact, and the banner shows a busy notice.
        #expect(controller.pendingResumeRecord == rec)
        #expect(controller.programResumeBanner != nil)
        #expect(controller.programResumeBanner?.text.contains("Pane is busy") == true)

        // Busy notice automatically reverts to the original prompt text.
        controller.programResumeBanner?.showBusyNotice(resetAfter: 0.05)
        try await Task.sleep(for: .milliseconds(120))
        #expect(controller.programResumeBanner?.text == originalText)
    }

    @Test @MainActor func saveForTerminationDeletesPreservedRemoteStatesBeforeReplying() async {
        // Case 1: window restoration enabled and ready.
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("restore-quit-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let manager = TerminalWindowManager(registry: TerminalSessionRegistry())
        let store = RestoreStore(directory: dir, isEnabled: true, manager: manager, startsProcesses: false)
        store.retryRestorationRecovery()
        #expect(store.isReady)

        let tab = TerminalTab(spec: LaunchSpec(), startsProcesses: false)
        manager.newGroup(tab: tab)
        let controller = tab.loadedWorkspace!.controllers[0]
        controller.pendingRemoteRestoredStateID = "0123456789abcdef"

        let deleted = LockedBox<[String]>([])
        controller.remoteStateDeleteHook = { stateID, completion in
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.05) {
                deleted.withLock { $0.append(stateID) }
                completion()
            }
        }

        await withCheckedContinuation { continuation in
            store.saveForTermination {
                continuation.resume()
            }
        }
        #expect(deleted.value == ["0123456789abcdef"])
        #expect(controller.pendingRemoteRestoredStateID == nil)

        // Case 2: window restoration disabled still deletes preserved remote states on quit.
        let disabledStore = RestoreStore(directory: dir, isEnabled: false, manager: manager, startsProcesses: false)
        controller.pendingRemoteRestoredStateID = "fedcba9876543210"
        await withCheckedContinuation { continuation in
            disabledStore.saveForTermination {
                continuation.resume()
            }
        }
        #expect(deleted.value == ["0123456789abcdef", "fedcba9876543210"])
        #expect(controller.pendingRemoteRestoredStateID == nil)
    }
}

private final class LockedBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: T
    init(_ value: T) { self.storage = value }
    var value: T {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }
    func withLock(_ body: (inout T) -> Void) {
        lock.lock()
        defer { lock.unlock() }
        body(&storage)
    }
}
