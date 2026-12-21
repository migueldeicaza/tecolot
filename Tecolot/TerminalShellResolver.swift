import Darwin
import Foundation
import TecolotProcessInfo

nonisolated struct TerminalForegroundProcess: Sendable {
    struct Identity: Hashable, Sendable {
        let processID: Int32
        let startSeconds: UInt64
        let startMicroseconds: UInt64
    }

    let processID: Int32
    let startSeconds: UInt64
    let startMicroseconds: UInt64
    let executablePath: String?
    var didExec: Bool? = nil

    var identity: Identity {
        Identity(processID: processID, startSeconds: startSeconds, startMicroseconds: startMicroseconds)
    }
}

enum TerminalShellDialect: CaseIterable, Sendable {
    case bash, zsh, fish, nushell, elvish, unknown
}

/// Shell detection uses the leader. Icon selection uses `ForegroundJobSelector`.
protocol TerminalProcessInspecting {
    func foregroundProcessGroup(for fileDescriptor: Int32) -> pid_t?
    func ttyForegroundProcessGroup(for processID: pid_t) -> pid_t?
    func executablePath(for processID: pid_t) -> String?
    func processName(for processID: pid_t) -> String?
    func workingDirectory(for processID: pid_t) -> String?
    func processArguments(for processID: pid_t) -> [String]?
    func hasChildren(_ processID: pid_t) -> Bool
    func foregroundProcesses(in processGroup: pid_t) -> [TerminalForegroundProcess]
}

extension TerminalProcessInspecting {
    func ttyForegroundProcessGroup(for processID: pid_t) -> pid_t? {
        nil
    }

    func processName(for processID: pid_t) -> String? {
        nil
    }

    func workingDirectory(for processID: pid_t) -> String? {
        nil
    }

    func processArguments(for processID: pid_t) -> [String]? {
        nil
    }

    func hasChildren(_ processID: pid_t) -> Bool {
        false
    }

    func foregroundProcesses(in processGroup: pid_t) -> [TerminalForegroundProcess] {
        guard let path = executablePath(for: processGroup) else {
            return []
        }
        return [.init(processID: processGroup, startSeconds: 0, startMicroseconds: 0, executablePath: path)]
    }
}

struct SystemTerminalProcessInspector: TerminalProcessInspecting {
    nonisolated init() {}

    nonisolated func foregroundProcessGroup(for fileDescriptor: Int32) -> pid_t? {
        guard fileDescriptor >= 0 else {
            return nil
        }
        let processGroup = tcgetpgrp(fileDescriptor)
        return processGroup > 0 ? processGroup : nil
    }

    /// Reads the live controlling-terminal foreground process group (`e_tpgid`) of a local process via `sysctl`.
    nonisolated func ttyForegroundProcessGroup(for processID: pid_t) -> pid_t? {
        guard processID > 0 else {
            return nil
        }
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, processID]
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        guard sysctl(&mib, UInt32(mib.count), &info, &size, nil, 0) == 0,
              size == MemoryLayout<kinfo_proc>.stride
        else {
            return nil
        }
        let group = info.kp_eproc.e_tpgid
        return group > 0 ? group : nil
    }

    nonisolated func executablePath(for processID: pid_t) -> String? {
        DarwinProcessSystemAccess().executablePath(of: processID)
    }

    nonisolated func processName(for processID: pid_t) -> String? {
        DarwinProcessSystemAccess().bsdInfo(of: processID)?.name
    }

    /// True when the process has one or more child processes.
    nonisolated func hasChildren(_ processID: pid_t) -> Bool {
        guard processID > 0 else {
            return false
        }
        var children = [pid_t](repeating: 0, count: 16)
        let filled = children.withUnsafeMutableBytes {
            proc_listchildpids(processID, $0.baseAddress, Int32($0.count))
        }
        return filled > 0 && children.contains {
            $0 > 0
        }
    }

    /// Reads the live current working directory of a local process via `PROC_PIDVNODEPATHINFO`.
    nonisolated func workingDirectory(for processID: pid_t) -> String? {
        guard processID > 0 else {
            return nil
        }
        var pathInfo = proc_vnodepathinfo()
        let size = Int32(MemoryLayout<proc_vnodepathinfo>.size)
        let result = withUnsafeMutablePointer(to: &pathInfo) { ptr in
            proc_pidinfo(processID, PROC_PIDVNODEPATHINFO, 0, ptr, size)
        }
        guard result == size else {
            return nil
        }
        return withUnsafePointer(to: pathInfo.pvi_cdir.vip_path) { ptr in
            ptr.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { cString in
                let path = String(cString: cString)
                return path.isEmpty ? nil : path
            }
        }
    }

    nonisolated func processArguments(for processID: pid_t) -> [String]? {
        TerminalSessionController.processArguments(of: processID)
    }

    nonisolated func foregroundProcesses(in processGroup: pid_t) -> [TerminalForegroundProcess] {
        guard processGroup > 0 else {
            return []
        }
        let bytes = proc_listpids(UInt32(PROC_PGRP_ONLY), UInt32(processGroup), nil, 0)
        guard bytes > 0 else {
            return []
        }
        // Leave space for processes that start between the two calls.
        var pids = [pid_t](repeating: 0, count: Int(bytes) / MemoryLayout<pid_t>.stride + 32)
        let count = pids.withUnsafeMutableBytes {
            proc_listpids(UInt32(PROC_PGRP_ONLY), UInt32(processGroup), $0.baseAddress, Int32($0.count))
        }
        guard count > 0 else {
            return []
        }
        return pids.prefix(Int(count) / MemoryLayout<pid_t>.stride).filter {
            $0 > 0
        }.sorted().compactMap { pid in
            var info = proc_bsdinfo()
            let infoSize = Int32(MemoryLayout<proc_bsdinfo>.size)
            guard
                proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, infoSize) == infoSize,
                info.pbi_pgid == UInt32(processGroup) else {
                return nil
            }
            let path = executablePath(for: pid)
            // Reject a PID that was reused while its executable path was read.
            var current = proc_bsdinfo()
            guard
                proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &current, infoSize) == infoSize,
                current.pbi_pgid == info.pbi_pgid,
                current.pbi_start_tvsec == info.pbi_start_tvsec,
                current.pbi_start_tvusec == info.pbi_start_tvusec else {
                return nil
            }
            return .init(
                processID: pid,
                startSeconds: info.pbi_start_tvsec,
                startMicroseconds: info.pbi_start_tvusec,
                executablePath: path,
                didExec: (current.pbi_flags & UInt32(PROC_FLAG_EXEC)) != 0
            )
        }
    }
}

struct TerminalShellResolver {
    var processInspector: any TerminalProcessInspecting = SystemTerminalProcessInspector()

    /// Resolve on every insertion, including after a nested shell or exec.
    /// This is best effort: the foreground process can change after inspection.
    func dialect(for fileDescriptor: Int32?) -> TerminalShellDialect {
        guard
            let fileDescriptor,
            let processGroup = processInspector.foregroundProcessGroup(for: fileDescriptor),
            processGroup > 0 else {
            return .unknown
        }
        return dialect(forProcessID: processGroup)
    }

    func dialect(forProcessID processID: pid_t, fallbackCommand: String? = nil) -> TerminalShellDialect {
        let inspected = processID > 0
            ? (processInspector.executablePath(for: processID) ?? processInspector.processName(for: processID))
            : nil
        let raw = (inspected?.isEmpty == false ? inspected : nil) ?? fallbackCommand
        guard let raw, !raw.isEmpty else {
            return .unknown
        }
        return Self.dialect(forCommand: raw)
    }

    static func dialect(forCommand command: String) -> TerminalShellDialect {
        switch ProcArgsParser.normalizedCommandName(command) {
        case "bash":
            return .bash
        case "zsh":
            return .zsh
        case "fish":
            return .fish
        case "nu", "nushell":
            return .nushell
        case "elvish":
            return .elvish
        default:
            return .unknown
        }
    }
}
