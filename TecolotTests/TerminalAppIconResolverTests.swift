import AppKit
import TecolotProcessInfo
import TecolotWire
import Testing
@testable import Tecolot

@MainActor
struct TerminalAppIconResolverTests {
    @Test func versionedExecutablesAndClaudeVersionsMatchCatalog() {
        let matcher = ProgramGlyphCatalog.matcher
        let versions = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".local/share/claude/versions")
        #expect(matcher.match(executablePath: "/opt/homebrew/lib/node_modules/@anthropic-ai/claude-code/bin/claude.exe").id == "claude")
        #expect(matcher.match(executablePath: "/opt/homebrew/Caskroom/codex/0.172.0/bin/codex").id == "codex")
        #expect(matcher.match(executablePath: "/opt/bin/codex-aarch64-apple-darwin").id == "codex")
        #expect(matcher.match(executablePath: versions.appendingPathComponent("2.1.294").path).id == "claude")
        #expect(matcher.match(executablePath: "/opt/bin/python3.13").id == "python")
        #expect(matcher.match(executablePath: "/opt/bin/python3.13.1").id == "python")
        #expect(matcher.match(executablePath: "/opt/bin/python3.12.exe").id == "python")
        #expect(matcher.match(executablePath: "/usr/bin/perl5.34").id == "perl")
        #expect(matcher.match(executablePath: "/opt/bin/php8.4").id == "php")
        #expect(matcher.match(executablePath: "/opt/bin/ruby3.3").id == "ruby")
        #expect(matcher.match(executablePath: "/opt/homebrew/bin/emacs-30.2").id == "emacs")
        #expect(matcher.match(executablePath: "/tmp/2.1.294").id == nil)
        #expect(matcher.match(executablePath: "/tmp/claude/versions/2.1.294").id == nil)
        #expect(matcher.match(executablePath: "/opt/bin/python3.13-helper").id == nil)
        #expect(matcher.match(executablePath: versions.appendingPathComponent("unrelated").path).id == nil)
        #expect(matcher.match(executablePath: "/opt/bin/nvim.sh").id == nil)
    }

    @Test func newCatalogEntriesMatchScriptsAndModules() {
        let matcher = ProgramGlyphCatalog.matcher
        let gemini = ProcessFacts(
            name: "node",
            path: "/opt/homebrew/Cellar/node/25.2.1/bin/node",
            argv0: "node",
            script: "/opt/homebrew/lib/node_modules/@google/gemini-cli/dist/index.js"
        )
        #expect(matcher.match(candidates: [gemini], isLocal: true).id == "gemini")

        let copilot = ProcessFacts(
            name: "node",
            path: "/opt/bin/node",
            argv0: "node",
            script: "/opt/lib/node_modules/@github/copilot/npm-loader.js"
        )
        #expect(matcher.match(candidates: [copilot], isLocal: true).id == "copilot")

        let aider = ProcessFacts(name: "python3", path: "/opt/bin/python3", argv0: "python3", pythonModule: "aider")
        #expect(matcher.match(candidates: [aider], isLocal: true).id == "aider")

        for (command, expectedID) in [
            ("amp", "amp"),
            ("cursor-agent", "cursor-agent"),
            ("agent", "cursor-agent"),
            ("hx", "hx"),
            ("nano", "nano"),
            ("micro", "micro"),
            ("tig", "tig"),
            ("gitui", "gitui"),
            ("btop", "btop"),
            ("tmux", "tmux"),
            ("zellij", "zellij"),
            ("k9s", "k9s"),
            ("container", "container"),
            ("bat", "bat"),
            ("delta", "delta"),
            ("make", "make"),
            ("cargo", "cargo"),
            ("rustc", "cargo"),
            ("go", "go"),
            ("swift", "swift"),
            ("xcodebuild", "xcodebuild"),
            ("man", "man"),
            ("deno", "deno"),
        ] {
            #expect(matcher.match(executablePath: "/opt/bin/" + command).id == expectedID)
        }
    }

    @Test func catalogIconPreferencesAndBrandMapping() {
        #expect(ProgramGlyphCatalog.entry(forID: "bun").brandAsset == "TerminalBrand-bun")
        #expect(ProgramGlyphCatalog.entry(forID: "bun").iconPreference == .default)
        #expect(ProgramGlyphCatalog.entry(forID: "git").brandAsset == "TerminalBrand-git")
        #expect(ProgramGlyphCatalog.entry(forID: "git").iconPreference == .brandAsset)
        #expect(ProgramGlyphCatalog.entry(forID: "lazygit").brandAsset == nil)
        #expect(ProgramGlyphCatalog.entry(forID: "node").brandAsset == "TerminalBrand-node")
        #expect(ProgramGlyphCatalog.entry(forID: "python").brandAsset == "TerminalBrand-python")
        #expect(ProgramGlyphCatalog.entry(forID: "python").bundleIDs.isEmpty)
        #expect(ProgramGlyphCatalog.entry(forID: "claude").brandAsset == "TerminalBrand-claude")
        #expect(ProgramGlyphCatalog.entry(forID: "codex").brandAsset == "TerminalBrand-codex")
        #expect(ProgramGlyphCatalog.entry(forID: "claude").bundleIDs == ["com.anthropic.claudefordesktop"])
        #expect(ProgramGlyphCatalog.entry(forID: "codex").bundleIDs == ["com.openai.codex", "com.openai.chat"])
        #expect(ProgramGlyphCatalog.entry(forID: "agy").bundleIDs == ["com.google.antigravity"])
        #expect(ProgramGlyphCatalog.entry(forID: "claude").iconPreference == .installedApp)
        #expect(ProgramGlyphCatalog.entry(forID: "codex").iconPreference == .installedApp)
        #expect(ProgramGlyphCatalog.entry(forID: "agy").iconPreference == .installedApp)
        #expect(ProgramGlyphCatalog.entry(forExecutablePath: "/Users/example/.local/bin/agy").id == "agy")
        #expect(ProgramGlyphCatalog.entry(forID: "git").bundleIDs.isEmpty)

        for command in ["vhs", "glow", "gum"] {
            let entry = ProgramGlyphCatalog.entry(forExecutablePath: "/opt/bin/" + command)
            #expect(entry.id == command)
            #expect(entry.brandAsset == "TerminalBrand-charm")
            #expect(entry.iconPreference == .brandAsset)
        }
    }

    @Test func bundledBrandImagesLoadFromTheApp() throws {
        for command in [
            "bun", "git", "perl", "python", "php", "node", "ruby", "dotnet", "hermes", "opencode",
            "pi", "htop", "mc", "claude", "codex", "vim", "nvim", "vite", "docker", "vercel",
            "vhs", "glow", "gum", "az", "crush", "brew", "task",
        ] {
            let entry = ProgramGlyphCatalog.entry(forID: command)
            let name = try #require(entry.brandAsset)
            let image = try #require(NSImage(named: name))
            #expect(image.size.width > 0)
            #expect(image.size.height > 0)
            #expect(image.isTemplate == ["pi", "htop", "claude", "codex", "nvim", "vercel", "az"].contains(command))
        }
    }

    @Test func newProgramIconsAreSelectedByExecutableName() {
        for (executable, brand) in [
            ("perl5.34", "perl"),
            ("python3.14", "python"),
            ("php8.4", "php"),
            ("nodejs", "node"),
            ("ruby3.3", "ruby"),
            ("dotnet", "dotnet"),
            ("hermes", "hermes"),
            ("opencode", "opencode"),
            ("pi", "pi"),
            ("htop", "htop"),
            ("mc", "mc"),
            ("mcedit", "mc"),
            ("vi", "vim"),
            ("nvim", "nvim"),
            ("vite", "vite"),
            ("vp", "vite"),
            ("vpr", "vite"),
            ("vpx", "vite"),
            ("docker", "docker"),
            ("vercel", "vercel"),
            ("vc", "vercel"),
            ("az", "az"),
            ("crush", "crush"),
            ("brew", "brew"),
            ("task", "task"),
        ] {
            let path = "/opt/bin/" + executable
            let entry = ProgramGlyphCatalog.entry(forExecutablePath: path)
            #expect(entry.id == brand)
            #expect(entry.brandAsset == "TerminalBrand-" + brand)
            #expect(entry.iconPreference == .brandAsset)
        }
    }

    @Test func viteAndVercelMatchTheirNodeCLIPaths() {
        for (script, expectedID, expectedSource) in [
            ("./node_modules/.bin/vite", "vite", ProgramMatch.Source.script),
            ("/project/node_modules/vite/bin/vite.js", "vite", .script),
            ("/project/node_modules/vite-plus/bin/vp", "vite", .script),
            ("./node_modules/.bin/vpr", "vite", .script),
            ("./node_modules/.bin/vpx", "vite", .script),
            ("./node_modules/.bin/vc", "vercel", .script),
            ("/project/node_modules/vercel/dist/vc.js", "vercel", .script),
            ("/project/src/vite.js", "node", .argv0),
            ("/project/src/vc.js", "node", .argv0),
        ] {
            let scan = InterpreterScanner.scanInterpreterArguments(
                interpreter: .node,
                arguments: ["node", script]
            ) { "/project" }
            let facts = ProcessFacts(name: "node", path: "/opt/bin/node", argv0: "node", script: scan.script)
            let match = ProgramGlyphCatalog.matcher.match(candidates: [facts], isLocal: true)
            #expect(match.id == expectedID)
            #expect(match.source == expectedSource)
        }
    }

    @Test func midnightCommanderUsesTheSameArtworkForTabsAndHeaders() throws {
        #expect(ProgramGlyphCatalog.entry(forID: "mc").tileAsset == "TerminalTile-mc")
        let resolver = TerminalAppIconResolver()
        let match = ProgramGlyphCatalog.matcher.match(executablePath: "/opt/bin/mc")
        let glyph = resolver.resolvedTabIcon(for: match)
        #expect(!glyph.isAppIcon)
        let art = try #require(glyph.tileArt)
        #expect(resolver.icon(for: match) === art)
        // The artwork has the 5:4 shape of the front tile interior.
        #expect(abs(art.size.width / art.size.height - 1.25) < 0.01)

        // An entry without tile artwork keeps the glyph tile.
        let htop = ProgramGlyphCatalog.matcher.match(executablePath: "/opt/bin/htop")
        let htopGlyph = resolver.resolvedTabIcon(for: htop)
        #expect(htopGlyph.tileArt == nil)
        #expect(resolver.icon(for: htop) === htopGlyph.image)
    }

    @Test func antigravityUsesInstalledAppIconWhenAvailable() {
        guard let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.google.antigravity") else {
            return
        }
        let expectedSize = NSWorkspace.shared.icon(forFile: app.path).size
        let resolver = TerminalAppIconResolver()
        let match = ProgramGlyphCatalog.matcher.match(executablePath: "/Users/example/.local/bin/agy")
        #expect(resolver.icon(for: match).size == expectedSize)
        #expect(resolver.resolvedTabIcon(for: match).image.size == expectedSize)
    }

    @Test func executableInsideAppUsesAppIconForLocalOnly() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let app = directory.appendingPathComponent("IconTest.app")
        let executable = app.appendingPathComponent("Contents/MacOS/bun")
        try FileManager.default.createDirectory(at: executable.deletingLastPathComponent(), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try Data().write(to: executable)

        let expected = NSWorkspace.shared.icon(forFile: app.path)
        let localMatch = ProgramGlyphCatalog.matcher.match(executablePath: executable.path, isLocal: true)
        let actualLocal = TerminalAppIconResolver().icon(for: localMatch)
        #expect(actualLocal.tiffRepresentation == expected.tiffRepresentation)

        // Remote pane (`isLocal: false`) sets `localPath == nil` and never hits local `.app` on disk.
        let remoteMatch = ProgramGlyphCatalog.matcher.match(executablePath: executable.path, isLocal: false)
        #expect(remoteMatch.localPath == nil)
        let bunBrand = try #require(NSImage(named: "TerminalBrand-bun"))
        let actualRemote = TerminalAppIconResolver().icon(for: remoteMatch)
        #expect(actualRemote.tiffRepresentation == bunBrand.tiffRepresentation)
    }

    @Test func gitInsideAnAppUsesTheGitIcon() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let executable = directory.appendingPathComponent("Xcode.app/Contents/Developer/usr/bin/git")
        try FileManager.default.createDirectory(at: executable.deletingLastPathComponent(), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try Data().write(to: executable)
        let expected = try #require(NSImage(named: "TerminalBrand-git"))
        let match = ProgramGlyphCatalog.matcher.match(executablePath: executable.path, isLocal: true)
        let actual = TerminalAppIconResolver().icon(for: match)
        #expect(actual.tiffRepresentation == expected.tiffRepresentation)
        #expect(ProgramGlyphCatalog.entry(forID: "git").iconPreference == .brandAsset)
        #expect(ProgramGlyphCatalog.entry(forID: "bun").iconPreference == .default)
    }

    @Test func fallbackCoversShellsRemoteCommandsAndUnknownProcesses() {
        for command in ["bash", "zsh", "fish", "nu", "elvish", "unknown", ""] {
            let entry = ProgramGlyphCatalog.entry(forExecutablePath: command.isEmpty ? nil : "/bin/" + command)
            #expect(entry.id == "terminal")
            #expect(entry.symbol == "terminal")
        }
        #expect(ProgramGlyphCatalog.entry(forID: "ssh").symbol == "network")
        #expect(ProgramGlyphCatalog.entry(forID: "python").symbol == "chevron.left.forwardslash.chevron.right")
        let resolver = TerminalAppIconResolver()
        let match = ProgramGlyphCatalog.matcher.match(executablePath: "/missing/unknown-command")
        let icon = resolver.icon(for: match)
        #expect(icon.size.width > 0)
        #expect(resolver.icon(for: match) === icon)
    }
}
