//
//  UpdatePolicyTests.swift
//  TecolotTests
//

import Foundation
import TecolotTransport
import Testing
@testable import Tecolot

struct UpdatePolicyTests {
    @Test func permitsReleaseBundle() {
        #expect(UpdatePolicy.permitsUpdates(
            bundleIdentifier: "com.tirania.Tecolot",
            bundleNames: ["Tecolot"]
        ))
    }

    @Test func permitsPreviewBundle() {
        #expect(UpdatePolicy.permitsUpdates(
            bundleIdentifier: "com.tirania.Tecolot.preview",
            bundleNames: ["Tecolot Preview"]
        ))
    }

    @Test func rejectsDebugBundleIdentifier() {
        #expect(!UpdatePolicy.permitsUpdates(
            bundleIdentifier: "com.tirania.Tecolot.debug",
            bundleNames: ["Tecolot"]
        ))
    }

    @Test func rejectsDebugBundleName() {
        #expect(!UpdatePolicy.permitsUpdates(
            bundleIdentifier: "com.tirania.Tecolot",
            bundleNames: ["Tecolot Debug"]
        ))
    }

    @Test func resolvesChannelFromInfoOrBundleIdentifier() {
        #expect(ReleaseChannel.resolve(infoChannel: "stable", bundleIdentifier: nil) == .stable)
        #expect(ReleaseChannel.resolve(infoChannel: "preview", bundleIdentifier: nil) == .preview)
        #expect(ReleaseChannel.resolve(infoChannel: "debug", bundleIdentifier: nil) == .debug)
        #expect(ReleaseChannel.resolve(infoChannel: nil, bundleIdentifier: "com.tirania.Tecolot") == .stable)
        #expect(ReleaseChannel.resolve(infoChannel: nil, bundleIdentifier: "com.tirania.Tecolot.preview") == .preview)
        #expect(ReleaseChannel.resolve(infoChannel: nil, bundleIdentifier: "com.tirania.Tecolot.debug") == .debug)
    }

    @Test func siblingChannelMetadata() {
        #expect(ReleaseChannel.stable.sibling == .preview)
        #expect(ReleaseChannel.preview.sibling == .stable)
        #expect(ReleaseChannel.debug.sibling == nil)
        #expect(ReleaseChannel.stable.appDisplayName == "Tecolot")
        #expect(ReleaseChannel.preview.appDisplayName == "Tecolot Preview")
        #expect(ReleaseChannel.debug.appDisplayName == "Tecolot Debug")
        #expect(ReleaseChannel.stable.siblingDownloadURL == ReleaseChannel.downloadPageURL)
        #expect(ReleaseChannel.preview.siblingDownloadURL == ReleaseChannel.downloadPageURL)
        #expect(ReleaseChannel.debug.siblingDownloadURL == nil)
    }

    @Test func installedApplicationURLFiltersOutNonInstalledLocations() {
        let home = URL(fileURLWithPath: "/Users/tester", isDirectory: true)
        #expect(ReleaseChannel.isInstalledApplicationURL(
            URL(fileURLWithPath: "/Applications/Tecolot Preview.app"),
            homeDirectory: home
        ))
        #expect(ReleaseChannel.isInstalledApplicationURL(
            URL(fileURLWithPath: "/Users/tester/Applications/Tecolot Preview.app"),
            homeDirectory: home
        ))
        #expect(!ReleaseChannel.isInstalledApplicationURL(
            URL(fileURLWithPath: "/Users/tester/.Trash/Tecolot Preview.app"),
            homeDirectory: home
        ))
        #expect(!ReleaseChannel.isInstalledApplicationURL(
            URL(fileURLWithPath: "/Volumes/Tecolot Preview 1.0/Tecolot Preview.app"),
            homeDirectory: home
        ))
        #expect(!ReleaseChannel.isInstalledApplicationURL(
            URL(fileURLWithPath: "/Users/tester/Library/Developer/Xcode/DerivedData/Tecolot/Tecolot Preview.app"),
            homeDirectory: home
        ))
    }

    @MainActor
    @Test func openOrInstallSiblingRoutesBasedOnInstallation() {
        let home = URL(fileURLWithPath: "/Users/tester", isDirectory: true)
        let trashApp = URL(fileURLWithPath: "/Users/tester/.Trash/Tecolot Preview.app")
        let dmgApp = URL(fileURLWithPath: "/Volumes/Tecolot Preview/Tecolot Preview.app")
        let userApp = URL(fileURLWithPath: "/Users/tester/Applications/Tecolot Preview.app")
        let systemApp = URL(fileURLWithPath: "/Applications/Tecolot Preview.app")
        var openedApp: URL?
        var openedWebURL: URL?

        // Ignores Trash/DMG and prefers /Applications over ~/Applications.
        ReleaseChannel.stable.openOrInstallSibling(
            lookup: { id in
                #expect(id == ReleaseChannel.previewBundleIdentifier)
                return [trashApp, dmgApp, userApp, systemApp]
            },
            homeDirectory: home,
            openApplication: { openedApp = $0 },
            openURL: { openedWebURL = $0 }
        )
        #expect(openedApp == systemApp)
        #expect(openedWebURL == nil)

        // Falls back to download page when only Trash/DMG copies exist.
        openedApp = nil
        openedWebURL = nil
        ReleaseChannel.preview.openOrInstallSibling(
            lookup: { id in
                #expect(id == ReleaseChannel.stableBundleIdentifier)
                return [trashApp, dmgApp]
            },
            homeDirectory: home,
            openApplication: { openedApp = $0 },
            openURL: { openedWebURL = $0 }
        )
        #expect(openedApp == nil)
        #expect(openedWebURL == ReleaseChannel.downloadPageURL)
    }

    @Test func runtimeDirectorySeparatesChannels() {
        #expect(RuntimeDirectory.defaultDirectoryName(infoChannel: "stable", bundleIdentifier: nil) == "tecolot")
        #expect(RuntimeDirectory.defaultDirectoryName(infoChannel: "preview", bundleIdentifier: nil) == "tecolot-preview")
        #expect(RuntimeDirectory.defaultDirectoryName(infoChannel: "debug", bundleIdentifier: nil) == "tecolot-debug")
        #expect(RuntimeDirectory.defaultDirectoryName(infoChannel: nil, bundleIdentifier: "com.tirania.Tecolot") == "tecolot")
        #expect(RuntimeDirectory.defaultDirectoryName(infoChannel: nil, bundleIdentifier: "com.tirania.Tecolot.preview") == "tecolot-preview")
        #expect(RuntimeDirectory.defaultDirectoryName(infoChannel: nil, bundleIdentifier: "com.tirania.Tecolot.debug") == "tecolot-debug")
        #expect(RuntimeDirectory.defaultDirectoryName(infoChannel: nil, bundleIdentifier: nil) == "tecolot")
    }

    @Test func legacyMigrationSkipsOnlyPreview() {
        #expect(AppModel.shouldMigrateLegacyApplicationSupport(for: .stable))
        #expect(!AppModel.shouldMigrateLegacyApplicationSupport(for: .preview))
        #expect(AppModel.shouldMigrateLegacyApplicationSupport(for: .debug))
    }
}
