import AppKit
import TecolotProcessInfo

/// Tecolot's unified program catalog. Each entry defines its matching commands,
/// tile colors, icon preference, bundled brand asset, macOS app bundle IDs, and
/// fallback SF Symbol in one place (§6.1).
nonisolated enum ProgramGlyphCatalog {
    enum IconPreference: Equatable, Sendable {
        /// Enclosing `.app` → brand asset → SF Symbol → Terminal.
        case `default`
        /// Installed macOS app → enclosing `.app` → brand asset → SF Symbol → Terminal.
        case installedApp
        /// Brand asset → enclosing `.app` → SF Symbol → Terminal.
        case brandAsset
    }

    struct Entry: Equatable, Sendable {
        let id: String
        let displayName: String
        let background: UInt32
        var foreground: UInt32 = 0xF3F6FC
        var commands: [String] = []
        var interpreter = false
        var pager = false
        var brandAsset: String? = nil
        /// Artwork for colored tabs and headers. Gray tabs use the brand asset or symbol.
        var tileAsset: String? = nil
        var bundleIDs: [String] = []
        var iconPreference: IconPreference = .default
        var symbol = "terminal"
    }

    /// A small hand-picked Tecolot palette: charcoal, blue, teal, amber,
    /// violet and rose. These colors are independent of the reference app.
    private enum Palette {
        static let charcoal: UInt32 = 0x363636
        static let blue: UInt32 = 0x426C9A
        static let teal: UInt32 = 0x376E74
        static let amber: UInt32 = 0x8C682D
        static let violet: UInt32 = 0x665B8F
        static let rose: UInt32 = 0x92536D
    }

    static let terminal = Entry(
        id: "terminal",
        displayName: "Terminal",
        background: 0x2B2D31,
        foreground: 0x7EE787
    )
    static let grayBackground: UInt32 = 0xDCDCDC
    static let grayForeground: UInt32 = 0x5E6876

    /// Shells remain out of the catalog so a shell at its prompt naturally falls
    /// through to the unmatched Terminal tile.
    static let entries: [Entry] = [
        terminal,
        Entry(id: "ssh", displayName: "SSH", background: Palette.teal, symbol: "network"),
        Entry(id: "mosh", displayName: "Mosh", background: Palette.teal, symbol: "network"),
        Entry(
            id: "git",
            displayName: "Git",
            background: Palette.rose,
            brandAsset: "TerminalBrand-git",
            iconPreference: .brandAsset,
            symbol: "arrow.triangle.branch"
        ),
        Entry(id: "lazygit", displayName: "Lazygit", background: Palette.rose, symbol: "arrow.triangle.branch"),
        Entry(id: "tig", displayName: "tig", background: Palette.rose, symbol: "arrow.triangle.branch"),
        Entry(id: "gitui", displayName: "gitui", background: Palette.rose, symbol: "arrow.triangle.branch"),
        Entry(
            id: "perl",
            displayName: "Perl",
            background: Palette.blue,
            interpreter: true,
            brandAsset: "TerminalBrand-perl",
            iconPreference: .brandAsset
        ),
        Entry(
            id: "node",
            displayName: "Node.js",
            background: Palette.teal,
            commands: ["nodejs"],
            interpreter: true,
            brandAsset: "TerminalBrand-node",
            iconPreference: .brandAsset,
            symbol: "chevron.left.forwardslash.chevron.right"
        ),
        Entry(
            id: "vite",
            displayName: "Vite",
            background: Palette.charcoal,
            commands: ["vite/bin/vite", "vp", "vpr", "vpx"],
            brandAsset: "TerminalBrand-vite",
            iconPreference: .brandAsset,
            symbol: "bolt"
        ),
        Entry(
            id: "vercel",
            displayName: "Vercel",
            background: Palette.charcoal,
            commands: ["vercel/dist/vc", "vc"],
            brandAsset: "TerminalBrand-vercel",
            iconPreference: .brandAsset,
            symbol: "triangle.fill"
        ),
        Entry(
            id: "bun",
            displayName: "Bun",
            background: Palette.amber,
            commands: ["bunx"],
            interpreter: true,
            brandAsset: "TerminalBrand-bun",
            iconPreference: .default,
            symbol: "chevron.left.forwardslash.chevron.right"
        ),
        Entry(
            id: "deno",
            displayName: "Deno",
            background: Palette.charcoal,
            interpreter: true,
            symbol: "chevron.left.forwardslash.chevron.right"
        ),
        Entry(
            id: "python",
            displayName: "Python",
            background: Palette.blue,
            commands: ["python3", "ipython", "ipython3"],
            interpreter: true,
            brandAsset: "TerminalBrand-python",
            iconPreference: .brandAsset,
            symbol: "chevron.left.forwardslash.chevron.right"
        ),
        Entry(
            id: "php",
            displayName: "PHP",
            background: Palette.violet,
            interpreter: true,
            brandAsset: "TerminalBrand-php",
            iconPreference: .brandAsset
        ),
        Entry(
            id: "ruby",
            displayName: "Ruby",
            background: Palette.rose,
            interpreter: true,
            brandAsset: "TerminalBrand-ruby",
            iconPreference: .brandAsset
        ),
        Entry(
            id: "dotnet",
            displayName: ".NET",
            background: Palette.violet,
            brandAsset: "TerminalBrand-dotnet",
            iconPreference: .brandAsset
        ),
        Entry(
            id: "hermes",
            displayName: "Hermes",
            background: Palette.amber,
            brandAsset: "TerminalBrand-hermes",
            iconPreference: .brandAsset
        ),
        Entry(
            id: "opencode",
            displayName: "OpenCode",
            background: Palette.charcoal,
            brandAsset: "TerminalBrand-opencode",
            iconPreference: .brandAsset
        ),
        Entry(
            id: "pi",
            displayName: "Pi",
            background: Palette.teal,
            commands: ["pi-coding-agent/dist/cli", "pi-coding-agent/dist/bundle/cli"],
            brandAsset: "TerminalBrand-pi",
            iconPreference: .brandAsset
        ),
        Entry(
            id: "htop",
            displayName: "htop",
            background: Palette.teal,
            brandAsset: "TerminalBrand-htop",
            iconPreference: .brandAsset
        ),
        Entry(id: "btop", displayName: "btop", background: Palette.rose, symbol: "waveform.path.ecg"),
        Entry(id: "top", displayName: "top", background: Palette.blue, symbol: "waveform.path.ecg"),
        // The translucent panels keep the glyph visible on gray tabs.
        // Colored tabs and headers show the moon and stars.
        Entry(
            id: "mc",
            displayName: "Midnight Commander",
            background: 0x0000AF,
            commands: ["mcedit", "mcview", "mcdiff"],
            brandAsset: "TerminalBrand-mc",
            tileAsset: "TerminalTile-mc",
            iconPreference: .brandAsset,
            symbol: "rectangle.split.2x1"
        ),
        Entry(
            id: "codex",
            displayName: "Codex",
            background: 0xF8F8F8,
            foreground: 0x1A1A1A,
            brandAsset: "TerminalBrand-codex",
            bundleIDs: ["com.openai.codex", "com.openai.chat"],
            iconPreference: .installedApp,
            symbol: "sparkles"
        ),
        Entry(
            id: "claude",
            displayName: "Claude Code",
            background: 0xE6683D,
            foreground: 0xFFFFFF,
            commands: ["claude-code", ".local/share/claude/versions/#semver"],
            brandAsset: "TerminalBrand-claude",
            bundleIDs: ["com.anthropic.claudefordesktop"],
            iconPreference: .installedApp,
            symbol: "sparkles"
        ),
        Entry(
            id: "crush",
            displayName: "Crush",
            background: Palette.charcoal,
            brandAsset: "TerminalBrand-crush",
            iconPreference: .brandAsset
        ),
        Entry(
            id: "agy",
            displayName: "Antigravity",
            background: Palette.blue,
            commands: ["antigravity"],
            bundleIDs: ["com.google.antigravity"],
            iconPreference: .installedApp,
            symbol: "sparkles"
        ),
        Entry(
            id: "gemini",
            displayName: "Gemini",
            background: Palette.blue,
            commands: ["gemini-cli/dist/index"],
            symbol: "sparkles"
        ),
        Entry(
            id: "copilot",
            displayName: "Copilot",
            background: Palette.violet,
            commands: ["copilot/npm-loader"],
            symbol: "sparkles"
        ),
        Entry(id: "aider", displayName: "Aider", background: Palette.teal, symbol: "sparkles"),
        Entry(id: "amp", displayName: "Amp", background: Palette.amber, symbol: "sparkles"),
        Entry(
            id: "cursor-agent",
            displayName: "Cursor Agent",
            background: Palette.charcoal,
            commands: ["agent"],
            symbol: "sparkles"
        ),
        Entry(id: "less", displayName: "less", background: Palette.blue, pager: true, symbol: "doc.text"),
        Entry(id: "more", displayName: "more", background: Palette.blue, pager: true, symbol: "doc.text"),
        Entry(id: "bat", displayName: "bat", background: Palette.blue, pager: true, symbol: "doc.text"),
        Entry(id: "delta", displayName: "delta", background: Palette.rose, pager: true, symbol: "doc.text"),
        Entry(
            id: "vhs",
            displayName: "VHS",
            background: 0xF8F8F8,
            foreground: 0x1A1A1A,
            brandAsset: "TerminalBrand-charm",
            iconPreference: .brandAsset
        ),
        Entry(
            id: "glow",
            displayName: "Glow",
            background: 0xF8F8F8,
            foreground: 0x1A1A1A,
            brandAsset: "TerminalBrand-charm",
            iconPreference: .brandAsset
        ),
        Entry(
            id: "gum",
            displayName: "Gum",
            background: 0xF8F8F8,
            foreground: 0x1A1A1A,
            brandAsset: "TerminalBrand-charm",
            iconPreference: .brandAsset
        ),
        Entry(
            id: "emacs",
            displayName: "Emacs",
            background: Palette.violet,
            commands: ["emacsclient"],
            symbol: "textformat"
        ),
        Entry(
            id: "nvim",
            displayName: "Neovim",
            background: Palette.teal,
            commands: ["neovim"],
            brandAsset: "TerminalBrand-nvim",
            iconPreference: .brandAsset,
            symbol: "pencil.line"
        ),
        Entry(
            id: "vim",
            displayName: "Vim",
            background: Palette.teal,
            commands: ["vi", "view", "vimdiff"],
            brandAsset: "TerminalBrand-vim",
            iconPreference: .brandAsset,
            symbol: "pencil.line"
        ),
        Entry(id: "hx", displayName: "Helix", background: Palette.violet, commands: ["helix"], symbol: "pencil.line"),
        Entry(id: "nano", displayName: "Nano", background: Palette.violet, symbol: "pencil.line"),
        Entry(id: "micro", displayName: "Micro", background: Palette.blue, symbol: "pencil.line"),
        Entry(id: "tmux", displayName: "tmux", background: Palette.teal, symbol: "rectangle.split.2x2"),
        Entry(id: "zellij", displayName: "Zellij", background: Palette.violet, symbol: "rectangle.split.2x2"),
        Entry(id: "kubectl", displayName: "Kubernetes", background: Palette.blue, commands: ["kube"], symbol: "shippingbox"),
        Entry(id: "k9s", displayName: "k9s", background: Palette.blue, symbol: "shippingbox"),
        Entry(
            id: "az",
            displayName: "Azure CLI",
            background: Palette.blue,
            brandAsset: "TerminalBrand-az",
            iconPreference: .brandAsset
        ),
        Entry(
            id: "docker",
            displayName: "Docker",
            background: 0x182638,
            brandAsset: "TerminalBrand-docker",
            iconPreference: .brandAsset,
            symbol: "shippingbox"
        ),
        Entry(id: "container", displayName: "Container", background: Palette.blue, symbol: "server.rack"),
        Entry(
            id: "brew",
            displayName: "Homebrew",
            background: Palette.charcoal,
            brandAsset: "TerminalBrand-brew",
            iconPreference: .brandAsset
        ),
        Entry(id: "make", displayName: "Make", background: Palette.charcoal, commands: ["gmake"], symbol: "hammer"),
        Entry(
            id: "task",
            displayName: "Task",
            background: Palette.charcoal,
            brandAsset: "TerminalBrand-task",
            iconPreference: .brandAsset
        ),
        Entry(id: "cargo", displayName: "Cargo", background: Palette.amber, commands: ["rustc"], symbol: "hammer"),
        Entry(
            id: "go",
            displayName: "Go",
            background: Palette.teal,
            symbol: "chevron.left.forwardslash.chevron.right"
        ),
        Entry(id: "swift", displayName: "Swift", background: Palette.rose, symbol: "swift"),
        Entry(
            id: "xcodebuild",
            displayName: "Xcode",
            background: Palette.blue,
            bundleIDs: ["com.apple.dt.Xcode"],
            symbol: "hammer"
        ),
        Entry(id: "man", displayName: "man", background: Palette.blue, symbol: "book"),
    ]

    private static let entriesByID: [String: Entry] = Dictionary(
        uniqueKeysWithValues: entries.map { ($0.id, $0) }
    )

    /// Singleton matcher built once from `entries` (excluding the fallback `terminal` entry).
    static let matcher = ProgramMatcher(
        rules: entries
            .filter { $0.id != terminal.id }
            .map {
                ProgramCatalogRule(
                    id: $0.id,
                    displayName: $0.displayName,
                    commands: $0.commands,
                    isInterpreter: $0.interpreter,
                    isPager: $0.pager
                )
            }
    )

    static func entry(forID id: String?) -> Entry {
        guard let id else {
            return terminal
        }
        return entriesByID[id] ?? terminal
    }

    static func entry(for match: ProgramMatch?) -> Entry {
        entry(forID: match?.id)
    }

    static func entry(forExecutablePath path: String?) -> Entry {
        entry(for: matcher.match(executablePath: path))
    }

    @MainActor static func color(_ hex: UInt32) -> NSColor {
        NSColor(
            srgbRed: CGFloat((hex >> 16) & 255) / 255,
            green: CGFloat((hex >> 8) & 255) / 255,
            blue: CGFloat(hex & 255) / 255,
            alpha: 1
        )
    }
}
