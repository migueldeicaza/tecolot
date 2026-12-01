//
// ProcessFactsReader.swift
// TecolotProcessInfo
//
// Reads Darwin process facts (`proc_pidinfo`, `proc_pidpath`, `KERN_PROCARGS2`,
// `PROC_PIDVNODEPATHINFO`) with an `execve()`-safe cache and reusable scratch buffer.
//

import TecolotWire
#if canImport(Darwin)
import Darwin
#endif

/// Transient Darwin process metadata paired with `ProcessFacts`. Never sent on the wire.
public struct InspectedProcess: Hashable, Sendable {
    public var facts: ProcessFacts
    public var ppid: Int32
    public var pgid: Int32
    public var didExec: Bool
    /// Shell started with `-c` / `--command` / `-lc`.
    public var isCommandShell: Bool
    /// Shell started interactively (without `-c` or a script operand).
    public var isInteractiveShell: Bool
    /// `cargo run`, `go run`, `bun run <pkg-script>`, `bun x`, or `deno task`.
    public var isRunnerSubcommand: Bool

    public init(
        facts: ProcessFacts,
        ppid: Int32,
        pgid: Int32,
        didExec: Bool,
        isCommandShell: Bool = false,
        isInteractiveShell: Bool = false,
        isRunnerSubcommand: Bool = false
    ) {
        self.facts = facts
        self.ppid = ppid
        self.pgid = pgid
        self.didExec = didExec
        self.isCommandShell = isCommandShell
        self.isInteractiveShell = isInteractiveShell
        self.isRunnerSubcommand = isRunnerSubcommand
    }
}

/// Snapshot of the fields read from `proc_bsdinfo` in one syscall.
public struct ProcessBSDInfo: Hashable, Sendable {
    public var pid: Int32
    public var ppid: Int32
    public var pgid: Int32
    public var startTime: UInt64
    public var didExec: Bool
    public var name: String
    public var isZombie: Bool

    public init(
        pid: Int32,
        ppid: Int32,
        pgid: Int32,
        startTime: UInt64,
        didExec: Bool,
        name: String,
        isZombie: Bool = false
    ) {
        self.pid = pid
        self.ppid = ppid
        self.pgid = pgid
        self.startTime = startTime
        self.didExec = didExec
        self.name = name
        self.isZombie = isZombie
    }
}

/// Abstraction over Darwin process syscalls so `ProcessFactsReader` and
/// `ForegroundJobSelector` can be unit-tested with synthetic process trees.
public protocol ProcessSystemAccess: Sendable {
    func foregroundProcessGroup(for fileDescriptor: Int32) -> Int32?
    func processIDs(inGroup processGroup: Int32) -> [Int32]
    func childProcessIDs(of pid: Int32) -> [Int32]
    func bsdInfo(of pid: Int32) -> ProcessBSDInfo?
    func executablePath(of pid: Int32) -> String?
    func workingDirectory(of pid: Int32) -> String?
    func processArguments(
        of pid: Int32,
        maxArguments: Int?,
        allowPartial: Bool,
        scratch: inout [UInt8]
    ) -> (execPath: String?, arguments: [String])?
    func nowMicroseconds() -> UInt64
}

#if canImport(Darwin)
public struct DarwinProcessSystemAccess: ProcessSystemAccess {
    public init() {}

    public func foregroundProcessGroup(for fileDescriptor: Int32) -> Int32? {
        guard fileDescriptor >= 0 else {
            return nil
        }
        let group = tcgetpgrp(fileDescriptor)
        return group > 0 ? group : nil
    }

    public func processIDs(inGroup processGroup: Int32) -> [Int32] {
        guard processGroup > 0 else {
            return []
        }
        let bytes = proc_listpids(UInt32(PROC_PGRP_ONLY), UInt32(processGroup), nil, 0)
        guard bytes > 0 else {
            return []
        }
        var pids = [pid_t](repeating: 0, count: Int(bytes) / MemoryLayout<pid_t>.stride + 32)
        let filled = pids.withUnsafeMutableBytes {
            proc_listpids(UInt32(PROC_PGRP_ONLY), UInt32(processGroup), $0.baseAddress, Int32($0.count))
        }
        guard filled > 0 else {
            return []
        }
        return pids.prefix(Int(filled) / MemoryLayout<pid_t>.stride).filter { $0 > 0 }
    }

    public func childProcessIDs(of pid: Int32) -> [Int32] {
        guard pid > 0 else {
            return []
        }
        // Unlike `proc_listpids` (which returns bytes), `proc_listchildpids`
        // returns the number of PIDs. A nil buffer returns a count estimate
        // even for a childless process.
        let estimatedCount = proc_listchildpids(pid, nil, 0)
        guard estimatedCount > 0 else {
            return []
        }
        var children = [pid_t](repeating: 0, count: max(16, Int(estimatedCount) + 8))
        let count = children.withUnsafeMutableBytes {
            proc_listchildpids(pid, $0.baseAddress, Int32($0.count))
        }
        guard count > 0 else {
            return []
        }
        return children.prefix(min(Int(count), children.count)).filter { $0 > 0 }
    }

    public func bsdInfo(of pid: Int32) -> ProcessBSDInfo? {
        guard pid > 0 else {
            return nil
        }
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else {
            return nil
        }
        let pbiName = Self.decodeCStringTuple(info.pbi_name)
        let name = pbiName.isEmpty ? Self.decodeCStringTuple(info.pbi_comm) : pbiName
        let startTime = info.pbi_start_tvsec &* 1_000_000 &+ info.pbi_start_tvusec
        return ProcessBSDInfo(
            pid: pid,
            ppid: Int32(info.pbi_ppid),
            pgid: Int32(info.pbi_pgid),
            startTime: startTime,
            didExec: (info.pbi_flags & UInt32(PROC_FLAG_EXEC)) != 0,
            name: name,
            isZombie: info.pbi_status == UInt32(SZOMB)
        )
    }

    public func executablePath(of pid: Int32) -> String? {
        guard pid > 0 else {
            return nil
        }
        var buffer = [UInt8](repeating: 0, count: 4 * Int(MAXPATHLEN))
        let count = buffer.withUnsafeMutableBytes {
            proc_pidpath(pid, $0.baseAddress, UInt32($0.count))
        }
        guard count > 0 else {
            return nil
        }
        let slice = buffer.prefix(Int(count)).prefix { $0 != 0 }
        guard !slice.isEmpty else {
            return nil
        }
        return String(decoding: slice, as: UTF8.self)
    }

    public func workingDirectory(of pid: Int32) -> String? {
        guard pid > 0 else {
            return nil
        }
        var pathInfo = proc_vnodepathinfo()
        let size = Int32(MemoryLayout<proc_vnodepathinfo>.size)
        let result = withUnsafeMutablePointer(to: &pathInfo) { ptr in
            proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, ptr, size)
        }
        guard result == size else {
            return nil
        }
        let path = Self.decodeCStringTuple(pathInfo.pvi_cdir.vip_path)
        return path.isEmpty ? nil : path
    }

    public func processArguments(
        of pid: Int32,
        maxArguments: Int?,
        allowPartial: Bool,
        scratch: inout [UInt8]
    ) -> (execPath: String?, arguments: [String])? {
        ProcArgsParser.readProcessArguments(
            of: pid,
            maxArguments: maxArguments,
            allowPartial: allowPartial,
            scratch: &scratch
        )
    }

    public func nowMicroseconds() -> UInt64 {
        var tv = timeval()
        gettimeofday(&tv, nil)
        return UInt64(max(0, tv.tv_sec)) &* 1_000_000 &+ UInt64(max(0, tv.tv_usec))
    }

    private static func decodeCStringTuple<T>(_ tuple: T) -> String {
        withUnsafeBytes(of: tuple) { raw in
            let prefix = raw.prefix { $0 != 0 }
            return String(decoding: prefix, as: UTF8.self)
        }
    }
}
#endif

/// Reads and caches `InspectedProcess` values for Darwin processes.
public struct ProcessFactsReader: Sendable {
    public struct CacheKey: Hashable, Sendable {
        public var pid: Int32
        public var startTime: UInt64
        public var didExec: Bool
        public var executableKey: String

        public init(pid: Int32, startTime: UInt64, didExec: Bool, executableKey: String) {
            self.pid = pid
            self.startTime = startTime
            self.didExec = didExec
            self.executableKey = executableKey
        }
    }

    /// Maximum number of arguments read by `ProcessFactsReader`: `argv0`, optional
    /// subcommand, and up to 8 scanned arguments (§5.2).
    public static let maxFactsArguments = 10
    /// Age after which an interpreter with no script/module/`process.title` is treated
    /// as settled so subsequent probes skip `KERN_PROCARGS2` (§5.5).
    public static let interpreterSettleDurationMicroseconds: UInt64 = 10_000_000

    public let system: any ProcessSystemAccess
    private var cache: [CacheKey: InspectedProcess] = [:]
    private var scratch: [UInt8] = []

    public init(system: any ProcessSystemAccess) {
        self.system = system
    }

    #if canImport(Darwin)
    public init() {
        self.system = DarwinProcessSystemAccess()
    }
    #endif

    /// Number of entries currently held in the cache (for tests).
    public var cacheCount: Int {
        cache.count
    }

    /// Reads one process, reusing cached `KERN_PROCARGS2` facts whenever `(pid, startTime,
    /// didExec, executableKey)` matches and the process is either a non-interpreter or a
    /// settled interpreter.
    public mutating func readProcess(
        pid: Int32,
        expectedGroup: Int32?,
        nowMicroseconds: UInt64,
        seenKeys: inout Set<CacheKey>
    ) -> InspectedProcess? {
        guard let before = system.bsdInfo(of: pid) else {
            return nil
        }
        if let expectedGroup, before.pgid != expectedGroup {
            return nil
        }
        let path = system.executablePath(of: pid)

        // Fast path: cache hit when `path` is known, avoiding `KERN_PROCARGS2`.
        if let path {
            let key = CacheKey(
                pid: pid,
                startTime: before.startTime,
                didExec: before.didExec,
                executableKey: path
            )
            if var cached = cache[key] {
                let isInterpreter = InterpreterScanner.interpreterKind(
                    path: cached.facts.path,
                    name: cached.facts.name,
                    argv0: cached.facts.argv0
                ) != nil
                if !isInterpreter || Self.isSettledInterpreter(cached.facts, nowMicroseconds: nowMicroseconds) {
                    guard
                        let after = system.bsdInfo(of: pid),
                        after.pgid == before.pgid,
                        after.startTime == before.startTime,
                        after.didExec == before.didExec else {
                        return nil
                    }
                    cached.ppid = after.ppid
                    cached.pgid = after.pgid
                    cache[key] = cached
                    seenKeys.insert(key)
                    return cached
                }
            }
        }

        // Read `KERN_PROCARGS2` (partial read, bounded to 10 args).
        let procArgs = system.processArguments(
            of: pid,
            maxArguments: Self.maxFactsArguments,
            allowPartial: true,
            scratch: &scratch
        )
        let invokedPath = procArgs?.execPath
        let argv0 = procArgs?.arguments.first.map {
            ProcessFacts.truncateUTF8($0, maxBytes: ProcessFacts.maxShortStringBytes)
        }
        let resolvedName = Self.nonEmptyName(bsdName: before.name, path: path, invokedPath: invokedPath, argv0: argv0)

        let key = CacheKey(
            pid: pid,
            startTime: before.startTime,
            didExec: before.didExec,
            executableKey: path ?? invokedPath ?? ""
        )
        let previous = cache[key]

        var script: String?
        var pythonModule: String?
        var isCommandShell = false
        var isInteractiveShell = false
        var isRunnerSubcommand = false

        let interpreter = InterpreterScanner.interpreterKind(path: path, name: resolvedName, argv0: argv0)
        if let args = procArgs?.arguments, !args.isEmpty {
            if let interpreter {
                let scan = InterpreterScanner.scanInterpreterArguments(
                    interpreter: interpreter,
                    arguments: args
                ) { [system] in
                    system.workingDirectory(of: pid)
                }
                script = scan.script
                pythonModule = scan.pythonModule
                isRunnerSubcommand = scan.isRunnerSubcommand
                // If `process.title` overwrote `argv[1..]` while `(pid, startTime, didExec, executableKey)`
                // stayed identical, preserve the previously observed script and module (§5.5).
                if script == nil, pythonModule == nil, let previous {
                    script = previous.facts.script
                    pythonModule = previous.facts.pythonModule
                    if !isRunnerSubcommand {
                        isRunnerSubcommand = previous.isRunnerSubcommand
                    }
                }
            } else {
                let cmd = ProcArgsParser.normalizedCommandName(path ?? invokedPath ?? argv0 ?? resolvedName)
                if ProcArgsParser.knownShells.contains(cmd) {
                    isCommandShell = ProcArgsParser.isCommandShell(commandName: cmd, arguments: args)
                    isInteractiveShell = ProcArgsParser.isInteractiveShell(arguments: args)
                }
                isRunnerSubcommand = InterpreterScanner.isRunnerSubcommand(commandName: cmd, arguments: args)
            }
        } else if let previous {
            script = previous.facts.script
            pythonModule = previous.facts.pythonModule
            isCommandShell = previous.isCommandShell
            isInteractiveShell = previous.isInteractiveShell
            isRunnerSubcommand = previous.isRunnerSubcommand
        } else {
            let cmd = ProcArgsParser.normalizedCommandName(path ?? invokedPath ?? argv0 ?? resolvedName)
            if ProcArgsParser.knownShells.contains(cmd) {
                // Without readable argv (e.g. EPERM), fail closed and assume interactive shell.
                isInteractiveShell = true
            }
        }

        // Verify neither PID reuse nor `execve()` happened mid-read (§5.2).
        guard
            let after = system.bsdInfo(of: pid),
            after.pgid == before.pgid,
            after.startTime == before.startTime,
            after.didExec == before.didExec else {
            return nil
        }

        let facts = ProcessFacts(
            pid: pid,
            startTime: before.startTime,
            name: resolvedName,
            path: path,
            invokedPath: invokedPath,
            argv0: argv0,
            script: script,
            pythonModule: pythonModule
        )
        let inspected = InspectedProcess(
            facts: facts,
            ppid: after.ppid,
            pgid: after.pgid,
            didExec: after.didExec,
            isCommandShell: isCommandShell,
            isInteractiveShell: isInteractiveShell,
            isRunnerSubcommand: isRunnerSubcommand
        )
        cache[key] = inspected
        seenKeys.insert(key)
        return inspected
    }

    /// Evicts cache entries not observed in the current probe sweep.
    public mutating func retainOnly(_ seenKeys: Set<CacheKey>) {
        guard !cache.isEmpty else {
            return
        }
        cache = cache.filter { seenKeys.contains($0.key) }
    }

    public mutating func clearCache() {
        cache.removeAll()
    }

    /// True once an interpreter has either revealed its script/module/non-interpreter `argv0`
    /// or has been running for at least 10 seconds (§5.5).
    public static func isSettledInterpreter(_ facts: ProcessFacts, nowMicroseconds: UInt64) -> Bool {
        if facts.script != nil || facts.pythonModule != nil {
            return true
        }
        if let argv0 = facts.argv0, !argv0.isEmpty, InterpreterScanner.interpreterKind(forBasename: argv0) == nil {
            return true
        }
        if nowMicroseconds >= facts.startTime,
           nowMicroseconds - facts.startTime >= interpreterSettleDurationMicroseconds {
            return true
        }
        return false
    }

    /// Shared pending-`exec` predicate: true when a foreground member is a forked child of
    /// the shell that has not completed `exec` yet and has no children of its own.
    public static func isPendingExec(
        shellPID: Int32,
        shellPath: String?,
        shellName: String? = nil,
        leaderPID: Int32,
        leaderPath: String?,
        leaderName: String? = nil,
        leaderHasChildren: Bool = false,
        leaderDidExec: Bool? = nil
    ) -> Bool {
        guard
            shellPID > 0, leaderPID > 0, leaderPID != shellPID,
            !leaderHasChildren,
            leaderDidExec != true,
            let shellPath, !shellPath.isEmpty,
            let leaderPath, shellPath == leaderPath else {
            return false
        }
        if let shellName, let leaderName, !shellName.isEmpty, !leaderName.isEmpty {
            return shellName == leaderName
        }
        return true
    }

    private static func nonEmptyName(
        bsdName: String,
        path: String?,
        invokedPath: String?,
        argv0: String?
    ) -> String {
        if !bsdName.isEmpty {
            return bsdName
        }
        for candidate in [path, invokedPath, argv0] {
            if let candidate, !candidate.isEmpty {
                let last = candidate.split(separator: "/").last.map(String.init) ?? candidate
                if !last.isEmpty {
                    return last
                }
            }
        }
        return "process"
    }
}
