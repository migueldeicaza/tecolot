import Foundation

/// Persists recently chosen paths for Insert Path (⌃⌘I) and the preference
/// controlling whether recents are surfaced at the top of the browser.
@MainActor
final class InsertPathHistory {
    nonisolated static let recentPathsKey = "insertPathRecentPaths"
    nonisolated static let showsRecentPathsKey = "insertPathShowsRecentPaths"
    nonisolated static let showsRecentPathsDefault = true
    nonisolated static let limit = 50

    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    var showsRecentPaths: Bool {
        get {
            if defaults.object(forKey: Self.showsRecentPathsKey) == nil {
                return Self.showsRecentPathsDefault
            }
            return defaults.bool(forKey: Self.showsRecentPathsKey)
        }
        set {
            defaults.set(newValue, forKey: Self.showsRecentPathsKey)
        }
    }

    var paths: [String] {
        defaults.stringArray(forKey: Self.recentPathsKey) ?? []
    }

    func contains(_ path: String) -> Bool {
        let normalized = Self.normalize(path)
        return paths.contains(normalized)
    }

    func record(_ path: String) {
        let normalized = Self.normalize(path)
        guard !normalized.isEmpty else {
            return
        }
        var updated = paths.filter { $0 != normalized }
        updated.insert(normalized, at: 0)
        if updated.count > Self.limit {
            updated = Array(updated.prefix(Self.limit))
        }
        defaults.set(updated, forKey: Self.recentPathsKey)
    }

    @discardableResult
    func remove(_ path: String) -> Bool {
        let normalized = Self.normalize(path)
        let current = paths
        let updated = current.filter { $0 != normalized }
        guard updated.count != current.count else {
            return false
        }
        defaults.set(updated, forKey: Self.recentPathsKey)
        return true
    }

    func clear() {
        defaults.removeObject(forKey: Self.recentPathsKey)
    }

    nonisolated static func normalize(_ path: String) -> String {
        guard !path.isEmpty else {
            return ""
        }
        let expanded = (path as NSString).expandingTildeInPath
        let standardized = (expanded as NSString).standardizingPath
        if standardized.count > 1, standardized.hasSuffix("/") {
            return String(standardized.dropLast())
        }
        return standardized
    }
}
