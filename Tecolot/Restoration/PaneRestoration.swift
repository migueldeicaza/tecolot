//
//  PaneRestoration.swift
//  Tecolot
//
//  The parts of a pane that RestoreStore saves at quit and brings back at
//  launch: its kind, its directory, and the text of a local pane.
//

import Foundation
import SwiftTerm
import TecolotSessionClient
import TecolotSessionDirectory
import TecolotSessionHost

extension TerminalSessionController {
    /// Records a directory report (OSC 7). A local pane checks the host with
    /// the names of this Mac: the gethostname names, read at each report
    /// because they change with the network, and the full names of
    /// LocalHostNames, which load in the background after the launch. A
    /// remote pane cannot check it: the app does not know the names of the
    /// remote host.
    func noteDirectoryReport(_ report: String?) {
        guard let report, !report.isEmpty else {
            return
        }
        let isRemote = remoteDestination != nil
        guard
            let directory = PaneDirectory.osc7(report, isPaneHost: { host in
                isRemote || HostNames.contains(host, in: HostNames.current()) || LocalHostNames.shared.contains(host)
            }) else {
            return
        }
        let before = currentWorkingDirectory
        directoryTracker.report(directory)
        if before != currentWorkingDirectory {
            workspace?.windowManager?.persistenceDidChange?(false)
        }
    }

    /// The pane for the restore store, or nil to leave it out: a session
    /// that ended does not come back.
    @MainActor
    func restorePane() -> RestorePane? {
        if isUnshownRestoredPane, let presetRestoration {
            // A hidden pane of a tab that came back zoomed never got a view,
            // so nothing started: save the state that it came from.
            return presetRestoration.pane
        }
        let kind: RestorePaneKind
        if remoteDestination != nil {
            guard !remoteSessionEnded else {
                return nil
            }
            kind = .remote
        } else if isPersistent {
            guard persistentView?.session.state.exitStatus == nil else {
                return nil
            }
            kind = .persistent
        } else {
            guard terminal != nil else {
                return nil
            }
            kind = .local
        }
        let savedResume: ProgramResumeRecord? = {
            guard kind == .local, ProgramResumePreferences.isEnabled() else {
                return nil
            }
            let grace = RestoreStore.shared.isSavingForTermination ? ProgramResumeTracker.defaultGracePeriod : 0
            return programResumeTracker.effectiveRecord(gracePeriod: grace)
                ?? pendingResumeRecord
                ?? pendingInheritedResumeRecord
                ?? pendingRestartForResume?.record
        }()
        return RestorePane(
            id: id,
            kind: kind,
            profileID: profile.id,
            themeOverride: themeOverride,
            directory: restoreDirectory(),
            sessionID: persistentSessionID ?? remotePendingRestore,
            remoteDestination: remoteDestination,
            title: panePresentation.title,
            resumeProgram: savedResume
        )
    }

    /// A pane of a restored tab that did not get a view yet.
    var isUnshownRestoredPane: Bool {
        presetRestoration != nil && terminal == nil && persistentView == nil
    }

    /// The directory to restore. Reads the shell's directory only when no
    /// report came, or the last one came from another host.
    @MainActor
    func restoreDirectory() -> PaneDirectory? {
        let pid: Int32
        if remoteDestination != nil {
            pid = 0
        } else if persistentView != nil {
            pid = persistentShellPID
        } else {
            pid = terminal?.process?.shellPid ?? 0
        }
        return directoryTracker.resolved {
            pid > 0 ? ProcessDirectory.workingDirectory(of: pid) : nil
        }
    }

    /// Copies the normal screen and up to `limit` rows of scrollback, in one
    /// lock transaction. Only local panes: the helper keeps the text of a
    /// persistent session.
    @MainActor
    func copyScrollback(limit: Int) -> ScrollbackSnapshot.Pending? {
        guard limit > 0, persistentView == nil else {
            return nil
        }
        // The shell did not start: save the file that the pane came from.
        if !hasStartedShell, let restoredTextFile {
            return ScrollbackSnapshot.Pending(paneID: id, savedFile: restoredTextFile)
        }
        guard
            let terminal,
            let snapshot = terminal.terminalContentSnapshot(
                region: .history(maximumScrollbackRows: limit),
                buffer: .normal
            ) else {
            return nil
        }
        let program = snapshot.inputState.isAlternateBuffer
            ? terminal.process.flatMap {
                ScrollbackCapture.foregroundProgram(ptyDescriptor: $0.childfd)
            }
            : nil
        return ScrollbackSnapshot.Pending(paneID: id, snapshot: snapshot, alternateScreenProgram: program, limit: limit)
    }

    /// Copies the rows of a remote pane: its screen and up to `limit` rows
    /// above it. A pane that did not attach yet keeps the file from the last
    /// save, also when the file is not read yet. A limit of 0 saves no text.
    @MainActor
    func copyRemoteRows(limit: Int) -> RemoteRowCopy? {
        guard limit > 0, remoteDestination != nil else {
            return nil
        }
        if let restoredRowsURL {
            return RemoteRowCopy(paneID: id, rows: .saved(restoredRowsURL))
        }
        guard let view = persistentView else {
            return nil
        }
        guard let rows = RemoteRowSnapshot.capture(view.session, sessionID: persistentSessionID ?? "", limit: limit)
        else {
            return nil
        }
        return RemoteRowCopy(paneID: id, rows: .captured(rows))
    }

    /// Shows the saved rows of a restored remote pane until the pane
    /// attaches. The rows come from the cache that the app saved at quit
    /// (spec-restoration.md section 6.2). Each session that the pane opens
    /// before it attaches gets them too (`preloadRestoredRows`).
    @MainActor
    func showRestoredRows() {
        guard let url = restoredRowsURL else {
            return
        }
        Task { [weak self] in
            let snapshot = await Task.detached(priority: .userInitiated) {
                RestoreStore.readRows(at: url)
            }.value
            guard let self, let snapshot, self.restoredRowsURL == url else {
                return
            }
            self.restoredRows = snapshot
            self.persistentView?.session.preload(snapshot)
        }
    }

    /// Shows the saved rows in a new session of a pane that did not attach yet.
    @MainActor
    func preloadRestoredRows(in session: RemoteSession) {
        if let restoredRows {
            session.preload(restoredRows)
        }
    }

    /// Deletes the saved rows after the pane attached.
    @MainActor
    func removeRestoredRows() {
        guard let url = restoredRowsURL else {
            return
        }
        restoredRowsURL = nil
        restoredRows = nil
        RestoreStore.shared.removeRows(at: url)
    }

    /// Reads the saved text and checks the saved directory on background
    /// tasks. The shell starts when both are ready, under the text and the
    /// separator line.
    @MainActor
    func beginLocalRestore(_ restoration: PaneRestoration) {
        awaitingRestore = true
        let path = restoration.pane.directory?.path
        let textURL = restoration.textURL
        let limit = restoration.restoresScrollback ? RestoreStore.restoredRowsLimit : 0
        Task { [weak self] in
            async let directory = RestoreDirectoryCheck.resolve(path)
            async let saved = Task.detached(priority: .userInitiated) {
                textURL.flatMap(RestoreStore.takeTextFile(at:))
            }.value
            let (check, file) = await (directory, saved)
            guard let self else {
                return
            }
            let text = file?.decoded
            // Keep the file until the shell starts: a pane that does not
            // show (a hidden pane of a zoomed tab) saves it again at quit.
            if !self.hasStartedShell {
                self.restoredTextFile = file?.data
            }
            var replay = ""
            if limit > 0, let text {
                replay = DurableStateDirectory.lastLines(text.text, limit: limit)
            }
            let program = text?.header.alternateScreenProgram ?? restoration.pane.alternateScreenProgram
            let resumeDecision = Self.evaluateLocalResumeDecision(
                record: restoration.pane.resumeProgram,
                paneDirectory: check.path,
                downgradeToAsk: restoration.downgradeAutoResumeToAsk
            )
            var resumingProgram: String?
            var resumeDirectoryNotFoundProgram: String?
            switch resumeDecision {
            case .none:
                break
            case .blockedMissingExplicitCwd(let missingProgram):
                resumeDirectoryNotFoundProgram = missingProgram
            case .autoResume(let record, let resolvedDir):
                resumingProgram = record.executableName
                self.prepareLocalResumeLaunch(record: record, resolvedDirectory: resolvedDir)
            case .ask(let record, let resolvedDir):
                self.pendingResumeRecord = record
                self.pendingResumeDirectory = resolvedDir
            }
            if !restoration.startsFresh || check.notFound || resumingProgram != nil || resumeDirectoryNotFoundProgram != nil {
                replay += RestoreSeparator.line(
                    savedAt: text?.header.savedAt ?? restoration.savedAt,
                    reason: restoration.reason,
                    directoryNotFound: check.notFound,
                    program: program,
                    resumingProgram: resumingProgram,
                    resumeDirectoryNotFoundProgram: resumeDirectoryNotFoundProgram
                )
            }
            replayText = replay
            launchDirectory = check.path
            awaitingRestore = false
            scheduleStartIfNeeded()
        }
    }

    /// Starts a new persistent session in place of one that ended, in its
    /// saved directory and under its saved text. The helper saved them when
    /// the system ended it; without them the session starts with only the
    /// separator ("the session ended").
    @MainActor
    func startReplacementSession(for restoration: PaneRestoration) {
        guard let helperPath = PersistentSessions.helperPath else {
            showReplacementError(PersistentSessionError.helperMissing)
            return
        }
        let base = PersistentSessions.makeLaunch(
            profile: profile,
            workingDirectory: nil,
            columns: profile.columns,
            rows: profile.rows,
            cellWidth: 0,
            cellHeight: 0
        )
        let states = RestoreStore.shared.sessionStates
        let oldID = restoration.pane.sessionID
        let pane = restoration.pane
        let limit = restoration.restoresScrollback ? RestoreStore.restoredRowsLimit : 0
        Task { [weak self] in
            let state = await Task.detached {
                oldID.flatMap {
                    states.read($0)
                }
            }.value
            let check = await RestoreDirectoryCheck.resolve(state?.directory?.path ?? pane.directory?.path
                ?? state?.launch.workingDirectory)
            var launch = base
            if let path = check.path {
                launch.workingDirectory = path
            }
            // The pane can close while the checks run: then no session starts.
            guard let self else {
                return
            }
            let resumeDecision = Self.evaluateLocalResumeDecision(
                record: state?.resumeProgram ?? pane.resumeProgram,
                paneDirectory: check.path,
                downgradeToAsk: restoration.downgradeAutoResumeToAsk
            )
            var resumingProgram: String?
            var resumeDirectoryNotFoundProgram: String?
            switch resumeDecision {
            case .none:
                break
            case .blockedMissingExplicitCwd(let missingProgram):
                resumeDirectoryNotFoundProgram = missingProgram
            case .autoResume(let record, let resolvedDir):
                resumingProgram = record.executableName
                Self.applyResumeToSessionLaunch(&launch, profile: profile, record: record, resolvedDirectory: resolvedDir)
            case .ask(let record, let resolvedDir):
                self.pendingResumeRecord = record
                self.pendingResumeDirectory = resolvedDir
            }
            if let state {
                launch.replay = await Task.detached {
                    states.replay(
                        for: state,
                        rowLimit: limit,
                        remote: false,
                        directoryNotFound: check.notFound,
                        resumingProgram: resumingProgram,
                        resumeDirectoryNotFoundProgram: resumeDirectoryNotFoundProgram
                    )
                }.value
            } else if !restoration.startsFresh || check.notFound || resumingProgram != nil || resumeDirectoryNotFoundProgram != nil {
                launch.replay = RestoreSeparator.line(
                    savedAt: nil,
                    reason: .sessionEnded,
                    directoryNotFound: check.notFound,
                    program: pane.alternateScreenProgram,
                    resumingProgram: resumingProgram,
                    resumeDirectoryNotFoundProgram: resumeDirectoryNotFoundProgram
                )
            }
            if self.pendingResumeRecord != nil {
                self.pendingResumeReplayText = launch.replay
            }
            // When the pane closes during the create, the new session ends
            // and the state stays, so that the Sessions window can restore it.
            createSession(launch, helperPath: helperPath) { [weak self] in
                if let state {
                    states.remove(state.id)
                }
                if let self, let pending = self.pendingResumeRecord {
                    self.showProgramResumeBanner(for: pending, resolvedDirectory: self.pendingResumeDirectory)
                }
            }
        }
    }
}
