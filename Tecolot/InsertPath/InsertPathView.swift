import AppKit
import SwiftUI

/// Declarative SwiftUI body hosted inside `InsertPathPanel`.
struct InsertPathView: View {
    let model: InsertPathModel

    var body: some View {
        VStack(spacing: 0) {
            InsertPathHeaderView(model: model)
            InsertPathResultsView(model: model)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }
}

private struct InsertPathHeaderView: View {
    let model: InsertPathModel

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(.secondary)
                .frame(width: 15, height: 15)
                .accessibilityHidden(true)

            InsertPathField(
                text: model.query,
                placeholder: model.placeholder,
                ghostSuffix: model.ghostSuffix,
                focusCount: model.fieldFocusCount,
                caretToEndCount: model.caretToEndCount,
                onTextChange: { model.updateQueryFromTyping($0) },
                onCaretAtEndChanged: { model.setCaretAtEnd($0) },
                onMoveSelection: { model.moveSelection(by: $0) },
                onPageMove: { model.moveSelectionByPage($0) },
                onTab: { model.tabComplete() },
                onRightArrowAtEnd: { model.navigateRightIntoFolder() },
                onCommit: { model.commitSelection() },
                onCancel: { model.cancel() },
                onRemoveRecent: { model.removeSelectedFromRecents() }
            )
            .frame(maxWidth: .infinity)
            .frame(height: 18)
        }
        .padding(.horizontal, 7)
        .frame(height: InsertPathMetrics.inputHeight)
        .background(
            Color.primary.opacity(0.06),
            in: RoundedRectangle(cornerRadius: InsertPathMetrics.inputCornerRadius, style: .continuous)
        )
        .padding(.horizontal, InsertPathMetrics.outerInset)
        .padding(.top, InsertPathMetrics.outerInset)
        .padding(.bottom, InsertPathMetrics.headerBottomSpacing)
    }
}

private struct InsertPathResultsView: View {
    let model: InsertPathModel

    var body: some View {
        if !model.entries.isEmpty {
            ScrollViewReader { proxy in
                ScrollView(.vertical) {
                    LazyVStack(alignment: .leading, spacing: InsertPathMetrics.rowSpacing) {
                        ForEach(model.entries) { entry in
                            InsertPathRowView(
                                title: entry.title,
                                matchRanges: entry.matchRanges,
                                icon: model.icon(forPath: entry.fullPath),
                                isRecent: entry.isRecent,
                                isSelected: model.selectedEntryID == entry.id,
                                onSelect: { model.commit(entryID: entry.id) },
                                onHover: { model.hover(entryID: entry.id) }
                            )
                            .id(entry.id)
                        }
                    }
                    .padding(.horizontal, InsertPathMetrics.outerInset)
                    .padding(.top, InsertPathMetrics.listTopPadding)
                    .padding(.bottom, InsertPathMetrics.listBottomPadding)
                }
                .accessibilityLabel("Matching paths")
                .onChange(of: model.revealCount) {
                    if let selected = model.selectedEntry {
                        proxy.scrollTo(selected.id)
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let statusMessage = model.statusMessage {
            Text(statusMessage)
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 12)
                .frame(height: InsertPathMetrics.emptyMessageHeight)
                .padding(.bottom, InsertPathMetrics.listBottomPadding)
        }
    }
}

private struct InsertPathRowView: View {
    let title: String
    let matchRanges: [Range<String.Index>]
    let icon: NSImage
    let isRecent: Bool
    let isSelected: Bool
    let onSelect: () -> Void
    let onHover: () -> Void

    @State private var hoveringRecentBadge = false

    private static let recentHelpText = "Recently used path. Press ⌘⌫ to remove from recents."

    var body: some View {
        HStack(spacing: 6) {
            Image(nsImage: icon)
                .resizable()
                .interpolation(.high)
                .aspectRatio(contentMode: .fit)
                .frame(width: 16, height: 16)
                .accessibilityHidden(true)

            Text(CommandPaletteSearch.attributedString(
                title,
                matchRanges: matchRanges,
                font: .system(size: 13, weight: isSelected ? .medium : .regular),
                highlightFont: .system(size: 13, weight: .semibold),
                baseColor: isSelected ? .white : .primary,
                highlightColor: isSelected ? .white : .accentColor
            ))
            .lineLimit(1)
            .truncationMode(.middle)

            Spacer(minLength: 6)

            if isRecent {
                Image(systemName: "clock.arrow.trianglehead.counterclockwise.rotate.90")
                    .font(.system(size: 12.5, weight: .regular))
                    .foregroundStyle(recentIconColor)
                    .frame(width: 18, height: 18)
                    .background(
                        hoveringRecentBadge
                            ? (isSelected ? Color.white.opacity(0.18) : Color.primary.opacity(0.08))
                            : Color.clear,
                        in: RoundedRectangle(cornerRadius: 4, style: .continuous)
                    )
                    .onHover { hovering in
                        hoveringRecentBadge = hovering
                    }
                    .help(Self.recentHelpText)
                    .accessibilityLabel("Recently used path")
                    .accessibilityHint("Press Command Delete to remove from recents.")
            }
        }
        .padding(.horizontal, 6)
        .frame(height: InsertPathMetrics.rowHeight)
        .background(
            isSelected ? Color.accentColor : Color.clear,
            in: RoundedRectangle(cornerRadius: InsertPathMetrics.rowCornerRadius, style: .continuous)
        )
        .contentShape(Rectangle())
        .onContinuousHover { phase in
            if case .active = phase {
                onHover()
            }
        }
        .onTapGesture {
            onSelect()
        }
        .help(isRecent ? Self.recentHelpText : "")
        .accessibilityElement(children: .combine)
        .accessibilityLabel(title)
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
    }

    private var recentIconColor: Color {
        if isSelected {
            return hoveringRecentBadge ? .white : .white.opacity(0.88)
        }
        return hoveringRecentBadge ? .primary : .secondary
    }
}
