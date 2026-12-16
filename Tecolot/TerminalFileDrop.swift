import AppKit

enum TerminalFileDrop {
    /// Legacy filename array pasteboard type used by Terminal.app and older/cross-platform drag sources.
    static let filenamesPasteboardType = NSPasteboard.PasteboardType("NSFilenamesPboardType")

    /// Pasteboard types that can carry dragged filenames, file URLs, or raw images.
    static let draggedTypes: [NSPasteboard.PasteboardType] = [
        .fileURL,
        filenamesPasteboardType,
        .URL,
        .png,
        .tiff,
    ]

    /// Destination directory for materialized clipboard/dropped images. Tests can override this.
    @MainActor
    static var temporaryImageDirectory: URL = FileManager.default.temporaryDirectory

    @MainActor
    private static var cachedImagePaste: (pasteboardName: NSPasteboard.Name, changeCount: Int, urls: [URL])?

    @MainActor
    static func dragOperation(for sender: any NSDraggingInfo) -> NSDragOperation {
        let mask = sender.draggingSourceOperationMask
        let operation: NSDragOperation
        if mask.contains(.copy) {
            operation = .copy
        } else if mask.contains(.generic) {
            operation = .generic
        } else {
            return []
        }
        guard canAcceptDrop(from: sender.draggingPasteboard) else {
            return []
        }
        return operation
    }

    @MainActor
    static func canAcceptDrop(from pasteboard: NSPasteboard) -> Bool {
        hasFileURLs(in: pasteboard) || hasImageData(in: pasteboard)
    }

    @MainActor
    static func hasFileURLs(in pasteboard: NSPasteboard) -> Bool {
        if pasteboard.canReadObject(
            forClasses: [NSURL.self],
            options: [.urlReadingFileURLsOnly: true]
        ) {
            return true
        }
        return legacyFilenames(in: pasteboard) != nil || publicURLFilePaths(in: pasteboard) != nil
    }

    @MainActor
    static func hasImageData(in pasteboard: NSPasteboard) -> Bool {
        if let types = pasteboard.types, types.contains(.png) || types.contains(.tiff) {
            return true
        }
        if let items = pasteboard.pasteboardItems {
            return items.contains { item in
                item.types.contains(.png) || item.types.contains(.tiff)
            }
        }
        return false
    }

    @MainActor
    static func filePaths(from pasteboard: NSPasteboard) -> [String]? {
        if let urls = pasteboard.readObjects(
            forClasses: [NSURL.self],
            options: [.urlReadingFileURLsOnly: true]
        ) as? [NSURL], !urls.isEmpty {
            let paths = urls.compactMap { nsURL -> String? in
                guard nsURL.isFileURL else {
                    return nil
                }
                return resolvedPath(for: nsURL)
            }
            if !paths.isEmpty {
                return paths
            }
        }
        if let legacy = legacyFilenames(in: pasteboard) {
            return legacy
        }
        return publicURLFilePaths(in: pasteboard)
    }

    @MainActor
    static func text(from pasteboard: NSPasteboard, dialect: TerminalShellDialect) -> String? {
        guard let paths = filePaths(from: pasteboard), !paths.isEmpty else {
            return nil
        }
        return formatPaths(paths, dialect: dialect)
    }

    /// Formats a drop or non-text pasteboard: existing file URLs/filenames always take precedence over raw image data.
    @MainActor
    static func dropText(from pasteboard: NSPasteboard, dialect: TerminalShellDialect) -> String? {
        text(from: pasteboard, dialect: dialect) ?? imageText(from: pasteboard, dialect: dialect)
    }

    /// Writes each PNG (or TIFF converted to PNG) image item on `pasteboard` to a temporary file
    /// and returns their shell-quoted paths joined with spaces and a trailing space.
    @MainActor
    static func imageText(from pasteboard: NSPasteboard, dialect: TerminalShellDialect) -> String? {
        let urls = materializeImages(from: pasteboard)
        guard !urls.isEmpty else {
            return nil
        }
        return formatPaths(urls.map(\.path), dialect: dialect)
    }

    @MainActor
    static func materializeImages(from pasteboard: NSPasteboard) -> [URL] {
        guard hasImageData(in: pasteboard) else {
            return []
        }
        let blobs = pngBlobs(from: pasteboard)
        guard !blobs.isEmpty else {
            return []
        }
        let changeCount = pasteboard.changeCount
        if let cached = cachedImagePaste,
           cached.pasteboardName == pasteboard.name,
           cached.changeCount == changeCount,
           cached.urls.count == blobs.count,
           zip(cached.urls, blobs).allSatisfy({ url, expected in
               (try? Data(contentsOf: url)) == expected
           }) {
            return cached.urls
        }
        let directory = temporaryImageDirectory
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var urls: [URL] = []
        urls.reserveCapacity(blobs.count)
        for blob in blobs {
            let url = directory.appendingPathComponent("tecolot-image-\(UUID().uuidString).png")
            do {
                try blob.write(to: url, options: .atomic)
                urls.append(url)
            } catch {
                for written in urls {
                    try? FileManager.default.removeItem(at: written)
                }
                return []
            }
        }
        cachedImagePaste = (pasteboard.name, changeCount, urls)
        return urls
    }

    @MainActor
    static func materializeImage(from pasteboard: NSPasteboard) -> URL? {
        materializeImages(from: pasteboard).first
    }

    private static func formatPaths(_ paths: [String], dialect: TerminalShellDialect) -> String? {
        var arguments: [String] = []
        arguments.reserveCapacity(paths.count)
        for path in paths {
            guard let argument = shellQuotedPath(path, dialect: dialect) else {
                return nil
            }
            arguments.append(argument)
        }
        return arguments.joined(separator: " ") + " "
    }

    @MainActor
    private static func pngBlobs(from pasteboard: NSPasteboard) -> [Data] {
        if let items = pasteboard.pasteboardItems, !items.isEmpty {
            var blobs: [Data] = []
            for item in items {
                if let png = pngData(from: item) {
                    blobs.append(png)
                }
            }
            if !blobs.isEmpty {
                return blobs
            }
        }
        if let png = pasteboard.data(forType: .png), !png.isEmpty {
            return [png]
        }
        if let tiff = pasteboard.data(forType: .tiff), !tiff.isEmpty,
           let converted = convertTIFFToPNG(tiff) {
            return [converted]
        }
        return []
    }

    @MainActor
    private static func pngData(from item: NSPasteboardItem) -> Data? {
        if let png = item.data(forType: .png), !png.isEmpty {
            return png
        }
        if let tiff = item.data(forType: .tiff), !tiff.isEmpty {
            return convertTIFFToPNG(tiff)
        }
        return nil
    }

    private static func convertTIFFToPNG(_ tiff: Data) -> Data? {
        guard let rep = NSBitmapImageRep(data: tiff),
              let png = rep.representation(using: .png, properties: [:]),
              !png.isEmpty
        else {
            return nil
        }
        return png
    }

    private static func resolvedPath(for nsURL: NSURL) -> String? {
        if nsURL.isFileReferenceURL(), let pathURL = nsURL.filePathURL {
            return pathURL.path
        }
        return nsURL.path
    }

    @MainActor
    private static func legacyFilenames(in pasteboard: NSPasteboard) -> [String]? {
        guard pasteboard.types?.contains(filenamesPasteboardType) == true,
              let paths = pasteboard.propertyList(forType: filenamesPasteboardType) as? [String]
        else {
            return nil
        }
        let nonEmpty = paths.filter { !$0.isEmpty }
        return nonEmpty.isEmpty ? nil : nonEmpty
    }

    @MainActor
    private static func publicURLFilePaths(in pasteboard: NSPasteboard) -> [String]? {
        guard pasteboard.types?.contains(.URL) == true,
              let items = pasteboard.pasteboardItems
        else {
            return nil
        }
        var paths: [String] = []
        for item in items {
            guard let raw = item.string(forType: .URL),
                  let nsURL = NSURL(string: raw),
                  nsURL.isFileURL,
                  let path = resolvedPath(for: nsURL),
                  !path.isEmpty
            else {
                continue
            }
            paths.append(path)
        }
        return paths.isEmpty ? nil : paths
    }

    /// Produces one literal argument at an ordinary shell argument boundary,
    /// outside an already-open quote. Never emits literal C0 or DEL characters.
    /// Unknown destinations use a compatibility fallback with no parsing guarantee.
    static func shellQuotedPath(_ path: String, dialect: TerminalShellDialect) -> String? {
        guard
            !path.unicodeScalars.contains(where: {
                $0.value == 0
            }) else {
            return nil
        }
        if dialect == .unknown {
            return fallbackEscapedPath(path)
        }

        let safe = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789/_-.:")
        // Nushell expands unquoted components of three or more dots into parent paths.
        let expandsMultiDots = dialect == .nushell && path.split(separator: "/").contains {
            $0.count >= 3 && $0.allSatisfy {
                $0 == "."
            }
        }
        if
            !path.isEmpty, !expandsMultiDots, path.unicodeScalars.allSatisfy({
                safe.contains($0)
            }) {
            return path
        }
        let quote = dialect == .nushell || dialect == .elvish ? "\"" : "'"
        var result = quote
        for scalar in path.unicodeScalars {
            switch (dialect, scalar.value) {
            case (.bash, 1...31), (.bash, 127), (.zsh, 1...31), (.zsh, 127):
                result += "'$'\\x" + hex(scalar) + "''"
            case (.fish, 1...31), (.fish, 127):
                result += "'\\x" + hex(scalar) + "'"
            case (.nushell, 1...31), (.nushell, 127):
                result += "\\u{" + hex(scalar) + "}"
            case (.elvish, 1...31), (.elvish, 127):
                result += "\\x" + hex(scalar)
            case (.bash, 39), (.zsh, 39):
                result += "'\\''"
            case (.fish, 39), (.fish, 92), (.nushell, 34), (.nushell, 92),
                 (.elvish, 34), (.elvish, 92):
                result += "\\"
                result.unicodeScalars.append(scalar)
            default:
                result.unicodeScalars.append(scalar)
            }
        }
        return result + quote
    }

    private static func hex(_ scalar: Unicode.Scalar) -> String {
        let digits = String(scalar.value, radix: 16)
        return digits.count == 1 ? "0" + digits : digits
    }

    private static func fallbackEscapedPath(_ path: String) -> String {
        // Ghostty.Shell.escape's printable character set. Sanitize controls
        // first so even the generated backslashes are escaped. These paths may
        // intentionally fail to resolve; an unknown parser is not made safe.
        let escaped = CharacterSet(charactersIn: "\\ ()[]{}<>\"'`!#$&;|*?\t")
        var printable = ""
        for scalar in path.unicodeScalars {
            if scalar.value < 32 || scalar.value == 127 {
                printable += "\\x" + hex(scalar)
            } else {
                printable.unicodeScalars.append(scalar)
            }
        }
        var result = ""
        for scalar in printable.unicodeScalars {
            if escaped.contains(scalar) {
                result += "\\"
            }
            result.unicodeScalars.append(scalar)
        }
        return result
    }
}
