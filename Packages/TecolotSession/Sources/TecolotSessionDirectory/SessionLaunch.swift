//
// SessionLaunch.swift
// TecolotSessionDirectory
//
// The description of a new session. The app (or the bridge on a remote
// host) builds it from the profile; the helper reads it as JSON.
//

import Foundation
import TecolotWire

public struct SessionTheme: Codable, Hashable, Sendable {
    /// The first 16 ANSI colors.
    public var palette: [WireRGBCodable]
    public var foreground: WireRGBCodable
    public var background: WireRGBCodable
    public var cursor: WireRGBCodable?

    public init(
        palette: [WireRGBCodable],
        foreground: WireRGBCodable,
        background: WireRGBCodable,
        cursor: WireRGBCodable? = nil
    ) {
        self.palette = palette
        self.foreground = foreground
        self.background = background
        self.cursor = cursor
    }
}

/// `WireRGB` with a Codable form for JSON control payloads.
public struct WireRGBCodable: Codable, Hashable, Sendable {
    public var r: UInt16
    public var g: UInt16
    public var b: UInt16

    public init(r: UInt16, g: UInt16, b: UInt16) {
        self.r = r
        self.g = g
        self.b = b
    }

    public init(_ rgb: WireRGB) {
        self.init(r: rgb.red, g: rgb.green, b: rgb.blue)
    }
    public var wire: WireRGB {
        WireRGB(red: r, green: g, blue: b)
    }
}

public struct SessionLaunch: Codable, Hashable, Sendable {
    public var executable: String
    /// Arguments after argv[0].
    public var arguments: [String]
    /// argv[0]; for example "-zsh" for a login shell. Nil uses `executable`.
    public var argv0: String?
    /// The complete environment as "NAME=value" entries.
    public var environment: [String]
    public var workingDirectory: String?
    public var columns: Int
    public var rows: Int
    public var cellWidth: Int
    public var cellHeight: Int
    public var scrollback: Int
    public var termName: String
    /// `CursorStyle` case index (see `WireCursor.style`).
    public var cursorStyle: UInt8
    public var featureReport: String?
    /// Nil disables screen checksum reports for launches saved by older versions.
    public var screenChecksumReports: Bool?
    /// Nil disables Sixel reporting in DA1 for launches saved by older versions.
    public var reportSixel: Bool?
    public var theme: SessionTheme?
    /// Free-form values for the session browser (profile name, and so on).
    public var labels: [String: String]
    /// Kitty graphics: the decoded bytes kept for each screen (0 turns the
    /// protocol off). Nil keeps SwiftTerm's default.
    public var kittyGraphicsStorageLimit: UInt32?
    /// Kitty graphics: `KittyGraphicsConfiguration.LocalMediaPolicy` bits.
    public var kittyGraphicsLocalMedia: UInt8?
    /// The durable state directory (DurableStateDirectory). The helper saves
    /// the session there when the system ends it. Nil saves nothing.
    public var stateDirectory: String?
    /// The most rows of scrollback that the helper saves; 0 saves no text.
    public var restoreRows: Int?
    /// Text to show before the shell starts: the scrollback of the session
    /// that this one replaces, and the separator. Only SGR sequences.
    public var replay: String?
    /// Whether the helper injects a per-PTY `OSC7577_TOKEN` and tracks OSC 7577.
    /// Nil defaults to true (unless running as root without `allowRootProgramResume`).
    public var enableProgramResume: Bool?
    /// Explicit opt-in to permit OSC 7577 when running as root or elevated.
    public var allowRootProgramResume: Bool?
    /// Seed record inherited by a resumed process until it reports, clears, rejects, or exits.
    public var initialResumeRecord: ProgramResumeRecord?
    /// Optional one-time handoff file path passed via `TECOLOT_RESUME_FILE` at spawn time
    /// (not stored in `environment` so it never persists to `state.json`).
    public var resumeHandoffPath: String?

    public init(
        executable: String,
        arguments: [String] = [],
        argv0: String? = nil,
        environment: [String],
        workingDirectory: String? = nil,
        columns: Int = 80,
        rows: Int = 24,
        cellWidth: Int = 0,
        cellHeight: Int = 0,
        scrollback: Int = 100_000,
        termName: String = "xterm-256color",
        cursorStyle: UInt8 = 0,
        featureReport: String? = nil,
        screenChecksumReports: Bool? = nil,
        reportSixel: Bool? = nil,
        theme: SessionTheme? = nil,
        labels: [String: String] = [:],
        kittyGraphicsStorageLimit: UInt32? = nil,
        kittyGraphicsLocalMedia: UInt8? = nil,
        stateDirectory: String? = nil,
        restoreRows: Int? = nil,
        replay: String? = nil,
        enableProgramResume: Bool? = nil,
        allowRootProgramResume: Bool? = nil,
        initialResumeRecord: ProgramResumeRecord? = nil,
        resumeHandoffPath: String? = nil
    ) {
        self.executable = executable
        self.arguments = arguments
        self.argv0 = argv0
        self.environment = environment
        self.workingDirectory = workingDirectory
        self.columns = columns
        self.rows = rows
        self.cellWidth = cellWidth
        self.cellHeight = cellHeight
        self.scrollback = scrollback
        self.termName = termName
        self.cursorStyle = cursorStyle
        self.featureReport = featureReport
        self.screenChecksumReports = screenChecksumReports
        self.reportSixel = reportSixel
        self.theme = theme
        self.labels = labels
        self.kittyGraphicsStorageLimit = kittyGraphicsStorageLimit
        self.kittyGraphicsLocalMedia = kittyGraphicsLocalMedia
        self.stateDirectory = stateDirectory
        self.restoreRows = restoreRows
        self.replay = replay
        self.enableProgramResume = enableProgramResume
        self.allowRootProgramResume = allowRootProgramResume
        self.initialResumeRecord = initialResumeRecord
        self.resumeHandoffPath = resumeHandoffPath
    }
}
