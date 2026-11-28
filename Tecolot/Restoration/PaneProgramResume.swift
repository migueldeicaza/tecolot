//
//  PaneProgramResume.swift
//  Tecolot
//
//  Evaluates OSC 7577 policy for a pane, resumes pending programs without
//  building shell source text, handles live mode changes, and shows the
//  program resume info sheet.
//

import AppKit
import SwiftTerm
import SwiftUI
import TecolotSessionClient
import TecolotSessionDirectory
import TecolotSessionHost
import TecolotWire

enum ProgramResumeDecision {
    case none
    case blockedMissingExplicitCwd(program: String)
    case autoResume(record: ProgramResumeRecord, directory: String?)
    case ask(record: ProgramResumeRecord, directory: String?)
}

extension TerminalSessionController {
    /// Decides whether a saved local record is ignored, blocked by a missing
    /// explicit directory, started automatically, or offered in the Ask banner.
    @MainActor
    static func evaluateLocalResumeDecision(
        record: ProgramResumeRecord?,
        paneDirectory: String?,
        downgradeToAsk: Bool,
        defaults: UserDefaults = .standard,
        trustStore: ResumeTrustStore = .shared,
        isDirectory: (String) -> Bool = ProcessDirectory.isDirectory
    ) -> ProgramResumeDecision {
        guard let record, !record.argv.isEmpty else {
            return .none
        }
        let mode = ProgramResumePreferences.mode(defaults: defaults)
        guard mode != .off else {
            return .none
        }
        let allowRoot = ProgramResumePreferences.allowRoot(defaults: defaults)
        if ProgramResumeHandoff.isRunningAsRootOrElevated() && !allowRoot {
            return .none
        }
        let currentUser = ProgramResumeHandoff.currentUser()
        guard record.matchesUser(uid: currentUser.uid, username: currentUser.username) else {
            return .none
        }

        let useOsc7 = ProgramResumePreferences.useOsc7Fallback(defaults: defaults)
        let resolvedDir: String?
        switch record.cwdSource {
        case .explicitCwd:
            guard let cwd = record.cwd, isDirectory(cwd) else {
                return .blockedMissingExplicitCwd(program: record.executableName)
            }
            resolvedDir = cwd
        case .processCwd:
            if let cwd = record.cwd, isDirectory(cwd) {
                resolvedDir = cwd
            } else if useOsc7, let paneDir = paneDirectory, isDirectory(paneDir) {
                resolvedDir = paneDir
            } else {
                resolvedDir = nil
            }
        case .osc7:
            if useOsc7, let cwd = record.cwd ?? paneDirectory, isDirectory(cwd) {
                resolvedDir = cwd
            } else {
                resolvedDir = nil
            }
        case .none:
            if useOsc7, let paneDir = paneDirectory, isDirectory(paneDir) {
                resolvedDir = paneDir
            } else {
                resolvedDir = nil
            }
        }

        if mode == .automatic && !downgradeToAsk && trustStore.isTrusted(record, remoteDestination: nil) {
            return .autoResume(record: record, directory: resolvedDir)
        }
        return .ask(record: record, directory: resolvedDir)
    }

    /// Evaluates a saved remote record using directory checks that ran on the
    /// remote host (`endedState.resumeExplicitCwdExists`). Never inspects remote
    /// paths with local FileManager.
    @MainActor
    static func evaluateRemoteResumeDecision(
        endedState: DurableSessionState?,
        remoteDestination: String,
        downgradeToAsk: Bool,
        defaults: UserDefaults = .standard,
        trustStore: ResumeTrustStore = .shared
    ) -> ProgramResumeDecision {
        guard let endedState, let record = endedState.resumeProgram, !record.argv.isEmpty else {
            return .none
        }
        let mode = ProgramResumePreferences.mode(defaults: defaults)
        guard mode != .off else {
            return .none
        }
        if record.cwdSource == .explicitCwd, endedState.resumeExplicitCwdExists == false {
            return .blockedMissingExplicitCwd(program: record.executableName)
        }
        if mode == .automatic && !downgradeToAsk && trustStore.isTrusted(record, remoteDestination: remoteDestination) {
            return .autoResume(record: record, directory: record.cwd)
        }
        return .ask(record: record, directory: record.cwd)
    }

    /// Prepares the next local shell start to run `record` without shell source text.
    @MainActor
    func prepareLocalResumeLaunch(record: ProgramResumeRecord, resolvedDirectory: String?) {
        pendingInheritedResumeRecord = record
        let shell = LoginShell.current
        if record.isInitialProcess {
            let plan = ProgramResumeHandoff.initialProcessLaunch(shell: shell, argv: record.argv)
            pendingResumeLaunchOverride = (
                executable: plan.executable,
                args: plan.arguments,
                execName: plan.argv0,
                directory: resolvedDirectory
            )
            return
        }
        if case .loginShell = profile.shell,
           ProgramResumeHandoff.supportsShellIntegrationHandoff(executable: shell),
           let handoffURL = try? ProgramResumeHandoff.writeHandoffFile(argv: record.argv, cwd: resolvedDirectory) {
            pendingResumeHandoffPath = handoffURL.path
            return
        }
        let plan = ProgramResumeHandoff.fallbackInteractiveLaunch(shell: shell, argv: record.argv)
        pendingResumeLaunchOverride = (
            executable: plan.executable,
            args: plan.arguments,
            execName: plan.argv0,
            directory: resolvedDirectory
        )
    }

    /// Prepares a local persistent `SessionLaunch` to run `record` without shell source text.
    @MainActor
    static func applyResumeToSessionLaunch(
        _ launch: inout SessionLaunch,
        profile: TerminalProfile,
        record: ProgramResumeRecord,
        resolvedDirectory: String?
    ) {
        launch.initialResumeRecord = record
        if let resolvedDirectory {
            launch.workingDirectory = resolvedDirectory
        }
        let shell = LoginShell.current
        if record.isInitialProcess {
            let plan = ProgramResumeHandoff.initialProcessLaunch(shell: shell, argv: record.argv)
            launch.executable = plan.executable
            launch.arguments = plan.arguments
            launch.argv0 = plan.argv0
            return
        }
        if case .loginShell = profile.shell,
           ProgramResumeHandoff.supportsShellIntegrationHandoff(executable: launch.executable),
           let handoffURL = try? ProgramResumeHandoff.writeHandoffFile(argv: record.argv, cwd: resolvedDirectory) {
            launch.resumeHandoffPath = handoffURL.path
            return
        }
        let plan = ProgramResumeHandoff.fallbackInteractiveLaunch(shell: shell, argv: record.argv)
        launch.executable = plan.executable
        launch.arguments = plan.arguments
        launch.argv0 = plan.argv0
    }

    /// Shows the Ask banner at the bottom of the pane.
    @MainActor
    func showProgramResumeBanner(for record: ProgramResumeRecord, resolvedDirectory: String?) {
        guard let hostView = surface else {
            return
        }
        hideProgramResumeBanner()
        pendingResumeRecord = record
        pendingResumeDirectory = resolvedDirectory

        let banner = ProgramResumeBanner()
        banner.translatesAutoresizingMaskIntoConstraints = false
        banner.configure(
            record: record,
            paneDirectory: launchDirectory ?? currentWorkingDirectory,
            remoteDestination: remoteDestination,
            onResume: { [weak self] in
                self?.resumePendingProgram(alwaysTrust: false)
            },
            onAlwaysResume: { [weak self] in
                self?.resumePendingProgram(alwaysTrust: true)
            },
            onDismiss: { [weak self] in
                self?.dismissProgramResumeBanner()
            }
        )
        hostView.addSubview(banner)
        NSLayoutConstraint.activate([
            banner.centerXAnchor.constraint(equalTo: hostView.centerXAnchor),
            banner.bottomAnchor.constraint(equalTo: hostView.bottomAnchor, constant: -8),
            banner.widthAnchor.constraint(lessThanOrEqualTo: hostView.widthAnchor, constant: -16),
        ])
        programResumeBanner = banner

        resumeBannerInputMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, let window = self.surface?.window, event.window === window else {
                return event
            }
            if let responder = window.firstResponder as? NSView,
               let surface = self.surface,
               responder === surface || responder.isDescendant(of: surface) {
                self.dismissProgramResumeBanner()
            }
            return event
        }
    }

    @MainActor
    func hideProgramResumeBanner() {
        programResumeBanner?.removeFromSuperview()
        programResumeBanner = nil
        if let monitor = resumeBannerInputMonitor {
            NSEvent.removeMonitor(monitor)
            resumeBannerInputMonitor = nil
        }
    }

    /// Consumes and deletes any preserved remote durable state on the remote host.
    /// Calls `completion` once the bridge replies, or immediately when none exists.
    @MainActor
    func deletePreservedRemoteResumeState(completion: @escaping @Sendable () -> Void) {
        guard let stateID = pendingRemoteRestoredStateID else {
            completion()
            return
        }
        pendingRemoteRestoredStateID = nil
        if let hook = remoteStateDeleteHook {
            hook(stateID, completion)
            return
        }
        guard let destination = remoteDestination,
              let link = hostLink ?? RemoteHosts.shared.connectedLink(destination: destination) else {
            completion()
            return
        }
        link.deleteEndedSession(id: stateID) { _ in
            completion()
        }
    }

    @MainActor
    func dismissProgramResumeBanner(deletePreservedRemoteState: Bool = true) {
        pendingResumeRecord = nil
        pendingResumeDirectory = nil
        pendingResumeReplayText = nil
        if deletePreservedRemoteState {
            deletePreservedRemoteResumeState {}
        } else {
            pendingRemoteRestoredStateID = nil
        }
        hideProgramResumeBanner()
    }

    /// True when the persistent or remote session has no foreground job or child process.
    @MainActor
    private func isPersistentSessionIdle() -> Bool {
        guard let state = persistentView?.session.state else {
            return false
        }
        guard state.exitStatus == nil else {
            return true
        }
        guard let info = state.info else {
            // No info report yet on a brand-new pane; wait only if a known child exists.
            return true
        }
        if info.hasChildren {
            return false
        }
        if let fg = info.foreground, persistentShellPID > 0, fg.pid != persistentShellPID {
            return false
        }
        return true
    }

    /// True when the local shell has no foreground job running.
    @MainActor
    func isLocalShellIdle(
        foregroundGroup: (Int32) -> Int32 = { tcgetpgrp($0) }
    ) -> Bool {
        guard let process = terminal?.process, process.running else {
            return true
        }
        guard process.childfd >= 0 else {
            return true
        }
        let fg = foregroundGroup(process.childfd)
        return fg <= 0 || fg == process.shellPid
    }

    /// Resumes the command on the Ask banner without building shell source text.
    /// Checks that the pane is idle first; if busy, keeps the banner and record
    /// intact and shows a busy notice.
    @MainActor
    func resumePendingProgram(
        alwaysTrust: Bool,
        isIdleOverride: Bool? = nil
    ) {
        guard let record = pendingResumeRecord else {
            return
        }
        let resolvedDir = pendingResumeDirectory
        let savedReplay = pendingResumeReplayText
        let preservedRemoteStateID = pendingRemoteRestoredStateID

        // Local pane: check idle BEFORE dismissing banner or modifying state.
        if let terminal, persistentView == nil {
            let idle = isIdleOverride ?? isLocalShellIdle()
            guard idle else {
                programResumeBanner?.showBusyNotice()
                return
            }
            if alwaysTrust {
                ResumeTrustStore.shared.trust(record: record, remoteDestination: nil)
            }
            dismissProgramResumeBanner(deletePreservedRemoteState: false)
            if let process = terminal.process, process.running {
                let pid = process.shellPid
                pendingRestartForResume = (record: record, directory: resolvedDir)
                if pid > 0 {
                    kill(pid, SIGHUP)
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                        guard let self, self.pendingRestartForResume != nil,
                              let proc = self.terminal?.process, proc.running, proc.shellPid == pid else {
                            return
                        }
                        kill(pid, SIGKILL)
                    }
                } else {
                    terminal.terminate()
                }
                return
            }
            prepareLocalResumeLaunch(record: record, resolvedDirectory: resolvedDir)
            didStartProcess = false
            startShellIfReady()
            return
        }

        // Local persistent pane: check idle BEFORE dismissing banner, then keep replay.
        if persistentView != nil, remoteDestination == nil, let helperPath = PersistentSessions.helperPath {
            let idle = isIdleOverride ?? isPersistentSessionIdle()
            guard idle else {
                programResumeBanner?.showBusyNotice()
                return
            }
            if alwaysTrust {
                ResumeTrustStore.shared.trust(record: record, remoteDestination: nil)
            }
            dismissProgramResumeBanner(deletePreservedRemoteState: false)
            let oldSessionID = persistentSessionID
            var launch = PersistentSessions.makeLaunch(
                profile: profile,
                workingDirectory: resolvedDir ?? launchDirectory,
                columns: profile.columns,
                rows: profile.rows,
                cellWidth: 0,
                cellHeight: 0
            )
            launch.replay = savedReplay
            Self.applyResumeToSessionLaunch(&launch, profile: profile, record: record, resolvedDirectory: resolvedDir)
            createSession(launch, helperPath: helperPath) {
                if let oldSessionID, let directory = try? PersistentSessions.directory() {
                    Task.detached(priority: .utility) {
                        try? directory.terminate(oldSessionID)
                    }
                }
            }
            return
        }

        // Remote SSH pane: check idle BEFORE dismissing banner, then replay preserved durable state.
        if persistentView != nil, let destination = remoteDestination,
           let link = hostLink ?? RemoteHosts.shared.connectedLink(destination: destination) {
            let idle = isIdleOverride ?? isPersistentSessionIdle()
            guard idle else {
                programResumeBanner?.showBusyNotice()
                return
            }
            if alwaysTrust {
                ResumeTrustStore.shared.trust(record: record, remoteDestination: destination)
            }
            dismissProgramResumeBanner(deletePreservedRemoteState: false)
            pendingRemoteIdleSessionToTerminate = persistentSessionID
            pendingRemoteResumeLaunch = (
                record: record,
                restoreSessionID: preservedRemoteStateID,
                userConfirmed: preservedRemoteStateID == nil
            )
            openRemotePane(link: link, sessionID: nil)
        }
    }

    /// Updates local and helper tracking state when Program Resume settings change.
    @MainActor
    func applyProgramResumePolicyChange(enabled: Bool, allowRoot: Bool) {
        programResumeTracker.setEnabled(enabled, allowRoot: allowRoot)
        persistentView?.session.setProgramResume(
            enabled: enabled,
            allowRoot: allowRoot,
            clearRecords: !enabled
        )
        if !enabled {
            pendingRestartForResume = nil
            pendingInheritedResumeRecord = nil
            pendingRemoteResumeLaunch = nil
            dismissProgramResumeBanner()
        }
    }

    /// Shows a read-only sheet with the pane's active OSC 7577 state.
    /// Reads the live snapshot from the helper for persistent and remote panes.
    @MainActor
    func showProgramResumeInfo() {
        guard let window = surface?.window else {
            return
        }
        if let persistentView {
            persistentView.session.getProgramResume { [weak self, weak window] data in
                let decoder = JSONDecoder()
                decoder.dateDecodingStrategy = .iso8601
                let decoded: ProgramResumeSnapshot? = data.flatMap {
                    try? decoder.decode(ProgramResumeSnapshot.self, from: $0)
                }
                DispatchQueue.main.async { [weak self, weak window] in
                    guard let self, let window else { return }
                    let snapshot = decoded ?? ProgramResumeSnapshot(
                        isArmed: false,
                        shellPID: self.persistentShellPID,
                        effectiveRecord: nil,
                        effectivePID: nil,
                        entries: []
                    )
                    let unavailableNote = decoded == nil
                        ? "This session helper does not support OSC 7577 inspection."
                        : nil
                    self.presentProgramResumeInfoSheet(
                        snapshot: snapshot,
                        unavailableNote: unavailableNote,
                        on: window,
                        onClear: { [weak self] in
                            self?.persistentView?.session.setProgramResume(
                                enabled: ProgramResumePreferences.isEnabled(),
                                allowRoot: ProgramResumePreferences.allowRoot(),
                                clearRecords: true
                            )
                            self?.dismissProgramResumeBanner()
                        }
                    )
                }
            }
            return
        }
        presentProgramResumeInfoSheet(
            snapshot: programResumeTracker.snapshot(),
            unavailableNote: nil,
            on: window,
            onClear: { [weak self] in
                self?.programResumeTracker.clearAll()
                self?.dismissProgramResumeBanner()
            }
        )
    }

    @MainActor
    private func presentProgramResumeInfoSheet(
        snapshot: ProgramResumeSnapshot,
        unavailableNote: String?,
        on window: NSWindow,
        onClear: @escaping @MainActor () -> Void
    ) {
        let sheet = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 480, height: 300),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        sheet.title = "Program Resume Info"
        let rootView = ProgramResumeInfoView(
            snapshot: snapshot,
            unavailableNote: unavailableNote,
            remoteDestination: remoteDestination,
            trustStore: ResumeTrustStore.shared,
            onClear: { [weak window, weak sheet] in
                onClear()
                if let window, let sheet {
                    window.endSheet(sheet)
                }
            },
            onClose: { [weak window, weak sheet] in
                if let window, let sheet {
                    window.endSheet(sheet)
                }
            }
        )
        sheet.contentViewController = NSHostingController(rootView: rootView)
        window.beginSheet(sheet)
    }
}
