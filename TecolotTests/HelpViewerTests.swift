//
//  HelpViewerTests.swift
//  TecolotTests
//
//  Focused tests for the Help viewer's navigation policy, resource
//  containment, and deterministic content transformation.
//

import Foundation
import SwiftUI
import Testing
import WebKit
@testable import Tecolot

struct HelpNavigationPolicyTests {
    @Test func viewerDocumentIsAllowedInTheMainFrame() {
        let url = URL(string: "tecolot-help://localhost/docs/index.html")!
        #expect(HelpNavigationPolicy.decide(url: url, navigationType: .linkActivated, target: .mainFrame) == .allowInViewer)
        #expect(HelpNavigationPolicy.decide(url: url, navigationType: .other, target: .mainFrame) == .allowInViewer)
    }

    @Test func internalAnchorNavigationIsAllowed() {
        let anchor = URL(string: "tecolot-help://localhost/docs/index.html#shortcuts")!
        #expect(HelpNavigationPolicy.decide(url: anchor, navigationType: .linkActivated, target: .mainFrame) == .allowInViewer)
    }

    @Test func viewerSchemeIsNotNavigableInSubframesOrNewWindows() {
        let url = URL(string: "tecolot-help://localhost/docs/index.html")!
        #expect(HelpNavigationPolicy.decide(url: url, navigationType: .linkActivated, target: .subframe) == .cancel)
        #expect(HelpNavigationPolicy.decide(url: url, navigationType: .linkActivated, target: .newWindow) == .cancel)
    }

    @Test func viewerSchemeRejectsHostlessUnexpectedHostsAndAuthorityComponents() {
        for raw in [
            "tecolot-help:///docs/index.html",
            "tecolot-help://evil.example/docs/index.html",
            "tecolot-help://127.0.0.1/docs/index.html",
            "tecolot-help://localhost.evil.example/",
            "tecolot-help://localhost:8080/docs/index.html",
            "tecolot-help://user@localhost/docs/index.html",
        ] {
            let url = URL(string: raw)!
            #expect(HelpNavigationPolicy.decide(url: url, navigationType: .linkActivated, target: .mainFrame) == .cancel, "rejected: \(raw)")
        }
    }

    @Test func nonDocumentViewerPathsAreNotNavigable() {
        // Subresources (css, images) never reach the navigation policy; if
        // one is navigated to as a document, it is rejected.
        for raw in [
            "tecolot-help://localhost/style.css",
            "tecolot-help://localhost/assets/owl-64.png",
            "tecolot-help://localhost/site.js",
            "tecolot-help://localhost/",
            "tecolot-help://localhost/docs/other.html",
            "tecolot-help://localhost/../Info.plist",
        ] {
            let url = URL(string: raw)!
            #expect(HelpNavigationPolicy.decide(url: url, navigationType: .linkActivated, target: .mainFrame) == .cancel, "rejected: \(raw)")
        }
    }

    @Test func userActivatedMainFrameAndNewWindowHttpLinksOpenInBrowser() {
        let http = URL(string: "https://github.com/migueldeicaza/tecolot/issues")!
        #expect(HelpNavigationPolicy.decide(url: http, navigationType: .linkActivated, target: .mainFrame) == .openInBrowser)
        // target="_blank" arrives with a nil target frame, mapped to .newWindow.
        #expect(HelpNavigationPolicy.decide(url: http, navigationType: .linkActivated, target: .newWindow) == .openInBrowser)
        let plain = URL(string: "http://example.com/")!
        #expect(HelpNavigationPolicy.decide(url: plain, navigationType: .linkActivated, target: .mainFrame) == .openInBrowser)
    }

    @Test func subframeAndNonUserActivatedHttpLinksAreCancelled() {
        let url = URL(string: "https://tecolot.com/download/")!
        // Subframes never hand off to the browser.
        #expect(HelpNavigationPolicy.decide(url: url, navigationType: .linkActivated, target: .subframe) == .cancel)
        // Programmatic (non-user-activated) navigation is rejected even in
        // the main frame and in new-window requests.
        #expect(HelpNavigationPolicy.decide(url: url, navigationType: .other, target: .mainFrame) == .cancel)
        #expect(HelpNavigationPolicy.decide(url: url, navigationType: .other, target: .newWindow) == .cancel)
    }

    @Test func dangerousSchemesAreCancelled() {
        for raw in [
            "javascript:alert(1)",
            "data:text/html,<script>alert(1)</script>",
            "file:///etc/passwd",
            "file:///private/etc/master.passwd",
            "tecolot-help2://localhost/docs/index.html",
        ] {
            let url = URL(string: raw)!
            #expect(HelpNavigationPolicy.decide(url: url, navigationType: .linkActivated, target: .mainFrame) == .cancel, "scheme rejected: \(raw)")
        }
    }
}

struct HelpResourceServerTests {
    @Test func servesPackagedResourcesWithTheirExpectedTypes() throws {
        let help = try #require(Bundle.main.resourceURL?.appendingPathComponent("help"))
        for (path, mimeType) in [
            ("/docs/index.html#shortcuts", "text/html; charset=utf-8"),
            ("/style.css", "text/css; charset=utf-8"),
            ("/assets/owl-64.png", "image/png"),
        ] {
            let url = try #require(URL(string: "tecolot-help://localhost\(path)"))
            let served = try #require(HelpResourceServer.serve(url: url, helpDirectory: help))
            #expect(served.mimeType == mimeType)
            #expect(!served.data.isEmpty)
        }
    }

    @Test(arguments: [
        "tecolot-help:///docs/index.html",
        "tecolot-help://evil.example/docs/index.html",
        "tecolot-help://localhost.evil.example/docs/index.html",
        "tecolot-help://127.0.0.1/docs/index.html",
        "tecolot-help://localhost:8080/docs/index.html",
        "tecolot-help://localhost:/docs/index.html",
        "tecolot-help://user@localhost/docs/index.html",
        "tecolot-help://user:password@localhost/docs/index.html",
        "file:///docs/index.html",
        "https://localhost/docs/index.html",
    ])
    func rejectsMalformedOrForeignAuthorities(raw: String) throws {
        let url = try #require(URL(string: raw))
        let help = try #require(Bundle.main.resourceURL?.appendingPathComponent("help"))
        #expect(HelpResourceServer.serve(url: url, helpDirectory: help) == nil)
        #expect(!HelpNavigationPolicy.isViewerDocument(url))
    }

    @Test func rejectsUnmappedPathsEvenWhenFilesExist() throws {
        let help = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: help) }
        let html = "<html><head><!-- HELP CSP --></head><body>Help</body></html>"
        for path in ["docs/index.html", "docs/other.html", "assets/icon.svg", "assets/owl-256.png", "site.js"] {
            let file = help.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try html.write(to: file, atomically: true, encoding: .utf8)
        }

        for path in ["", "/", "/docs/other.html", "/assets/icon.svg", "/assets/owl-256.png", "/site.js",
                     "/docs/../docs/index.html", "/%2e/docs/index.html", "/docs%2findex.html",
                     "/docs/%2e%2e/%2e%2e/etc/passwd"] {
            let url = try #require(URL(string: "tecolot-help://localhost\(path)"))
            #expect(HelpResourceServer.serve(url: url, helpDirectory: help) == nil, "rejected: \(path)")
        }
    }

    @Test func invalidUTF8IsAGenuineDecodingFailure() throws {
        let help = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: help) }
        try FileManager.default.createDirectory(at: help.appendingPathComponent("docs"), withIntermediateDirectories: true)
        try Data([0xff, 0xfe, 0x41]).write(to: help.appendingPathComponent("docs/index.html"))

        let url = try #require(URL(string: "tecolot-help://localhost/docs/index.html"))
        #expect(HelpResourceServer.serve(url: url, helpDirectory: help) == nil)
    }
}

struct HelpContentTransformTests {
    @Test func removesMarkedContentAndPreservesUnicode() throws {
        let html = """
        <!DOCTYPE html><!-- 🦉 café --><html><head><!-- HELP CSP --></head>
        <body><p>Documentation<!-- WEBSITE ONLY START --> &middot; latest<!-- WEBSITE ONLY END --></p>
        <!-- WEBSITE ONLY START --><aside><div>Website</div></aside><!-- WEBSITE ONLY END -->
        <p>é 🦉</p></body></html>
        """
        let output = try #require(HelpContentTransform.transformDocument(html))
        #expect(output.contains("<!-- 🦉 café -->"))
        #expect(output.contains("<p>é 🦉</p>"))
        #expect(output.contains("<p>Documentation</p>"))
        #expect(!output.contains("<aside>"))
        #expect(output.contains("script-src 'none';"))
        #expect(output.contains("style-src 'self' data:;"))
    }

    @Test(arguments: [
        "<!-- WEBSITE ONLY START -->",
        "<!-- WEBSITE ONLY END -->",
        "<!-- WEBSITE ONLY END --><!-- WEBSITE ONLY START -->",
        "<!-- WEBSITE ONLY START --><!-- WEBSITE ONLY START --><!-- WEBSITE ONLY END --><!-- WEBSITE ONLY END -->",
    ])
    func rejectsMalformedRegionBoundaries(markers: String) {
        let html = "<html><head><!-- HELP CSP --></head><body>\(markers)</body></html>"
        #expect(HelpContentTransform.transformDocument(html) == nil)
    }

    @Test(arguments: [
        "<head></head>",
        "<head><!-- HELP CSP --><!-- HELP CSP --></head>",
        "<head><title>Test</title><!-- HELP CSP --></head>",
        "<!-- WEBSITE ONLY START --><head><!-- HELP CSP --></head><!-- WEBSITE ONLY END -->",
    ])
    func rejectsMissingDuplicateOrMisplacedCSPMarker(html: String) {
        #expect(HelpContentTransform.transformDocument(html) == nil)
    }

    @Test func contentRuleListBlocksRemoteOrigins() {
        #expect(HelpContentRules.ruleListJSON.contains("^https?://"))
        #expect(HelpContentRules.ruleListJSON.contains("\"type\":\"block\""))
    }
}

struct HelpResourceContainmentTests {
    @Test func symlinkEscapingTheHelpDirectoryIsRejected() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: base) }
        let help = base.appendingPathComponent("help")
        let sibling = base.appendingPathComponent("help-other")
        let outside = sibling.appendingPathComponent("style.css")
        try FileManager.default.createDirectory(at: help, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: sibling, withIntermediateDirectories: true)
        try "body {}".write(to: outside, atomically: true, encoding: .utf8)

        let url = try #require(URL(string: "tecolot-help://localhost/style.css"))
        let bundledStyle = help.appendingPathComponent("style.css")
        try FileManager.default.createSymbolicLink(at: bundledStyle, withDestinationURL: outside)
        #expect(HelpResourceServer.serve(url: url, helpDirectory: help) == nil)

        try FileManager.default.removeItem(at: bundledStyle)
        let inside = help.appendingPathComponent("local.css")
        try "body {}".write(to: inside, atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(at: bundledStyle, withDestinationURL: inside)
        #expect(HelpResourceServer.serve(url: url, helpDirectory: help)?.data == Data("body {}".utf8))
    }
}

/// R-042: validates the transformation against the actual canonical website
/// documentation (located via #filePath, so no machine-specific paths and no
/// duplicated fixture copy).
struct HelpCanonicalDocumentTests {
    private var canonicalDocument: String {
        get throws {
            // …/TecolotTests/HelpViewerTests.swift → repo root
            let testFile = URL(fileURLWithPath: #filePath)
            let repoRoot = testFile.deletingLastPathComponent().deletingLastPathComponent()
            let doc = repoRoot.appendingPathComponent("website/public/docs/index.html")
            return try String(contentsOf: doc, encoding: .utf8)
        }
    }

    @Test func canonicalDocumentationTransformsCorrectly() throws {
        let html = try canonicalDocument
        let out = try #require(HelpContentTransform.transformDocument(html))

        // Headings and their anchors are preserved.
        for id in ["install", "profiles", "sessions", "shortcuts", "build", "crash-reports", "support"] {
            #expect(out.contains("<h2 id=\"\(id)\">"), "heading #\(id) preserved")
        }
        #expect(out.contains("href=\"#shortcuts\""))

        // Website chrome and scripts are removed.
        #expect(!out.contains("site-header"))
        #expect(!out.contains("site-footer"))
        #expect(!out.contains("frieze"))
        #expect(!out.contains("<script"))

        // Exactly one CSP, placed right after the head open tag.
        let cspMetaTag = "<meta http-equiv=\"Content-Security-Policy\""
        #expect(out.components(separatedBy: cspMetaTag).count == 2)
        if let head = out.range(of: "<head>"), let csp = out.range(of: cspMetaTag) {
            let between = out[head.upperBound..<csp.lowerBound]
            #expect(between.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        } else {
            Issue.record("canonical document has no head or CSP")
        }

        // Local resource references resolve inside the packaged layout.
        #expect(out.contains("href=\"../style.css\""))
        #expect(out.contains("href=\"../assets/owl-64.png\""))
        #expect(!out.contains("owl-256.png"))

        // Meaningful external links are preserved for browser handoff.
        #expect(out.contains("href=\"https://github.com/migueldeicaza/tecolot/issues\""))

        // The canonical Download link remains usable in the embedded document.
        #expect(out.contains("href=\"https://tecolot.com/download/\""))

        // The native header shows the installed version.
        #expect(!out.contains("data-stable-version"))
    }
}

@MainActor
@Suite(.serialized)
struct HelpWebViewLifecycleTests {
    enum Documentation: CaseIterable {
        case bundled, missing, malformed
    }

    @Test(arguments: Documentation.allCases)
    func initializationLoadsDocumentationOrReportsFailure(documentation: Documentation) async throws {
        var loadError: String?
        let binding = Binding<String?>(get: { loadError }, set: { loadError = $0 })
        let temporaryDirectory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer {
            if documentation == .malformed {
                try? FileManager.default.removeItem(at: temporaryDirectory)
            }
        }
        let helpDirectory = documentation == .bundled
            ? try #require(Bundle.main.resourceURL?.appendingPathComponent("help"))
            : temporaryDirectory
        if documentation == .malformed {
            try FileManager.default.createDirectory(at: helpDirectory.appendingPathComponent("docs"), withIntermediateDirectories: true)
            try "<html><head></head><body>Missing CSP marker</body></html>".write(
                to: helpDirectory.appendingPathComponent("docs/index.html"), atomically: true, encoding: .utf8
            )
        }
        let coordinator = HelpWebView.Coordinator(loadError: binding, helpDirectory: helpDirectory)
        let viewer = HelpWebView(loadError: binding, colorScheme: .light)
        let webView = viewer.makeWebView(coordinator: coordinator)
        defer { HelpWebView.dismantleNSView(webView, coordinator: coordinator) }

        let deadline = ContinuousClock.now + .seconds(15)
        while loadError == nil && (webView.title != "Documentation — Tecolot" || webView.isLoading)
            && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }

        if documentation == .bundled {
            #expect(loadError == nil)
            #expect(webView.title == "Documentation — Tecolot")
            #expect(!webView.isLoading)
            #expect(!webView.configuration.websiteDataStore.isPersistent)
            #expect(!webView.configuration.defaultWebpagePreferences.allowsContentJavaScript)

            // Inspect rendered styles in an isolated test world while page
            // JavaScript remains disabled.
            let styles = try await webView.callAsyncJavaScript("""
                return [
                    getComputedStyle(document.querySelector('.docs-shortcuts-table')).margin,
                    getComputedStyle(document.querySelector('.docs-build-alternative')).marginTop,
                    document.querySelector('a[href="#shortcuts"]').hash
                ];
                """, arguments: [:], in: nil, contentWorld: .defaultClient) as? [String]
            #expect(styles == ["18px 0px 24px", "16px", "#shortcuts"])

            _ = try await webView.callAsyncJavaScript("""
                document.querySelector('a[href="#shortcuts"]').click();
                """, arguments: [:], in: nil, contentWorld: .defaultClient)
            let anchorDeadline = ContinuousClock.now + .seconds(5)
            while webView.url?.fragment != "shortcuts" && ContinuousClock.now < anchorDeadline {
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(webView.url?.fragment == "shortcuts")
            #expect(loadError == nil)
        } else {
            #expect(loadError?.hasPrefix("The documentation could not be loaded:") == true)
        }
    }

    @Test func representableTeardownDisposesCoordinatorAndDetachesDelegates() {
        var loadError: String?
        let binding = Binding<String?>(get: { loadError }, set: { loadError = $0 })
        let coordinator = HelpWebView.Coordinator(loadError: binding)
        let webView = WKWebView()
        webView.navigationDelegate = coordinator
        webView.uiDelegate = coordinator

        func dismantle<View: NSViewRepresentable>(_: View.Type, view: View.NSViewType, coordinator: View.Coordinator) {
            View.dismantleNSView(view, coordinator: coordinator)
        }
        dismantle(HelpWebView.self, view: webView, coordinator: coordinator)

        #expect(coordinator.disposed)
        #expect(webView.navigationDelegate == nil)
        #expect(webView.uiDelegate == nil)
        coordinator.webViewWebContentProcessDidTerminate(webView)
        coordinator.webView(webView, didFailProvisionalNavigation: nil, withError: HelpResourceServer.notFoundError)
        #expect(loadError == nil)
    }
}
