//
// ProcArgsParser.swift
// TecolotProcessInfo
//
// Shared Darwin `KERN_PROCARGS2` parser and shell argument classifier used by
// both `ProcessFactsReader` (partial, bounded reads) and `isInteractiveShell`
// (strict, full-argv reads).
//

#if canImport(Darwin)
import Darwin
#endif

public enum ProcArgsParser {
    /// Known interactive/command shells.
    public static let knownShells: Set<String> = [
        "sh", "bash", "zsh", "fish", "dash", "ksh", "mksh", "ash", "csh", "tcsh", "nu", "nushell",
    ]

    /// Shell options whose value is the next argument.
    private static let valuedShellOptions: Set<String> = [
        "-o", "+o", "-O", "+O", "--rcfile", "--init-file", "-C", "--init-command",
    ]

    /// Maximum `KERN_PROCARGS2` buffer size we will allocate (capped at 4 MiB).
    private static let maxArgBufferBytes: Int = {
        #if canImport(Darwin)
        var mib: [Int32] = [CTL_KERN, KERN_ARGMAX]
        var argMax: Int32 = 0
        var size = MemoryLayout<Int32>.size
        if sysctl(&mib, 2, &argMax, &size, nil, 0) == 0, argMax > 0 {
            return min(max(Int(argMax), 4096), 4 * 1024 * 1024)
        }
        #endif
        return 262_144
    }()

    /// Parses a raw Darwin `KERN_PROCARGS2` buffer: `[argc: Int32][exec_path\0\0...][argv[0]\0...]`.
    ///
    /// - Parameters:
    ///   - buffer: Raw bytes returned by `sysctl([CTL_KERN, KERN_PROCARGS2, pid])`.
    ///   - maxArguments: Maximum number of arguments to decode, or `nil` for all `argc`.
    ///   - allowPartial: When `false` (used by `isInteractiveShell`), fails closed (`nil`)
    ///     on `argc == 0`, truncation, or missing NUL terminators. When `true` (used by
    ///     `ProcessFactsReader`), retains whatever `execPath` and arguments could be decoded
    ///     even if the process overwrote its argv area via `setproctitle` / `process.title`.
    public static func parseProcArgs2(
        _ buffer: ArraySlice<UInt8>,
        maxArguments: Int?,
        allowPartial: Bool
    ) -> (execPath: String?, arguments: [String])? {
        let start = buffer.startIndex
        let end = buffer.endIndex
        guard buffer.count > MemoryLayout<Int32>.size else {
            return nil
        }

        let argc: Int32 = buffer.withUnsafeBytes { raw in
            raw.loadUnaligned(as: Int32.self)
        }
        guard argc >= 0 else {
            return nil
        }

        var pos = start + MemoryLayout<Int32>.size
        var execEnd = pos
        while execEnd < end, buffer[execEnd] != 0 {
            execEnd += 1
        }
        if execEnd == end {
            guard allowPartial else {
                return nil
            }
            let execSlice = buffer[pos..<execEnd]
            guard !execSlice.isEmpty else {
                return nil
            }
            return (String(decoding: execSlice, as: UTF8.self), [])
        }

        let execSlice = buffer[pos..<execEnd]
        let execPath = execSlice.isEmpty ? nil : String(decoding: execSlice, as: UTF8.self)

        pos = execEnd
        while pos < end, buffer[pos] == 0 {
            pos += 1
        }

        if argc == 0 {
            guard allowPartial, execPath != nil else {
                return nil
            }
            return (execPath, [])
        }

        let targetCount: Int
        if let maxArguments {
            targetCount = min(Int(argc), max(0, maxArguments))
        } else {
            targetCount = Int(argc)
        }

        var arguments: [String] = []
        arguments.reserveCapacity(min(targetCount, 16))

        while arguments.count < targetCount, pos < end {
            var argEnd = pos
            while argEnd < end, buffer[argEnd] != 0 {
                argEnd += 1
            }
            if argEnd == end {
                guard allowPartial else {
                    return nil
                }
                arguments.append(String(decoding: buffer[pos..<end], as: UTF8.self))
                pos = end
                break
            }
            arguments.append(String(decoding: buffer[pos..<argEnd], as: UTF8.self))
            pos = argEnd + 1
        }

        if !allowPartial {
            guard arguments.count == targetCount else {
                return nil
            }
        } else if execPath == nil, arguments.isEmpty {
            return nil
        }

        return (execPath, arguments)
    }

    #if canImport(Darwin)
    /// Reads `KERN_PROCARGS2` for `pid`, reusing `scratch` to avoid repeated large allocations.
    public static func readProcessArguments(
        of pid: pid_t,
        maxArguments: Int?,
        allowPartial: Bool,
        scratch: inout [UInt8]
    ) -> (execPath: String?, arguments: [String])? {
        guard pid > 0 else {
            return nil
        }
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size else {
            return nil
        }

        let cap = maxArgBufferBytes
        var targetSize = min(size, cap)
        if scratch.count < targetSize {
            scratch = [UInt8](repeating: 0, count: targetSize)
        }

        var actualSize = targetSize
        var status = scratch.withUnsafeMutableBytes { raw -> Int32 in
            guard let base = raw.baseAddress else {
                return -1
            }
            return sysctl(&mib, 3, base, &actualSize, nil, 0)
        }

        if status != 0, errno == ENOMEM, targetSize < cap {
            targetSize = cap
            if scratch.count < targetSize {
                scratch = [UInt8](repeating: 0, count: targetSize)
            }
            actualSize = targetSize
            status = scratch.withUnsafeMutableBytes { raw -> Int32 in
                guard let base = raw.baseAddress else {
                    return -1
                }
                return sysctl(&mib, 3, base, &actualSize, nil, 0)
            }
        }

        guard status == 0, actualSize > MemoryLayout<Int32>.size, actualSize <= scratch.count else {
            return nil
        }
        return parseProcArgs2(scratch[0..<actualSize], maxArguments: maxArguments, allowPartial: allowPartial)
    }

    /// Strict full-argv read for callers such as `canChangeDirectory` (`isInteractiveShell`).
    public static func processArguments(of pid: pid_t) -> [String]? {
        var scratch: [UInt8] = []
        return readProcessArguments(of: pid, maxArguments: nil, allowPartial: false, scratch: &scratch)?.arguments
    }

    /// Whether `pid` is an interactive shell waiting at a prompt.
    /// Fails closed when arguments cannot be read completely.
    public static func isInteractiveShell(processID: pid_t) -> Bool {
        processArguments(of: processID).map { isInteractiveShell(arguments: $0) } ?? false
    }
    #endif

    /// Whether a shell started with `arguments` (starting with `argv0`) waits at a prompt:
    /// a shell running a script (`bash build.sh`) or command string (`sh -c`) returns `false`.
    public static func isInteractiveShell(arguments: [String]) -> Bool {
        var index = 1
        while index < arguments.count {
            let argument = arguments[index]
            if valuedShellOptions.contains(argument) {
                index += 2
                continue
            }
            if argument == "--" || argument == "-" {
                return index + 1 >= arguments.count
            }
            if argument.hasPrefix("--") {
                if argument == "--command" || argument.hasPrefix("--command=") {
                    return false
                }
                index += 1
                continue
            }
            if argument.hasPrefix("-") || argument.hasPrefix("+") {
                if argument.hasPrefix("-"), argument.dropFirst().contains("c") {
                    return false
                }
                index += 1
                continue
            }
            // First positional operand is a script.
            return false
        }
        return true
    }

    /// True when the process is a known shell invoked with `-c` / `--command` (or bundled `-lc`),
    /// so `ForegroundJobSelector` can look through it when it appears beneath another wrapper.
    public static func isCommandShell(commandName: String, arguments: [String]) -> Bool {
        guard knownShells.contains(commandName), !isInteractiveShell(arguments: arguments) else {
            return false
        }
        var index = 1
        while index < arguments.count {
            let argument = arguments[index]
            if valuedShellOptions.contains(argument) {
                index += 2
                continue
            }
            if argument == "--" || argument == "-" {
                return false
            }
            if argument.hasPrefix("--") {
                if argument == "--command" || argument.hasPrefix("--command=") {
                    return true
                }
                index += 1
                continue
            }
            if argument.hasPrefix("-") || argument.hasPrefix("+") {
                if argument.hasPrefix("-"), argument.dropFirst().contains("c") {
                    return true
                }
                index += 1
                continue
            }
            return false
        }
        return false
    }

    /// Extracts a normalised lowercase basename (with any leading `-` stripped) from a path or name.
    public static func normalizedCommandName(_ raw: String) -> String {
        let last = raw.split(separator: "/").last.map(String.init) ?? raw
        let trimmed = last.hasPrefix("-") ? String(last.dropFirst()) : last
        return trimmed.lowercased()
    }
}
