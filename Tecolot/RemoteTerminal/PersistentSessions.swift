//
//  PersistentSessions.swift
//  Tecolot
//
//  Creates, lists and ends persistent sessions on this Mac. Each session is
//  a tecolot-sessiond process that keeps running when its pane closes or the
//  app quits.
//

import Foundation
import SwiftTerm
import TecolotSessionDirectory
import TecolotTransport

enum PersistentSessionError: LocalizedError {
    case helperMissing

    var errorDescription: String? {
        switch self {
        case .helperMissing:
            return "The session helper (tecolot-sessiond) is missing from the application."
        }
    }
}

enum PersistentSessions {
    /// The helper next to the app executable.
    static var helperPath: String? {
        Bundle.main.url(forAuxiliaryExecutable: "tecolot-sessiond")?.path
    }

    static func directory() throws -> SessionDirectory {
        try SessionDirectory.standard()
    }

    /// The running sessions, oldest first.
    static func list() -> [SessionRecord] {
        (try? directory().list()) ?? []
    }

    /// Starts a new session for `profile`.
    static func create(
        profile: TerminalProfile,
        workingDirectory: String?,
        columns: Int,
        rows: Int,
        cellWidth: Int,
        cellHeight: Int
    ) throws -> SessionRecord {
        guard let helperPath else {
            throw PersistentSessionError.helperMissing
        }
        let launch = makeLaunch(
            profile: profile,
            workingDirectory: workingDirectory,
            columns: columns,
            rows: rows,
            cellWidth: cellWidth,
            cellHeight: cellHeight
        )
        return try directory().create(launch, helperPath: helperPath)
    }

    static func makeLaunch(
        profile: TerminalProfile,
        workingDirectory: String?,
        columns: Int,
        rows: Int,
        cellWidth: Int,
        cellHeight: Int
    ) -> SessionLaunch {
        var parameters = ProfileApplier.launchParameters(for: profile, initialDirectory: workingDirectory)
        // The shell outlives this copy of the app; Sparkle can replace the
        // bundle under it. Point its resources at a stable copy.
        if
            let runtime = PersistentRuntimeResources.prepare(),
            let bundle = Bundle.main.resourceURL?.path {
            parameters.environment = parameters.environment.map {
                $0.replacingOccurrences(of: bundle, with: runtime.path)
            }
            parameters.args = parameters.args.map {
                $0.replacingOccurrences(of: bundle, with: runtime.path)
            }
        }
        // The same image limits as a local pane.
        let kitty = ProfileApplier.terminalOptions(for: profile).kittyGraphics
        return SessionLaunch(
            executable: parameters.executable,
            arguments: parameters.args,
            argv0: parameters.execName,
            environment: parameters.environment,
            workingDirectory: parameters.currentDirectory,
            columns: max(2, columns),
            rows: max(2, rows),
            cellWidth: cellWidth,
            cellHeight: cellHeight,
            scrollback: profile.scrollbackLines ?? 100_000,
            termName: profile.termName,
            cursorStyle: cursorStyleIndex(profile.cursorStyle),
            featureReport: TerminalFeatureReporting.featureString(
                linkOsc8: profile.linkOsc8,
                reportSixel: profile.reportSixel
            ),
            screenChecksumReports: profile.screenChecksumReports,
            reportSixel: profile.reportSixel,
            labels: ["profile": profile.name, "profileID": profile.id.uuidString],
            kittyGraphicsStorageLimit: kitty.storageLimitBytesPerScreen,
            kittyGraphicsLocalMedia: kitty.localMediaPolicy.rawValue,
            // The helper saves the session here when the system ends it.
            stateDirectory: RestoreStore.localSessionStates.url.path,
            restoreRows: RestoreStore.restoredRowsLimit,
            enableProgramResume: ProgramResumePreferences.isEnabled(),
            allowRootProgramResume: ProgramResumePreferences.allowRoot()
        )
    }

    static func cursorStyleIndex(_ style: CursorStyle) -> UInt8 {
        switch style {
        case .blinkBlock:
            return 0
        case .steadyBlock:
            return 1
        case .blinkUnderline:
            return 2
        case .steadyUnderline:
            return 3
        case .blinkBar:
            return 4
        case .steadyBar:
            return 5
        }
    }

    static func cursorStyle(_ index: UInt8) -> CursorStyle {
        switch index {
        case 1:
            return .steadyBlock
        case 2:
            return .blinkUnderline
        case 3:
            return .steadyUnderline
        case 4:
            return .blinkBar
        case 5:
            return .steadyBar
        default:
            return .blinkBlock
        }
    }
}

/// Copies the resources that a shell reads while it runs (terminfo and the
/// shell integration) out of the app bundle, once per app version.
enum PersistentRuntimeResources {
    static func prepare() -> URL? {
        guard let bundle = Bundle.main.resourceURL else {
            return nil
        }
        let version = (Bundle.main.infoDictionary?["CFBundleVersion"] as? String) ?? "0"
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            .appendingPathComponent(Bundle.main.bundleIdentifier ?? "com.tirania.Tecolot")
            .appendingPathComponent("Runtime/\(version)", isDirectory: true)
        let manager = FileManager.default
        let marker = base.appendingPathComponent(".complete")
        if manager.fileExists(atPath: marker.path) {
            return base
        }
        do {
            try manager.createDirectory(at: base, withIntermediateDirectories: true)
            for name in ["terminfo", "shell-integration"] {
                let source = bundle.appendingPathComponent(name)
                let target = base.appendingPathComponent(name)
                guard manager.fileExists(atPath: source.path) else {
                    continue
                }
                if manager.fileExists(atPath: target.path) {
                    try manager.removeItem(at: target)
                }
                try manager.copyItem(at: source, to: target)
            }
            manager.createFile(atPath: marker.path, contents: Data())
            return base
        } catch {
            return nil
        }
    }
}

extension PersistentSessions {
    /// Uses the remote login shell and only Tecolot's environment values.
    static func makeRemoteLaunch(
        profile: TerminalProfile,
        destination: String,
        workingDirectory: String? = nil,
        parentEnvironment: [String: String] = ProcessInfo.processInfo.environment
    ) -> RemoteSessionLaunch {
        let allowed = Set(["COLORTERM", "TERM_FEATURES", "LANG"])
        var environment = TerminalEnvironment.base(
            parentEnvironment: parentEnvironment,
            termName: "xterm-256color",
            linkOsc8: profile.linkOsc8,
            reportSixel: profile.reportSixel
        )
            .filter {
                allowed.contains(String($0.prefix {
                    $0 != "="
                }))
            }
        environment.append("TERM_PROGRAM=\(TecolotShellIntegration.terminalProgram)")
        environment.append("TERM_PROGRAM_VERSION=\(TecolotShellIntegration.terminalProgramVersion)")
        let kitty = ProfileApplier.terminalOptions(for: profile).kittyGraphics
        return RemoteSessionLaunch(
            environment: environment,
            workingDirectory: workingDirectory,
            columns: max(2, profile.columns),
            rows: max(2, profile.rows),
            scrollback: profile.scrollbackLines ?? 100_000,
            termName: "xterm-256color",
            cursorStyle: cursorStyleIndex(profile.cursorStyle),
            featureReport: TerminalFeatureReporting.featureString(
                linkOsc8: profile.linkOsc8,
                reportSixel: profile.reportSixel
            ),
            screenChecksumReports: profile.screenChecksumReports,
            reportSixel: profile.reportSixel,
            labels: ["profile": profile.name, "profileID": profile.id.uuidString, "destination": destination],
            kittyGraphicsStorageLimit: kitty.storageLimitBytesPerScreen,
            // Keep the existing file policy for SSH sessions.
            kittyGraphicsLocalMedia: kitty.localMediaPolicy.intersection(.regularFiles).rawValue,
            restoreRows: RestoreStore.restoredRowsLimit,
            enableProgramResume: ProgramResumePreferences.isEnabled(),
            allowRootProgramResume: ProgramResumePreferences.allowRoot(),
            useOsc7ForResumeCwd: ProgramResumePreferences.useOsc7Fallback()
        )
    }
}
