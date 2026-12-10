//
//  HelpWindow.swift
//  Tecolot
//
//  The Help window: an offline viewer for the documentation packaged in the
//  app bundle (see the "Package Help Documentation" build phase), served
//  through a restricted local scheme by HelpWebView.
//

import SwiftUI

enum HelpWindowID {
    static let value = "help"
}

/// The SwiftUI commands supply their OpenWindowAction for the existing Help scene.
@MainActor
enum HelpPresentation { static var open: (() -> Void)? }

/// The offline documentation viewer inside the Help window, with a native
/// header showing the installed version and a native error state.
struct HelpView: View {
    @Environment(\.colorScheme) private var colorScheme
    @State private var loadError: String?

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Tecolot Help")
                    .font(.headline)
                Spacer()
                Text(HelpVersion.current)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)

            Divider()

            if let loadError {
                VStack(spacing: 12) {
                    Image(systemName: "exclamationmark.triangle")
                        .font(.system(size: 32))
                        .foregroundStyle(.secondary)
                    Text(loadError)
                        .multilineTextAlignment(.center)
                    Button("Reload") {
                        self.loadError = nil
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding()
            } else {
                HelpWebView(loadError: $loadError, colorScheme: colorScheme)
                    .id(loadError == nil)
            }
        }
    }
}

struct HelpCommands: Commands {
    @Environment(\.openWindow) private var openWindow

    var body: some Commands {
        // Shares the Help window action with the command palette.
        let _ = registerHelpPresentation()
        // Replaces the default Help menu content (the system-generated
        // "<App> Help" item) with a single functional action. The menu itself
        // stays NSApp.helpMenu, so the system still installs its search field
        // and ⌘? still activates the Help menu, as macOS reserves it.
        CommandGroup(replacing: .help) {
            Button("Tecolot Help") {
                // Opening an existing window id focuses that window.
                HelpPresentation.open?()
            }
        }
    }

    private func registerHelpPresentation() {
        HelpPresentation.open = {
            openWindow(id: HelpWindowID.value)
        }
    }
}
