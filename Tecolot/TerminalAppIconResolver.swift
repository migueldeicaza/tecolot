import AppKit
import TecolotProcessInfo

/// Resolves pane and tab artwork from a `ProgramMatch` using the single table in
/// `ProgramGlyphCatalog`. Enclosing `.app` bundle lookups run only when
/// `match.localPath` is non-nil (never hitting local disk for remote panes).
@MainActor
final class TerminalAppIconResolver {
    static let shared = TerminalAppIconResolver()

    private struct CacheKey: Hashable {
        var entryID: String
        var localPath: String?
    }

    private static let maxBundlePathCacheEntries = 512

    private var iconCache: [CacheKey: NSImage] = [:]
    private var tabGlyphCache: [CacheKey: TabGlyph] = [:]
    private var bundlePathCache: [String: String?] = [:]

    /// Resolved tab tile artwork together with whether it came from an
    /// installed macOS application bundle (full-bleed app icon) rather than a
    /// compact brand glyph or SF Symbol.
    struct TabGlyph {
        let image: NSImage
        let isAppIcon: Bool
        /// Full-bleed artwork for a colored tile, from the `tileAsset` of the
        /// catalog entry. It is `nil` when an app icon fills the tile.
        var tileArt: NSImage? = nil
    }

    /// Walks up from a local executable path to find its enclosing `.app` bundle, if any.
    /// Memoized per `localPath` so repeated lookups avoid main-thread filesystem I/O.
    func enclosingAppBundlePath(for localPath: String?) -> String? {
        guard let localPath, localPath.hasPrefix("/") else {
            return nil
        }
        if let cached = bundlePathCache[localPath] {
            return cached
        }
        let resolved = Self.resolveEnclosingAppBundlePath(for: localPath)
        if bundlePathCache.count >= Self.maxBundlePathCacheEntries {
            bundlePathCache.removeAll(keepingCapacity: true)
        }
        bundlePathCache[localPath] = resolved
        return resolved
    }

    nonisolated private static func resolveEnclosingAppBundlePath(for localPath: String) -> String? {
        var url = URL(fileURLWithPath: localPath).resolvingSymlinksInPath()
        while url.path != "/" {
            if url.pathExtension.lowercased() == "app", FileManager.default.fileExists(atPath: url.path) {
                return url.path
            }
            url.deleteLastPathComponent()
        }
        return nil
    }

    /// Bare icon for pane headers and content headers (§6.4).
    func icon(for match: ProgramMatch?) -> NSImage {
        let entry = ProgramGlyphCatalog.entry(for: match)
        let key = CacheKey(entryID: entry.id, localPath: match?.localPath)
        if let cached = iconCache[key] {
            return cached
        }
        let bundlePath = enclosingAppBundlePath(for: match?.localPath)
        let image: NSImage
        switch entry.iconPreference {
        case .installedApp:
            image = installedAppIcon(for: entry)
                ?? appIcon(at: bundlePath)
                ?? bundledBrandIcon(for: entry)
                ?? symbolIcon(for: entry)
        case .brandAsset:
            image = bundledBrandIcon(for: entry)
                ?? appIcon(at: bundlePath)
                ?? symbolIcon(for: entry)
        case .default:
            image = appIcon(at: bundlePath)
                ?? bundledBrandIcon(for: entry)
                ?? symbolIcon(for: entry)
        }
        iconCache[key] = image
        return image
    }

    /// Tile artwork for the tab strip (§6.4).
    func resolvedTabIcon(for match: ProgramMatch?) -> TabGlyph {
        let entry = ProgramGlyphCatalog.entry(for: match)
        let key = CacheKey(entryID: entry.id, localPath: match?.localPath)
        if let cached = tabGlyphCache[key] {
            return cached
        }
        let bundlePath = enclosingAppBundlePath(for: match?.localPath)
        var glyph: TabGlyph
        switch entry.iconPreference {
        case .installedApp:
            if let app = installedAppIcon(for: entry) {
                glyph = TabGlyph(image: app, isAppIcon: true)
            } else if let app = appIcon(at: bundlePath) {
                glyph = TabGlyph(image: app, isAppIcon: true)
            } else {
                glyph = TabGlyph(
                    image: bundledBrandIcon(for: entry) ?? symbolIcon(for: entry),
                    isAppIcon: false
                )
            }
        case .brandAsset:
            if let brand = bundledBrandIcon(for: entry) {
                glyph = TabGlyph(image: brand, isAppIcon: false)
            } else if let app = appIcon(at: bundlePath) {
                glyph = TabGlyph(image: app, isAppIcon: true)
            } else {
                glyph = TabGlyph(image: symbolIcon(for: entry), isAppIcon: false)
            }
        case .default:
            if let app = appIcon(at: bundlePath) {
                glyph = TabGlyph(image: app, isAppIcon: true)
            } else {
                glyph = TabGlyph(
                    image: bundledBrandIcon(for: entry) ?? symbolIcon(for: entry),
                    isAppIcon: false
                )
            }
        }
        if !glyph.isAppIcon, let name = entry.tileAsset, let art = NSImage(named: name),
           art.size.width > 0, art.size.height > 0 {
            glyph.tileArt = art
        }
        tabGlyphCache[key] = glyph
        return glyph
    }

    private func appIcon(at bundlePath: String?) -> NSImage? {
        guard let bundlePath else {
            return nil
        }
        return NSWorkspace.shared.icon(forFile: bundlePath)
    }

    private func installedAppIcon(for entry: ProgramGlyphCatalog.Entry) -> NSImage? {
        for bundleID in entry.bundleIDs {
            if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) {
                return NSWorkspace.shared.icon(forFile: url.path)
            }
        }
        return nil
    }

    private func bundledBrandIcon(for entry: ProgramGlyphCatalog.Entry) -> NSImage? {
        guard let name = entry.brandAsset else {
            return nil
        }
        return NSImage(named: name)
    }

    private func symbolIcon(for entry: ProgramGlyphCatalog.Entry) -> NSImage {
        NSImage(
            systemSymbolName: entry.symbol,
            accessibilityDescription: entry.displayName
        ) ?? NSApp.applicationIconImage ?? NSImage()
    }
}
