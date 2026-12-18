//
//  HelpContentTransform.swift
//  Tecolot
//
//  Pure string transformations applied to the bundled documentation HTML when
//  the Help viewer serves it. The canonical website documentation is never
//  modified; this adapts the loaded copy for embedded display.
//

import Foundation

nonisolated enum HelpContentTransform {
    // These comments are inert on the website. Keep website-only regions paired
    // and unnested, and place the CSP marker immediately after the opening head.
    private static let websiteOnlyStart = "<!-- WEBSITE ONLY START -->"
    private static let websiteOnlyEnd = "<!-- WEBSITE ONLY END -->"
    private static let cspMarker = "<!-- HELP CSP -->"

    /// Defense in depth alongside the WKContentRuleList: the served document
    /// carries a CSP that forbids remote origins and all script execution.
    /// 'self' is the tecolot-help://localhost origin; data: is allowed for
    /// the stylesheet's inline SVG masks.
    private static let cspMeta = """
    <meta http-equiv="Content-Security-Policy" content="default-src 'self' data:; script-src 'none'; style-src 'self' data:; img-src 'self' data:; font-src 'self' data:; frame-src 'none'; object-src 'none'; base-uri 'none'; form-action 'none'; connect-src 'none'">
    """

    static func transformDocument(_ html: String) -> String? {
        let cspParts = html.components(separatedBy: cspMarker)
        guard cspParts.count == 2,
              cspParts[0].trimmingCharacters(in: .whitespacesAndNewlines).hasSuffix("<head>") else {
            return nil
        }

        // A stray closing marker, unclosed region, or nested region fails the
        // load. The CSP must stay outside every removed region.
        let regions = html.components(separatedBy: websiteOnlyStart)
        var document = regions[0]
        guard !document.contains(websiteOnlyEnd) else { return nil }
        for region in regions.dropFirst() {
            let parts = region.components(separatedBy: websiteOnlyEnd)
            guard parts.count == 2, !parts[0].contains(cspMarker) else { return nil }
            document += parts[1]
        }
        return document.replacingOccurrences(of: cspMarker, with: cspMeta)
    }
}
