//
// ProcessFacts.swift
// TecolotWire
//
// Pure-stdlib process facts collected on Darwin and carried on
// `SessionInfoMessage` so local and persistent panes match identically.
//

/// Facts about one candidate foreground process. Holds no general command-line
/// arguments beyond `argv0` and interpreter script / Python `-m` module.
public struct ProcessFacts: Hashable, Sendable {
    public static let maxCandidates = 4
    public static let maxShortStringBytes = 256
    public static let maxPathBytes = 4096

    public var pid: Int32
    /// Microseconds since epoch; paired with `pid`, identifies the process instance.
    public var startTime: UInt64
    /// Process name (`pbi_name` up to 31 bytes, or `pbi_comm`); never empty when live.
    public var name: String
    /// Executable path from `proc_pidpath`; nil if unreadable or replaced on disk.
    public var path: String?
    /// `KERN_PROCARGS2` `exec_path` (for example `/opt/homebrew/bin/claude`).
    public var invokedPath: String?
    /// `argv[0]` as currently visible in the process, truncated to 256 UTF-8 bytes.
    public var argv0: String?
    /// For interpreters only: script path, lexically normalised with symlinks kept.
    public var script: String?
    /// For `python -m <module>` only, truncated to 256 UTF-8 bytes.
    public var pythonModule: String?

    public init(
        pid: Int32 = 0,
        startTime: UInt64 = 0,
        name: String,
        path: String? = nil,
        invokedPath: String? = nil,
        argv0: String? = nil,
        script: String? = nil,
        pythonModule: String? = nil
    ) {
        self.pid = pid
        self.startTime = startTime
        self.name = name
        self.path = path
        self.invokedPath = invokedPath
        self.argv0 = argv0
        self.script = script
        self.pythonModule = pythonModule
    }

    /// Truncates `value` to at most `maxBytes` UTF-8 bytes on a Unicode scalar boundary.
    public static func truncateUTF8(_ value: String, maxBytes: Int) -> String {
        guard maxBytes >= 0 else {
            return ""
        }
        guard value.utf8.count > maxBytes else {
            return value
        }
        var result = ""
        result.reserveCapacity(maxBytes)
        var byteCount = 0
        for scalar in value.unicodeScalars {
            let scalarBytes = scalar.utf8.count
            if byteCount + scalarBytes > maxBytes {
                break
            }
            result.unicodeScalars.append(scalar)
            byteCount += scalarBytes
        }
        return result
    }

    /// Returns a copy bounded to the wire decoder limits so encoding can never
    /// produce a message that tears down a session on decode.
    /// Short strings (`name`, `argv0`, `pythonModule`) are truncated at a Unicode
    /// scalar boundary; paths exceeding 4096 UTF-8 bytes are dropped (`nil`)
    /// rather than corrupted by truncating their basename.
    public func boundedForWire() -> ProcessFacts {
        func boundPath(_ value: String?) -> String? {
            guard let value, value.utf8.count <= Self.maxPathBytes else {
                return nil
            }
            return value
        }
        return ProcessFacts(
            pid: pid,
            startTime: startTime,
            name: Self.truncateUTF8(name, maxBytes: Self.maxShortStringBytes),
            path: boundPath(path),
            invokedPath: boundPath(invokedPath),
            argv0: argv0.map { Self.truncateUTF8($0, maxBytes: Self.maxShortStringBytes) },
            script: boundPath(script),
            pythonModule: pythonModule.map { Self.truncateUTF8($0, maxBytes: Self.maxShortStringBytes) }
        )
    }

    init(from reader: inout WireReader) throws(WireError) {
        pid = Int32(clamping: try reader.svarint())
        startTime = try reader.varint()
        name = try reader.string(limit: Self.maxShortStringBytes)
        path = try reader.optionalString(limit: Self.maxPathBytes)
        invokedPath = try reader.optionalString(limit: Self.maxPathBytes)
        argv0 = try reader.optionalString(limit: Self.maxShortStringBytes)
        script = try reader.optionalString(limit: Self.maxPathBytes)
        pythonModule = try reader.optionalString(limit: Self.maxShortStringBytes)
    }

    func encode(to writer: inout WireWriter) {
        writer.svarint(Int64(pid))
        writer.varint(startTime)
        writer.string(name)
        writer.optionalString(path)
        writer.optionalString(invokedPath)
        writer.optionalString(argv0)
        writer.optionalString(script)
        writer.optionalString(pythonModule)
    }
}
