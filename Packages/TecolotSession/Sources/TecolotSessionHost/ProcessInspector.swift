//
// ProcessInspector.swift
// TecolotSessionHost
//
// Reads the foreground process of the session's PTY, for pane icons, the
// file-drop quoting dialect and the close confirmation.
//

import Foundation
import TecolotSessionDirectory
import TecolotWire
#if canImport(Darwin)
    import Darwin
#elseif canImport(Glibc)
    import Glibc
#endif

public struct ProcessIdentity: Equatable, Sendable {
    public var ppid: Int32
    public var uid: UInt32
    public var startTime: Date?

    public init(ppid: Int32, uid: UInt32, startTime: Date?) {
        self.ppid = ppid
        self.uid = uid
        self.startTime = startTime
    }
}

public enum ProcessInspector {
    static func decodeCString(_ buffer: [CChar]) -> String {
        String(decoding: buffer.prefix {
            $0 != 0
        }.map {
            UInt8(bitPattern: $0)
        }, as: UTF8.self)
    }

    static func foreground(ptyDescriptor: Int32) -> WireProcess? {
        guard ptyDescriptor >= 0 else {
            return nil
        }
        let group = tcgetpgrp(ptyDescriptor)
        guard group > 0 else {
            return nil
        }
        let path = executablePath(group) ?? ""
        let name = processName(group) ?? (path as NSString).lastPathComponent
        return WireProcess(pid: group, name: name, path: path)
    }

    public static func hasChildren(_ pid: Int32) -> Bool {
        guard pid > 0 else {
            return false
        }
        #if canImport(Darwin)
            // A nil buffer returns an allocation estimate, even for a childless process.
            let bytes = proc_listchildpids(pid, nil, 0)
            guard bytes > 0 else {
                return false
            }
            var children = [pid_t](repeating: 0, count: max(1, Int(bytes) / MemoryLayout<pid_t>.stride))
            let filled = children.withUnsafeMutableBytes {
                proc_listchildpids(pid, $0.baseAddress, Int32($0.count))
            }
            return filled > 0 && children.contains {
                $0 > 0
            }
        #else
            let path = "/proc/\(pid)/task/\(pid)/children"
            guard let text = try? String(contentsOfFile: path, encoding: .utf8) else {
                return false
            }
            return !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        #endif
    }

    static func executablePath(_ pid: Int32) -> String? {
        #if canImport(Darwin)
            var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
            let length = buffer.withUnsafeMutableBufferPointer {
                proc_pidpath(pid, $0.baseAddress, UInt32($0.count))
            }
            guard length > 0 else {
                return nil
            }
            return decodeCString(buffer)
        #else
            return try? FileManager.default.destinationOfSymbolicLink(atPath: "/proc/\(pid)/exe")
        #endif
    }

    static func processName(_ pid: Int32) -> String? {
        #if canImport(Darwin)
            var buffer = [CChar](repeating: 0, count: 256)
            let length = buffer.withUnsafeMutableBufferPointer {
                proc_name(pid, $0.baseAddress, UInt32($0.count))
            }
            guard length > 0 else {
                return nil
            }
            return decodeCString(buffer)
        #else
            guard let text = try? String(contentsOfFile: "/proc/\(pid)/comm", encoding: .utf8) else {
                return nil
            }
            return text.trimmingCharacters(in: .whitespacesAndNewlines)
        #endif
    }

    /// True when `pid` completed an `exec` after `fork`, false when it did not,
    /// or nil when the flag cannot be read on this platform.
    static func didExec(_ pid: Int32) -> Bool? {
        guard pid > 0 else {
            return nil
        }
        #if canImport(Darwin)
            var info = proc_bsdinfo()
            let infoSize = Int32(MemoryLayout<proc_bsdinfo>.size)
            guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, infoSize) == infoSize else {
                return nil
            }
            return (info.pbi_flags & UInt32(PROC_FLAG_EXEC)) != 0
        #else
            return nil
        #endif
    }

    /// Reads parent PID, real UID, and process start time for `pid`.
    /// Returns nil when `pid` does not exist or cannot be inspected.
    public static func processIdentity(of pid: Int32) -> ProcessIdentity? {
        guard pid > 0 else {
            return nil
        }
        #if canImport(Darwin)
            var info = proc_bsdinfo()
            let infoSize = Int32(MemoryLayout<proc_bsdinfo>.size)
            guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, infoSize) == infoSize else {
                return nil
            }
            let start = Date(
                timeIntervalSince1970: TimeInterval(info.pbi_start_tvsec)
                    + TimeInterval(info.pbi_start_tvusec) / 1_000_000.0
            )
            return ProcessIdentity(ppid: Int32(info.pbi_ppid), uid: info.pbi_uid, startTime: start)
        #else
            guard let statText = try? String(contentsOfFile: "/proc/\(pid)/stat", encoding: .utf8),
                  let closeParen = statText.lastIndex(of: ")") else {
                return nil
            }
            let afterParen = statText[statText.index(after: closeParen)...]
            let fields = afterParen.split(whereSeparator: { $0 == " " || $0 == "\n" })
            // After `)`: field 0 is state, field 1 is ppid.
            guard fields.count >= 2, let ppid = Int32(fields[1]) else {
                return nil
            }
            guard let statusText = try? String(contentsOfFile: "/proc/\(pid)/status", encoding: .utf8) else {
                return nil
            }
            var uid: UInt32?
            for line in statusText.split(separator: "\n") where line.hasPrefix("Uid:") {
                let parts = line.dropFirst(4).split(whereSeparator: { $0 == "\t" || $0 == " " })
                if let first = parts.first, let parsed = UInt32(first) {
                    uid = parsed
                }
                break
            }
            guard let resolvedUID = uid else {
                return nil
            }
            return ProcessIdentity(
                ppid: ppid,
                uid: resolvedUID,
                startTime: SessionDirectory.processStartTime(pid)
            )
        #endif
    }

    /// Walks the parent chain of `pid` up to `rootPID`, verifying that `pid`
    /// is alive, owned by `expectedUID`, and is `rootPID` (depth 0) or a
    /// descendant of `rootPID` (depth >= 1).
    public static func ancestryDepth(
        of pid: Int32,
        under rootPID: Int32,
        expectedUID: UInt32 = UInt32(geteuid()),
        maxDepth: Int = 64,
        lookup: (Int32) -> ProcessIdentity? = ProcessInspector.processIdentity(of:)
    ) -> Int? {
        guard pid > 0, rootPID > 0 else {
            return nil
        }
        guard let initial = lookup(pid), initial.uid == expectedUID else {
            return nil
        }
        if pid == rootPID {
            return 0
        }
        var current = initial.ppid
        var depth = 1
        var visited: Set<Int32> = [pid]
        while depth <= maxDepth, current > 1, visited.insert(current).inserted {
            if current == rootPID {
                return depth
            }
            guard let parent = lookup(current) else {
                return nil
            }
            current = parent.ppid
            depth += 1
        }
        return nil
    }
}

/// Watches one process PID for exit using zero-polling OS notifications:
/// `DispatchSource.makeProcessSource` on Darwin and `pidfd_open` +
/// `DispatchSource.makeReadSource` on Linux (with clean fallback if unavailable).
public final class ProcessExitWatcher: @unchecked Sendable {
    private var darwinSource: (any DispatchSourceProcess)?
    private var readSource: (any DispatchSourceRead)?
    private var pidfd: Int32 = -1

    public init?(pid: Int32, queue: DispatchQueue, onExit: @escaping @Sendable () -> Void) {
        guard pid > 0 else {
            return nil
        }
        #if canImport(Darwin)
            let source = DispatchSource.makeProcessSource(
                identifier: pid,
                eventMask: .exit,
                queue: queue
            )
            source.setEventHandler {
                onExit()
            }
            darwinSource = source
            source.resume()
        #elseif os(Linux)
            #if arch(arm64) || arch(x86_64)
                let sysPidfdOpen: Int = 434
                let fd = Int32(syscall(sysPidfdOpen, pid, UInt32(0)))
                guard fd >= 0 else {
                    return nil
                }
                pidfd = fd
                let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
                source.setEventHandler {
                    onExit()
                }
                source.setCancelHandler {
                    close(fd)
                }
                readSource = source
                source.resume()
            #else
                return nil
            #endif
        #else
            return nil
        #endif
    }

    public func cancel() {
        darwinSource?.cancel()
        darwinSource = nil
        readSource?.cancel()
        readSource = nil
        pidfd = -1
    }

    deinit {
        cancel()
    }
}
