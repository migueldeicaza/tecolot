import Foundation
import Testing
@testable import Tecolot

@MainActor
struct FolderOpenerTests {
    @Test func keepsOnlyLocalFolders() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("TecolotFolderOpener-\(UUID().uuidString)", isDirectory: true)
        let folder = root.appendingPathComponent("folder with spaces", isDirectory: true)
        let file = root.appendingPathComponent("file.txt")
        let missing = root.appendingPathComponent("missing", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data().write(to: file)
        defer {
            try? FileManager.default.removeItem(at: root)
        }

        let directories = FolderOpener.directories(from: [
            folder,
            file,
            missing,
            URL(string: "https://example.com/folder")!
        ])

        #expect(directories == [folder.path])
    }
}
