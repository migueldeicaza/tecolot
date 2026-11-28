//
// ProgramResumeRecord.swift
// TecolotSessionDirectory
//
// Stores OSC 7577 resume records, removes reserved environment variables,
// and builds safe process launches without shell source text.
//

import Foundation
import TecolotTransport
#if canImport(Darwin)
    import Darwin
#elseif canImport(Glibc)
    import Glibc
#endif

/// Where the working directory of a saved resume record came from.
public enum ProgramResumeDirectorySource: String, Codable, Hashable, Sendable {
    /// Explicit `cwd` key in the OSC 7577 report. If missing on restore,
    /// the terminal MUST NOT resume the program.
    case explicitCwd
    /// Owner process's OS working directory read when the report was accepted.
    case processCwd
    /// Pane's OSC 7 directory (used only when the user opts in).
    case osc7
    /// No directory captured; use the new shell's default directory.
    case none
}

/// A verified OSC 7577 program resume record persisted across restarts.
/// Never stores `OSC7577_TOKEN`, `mac`, or raw process IDs.
public struct ProgramResumeRecord: Codable, Hashable, Sendable {
    public var argv: [String]
    public var cwd: String?
    public var cwdSource: ProgramResumeDirectorySource
    /// True when the reporting PID was the PTY's initial process (depth == 0).
    public var isInitialProcess: Bool
    /// User identity that accepted the report. If the restoring user differs,
    /// the record MUST be discarded.
    public var uid: UInt32
    public var username: String
    public var reportedAt: Date

    public init(
        argv: [String],
        cwd: String? = nil,
        cwdSource: ProgramResumeDirectorySource = .none,
        isInitialProcess: Bool = false,
        uid: UInt32,
        username: String,
        reportedAt: Date = Date()
    ) {
        self.argv = argv
        self.cwd = cwd
        self.cwdSource = cwdSource
        self.isInitialProcess = isInitialProcess
        self.uid = uid
        self.username = username
        // Normalize to whole seconds to match OSC 7577 Unix-second timestamps
        // and guarantee exact ISO-8601 JSON round-trip equality (e.g. BridgeServer).
        self.reportedAt = Date(timeIntervalSince1970: floor(reportedAt.timeIntervalSince1970))
    }

    /// True when `argv[0]` is a bare command name (contains no `/`).
    public var isBareExecutable: Bool {
        guard let first = argv.first, !first.isEmpty else {
            return false
        }
        return !first.contains("/")
    }

    /// Display basename of `argv[0]`. Not used for matching absolute paths
    /// against bare-name trust rules.
    public var executableName: String {
        guard let first = argv.first, !first.isEmpty else {
            return ""
        }
        return URL(fileURLWithPath: first).lastPathComponent
    }

    /// Human-readable representation of `argv` for banners and inspectors.
    /// Never passed to a shell for execution.
    public var displayCommand: String {
        argv.map(Self.displayToken).joined(separator: " ")
    }

    public func matchesUser(uid currentUID: UInt32, username currentUsername: String) -> Bool {
        uid == currentUID && username == currentUsername
    }

    private static func displayToken(_ token: String) -> String {
        let sanitized = ProgramResumeHandoff.stripForbiddenControlCharacters(token)
        if sanitized.isEmpty {
            return "''"
        }
        let safe = sanitized.unicodeScalars.allSatisfy { scalar in
            (scalar >= "a" && scalar <= "z")
                || (scalar >= "A" && scalar <= "Z")
                || (scalar >= "0" && scalar <= "9")
                || scalar == "_" || scalar == "-" || scalar == "." || scalar == "/" || scalar == ":" || scalar == "="
                || scalar == "+" || scalar == "@" || scalar == ","
        }
        if safe {
            return sanitized
        }
        return "'" + sanitized.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}

/// Environment variable hygiene, privilege checks, and one-time `0600` handoff
/// helpers for OSC 7577 execution without building shell source text.
public enum ProgramResumeHandoff {
    public static let tokenVariable = "OSC7577_TOKEN"
    public static let fileVariable = "TECOLOT_RESUME_FILE"
    public static let reservedPrefix = "TECOLOT_RESUME_"

    public static func isReservedEnvironmentVariable(_ name: String) -> Bool {
        name == tokenVariable || name == fileVariable || name.hasPrefix(reservedPrefix)
    }

    /// Removes `OSC7577_TOKEN` and all `TECOLOT_RESUME_*` entries from an
    /// `["NAME=value"]` environment array.
    public static func stripReservedVariables(from environment: [String]) -> [String] {
        environment.filter { entry in
            let name: Substring
            if let separator = entry.firstIndex(of: "=") {
                name = entry[..<separator]
            } else {
                name = entry[...]
            }
            return !isReservedEnvironmentVariable(String(name))
        }
    }

    /// True when the current process runs as root or with elevated privileges.
    public static func isRunningAsRootOrElevated() -> Bool {
        let uid = getuid()
        let euid = geteuid()
        return uid == 0 || euid == 0 || uid != euid
    }

    /// Current user identity `(uid, username)` from the OS password database.
    public static func currentUser() -> (uid: UInt32, username: String) {
        let uid = UInt32(getuid())
        if let info = try? RemoteUserInfo.current(), !info.name.isEmpty {
            return (uid, info.name)
        }
        return (uid, NSUserName())
    }

    /// True when `string` contains C0 (`U+0000...U+001F`), DEL (`U+007F`),
    /// or C1 (`U+0080...U+009F`) control characters.
    public static func containsForbiddenControlCharacter(_ string: String) -> Bool {
        string.unicodeScalars.contains { isForbiddenControlScalar($0) }
    }

    public static func isForbiddenControlScalar(_ scalar: UnicodeScalar) -> Bool {
        let v = scalar.value
        return v <= 0x1F || v == 0x7F || (v >= 0x80 && v <= 0x9F)
    }

    public static func stripForbiddenControlCharacters(_ string: String) -> String {
        String(String.UnicodeScalarView(string.unicodeScalars.filter { !isForbiddenControlScalar($0) }))
    }

    /// Writes a one-time `0600` handoff file inside `directory` (created `0700`)
    /// for bundled shell integration hooks.
    ///
    /// Line format (every element is guaranteed control-character-free):
    ///   line 1: `v1`
    ///   line 2: target `cwd` (empty line if no `cd` needed)
    ///   lines 3..N: one `argv` element per line
    public static func writeHandoffFile(
        argv: [String],
        cwd: String?,
        in directory: URL? = nil
    ) throws -> URL {
        guard !argv.isEmpty else {
            throw TransportError("empty resume argv", code: EINVAL)
        }
        for element in argv where containsForbiddenControlCharacter(element) {
            throw TransportError("control character in resume argv", code: EINVAL)
        }
        if let cwd, containsForbiddenControlCharacter(cwd) {
            throw TransportError("control character in resume cwd", code: EINVAL)
        }
        let targetDirectory = try directory ?? RuntimeDirectory.defaultURL()
        try DurableStateDirectory.makePrivateDirectory(targetDirectory)
        let target = targetDirectory.appendingPathComponent("resume-\(UUID().uuidString)")
        var lines = ["v1", cwd ?? ""]
        lines.append(contentsOf: argv)
        let payload = lines.joined(separator: "\n") + "\n"
        try DurableStateDirectory.writePrivate(Data(payload.utf8), to: target)
        return target
    }

    /// Deletes orphaned `resume-*` handoff files older than `maxAge` seconds.
    public static func pruneStaleHandoffFiles(
        in directory: URL? = nil,
        maxAge: TimeInterval = 60,
        now: Date = Date()
    ) {
        guard let targetDirectory = directory ?? (try? RuntimeDirectory.defaultURL()),
              let names = try? FileManager.default.contentsOfDirectory(atPath: targetDirectory.path) else {
            return
        }
        for name in names where name.hasPrefix("resume-") {
            let url = targetDirectory.appendingPathComponent(name)
            let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
            if let modified, now.timeIntervalSince(modified) > maxAge {
                unlink(url.path)
            }
        }
    }

    /// Positional-parameter launch for non-integrated or remote interactive shells.
    /// Never builds shell source text from any `argv` element.
    /// Uses `set -m` in POSIX shells so job control (Ctrl+Z) works under `bash -i -c`,
    /// and `command --` to bypass shell functions, aliases, and builtins.
    public static func fallbackInteractiveLaunch(
        shell: String,
        argv: [String]
    ) -> (executable: String, arguments: [String], argv0: String?) {
        let name = URL(fileURLWithPath: shell).lastPathComponent
        switch name {
        case "fish":
            return (
                executable: shell,
                arguments: ["-l", "-i", "-c", "command -- $argv; exec fish -l", "--"] + argv,
                argv0: nil
            )
        case "zsh", "bash", "ksh", "dash", "sh":
            let script = "set -m 2>/dev/null; command -- \"$@\"; exec \"$0\" -l"
            return (
                executable: shell,
                arguments: ["-l", "-i", "-c", script, shell] + argv,
                argv0: nil
            )
        default:
            let script = "set -m 2>/dev/null; command -- \"$@\"; exec \"$0\" -l"
            return (
                executable: "/bin/sh",
                arguments: ["-c", script, shell] + argv,
                argv0: nil
            )
        }
    }

    /// Starts a program that was the initial PTY process (`isInitialProcess == true`).
    /// Absolute paths run directly. Bare names use the login shell `exec` builtin
    /// with positional arguments (`exec "$@"` / `exec $argv`), which searches `PATH`
    /// and never runs shell functions or builtins.
    public static func initialProcessLaunch(
        shell: String,
        argv: [String]
    ) -> (executable: String, arguments: [String], argv0: String?) {
        guard let first = argv.first else {
            return (shell, [], nil)
        }
        if first.hasPrefix("/") {
            return (executable: first, arguments: Array(argv.dropFirst()), argv0: nil)
        }
        let name = URL(fileURLWithPath: shell).lastPathComponent
        if name == "fish" {
            return (
                executable: shell,
                arguments: ["-l", "-c", "exec $argv", "--"] + argv,
                argv0: nil
            )
        }
        let posixShell = ["zsh", "bash", "ksh", "dash", "sh"].contains(name) ? shell : "/bin/sh"
        return (
            executable: posixShell,
            arguments: ["-l", "-c", "exec \"$@\"", "_"] + argv,
            argv0: nil
        )
    }

    /// True when `TecolotShellIntegration` injects a one-shot resume hook for this shell.
    public static func supportsShellIntegrationHandoff(executable: String) -> Bool {
        let shell = URL(fileURLWithPath: executable).lastPathComponent
        switch shell {
        case "zsh", "fish", "elvish":
            return true
        case "bash":
            // Apple's /bin/bash does not load ENV for POSIX startup injection.
            return executable != "/bin/bash"
        default:
            return false
        }
    }
}
