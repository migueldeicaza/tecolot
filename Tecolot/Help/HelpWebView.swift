//
//  HelpWebView.swift
//  Tecolot
//
//  The offline Help viewer: a WKWebView that serves the bundled documentation
//  through a custom URL scheme handler restricted to the Help resource
//  directory. The viewer is a restricted documentation reader, not a browser:
//  page JavaScript is disabled, the data store is nonpersistent, only the
//  local scheme may load in the view, and external links open in the system
//  browser only on explicit user activation.
//

import AppKit
import Foundation
import SwiftUI
import WebKit

/// The installed app's version label, read from the running bundle's metadata.
nonisolated enum HelpVersion {
    static var current: String {
        let bundle = Bundle.main
        let short = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"
        let build = bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "0"
        return "\(ReleaseChannel.current.appDisplayName) \(short) (\(build))"
    }
}

/// Serves viewer-scheme URLs from the bundled Help resource directory only.
/// Anything else — other directories, traversal attempts, scripts — returns
/// nil, so the viewer can never read local files outside the Help resources
/// and never executes served JavaScript.
nonisolated enum HelpResourceServer {
    static var cancelledError: NSError {
        NSError(domain: NSURLErrorDomain, code: NSURLErrorCancelled)
    }

    /// Reported for missing or rejected resources — distinct from
    /// cancellation, so genuine load failures reach the error state.
    static var notFoundError: NSError {
        NSError(domain: NSURLErrorDomain, code: NSURLErrorFileDoesNotExist)
    }

    private static let resourceTypes = [
        HelpNavigationPolicy.documentPath: "text/html; charset=utf-8",
        "/style.css": "text/css; charset=utf-8",
        "/assets/owl-64.png": "image/png",
    ]

    static func serve(url: URL, helpDirectory: URL?) -> (data: Data, mimeType: String)? {
        guard let helpDirectory,
              let path = HelpNavigationPolicy.viewerPath(for: url),
              let mimeType = resourceTypes[path] else {
            return nil
        }

        // Only a mapped bundle path is read. Resolve symlinks before checking
        // containment so even an allowed path cannot escape the Help directory.
        let root = helpDirectory.resolvingSymlinksInPath()
        let file = root.appendingPathComponent(String(path.dropFirst())).resolvingSymlinksInPath()
        guard file.pathComponents.dropLast().starts(with: root.pathComponents),
              let data = try? Data(contentsOf: file) else {
            return nil
        }

        if path == HelpNavigationPolicy.documentPath {
            guard let html = String(data: data, encoding: .utf8),
                  let transformed = HelpContentTransform.transformDocument(html) else {
                return nil
            }
            return (Data(transformed.utf8), mimeType)
        }
        return (data, mimeType)
    }
}

struct HelpWebView: NSViewRepresentable {
    /// Set when loading the documentation fails, so the window can show a
    /// native error state instead of a blank view.
    @Binding var loadError: String?
    /// The SwiftUI color scheme, applied to the web view's appearance so the
    /// documentation follows the effective macOS light/dark appearance.
    let colorScheme: ColorScheme

    func makeNSView(context: Context) -> WKWebView {
        makeWebView(coordinator: context.coordinator)
    }

    func makeWebView(coordinator: Coordinator) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
        // Supported, non-deprecated way to keep page JavaScript off; the
        // navigation delegate repeats this per navigation.
        configuration.defaultWebpagePreferences.allowsContentJavaScript = false
        configuration.setURLSchemeHandler(coordinator, forURLScheme: HelpNavigationPolicy.viewerScheme)

        let webView = WKWebView(frame: .zero, configuration: configuration)
        webView.navigationDelegate = coordinator
        webView.uiDelegate = coordinator
        webView.appearance = colorScheme == .dark ? NSAppearance(named: .darkAqua) : NSAppearance(named: .aqua)

        // Fail closed: install the remote-resource blocker before any
        // documentation loads; if it cannot be installed, show the native
        // error state instead of loading unprotected content.
        // The delayed install callback must not load into a discarded viewer
        // or touch a replacement viewer's state, so it holds the web view and
        // coordinator weakly and checks the coordinator's disposed flag.
        HelpContentRules.compile { [weak webView, weak coordinator] result in
            guard let webView, let coordinator, !coordinator.disposed else {
                return
            }
            switch result {
            case .success(let ruleList):
                webView.configuration.userContentController.add(ruleList)
                if let url = URL(string: "\(HelpNavigationPolicy.viewerScheme)://\(HelpNavigationPolicy.viewerHost)\(HelpNavigationPolicy.documentPath)") {
                    webView.load(URLRequest(url: url))
                } else {
                    coordinator.loadError = "The Help viewer URL is invalid."
                }
            case .failure(let error):
                coordinator.loadError = "The Help viewer's network restrictions could not be enabled: \(error.localizedDescription)"
            }
        }
        return webView
    }

    func updateNSView(_ nsView: WKWebView, context: Context) {
        let appearance: NSAppearance? = colorScheme == .dark ? NSAppearance(named: .darkAqua) : NSAppearance(named: .aqua)
        if nsView.appearance != appearance {
            nsView.appearance = appearance
        }
    }

    static func dismantleNSView(_ nsView: WKWebView, coordinator: Coordinator) {
        // Tear down deterministically: mark the coordinator disposed so no
        // delayed callback can write state afterwards, stop any pending
        // navigation, and detach the delegates.
        coordinator.invalidate()
        nsView.stopLoading()
        nsView.navigationDelegate = nil
        nsView.uiDelegate = nil
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(loadError: $loadError)
    }

    @MainActor
    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate, WKURLSchemeHandler {
        @Binding var loadError: String?
        /// Set by dismantleNSView; all callbacks check this before writing state.
        private(set) var disposed = false

        private let helpDirectory: URL?

        init(loadError: Binding<String?>, helpDirectory: URL? = Bundle.main.resourceURL?.appendingPathComponent("help")) {
            _loadError = loadError
            self.helpDirectory = helpDirectory
        }

        func invalidate() {
            disposed = true
        }

        // MARK: WKURLSchemeHandler

        /// Serves only files inside the bundled Help resource directory.
        /// Anything else — other directories, traversal attempts, scripts —
        /// fails, so the viewer can never read local files outside the Help
        /// resources and never executes served JavaScript.
        func webView(_ webView: WKWebView, start task: any WKURLSchemeTask) {
            guard let url = task.request.url else {
                task.didFailWithError(HelpResourceServer.cancelledError)
                return
            }
            guard let served = HelpResourceServer.serve(url: url, helpDirectory: helpDirectory) else {
                task.didFailWithError(HelpResourceServer.notFoundError)
                return
            }
            let response = HTTPURLResponse(
                url: url,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": served.mimeType, "Content-Length": String(served.data.count)]
            )!
            task.didReceive(response)
            task.didReceive(served.data)
            task.didFinish()
        }

        func webView(_ webView: WKWebView, stop task: any WKURLSchemeTask) {}

        // MARK: WKNavigationDelegate

        func webView(
            _ webView: WKWebView,
            decidePolicyFor navigationAction: WKNavigationAction,
            preferences: WKWebpagePreferences,
            decisionHandler: @escaping (WKNavigationActionPolicy, WKWebpagePreferences) -> Void
        ) {
            preferences.allowsContentJavaScript = false
            // Frame ownership is explicit: a nil target frame means the
            // navigation wants a new window. The navigation delegate is the
            // single owner of the external browser handoff — main-frame and
            // new-window user-activated HTTP(S) links — while the UI delegate
            // below only ever refuses to create additional WebKit windows.
            let target: HelpNavigationTarget
            if let frame = navigationAction.targetFrame {
                target = frame.isMainFrame ? .mainFrame : .subframe
            } else {
                target = .newWindow
            }
            switch HelpNavigationPolicy.decide(
                url: navigationAction.request.url ?? URL(string: "about:blank")!,
                navigationType: navigationAction.navigationType,
                target: target
            ) {
            case .allowInViewer:
                decisionHandler(.allow, preferences)
            case .openInBrowser:
                if let url = navigationAction.request.url {
                    NSWorkspace.shared.open(url)
                }
                decisionHandler(.cancel, preferences)
            case .cancel:
                decisionHandler(.cancel, preferences)
            }
        }

        func webView(
            _ webView: WKWebView,
            didFailProvisionalNavigation navigation: WKNavigation?,
            withError error: Error
        ) {
            reportIfNotCancelled(error)
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation?, withError error: Error) {
            reportIfNotCancelled(error)
        }

        /// A terminated content process is a genuine failure: surface the
        /// native error state so Reload can recreate the viewer in-session.
        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            guard !disposed else { return }
            loadError = "The Help viewer's content process terminated unexpectedly."
        }

        /// Genuine load failures (for example a missing primary document or a
        /// terminated content process) surface the native error state;
        /// NSURLErrorCancelled is a policy cancellation and must never replace
        /// a functioning document. Nothing is written after disposal.
        private func reportIfNotCancelled(_ error: Error) {
            guard !disposed else { return }
            let nsError = error as NSError
            guard nsError.domain != NSURLErrorDomain || nsError.code != NSURLErrorCancelled else {
                return
            }
            loadError = "The documentation could not be loaded: \(nsError.localizedDescription)"
        }

        // MARK: WKUIDelegate

        /// New-window requests never create another WebKit window. External
        /// handoff is owned by the navigation delegate (see decidePolicyFor),
        /// so there is deliberately no browser handoff here.
        func webView(
            _ webView: WKWebView,
            createWebViewWith configuration: WKWebViewConfiguration,
            for navigationAction: WKNavigationAction,
            windowFeatures: WKWindowFeatures
        ) -> WKWebView? {
            nil
        }
    }
}
