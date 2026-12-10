//
//  HelpContentRules.swift
//  Tecolot
//
//  Actively blocks automatic remote (HTTP/HTTPS) resource loading inside the
//  Help viewer with a WKContentRuleList, installed before any documentation
//  loads. The rule matches the *resource* URL, so it applies to pages served
//  from the local tecolot-help scheme as well: images, stylesheets, CSS
//  imports, fonts, frames and other http/https subresources are blocked at the
//  WebKit layer, not merely absent from today's content.
//

import Foundation
import WebKit

nonisolated enum HelpContentRules {
    /// Blocks every http/https resource request. Local viewer content
    /// (tecolot-help:) and data: URLs used by the stylesheet are unaffected.
    static let ruleListJSON = """
    [{"trigger":{"url-filter":"^https?://","url-filter-is-case-sensitive":false},"action":{"type":"block"}}]
    """

    static let identifier = "com.tirania.Tecolot.HelpNoRemoteResources"

    /// Returns the compiled list so the viewer can check its lifetime before installing it.
    @MainActor
    static func compile(completion: @escaping @MainActor @Sendable (Result<WKContentRuleList, Error>) -> Void) {
        WKContentRuleListStore.default().compileContentRuleList(
            forIdentifier: identifier,
            encodedContentRuleList: ruleListJSON
        ) { @Sendable ruleList, error in
            Task { @MainActor in
                if let ruleList, error == nil {
                    completion(.success(ruleList))
                } else {
                    completion(.failure(error ?? NSError(domain: NSURLErrorDomain, code: NSURLErrorUnknown)))
                }
            }
        }
    }
}
