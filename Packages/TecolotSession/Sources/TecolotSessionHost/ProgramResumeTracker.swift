//
// ProgramResumeTracker.swift
// TecolotSessionHost
//
// Tracks authenticated OSC 7577 program resume records for one PTY.
// Keeps up to 16 records per pane, prefers ancestor processes over descendants,
// watches process exits, and keeps a 2-second grace window on shutdown.
//

import Foundation
import Synchronization
import TecolotSessionDirectory

public struct ProgramResumeEntrySnapshot: Codable, Equatable, Sendable {
    public var pid: Int32
    public var depth: Int
    public var record: ProgramResumeRecord
    public var isInherited: Bool

    public init(pid: Int32, depth: Int, record: ProgramResumeRecord, isInherited: Bool) {
        self.pid = pid
        self.depth = depth
        self.record = record
        self.isInherited = isInherited
    }
}

public struct ProgramResumeSnapshot: Codable, Equatable, Sendable {
    public var isArmed: Bool
    public var shellPID: Int32
    public var effectiveRecord: ProgramResumeRecord?
    public var effectivePID: Int32?
    public var entries: [ProgramResumeEntrySnapshot]

    public init(
        isArmed: Bool,
        shellPID: Int32,
        effectiveRecord: ProgramResumeRecord?,
        effectivePID: Int32?,
        entries: [ProgramResumeEntrySnapshot]
    ) {
        self.isArmed = isArmed
        self.shellPID = shellPID
        self.effectiveRecord = effectiveRecord
        self.effectivePID = effectivePID
        self.entries = entries
    }
}

public final class ProgramResumeTracker: Sendable {
    public static let maxEntriesPerPane = 16
    public static let defaultGracePeriod: TimeInterval = 2.0
    /// Startup window before an inherited child record is dropped when the shell has no children.
    public static let inheritedStartupWindow: TimeInterval = 2.0

    public struct Dependencies: Sendable {
        public var processIdentity: @Sendable (Int32) -> ProcessIdentity?
        public var workingDirectory: @Sendable (Int32) -> String?
        public var hasChildren: @Sendable (Int32) -> Bool
        public var isRunningAsRoot: @Sendable () -> Bool
        public var now: @Sendable () -> Date
        public var watchExits: Bool

        public init(
            processIdentity: @escaping @Sendable (Int32) -> ProcessIdentity? = ProcessInspector.processIdentity(of:),
            workingDirectory: @escaping @Sendable (Int32) -> String? = ProcessDirectory.workingDirectory(of:),
            hasChildren: @escaping @Sendable (Int32) -> Bool = ProcessInspector.hasChildren(_:),
            isRunningAsRoot: @escaping @Sendable () -> Bool = ProgramResumeHandoff.isRunningAsRootOrElevated,
            now: @escaping @Sendable () -> Date = { Date() },
            watchExits: Bool = true
        ) {
            self.processIdentity = processIdentity
            self.workingDirectory = workingDirectory
            self.hasChildren = hasChildren
            self.isRunningAsRoot = isRunningAsRoot
            self.now = now
            self.watchExits = watchExits
        }
    }

    private struct ActiveEntry {
        var pid: Int32
        var startTime: Date?
        var depth: Int
        var record: ProgramResumeRecord
        var lastAcceptedTime: Int64
        var isInherited: Bool
        var seededAt: Date?
        var observedChild: Bool
        var watcher: ProcessExitWatcher?
    }

    private struct RecentlyExited {
        var pid: Int32
        var depth: Int
        var record: ProgramResumeRecord
        var exitedAt: Date
    }

    private struct State {
        var enabled = true
        var allowRoot = false
        var token: String?
        var shellPID: Int32 = 0
        var uid: UInt32 = 0
        var username: String = ""
        var entries: [Int32: ActiveEntry] = [:]
        /// Monotonic timestamp history keyed by PID + startTime, preserved even
        /// after a clear so stale replayed reports cannot sneak back in.
        var lastAcceptedTime: [Int32: (startTime: Date?, time: Int64)] = [:]
        var recentlyExited: RecentlyExited?
        var lastPublishedEffective: ProgramResumeRecord?
        var onEffectiveRecordChanged: (@Sendable (ProgramResumeRecord?) -> Void)?
    }

    private let state = Mutex(State())
    private let dependencies: Dependencies
    private let exitQueue = DispatchQueue(label: "tecolot.program-resume.exit", qos: .utility)

    public init(dependencies: Dependencies = Dependencies()) {
        self.dependencies = dependencies
    }

    /// Sets callback invoked whenever the pane's effective `ProgramResumeRecord`
    /// changes (outside the mutex lock).
    public func setOnEffectiveRecordChanged(_ handler: (@Sendable (ProgramResumeRecord?) -> Void)?) {
        state.withLock {
            $0.onEffectiveRecordChanged = handler
        }
    }

    /// Arms the tracker for a freshly spawned PTY.
    public func arm(
        token: String?,
        shellPID: Int32,
        uid: UInt32 = ProgramResumeHandoff.currentUser().uid,
        username: String = ProgramResumeHandoff.currentUser().username,
        enabled: Bool = true,
        allowRoot: Bool = false
    ) {
        let (callback, effective, changed) = state.withLock { s -> ((@Sendable (ProgramResumeRecord?) -> Void)?, ProgramResumeRecord?, Bool) in
            for entry in s.entries.values {
                entry.watcher?.cancel()
            }
            s.entries.removeAll()
            s.lastAcceptedTime.removeAll()
            s.recentlyExited = nil
            s.enabled = enabled
            s.allowRoot = allowRoot
            s.token = token
            s.shellPID = shellPID
            s.uid = uid
            s.username = username
            let next = resolveEffectiveLocked(&s, gracePeriod: 0, now: dependencies.now())
            let didChange = next != s.lastPublishedEffective
            s.lastPublishedEffective = next
            return (s.onEffectiveRecordChanged, next, didChange)
        }
        if changed {
            callback?(effective)
        }
    }

    /// Updates the shell PID once the child process has spawned (when `arm`
    /// happened before `startProcess` so early OSC 7577 reports are never missed).
    public func setShellPID(_ pid: Int32) {
        state.withLock { s in
            s.shellPID = pid
            // Re-anchor any seeded inherited record onto the newly spawned shell PID
            // until the resumed child itself reports/clears/exits.
            if let inherited = s.entries.removeValue(forKey: 0), pid > 0 {
                let id = dependencies.processIdentity(pid)
                var updated = inherited
                updated.pid = pid
                updated.startTime = id?.startTime
                if dependencies.watchExits {
                    updated.watcher = makeWatcher(pid: pid, startTime: id?.startTime)
                }
                s.entries[pid] = updated
            }
        }
    }

    /// Seeds a saved resume record onto a newly started resumed process so
    /// a second restart before the program re-reports keeps the command.
    /// For non-initial programs, the inherited entry is dropped as soon as
    /// the shell has no child processes (after startup or on return to prompt),
    /// preventing crash loops.
    public func seedInheritedRecord(_ record: ProgramResumeRecord, ownerPID: Int32? = nil) {
        let now = dependencies.now()
        let (callback, effective, changed) = state.withLock { s -> ((@Sendable (ProgramResumeRecord?) -> Void)?, ProgramResumeRecord?, Bool) in
            let pid = ownerPID ?? s.shellPID
            let startTime = pid > 0 ? dependencies.processIdentity(pid)?.startTime : nil
            let watcher = (pid > 0 && dependencies.watchExits)
                ? makeWatcher(pid: pid, startTime: startTime)
                : nil
            let hasChildNow = !record.isInitialProcess && pid > 0 && dependencies.hasChildren(pid)
            let entry = ActiveEntry(
                pid: pid,
                startTime: startTime,
                depth: record.isInitialProcess ? 0 : 1,
                record: record,
                lastAcceptedTime: 0,
                isInherited: true,
                seededAt: now,
                observedChild: hasChildNow,
                watcher: watcher
            )
            s.entries[pid]?.watcher?.cancel()
            s.entries[pid] = entry
            let next = resolveEffectiveLocked(&s, gracePeriod: 0, now: now)
            let didChange = next != s.lastPublishedEffective
            s.lastPublishedEffective = next
            return (s.onEffectiveRecordChanged, next, didChange)
        }
        if changed {
            callback?(effective)
        }
    }

    /// Drops an unconfirmed inherited child record when the shell returns to
    /// its prompt with no running children. Never affects authenticated OSC 7577
    /// reports.
    public func noteShellReturnedToPrompt(now: Date? = nil) {
        let timestamp = now ?? dependencies.now()
        let (callback, effective, changed) = state.withLock { s -> ((@Sendable (ProgramResumeRecord?) -> Void)?, ProgramResumeRecord?, Bool) in
            let shellPID = s.shellPID
            guard shellPID > 0 else {
                return (nil, nil, false)
            }
            var removedAny = false
            for (pid, entry) in Array(s.entries) where entry.isInherited && !entry.record.isInitialProcess {
                if !dependencies.hasChildren(shellPID) {
                    entry.watcher?.cancel()
                    s.entries.removeValue(forKey: pid)
                    removedAny = true
                }
            }
            guard removedAny else {
                return (nil, nil, false)
            }
            let next = resolveEffectiveLocked(&s, gracePeriod: 0, now: timestamp)
            let didChange = next != s.lastPublishedEffective
            s.lastPublishedEffective = next
            return (s.onEffectiveRecordChanged, next, didChange)
        }
        if changed {
            callback?(effective)
        }
    }

    /// Records an immediate OS process exit event (used by kernel exit watchers
    /// and deterministic tests) so the 2-second shutdown grace window applies
    /// only to confirmed recent exits, never to stale exits discovered lazily.
    public func noteProcessExited(pid: Int32, now: Date? = nil) {
        handleProcessExit(pid: pid, expectedStartTime: nil, now: now)
    }

    /// Enables or disables tracking live (for example, when user changes mode to Off).
    /// Disabling clears all in-memory records immediately.
    public func setEnabled(_ enabled: Bool, allowRoot: Bool? = nil) {
        let (callback, effective, changed) = state.withLock { s -> ((@Sendable (ProgramResumeRecord?) -> Void)?, ProgramResumeRecord?, Bool) in
            s.enabled = enabled
            if let allowRoot {
                s.allowRoot = allowRoot
            }
            if !enabled {
                for entry in s.entries.values {
                    entry.watcher?.cancel()
                }
                s.entries.removeAll()
                s.recentlyExited = nil
            }
            let next = resolveEffectiveLocked(&s, gracePeriod: 0, now: dependencies.now())
            let didChange = next != s.lastPublishedEffective
            s.lastPublishedEffective = next
            return (s.onEffectiveRecordChanged, next, didChange)
        }
        if changed {
            callback?(effective)
        }
    }

    /// Discards all live and grace-period records (called on deliberate pane close
    /// or session termination).
    public func clearAll() {
        let (callback, changed) = state.withLock { s -> ((@Sendable (ProgramResumeRecord?) -> Void)?, Bool) in
            for entry in s.entries.values {
                entry.watcher?.cancel()
            }
            s.entries.removeAll()
            s.recentlyExited = nil
            let didChange = s.lastPublishedEffective != nil
            s.lastPublishedEffective = nil
            return (s.onEffectiveRecordChanged, didChange)
        }
        if changed {
            callback?(nil)
        }
    }

    /// Processes one raw OSC 7577 payload.
    @discardableResult
    public func observe(payload: [UInt8], now: Date? = nil) -> ProgramResumeParseResult {
        let timestamp = now ?? dependencies.now()
        let nowSeconds = Int64(timestamp.timeIntervalSince1970)

        let config = state.withLock { s in
            (enabled: s.enabled, allowRoot: s.allowRoot, token: s.token, shellPID: s.shellPID, uid: s.uid, username: s.username)
        }
        guard config.enabled,
              let token = config.token, !token.isEmpty,
              config.shellPID > 0 else {
            return .ignored
        }
        if !config.allowRoot && dependencies.isRunningAsRoot() {
            return .ignored
        }

        // Capture ownership depth and start time during pre-validation so we don't
        // hold the mutex across OS syscalls.
        var verifiedDepth: Int?
        var verifiedIdentity: ProcessIdentity?

        let result = ProgramResumeParser.parse(
            payload: payload,
            token: token,
            nowUnixSeconds: nowSeconds,
            isOwnedPID: { pid, isClearHint in
                if let depth = ProcessInspector.ancestryDepth(
                    of: pid,
                    under: config.shellPID,
                    expectedUID: config.uid,
                    lookup: dependencies.processIdentity
                ) {
                    verifiedDepth = depth
                    verifiedIdentity = dependencies.processIdentity(pid)
                    return true
                }
                if isClearHint {
                    // Allow clearing a tracked PID even if it is mid-exit.
                    return self.state.withLock { $0.entries[pid] != nil }
                }
                return false
            },
            lastAcceptedTime: { pid in
                self.state.withLock { s in
                    guard let prev = s.lastAcceptedTime[pid] else {
                        return nil
                    }
                    // If PID was reused (different startTime), do not compare against old PID's time.
                    if let curStart = verifiedIdentity?.startTime,
                       let prevStart = prev.startTime,
                       abs(curStart.timeIntervalSince(prevStart)) > 0.01 {
                        return nil
                    }
                    return prev.time
                }
            }
        )

        switch result {
        case .ignored:
            return .ignored

        case .rejected(let pid):
            // Spec MUST: rejected authenticated report removes all records for `pid`.
            let (callback, effective, changed) = state.withLock { s -> ((@Sendable (ProgramResumeRecord?) -> Void)?, ProgramResumeRecord?, Bool) in
                removePIDLocked(pid, clearGrace: true, in: &s)
                let next = resolveEffectiveLocked(&s, gracePeriod: 0, now: timestamp)
                let didChange = next != s.lastPublishedEffective
                s.lastPublishedEffective = next
                return (s.onEffectiveRecordChanged, next, didChange)
            }
            if changed {
                callback?(effective)
            }
            return result

        case .clear(let pid, let reportTime):
            let (callback, effective, changed) = state.withLock { s -> ((@Sendable (ProgramResumeRecord?) -> Void)?, ProgramResumeRecord?, Bool) in
                s.lastAcceptedTime[pid] = (verifiedIdentity?.startTime, reportTime)
                removePIDLocked(pid, clearGrace: true, in: &s)
                // Also remove any seeded inherited placeholder if the resumed program explicitly cleared.
                removeInheritedEntriesLocked(in: &s)
                let next = resolveEffectiveLocked(&s, gracePeriod: 0, now: timestamp)
                let didChange = next != s.lastPublishedEffective
                s.lastPublishedEffective = next
                return (s.onEffectiveRecordChanged, next, didChange)
            }
            if changed {
                callback?(effective)
            }
            return result

        case .report(let pid, let reportTime, let argv, let explicitCwd):
            // Capture owner's OS working directory immediately while process is alive (spec step 2).
            let resolvedCwd: String?
            let cwdSource: ProgramResumeDirectorySource
            if let explicitCwd {
                resolvedCwd = explicitCwd
                cwdSource = .explicitCwd
            } else if let osCwd = dependencies.workingDirectory(pid), osCwd.hasPrefix("/") {
                resolvedCwd = osCwd
                cwdSource = .processCwd
            } else {
                resolvedCwd = nil
                cwdSource = .none
            }

            let depth = verifiedDepth ?? 1
            let record = ProgramResumeRecord(
                argv: argv,
                cwd: resolvedCwd,
                cwdSource: cwdSource,
                isInitialProcess: depth == 0,
                uid: config.uid,
                username: config.username,
                reportedAt: timestamp
            )

            let (callback, effective, changed) = state.withLock { s -> ((@Sendable (ProgramResumeRecord?) -> Void)?, ProgramResumeRecord?, Bool) in
                s.lastAcceptedTime[pid] = (verifiedIdentity?.startTime, reportTime)
                // Any real report replaces any seeded inherited record.
                removeInheritedEntriesLocked(in: &s)
                // New live report supersedes grace-period record.
                s.recentlyExited = nil

                pruneDeadLocked(&s, now: timestamp)
                if s.entries[pid] == nil && s.entries.count >= Self.maxEntriesPerPane {
                    evictOneLocked(&s)
                }

                s.entries[pid]?.watcher?.cancel()
                let watcher = dependencies.watchExits
                    ? makeWatcher(pid: pid, startTime: verifiedIdentity?.startTime)
                    : nil
                s.entries[pid] = ActiveEntry(
                    pid: pid,
                    startTime: verifiedIdentity?.startTime,
                    depth: depth,
                    record: record,
                    lastAcceptedTime: reportTime,
                    isInherited: false,
                    seededAt: nil,
                    observedChild: false,
                    watcher: watcher
                )

                let next = resolveEffectiveLocked(&s, gracePeriod: 0, now: timestamp)
                let didChange = next != s.lastPublishedEffective
                s.lastPublishedEffective = next
                return (s.onEffectiveRecordChanged, next, didChange)
            }
            if changed {
                callback?(effective)
            }
            return result
        }
    }

    /// Returns the pane's current effective resume record (ancestor beats descendant).
    /// Pass `gracePeriod: 2.0` during orderly shutdown (`saveForTermination` / `SIGTERM`).
    public func effectiveRecord(
        gracePeriod: TimeInterval = 0,
        now: Date? = nil
    ) -> ProgramResumeRecord? {
        let timestamp = now ?? dependencies.now()
        let (callback, effective, changed) = state.withLock { s -> ((@Sendable (ProgramResumeRecord?) -> Void)?, ProgramResumeRecord?, Bool) in
            guard s.enabled else {
                return (nil, nil, false)
            }
            if !s.allowRoot && dependencies.isRunningAsRoot() {
                return (nil, nil, false)
            }
            let record = resolveEffectiveLocked(&s, gracePeriod: gracePeriod, now: timestamp)
            // Only publish live changes when querying outside shutdown grace.
            let didChange = gracePeriod == 0 && record != s.lastPublishedEffective
            if didChange {
                s.lastPublishedEffective = record
            }
            return (s.onEffectiveRecordChanged, record, didChange)
        }
        if changed {
            callback?(effective)
        }
        return effective
    }

    /// Read-only snapshot for the *Show Program Resume Info…* UI.
    public func snapshot(now: Date? = nil) -> ProgramResumeSnapshot {
        let timestamp = now ?? dependencies.now()
        return state.withLock { s in
            pruneDeadLocked(&s, now: timestamp)
            let best = selectBestEntryLocked(s)
            let sortedEntries = s.entries.values
                .sorted { lhs, rhs in
                    if lhs.depth != rhs.depth { return lhs.depth < rhs.depth }
                    return lhs.record.reportedAt > rhs.record.reportedAt
                }
                .map {
                    ProgramResumeEntrySnapshot(
                        pid: $0.pid,
                        depth: $0.depth,
                        record: $0.record,
                        isInherited: $0.isInherited
                    )
                }
            return ProgramResumeSnapshot(
                isArmed: s.enabled && s.token != nil && (s.allowRoot || !dependencies.isRunningAsRoot()),
                shellPID: s.shellPID,
                effectiveRecord: best?.record,
                effectivePID: best?.pid,
                entries: sortedEntries
            )
        }
    }

    /// Call on periodic liveness checks (e.g. Linux fallback without `pidfd_open`)
    /// to reap exited PIDs and notify observers.
    public func checkLiveness(now: Date? = nil) {
        _ = effectiveRecord(gracePeriod: 0, now: now)
    }

    // MARK: - Internal helpers

    private func makeWatcher(pid: Int32, startTime: Date?) -> ProcessExitWatcher? {
        ProcessExitWatcher(pid: pid, queue: exitQueue) { [weak self] in
            self?.handleProcessExit(pid: pid, expectedStartTime: startTime, now: nil)
        }
    }

    private func handleProcessExit(pid: Int32, expectedStartTime: Date?, now: Date?) {
        let timestamp = now ?? dependencies.now()
        let (callback, effective, changed) = state.withLock { s -> ((@Sendable (ProgramResumeRecord?) -> Void)?, ProgramResumeRecord?, Bool) in
            guard let entry = s.entries[pid] else {
                return (nil, nil, false)
            }
            if let expectedStartTime, let entryStart = entry.startTime,
               abs(expectedStartTime.timeIntervalSince(entryStart)) > 0.01 {
                return (nil, nil, false)
            }
            entry.watcher?.cancel()
            s.entries.removeValue(forKey: pid)
            // Keep confirmed recent exits in the 2-second shutdown grace window.
            s.recentlyExited = RecentlyExited(
                pid: entry.pid,
                depth: entry.depth,
                record: entry.record,
                exitedAt: timestamp
            )
            let next = resolveEffectiveLocked(&s, gracePeriod: 0, now: timestamp)
            let didChange = next != s.lastPublishedEffective
            s.lastPublishedEffective = next
            return (s.onEffectiveRecordChanged, next, didChange)
        }
        if changed {
            callback?(effective)
        }
    }

    private func removePIDLocked(_ pid: Int32, clearGrace: Bool, in s: inout State) {
        s.entries[pid]?.watcher?.cancel()
        s.entries.removeValue(forKey: pid)
        if clearGrace, s.recentlyExited?.pid == pid {
            s.recentlyExited = nil
        }
    }

    private func removeInheritedEntriesLocked(in s: inout State) {
        for (pid, entry) in s.entries where entry.isInherited {
            entry.watcher?.cancel()
            s.entries.removeValue(forKey: pid)
        }
    }

    private func pruneDeadLocked(_ s: inout State, now: Date) {
        for (pid, var entry) in Array(s.entries) {
            guard pid > 0 else { continue }
            guard let live = dependencies.processIdentity(pid), live.uid == s.uid else {
                // Lazy discovery of an already-dead PID does not grant a fresh
                // 2-second grace window (the process could have exited long ago).
                entry.watcher?.cancel()
                s.entries.removeValue(forKey: pid)
                continue
            }
            // Detect PID reuse via startTime mismatch.
            if let expectedStart = entry.startTime,
               let liveStart = live.startTime,
               abs(expectedStart.timeIntervalSince(liveStart)) > 0.01 {
                entry.watcher?.cancel()
                s.entries.removeValue(forKey: pid)
                continue
            }
            // Inherited child record anchored on shellPID: track whether the
            // resumed child is still running, and drop once the shell is idle.
            if entry.isInherited && !entry.record.isInitialProcess && s.shellPID > 0 {
                if dependencies.hasChildren(s.shellPID) {
                    if !entry.observedChild {
                        entry.observedChild = true
                        s.entries[pid] = entry
                    }
                } else {
                    let elapsed = entry.seededAt.map { now.timeIntervalSince($0) } ?? Self.inheritedStartupWindow
                    if entry.observedChild || elapsed >= Self.inheritedStartupWindow {
                        entry.watcher?.cancel()
                        s.entries.removeValue(forKey: pid)
                    }
                }
            }
        }
        // Expire old grace entry.
        if let exited = s.recentlyExited, now.timeIntervalSince(exited.exitedAt) > Self.defaultGracePeriod {
            s.recentlyExited = nil
        }
    }

    private func evictOneLocked(_ s: inout State) {
        // Evict deepest (most descendant), then oldest reportedAt.
        guard let victim = s.entries.values.max(by: { lhs, rhs in
            if lhs.depth != rhs.depth { return lhs.depth < rhs.depth }
            return lhs.record.reportedAt > rhs.record.reportedAt
        }) else {
            return
        }
        victim.watcher?.cancel()
        s.entries.removeValue(forKey: victim.pid)
    }

    private func selectBestEntryLocked(_ s: State) -> ActiveEntry? {
        // Ancestor (smallest depth) beats descendant; tie-break by newest reportedAt.
        s.entries.values.min { lhs, rhs in
            if lhs.depth != rhs.depth { return lhs.depth < rhs.depth }
            return lhs.record.reportedAt > rhs.record.reportedAt
        }
    }

    private func resolveEffectiveLocked(
        _ s: inout State,
        gracePeriod: TimeInterval,
        now: Date
    ) -> ProgramResumeRecord? {
        pruneDeadLocked(&s, now: now)
        if let best = selectBestEntryLocked(s) {
            return best.record
        }
        if gracePeriod > 0,
           let exited = s.recentlyExited,
           now.timeIntervalSince(exited.exitedAt) <= gracePeriod {
            return exited.record
        }
        return nil
    }
}
