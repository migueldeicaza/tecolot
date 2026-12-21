//
// ForegroundJobSelector.swift
// TecolotProcessInfo
//
// Selects up to 4 candidate foreground processes from a PTY's foreground
// process group, looking through wrappers (including cross-session `sudo`),
// keeping pipelines ordered, and retaining the command while a pager continues
// the same job. Runs identically in the app (local panes) and helper (persistent panes).
//

import TecolotWire

public struct ForegroundSelection: Hashable, Sendable {
    public var group: Int32
    public var leader: ProcessFacts?
    /// Ordered candidate processes (0...4 elements), non-pagers ahead of pagers.
    public var candidates: [ProcessFacts]
    public var hasPendingExec: Bool

    public init(
        group: Int32,
        leader: ProcessFacts?,
        candidates: [ProcessFacts],
        hasPendingExec: Bool
    ) {
        self.group = group
        self.leader = leader
        self.candidates = candidates
        self.hasPendingExec = hasPendingExec
    }
}

public struct ForegroundJobSelector: Sendable {
    public static let maxWrapperDepth = 8
    public static let maxCandidates = ProcessFacts.maxCandidates

    public static let pagerCommands: Set<String> = ["less", "more", "bat", "delta"]

    public static let alwaysWrapperCommands: Set<String> = [
        "sudo", "doas", "su", "env", "nice", "nohup", "time", "timeout",
        "script", "caffeinate", "arch", "xcrun",
        "uv", "uvx", "poetry", "pipx", "nix", "bunx",
        "npm", "npx", "pnpm", "pnpx", "yarn", "corepack",
    ]

    /// Wrappers that can spawn their child on a new PTY in a separate session/process group.
    public static let crossSessionWrapperCommands: Set<String> = ["sudo", "doas", "su", "script"]

    /// Script stems under `node`, `nodejs`, or `bun` that act as package-manager wrappers.
    public static let nodeWrapperScriptStems: Set<String> = [
        "npm", "npx", "pnpm", "pnpx", "yarn", "npm-cli", "npx-cli",
    ]

    /// Interactive editors and diff/merge tools that `git` may descend into
    /// (e.g. `git commit` → `vim`, `git difftool` → `vimdiff`), while network
    /// helpers (`git-remote-https`, `ssh`) and pagers (`less`, `delta`) keep Git.
    public static let gitInteractiveChildCommands: Set<String> = [
        "vim", "vi", "view", "vimdiff", "nvim", "neovim",
        "emacs", "emacsclient", "hx", "helix", "nano", "micro",
        "kak", "kakoune", "joe", "jed", "ed", "pico", "mg",
        "meld", "kdiff3", "bc", "bcomp", "opendiff", "p4merge", "difft",
        "code", "subl", "zed", "mate", "bbedit",
    ]

    private struct MemberIdentity: Hashable, Sendable {
        var pid: Int32
        var startTime: UInt64
    }

    private var reader: ProcessFactsReader
    private var lastDescriptor: Int32?
    private var lastGroup: Int32?
    private var lastMembers: Set<MemberIdentity> = []
    private var rememberedCandidates: [ProcessFacts]?

    public init(system: any ProcessSystemAccess) {
        self.reader = ProcessFactsReader(system: system)
    }

    #if canImport(Darwin)
    public init() {
        self.reader = ProcessFactsReader()
    }
    #endif

    /// Number of entries in the underlying facts cache (for tests).
    public var cacheCount: Int {
        reader.cacheCount
    }

    /// Resets pager-retention and cache state (e.g. when a PTY closes or inspection stops).
    public mutating func reset() {
        lastDescriptor = nil
        lastGroup = nil
        lastMembers.removeAll()
        rememberedCandidates = nil
        reader.clearCache()
    }

    /// Inspects the foreground process group of `descriptor` and returns the selected
    /// candidates, leader, and multi-member `hasPendingExec`.
    public mutating func select(descriptor: Int32, shellPID: Int32) -> ForegroundSelection? {
        guard let group = reader.system.foregroundProcessGroup(for: descriptor), group > 0 else {
            return nil
        }

        let now = reader.system.nowMicroseconds()
        var seenKeys: Set<ProcessFactsReader.CacheKey> = []

        // Step 1: Read all members of the foreground process group.
        let pids = reader.system.processIDs(inGroup: group)
        var members: [InspectedProcess] = []
        members.reserveCapacity(pids.count)
        for pid in pids {
            if let inspected = reader.readProcess(
                pid: pid,
                expectedGroup: group,
                nowMicroseconds: now,
                seenKeys: &seenKeys
            ) {
                members.append(inspected)
            }
        }

        // Verify the foreground process group did not change while inspecting.
        guard reader.system.foregroundProcessGroup(for: descriptor) == group else {
            return nil
        }

        // Treat an empty group read as a transient race rather than wiping state.
        guard !members.isEmpty else {
            return nil
        }

        // Compute `hasPendingExec` across all members of the foreground group (§5.5 step 1).
        var hasPendingExec = false
        if group != shellPID, shellPID > 0 {
            if let shellPath = reader.system.executablePath(of: shellPID), !shellPath.isEmpty {
                let shellName = reader.system.bsdInfo(of: shellPID)?.name
                hasPendingExec = members.contains { member in
                    let candidateMatch = !member.didExec && member.facts.path == shellPath
                    let hasChildren = candidateMatch && !reader.system.childProcessIDs(of: member.facts.pid).isEmpty
                    return ProcessFactsReader.isPendingExec(
                        shellPID: shellPID,
                        shellPath: shellPath,
                        shellName: shellName,
                        leaderPID: member.facts.pid,
                        leaderPath: member.facts.path,
                        leaderName: member.facts.name,
                        leaderHasChildren: hasChildren,
                        leaderDidExec: member.didExec
                    )
                }
            }
        }

        let leaderFacts = members.first(where: { $0.facts.pid == group })?.facts

        // Step 2: Identify root members (those whose `ppid` is not another member of the group).
        let memberPIDs = Set(members.map(\.facts.pid))
        var roots = members.filter { !memberPIDs.contains($0.ppid) }
        if roots.isEmpty {
            if let oldest = members.min(by: Self.isOlder) {
                roots = [oldest]
            }
        } else {
            roots.sort { lhs, rhs in
                if lhs.facts.pid == group {
                    return true
                }
                if rhs.facts.pid == group {
                    return false
                }
                return Self.isOlder(lhs, rhs)
            }
        }

        // Group children by `ppid` for zero-syscall in-group wrapper descent.
        var childrenByPPID: [Int32: [InspectedProcess]] = [:]
        for member in members {
            childrenByPPID[member.ppid, default: []].append(member)
        }

        // Step 3: Wrapper descent for each root member.
        var descended: [ProcessFacts] = []
        descended.reserveCapacity(roots.count)
        for root in roots {
            let finalProcess = descendWrappers(
                from: root,
                group: group,
                shellPID: shellPID,
                childrenByPPID: childrenByPPID,
                nowMicroseconds: now,
                seenKeys: &seenKeys
            )
            descended.append(finalProcess.facts)
        }

        // Step 4: Deduplicate preserving order, non-pagers ahead of pagers, cap at 4.
        var unique: [ProcessFacts] = []
        var seenIdentities: Set<MemberIdentity> = []
        for facts in descended {
            let identity = MemberIdentity(pid: facts.pid, startTime: facts.startTime)
            if seenIdentities.insert(identity).inserted {
                unique.append(facts)
            }
        }
        let nonPagers = unique.filter { !Self.isPager($0) }
        let pagers = unique.filter { Self.isPager($0) }
        var candidates = Array((nonPagers + pagers).prefix(Self.maxCandidates))

        // Step 5: Pager retention (§5.5 step 5).
        let currentMemberIDs = Set(members.map { MemberIdentity(pid: $0.facts.pid, startTime: $0.facts.startTime) })
        let continuesJob = lastDescriptor == descriptor
            && lastGroup == group
            && !lastMembers.isDisjoint(with: currentMemberIDs)
        if !continuesJob {
            rememberedCandidates = nil
        }
        lastDescriptor = descriptor
        lastGroup = group
        lastMembers = currentMemberIDs

        let allPagers = !candidates.isEmpty && candidates.allSatisfy { Self.isPager($0) }
        if allPagers, let remembered = rememberedCandidates, !remembered.isEmpty {
            candidates = remembered
        } else if Self.shouldRememberForPagerRetention(candidates) {
            rememberedCandidates = candidates
        } else {
            rememberedCandidates = nil
        }

        reader.retainOnly(seenKeys)
        return ForegroundSelection(
            group: group,
            leader: leaderFacts,
            candidates: candidates,
            hasPendingExec: hasPendingExec
        )
    }

    // MARK: - Wrapper & pager classification

    public static func primaryCommandName(of facts: ProcessFacts) -> String {
        if let path = facts.path, !path.isEmpty {
            return ProcArgsParser.normalizedCommandName(path)
        }
        if let invokedPath = facts.invokedPath, !invokedPath.isEmpty {
            return ProcArgsParser.normalizedCommandName(invokedPath)
        }
        if let argv0 = facts.argv0, !argv0.isEmpty {
            return ProcArgsParser.normalizedCommandName(argv0)
        }
        return ProcArgsParser.normalizedCommandName(facts.name)
    }

    public static func isPager(_ facts: ProcessFacts) -> Bool {
        pagerCommands.contains(primaryCommandName(of: facts))
    }

    public static func isShell(_ facts: ProcessFacts) -> Bool {
        ProcArgsParser.knownShells.contains(primaryCommandName(of: facts))
    }

    public static func isGitInteractiveChild(_ facts: ProcessFacts) -> Bool {
        let cmd = ProgramMatcher.normalizeLastComponent(primaryCommandName(of: facts))
        return gitInteractiveChildCommands.contains(cmd)
    }

    public static func isWrapper(_ process: InspectedProcess, depth: Int, shellPID: Int32 = 0) -> Bool {
        let cmd = primaryCommandName(of: process.facts)
        if alwaysWrapperCommands.contains(cmd) {
            return true
        }
        if cmd == "git" {
            return true
        }
        let interpreter = InterpreterScanner.interpreterKind(
            path: process.facts.path,
            name: process.facts.name,
            argv0: process.facts.argv0
        )
        if (interpreter == .node || interpreter == .bun), let script = process.facts.script {
            if let stem = scriptStem(script), nodeWrapperScriptStems.contains(stem) {
                return true
            }
        }
        if process.isRunnerSubcommand {
            if cmd == "cargo" || cmd == "go" || cmd == "bun" || cmd == "deno"
                || interpreter == .bun || interpreter == .deno {
                return true
            }
        }
        if ProcArgsParser.knownShells.contains(cmd) {
            // Never look through the pane's own login/interactive shell.
            guard process.facts.pid != shellPID else {
                return false
            }
            // Below another wrapper (e.g. `sudo sh -c`, `sudo zsh` running vim, `npm run`),
            // any shell with a live child can descend. At root depth, look through script
            // shells (`./dev.sh`), command shells (`sh -c`), and forked subshells
            // (`(cd repo && claude)`), but not a nested interactive shell at its prompt.
            if depth > 0 {
                return true
            }
            return process.isCommandShell || !process.isInteractiveShell || !process.didExec
        }
        return false
    }

    private mutating func descendWrappers(
        from root: InspectedProcess,
        group: Int32,
        shellPID: Int32,
        childrenByPPID: [Int32: [InspectedProcess]],
        nowMicroseconds: UInt64,
        seenKeys: inout Set<ProcessFactsReader.CacheKey>,
        initialDepth: Int = 0,
        initialVisited: Set<Int32> = [],
        initialCrossedSession: Bool = false
    ) -> InspectedProcess {
        var current = root
        var visited = initialVisited
        visited.insert(current.facts.pid)
        var depth = initialDepth
        var crossedSession = initialCrossedSession || current.pgid != group

        while depth < Self.maxWrapperDepth, Self.isWrapper(current, depth: depth, shellPID: shellPID) {
            let cmd = Self.primaryCommandName(of: current.facts)
            let canCrossSession = crossedSession || Self.crossSessionWrapperCommands.contains(cmd)

            var children = childrenByPPID[current.facts.pid] ?? []
            if canCrossSession {
                crossedSession = true
                let childPIDs = reader.system.childProcessIDs(of: current.facts.pid)
                let existingPIDs = Set(children.map(\.facts.pid))
                for childPID in childPIDs where !existingPIDs.contains(childPID) && !visited.contains(childPID) {
                    if let child = reader.readProcess(
                        pid: childPID,
                        expectedGroup: nil,
                        nowMicroseconds: nowMicroseconds,
                        seenKeys: &seenKeys
                    ) {
                        children.append(child)
                    }
                }
            }

            // Never descend into a pager child or a previously visited PID (§5.5 step 3).
            let qualifying = children.filter { child in
                !visited.contains(child.facts.pid) && !Self.isPager(child.facts)
            }
            guard let next = qualifying.min(by: Self.isOlder) else {
                break
            }

            // For `git`, only descend if the child (or its wrapper chain, e.g. `sh -c 'vim …'`)
            // resolves to a known editor or diff/merge tool — keeping `git clone`, `git push`
            // (over ssh / git-remote-https), and `git log` as Git.
            if cmd == "git" {
                let candidate = descendWrappers(
                    from: next,
                    group: group,
                    shellPID: shellPID,
                    childrenByPPID: childrenByPPID,
                    nowMicroseconds: nowMicroseconds,
                    seenKeys: &seenKeys,
                    initialDepth: depth + 1,
                    initialVisited: visited,
                    initialCrossedSession: crossedSession
                )
                if Self.isGitInteractiveChild(candidate.facts) {
                    return candidate
                }
                break
            }

            visited.insert(next.facts.pid)
            current = next
            depth += 1
        }
        return current
    }

    private mutating func resetPagerState() {
        lastDescriptor = nil
        lastGroup = nil
        lastMembers.removeAll()
        rememberedCandidates = nil
    }

    private static func shouldRememberForPagerRetention(_ candidates: [ProcessFacts]) -> Bool {
        candidates.contains { candidate in
            !isPager(candidate) && !isShell(candidate) && !candidate.name.isEmpty
        }
    }

    private static func isOlder(_ lhs: InspectedProcess, _ rhs: InspectedProcess) -> Bool {
        if lhs.facts.startTime != rhs.facts.startTime {
            return lhs.facts.startTime < rhs.facts.startTime
        }
        return lhs.facts.pid < rhs.facts.pid
    }

    private static func scriptStem(_ path: String) -> String? {
        guard let last = path.split(separator: "/").last, !last.isEmpty else {
            return nil
        }
        let component = String(last)
        if let dot = component.lastIndex(of: "."), dot != component.startIndex {
            return component[..<dot].lowercased()
        }
        return component.lowercased()
    }
}
