//
// ProgramMatcher.swift
// TecolotProcessInfo
//
// Pure, filesystem-free catalog trie and candidate matcher (§6.2–§6.4).
//

import TecolotWire

/// Matching rule supplied by the app's `ProgramGlyphCatalog`.
public struct ProgramCatalogRule: Hashable, Sendable {
    public var id: String
    public var displayName: String
    public var commands: [String]
    public var isInterpreter: Bool
    public var isPager: Bool

    public init(
        id: String,
        displayName: String,
        commands: [String] = [],
        isInterpreter: Bool = false,
        isPager: Bool = false
    ) {
        self.id = id
        self.displayName = displayName
        self.commands = commands
        self.isInterpreter = isInterpreter
        self.isPager = isPager
    }
}

/// Resolved program presentation identity for a pane (§6.4).
public struct ProgramMatch: Hashable, Sendable {
    public enum Source: Hashable, Sendable {
        case osc7501
        case script
        case module
        case argv0
        case invokedPath
        case path
        case name
        case none
    }

    /// Matched catalog entry ID, or `nil` when unmatched (Terminal tile).
    public var id: String?
    /// Human-readable display name for tooltips and accessibility labels.
    public var display: String
    /// Tab title primary word (when generated titles are enabled).
    public var label: String
    /// Which fact produced the match.
    public var source: Source
    /// Chosen process `path` for local panes only; always `nil` for remote panes.
    public var localPath: String?

    public init(
        id: String?,
        display: String,
        label: String,
        source: Source,
        localPath: String? = nil
    ) {
        self.id = id
        self.display = display
        self.label = label
        self.source = source
        self.localPath = localPath
    }

    public static let terminal = ProgramMatch(
        id: nil,
        display: "Terminal",
        label: "Terminal",
        source: .none,
        localPath: nil
    )
}

/// Trie-backed program matcher that resolves OSC 7501 `app=` and `ProcessFacts`
/// candidates against catalog rules with no disk or AppKit access.
public final class ProgramMatcher: Sendable {
    public static let genericScriptNames: Set<String> = [
        "cli", "index", "main", "__main__", "app", "run", "start",
        "dist", "bin", "lib", "src", "build", "out",
    ]

    private static let strippableExtensions: [String] = [
        ".exe", ".js", ".mjs", ".cjs", ".py", ".rb",
    ]

    private static let targetTripleAnchors: [String] = [
        "-darwin", "-aarch64", "-arm64", "-x86_64",
    ]

    /// True when `script` may match a single-component catalog entry: either its
    /// filename has no extension (e.g. `~/.npm-global/bin/claude`, `~/miniconda3/bin/aider`,
    /// `/opt/local/bin/aider`, `~/bin/claude`, Nix/Linuxbrew shims) or it sits directly
    /// in a directory named `bin` or `.bin`. User scripts with extensions outside `bin`
    /// (such as `python agent.py`, `node docker.js`, `python make.py`) require a
    /// multi-component catalog rule so they keep their interpreter icon.
    public static func allowsSingleComponentScriptMatch(_ script: String) -> Bool {
        let components = script.split(separator: "/")
        guard let last = components.last, !last.isEmpty else {
            return false
        }
        if stripAnyFileExtension(String(last)) == nil {
            return true
        }
        if components.count >= 2 {
            let parent = components[components.count - 2].lowercased()
            if parent == "bin" || parent == ".bin" {
                return true
            }
        }
        return false
    }

    private final class TrieNode: @unchecked Sendable {
        var children: [String: TrieNode] = [:]
        var semverChild: TrieNode?
        var rule: ProgramCatalogRule?
    }

    private struct TrieHit {
        var depth: Int
        var exactCount: Int
        var rule: ProgramCatalogRule
    }

    private let root: TrieNode

    public init(rules: [ProgramCatalogRule]) {
        let root = TrieNode()
        for rule in rules {
            Self.insert(command: rule.id, rule: rule, into: root)
            for command in rule.commands {
                Self.insert(command: command, rule: rule, into: root)
            }
        }
        self.root = root
    }

    /// Resolves an optional active OSC 7501 `app=` claim and ordered `candidates`
    /// into a `ProgramMatch` (§6.2).
    ///
    /// - Parameters:
    ///   - appClaim: Active OSC 7501 `app=` value, or `nil`. Unknown values fall through.
    ///   - candidates: Ordered foreground candidates from `ForegroundJobSelector` (or fallback).
    ///   - isLocal: `true` for local panes (preserves `localPath` for enclosing `.app` lookup);
    ///     `false` for remote panes (forces `localPath = nil`).
    public func match(
        appClaim: String? = nil,
        candidates: [ProcessFacts],
        isLocal: Bool
    ) -> ProgramMatch {
        // 1. Active OSC 7501 `app=` claim (falls through when unknown).
        if let appClaim, !appClaim.isEmpty, let rule = lookup(appClaim, stripAnyExtension: false) {
            return ProgramMatch(
                id: rule.id,
                display: rule.displayName,
                label: rule.displayName,
                source: .osc7501,
                localPath: nil
            )
        }

        // 2. Non-pager match across candidates in order; remember first pager match.
        var firstPagerMatch: ProgramMatch?

        for facts in candidates {
            guard let (rule, source) = matchSingle(facts) else {
                continue
            }
            let resolved = makeMatch(rule: rule, source: source, facts: facts, isLocal: isLocal)
            if !rule.isPager {
                return resolved
            }
            if firstPagerMatch == nil {
                firstPagerMatch = resolved
            }
        }

        // 3. Pager fallback.
        if let firstPagerMatch {
            return firstPagerMatch
        }

        // 4. Unmatched (Terminal tile, or local enclosing `.app` if `localPath != nil`).
        guard let first = candidates.first else {
            return .terminal
        }
        let strippedName = first.name.hasPrefix("-") ? String(first.name.dropFirst()) : first.name
        let isShell = ProcArgsParser.knownShells.contains(strippedName.lowercased())
            || (first.path.map { ProcArgsParser.knownShells.contains(ProcArgsParser.normalizedCommandName($0)) } ?? false)
        let label: String
        if isShell || strippedName.isEmpty {
            label = "Terminal"
        } else {
            label = strippedName
        }
        return ProgramMatch(
            id: nil,
            display: label,
            label: label,
            source: .none,
            localPath: isLocal ? first.path : nil
        )
    }

    /// Convenience matcher for a single executable path (used by catalog tests and legacy helpers).
    public func match(executablePath path: String?, isLocal: Bool = true) -> ProgramMatch {
        guard let path, !path.isEmpty else {
            return .terminal
        }
        let basename = path.split(separator: "/").last.map(String.init) ?? path
        let facts = ProcessFacts(name: basename, path: path)
        return match(appClaim: nil, candidates: [facts], isLocal: isLocal)
    }

    /// Matches a single `ProcessFacts` trying fields in §6.2 order.
    private func matchSingle(_ facts: ProcessFacts) -> (ProgramCatalogRule, ProgramMatch.Source)? {
        if let script = facts.script, !script.isEmpty {
            let minDepth = Self.allowsSingleComponentScriptMatch(script) ? 1 : 2
            if let rule = lookup(script, stripAnyExtension: true, minDepth: minDepth) {
                return (rule, .script)
            }
        }
        if let module = facts.pythonModule, !module.isEmpty,
           let rule = lookupPythonModule(module) {
            return (rule, .module)
        }
        if let argv0 = facts.argv0, !argv0.isEmpty,
           let rule = lookup(argv0, stripAnyExtension: false) {
            return (rule, .argv0)
        }
        if let invokedPath = facts.invokedPath, !invokedPath.isEmpty,
           let rule = lookup(invokedPath, stripAnyExtension: false) {
            return (rule, .invokedPath)
        }
        if let path = facts.path, !path.isEmpty,
           let rule = lookup(path, stripAnyExtension: false) {
            return (rule, .path)
        }
        if !facts.name.isEmpty,
           let rule = lookup(facts.name, stripAnyExtension: false) {
            return (rule, .name)
        }
        return nil
    }

    private func makeMatch(
        rule: ProgramCatalogRule,
        source: ProgramMatch.Source,
        facts: ProcessFacts,
        isLocal: Bool
    ) -> ProgramMatch {
        let label: String
        if rule.isInterpreter, let script = facts.script, !script.isEmpty {
            label = Self.scriptLabel(for: script) ?? rule.displayName
        } else {
            label = rule.displayName
        }
        return ProgramMatch(
            id: rule.id,
            display: rule.displayName,
            label: label,
            source: source,
            localPath: isLocal ? facts.path : nil
        )
    }

    /// Resolves a dotted Python module (`aider.main` → `aider/main`, then `aider`).
    private func lookupPythonModule(_ module: String) -> ProgramCatalogRule? {
        let slashed = String(module.map { $0 == "." ? "/" : $0 })
        if let rule = lookup(slashed, stripAnyExtension: false) {
            return rule
        }
        if let slash = slashed.firstIndex(of: "/") {
            let rootModule = String(slashed[..<slash])
            if !rootModule.isEmpty, let rule = lookup(rootModule, stripAnyExtension: false) {
                return rule
            }
        }
        return nil
    }

    /// Pass 1 (raw + optional extensionless last component for `script`) followed by
    /// Pass 2 (ordered normalisation of the last component, §6.3).
    public func lookup(
        _ candidate: String,
        stripAnyExtension: Bool,
        minDepth: Int = 1
    ) -> ProgramCatalogRule? {
        let components = candidate.split(separator: "/").map { $0.lowercased() }
        guard !components.isEmpty else {
            return nil
        }

        // Pass 1: raw components.
        if let hit = matchTrie(components, minDepth: minDepth) {
            return hit
        }

        // Pass 1 (script only): last component with any extension stripped.
        if stripAnyExtension, let stripped = Self.stripAnyFileExtension(components[components.count - 1]) {
            var variant = components
            variant[variant.count - 1] = stripped
            if let hit = matchTrie(variant, minDepth: minDepth) {
                return hit
            }
        }

        // Pass 2: normalise the last component in §6.3 order.
        let last = components[components.count - 1]
        let normalized = Self.normalizeLastComponent(last)
        if normalized != last, !normalized.isEmpty {
            var variant = components
            variant[variant.count - 1] = normalized
            if let hit = matchTrie(variant, minDepth: minDepth) {
                return hit
            }
        }

        return nil
    }

    /// Applies §6.3 Pass 2 normalisation steps in exact order to a lowercased last component:
    /// 1. Remove leading `-` (login shells).
    /// 2. Remove `.exe`, `.js`, `.mjs`, `.cjs`, `.py`, or `.rb` (not `.sh`).
    /// 3. Remove target-triple suffix `-(?:darwin|aarch64|arm64|x86_64)(?:-[a-z0-9_]+)*`.
    /// 4. Remove version suffix (`-`/`_` + digits/dots, or digits/dots after ≥ 2 ASCII letters).
    public static func normalizeLastComponent(_ raw: String) -> String {
        var value = raw.lowercased()

        // Step 1: leading `-`.
        if value.hasPrefix("-") {
            value.removeFirst()
        }

        // Step 2: selected script/binary extensions (explicitly excluding `.sh`).
        for ext in strippableExtensions where value.hasSuffix(ext) && value.count > ext.count {
            value.removeLast(ext.count)
            break
        }

        // Step 3: target-triple suffix.
        value = stripTargetTripleSuffix(value)

        // Step 4: version suffix.
        value = stripVersionSuffix(value)

        return value
    }

    /// Walks up from `script`'s stem past generic directory/file names (`cli`, `index`, `dist`, …).
    public static func scriptLabel(for script: String) -> String? {
        let components = script.split(separator: "/").map(String.init)
        guard !components.isEmpty else {
            return nil
        }
        for index in components.indices.reversed() {
            let raw = components[index]
            let candidate: String
            if index == components.count - 1 {
                candidate = stripAnyFileExtensionPreservingCase(raw) ?? raw
            } else {
                candidate = raw
            }
            if !candidate.isEmpty, !genericScriptNames.contains(candidate.lowercased()) {
                return candidate
            }
        }
        return nil
    }

    // MARK: - Trie internals

    private static func insert(command: String, rule: ProgramCatalogRule, into root: TrieNode) {
        let components = command.split(separator: "/").map { $0.lowercased() }
        guard !components.isEmpty else {
            return
        }
        var node = root
        for component in components.reversed() {
            if component == "#semver" {
                if let existing = node.semverChild {
                    node = existing
                } else {
                    let child = TrieNode()
                    node.semverChild = child
                    node = child
                }
            } else if let existing = node.children[component] {
                node = existing
            } else {
                let child = TrieNode()
                node.children[component] = child
                node = child
            }
        }
        if node.rule == nil {
            node.rule = rule
        }
    }

    private func matchTrie(_ components: [String], minDepth: Int = 1) -> ProgramCatalogRule? {
        var best: TrieHit?
        search(
            node: root,
            components: components,
            index: components.count - 1,
            depth: 0,
            exactCount: 0,
            minDepth: minDepth,
            best: &best
        )
        return best?.rule
    }

    private func search(
        node: TrieNode,
        components: [String],
        index: Int,
        depth: Int,
        exactCount: Int,
        minDepth: Int,
        best: inout TrieHit?
    ) {
        if depth >= minDepth, let rule = node.rule {
            let candidate = TrieHit(depth: depth, exactCount: exactCount, rule: rule)
            if let current = best {
                if candidate.depth > current.depth
                    || (candidate.depth == current.depth && candidate.exactCount > current.exactCount) {
                    best = candidate
                }
            } else {
                best = candidate
            }
        }
        guard index >= 0 else {
            return
        }
        let component = components[index]
        if let exact = node.children[component] {
            search(
                node: exact,
                components: components,
                index: index - 1,
                depth: depth + 1,
                exactCount: exactCount + 1,
                minDepth: minDepth,
                best: &best
            )
        }
        if let semver = node.semverChild, Self.isSemverComponent(component) {
            search(
                node: semver,
                components: components,
                index: index - 1,
                depth: depth + 1,
                exactCount: exactCount,
                minDepth: minDepth,
                best: &best
            )
        }
    }

    /// Matches `^[0-9]+\.[0-9]+\.[0-9]+$` with pure ASCII digit checks.
    static func isSemverComponent(_ component: String) -> Bool {
        var groupCount = 0
        var digitsInGroup = 0
        for byte in component.utf8 {
            if byte == UInt8(ascii: ".") {
                guard digitsInGroup > 0 else {
                    return false
                }
                groupCount += 1
                digitsInGroup = 0
            } else if byte >= UInt8(ascii: "0"), byte <= UInt8(ascii: "9") {
                digitsInGroup += 1
            } else {
                return false
            }
        }
        return groupCount == 2 && digitsInGroup > 0
    }

    // MARK: - String helpers

    private static func stripAnyFileExtension(_ component: String) -> String? {
        guard let dot = component.lastIndex(of: "."), dot != component.startIndex else {
            return nil
        }
        let stem = String(component[..<dot])
        return stem.isEmpty ? nil : stem
    }

    private static func stripAnyFileExtensionPreservingCase(_ component: String) -> String? {
        stripAnyFileExtension(component)
    }

    private static func stripTargetTripleSuffix(_ value: String) -> String {
        let bytes = Array(value.utf8)
        var bestCut: Int?
        for anchor in targetTripleAnchors {
            let needle = Array(anchor.utf8)
            guard bytes.count > needle.count else {
                continue
            }
            for offset in 1...(bytes.count - needle.count) {
                if bytes[offset..<(offset + needle.count)].elementsEqual(needle) {
                    let tail = bytes[(offset + needle.count)...]
                    if isValidTargetTripleTail(tail) {
                        if bestCut == nil || offset < bestCut! {
                            bestCut = offset
                        }
                        break
                    }
                }
            }
        }
        if let bestCut {
            return String(decoding: bytes[0..<bestCut], as: UTF8.self)
        }
        return value
    }

    /// Matches `(?:-[a-z0-9_]+)*` on a lowercased UTF-8 byte slice.
    private static func isValidTargetTripleTail(_ tail: ArraySlice<UInt8>) -> Bool {
        if tail.isEmpty {
            return true
        }
        var expectDash = true
        var inSegment = false
        for byte in tail {
            if byte == UInt8(ascii: "-") {
                if !expectDash, !inSegment {
                    return false
                }
                expectDash = false
                inSegment = false
            } else if !expectDash,
                (byte >= UInt8(ascii: "a") && byte <= UInt8(ascii: "z"))
                || (byte >= UInt8(ascii: "0") && byte <= UInt8(ascii: "9"))
                || byte == UInt8(ascii: "_") {
                inSegment = true
            } else {
                return false
            }
        }
        return inSegment
    }

    /// Removes a trailing version suffix:
    /// - `-` or `_` followed by digits and dots (at least one digit), OR
    /// - digits and dots directly after at least 2 ASCII letters.
    private static func stripVersionSuffix(_ value: String) -> String {
        let bytes = Array(value.utf8)
        guard !bytes.isEmpty else {
            return value
        }

        // Scan backwards over trailing ASCII digits and dots.
        var suffixStart = bytes.count
        var sawDigit = false
        while suffixStart > 0 {
            let b = bytes[suffixStart - 1]
            if b >= UInt8(ascii: "0"), b <= UInt8(ascii: "9") {
                sawDigit = true
                suffixStart -= 1
            } else if b == UInt8(ascii: ".") {
                suffixStart -= 1
            } else {
                break
            }
        }
        guard sawDigit, suffixStart < bytes.count, suffixStart > 0 else {
            return value
        }

        // Form A: `-` or `_` immediately preceding the digits/dots, with a non-empty prefix.
        let prev = bytes[suffixStart - 1]
        if (prev == UInt8(ascii: "-") || prev == UInt8(ascii: "_")), suffixStart - 1 > 0 {
            return String(decoding: bytes[0..<(suffixStart - 1)], as: UTF8.self)
        }

        // Form B: digits/dots directly after at least 2 ASCII letters.
        var letterCount = 0
        var i = suffixStart
        while i > 0 {
            let b = bytes[i - 1]
            if (b >= UInt8(ascii: "a") && b <= UInt8(ascii: "z"))
                || (b >= UInt8(ascii: "A") && b <= UInt8(ascii: "Z")) {
                letterCount += 1
                i -= 1
            } else {
                break
            }
        }
        if letterCount >= 2 {
            return String(decoding: bytes[0..<suffixStart], as: UTF8.self)
        }
        return value
    }
}
