import AppKit
import Foundation
import SwiftTerm
import Testing
@testable import Tecolot

// MARK: - Token Extraction, Completion & Escaping

struct InsertPathEngineTests {
    @Test func extractsCursorTokenAcrossDelimitersAndQuotes() {
        #expect(InsertPathEngine.extractCursorToken(from: "armpro$ Packa") == InsertPathCursorToken(
            rawTerminalText: "Packa",
            query: "Packa",
            quoteStyle: .none
        ))

        #expect(InsertPathEngine.extractCursorToken(from: "echo ") == .empty)

        #expect(InsertPathEngine.extractCursorToken(from: "echo ~/cvs/tecolot/READ") == InsertPathCursorToken(
            rawTerminalText: "~/cvs/tecolot/READ",
            query: "~/cvs/tecolot/READ",
            quoteStyle: .none
        ))

        #expect(InsertPathEngine.extractCursorToken(from: "echo --file=Packa") == InsertPathCursorToken(
            rawTerminalText: "Packa",
            query: "Packa",
            quoteStyle: .none
        ))

        #expect(InsertPathEngine.extractCursorToken(from: "PATH=/usr/bin:/usr/lo") == InsertPathCursorToken(
            rawTerminalText: "/usr/lo",
            query: "/usr/lo",
            quoteStyle: .none
        ))

        #expect(InsertPathEngine.extractCursorToken(from: "echo \"Packa") == InsertPathCursorToken(
            rawTerminalText: "Packa",
            query: "Packa",
            quoteStyle: .double
        ))

        #expect(InsertPathEngine.extractCursorToken(from: "echo \"my dir/Packa") == InsertPathCursorToken(
            rawTerminalText: "my dir/Packa",
            query: "my dir/Packa",
            quoteStyle: .double
        ))

        #expect(InsertPathEngine.extractCursorToken(from: "echo 'my dir/file") == InsertPathCursorToken(
            rawTerminalText: "my dir/file",
            query: "my dir/file",
            quoteStyle: .single
        ))

        #expect(InsertPathEngine.extractCursorToken(from: "echo \"hello\" Packa") == InsertPathCursorToken(
            rawTerminalText: "Packa",
            query: "Packa",
            quoteStyle: .none
        ))

        #expect(InsertPathEngine.extractCursorToken(from: "echo ~/Xogot\\ Slides") == InsertPathCursorToken(
            rawTerminalText: "~/Xogot\\ Slides",
            query: "~/Xogot Slides",
            quoteStyle: .none
        ))

        // Unbalanced apostrophe in prompt hostname must never swallow the command line.
        #expect(InsertPathEngine.extractCursorToken(from: "Miguel's-Mac:~ miguel$ ls fo") == InsertPathCursorToken(
            rawTerminalText: "fo",
            query: "fo",
            quoteStyle: .none
        ))

        // Unbalanced apostrophe in prompt still allows a real open quote in the command.
        #expect(InsertPathEngine.extractCursorToken(from: "Miguel's-Mac:~ miguel$ echo \"my dir/Packa") == InsertPathCursorToken(
            rawTerminalText: "my dir/Packa",
            query: "my dir/Packa",
            quoteStyle: .double
        ))

        // Delimiter-preceded unbalanced quote inside a prompt stops at the prompt terminator.
        #expect(InsertPathEngine.extractCursorToken(from: "('dev) $ ls fo") == InsertPathCursorToken(
            rawTerminalText: "fo",
            query: "fo",
            quoteStyle: .none
        ))

        // Mid-word double quote in a prompt (e.g. inch mark) does not open a quoted span.
        #expect(InsertPathEngine.extractCursorToken(from: "5\" display> ls fo") == InsertPathCursorToken(
            rawTerminalText: "fo",
            query: "fo",
            quoteStyle: .none
        ))

        // Mid-token quotes (`cd ~/"My Doc`, `cd ~/'My Doc`) keep the full path prefix and strip the quote from query.
        let midDouble = InsertPathEngine.extractCursorToken(from: "Miguel's-Mac:~ miguel$ cd ~/\"My Doc")
        #expect(midDouble == InsertPathCursorToken(
            rawTerminalText: "~/\"My Doc",
            query: "~/My Doc",
            quoteStyle: .none
        ))
        #expect(
            InsertPathEngine.insertionPayload(chosenPath: "~/My Documents/", replacing: midDouble, usesTildeExpansion: true)
                == String(repeating: "\u{7f}", count: 7) + "My\\ Documents/"
        )

        let midSingle = InsertPathEngine.extractCursorToken(from: "cd ~/'My Doc")
        #expect(midSingle == InsertPathCursorToken(
            rawTerminalText: "~/'My Doc",
            query: "~/My Doc",
            quoteStyle: .none
        ))
        #expect(
            InsertPathEngine.insertionPayload(chosenPath: "~/My Documents/", replacing: midSingle, usesTildeExpansion: true)
                == String(repeating: "\u{7f}", count: 7) + "My\\ Documents/"
        )

        // Closed mid-token quoted segment followed by more path characters stays one token.
        #expect(InsertPathEngine.extractCursorToken(from: "cd ~/\"My Dir\"/sub") == InsertPathCursorToken(
            rawTerminalText: "~/\"My Dir\"/sub",
            query: "~/My Dir/sub",
            quoteStyle: .none
        ))
    }

    @Test func computesGhostSuffixOnlyForCaseInsensitivePrefixMatches() {
        #expect(InsertPathEngine.ghostSuffix(query: "Packa", completionPath: "Packages/") == "ges/")
        #expect(InsertPathEngine.ghostSuffix(query: "packa", completionPath: "Packages/") == "ges/")
        #expect(InsertPathEngine.ghostSuffix(query: "spec", completionPath: "spec-program-detection.md") == "-program-detection.md")
        #expect(InsertPathEngine.ghostSuffix(query: "spec", completionPath: "tab-bar-spec.md") == nil)
        #expect(InsertPathEngine.ghostSuffix(query: "Packages/", completionPath: "Packages/") == nil)
        #expect(InsertPathEngine.ghostSuffix(query: "", completionPath: "Packages/") == nil)
    }

    @Test func computesMinimalInsertionPayloadsAndShellEscaping() {
        let packaToken = InsertPathCursorToken(rawTerminalText: "Packa", query: "Packa", quoteStyle: .none)
        #expect(InsertPathEngine.insertionPayload(chosenPath: "Packages/", replacing: packaToken) == "ges/")
        #expect(InsertPathEngine.insertionPayload(chosenPath: "commands", replacing: packaToken) == "\u{7f}\u{7f}\u{7f}\u{7f}\u{7f}commands")

        let tildeToken = InsertPathCursorToken(rawTerminalText: "~/", query: "~/", quoteStyle: .none)
        #expect(
            InsertPathEngine.insertionPayload(chosenPath: "~/Xogot Slides Background.png", replacing: tildeToken)
                == "Xogot\\ Slides\\ Background.png"
        )

        #expect(
            InsertPathEngine.escapePath("~/#new-rules.md#", quoteStyle: .none)
                == "~/\\#new-rules.md\\#"
        )

        let doubleQuoted = InsertPathCursorToken(rawTerminalText: "my ", query: "my ", quoteStyle: .double)
        #expect(
            InsertPathEngine.insertionPayload(chosenPath: "my dir/file.txt", replacing: doubleQuoted)
                == "dir/file.txt"
        )

        let singleQuoted = InsertPathCursorToken(rawTerminalText: "", query: "", quoteStyle: .single)
        #expect(
            InsertPathEngine.insertionPayload(chosenPath: "it's a file.txt", replacing: singleQuoted)
                == "it'\\''s a file.txt"
        )

        // Literal `~` directory or `~backup` file must be escaped when not a home-directory prefix.
        #expect(
            InsertPathEngine.escapePath("~/", quoteStyle: .none, usesTildeExpansion: false)
                == "\\~/"
        )
        #expect(
            InsertPathEngine.escapePath("~backup", quoteStyle: .none, usesTildeExpansion: false)
                == "\\~backup"
        )
        // Intentional home-directory prefix (`~/` and `~user/`) stays unescaped when unquoted.
        #expect(
            InsertPathEngine.escapePath("~/a.pdf", quoteStyle: .none, usesTildeExpansion: true)
                == "~/a.pdf"
        )
        #expect(
            InsertPathEngine.escapePath("~root/Library", quoteStyle: .none, usesTildeExpansion: true)
                == "~root/Library"
        )
        #expect(InsertPathEngine.isTildeExpandedPrefix("~root/"))
        #expect(!InsertPathEngine.isTildeExpandedPrefix("~definitely_not_a_real_user_xyz/"))
        // Inside open quotes, intentional `~/` and `~user/` expand to absolute paths since shells don't expand `~` there.
        #expect(
            InsertPathEngine.escapePath("~/a.pdf", quoteStyle: .double, usesTildeExpansion: true, homeDirectory: "/Users/miguel")
                == "/Users/miguel/a.pdf"
        )
        #expect(
            InsertPathEngine.escapePath("~/a.pdf", quoteStyle: .single, usesTildeExpansion: true, homeDirectory: "/Users/miguel")
                == "/Users/miguel/a.pdf"
        )
        #expect(
            InsertPathEngine.escapePath("~root/foo", quoteStyle: .double, usesTildeExpansion: true)
                .hasPrefix("/")
        )
        #expect(
            InsertPathEngine.escapePath("~/", quoteStyle: .double, usesTildeExpansion: false, homeDirectory: "/Users/miguel")
                == "~/"
        )

        // One DEL per erasable unit: a combining mark is erased together with its base character.
        let decomposedToken = InsertPathCursorToken(rawTerminalText: "cafe\u{0301}/re", query: "cafe\u{0301}/re", quoteStyle: .none)
        let decomposedPayload = InsertPathEngine.insertionPayload(
            chosenPath: "Caf\u{00e9}/README.md",
            replacing: decomposedToken,
            usesTildeExpansion: false
        )
        // "cafe\u{0301}/re" is 8 scalars but 7 erasable units (the acute goes with its `e`) -> 7 DELs.
        #expect(decomposedPayload == String(repeating: "\u{7f}", count: 7) + "Caf\u{00e9}/README.md")

        // The shared prefix never ends between a base character and its mark.
        let markToken = InsertPathCursorToken(rawTerminalText: "cafe\u{0301}", query: "cafe\u{0301}", quoteStyle: .none)
        #expect(InsertPathEngine.insertionPayload(chosenPath: "cafe/", replacing: markToken) == "\u{7f}e/")
        let plainToken = InsertPathCursorToken(rawTerminalText: "cafe", query: "cafe", quoteStyle: .none)
        #expect(InsertPathEngine.insertionPayload(chosenPath: "cafe\u{0301}/", replacing: plainToken) == "\u{7f}e\u{0301}/")

        // Each emoji of a modifier or flag sequence is erased by its own DEL.
        let emojiToken = InsertPathCursorToken(rawTerminalText: "\u{1F44D}\u{1F3FD}", query: "\u{1F44D}\u{1F3FD}", quoteStyle: .none)
        #expect(InsertPathEngine.insertionPayload(chosenPath: "x", replacing: emojiToken) == "\u{7f}\u{7f}x")
    }

    @Test func extractsLineBeforeCursorPreservingTrailingSpacesWrappedRowsAndCellWidths() {
        let makeRow: (Int, String, Bool) -> TerminalContentRowSnapshot = { absRow, text, wrapped in
            let cells = text.map { ch in
                TerminalCellSnapshot(text: String(ch), width: 1, attribute: Attribute.empty)
            }
            return TerminalContentRowSnapshot(absoluteRow: absRow, cells: cells, isWrapped: wrapped)
        }

        let inputState = TerminalInputStateSnapshot(
            dimensions: TerminalDimensions(cols: 20, rows: 4),
            isAlternateBuffer: false,
            applicationCursor: false,
            applicationKeypad: false,
            bracketedPasteMode: false,
            mouseMode: .off,
            keyboardEnhancementFlags: [],
            focusReportingEnabled: false
        )

        // Trailing space immediately before cursor must be preserved.
        let spacedSnapshot = TerminalContentSnapshot(
            inputState: inputState,
            capturedRange: 0..<1,
            liveTopRow: 0,
            rows: [makeRow(0, "$ echo    ", false)],
            cursorRow: 0,
            cursorColumn: 7
        )
        let spacedLine = TerminalSessionController.lineBeforeCursor(from: spacedSnapshot)
        #expect(spacedLine.text == "$ echo ")
        #expect(InsertPathEngine.extractCursorToken(from: spacedLine.text) == .empty)

        // Wrapped line joins previous row seamlessly and clamps anchor column offset to cursor row.
        let wrappedSnapshot = TerminalContentSnapshot(
            inputState: inputState,
            capturedRange: 0..<2,
            liveTopRow: 0,
            rows: [
                makeRow(0, "$ cat ~/very/long/pa", false),
                makeRow(1, "th/Packa            ", true)
            ],
            cursorRow: 1,
            cursorColumn: 8
        )
        let wrappedLine = TerminalSessionController.lineBeforeCursor(from: wrappedSnapshot)
        #expect(wrappedLine.text == "$ cat ~/very/long/path/Packa")
        let wrappedToken = InsertPathEngine.extractCursorToken(from: wrappedLine.text)
        #expect(wrappedToken.query == "~/very/long/path/Packa")
        #expect(wrappedLine.anchorColumnOffset(for: wrappedToken) == 8)

        // Wide CJK cells (width 2 + spacer width 0) produce exact cell column offsets.
        let cjkCells: [TerminalCellSnapshot] = [
            TerminalCellSnapshot(text: "$", width: 1, attribute: .empty),
            TerminalCellSnapshot(text: " ", width: 1, attribute: .empty),
            TerminalCellSnapshot(text: "日", width: 2, attribute: .empty),
            TerminalCellSnapshot(text: "", width: 0, attribute: .empty),
            TerminalCellSnapshot(text: "本", width: 2, attribute: .empty),
            TerminalCellSnapshot(text: "", width: 0, attribute: .empty),
            TerminalCellSnapshot(text: "語", width: 2, attribute: .empty),
            TerminalCellSnapshot(text: "", width: 0, attribute: .empty)
        ]
        let cjkSnapshot = TerminalContentSnapshot(
            inputState: inputState,
            capturedRange: 0..<1,
            liveTopRow: 0,
            rows: [TerminalContentRowSnapshot(absoluteRow: 0, cells: cjkCells, isWrapped: false)],
            cursorRow: 0,
            cursorColumn: 8
        )
        let cjkLine = TerminalSessionController.lineBeforeCursor(from: cjkSnapshot)
        let cjkToken = InsertPathEngine.extractCursorToken(from: cjkLine.text)
        #expect(cjkToken.rawTerminalText == "日本語")
        #expect(cjkLine.anchorColumnOffset(for: cjkToken) == 6)
    }
}

// MARK: - History Persistence

@MainActor
struct InsertPathHistoryTests {
    @Test func recordsDeduplicatesNormalizesAndRemovesRecents() {
        let suite = "InsertPathHistoryTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let history = InsertPathHistory(defaults: defaults)
        #expect(history.showsRecentPaths)
        #expect(history.paths.isEmpty)

        history.record("/tmp/alpha/")
        history.record("/tmp/beta")
        history.record("/tmp/alpha")

        #expect(history.paths == ["/tmp/alpha", "/tmp/beta"])
        #expect(history.contains("/tmp/alpha/"))

        #expect(history.remove("/tmp/alpha"))
        #expect(history.paths == ["/tmp/beta"])
        #expect(!history.remove("/tmp/missing"))
    }
}

// MARK: - Model, Recents, Completion & Right-Arrow Folder Navigation

@MainActor
@Suite(.serialized)
struct InsertPathModelTests {
    private func makeTempTree() throws -> (root: URL, externalFile: URL, defaults: UserDefaults, suite: String) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("InsertPathTests-\(UUID().uuidString)", isDirectory: true)
        let fm = FileManager.default
        try fm.createDirectory(at: root.appendingPathComponent("Packages/TecolotSession/Sources"), withIntermediateDirectories: true)
        try fm.createDirectory(at: root.appendingPathComponent("EmptyDir"), withIntermediateDirectories: true)
        try Data("hello".utf8).write(to: root.appendingPathComponent("Packages/TecolotSession/Sources/File.swift"))
        try Data("a".utf8).write(to: root.appendingPathComponent("alpha.md"))
        try Data("b".utf8).write(to: root.appendingPathComponent("beta-spec.md"))
        try Data("c".utf8).write(to: root.appendingPathComponent("spec-guide.md"))
        try Data("h".utf8).write(to: root.appendingPathComponent(".hidden"))

        let externalDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("InsertPathExternal-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: externalDir, withIntermediateDirectories: true)
        let externalFile = externalDir.appendingPathComponent("notes.pdf")
        try Data("pdf".utf8).write(to: externalFile)

        let suite = "InsertPathModelTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        return (root, externalFile, defaults, suite)
    }

    @Test func listsRecentsFirstThenDirectoryAndSupportsCmdDeleteRemoval() async throws {
        let fixture = try makeTempTree()
        defer {
            try? FileManager.default.removeItem(at: fixture.root)
            try? FileManager.default.removeItem(at: fixture.externalFile.deletingLastPathComponent())
            fixture.defaults.removePersistentDomain(forName: fixture.suite)
        }

        let history = InsertPathHistory(defaults: fixture.defaults)
        let packagesPath = fixture.root.appendingPathComponent("Packages").path
        let nestedPath = fixture.root.appendingPathComponent("Packages/TecolotSession").path
        history.record(fixture.externalFile.path)
        history.record(nestedPath)
        history.record(packagesPath)

        let model = InsertPathModel(
            workingDirectory: fixture.root.path,
            cursorToken: .empty,
            history: history,
            homeDirectory: fixture.externalFile.deletingLastPathComponent().path
        )
        model.start()
        await model.waitForLoad()

        // Recents appear first without duplicating Packages in the directory listing below.
        // Recents inside the working directory display relative paths; external recents use ~.
        #expect(model.entries.count >= 6)
        #expect(model.entries[0].title == "Packages")
        #expect(model.entries[0].isRecent)
        #expect(model.entries[1].title == "Packages/TecolotSession")
        #expect(model.entries[1].isRecent)
        #expect(model.entries[2].title == "~/notes.pdf")
        #expect(model.entries[2].isRecent)
        #expect(model.entries.filter { $0.title == "Packages" }.count == 1)
        // Dotfiles are hidden when query doesn't start with "."
        #expect(!model.entries.contains { $0.title == ".hidden" })

        // ⌘⌫ removes the selected recent entry from history and keeps the popover open.
        #expect(model.removeSelectedFromRecents())
        await model.waitForLoad()
        #expect(!history.contains(packagesPath))
        #expect(model.entries[0].title == "Packages/TecolotSession")
        #expect(model.entries[0].isRecent)

        // Removing a non-recent entry returns false.
        let alphaIndex = try #require(model.entries.firstIndex { $0.title == "alpha.md" })
        model.moveSelection(by: alphaIndex)
        #expect(model.selectedEntry?.title == "alpha.md")
        #expect(!model.removeSelectedFromRecents())
    }

    @Test func rightArrowNavigatesDownFoldersAndRespectsCaretPosition() async throws {
        let fixture = try makeTempTree()
        defer {
            try? FileManager.default.removeItem(at: fixture.root)
            try? FileManager.default.removeItem(at: fixture.externalFile.deletingLastPathComponent())
            fixture.defaults.removePersistentDomain(forName: fixture.suite)
        }

        let history = InsertPathHistory(defaults: fixture.defaults)
        let token = InsertPathCursorToken(rawTerminalText: "Packa", query: "Packa", quoteStyle: .none)
        let model = InsertPathModel(
            workingDirectory: fixture.root.path,
            cursorToken: token,
            history: history
        )
        model.start()
        await model.waitForLoad()

        #expect(model.selectedEntry?.title == "Packages")
        #expect(model.ghostSuffix == "ges/")

        // When caret is NOT at end, Right Arrow must NOT navigate into the folder.
        model.setCaretAtEnd(false)
        #expect(model.ghostSuffix == nil)
        #expect(!model.navigateRightIntoFolder())

        // Restoring caret to end enables ghost completion and Right Arrow drilling.
        model.setCaretAtEnd(true)
        #expect(model.ghostSuffix == "ges/")
        #expect(model.navigateRightIntoFolder())
        await model.waitForLoad()

        // Navigated into Packages/ and auto-selected first child TecolotSession.
        #expect(model.query == "Packages/")
        #expect(model.entries.first?.isCurrentDirectory == true)
        #expect(model.selectedEntry?.title == "TecolotSession")

        // Pressing Right Arrow again drills into Packages/TecolotSession/.
        #expect(model.navigateRightIntoFolder())
        await model.waitForLoad()
        #expect(model.query == "Packages/TecolotSession/")
        #expect(model.selectedEntry?.title == "Sources")

        // Pressing Right Arrow a third time drills into Packages/TecolotSession/Sources/ and selects File.swift.
        #expect(model.navigateRightIntoFolder())
        await model.waitForLoad()
        #expect(model.query == "Packages/TecolotSession/Sources/")
        #expect(model.selectedEntry?.title == "File.swift")

        // Right Arrow on a regular file is a no-op (returns false).
        #expect(!model.navigateRightIntoFolder())

        // Committing injects the completion delta replacing "Packa".
        var committedPayload: String?
        model.onCommit = { committedPayload = $0 }
        model.commitSelection()
        #expect(committedPayload == "ges/TecolotSession/Sources/File.swift")
    }

    @Test func tabCompletesFolderAndKeepsFolderSelfSelected() async throws {
        let fixture = try makeTempTree()
        defer {
            try? FileManager.default.removeItem(at: fixture.root)
            try? FileManager.default.removeItem(at: fixture.externalFile.deletingLastPathComponent())
            fixture.defaults.removePersistentDomain(forName: fixture.suite)
        }

        let model = InsertPathModel(
            workingDirectory: fixture.root.path,
            cursorToken: .empty,
            history: InsertPathHistory(defaults: fixture.defaults)
        )
        model.start()
        await model.waitForLoad()

        model.updateQueryFromTyping("Packa")
        await model.waitForLoad()
        #expect(model.ghostSuffix == "ges/")

        #expect(model.tabComplete())
        await model.waitForLoad()

        // Matches Rex: Tab completes to "Packages/" with Packages itself selected at row 0.
        #expect(model.query == "Packages/")
        #expect(model.selectedEntry?.isCurrentDirectory == true)
        #expect(model.selectedEntry?.insertPath == "Packages/")
    }

    @Test func filtersSubstringMatchesRevealsDotfilesAndHandlesMissingNames() async throws {
        let fixture = try makeTempTree()
        defer {
            try? FileManager.default.removeItem(at: fixture.root)
            try? FileManager.default.removeItem(at: fixture.externalFile.deletingLastPathComponent())
            fixture.defaults.removePersistentDomain(forName: fixture.suite)
        }

        let model = InsertPathModel(
            workingDirectory: fixture.root.path,
            cursorToken: .empty,
            history: InsertPathHistory(defaults: fixture.defaults)
        )
        model.start()
        await model.waitForLoad()

        // Prefix match ranks above mid-string match and provides ghost completion.
        model.updateQueryFromTyping("spec")
        await model.waitForLoad()
        #expect(model.entries.map(\.title) == ["spec-guide.md", "beta-spec.md"])
        #expect(model.ghostSuffix == "-guide.md")

        // Moving to mid-string match clears ghost completion.
        model.moveSelection(by: 1)
        #expect(model.selectedEntry?.title == "beta-spec.md")
        #expect(model.ghostSuffix == nil)

        // Typing leading dot reveals hidden files.
        model.updateQueryFromTyping(".h")
        await model.waitForLoad()
        #expect(model.entries.map(\.title) == [".hidden"])

        // Unmatched query displays Rex-style message and commits literal typed text on Return.
        model.updateQueryFromTyping("does-not-exist")
        await model.waitForLoad()
        #expect(model.entries.isEmpty)
        #expect(model.statusMessage == "Nothing named “does-not-exist”")

        var committed: String?
        model.onCommit = { committed = $0 }
        model.commitSelection()
        #expect(committed == "does-not-exist")
    }

    @Test func hidesRecentsWhenPreferenceIsOff() async throws {
        let fixture = try makeTempTree()
        defer {
            try? FileManager.default.removeItem(at: fixture.root)
            try? FileManager.default.removeItem(at: fixture.externalFile.deletingLastPathComponent())
            fixture.defaults.removePersistentDomain(forName: fixture.suite)
        }

        let history = InsertPathHistory(defaults: fixture.defaults)
        history.record(fixture.externalFile.path)
        history.showsRecentPaths = false

        let model = InsertPathModel(
            workingDirectory: fixture.root.path,
            cursorToken: .empty,
            history: history
        )
        model.start()
        await model.waitForLoad()

        #expect(!model.entries.contains { $0.isRecent })
        #expect(!model.entries.contains { $0.fullPath == fixture.externalFile.path })
    }

    @Test func windowControllerTogglesInsertPathPresenter() {
        final class SpyInsertPathPresenter: InsertPathPresenting {
            var isVisible = false
            var presentedAnchors: [InsertPathAnchorContext] = []
            var dismissCount = 0

            func present(
                for controller: TerminalWindowController,
                pane: TerminalSessionController,
                anchor: InsertPathAnchorContext
            ) {
                isVisible = true
                presentedAnchors.append(anchor)
            }

            func dismiss(restoreFocus: Bool) {
                isVisible = false
                dismissCount += 1
            }
        }

        let suite = "InsertPathPresenterTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let manager = TerminalWindowManager(registry: TerminalSessionRegistry())
        let tab = TerminalTab(startsProcesses: false)
        let group = manager.newGroup(tab: tab)
        let controller = TerminalWindowController(group: group, manager: manager, defaults: defaults)
        defer {
            controller.closeWindow()
            defaults.removePersistentDomain(forName: suite)
        }

        let spy = SpyInsertPathPresenter()
        controller.insertPathPresenter = spy

        controller.toggleInsertPath()
        #expect(spy.isVisible)
        #expect(spy.presentedAnchors.count == 1)

        controller.toggleInsertPath()
        #expect(!spy.isVisible)
        #expect(spy.dismissCount == 1)
    }

    @Test func literalTildeEntriesDanglingSymlinksDuplicateRecentsAndQueuedCommit() async throws {
        let fixture = try makeTempTree()
        defer {
            try? FileManager.default.removeItem(at: fixture.root)
            try? FileManager.default.removeItem(at: fixture.externalFile.deletingLastPathComponent())
            fixture.defaults.removePersistentDomain(forName: fixture.suite)
        }

        let fm = FileManager.default
        try fm.createDirectory(at: fixture.root.appendingPathComponent("~"), withIntermediateDirectories: true)
        try Data("bak".utf8).write(to: fixture.root.appendingPathComponent("~backup"))
        let brokenLink = fixture.root.appendingPathComponent("broken-link")
        try fm.createSymbolicLink(atPath: brokenLink.path, withDestinationPath: "/nonexistent/tecolot-target-\(UUID().uuidString)")

        // Write duplicate paths directly into UserDefaults to ensure recents never trap.
        fixture.defaults.set(
            [fixture.externalFile.path, fixture.externalFile.path, brokenLink.path],
            forKey: InsertPathHistory.recentPathsKey
        )

        let history = InsertPathHistory(defaults: fixture.defaults)
        let model = InsertPathModel(
            workingDirectory: fixture.root.path,
            cursorToken: .empty,
            history: history,
            homeDirectory: fixture.externalFile.deletingLastPathComponent().path
        )
        model.start()
        await model.waitForLoad()

        // Dangling symlink appears as a non-directory entry (and was deduplicated from recents).
        let brokenEntry = try #require(model.entries.first { $0.fullPath == brokenLink.path })
        #expect(!brokenEntry.isDirectory)
        #expect(brokenEntry.isRecent)

        // Literal `~` folder and `~backup` file have usesTildeExpansion == false and escape leading `~`.
        let literalTildeDir = try #require(model.entries.first { $0.title == "~" })
        #expect(!literalTildeDir.usesTildeExpansion)
        let literalTildeBackup = try #require(model.entries.first { $0.title == "~backup" })
        #expect(!literalTildeBackup.usesTildeExpansion)
        // Completing them into the field must keep pointing at the cwd entry, never at `$HOME`.
        #expect(literalTildeDir.completionPath == "./~/")
        #expect(literalTildeBackup.completionPath == "./~backup")

        var committed: String?
        model.onCommit = { committed = $0 }
        let tildeIdx = try #require(model.entries.firstIndex { $0.id == literalTildeDir.id })
        model.commit(at: tildeIdx)
        #expect(committed == "\\~/")

        let backupIdx = try #require(model.entries.firstIndex { $0.id == literalTildeBackup.id })
        model.commit(at: backupIdx)
        #expect(committed == "\\~backup")

        // Queued commit while loading fires as soon as the directory listing finishes.
        var queuedCommitPayload: String?
        let queuedModel = InsertPathModel(
            workingDirectory: fixture.root.path,
            cursorToken: InsertPathCursorToken(rawTerminalText: "Packa", query: "Packa", quoteStyle: .none),
            history: InsertPathHistory(defaults: fixture.defaults)
        )
        queuedModel.onCommit = { queuedCommitPayload = $0 }
        queuedModel.start()
        #expect(queuedModel.isLoadPending)
        queuedModel.commitSelection()
        await queuedModel.waitForLoad()
        #expect(queuedCommitPayload == "ges/")

        // Clicking a stale row during a load that is absent from the new results does nothing
        // instead of silently committing an unrelated top row.
        var staleClickPayload: String?
        let staleModel = InsertPathModel(
            workingDirectory: fixture.root.path,
            cursorToken: .empty,
            history: InsertPathHistory(defaults: fixture.defaults)
        )
        staleModel.onCommit = { staleClickPayload = $0 }
        staleModel.start()
        await staleModel.waitForLoad()
        let alphaEntry = try #require(staleModel.entries.first { $0.title == "alpha.md" })
        staleModel.updateQueryFromTyping("Packa")
        #expect(staleModel.isLoadPending)
        staleModel.commit(entryID: alphaEntry.id)
        await staleModel.waitForLoad()
        #expect(staleClickPayload == nil)
    }

    @Test func commandPaletteKeepsOpenWhenInsertPathUnavailable() throws {
        let suite = "InsertPathPaletteGuard-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let manager = TerminalWindowManager(registry: TerminalSessionRegistry())
        var spec = LaunchSpec()
        spec.remoteDestination = "user@example.com"
        spec.persistent = true
        let tab = TerminalTab(spec: spec, startsProcesses: false)
        let group = manager.newGroup(tab: tab)
        let controller = TerminalWindowController(group: group, manager: manager, defaults: defaults)
        defer {
            controller.closeWindow()
            defaults.removePersistentDomain(forName: suite)
        }

        let pane = try #require(tab.loadedWorkspace?.focusedController)
        #expect(!pane.canInsertPath)

        let panel = CommandPalettePanel(defaults: defaults)
        panel.present(for: controller, manager: manager)
        defer { panel.dismiss(restoreFocus: false) }
        #expect(panel.isVisible)

        let ctrlCmdI = NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [.control, .command],
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: panel.windowNumber,
            context: nil,
            characters: "i",
            charactersIgnoringModifiers: "i",
            isARepeat: false,
            keyCode: 34
        )!
        #expect(panel.handleKeyDown(ctrlCmdI))
        #expect(panel.isVisible)
    }
}
