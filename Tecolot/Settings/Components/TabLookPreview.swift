import AppKit
import SwiftUI
import TecolotProcessInfo

/// Live preview of tab appearance inside Settings › Tabs › Look.
/// Renders real `TerminalTabIconStack` tiles and matches `TabStripChrome` / `TabItemView`.
struct TabLookPreview: View {
    let tabStyle: SidebarPreferences.Style
    let iconCount: Int
    let colorMode: TabStripPreferences.ColorMode
    let preferGeneratedTitles: Bool
    let sidebarTextSize: CGFloat
    var look = TabStripPreferences.lookDefault

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.displayScale) private var displayScale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private static let shellProgram = ProgramMatch(id: nil, display: "zsh", label: "zsh", source: .name)

    private static let activePrograms: [ProgramMatch?] = [
        shellProgram,
        ProgramMatch(id: "nvim", display: "Neovim", label: "Neovim", source: .name),
        ProgramMatch(id: "git", display: "Git", label: "Git", source: .name),
        ProgramMatch(id: "python", display: "Python", label: "Python", source: .name),
        ProgramMatch(id: "bun", display: "Bun", label: "Bun", source: .name),
    ]

    private static let inactivePrograms: [ProgramMatch?] = [
        shellProgram,
        ProgramMatch(id: "git", display: "Git", label: "Git", source: .name),
        ProgramMatch(id: "python", display: "Python", label: "Python", source: .name),
    ]

    private var isVertical: Bool {
        tabStyle != .above
    }

    private var effectiveFontSize: CGFloat {
        isVertical ? sidebarTextSize : 13
    }

    private var appearance: NSAppearance {
        NSAppearance(named: colorScheme == .dark ? .darkAqua : .aqua) ?? .currentDrawing()
    }

    private var chrome: TabStripChrome {
        TabStripChrome(theme: nil, opacity: 1, key: true, appearance: appearance)
    }

    private var preferences: TabStripPreferences {
        TabStripPreferences(
            iconCount: iconCount,
            colorMode: colorMode,
            preferGeneratedTitles: preferGeneratedTitles
        )
    }

    private var activeIcon: NSImage? {
        iconImage(programs: Self.activePrograms, selected: true)
    }

    private var inactiveIcon: NSImage? {
        iconImage(programs: Self.inactivePrograms, selected: false)
    }

    private func iconImage(programs: [ProgramMatch?], selected: Bool) -> NSImage? {
        guard iconCount > 0 else {
            return nil
        }
        let image = TerminalTabIconStack.image(
            programs: programs,
            preferences: preferences,
            selected: selected,
            appearance: appearance,
            scale: max(1, displayScale),
            showsProgress: false,
            vertical: isVertical
        )
        return image.size.width > 0 ? image : nil
    }

    var body: some View {
        HStack {
            Spacer(minLength: 0)
            if isVertical {
                VStack(spacing: 4) {
                    TabLookPreviewItem(
                        icon: activeIcon,
                        primaryTitle: preferGeneratedTitles ? "zsh" : "Feature work",
                        directory: preferGeneratedTitles ? "~/Projects/app" : nil,
                        selected: true,
                        vertical: true,
                        fontSize: effectiveFontSize,
                        chrome: chrome
                    )
                    TabLookPreviewItem(
                        icon: inactiveIcon,
                        primaryTitle: preferGeneratedTitles ? "zsh" : "Code review",
                        directory: preferGeneratedTitles ? "~/Projects/docs" : nil,
                        selected: false,
                        vertical: true,
                        fontSize: effectiveFontSize,
                        chrome: chrome
                    )
                }
                .frame(width: 240)
            } else {
                HStack(spacing: 0) {
                    TabLookPreviewItem(
                        icon: activeIcon,
                        primaryTitle: preferGeneratedTitles ? "zsh" : "Feature work",
                        directory: preferGeneratedTitles ? "~/Projects/app" : nil,
                        selected: true,
                        vertical: false,
                        fontSize: effectiveFontSize,
                        chrome: chrome,
                        look: look
                    )
                    TabLookPreviewItem(
                        icon: inactiveIcon,
                        primaryTitle: preferGeneratedTitles ? "zsh" : "Code review",
                        directory: preferGeneratedTitles ? "~/Projects/docs" : nil,
                        selected: false,
                        vertical: false,
                        fontSize: effectiveFontSize,
                        chrome: chrome,
                        look: look
                    )
                }
                .frame(maxWidth: 440)
                .background(
                    Capsule()
                        .fill(Color(nsColor: chrome.track))
                )
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 10)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.16), value: tabStyle)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.16), value: iconCount)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.16), value: colorMode)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.16), value: preferGeneratedTitles)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.16), value: look)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Tab look preview")
        .accessibilityValue(accessibilitySummary)
    }

    private var accessibilitySummary: String {
        let layoutText = isVertical ? "Sidebar tabs" : "Horizontal tabs, \(look.title) look"
        let iconText = iconCount == 0 ? "no icons" : "\(iconCount) \(iconCount == 1 ? "icon" : "icons")"
        let titleText = preferGeneratedTitles ? "program and folder titles" : "profile titles"
        return "\(layoutText), \(iconText), \(titleText)"
    }
}

private struct TabLookPreviewItem: View {
    let icon: NSImage?
    let primaryTitle: String
    let directory: String?
    let selected: Bool
    let vertical: Bool
    let fontSize: CGFloat
    let chrome: TabStripChrome
    var look = TabStripPreferences.lookDefault

    @Environment(\.colorScheme) private var colorScheme

    /// Sidebar rows have the same look in both.
    private var hasMacLook: Bool {
        !vertical && look == .mac
    }

    /// The selected tab shows its close button, as a tab under the pointer does.
    private var showsClose: Bool {
        !vertical && selected
    }

    /// The Mac look keeps a close button slot at the leading edge of every tab.
    private var leading: CGFloat {
        if hasMacLook {
            return 32
        }
        return icon == nil ? (vertical ? 11 : 14) : (vertical ? 9 : 10)
    }

    private var trailing: CGFloat {
        showsClose && !hasMacLook ? 32 : 10
    }

    private var titleText: AttributedString {
        var result = AttributedString(primaryTitle)
        result.font = .system(size: fontSize, weight: selected ? .medium : .regular)
        result.foregroundColor = selected ? .primary : .secondary
        if let directory {
            var dir = AttributedString(" " + directory)
            dir.font = .system(size: fontSize, weight: .regular)
            dir.foregroundColor = selected ? .secondary : Color(nsColor: .tertiaryLabelColor)
            result.append(dir)
        }
        return result
    }

    var body: some View {
        HStack(spacing: 0) {
            if hasMacLook {
                // A spacer on each side centers the icons and title in the
                // whole tab, and the minimum lengths keep the edges clear.
                // A spacer inside a frame does not yield to the title.
                Spacer(minLength: leading)
            } else {
                Spacer()
                    .frame(width: leading)
            }
            HStack(spacing: vertical ? 5 : 6) {
                if let icon {
                    Image(nsImage: icon)
                        .frame(width: icon.size.width, height: 24)
                }
                Text(titleText)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            Spacer(minLength: trailing)
        }
        .frame(height: 32)
        .frame(maxWidth: .infinity)
        .overlay(alignment: hasMacLook ? .leading : .trailing) {
            if showsClose {
                Image(systemName: "xmark")
                    .font(.system(size: 9, weight: .semibold))
                    .imageScale(.small)
                    .foregroundStyle(.secondary)
                    .frame(width: 20, height: 20)
                    .padding(.horizontal, 7)
                    .id(look)
                    .transition(.opacity)
            }
        }
        .background {
            if selected {
                Capsule()
                    .fill(Color(nsColor: chrome.selection))
                    .overlay(
                        Capsule()
                            .strokeBorder(Color(nsColor: chrome.hairline), lineWidth: 0.5)
                    )
                    .shadow(
                        color: Color.black.opacity(colorScheme == .dark ? 0.28 : 0.12),
                        radius: 3.5,
                        x: 0,
                        y: 1.5
                    )
            }
        }
    }
}
