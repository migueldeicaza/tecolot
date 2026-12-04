//
//  FolderOpener.swift
//  Tecolot
//
//  Opens terminals at folders handed over by Finder: the "New Tecolot
//  Window Here" and "New Tecolot Tab Here" services (declared under
//  NSServices in Info.plist) that Finder lists in its context menu.
//

import AppKit

@MainActor
enum FolderOpener {
    static func openWindows(at urls: [URL]) {
        for directory in directories(from: urls) {
            WindowOpener.openWindow(spec: LaunchSpec(workingDirectory: directory))
        }
    }

    /// Opens the folders as tabs of the front terminal window. The tabs keep
    /// the front tab's profile when the General setting says so, but always
    /// run locally: a Finder folder is never a path on a remote host.
    static func openTabs(at urls: [URL]) {
        for directory in directories(from: urls) {
            let front = TerminalSessionRegistry.shared.controller(for: WindowOpener.frontTerminalWindow())
            var spec = WindowOpener.inheritedTabSpec(
                profileID: front?.profile.id,
                workingDirectory: nil,
                remoteDestination: nil
            )
            spec.workingDirectory = directory
            WindowOpener.openTab(spec: spec)
        }
    }

    /// The paths of the URLs that name local folders. Anything else (a file,
    /// a remote URL, a folder deleted since) is skipped.
    static func directories(from urls: [URL]) -> [String] {
        urls.compactMap { url in
            guard url.isFileURL else {
                return nil
            }
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory), isDirectory.boolValue else {
                return nil
            }
            return url.path
        }
    }
}

/// The target of the services that Info.plist declares under NSServices.
/// Each NSMessage names a method here, called as `<message>:userData:error:`.
@MainActor
final class FolderServiceProvider: NSObject {
    @objc func openWindowHere(
        _ pasteboard: NSPasteboard,
        userData: String?,
        error: AutoreleasingUnsafeMutablePointer<NSString>
    ) {
        FolderOpener.openWindows(at: fileURLs(on: pasteboard))
    }

    @objc func openTabHere(
        _ pasteboard: NSPasteboard,
        userData: String?,
        error: AutoreleasingUnsafeMutablePointer<NSString>
    ) {
        FolderOpener.openTabs(at: fileURLs(on: pasteboard))
    }

    private func fileURLs(on pasteboard: NSPasteboard) -> [URL] {
        let objects = pasteboard.readObjects(
            forClasses: [NSURL.self],
            options: [.urlReadingFileURLsOnly: true]
        )
        return objects as? [URL] ?? []
    }
}
