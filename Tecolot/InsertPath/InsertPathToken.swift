import Darwin
import Foundation

/// Active shell quoting state immediately before the terminal cursor.
nonisolated enum InsertPathQuoteStyle: Equatable, Sendable {
    case none
    case single
    case double
}

/// Token extracted from the terminal line immediately before the cursor.
nonisolated struct InsertPathCursorToken: Equatable, Sendable {
    /// Exact raw characters currently on the terminal line before the cursor.
    let rawTerminalText: String
    /// Unescaped editable path query prefilled in the Insert Path text field.
    let query: String
    /// Quote context enclosing `rawTerminalText`, if any.
    let quoteStyle: InsertPathQuoteStyle

    static let empty = InsertPathCursorToken(rawTerminalText: "", query: "", quoteStyle: .none)
}

/// Resolved filesystem lookup parameters for an Insert Path query.
nonisolated struct ResolvedInsertPathQuery: Equatable, Sendable {
    let rawQuery: String
    /// Directory prefix typed by the user (e.g. `""`, `"Packages/"`, `"~/cvs/"`, `"/etc/"`).
    let displayPrefix: String
    /// Absolute directory on disk whose contents should be listed.
    let searchDirectory: String
    /// Text after the final `/` used to filter entries in `searchDirectory`.
    let filterPrefix: String
    /// Normalized working directory of the active terminal pane.
    let workingDirectory: String
    /// Normalized home directory (injectable for tests).
    let homeDirectory: String
    /// True when the query ended with `/` (so `searchDirectory` itself is shown as row 0).
    let hasTrailingSlash: Bool
    /// True when the query is empty (so recents from outside `workingDirectory` are shown).
    let showsGlobalRecents: Bool
}

/// Logical line text before the cursor alongside per-cell metrics so popover anchoring
/// stays accurate across combining marks, wide CJK/emoji cells, and wrapped rows.
nonisolated struct InsertPathLineBeforeCursor: Equatable, Sendable {
    struct CellMetric: Equatable, Sendable {
        let scalarCount: Int
        let columnWidth: Int
        let isOnCursorRow: Bool
    }

    let text: String
    let cells: [CellMetric]

    static let empty = InsertPathLineBeforeCursor(text: "", cells: [])

    /// Returns how many terminal columns left of the cursor on the cursor row `token` begins.
    func anchorColumnOffset(for token: InsertPathCursorToken) -> Int {
        var remainingScalars = token.rawTerminalText.unicodeScalars.count
        guard remainingScalars > 0 else {
            return 0
        }
        var columns = 0
        for cell in cells.reversed() {
            guard remainingScalars > 0 else {
                break
            }
            if cell.isOnCursorRow {
                columns += cell.columnWidth
            }
            remainingScalars -= cell.scalarCount
        }
        return columns
    }
}

/// One selectable file or directory entry displayed in the Insert Path popover.
nonisolated struct InsertPathEntry: Identifiable, Equatable, Sendable {
    let id: String
    /// Display title shown in the row (e.g. `Packages`, `~/a.pdf`, `README.md`).
    let title: String
    /// Canonical absolute path on disk (no trailing slash unless `/`).
    let fullPath: String
    /// Path written into the input field on Tab/ghost completion (trailing `/` for directories).
    let completionPath: String
    /// Path injected into the terminal on Return (trailing `/` for directories, no trailing space).
    let insertPath: String
    let isDirectory: Bool
    let isRecent: Bool
    /// True when this row represents the directory already typed with a trailing `/` (e.g. `Packages/`).
    let isCurrentDirectory: Bool
    /// True when a leading `~` in `insertPath` intentionally refers to the home directory
    /// (as opposed to a literal file or folder named `~` or `~backup`).
    let usesTildeExpansion: Bool
    /// Highlighted match ranges inside `title` (when filtering).
    let matchRanges: [Range<String.Index>]
}

nonisolated struct InsertPathListResult: Equatable, Sendable {
    let entries: [InsertPathEntry]
    let allDirectoryNames: [String]?
    let errorMessage: String?
}

/// Pure, nonisolated token extraction, path resolution, completion, escaping, and directory listing
/// for Insert Path (⌃⌘I).
nonisolated enum InsertPathEngine {
    // MARK: - Cursor Token Extraction

    /// Extracts the path token immediately before the cursor from the logical line text up to the cursor.
    static func extractCursorToken(from lineBeforeCursor: String) -> InsertPathCursorToken {
        guard !lineBeforeCursor.isEmpty else {
            return .empty
        }

        var openQuote: InsertPathQuoteStyle = .none
        /// Non-`.none` only when the current token itself opened with a quote at a token boundary
        /// (e.g. `cat "My Doc`). Mid-token quotes (e.g. `cd ~/"My Doc`) keep `tokenQuoteStyle == .none`
        /// because `rawTerminalText` includes the opening quote and replaces it cleanly on commit.
        var tokenQuoteStyle: InsertPathQuoteStyle = .none
        var escaped = false
        var atTokenBoundary = true
        var previousWasSlash = false
        var tokenStart = lineBeforeCursor.startIndex
        var queryBuffer = ""
        queryBuffer.reserveCapacity(lineBeforeCursor.count)

        var index = lineBeforeCursor.startIndex
        while index < lineBeforeCursor.endIndex {
            let ch = lineBeforeCursor[index]
            let nextIndex = lineBeforeCursor.index(after: index)

            if escaped {
                queryBuffer.append(ch)
                escaped = false
                atTokenBoundary = false
                previousWasSlash = false
                index = nextIndex
                continue
            }

            switch openQuote {
            case .single:
                if ch == "'" {
                    openQuote = .none
                    if tokenQuoteStyle == .single {
                        tokenQuoteStyle = .none
                        tokenStart = nextIndex
                        queryBuffer.removeAll(keepingCapacity: true)
                        atTokenBoundary = true
                    } else {
                        atTokenBoundary = false
                    }
                    previousWasSlash = false
                } else {
                    queryBuffer.append(ch)
                    previousWasSlash = (ch == "/")
                }
            case .double:
                if ch == "\\" {
                    escaped = true
                } else if ch == "\"" {
                    openQuote = .none
                    if tokenQuoteStyle == .double {
                        tokenQuoteStyle = .none
                        tokenStart = nextIndex
                        queryBuffer.removeAll(keepingCapacity: true)
                        atTokenBoundary = true
                    } else {
                        atTokenBoundary = false
                    }
                    previousWasSlash = false
                } else {
                    queryBuffer.append(ch)
                    previousWasSlash = (ch == "/")
                }
            case .none:
                if ch == "\\" {
                    escaped = true
                    atTokenBoundary = false
                    previousWasSlash = false
                } else if ch == "\"", atTokenBoundary || previousWasSlash {
                    openQuote = .double
                    if atTokenBoundary {
                        tokenStart = nextIndex
                        queryBuffer.removeAll(keepingCapacity: true)
                        tokenQuoteStyle = .double
                    }
                    atTokenBoundary = false
                    previousWasSlash = false
                } else if ch == "'", atTokenBoundary || previousWasSlash {
                    openQuote = .single
                    if atTokenBoundary {
                        tokenStart = nextIndex
                        queryBuffer.removeAll(keepingCapacity: true)
                        tokenQuoteStyle = .single
                    }
                    atTokenBoundary = false
                    previousWasSlash = false
                } else if isUnquotedDelimiter(ch) {
                    tokenStart = nextIndex
                    queryBuffer.removeAll(keepingCapacity: true)
                    tokenQuoteStyle = .none
                    atTokenBoundary = true
                    previousWasSlash = false
                } else {
                    queryBuffer.append(ch)
                    atTokenBoundary = false
                    previousWasSlash = (ch == "/")
                }
            }

            index = nextIndex
        }

        if escaped {
            queryBuffer.append("\\")
        }

        // If an unbalanced quote spans a shell prompt terminator (e.g. "('dev) $ ls fo"),
        // treat the quote as belonging to the prompt and re-scan strictly after the prompt.
        if openQuote != .none {
            let quotedSlice = lineBeforeCursor[tokenStart...]
            if let promptEnd = lastPromptTerminatorEnd(in: quotedSlice) {
                return extractCursorToken(from: String(quotedSlice[promptEnd...]))
            }
        }

        let raw = String(lineBeforeCursor[tokenStart...])
        return InsertPathCursorToken(
            rawTerminalText: raw,
            query: queryBuffer,
            quoteStyle: tokenQuoteStyle
        )
    }

    private static func lastPromptTerminatorEnd(in text: Substring) -> Substring.Index? {
        let terminators = ["$ ", "% ", "# ", "> ", "❯ ", "➜ "]
        var best: Substring.Index?
        for terminator in terminators {
            if let range = text.range(of: terminator, options: .backwards) {
                if best == nil || range.upperBound > best! {
                    best = range.upperBound
                }
            }
        }
        return best
    }

    private static func isUnquotedDelimiter(_ ch: Character) -> Bool {
        switch ch {
        case " ", "\t", "\n", "\r",
             "=", ":", ";", "|", "&", "<", ">",
             "(", ")", "{", "}", "[", "]",
             ",", "`", "$":
            true
        default:
            false
        }
    }

    // MARK: - Path Formatting & Resolution

    static func normalizeDirectory(_ path: String?, fallback: String = NSHomeDirectory()) -> String {
        let candidate = (path?.isEmpty == false ? path! : fallback)
        let expanded = (candidate as NSString).expandingTildeInPath
        let standardized = (expanded as NSString).standardizingPath
        if standardized.count > 1, standardized.hasSuffix("/") {
            return String(standardized.dropLast())
        }
        return standardized
    }

    static func abbreviateWithTilde(_ path: String, homeDirectory: String = NSHomeDirectory()) -> String {
        let normalizedHome = normalizeDirectory(homeDirectory, fallback: homeDirectory)
        let normalizedPath = normalizeDirectory(path, fallback: path)
        if normalizedPath == normalizedHome {
            return "~"
        }
        let homePrefix = normalizedHome.hasSuffix("/") ? normalizedHome : normalizedHome + "/"
        if normalizedPath.hasPrefix(homePrefix) {
            return "~/" + String(normalizedPath.dropFirst(homePrefix.count))
        }
        return normalizedPath
    }

    static func placeholder(for workingDirectory: String, homeDirectory: String = NSHomeDirectory()) -> String {
        let abbreviated = abbreviateWithTilde(workingDirectory, homeDirectory: homeDirectory)
        return abbreviated.hasSuffix("/") ? abbreviated : abbreviated + "/"
    }

    static func resolveQuery(
        _ query: String,
        workingDirectory: String,
        homeDirectory: String = NSHomeDirectory()
    ) -> ResolvedInsertPathQuery {
        let cwd = normalizeDirectory(workingDirectory, fallback: homeDirectory)
        let home = normalizeDirectory(homeDirectory, fallback: homeDirectory)

        if query.isEmpty {
            return ResolvedInsertPathQuery(
                rawQuery: "",
                displayPrefix: "",
                searchDirectory: cwd,
                filterPrefix: "",
                workingDirectory: cwd,
                homeDirectory: home,
                hasTrailingSlash: false,
                showsGlobalRecents: true
            )
        }

        if query == "~" {
            return ResolvedInsertPathQuery(
                rawQuery: "~",
                displayPrefix: "~/",
                searchDirectory: home,
                filterPrefix: "",
                workingDirectory: cwd,
                homeDirectory: home,
                hasTrailingSlash: true,
                showsGlobalRecents: false
            )
        }

        let displayPrefix: String
        let filterPrefix: String
        let hasTrailingSlash = query.hasSuffix("/")

        if let lastSlash = query.lastIndex(of: "/") {
            let afterSlash = query.index(after: lastSlash)
            displayPrefix = String(query[..<afterSlash])
            filterPrefix = String(query[afterSlash...])
        } else {
            displayPrefix = ""
            filterPrefix = query
        }

        let searchDirectory: String
        if displayPrefix.isEmpty {
            searchDirectory = cwd
        } else {
            searchDirectory = expandDirectoryPrefix(displayPrefix, workingDirectory: cwd, homeDirectory: home)
        }

        return ResolvedInsertPathQuery(
            rawQuery: query,
            displayPrefix: displayPrefix,
            searchDirectory: searchDirectory,
            filterPrefix: filterPrefix,
            workingDirectory: cwd,
            homeDirectory: home,
            hasTrailingSlash: hasTrailingSlash,
            showsGlobalRecents: false
        )
    }

    private static func expandDirectoryPrefix(
        _ prefix: String,
        workingDirectory: String,
        homeDirectory: String
    ) -> String {
        let expanded: String
        if prefix == "~/" {
            expanded = homeDirectory
        } else if prefix.hasPrefix("~/") {
            let suffix = String(prefix.dropFirst(2))
            expanded = (homeDirectory as NSString).appendingPathComponent(suffix)
        } else if prefix.hasPrefix("~") {
            expanded = (prefix as NSString).expandingTildeInPath
        } else if prefix.hasPrefix("/") {
            expanded = prefix
        } else {
            expanded = (workingDirectory as NSString).appendingPathComponent(prefix)
        }
        let standardized = (expanded as NSString).standardizingPath
        if standardized.count > 1, standardized.hasSuffix("/") {
            return String(standardized.dropLast())
        }
        return standardized
    }

    // MARK: - Ghost Completion

    /// Returns the inline completion suffix displayed after `query` when `completionPath`
    /// begins with `query` (case-insensitively), or `nil` otherwise.
    static func ghostSuffix(query: String, completionPath: String?) -> String? {
        guard !query.isEmpty, let completionPath, completionPath.count > query.count else {
            return nil
        }
        let prefix = completionPath.prefix(query.count)
        guard prefix.compare(query, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame else {
            return nil
        }
        let suffix = String(completionPath.dropFirst(query.count))
        return suffix.isEmpty ? nil : suffix
    }

    // MARK: - Escaping & Terminal Payload

    /// True when a leading `~` prefix refers to a home directory (`~`, `~/…`, or `~user/…` for a
    /// resolvable user) rather than a literal filename starting with `~`.
    static func isTildeExpandedPrefix(_ path: String) -> Bool {
        guard path.hasPrefix("~") else {
            return false
        }
        if path == "~" || path.hasPrefix("~/") {
            return true
        }
        return (path as NSString).expandingTildeInPath.hasPrefix("/")
    }

    /// Backslash-escapes shell metacharacters while preserving leading tilde expansion (`~/…` and
    /// `~user/…`) only when `usesTildeExpansion` is true and unquoted. Inside open quotes (`"` or `'`),
    /// expands an intentional leading tilde prefix because shells do not perform tilde expansion
    /// inside quotes. Literal files/folders starting with `~` (e.g. `~` or `~backup`) are escaped
    /// as `\~` when unquoted so they never expand to `$HOME` or a named directory.
    static func escapePath(
        _ path: String,
        quoteStyle: InsertPathQuoteStyle,
        usesTildeExpansion: Bool = true,
        homeDirectory: String = NSHomeDirectory()
    ) -> String {
        let effectivePath: String
        if quoteStyle != .none, usesTildeExpansion, path.hasPrefix("~") {
            if path == "~" || path.hasPrefix("~/") {
                let normalizedHome = normalizeDirectory(homeDirectory, fallback: homeDirectory)
                if path == "~" {
                    effectivePath = normalizedHome
                } else {
                    let suffix = String(path.dropFirst(2))
                    let homeWithSlash = normalizedHome.hasSuffix("/") ? normalizedHome : normalizedHome + "/"
                    effectivePath = homeWithSlash + suffix
                }
            } else {
                let hadTrailingSlash = path.hasSuffix("/")
                let expanded = (path as NSString).expandingTildeInPath
                effectivePath = hadTrailingSlash && !expanded.hasSuffix("/") ? expanded + "/" : expanded
            }
        } else {
            effectivePath = path
        }

        switch quoteStyle {
        case .none:
            var result = ""
            result.reserveCapacity(effectivePath.count + 4)
            let startIndex = effectivePath.startIndex
            for index in effectivePath.indices {
                let ch = effectivePath[index]
                if index == startIndex, ch == "~" {
                    if usesTildeExpansion {
                        result.append(ch)
                        continue
                    }
                    result.append("\\")
                    result.append(ch)
                    continue
                }
                if needsBackslashEscape(ch) {
                    result.append("\\")
                }
                result.append(ch)
            }
            return result

        case .double:
            var result = ""
            result.reserveCapacity(effectivePath.count + 2)
            for ch in effectivePath {
                switch ch {
                case "\"", "\\", "$", "`":
                    result.append("\\")
                    result.append(ch)
                default:
                    result.append(ch)
                }
            }
            return result

        case .single:
            return effectivePath.replacingOccurrences(of: "'", with: "'\\''")
        }
    }

    private static func needsBackslashEscape(_ ch: Character) -> Bool {
        switch ch {
        case " ", "\t", "\n", "\r",
             "\\", "\"", "'", "`",
             "(", ")", "[", "]", "{", "}",
             "<", ">", "|", "&", ";",
             "$", "!", "*", "?", "#":
            true
        default:
            false
        }
    }

    /// Computes the minimal terminal byte sequence (DEL characters + remaining suffix)
    /// that transforms `token.rawTerminalText` on the cursor line into the escaped `chosenPath`.
    /// Sends one DEL per erasable unit rather than per scalar or per grapheme: zsh (with the
    /// `COMBINING_CHARS` option macOS sets in /etc/zshrc) and bash/readline erase a base character
    /// together with its combining marks, but erase each emoji of a multi-scalar sequence separately.
    static func insertionPayload(
        chosenPath: String,
        replacing token: InsertPathCursorToken,
        usesTildeExpansion: Bool = true,
        homeDirectory: String = NSHomeDirectory()
    ) -> String {
        let escaped = escapePath(
            chosenPath,
            quoteStyle: token.quoteStyle,
            usesTildeExpansion: usesTildeExpansion,
            homeDirectory: homeDirectory
        )
        let rawScalars = Array(token.rawTerminalText.unicodeScalars)
        let targetScalars = Array(escaped.unicodeScalars)
        var common = 0
        let limit = min(rawScalars.count, targetScalars.count)
        while common < limit, rawScalars[common] == targetScalars[common] {
            common += 1
        }
        // Never split a base character from its marks: the shell cannot erase a mark on its own.
        while common > 0,
              (common < rawScalars.count && isErasedWithPreviousScalar(rawScalars[common]))
                || (common < targetScalars.count && isErasedWithPreviousScalar(targetScalars[common])) {
            common -= 1
        }
        let deleteCount = rawScalars[common...].count { !isErasedWithPreviousScalar($0) }
        let deletes = deleteCount > 0 ? String(repeating: "\u{7f}", count: deleteCount) : ""
        let suffix = String(String.UnicodeScalarView(targetScalars.dropFirst(common)))
        return deletes + suffix
    }

    /// True for scalars a shell line editor erases together with the preceding character.
    /// Combining marks behave this way in both zsh and bash. The shells disagree on ZWJ and
    /// conjoining Hangul vowels/finals (bash joins them, zsh does not); they are treated as joined
    /// so a mismatch leaves a stray character instead of erasing text in front of the token.
    private static func isErasedWithPreviousScalar(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .nonspacingMark, .spacingMark, .enclosingMark:
            return true
        default:
            break
        }
        switch scalar.value {
        case 0x200D, 0x1160...0x11FF, 0xD7B0...0xD7FF:
            return true
        default:
            return false
        }
    }

    // MARK: - Filesystem Listing & Ranking

    /// Runs off the main thread to enumerate `resolved.searchDirectory`, merge recents, and filter/rank rows.
    static func listItems(
        resolved: ResolvedInsertPathQuery,
        recentPaths: [String],
        showsRecentPaths: Bool,
        cachedDirectoryNames: [String]?,
        limit: Int = 200
    ) -> InsertPathListResult {
        let fm = FileManager.default
        let recentOrder: [String: Int] = showsRecentPaths
            ? Dictionary(
                recentPaths.enumerated().map { ($0.element, $0.offset) },
                uniquingKeysWith: { first, _ in first }
            )
            : [:]

        // Validate search directory existence & permissions before reading contents.
        var searchIsDir: ObjCBool = false
        let searchExists = fm.fileExists(atPath: resolved.searchDirectory, isDirectory: &searchIsDir)
        if !searchExists || !searchIsDir.boolValue {
            return InsertPathListResult(
                entries: [],
                allDirectoryNames: nil,
                errorMessage: emptyMessage(for: resolved.rawQuery)
            )
        }

        let allNames: [String]
        if let cachedDirectoryNames {
            allNames = cachedDirectoryNames
        } else {
            do {
                allNames = try fm.contentsOfDirectory(atPath: resolved.searchDirectory)
            } catch {
                let nsError = error as NSError
                let message: String
                if nsError.domain == NSCocoaErrorDomain && nsError.code == NSFileReadNoPermissionError
                    || nsError.domain == NSPOSIXErrorDomain && nsError.code == Int(EACCES) {
                    message = "You don’t have permission to view this folder"
                } else {
                    message = "Couldn’t load this folder (\(error.localizedDescription))"
                }
                return InsertPathListResult(
                    entries: [],
                    allDirectoryNames: nil,
                    errorMessage: message
                )
            }
        }

        var entries: [InsertPathEntry] = []
        var seenFullPaths = Set<String>()

        // 1. When query ends with `/` (or is `~`), include the queried directory itself as row 0
        //    so Return inserts the folder path directly (matching Rex).
        if resolved.hasTrailingSlash && resolved.filterPrefix.isEmpty {
            let canonical = resolved.searchDirectory
            let title: String
            if canonical == "/" {
                title = "/"
            } else if canonical == resolved.homeDirectory, resolved.displayPrefix == "~/" {
                title = "~"
            } else {
                title = URL(fileURLWithPath: canonical).lastPathComponent
            }
            let completion = resolved.displayPrefix
            entries.append(InsertPathEntry(
                id: "current.\(canonical)",
                title: title,
                fullPath: canonical,
                completionPath: completion,
                insertPath: completion,
                isDirectory: true,
                isRecent: recentOrder[canonical] != nil,
                isCurrentDirectory: true,
                usesTildeExpansion: isTildeExpandedPrefix(resolved.displayPrefix),
                matchRanges: []
            ))
            seenFullPaths.insert(canonical)
        }

        // 2. When query is empty and recents are enabled, list all existing recent paths first in MRU order.
        if resolved.showsGlobalRecents && showsRecentPaths {
            for recentPath in recentPaths {
                guard !seenFullPaths.contains(recentPath) else {
                    continue
                }
                let stat = statPath(recentPath, fileManager: fm)
                guard stat.exists else {
                    continue
                }
                let wdPrefix = resolved.workingDirectory.hasSuffix("/")
                    ? resolved.workingDirectory
                    : resolved.workingDirectory + "/"
                let title: String
                let insertPath: String
                let usesTilde: Bool
                if recentPath.hasPrefix(wdPrefix) {
                    let relative = String(recentPath.dropFirst(wdPrefix.count))
                    title = relative
                    insertPath = stat.isDirectory && !relative.hasSuffix("/") ? relative + "/" : relative
                    usesTilde = false
                } else {
                    let abbreviated = abbreviateWithTilde(recentPath, homeDirectory: resolved.homeDirectory)
                    title = abbreviated
                    insertPath = stat.isDirectory && !abbreviated.hasSuffix("/") ? abbreviated + "/" : abbreviated
                    usesTilde = abbreviated == "~" || abbreviated.hasPrefix("~/")
                }
                entries.append(InsertPathEntry(
                    id: "recent.\(recentPath)",
                    title: title,
                    fullPath: recentPath,
                    completionPath: !usesTilde && insertPath.hasPrefix("~") ? "./" + insertPath : insertPath,
                    insertPath: insertPath,
                    isDirectory: stat.isDirectory,
                    isRecent: true,
                    isCurrentDirectory: false,
                    usesTildeExpansion: usesTilde,
                    matchRanges: []
                ))
                seenFullPaths.insert(recentPath)
                if entries.count >= limit {
                    return InsertPathListResult(entries: entries, allDirectoryNames: allNames, errorMessage: nil)
                }
            }
        }

        // 3. Filter directory children BEFORE stat-ing to stay responsive in huge directories.
        let showHidden = resolved.filterPrefix.hasPrefix(".")
        struct Candidate {
            let name: String
            let fullPath: String
            let isPrefixMatch: Bool
            let recentRank: Int?
            let score: Int
            let matchRanges: [Range<String.Index>]
        }

        var candidates: [Candidate] = []
        candidates.reserveCapacity(min(allNames.count, limit * 2))

        for name in allNames {
            guard showHidden || !name.hasPrefix(".") else {
                continue
            }
            let fullPath = normalizedChildPath(parent: resolved.searchDirectory, child: name)
            guard !seenFullPaths.contains(fullPath) else {
                continue
            }
            let recentRank = recentOrder[fullPath]
            if resolved.filterPrefix.isEmpty {
                candidates.append(Candidate(
                    name: name,
                    fullPath: fullPath,
                    isPrefixMatch: false,
                    recentRank: recentRank,
                    score: 0,
                    matchRanges: []
                ))
            } else if let match = CommandPaletteSearch.match(query: resolved.filterPrefix, title: name) {
                let isPrefix = name.range(
                    of: resolved.filterPrefix,
                    options: [.caseInsensitive, .diacriticInsensitive, .anchored]
                ) != nil
                candidates.append(Candidate(
                    name: name,
                    fullPath: fullPath,
                    isPrefixMatch: isPrefix,
                    recentRank: recentRank,
                    score: match.score,
                    matchRanges: match.titleRanges
                ))
            }
        }

        if resolved.filterPrefix.isEmpty {
            candidates.sort { lhs, rhs in
                switch (lhs.recentRank, rhs.recentRank) {
                case (let l?, let r?):
                    return l < r
                case (.some, .none):
                    return true
                case (.none, .some):
                    return false
                case (.none, .none):
                    return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
                }
            }
        } else {
            candidates.sort { lhs, rhs in
                if lhs.isPrefixMatch != rhs.isPrefixMatch {
                    return lhs.isPrefixMatch
                }
                switch (lhs.recentRank, rhs.recentRank) {
                case (let l?, let r?) where l != r:
                    return l < r
                case (.some, .none):
                    return true
                case (.none, .some):
                    return false
                default:
                    break
                }
                if lhs.score != rhs.score {
                    return lhs.score > rhs.score
                }
                return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
            }
        }

        let prefixUsesTilde = isTildeExpandedPrefix(resolved.displayPrefix)
        for candidate in candidates {
            if entries.count >= limit {
                break
            }
            let stat = statPath(candidate.fullPath, fileManager: fm)
            guard stat.exists else {
                continue
            }
            let basePath = resolved.displayPrefix + candidate.name
            let insertPath = stat.isDirectory ? basePath + "/" : basePath
            // A cwd entry literally named `~…` would turn into a home/user query once it is
            // completed into the field (Tab, Right Arrow), so anchor its completion with `./`.
            let completion = resolved.displayPrefix.isEmpty && candidate.name.hasPrefix("~")
                ? "./" + insertPath
                : insertPath
            entries.append(InsertPathEntry(
                id: "entry.\(candidate.fullPath)",
                title: candidate.name,
                fullPath: candidate.fullPath,
                completionPath: completion,
                insertPath: insertPath,
                isDirectory: stat.isDirectory,
                isRecent: candidate.recentRank != nil,
                isCurrentDirectory: false,
                usesTildeExpansion: prefixUsesTilde,
                matchRanges: candidate.matchRanges
            ))
            seenFullPaths.insert(candidate.fullPath)
        }

        let errorMessage: String? = entries.isEmpty ? emptyMessage(for: resolved.rawQuery) : nil
        return InsertPathListResult(
            entries: entries,
            allDirectoryNames: allNames,
            errorMessage: errorMessage
        )
    }

    /// Checks whether `path` exists (following symlinks for directory detection, and falling back
    /// to `lstat` so dangling symlinks still appear as files).
    private static func statPath(_ path: String, fileManager: FileManager) -> (exists: Bool, isDirectory: Bool) {
        var isDir: ObjCBool = false
        if fileManager.fileExists(atPath: path, isDirectory: &isDir) {
            return (true, isDir.boolValue)
        }
        var linkStat = stat()
        if lstat(path, &linkStat) == 0 {
            return (true, false)
        }
        return (false, false)
    }

    private static func normalizedChildPath(parent: String, child: String) -> String {
        let joined = (parent as NSString).appendingPathComponent(child)
        if joined.count > 1, joined.hasSuffix("/") {
            return String(joined.dropLast())
        }
        return joined
    }

    private static func emptyMessage(for query: String) -> String {
        if query.isEmpty {
            return "This folder is empty"
        }
        return "Nothing named “\(query)”"
    }
}
