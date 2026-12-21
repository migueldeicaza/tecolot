import SwiftUI

/// Inline capsule segmented control for choosing tab bar placement (`Above`, `Left`, `Right`).
struct TabStyleSegmentedControl: View {
    @Binding var selection: SidebarPreferences.Style
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.layoutDirection) private var layoutDirection
    @Namespace private var selectionNamespace
    @State private var hovered: SidebarPreferences.Style?

    private static let options: [SidebarPreferences.Style] = [.above, .left, .right]

    var body: some View {
        LabeledContent(SettingID.tabsStyle.title) {
            HStack(spacing: 0) {
                ForEach(Array(Self.options.enumerated()), id: \.element) { index, option in
                    TabStyleSegmentButton(
                        option: option,
                        isSelected: selection == option,
                        isHovered: hovered == option,
                        selectionNamespace: selectionNamespace,
                        onSelect: {
                            select(option)
                        }
                    )
                    .onHover { isHovering in
                        if isHovering {
                            hovered = option
                        } else if hovered == option {
                            hovered = nil
                        }
                    }

                    if index < Self.options.count - 1 {
                        let next = Self.options[index + 1]
                        let hidesDivider =
                            selection == option || selection == next || hovered == option || hovered == next
                        Rectangle()
                            .fill(Color.primary.opacity(colorScheme == .dark ? 0.18 : 0.14))
                            .frame(width: 1, height: 14)
                            .opacity(hidesDivider ? 0 : 1)
                            .accessibilityHidden(true)
                    }
                }
            }
            .padding(2)
            .background(
                Capsule()
                    .fill(Color.primary.opacity(colorScheme == .dark ? 0.14 : 0.075))
            )
            .fixedSize()
            .contentShape(.focusEffect, Capsule())
            .focusable()
            .onKeyPress(.leftArrow) {
                moveSelection(by: layoutDirection == .rightToLeft ? 1 : -1)
                return .handled
            }
            .onKeyPress(.rightArrow) {
                moveSelection(by: layoutDirection == .rightToLeft ? -1 : 1)
                return .handled
            }
            .onKeyPress(.home) {
                if let first = Self.options.first {
                    select(first)
                }
                return .handled
            }
            .onKeyPress(.end) {
                if let last = Self.options.last {
                    select(last)
                }
                return .handled
            }
            .accessibilityRepresentation {
                Picker(SettingID.tabsStyle.title, selection: $selection) {
                    ForEach(Self.options, id: \.self) { option in
                        Text(option.accessibilityTitle).tag(option)
                    }
                }
                .pickerStyle(.segmented)
            }
        }
    }

    private func moveSelection(by delta: Int) {
        guard let currentIndex = Self.options.firstIndex(of: selection) else {
            return
        }
        let targetIndex = min(Self.options.count - 1, max(0, currentIndex + delta))
        select(Self.options[targetIndex])
    }

    private func select(_ option: SidebarPreferences.Style) {
        guard selection != option else {
            return
        }
        if reduceMotion {
            selection = option
        } else {
            withAnimation(.snappy(duration: 0.2, extraBounce: 0)) {
                selection = option
            }
        }
    }
}

private struct TabStyleSegmentButton: View {
    let option: SidebarPreferences.Style
    let isSelected: Bool
    let isHovered: Bool
    let selectionNamespace: Namespace.ID
    let onSelect: () -> Void

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        Button(action: onSelect) {
            HStack(spacing: 5) {
                Image(systemName: option.symbolName)
                    .font(.system(size: 12.5, weight: .medium))
                Text(option.shortTitle)
                    .font(.system(size: 13, weight: isSelected ? .medium : .regular))
            }
            .foregroundStyle(isSelected ? AnyShapeStyle(.white) : AnyShapeStyle(.primary))
            .padding(.horizontal, 12)
            .padding(.vertical, 5)
            .background {
                if isSelected {
                    Capsule()
                        .fill(Color.accentColor)
                        .matchedGeometryEffect(id: "tabStyleSelection", in: selectionNamespace)
                } else if isHovered {
                    Capsule()
                        .fill(Color.primary.opacity(colorScheme == .dark ? 0.09 : 0.055))
                }
            }
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .focusable(false)
    }
}

private extension SidebarPreferences.Style {
    var shortTitle: String {
        switch self {
        case .above: "Above"
        case .left: "Left"
        case .right: "Right"
        }
    }

    var accessibilityTitle: String {
        switch self {
        case .above: "Above"
        case .left: "Left side"
        case .right: "Right side"
        }
    }

    var symbolName: String {
        switch self {
        case .above: "menubar.rectangle"
        case .left: "sidebar.left"
        case .right: "sidebar.right"
        }
    }
}
