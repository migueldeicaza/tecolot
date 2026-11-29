//
//  UpdateCommands.swift
//  Tecolot
//
//  In-app updates through Sparkle. Tecolot ships as Developer ID signed apps
//  outside the Mac App Store (Stable and Preview side-by-side), so Sparkle
//  checks the channel appcast feed published by the release workflow.
//

import AppKit
import Combine
import Sparkle
import SwiftUI

nonisolated enum ReleaseChannel: String, Equatable, Sendable {
    case stable
    case preview
    case debug

    static let infoPlistKey = "TecolotReleaseChannel"
    static let stableBundleIdentifier = "com.tirania.Tecolot"
    static let previewBundleIdentifier = "com.tirania.Tecolot.preview"
    static let debugBundleIdentifier = "com.tirania.Tecolot.debug"
    static let downloadPageURL = URL(string: "https://tecolot.com/#download")!

    static var current: ReleaseChannel {
        #if DEBUG
            return .debug
        #else
            return resolve(
                infoChannel: Bundle.main.object(forInfoDictionaryKey: infoPlistKey) as? String,
                bundleIdentifier: Bundle.main.bundleIdentifier
            )
        #endif
    }

    static func resolve(infoChannel: String?, bundleIdentifier: String?) -> ReleaseChannel {
        if let raw = infoChannel?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           let channel = ReleaseChannel(rawValue: raw) {
            return channel
        }
        if let bundleID = bundleIdentifier?.lowercased() {
            if bundleID.hasSuffix(".debug") {
                return .debug
            }
            if bundleID.hasSuffix(".preview") {
                return .preview
            }
        }
        return .stable
    }

    var displayName: String {
        switch self {
        case .stable: "Stable"
        case .preview: "Preview"
        case .debug: "Debug"
        }
    }

    var appDisplayName: String {
        switch self {
        case .stable: "Tecolot"
        case .preview: "Tecolot Preview"
        case .debug: "Tecolot Debug"
        }
    }

    var bundleIdentifier: String {
        switch self {
        case .stable: Self.stableBundleIdentifier
        case .preview: Self.previewBundleIdentifier
        case .debug: Self.debugBundleIdentifier
        }
    }

    var sibling: ReleaseChannel? {
        switch self {
        case .stable: .preview
        case .preview: .stable
        case .debug: nil
        }
    }

    var siblingDownloadURL: URL? {
        sibling != nil ? Self.downloadPageURL : nil
    }

    /// True when `url` is an installed `.app` bundle inside `/Applications` or
    /// `~/Applications`, filtering out Trash, mounted DMGs (`/Volumes`), and
    /// build directories (`DerivedData`).
    static func isInstalledApplicationURL(
        _ url: URL,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> Bool {
        let standardized = url.standardizedFileURL
        guard standardized.isFileURL, standardized.pathExtension.lowercased() == "app" else {
            return false
        }
        let path = standardized.path
        let systemApplications = "/Applications/"
        let userApplications = homeDirectory.standardizedFileURL
            .appendingPathComponent("Applications", isDirectory: true).path + "/"
        return path.hasPrefix(systemApplications) || path.hasPrefix(userApplications)
    }

    func siblingApplicationURL(
        lookup: (String) -> [URL] = { NSWorkspace.shared.urlsForApplications(withBundleIdentifier: $0) },
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> URL? {
        guard let sibling else { return nil }
        let installed = lookup(sibling.bundleIdentifier)
            .filter { Self.isInstalledApplicationURL($0, homeDirectory: homeDirectory) }
        // Prefer /Applications over ~/Applications if both exist.
        return installed.first { $0.standardizedFileURL.path.hasPrefix("/Applications/") }
            ?? installed.first
    }

    @MainActor
    func openOrInstallSibling(
        lookup: (String) -> [URL] = { NSWorkspace.shared.urlsForApplications(withBundleIdentifier: $0) },
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        openApplication: @escaping (URL) -> Void = { url in
            NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
        },
        openURL: (URL) -> Void = { NSWorkspace.shared.open($0) }
    ) {
        if let installedURL = siblingApplicationURL(lookup: lookup, homeDirectory: homeDirectory) {
            openApplication(installedURL)
        } else if let downloadURL = siblingDownloadURL {
            openURL(downloadURL)
        }
    }
}

enum UpdatePolicy {
    static var permitsUpdates: Bool {
        #if DEBUG
            false
        #else
            permitsUpdates(
                bundleIdentifier: Bundle.main.bundleIdentifier,
                bundleNames: [
                    Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String,
                    Bundle.main.object(forInfoDictionaryKey: "CFBundleName") as? String
                ].compactMap {
                    $0
                }
            )
        #endif
    }

    static func permitsUpdates(bundleIdentifier: String?, bundleNames: [String]) -> Bool {
        if bundleIdentifier?.lowercased().hasSuffix(".debug") == true {
            return false
        }

        return !bundleNames.contains { name in
            let lowercaseName = name.lowercased()
            return lowercaseName == "debug" || lowercaseName.hasSuffix(" debug")
        }
    }
}

/// Owns the one updater instance for the process.
///
/// In an eligible release bundle, the updater starts with the app. Thus, a
/// scheduled check can run if the user does not open the menu. `SUEnableAutomaticChecks`
/// is absent from Info.plist. Sparkle asks for permission on the second launch
/// and does not check until the user agrees.
@MainActor
final class UpdaterModel: ObservableObject {
    static let shared = UpdaterModel()

    let controller: SPUStandardUpdaterController
    let updatesEnabled: Bool

    /// False while a check is in progress, which is when the menu item is disabled.
    @Published private(set) var canCheckForUpdates = false

    private init() {
        updatesEnabled = UpdatePolicy.permitsUpdates
        controller = SPUStandardUpdaterController(
            startingUpdater: updatesEnabled,
            updaterDelegate: nil,
            userDriverDelegate: nil
        )
        if updatesEnabled {
            controller.updater.publisher(for: \.canCheckForUpdates)
                .assign(to: &$canCheckForUpdates)
        }
    }

    var updater: SPUUpdater {
        controller.updater
    }
}

struct UpdateCommands: Commands {
    @ObservedObject private var model = UpdaterModel.shared

    var body: some Commands {
        CommandGroup(after: .appInfo) {
            if model.updatesEnabled {
                Button("Check for Updates…") {
                    model.controller.checkForUpdates(nil)
                }
                .disabled(!model.canCheckForUpdates)
            }
        }
    }
}
