import Foundation
import Testing
@testable import Tecolot

@MainActor
struct FolderOpenerTests {
    @Test func keepsOnlyLocalFolders() throws {
        let root = try Self.makeRoot()
        defer {
            try? FileManager.default.removeItem(at: root)
        }
        let folder = root.appendingPathComponent("folder with spaces", isDirectory: true)
        let file = root.appendingPathComponent("file.txt")
        let missing = root.appendingPathComponent("missing", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data().write(to: file)

        let directories = FolderOpener.directories(from: [
            folder,
            file,
            missing,
            URL(string: "https://example.com/folder")!
        ])

        #expect(directories == [folder.path])
    }

    @Test func resolvesFinderAliasesButKeepsSymbolicLinks() throws {
        let root = try Self.makeRoot()
        defer {
            try? FileManager.default.removeItem(at: root)
        }
        let folder = root.appendingPathComponent("target", isDirectory: true)
        let file = root.appendingPathComponent("file.txt")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data().write(to: file)
        let folderAlias = root.appendingPathComponent("folder alias")
        let fileAlias = root.appendingPathComponent("file alias")
        try URL.writeBookmarkData(try folder.bookmarkData(options: .suitableForBookmarkFile), to: folderAlias)
        try URL.writeBookmarkData(try file.bookmarkData(options: .suitableForBookmarkFile), to: fileAlias)
        let link = root.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: folder)

        let directories = FolderOpener.directories(from: [folderAlias, fileAlias, link])

        // The resolved alias can name the folder through /private, so
        // compare the resolved paths.
        #expect(directories.count == 2)
        #expect(directories.first.map(Self.resolved) == Self.resolved(folder.path))
        #expect(directories.last == link.path)
    }

    @Test func folderTabKeepsTheFrontProfileAndRunsLocallyInTheFolder() throws {
        let suite = "FolderOpenerTabSpec-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let profileID = UUID()

        let spec = FolderOpener.tabSpec(directory: "/tmp/project", frontProfileID: profileID, defaults: defaults)

        #expect(spec.profileID == profileID)
        #expect(spec.workingDirectory == "/tmp/project")
        #expect(spec.remoteDestination == nil)
        #expect(spec.persistent == false)
    }

    @Test func folderTabFollowsTheProfileSettingButAlwaysUsesTheFolder() throws {
        let suite = "FolderOpenerTabSpec-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(false, forKey: WindowOpener.newTabsUseCurrentProfileKey)
        defaults.set(false, forKey: WindowOpener.newTabsUseCurrentDirectoryKey)

        let spec = FolderOpener.tabSpec(directory: "/tmp/project", frontProfileID: UUID(), defaults: defaults)

        #expect(spec.profileID == nil)
        #expect(spec.workingDirectory == "/tmp/project")
        #expect(spec.remoteDestination == nil)
    }

    private static func makeRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("TecolotFolderOpener-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    private static func resolved(_ path: String) -> String {
        URL(fileURLWithPath: path).resolvingSymlinksInPath().path
    }
}
