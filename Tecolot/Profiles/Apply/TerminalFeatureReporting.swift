//
//  TerminalFeatureReporting.swift
//  Tecolot
//
//  iTerm2 terminal feature reporting for the capabilities that SwiftTerm and
//  the Tecolot host implement together.
//

import Foundation

enum TerminalFeatureReporting {
    /// The value for TERM_FEATURES and OSC 1337 Capabilities reports.
    ///
    /// Advertised features:
    /// - T3: both 24-bit color forms
    /// - Cw: writable clipboard
    /// - Lr: left and right margins
    /// - M: SGR mouse reporting
    /// - Sc7: cursor styles 0 through 6
    /// - U and Uw18: basic Unicode with Unicode 18 width data
    /// - Ts3: title stacks and title setting
    /// - B, F, Gs, Sy, H, and P: bracketed paste, focus reporting,
    ///   strikethrough, synchronized output, hyperlinks, and progress
    static let featureString = "T3CwLrMSc7UUw18Ts3BFGsSyHP"

    static func featureString(linkOsc8: Bool, reportSixel: Bool = false) -> String {
        var result = linkOsc8 ? featureString : featureString.replacingOccurrences(of: "H", with: "")
        if reportSixel {
            if result.hasSuffix("P") {
                result.insert(contentsOf: "Sx", at: result.index(before: result.endIndex))
            } else {
                result.append("Sx")
            }
        }
        return result
    }
}
