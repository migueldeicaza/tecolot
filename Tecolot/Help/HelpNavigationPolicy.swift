//
//  HelpNavigationPolicy.swift
//  Tecolot
//
//  Pure navigation-policy decisions for the Help viewer. The viewer is a
//  restricted documentation reader: only the documentation document on the
//  local `tecolot-help` scheme at the expected host may load in the main
//  frame (subresources are validated separately by the scheme handler), and
//  only explicit user-activated HTTP(S) links leave the app, into the default
//  browser.
//

import Foundation
import WebKit

nonisolated enum HelpNavigationDecision: Equatable {
    /// Load inside the Help web view (served by the local scheme handler).
    case allowInViewer
    /// Open in the default system browser; cancel the in-viewer navigation.
    case openInBrowser
    /// Reject the navigation.
    case cancel
}

/// Which frame a navigation targets. WebKit reports a new-window navigation
/// to the navigation delegate with a nil target frame, so the delegates map
/// that case to `.newWindow` explicitly instead of guessing.
nonisolated enum HelpNavigationTarget: Equatable {
    case mainFrame
    case subframe
    case newWindow
}

nonisolated enum HelpNavigationPolicy {
    /// Custom scheme that serves only the bundled Help resource directory.
    static let viewerScheme = "tecolot-help"
    /// The only host the viewer scheme may navigate to or serve from.
    static let viewerHost = "localhost"
    /// The documentation document that top-level navigation may load.
    static let documentPath = "/docs/index.html"

    /// Decides what the Help viewer does with a navigation action.
    /// - Parameters:
    ///   - url: the navigation target.
    ///   - navigationType: how the navigation was triggered; only
    ///     `.linkActivated` counts as explicit user activation for leaving
    ///     the viewer.
    ///   - target: which frame the navigation targets. External handoff is
    ///     owned by the navigation delegate and applies to user-activated
    ///     main-frame and new-window links only; subframe navigations never
    ///     leave the viewer.
    static func decide(url: URL, navigationType: WKNavigationType, target: HelpNavigationTarget) -> HelpNavigationDecision {
        switch url.scheme?.lowercased() {
        case viewerScheme:
            return target == .mainFrame && isViewerDocument(url) ? .allowInViewer : .cancel
        case "http", "https":
            let userActivatedExternal = navigationType == .linkActivated && (target == .mainFrame || target == .newWindow)
            return userActivatedExternal ? .openInBrowser : .cancel
        default:
            // file:, javascript:, data:, and every other scheme are rejected.
            return .cancel
        }
    }

    /// Returns the exact encoded path only for the canonical local authority.
    /// The slash after the host excludes ports, userinfo and lookalike hosts.
    static func viewerPath(for url: URL) -> String? {
        let origin = "\(viewerScheme)://\(viewerHost)/"
        guard url.absoluteString.range(of: origin, options: [.anchored, .caseInsensitive]) != nil else {
            return nil
        }
        return url.path(percentEncoded: true)
    }

    static func isViewerDocument(_ url: URL) -> Bool {
        viewerPath(for: url) == documentPath
    }
}
