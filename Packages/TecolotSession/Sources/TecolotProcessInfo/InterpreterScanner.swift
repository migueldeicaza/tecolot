//
// InterpreterScanner.swift
// TecolotProcessInfo
//
// Identifies interpreter processes and scans their leading arguments to find
// the executed script, Python `-m` module, or runner subcommand.
//

import TecolotWire

public enum InterpreterKind: String, Hashable, Sendable {
    case node
    case bun
    case deno
    case python
    case ruby
    case perl
    case php
}

public struct ArgumentScanResult: Equatable, Sendable {
    public var script: String?
    public var pythonModule: String?
    public var isRunnerSubcommand: Bool

    public init(script: String? = nil, pythonModule: String? = nil, isRunnerSubcommand: Bool = false) {
        self.script = script
        self.pythonModule = pythonModule
        self.isRunnerSubcommand = isRunnerSubcommand
    }
}

public enum InterpreterScanner {
    private static let maxScannedArgs = 8

    private static let nodeBunStopFlags: Set<String> = [
        "-", "-e", "-p", "-pe", "--eval", "--print",
    ]

    private static let denoStopFlags: Set<String> = [
        "-", "--eval",
    ]

    private static let pythonStopFlags: Set<String> = [
        "-", "-c",
    ]

    private static let rubyStopFlags: Set<String> = [
        "-", "-e",
    ]

    private static let perlStopFlags: Set<String> = [
        "-", "-e", "-E", "-p", "-pe", "-n", "-ne",
    ]

    private static let phpStopFlags: Set<String> = [
        "-", "-r", "-R", "-B", "-E", "-F",
    ]

    private static let pythonValuedFlags: Set<String> = ["-W", "-X", "-Q"]

    private static let nodeBunValuedFlags: Set<String> = [
        "-r", "--require", "--import", "--loader", "--experimental-loader",
        "--conditions", "-C", "--env-file", "--env-file-if-exists",
        "--max-old-space-size", "--inspect-port", "--title",
    ]

    private static let denoValuedFlags: Set<String> = [
        "-c", "--config", "--import-map", "--env-file", "--lock", "--ext",
    ]

    private static let rubyValuedFlags: Set<String> = [
        "-r", "-I", "-C", "-E", "-K",
    ]

    private static let perlValuedFlags: Set<String> = ["-I"]

    private static let phpValuedFlags: Set<String> = ["-c", "-d", "-z"]

    private static let bunBuiltinSubcommands: Set<String> = [
        "test", "install", "add", "remove", "build", "init", "upgrade", "pm", "repl",
    ]

    private static let jsScriptExtensions: Set<String> = [
        "js", "mjs", "cjs", "ts", "mts", "cts", "jsx", "tsx",
    ]

    /// Classifies a basename or path as an interpreter after removing trailing
    /// digits and dots and ignoring case (§5.3).
    public static func interpreterKind(forBasename raw: String) -> InterpreterKind? {
        var name = ProcArgsParser.normalizedCommandName(raw)
        while let last = name.last, last.isASCII && (last.isNumber || last == ".") {
            name.removeLast()
        }
        switch name {
        case "node", "nodejs":
            return .node
        case "bun":
            return .bun
        case "deno":
            return .deno
        case "python":
            return .python
        case "ruby":
            return .ruby
        case "perl":
            return .perl
        case "php":
            return .php
        default:
            return nil
        }
    }

    /// Detects the interpreter kind from `path`, `name`, or `argv0` (in order).
    public static func interpreterKind(path: String?, name: String, argv0: String?) -> InterpreterKind? {
        if let path, let kind = interpreterKind(forBasename: path) {
            return kind
        }
        if let kind = interpreterKind(forBasename: name) {
            return kind
        }
        if let argv0, let kind = interpreterKind(forBasename: argv0) {
            return kind
        }
        return nil
    }

    /// Scans at most 8 arguments after `argv0` for an interpreter script,
    /// Python `-m` module, or `deno task` / `bun run` / `bun x` runner subcommand (§5.4).
    public static func scanInterpreterArguments(
        interpreter: InterpreterKind,
        arguments: [String],
        cwd: () -> String? = { nil }
    ) -> ArgumentScanResult {
        guard arguments.count > 1 else {
            return ArgumentScanResult()
        }

        let scanLimit = min(arguments.count, 1 + maxScannedArgs)
        var index = 1

        // Step 1: Subcommand-based runtimes (deno, bun).
        switch interpreter {
        case .deno:
            while index < scanLimit, arguments[index].hasPrefix("-") {
                index += 1
            }
            guard index < scanLimit else {
                return ArgumentScanResult()
            }
            let subcommand = arguments[index]
            if subcommand == "run" {
                index += 1
            } else if subcommand == "task" {
                return ArgumentScanResult(isRunnerSubcommand: true)
            } else {
                return ArgumentScanResult()
            }

        case .bun:
            while index < scanLimit {
                let arg = arguments[index]
                if arg == "--" {
                    break
                }
                if nodeBunValuedFlags.contains(arg) {
                    index += 2
                    continue
                }
                if arg.hasPrefix("-") {
                    index += 1
                    continue
                }
                break
            }
            guard index < scanLimit else {
                return ArgumentScanResult()
            }
            let subcommand = arguments[index]
            if subcommand == "x" {
                return ArgumentScanResult(isRunnerSubcommand: true)
            }
            if subcommand == "run" {
                index += 1
                while index < scanLimit {
                    let arg = arguments[index]
                    if arg == "--" {
                        index += 1
                        break
                    }
                    if nodeBunValuedFlags.contains(arg) {
                        index += 2
                        continue
                    }
                    if arg.hasPrefix("-") {
                        index += 1
                        continue
                    }
                    break
                }
                guard index < arguments.count, index <= scanLimit else {
                    return ArgumentScanResult()
                }
                let target = arguments[index]
                if isBunScriptTarget(target) {
                    return ArgumentScanResult(script: resolveScriptPath(target, cwd: cwd()))
                }
                return ArgumentScanResult(isRunnerSubcommand: true)
            }
            if bunBuiltinSubcommands.contains(subcommand) {
                return ArgumentScanResult()
            }
            // Otherwise fall through to the standard scan (e.g. `bun script.ts`).

        case .node, .python, .ruby, .perl, .php:
            break
        }

        // Steps 2–7: Standard scan.
        while index < scanLimit {
            let arg = arguments[index]

            // Step 3 (checked before stop/other flags): Python `-m`.
            if interpreter == .python {
                if arg == "-m" {
                    if index + 1 < arguments.count {
                        let module = ProcessFacts.truncateUTF8(
                            arguments[index + 1],
                            maxBytes: ProcessFacts.maxShortStringBytes
                        )
                        return ArgumentScanResult(pythonModule: module.isEmpty ? nil : module)
                    }
                    return ArgumentScanResult()
                }
                if arg.hasPrefix("-m"), arg.count > 2 {
                    let raw = String(arg.dropFirst(2))
                    let module = ProcessFacts.truncateUTF8(raw, maxBytes: ProcessFacts.maxShortStringBytes)
                    return ArgumentScanResult(pythonModule: module.isEmpty ? nil : module)
                }
                if isBundledPythonModuleFlag(arg) {
                    if index + 1 < arguments.count {
                        let module = ProcessFacts.truncateUTF8(
                            arguments[index + 1],
                            maxBytes: ProcessFacts.maxShortStringBytes
                        )
                        return ArgumentScanResult(pythonModule: module.isEmpty ? nil : module)
                    }
                    return ArgumentScanResult()
                }
            }

            // Step 2: Stop flags (per-interpreter).
            if isStopFlag(arg, for: interpreter) {
                return ArgumentScanResult()
            }

            // Step 6: `--` makes the next argument the script.
            if arg == "--" {
                if index + 1 < arguments.count {
                    return ArgumentScanResult(script: resolveScriptPath(arguments[index + 1], cwd: cwd()))
                }
                return ArgumentScanResult()
            }

            // Step 4: Valued flags to skip (consume flag + next argument).
            if isValuedFlag(arg, for: interpreter) {
                index += 2
                continue
            }

            // Step 5: Other flags.
            if arg.hasPrefix("-") {
                index += 1
                continue
            }

            // Step 7: First positional argument is the script.
            return ArgumentScanResult(script: resolveScriptPath(arg, cwd: cwd()))
        }

        return ArgumentScanResult()
    }

    /// True for `cargo run` and `go run` (first non-flag argument is `"run"`).
    public static func isRunnerSubcommand(commandName: String, arguments: [String]) -> Bool {
        guard commandName == "cargo" || commandName == "go", arguments.count > 1 else {
            return false
        }
        let scanLimit = min(arguments.count, 1 + maxScannedArgs)
        var index = 1
        while index < scanLimit {
            let arg = arguments[index]
            if arg.hasPrefix("-") {
                index += 1
                continue
            }
            if commandName == "cargo", arg.hasPrefix("+") {
                index += 1
                continue
            }
            return arg == "run"
        }
        return false
    }

    /// Resolves a script argument against `cwd` if relative, and lexically normalises
    /// `.` and `..` without following symlinks (§5.4 step 8).
    /// When `cwd` is unavailable for a relative path, keeps the relative path as-is.
    public static func resolveScriptPath(_ script: String, cwd: String?) -> String {
        guard !script.isEmpty else {
            return script
        }
        if script.hasPrefix("/") {
            return normalizeLexicalPath(script)
        }
        if let cwd, !cwd.isEmpty, cwd.hasPrefix("/") {
            return normalizeLexicalPath(cwd + "/" + script)
        }
        return script
    }

    /// Lexically normalises `.` and `..` components of an absolute path without touching disk.
    public static func normalizeLexicalPath(_ path: String) -> String {
        guard path.hasPrefix("/") else {
            return path
        }
        var stack: [Substring] = []
        for component in path.split(separator: "/") {
            if component == "." || component.isEmpty {
                continue
            }
            if component == ".." {
                if !stack.isEmpty {
                    stack.removeLast()
                }
                continue
            }
            stack.append(component)
        }
        return "/" + stack.joined(separator: "/")
    }

    private static func isStopFlag(_ arg: String, for interpreter: InterpreterKind) -> Bool {
        switch interpreter {
        case .node, .bun:
            return nodeBunStopFlags.contains(arg)
                || arg.hasPrefix("--eval=")
                || arg.hasPrefix("--print=")
        case .deno:
            return denoStopFlags.contains(arg) || arg.hasPrefix("--eval=")
        case .python:
            return pythonStopFlags.contains(arg)
        case .ruby:
            return rubyStopFlags.contains(arg)
        case .perl:
            return perlStopFlags.contains(arg)
        case .php:
            return phpStopFlags.contains(arg)
        }
    }

    private static func isValuedFlag(_ arg: String, for interpreter: InterpreterKind) -> Bool {
        switch interpreter {
        case .python:
            return pythonValuedFlags.contains(arg)
        case .node, .bun:
            return nodeBunValuedFlags.contains(arg)
        case .deno:
            return denoValuedFlags.contains(arg)
        case .ruby:
            return rubyValuedFlags.contains(arg)
        case .perl:
            return perlValuedFlags.contains(arg)
        case .php:
            return phpValuedFlags.contains(arg)
        }
    }

    private static func isBundledPythonModuleFlag(_ arg: String) -> Bool {
        guard arg.hasPrefix("-"), !arg.hasPrefix("--"), arg.count >= 3, arg.last == "m" else {
            return false
        }
        return arg.dropFirst().dropLast().allSatisfy { $0.isASCII && $0.isLetter }
    }

    private static func isBunScriptTarget(_ target: String) -> Bool {
        if target.contains("/") {
            return true
        }
        guard let dot = target.lastIndex(of: "."), dot != target.startIndex else {
            return false
        }
        let ext = target[target.index(after: dot)...].lowercased()
        return jsScriptExtensions.contains(ext)
    }
}
