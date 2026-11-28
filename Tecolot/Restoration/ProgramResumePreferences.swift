//
//  ProgramResumePreferences.swift
//  Tecolot
//
//  Stores OSC 7577 preferences and applies live mode changes to open panes.
//

import Foundation
import TecolotSessionDirectory

/// Policy controlling whether Tecolot surfaces `OSC7577_TOKEN` and resumes
/// programs reported via OSC 7577.
enum ProgramResumeMode: String, CaseIterable, Identifiable, Sendable {
    /// Injects `OSC7577_TOKEN` and shows a non-blocking Ask banner on restore.
    case ask
    /// Automatically resumes programs matching `ResumeTrustStore`; unrecognized
    /// programs still show the Ask banner.
    case automatic
    /// Does not inject `OSC7577_TOKEN`, ignores OSC 7577, and removes saved records.
    case off

    var id: String { rawValue }

    var title: String {
        switch self {
        case .ask:
            return "Ask before resuming"
        case .automatic:
            return "Resume trusted programs automatically"
        case .off:
            return "Off"
        }
    }
}

enum ProgramResumePreferences {
    nonisolated static let modeKey = "programResumeMode"
    nonisolated static let defaultMode: ProgramResumeMode = .ask

    nonisolated static let useOsc7FallbackKey = "programResumeUseOsc7Fallback"
    nonisolated static let defaultUseOsc7Fallback = false

    nonisolated static let allowRootKey = "programResumeAllowRoot"
    nonisolated static let defaultAllowRoot = false

    nonisolated static func mode(defaults: UserDefaults = .standard) -> ProgramResumeMode {
        guard let raw = defaults.string(forKey: modeKey),
              let parsed = ProgramResumeMode(rawValue: raw) else {
            return defaultMode
        }
        return parsed
    }

    nonisolated static func useOsc7Fallback(defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: useOsc7FallbackKey) as? Bool ?? defaultUseOsc7Fallback
    }

    nonisolated static func allowRoot(defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: allowRootKey) as? Bool ?? defaultAllowRoot
    }

    nonisolated static func isEnabled(defaults: UserDefaults = .standard) -> Bool {
        mode(defaults: defaults) != .off
    }

    /// Applies a live mode change across all open panes and saved stores.
    /// Switching to `.off` immediately clears live records, dismisses Ask banners,
    /// strips saved `resumeProgram` fields, and removes `resume.json` files.
    @MainActor
    static func handleModeChange(to newMode: ProgramResumeMode, defaults: UserDefaults = .standard) {
        let enabled = newMode != .off
        let allowRoot = Self.allowRoot(defaults: defaults)
        for controller in TerminalSessionRegistry.shared.allControllers {
            controller.applyProgramResumePolicyChange(enabled: enabled, allowRoot: allowRoot)
        }
        if !enabled {
            RestoreStore.shared.purgeSavedResumePrograms()
            let states = RestoreStore.shared.sessionStates
            Task.detached(priority: .utility) {
                states.removeAllResumes()
            }
        }
    }
}
