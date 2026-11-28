//
// ProgramResumeMessage.swift
// TecolotWire
//
// Optional wire messages that update or read OSC 7577 state in a helper.
// Older helpers ignore `setProgramResume` and reject `getProgramResume`
// with `.unsupported`.
//

/// Updates OSC 7577 tracking state in a running helper and optionally clears records.
public struct SetProgramResumeMessage: WireMessage, Hashable {
    public static let kind = MessageKind.setProgramResume
    public var enabled: Bool
    public var allowRoot: Bool
    public var clearRecords: Bool

    public init(enabled: Bool, allowRoot: Bool, clearRecords: Bool) {
        self.enabled = enabled
        self.allowRoot = allowRoot
        self.clearRecords = clearRecords
    }

    public init(from reader: inout WireReader) throws(WireError) {
        enabled = try reader.bool()
        allowRoot = try reader.bool()
        clearRecords = try reader.bool()
    }

    public func encode(to writer: inout WireWriter) {
        writer.bool(enabled)
        writer.bool(allowRoot)
        writer.bool(clearRecords)
    }
}

/// Requests the helper's current OSC 7577 tracker snapshot.
public struct GetProgramResumeMessage: WireMessage, Hashable {
    public static let kind = MessageKind.getProgramResume

    public init() {}

    public init(from _: inout WireReader) throws(WireError) {}

    public func encode(to _: inout WireWriter) {}
}

/// Carries a JSON-encoded `ProgramResumeSnapshot` from the helper to the client.
public struct ProgramResumeInfoMessage: WireMessage, Hashable {
    public static let kind = MessageKind.programResumeInfo
    public var json: [UInt8]

    public init(json: [UInt8]) {
        self.json = json
    }

    public init(from reader: inout WireReader) throws(WireError) {
        json = try reader.blob(limit: 65_536)
    }

    public func encode(to writer: inout WireWriter) {
        writer.blob(json)
    }
}
