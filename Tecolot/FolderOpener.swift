//
//  FolderOpener.swift
//  Tecolot
//
//  Opens terminals at folders handed over by Finder: the "New Tecolot
//  Window Here" and "New Tecolot Tab Here" services (declared under
//  NSServices in Info.plist) that Finder lists in its context menu. Also
//  the folders that other apps, the `open` command and drops on the Dock
//  icon ask Tecolot to open (declared under CFBundleDocumentTypes).
//

import AppKit

@MainActor
enum FolderOpener {
    /// Opens each folder in a new window. Each window cascades from the
    /// window before it: Finder is the active app when a service runs, so
    /// there is no key window to cascade from, and the windows would
    /// otherwise all open centered, one on top of the other. `activate`
    /// is false when the caller decides if the app comes to the front.
    static func openWindows(at directories: [String], activate: Bool = true) {
        var previous = WindowOpener.frontTerminalWindow()
        for directory in directories {
            var spec = LaunchSpec(workingDirectory: directory)
            spec.activate = activate
            previous = WindowOpener.openWindow(spec: spec, cascadeFrom: previous) ?? previous
        }
    }

    /// Opens the folders as tabs of the front terminal window.
    static func openTabs(at directories: [String]) {
        for directory in directories {
            let front = TerminalSessionRegistry.shared.controller(for: WindowOpener.frontTerminalWindow())
            WindowOpener.openTab(spec: tabSpec(directory: directory, frontProfileID: front?.profile.id))
        }
    }

    /// The tab for a folder. It keeps the front tab's profile when the
    /// General setting says so, but it always runs locally in the folder:
    /// a Finder folder is never a path on a remote host.
    static func tabSpec(
        directory: String,
        frontProfileID: TerminalProfile.ID?,
        defaults: UserDefaults = .standard
    ) -> LaunchSpec {
        var spec = WindowOpener.inheritedTabSpec(
            profileID: frontProfileID,
            workingDirectory: nil,
            remoteDestination: nil,
            defaults: defaults
        )
        spec.workingDirectory = directory
        return spec
    }

    /// The paths of the URLs that name local folders. A Finder alias
    /// changes to the folder it points to. Anything else (a file, a remote
    /// URL, a folder deleted since) is skipped.
    static func directories(from urls: [URL]) -> [String] {
        urls.compactMap { url in
            guard url.isFileURL else {
                return nil
            }
            let target = resolvingFinderAlias(url)
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: target.path, isDirectory: &isDirectory), isDirectory.boolValue else {
                return nil
            }
            return target.path
        }
    }

    /// The target of a Finder alias file. A symbolic link stays as it is:
    /// the shell follows it, and the path keeps the name the person chose.
    /// The alias is not resolved if that needs a volume to be mounted.
    private static func resolvingFinderAlias(_ url: URL) -> URL {
        let values = try? url.resourceValues(forKeys: [.isAliasFileKey, .isSymbolicLinkKey])
        guard values?.isAliasFile == true, values?.isSymbolicLink != true else {
            return url
        }
        return (try? URL(resolvingAliasFileAt: url, options: [.withoutUI, .withoutMounting])) ?? url
    }
}

/// The target of the services that Info.plist declares under NSServices.
/// Each NSMessage names a method here, called as `<message>:userData:error:`.
@MainActor
final class FolderServiceProvider: NSObject {
    /// The requests that arrive before the windows of the last quit are
    /// restored, or nil after that. A service can launch the app, and its
    /// request can arrive before the restoration: the folders must open
    /// after the restored windows, on top of them.
    private var pendingRequests: [() -> Void]? = []

    /// Opens the folders that the app was asked to open, each in a new
    /// window. This is not a service, but it can launch the app as one can.
    /// Launch Services activates the app, unless the caller asks it not to
    /// (`open -g`), so the windows must not activate it themselves.
    func openWindows(at urls: [URL]) {
        let directories = FolderOpener.directories(from: urls)
        guard !directories.isEmpty else {
            return
        }
        perform {
            FolderOpener.openWindows(at: directories, activate: false)
        }
    }

    @objc func openWindowHere(
        _ pasteboard: NSPasteboard,
        userData: String?,
        error: AutoreleasingUnsafeMutablePointer<NSString>
    ) {
        guard let directories = directories(on: pasteboard, error: error) else {
            return
        }
        perform {
            FolderOpener.openWindows(at: directories)
        }
    }

    @objc func openTabHere(
        _ pasteboard: NSPasteboard,
        userData: String?,
        error: AutoreleasingUnsafeMutablePointer<NSString>
    ) {
        guard let directories = directories(on: pasteboard, error: error) else {
            return
        }
        perform {
            FolderOpener.openTabs(at: directories)
        }
    }

    /// Runs the requests that arrived during the launch. Requests that
    /// arrive after this run at once.
    func finishStartup() {
        guard let requests = pendingRequests else {
            return
        }
        pendingRequests = nil
        for request in requests {
            request()
        }
    }

    private func perform(_ request: @escaping () -> Void) {
        if pendingRequests == nil {
            request()
        } else {
            pendingRequests?.append(request)
        }
    }

    /// The folders on the pasteboard. When there is no folder, sets the
    /// error message for the services system and returns nil.
    private func directories(
        on pasteboard: NSPasteboard,
        error: AutoreleasingUnsafeMutablePointer<NSString>
    ) -> [String]? {
        let objects = pasteboard.readObjects(
            forClasses: [NSURL.self],
            options: [.urlReadingFileURLsOnly: true]
        )
        let directories = FolderOpener.directories(from: objects as? [URL] ?? [])
        guard !directories.isEmpty else {
            error.pointee = "Tecolot can open only folders. The item is not a folder, or it was moved or deleted." as NSString
            return nil
        }
        return directories
    }
}
