import Darwin
import Foundation
import Synchronization
import Testing
import TecolotProcessInfo
import TecolotWire

// MARK: - Synthetic KERN_PROCARGS2 builder

private func makeProcArgs2(
    argc: Int32,
    execPath: String?,
    nulPadding: Int = 1,
    args: [String],
    terminateLastArg: Bool = true
) -> [UInt8] {
    var bytes: [UInt8] = []
    var count = argc
    withUnsafeBytes(of: &count) { bytes.append(contentsOf: $0) }
    if let execPath {
        bytes.append(contentsOf: execPath.utf8)
        for _ in 0..<nulPadding {
            bytes.append(0)
        }
    }
    for (index, arg) in args.enumerated() {
        bytes.append(contentsOf: arg.utf8)
        if index < args.count - 1 || terminateLastArg {
            bytes.append(0)
        }
    }
    return bytes
}

// MARK: - Mock ProcessSystemAccess

private final class MockProcessSystem: ProcessSystemAccess, @unchecked Sendable {
    struct Entry: Sendable {
        var bsd: ProcessBSDInfo
        var path: String?
        var cwd: String?
        var execPath: String?
        var arguments: [String]?
        var children: [Int32] = []
    }

    struct State: Sendable {
        var foregroundGroups: [Int32: Int32] = [:]
        var groups: [Int32: [Int32]] = [:]
        var processes: [Int32: Entry] = [:]
        var nowMicroseconds: UInt64 = 1_000_000_000
        var procArgsCalls: [Int32: Int] = [:]
    }

    let state = Mutex(State())

    func setProcess(
        pid: Int32,
        ppid: Int32,
        pgid: Int32,
        startTime: UInt64 = 1_000_000_000,
        didExec: Bool = true,
        name: String,
        path: String? = nil,
        cwd: String? = nil,
        execPath: String? = nil,
        arguments: [String]? = nil,
        children: [Int32] = []
    ) {
        state.withLock { s in
            s.processes[pid] = Entry(
                bsd: ProcessBSDInfo(
                    pid: pid,
                    ppid: ppid,
                    pgid: pgid,
                    startTime: startTime,
                    didExec: didExec,
                    name: name
                ),
                path: path,
                cwd: cwd,
                execPath: execPath ?? path,
                arguments: arguments,
                children: children
            )
        }
    }

    func setForeground(descriptor: Int32, group: Int32, members: [Int32]) {
        state.withLock { s in
            s.foregroundGroups[descriptor] = group
            s.groups[group] = members
        }
    }

    func clearForeground(descriptor: Int32) {
        state.withLock { s in
            _ = s.foregroundGroups.removeValue(forKey: descriptor)
        }
    }

    func setNow(_ microseconds: UInt64) {
        state.withLock { $0.nowMicroseconds = microseconds }
    }

    func procArgsCallCount(for pid: Int32) -> Int {
        state.withLock { $0.procArgsCalls[pid] ?? 0 }
    }

    func foregroundProcessGroup(for fileDescriptor: Int32) -> Int32? {
        state.withLock { $0.foregroundGroups[fileDescriptor] }
    }

    func processIDs(inGroup processGroup: Int32) -> [Int32] {
        state.withLock { $0.groups[processGroup] ?? [] }
    }

    func childProcessIDs(of pid: Int32) -> [Int32] {
        state.withLock { s in
            if let explicit = s.processes[pid]?.children, !explicit.isEmpty {
                return explicit
            }
            return s.processes.values.filter { $0.bsd.ppid == pid }.map(\.bsd.pid).sorted()
        }
    }

    func bsdInfo(of pid: Int32) -> ProcessBSDInfo? {
        state.withLock { $0.processes[pid]?.bsd }
    }

    func executablePath(of pid: Int32) -> String? {
        state.withLock { $0.processes[pid]?.path }
    }

    func workingDirectory(of pid: Int32) -> String? {
        state.withLock { $0.processes[pid]?.cwd }
    }

    func processArguments(
        of pid: Int32,
        maxArguments: Int?,
        allowPartial: Bool,
        scratch: inout [UInt8]
    ) -> (execPath: String?, arguments: [String])? {
        state.withLock { s in
            s.procArgsCalls[pid, default: 0] += 1
            guard let entry = s.processes[pid], let arguments = entry.arguments else {
                return nil
            }
            let sliced = maxArguments.map { Array(arguments.prefix($0)) } ?? arguments
            return (entry.execPath, sliced)
        }
    }

    func nowMicroseconds() -> UInt64 {
        state.withLock { $0.nowMicroseconds }
    }
}

// MARK: - ProcArgsParser tests

struct ProcArgsParserTests {
    @Test func handlesEmptyZeroNegativeAndTruncatedBuffers() {
        #expect(ProcArgsParser.parseProcArgs2([][...], maxArguments: 10, allowPartial: true) == nil)
        #expect(ProcArgsParser.parseProcArgs2([1, 2, 3][...], maxArguments: 10, allowPartial: true) == nil)

        // Negative argc rejected in both modes.
        let negative = makeProcArgs2(argc: -1, execPath: "/bin/zsh", args: ["zsh"])
        #expect(ProcArgsParser.parseProcArgs2(negative[...], maxArguments: 10, allowPartial: true) == nil)
        #expect(ProcArgsParser.parseProcArgs2(negative[...], maxArguments: nil, allowPartial: false) == nil)

        // argc == 0: fails closed in strict mode, keeps execPath in partial mode.
        let zero = makeProcArgs2(argc: 0, execPath: "/bin/zsh", args: [])
        #expect(ProcArgsParser.parseProcArgs2(zero[...], maxArguments: nil, allowPartial: false) == nil)
        let partialZero = ProcArgsParser.parseProcArgs2(zero[...], maxArguments: 10, allowPartial: true)
        #expect(partialZero?.execPath == "/bin/zsh")
        #expect(partialZero?.arguments.isEmpty == true)

        // Truncated buffer (claims argc == 3, only 1 arg present).
        let truncated = makeProcArgs2(argc: 3, execPath: "/usr/bin/node", args: ["node"])
        #expect(ProcArgsParser.parseProcArgs2(truncated[...], maxArguments: nil, allowPartial: false) == nil)
        let partialTruncated = ProcArgsParser.parseProcArgs2(truncated[...], maxArguments: 10, allowPartial: true)
        #expect(partialTruncated?.execPath == "/usr/bin/node")
        #expect(partialTruncated?.arguments == ["node"])
    }

    @Test func handlesSetproctitleWithoutTrailingNulAndInvalidUTF8() {
        let rewritten = makeProcArgs2(
            argc: 2,
            execPath: "/opt/homebrew/bin/node",
            nulPadding: 1,
            args: ["claude"],
            terminateLastArg: false
        )
        #expect(ProcArgsParser.parseProcArgs2(rewritten[...], maxArguments: nil, allowPartial: false) == nil)
        let partial = ProcArgsParser.parseProcArgs2(rewritten[...], maxArguments: 10, allowPartial: true)
        #expect(partial?.execPath == "/opt/homebrew/bin/node")
        #expect(partial?.arguments == ["claude"])

        // Invalid UTF-8 bytes are decoded lossily without dropping the read.
        var badUTF8: [UInt8] = []
        var argc: Int32 = 2
        withUnsafeBytes(of: &argc) { badUTF8.append(contentsOf: $0) }
        badUTF8.append(contentsOf: "/usr/bin/node".utf8)
        badUTF8.append(0)
        badUTF8.append(contentsOf: [0x6E, 0x6F, 0x64, 0x65, 0x00]) // "node\0"
        badUTF8.append(contentsOf: [0xFF, 0xFE, 0x2F, 0x61, 0x70, 0x70, 0x2E, 0x6A, 0x73, 0x00])
        let decoded = ProcArgsParser.parseProcArgs2(badUTF8[...], maxArguments: 10, allowPartial: true)
        #expect(decoded?.arguments.count == 2)
        #expect(decoded?.arguments[0] == "node")
        #expect(decoded?.arguments[1].hasSuffix("/app.js") == true)
    }

    @Test func strictModeSeesArgumentsPastIndexNine() {
        let args = ["bash", "-i", "-l", "-o", "vi", "-o", "emacs", "-o", "allexport", "-o", "noglob", "script.sh"]
        let raw = makeProcArgs2(argc: Int32(args.count), execPath: "/bin/bash", nulPadding: 4, args: args)
        let strict = ProcArgsParser.parseProcArgs2(raw[...], maxArguments: nil, allowPartial: false)
        #expect(strict?.arguments.count == args.count)
        #expect(ProcArgsParser.isInteractiveShell(arguments: strict!.arguments) == false)

        let bounded = ProcArgsParser.parseProcArgs2(raw[...], maxArguments: 10, allowPartial: true)
        #expect(bounded?.arguments.count == 10)
    }

    @Test func commandShellDetection() {
        #expect(ProcArgsParser.isCommandShell(commandName: "sh", arguments: ["sh", "-c", "vite"]))
        #expect(ProcArgsParser.isCommandShell(commandName: "bash", arguments: ["bash", "-lc", "npm start"]))
        #expect(ProcArgsParser.isCommandShell(commandName: "zsh", arguments: ["zsh", "--command=echo hi"]))
        #expect(!ProcArgsParser.isCommandShell(commandName: "zsh", arguments: ["-zsh"]))
        #expect(!ProcArgsParser.isCommandShell(commandName: "bash", arguments: ["bash", "build.sh"]))
        #expect(!ProcArgsParser.isCommandShell(commandName: "vim", arguments: ["vim", "-c", "wq"]))
    }
}

// MARK: - InterpreterScanner tests

struct InterpreterScannerTests {
    @Test func detectsInterpretersWithVersionsAndCase() {
        #expect(InterpreterScanner.interpreterKind(forBasename: "/opt/bin/python3.12") == .python)
        #expect(InterpreterScanner.interpreterKind(forBasename: "/usr/bin/Python") == .python)
        #expect(InterpreterScanner.interpreterKind(forBasename: "/opt/bin/node22") == .node)
        #expect(InterpreterScanner.interpreterKind(forBasename: "nodejs") == .node)
        #expect(InterpreterScanner.interpreterKind(forBasename: "bun") == .bun)
        #expect(InterpreterScanner.interpreterKind(forBasename: "deno") == .deno)
        #expect(InterpreterScanner.interpreterKind(forBasename: "perl5.34") == .perl)
        #expect(InterpreterScanner.interpreterKind(forBasename: "php8.4") == .php)
        #expect(InterpreterScanner.interpreterKind(forBasename: "ruby3.3") == .ruby)
        #expect(InterpreterScanner.interpreterKind(forBasename: "vim") == nil)
    }

    @Test func scansNodePythonDenoAndBunArguments() {
        // Stop flags
        #expect(InterpreterScanner.scanInterpreterArguments(
            interpreter: .node,
            arguments: ["node", "--eval=console.log(1)", "app.js"]
        ).script == nil)
        #expect(InterpreterScanner.scanInterpreterArguments(
            interpreter: .node,
            arguments: ["node", "--print=1+1"]
        ).script == nil)
        #expect(InterpreterScanner.scanInterpreterArguments(
            interpreter: .python,
            arguments: ["python3", "-c", "print(1)"]
        ).script == nil)

        // Valued flags
        #expect(InterpreterScanner.scanInterpreterArguments(
            interpreter: .node,
            arguments: ["node", "--max-old-space-size", "4096", "app.js"],
            cwd: { "/work" }
        ).script == "/work/app.js")
        #expect(InterpreterScanner.scanInterpreterArguments(
            interpreter: .python,
            arguments: ["python3", "-W", "ignore", "app.py"],
            cwd: { "/work" }
        ).script == "/work/app.py")

        // Python `-m` forms vs `php -m`
        #expect(InterpreterScanner.scanInterpreterArguments(
            interpreter: .python,
            arguments: ["python3", "-m", "aider"]
        ).pythonModule == "aider")
        #expect(InterpreterScanner.scanInterpreterArguments(
            interpreter: .python,
            arguments: ["python3", "-maider"]
        ).pythonModule == "aider")
        #expect(InterpreterScanner.scanInterpreterArguments(
            interpreter: .python,
            arguments: ["python3", "-um", "aider.main"]
        ).pythonModule == "aider.main")
        let phpM = InterpreterScanner.scanInterpreterArguments(
            interpreter: .php,
            arguments: ["php", "-m"]
        )
        #expect(phpM.pythonModule == nil && phpM.script == nil)

        // Deno subcommands
        #expect(InterpreterScanner.scanInterpreterArguments(
            interpreter: .deno,
            arguments: ["deno", "run", "--allow-net", "server.ts"],
            cwd: { "/srv" }
        ).script == "/srv/server.ts")
        #expect(InterpreterScanner.scanInterpreterArguments(
            interpreter: .deno,
            arguments: ["deno", "test", "foo_test.ts"]
        ) == ArgumentScanResult())
        #expect(InterpreterScanner.scanInterpreterArguments(
            interpreter: .deno,
            arguments: ["deno", "task", "dev"]
        ) == ArgumentScanResult(isRunnerSubcommand: true))

        // Bun subcommands
        #expect(InterpreterScanner.scanInterpreterArguments(
            interpreter: .bun,
            arguments: ["bun", "run", "dev"]
        ) == ArgumentScanResult(isRunnerSubcommand: true))
        #expect(InterpreterScanner.scanInterpreterArguments(
            interpreter: .bun,
            arguments: ["bun", "run", "app.ts"],
            cwd: { "/app" }
        ).script == "/app/app.ts")
        #expect(InterpreterScanner.scanInterpreterArguments(
            interpreter: .bun,
            arguments: ["bun", "test"]
        ) == ArgumentScanResult())
        #expect(InterpreterScanner.scanInterpreterArguments(
            interpreter: .bun,
            arguments: ["bun", "x", "vite"]
        ) == ArgumentScanResult(isRunnerSubcommand: true))
        #expect(InterpreterScanner.scanInterpreterArguments(
            interpreter: .bun,
            arguments: ["bun", "script.ts"],
            cwd: { "/app" }
        ).script == "/app/script.ts")

        // Relative script lexical normalisation and missing-cwd fallback
        #expect(InterpreterScanner.scanInterpreterArguments(
            interpreter: .node,
            arguments: ["node", "../shared/./dist/index.js"],
            cwd: { "/Users/a/proj/sub" }
        ).script == "/Users/a/proj/shared/dist/index.js")
        #expect(InterpreterScanner.scanInterpreterArguments(
            interpreter: .node,
            arguments: ["node", "copilot/npm-loader.js"],
            cwd: { nil }
        ).script == "copilot/npm-loader.js")

        // Per-interpreter stop & valued flags (review #3).
        #expect(InterpreterScanner.scanInterpreterArguments(
            interpreter: .node,
            arguments: ["node", "-r", "dotenv/config", "/opt/lib/node_modules/@google/gemini-cli/dist/index.js"]
        ).script == "/opt/lib/node_modules/@google/gemini-cli/dist/index.js")
        #expect(InterpreterScanner.scanInterpreterArguments(
            interpreter: .node,
            arguments: ["node", "--require", "dotenv/config", "/opt/lib/node_modules/@google/gemini-cli/dist/index.js"]
        ).script == "/opt/lib/node_modules/@google/gemini-cli/dist/index.js")
        #expect(InterpreterScanner.scanInterpreterArguments(
            interpreter: .node,
            arguments: ["node", "--require=dotenv/config", "/opt/lib/node_modules/@google/gemini-cli/dist/index.js"]
        ).script == "/opt/lib/node_modules/@google/gemini-cli/dist/index.js")
        #expect(InterpreterScanner.scanInterpreterArguments(
            interpreter: .python,
            arguments: ["python3", "-E", "-m", "aider"]
        ).pythonModule == "aider")
        #expect(InterpreterScanner.scanInterpreterArguments(
            interpreter: .python,
            arguments: ["python3", "-E", "app.py"],
            cwd: { "/work" }
        ).script == "/work/app.py")
        #expect(InterpreterScanner.scanInterpreterArguments(
            interpreter: .php,
            arguments: ["php", "-r", "echo 1;"]
        ).script == nil)
        #expect(InterpreterScanner.scanInterpreterArguments(
            interpreter: .perl,
            arguments: ["perl", "-E", "say 1"]
        ).script == nil)
        #expect(InterpreterScanner.scanInterpreterArguments(
            interpreter: .deno,
            arguments: ["deno", "run", "-c", "deno.json", "main.ts"],
            cwd: { "/srv" }
        ).script == "/srv/main.ts")

        // Cargo / Go runners
        #expect(InterpreterScanner.isRunnerSubcommand(commandName: "cargo", arguments: ["cargo", "run", "--release"]))
        #expect(!InterpreterScanner.isRunnerSubcommand(commandName: "cargo", arguments: ["cargo", "build"]))
        #expect(InterpreterScanner.isRunnerSubcommand(commandName: "go", arguments: ["go", "run", "."]))
        #expect(!InterpreterScanner.isRunnerSubcommand(commandName: "go", arguments: ["go", "test", "./..."]))
    }
}

// MARK: - ForegroundJobSelector tests

struct ForegroundJobSelectorTests {
    @Test func pagerRetainsCommandWhenLeaderExitsAndClearsOnChanges() {
        let system = MockProcessSystem()
        system.setProcess(pid: 100, ppid: 50, pgid: 100, startTime: 10, name: "git", path: "/usr/bin/git")
        system.setProcess(pid: 101, ppid: 50, pgid: 100, startTime: 11, name: "less", path: "/usr/bin/less")
        system.setForeground(descriptor: 4, group: 100, members: [100, 101])

        var selector = ForegroundJobSelector(system: system)
        let first = selector.select(descriptor: 4, shellPID: 50)
        #expect(first?.candidates.map(\.name) == ["git", "less"])

        // Leader exits; less remains in same group with same (pid, startTime).
        system.setForeground(descriptor: 4, group: 100, members: [101])
        let second = selector.select(descriptor: 4, shellPID: 50)
        #expect(second?.candidates.map(\.name) == ["git", "less"])

        // Reused PID (different startTime) clears remembered command.
        system.setProcess(pid: 101, ppid: 50, pgid: 100, startTime: 99, name: "less", path: "/usr/bin/less")
        let third = selector.select(descriptor: 4, shellPID: 50)
        #expect(third?.candidates.map(\.name) == ["less"])

        // New group or new descriptor clears remembered command.
        system.setProcess(pid: 101, ppid: 50, pgid: 100, startTime: 11, name: "less", path: "/usr/bin/less")
        system.setForeground(descriptor: 4, group: 100, members: [100, 101])
        _ = selector.select(descriptor: 4, shellPID: 50)
        system.setProcess(pid: 101, ppid: 50, pgid: 200, startTime: 11, name: "less", path: "/usr/bin/less")
        system.setForeground(descriptor: 4, group: 200, members: [101])
        #expect(selector.select(descriptor: 4, shellPID: 50)?.candidates.map(\.name) == ["less"])
    }

    @Test func execveCacheInvalidationAndSettledInterpreterCutoff() {
        let system = MockProcessSystem()
        let t0: UInt64 = 1_000_000_000
        system.setNow(t0 + 1_000_000) // 1 s old
        // Start with an interpreter that has not yet revealed a script.
        system.setProcess(
            pid: 200, ppid: 50, pgid: 200, startTime: t0, didExec: true,
            name: "node", path: "/opt/bin/node", arguments: ["node"]
        )
        system.setForeground(descriptor: 4, group: 200, members: [200])

        var selector = ForegroundJobSelector(system: system)
        _ = selector.select(descriptor: 4, shellPID: 50)
        #expect(system.procArgsCallCount(for: 200) == 1)

        // Still < 10 s and unsettled: re-reads KERN_PROCARGS2.
        system.setNow(t0 + 2_000_000)
        _ = selector.select(descriptor: 4, shellPID: 50)
        #expect(system.procArgsCallCount(for: 200) == 2)

        // Past 10 s: settled, skips KERN_PROCARGS2.
        system.setNow(t0 + 11_000_000)
        _ = selector.select(descriptor: 4, shellPID: 50)
        #expect(system.procArgsCallCount(for: 200) == 2)

        // Script appears on a fresh interpreter, then process.title overwrites argv[1..]:
        // once matched it settles and skips KERN_PROCARGS2; before settling, script is preserved.
        system.setProcess(
            pid: 201, ppid: 50, pgid: 201, startTime: t0 + 10_000_000, didExec: true,
            name: "node", path: "/opt/bin/node",
            arguments: ["node", "/opt/gemini-cli/dist/index.js"]
        )
        system.setForeground(descriptor: 4, group: 201, members: [201])
        let matched = selector.select(descriptor: 4, shellPID: 50)
        #expect(matched?.candidates.first?.script == "/opt/gemini-cli/dist/index.js")
        #expect(system.procArgsCallCount(for: 201) == 1)
        // Next probe sees script != nil -> settled -> skips KERN_PROCARGS2.
        _ = selector.select(descriptor: 4, shellPID: 50)
        #expect(system.procArgsCallCount(for: 201) == 1)

        // `execve()` flips `didExec` or `path` on same (pid, startTime) -> cache invalidated!
        system.setProcess(
            pid: 201, ppid: 50, pgid: 201, startTime: t0 + 10_000_000, didExec: true,
            name: "vim", path: "/usr/bin/vim", arguments: ["vim", "file.txt"]
        )
        let afterExec = selector.select(descriptor: 4, shellPID: 50)
        #expect(afterExec?.candidates.first?.name == "vim")
        #expect(system.procArgsCallCount(for: 201) == 2)
        // Non-interpreter cache hit skips KERN_PROCARGS2.
        _ = selector.select(descriptor: 4, shellPID: 50)
        #expect(system.procArgsCallCount(for: 201) == 2)
    }

    @Test func deepWrapperChainWithCrossSessionSudoAndEpermChild() {
        let system = MockProcessSystem()
        // caffeinate -> sudo -> sudo monitor (new session) -> sh -c -> env -> vim (EPERM argv)
        system.setProcess(pid: 100, ppid: 50, pgid: 100, startTime: 1, name: "caffeinate", path: "/usr/bin/caffeinate", arguments: ["caffeinate", "-i", "sudo", "vim"])
        system.setProcess(pid: 101, ppid: 100, pgid: 100, startTime: 2, name: "sudo", path: "/usr/bin/sudo", arguments: ["sudo", "vim"], children: [200])
        system.setProcess(pid: 200, ppid: 101, pgid: 200, startTime: 3, name: "sudo", path: "/usr/bin/sudo", arguments: nil, children: [201])
        system.setProcess(pid: 201, ppid: 200, pgid: 201, startTime: 4, name: "sh", path: "/bin/sh", arguments: ["sh", "-c", "env vim"], children: [202])
        system.setProcess(pid: 202, ppid: 201, pgid: 201, startTime: 5, name: "env", path: "/usr/bin/env", arguments: ["env", "vim"], children: [203])
        // Root child of sudo: KERN_PROCARGS2 fails (arguments == nil), matched via path/name.
        system.setProcess(pid: 203, ppid: 202, pgid: 201, startTime: 6, name: "vim", path: "/usr/bin/vim", arguments: nil)

        system.setForeground(descriptor: 4, group: 100, members: [100, 101])
        var selector = ForegroundJobSelector(system: system)
        let selection = selector.select(descriptor: 4, shellPID: 50)
        #expect(selection?.candidates.count == 1)
        #expect(selection?.candidates.first?.pid == 203)
        #expect(selection?.candidates.first?.path == "/usr/bin/vim")
        #expect(selection?.candidates.first?.argv0 == nil)
    }

    @Test func gitLogStaysGitWhileGitCommitDescendsToVim() {
        let system = MockProcessSystem()
        // git log spawns less (pager): must NOT descend into pager.
        system.setProcess(pid: 100, ppid: 50, pgid: 100, startTime: 1, name: "git", path: "/usr/bin/git", arguments: ["git", "log"])
        system.setProcess(pid: 101, ppid: 100, pgid: 100, startTime: 2, name: "less", path: "/usr/bin/less", arguments: ["less"])
        system.setForeground(descriptor: 4, group: 100, members: [100, 101])

        var selector = ForegroundJobSelector(system: system)
        #expect(selector.select(descriptor: 4, shellPID: 50)?.candidates.map(\.name) == ["git"])

        // git commit spawns vim (editor): descends to vim.
        system.setProcess(pid: 102, ppid: 100, pgid: 100, startTime: 3, name: "vim", path: "/usr/bin/vim", arguments: ["vim", ".git/COMMIT_EDITMSG"])
        system.setForeground(descriptor: 4, group: 100, members: [100, 102])
        #expect(selector.select(descriptor: 4, shellPID: 50)?.candidates.map(\.name) == ["vim"])

        // git commit via sh -c 'emacs-30.2 ...' descends to emacs-30.2.
        system.setProcess(pid: 103, ppid: 100, pgid: 100, startTime: 4, name: "sh", path: "/bin/sh", arguments: ["sh", "-c", "emacs-30.2 .git/COMMIT_EDITMSG"])
        system.setProcess(pid: 104, ppid: 103, pgid: 100, startTime: 5, name: "emacs-30.2", path: "/opt/homebrew/bin/emacs-30.2", arguments: ["emacs-30.2"])
        system.setForeground(descriptor: 4, group: 100, members: [100, 103, 104])
        #expect(selector.select(descriptor: 4, shellPID: 50)?.candidates.map(\.name) == ["emacs-30.2"])

        // Network git commands keep Git (review #4): git clone -> git-remote-https, git push -> ssh.
        system.setProcess(pid: 105, ppid: 100, pgid: 100, startTime: 6, name: "git-remote-https", path: "/usr/libexec/git-core/git-remote-https", arguments: ["git-remote-https"])
        system.setForeground(descriptor: 4, group: 100, members: [100, 105])
        #expect(selector.select(descriptor: 4, shellPID: 50)?.candidates.map(\.name) == ["git"])

        system.setProcess(pid: 106, ppid: 100, pgid: 100, startTime: 7, name: "ssh", path: "/usr/bin/ssh", arguments: ["ssh", "git@github.com"])
        system.setForeground(descriptor: 4, group: 100, members: [100, 106])
        #expect(selector.select(descriptor: 4, shellPID: 50)?.candidates.map(\.name) == ["git"])

        // Even git push -> sh -c -> ssh stays Git.
        system.setProcess(pid: 107, ppid: 100, pgid: 100, startTime: 8, name: "sh", path: "/bin/sh", arguments: ["sh", "-c", "ssh -i key git@github.com"])
        system.setProcess(pid: 108, ppid: 107, pgid: 100, startTime: 9, name: "ssh", path: "/usr/bin/ssh", arguments: ["ssh", "-i", "key", "git@github.com"])
        system.setForeground(descriptor: 4, group: 100, members: [100, 107, 108])
        #expect(selector.select(descriptor: 4, shellPID: 50)?.candidates.map(\.name) == ["git"])
    }

    @Test func scriptShellAndSubshellDescendWhileInteractiveShellStays() {
        let system = MockProcessSystem()
        // `./dev.sh` (non-interactive bash script) running `node server.js` (review #5).
        system.setProcess(pid: 100, ppid: 50, pgid: 100, startTime: 1, didExec: true, name: "bash", path: "/bin/bash", arguments: ["bash", "./dev.sh"])
        system.setProcess(pid: 101, ppid: 100, pgid: 100, startTime: 2, didExec: true, name: "node", path: "/opt/bin/node", arguments: ["node", "server.js"])
        system.setForeground(descriptor: 4, group: 100, members: [100, 101])

        var selector = ForegroundJobSelector(system: system)
        #expect(selector.select(descriptor: 4, shellPID: 50)?.candidates.map(\.name) == ["node"])

        // `(cd repo && claude)` (forked subshell with `didExec == false`) running `claude`.
        system.setProcess(pid: 200, ppid: 50, pgid: 200, startTime: 10, didExec: false, name: "zsh", path: "/bin/zsh", arguments: ["-zsh"])
        system.setProcess(pid: 201, ppid: 200, pgid: 200, startTime: 11, didExec: true, name: "claude", path: "/opt/bin/claude", arguments: ["claude"])
        system.setForeground(descriptor: 4, group: 200, members: [200, 201])
        #expect(selector.select(descriptor: 4, shellPID: 50)?.candidates.map(\.name) == ["claude"])

        // Pane's own shell (`pid == shellPID`) is never skipped even if it somehow shares a group.
        system.setProcess(pid: 50, ppid: 1, pgid: 50, startTime: 0, didExec: true, name: "zsh", path: "/bin/zsh", arguments: ["-zsh"])
        system.setProcess(pid: 51, ppid: 50, pgid: 50, startTime: 12, didExec: true, name: "sleep", path: "/bin/sleep", arguments: ["sleep", "30"])
        system.setForeground(descriptor: 4, group: 50, members: [50, 51])
        #expect(selector.select(descriptor: 4, shellPID: 50)?.candidates.map(\.name) == ["zsh"])

        // Nested interactive shell (`didExec == true && isInteractiveShell == true`) is not skipped.
        system.setProcess(pid: 300, ppid: 50, pgid: 300, startTime: 20, didExec: true, name: "zsh", path: "/bin/zsh", arguments: ["zsh"])
        system.setProcess(pid: 301, ppid: 300, pgid: 300, startTime: 21, didExec: true, name: "sleep", path: "/bin/sleep", arguments: ["sleep", "30"])
        system.setForeground(descriptor: 4, group: 300, members: [300, 301])
        #expect(selector.select(descriptor: 4, shellPID: 50)?.candidates.map(\.name) == ["zsh"])
    }

    @Test func cargoBuildStaysCargoWhileCargoRunDescends() {
        let system = MockProcessSystem()
        system.setProcess(pid: 100, ppid: 50, pgid: 100, startTime: 1, name: "cargo", path: "/opt/bin/cargo", arguments: ["cargo", "build"])
        system.setProcess(pid: 101, ppid: 100, pgid: 100, startTime: 2, name: "rustc", path: "/opt/bin/rustc", arguments: ["rustc"])
        system.setForeground(descriptor: 4, group: 100, members: [100, 101])

        var selector = ForegroundJobSelector(system: system)
        #expect(selector.select(descriptor: 4, shellPID: 50)?.candidates.map(\.name) == ["cargo"])

        // cargo run descends to target binary.
        system.setProcess(pid: 200, ppid: 50, pgid: 200, startTime: 10, name: "cargo", path: "/opt/bin/cargo", arguments: ["cargo", "run"])
        system.setProcess(pid: 201, ppid: 200, pgid: 200, startTime: 11, name: "myserver", path: "/work/target/debug/myserver", arguments: ["myserver"])
        system.setForeground(descriptor: 4, group: 200, members: [200, 201])
        #expect(selector.select(descriptor: 4, shellPID: 50)?.candidates.map(\.name) == ["myserver"])
    }

    @Test func npmRunAndBunRunDescendThroughCommandShellToDevServer() {
        let system = MockProcessSystem()
        system.setProcess(
            pid: 100, ppid: 50, pgid: 100, startTime: 1, name: "node",
            path: "/opt/bin/node", arguments: ["node", "/opt/lib/node_modules/npm/bin/npm-cli.js", "run", "dev"]
        )
        system.setProcess(
            pid: 101, ppid: 100, pgid: 100, startTime: 2, name: "sh",
            path: "/bin/sh", arguments: ["sh", "-c", "vite"]
        )
        system.setProcess(
            pid: 102, ppid: 101, pgid: 100, startTime: 3, name: "node",
            path: "/opt/bin/node", arguments: ["node", "/proj/node_modules/.bin/vite"]
        )
        system.setForeground(descriptor: 4, group: 100, members: [100, 101, 102])

        var selector = ForegroundJobSelector(system: system)
        let selection = selector.select(descriptor: 4, shellPID: 50)
        #expect(selection?.candidates.first?.pid == 102)
        #expect(selection?.candidates.first?.script == "/proj/node_modules/.bin/vite")

        // bun run dev -> sh -c -> target
        system.setProcess(
            pid: 200, ppid: 50, pgid: 200, startTime: 10, name: "bun",
            path: "/opt/bin/bun", arguments: ["bun", "run", "dev"]
        )
        system.setProcess(
            pid: 201, ppid: 200, pgid: 200, startTime: 11, name: "sh",
            path: "/bin/sh", arguments: ["sh", "-c", "next dev"]
        )
        system.setProcess(
            pid: 202, ppid: 201, pgid: 200, startTime: 12, name: "node",
            path: "/opt/bin/node", arguments: ["node", "/proj/node_modules/.bin/next", "dev"]
        )
        system.setForeground(descriptor: 4, group: 200, members: [200, 201, 202])
        #expect(selector.select(descriptor: 4, shellPID: 50)?.candidates.first?.pid == 202)
    }

    @Test func helperSubprocessDoesNotStealIconWhilePipelineSiblingWins() {
        let system = MockProcessSystem()
        // Unmatched or Claude leader spawning `git` and `rg` in its own group.
        system.setProcess(pid: 100, ppid: 50, pgid: 100, startTime: 1, name: "myagent", path: "/opt/bin/myagent")
        system.setProcess(pid: 101, ppid: 100, pgid: 100, startTime: 2, name: "git", path: "/usr/bin/git")
        system.setProcess(pid: 102, ppid: 100, pgid: 100, startTime: 3, name: "rg", path: "/opt/bin/rg")
        system.setForeground(descriptor: 4, group: 100, members: [100, 101, 102])

        var selector = ForegroundJobSelector(system: system)
        #expect(selector.select(descriptor: 4, shellPID: 50)?.candidates.map(\.name) == ["myagent"])

        // Pipeline: `cat file | vim` — both forked by shell (ppid 50), so both are root members.
        system.setProcess(pid: 200, ppid: 50, pgid: 200, startTime: 10, name: "cat", path: "/bin/cat")
        system.setProcess(pid: 201, ppid: 50, pgid: 200, startTime: 11, name: "vim", path: "/usr/bin/vim")
        system.setForeground(descriptor: 4, group: 200, members: [200, 201])
        #expect(selector.select(descriptor: 4, shellPID: 50)?.candidates.map(\.name) == ["cat", "vim"])
    }

    @Test func darwinSystemAccessReadsCurrentProcess() {
        let system = DarwinProcessSystemAccess()
        let pid = getpid()
        let info = system.bsdInfo(of: pid)
        #expect(info != nil)
        #expect(info?.pid == pid)
        #expect((info?.startTime ?? 0) > 0)
        #expect(info?.didExec == true)
        #expect(!(info?.name.isEmpty ?? true))
        #expect(system.executablePath(of: pid) != nil)
        #expect(system.workingDirectory(of: pid) != nil)
    }
}

// MARK: - ProgramMatcher tests

struct ProgramMatcherTests {
    private static let testRules: [ProgramCatalogRule] = [
        ProgramCatalogRule(id: "claude", displayName: "Claude Code", commands: ["claude-code", ".local/share/claude/versions/#semver"]),
        ProgramCatalogRule(id: "codex", displayName: "Codex"),
        ProgramCatalogRule(id: "gemini", displayName: "Gemini", commands: ["gemini-cli/dist/index"]),
        ProgramCatalogRule(id: "copilot", displayName: "Copilot", commands: ["copilot/npm-loader"]),
        ProgramCatalogRule(id: "aider", displayName: "Aider"),
        ProgramCatalogRule(id: "node", displayName: "Node.js", commands: ["nodejs"], isInterpreter: true),
        ProgramCatalogRule(id: "python", displayName: "Python", commands: ["python3", "ipython", "ipython3"], isInterpreter: true),
        ProgramCatalogRule(id: "emacs", displayName: "Emacs", commands: ["emacsclient"]),
        ProgramCatalogRule(id: "nvim", displayName: "Neovim", commands: ["neovim"]),
        ProgramCatalogRule(id: "vim", displayName: "Vim", commands: ["vi", "view", "vimdiff"]),
        ProgramCatalogRule(id: "git", displayName: "Git"),
        ProgramCatalogRule(id: "kubectl", displayName: "Kubernetes", commands: ["kube"]),
        ProgramCatalogRule(id: "less", displayName: "less", isPager: true),
        ProgramCatalogRule(id: "more", displayName: "more", isPager: true),
        ProgramCatalogRule(id: "bat", displayName: "bat", isPager: true),
        ProgramCatalogRule(id: "delta", displayName: "delta", isPager: true),
        ProgramCatalogRule(id: "d2", displayName: "D2"),
        ProgramCatalogRule(id: "mistral", displayName: "Mistral", commands: ["Vibe CLI", "vibe/_bin/vibe-rs"]),
        ProgramCatalogRule(id: "cursor-agent", displayName: "Cursor Agent", commands: ["agent"]),
        ProgramCatalogRule(id: "docker", displayName: "Docker"),
        ProgramCatalogRule(id: "make", displayName: "Make"),
    ]

    @Test func matchesVerifiedRulesAndNormalisationOrder() {
        let matcher = ProgramMatcher(rules: Self.testRules)

        // OSC 7501 app= wins over argv0/path; unknown app= falls through.
        let nvimFacts = ProcessFacts(name: "nvim", path: "/opt/bin/nvim", argv0: "nvim")
        let fromApp = matcher.match(appClaim: "codex", candidates: [nvimFacts], isLocal: true)
        #expect(fromApp.id == "codex" && fromApp.source == .osc7501 && fromApp.localPath == nil)

        let fromAliasApp = matcher.match(appClaim: "claude-code", candidates: [nvimFacts], isLocal: true)
        #expect(fromAliasApp.id == "claude" && fromAliasApp.source == .osc7501)

        let unknownApp = matcher.match(appClaim: "unknown-tool", candidates: [nvimFacts], isLocal: true)
        #expect(unknownApp.id == "nvim" && unknownApp.source == .argv0)

        // Script beats argv0 (copilot/npm-loader.js with argv0 codex -> Copilot).
        let copilotFacts = ProcessFacts(
            name: "node",
            path: "/opt/bin/node",
            argv0: "codex",
            script: "/opt/lib/node_modules/@github/copilot/npm-loader.js"
        )
        #expect(matcher.match(candidates: [copilotFacts], isLocal: true).id == "copilot")

        // Non-contiguous path does NOT match multi-component command.
        let nonContiguous = ProcessFacts(
            name: "node",
            path: "/opt/bin/node",
            argv0: "node",
            script: "/opt/copilot/sub/npm-loader.js"
        )
        let nonContiguousMatch = matcher.match(candidates: [nonContiguous], isLocal: true)
        #expect(nonContiguousMatch.id == "node" && nonContiguousMatch.label == "npm-loader")

        // Gemini under node.
        let geminiFacts = ProcessFacts(
            name: "node",
            path: "/opt/homebrew/Cellar/node/25.2.1/bin/node",
            argv0: "node",
            script: "/opt/homebrew/lib/node_modules/@google/gemini-cli/dist/index.js"
        )
        #expect(matcher.match(candidates: [geminiFacts], isLocal: true).id == "gemini")

        // Aider via python -m.
        let aiderFacts = ProcessFacts(name: "python3", path: "/opt/bin/python3", argv0: "python3", pythonModule: "aider.main")
        #expect(matcher.match(candidates: [aiderFacts], isLocal: true).id == "aider")

        // Deleted binary: path == nil, matched via invokedPath or argv0.
        let deletedClaude = ProcessFacts(
            name: "claude",
            path: nil,
            invokedPath: "/opt/homebrew/bin/claude",
            argv0: "claude"
        )
        #expect(matcher.match(candidates: [deletedClaude], isLocal: true).id == "claude")

        // Normalisation order tests (§11).
        #expect(matcher.match(executablePath: "/opt/bin/python3.12.exe").id == "python")
        #expect(matcher.match(executablePath: "/opt/bin/codex-aarch64-apple-darwin").id == "codex")
        #expect(matcher.match(executablePath: "/opt/bin/emacs-30.2").id == "emacs")
        #expect(matcher.match(executablePath: "/opt/bin/NVIM").id == "nvim")
        #expect(matcher.match(executablePath: "/opt/bin/nvim.sh").id == nil)
        #expect(matcher.match(executablePath: "/opt/bin/d2").id == "d2")
        #expect(matcher.match(executablePath: "/opt/bin/python3.13-helper").id == nil)
        #expect(matcher.match(executablePath: "/bin/-zsh").id == nil)
        #expect(matcher.match(executablePath: "/bin/-zsh").label == "Terminal")
        #expect(matcher.match(candidates: [ProcessFacts(name: "Vibe CLI", argv0: "Vibe CLI")], isLocal: true).id == "mistral")
        #expect(matcher.match(candidates: [ProcessFacts(name: "vibe-rs", argv0: "vibe/_bin/vibe-rs")], isLocal: true).id == "mistral")
        #expect(matcher.match(candidates: [ProcessFacts(name: "nvim", argv0: "nvim --headless")], isLocal: true).id == "nvim")
        #expect(matcher.lookup("nvim --headless", stripAnyExtension: false) == nil)
    }

    @Test func claudeVersionsSemverPositiveAndNegative() {
        let matcher = ProgramMatcher(rules: Self.testRules)
        #expect(matcher.match(executablePath: "/Users/alice/.local/share/claude/versions/2.1.294").id == "claude")
        #expect(matcher.match(executablePath: "/tmp/claude/versions/2.1.294").id == nil)
        #expect(matcher.match(executablePath: "/Users/alice/.local/share/claude/versions/unrelated").id == nil)
        #expect(matcher.match(executablePath: "/tmp/2.1.294").id == nil)
    }

    @Test func pipelinesAndInterpreterLabelsAndRemoteIsolation() {
        let matcher = ProgramMatcher(rules: Self.testRules)

        // [cat, vim] -> Vim
        let cat = ProcessFacts(name: "cat", path: "/bin/cat")
        let vim = ProcessFacts(name: "vim", path: "/usr/bin/vim")
        #expect(matcher.match(candidates: [cat, vim], isLocal: true).id == "vim")

        // [less, git] -> Git; [less] -> less
        let less = ProcessFacts(name: "less", path: "/usr/bin/less")
        let git = ProcessFacts(name: "git", path: "/usr/bin/git")
        #expect(matcher.match(candidates: [less, git], isLocal: true).id == "git")
        #expect(matcher.match(candidates: [less], isLocal: true).id == "less")

        // Generic script label walks up past `cli` and `dist` -> "j".
        let genericScript = ProcessFacts(
            name: "node",
            path: "/opt/bin/node",
            argv0: "node",
            script: "/Users/a/src/j/dist/cli.js"
        )
        let genericMatch = matcher.match(candidates: [genericScript], isLocal: true)
        #expect(genericMatch.id == "node")
        #expect(genericMatch.display == "Node.js")
        #expect(genericMatch.label == "j")

        // Unmatched non-shell uses `name`, not `argv0`.
        let unknown = ProcessFacts(name: "zz", path: "/opt/bin/zz", argv0: "baseline")
        let unknownMatch = matcher.match(candidates: [unknown], isLocal: true)
        #expect(unknownMatch.id == nil)
        #expect(unknownMatch.label == "zz")
        #expect(unknownMatch.localPath == "/opt/bin/zz")

        // Remote pane sets `localPath = nil` so local `.app` lookup never runs.
        let remoteMatch = matcher.match(candidates: [unknown], isLocal: false)
        #expect(remoteMatch.localPath == nil)
    }

    @Test func userScriptsDoNotMatchUnrelatedSingleComponentCatalogEntries() {
        let matcher = ProgramMatcher(rules: Self.testRules)

        // User scripts with extensions outside `bin` keep their interpreter icon.
        let agentPy = ProcessFacts(name: "python3", path: "/opt/bin/python3", argv0: "python3", script: "/Users/a/proj/agent.py")
        let agentMatch = matcher.match(candidates: [agentPy], isLocal: true)
        #expect(agentMatch.id == "python" && agentMatch.label == "agent")

        let dockerJs = ProcessFacts(name: "node", path: "/opt/bin/node", argv0: "node", script: "/Users/a/proj/docker.js")
        let dockerMatch = matcher.match(candidates: [dockerJs], isLocal: true)
        #expect(dockerMatch.id == "node" && dockerMatch.label == "docker")

        let makePy = ProcessFacts(name: "python3", path: "/opt/bin/python3", argv0: "python3", script: "/Users/a/proj/scripts/make.py")
        let makeMatch = matcher.match(candidates: [makePy], isLocal: true)
        #expect(makeMatch.id == "python" && makeMatch.label == "make")

        // Extensionless scripts and scripts in `bin`/`.bin` match regardless of prefix
        // (`~/.npm-global/bin`, conda, MacPorts, `~/bin`, Nix, Linuxbrew, etc.).
        for (path, expectedID) in [
            ("/Users/a/.npm-global/bin/claude", "claude"),
            ("/Users/a/miniconda3/bin/aider", "aider"),
            ("/opt/local/bin/aider", "aider"),
            ("/Users/a/bin/claude", "claude"),
            ("/nix/store/abc123-gemini/bin/gemini", "gemini"),
            ("/home/linuxbrew/.linuxbrew/bin/gemini", "gemini"),
            ("/Users/a/proj/node_modules/.bin/claude", "claude"),
            ("/Users/a/custom/bin/claude.js", "claude"),
            ("/Users/a/custom-tools/aider", "aider"),
        ] {
            let facts = ProcessFacts(name: "node", path: "/opt/bin/node", argv0: "node", script: path)
            #expect(matcher.match(candidates: [facts], isLocal: true).id == expectedID, "path \(path)")
        }

        // Multi-component rules match even with extensions outside `bin`.
        let multiComp = ProcessFacts(name: "node", path: "/opt/bin/node", argv0: "node", script: "/Users/a/checkout/gemini-cli/dist/index.js")
        #expect(matcher.match(candidates: [multiComp], isLocal: true).id == "gemini")
    }
}
