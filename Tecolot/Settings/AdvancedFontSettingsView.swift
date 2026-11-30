import SwiftUI

/// Nested under Profile › Appearance for typography options that most users
/// do not need to adjust often.
struct AdvancedFontSettingsView: View {
    let profile: TerminalProfile
    let update: ((inout TerminalProfile) -> Void) -> Void

    var body: some View {
        Form {
            Section {
                Toggle(SettingID.appearanceFontSmoothing.title, isOn: Binding(
                    get: {
                        profile.fontSmoothing
                    },
                    set: { newValue in
                        update {
                            $0.fontSmoothing = newValue
                        }
                    }
                ))
                .settingsAnchor(.appearanceFontSmoothing)

                Toggle(SettingID.appearanceBrightBold.title, isOn: Binding(
                    get: {
                        profile.useBrightColorsForBold
                    },
                    set: { newValue in
                        update {
                            $0.useBrightColorsForBold = newValue
                        }
                    }
                ))
                .settingsAnchor(.appearanceBrightBold)
            }

            FallbackFontsSection(
                fallbackFonts: profile.fallbackFonts,
                update: { mutate in
                    update {
                        mutate(&$0.fallbackFonts)
                    }
                }
            )
        }
        .formStyle(.grouped)
    }
}

#Preview("Advanced Font Settings") {
    AdvancedFontSettingsPreview()
        .frame(width: 600, height: 480)
}

private struct AdvancedFontSettingsPreview: View {
    @State private var profile: TerminalProfile = {
        var sample = SettingsPreviewData.profile
        sample.fallbackFonts = ["Al Bayan", "Hiragino Sans"]
        return sample
    }()

    var body: some View {
        AdvancedFontSettingsView(profile: profile) { mutate in
            mutate(&profile)
        }
        .navigationTitle(SettingID.appearanceAdvancedFontSettings.title)
    }
}
