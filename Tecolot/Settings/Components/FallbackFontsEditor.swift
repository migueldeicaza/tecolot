import AppKit
import SwiftUI

/// Pure list mutations for the ordered fallback font list.
enum FallbackFontListOperations {
    static func adding(_ fontName: String, to list: [String]) -> [String] {
        let trimmed = fontName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !list.contains(trimmed) else {
            return list
        }
        return list + [trimmed]
    }

    static func removing(_ fontName: String, from list: [String]) -> [String] {
        list.filter { $0 != fontName }
    }

    static func moving(
        fromOffsets source: IndexSet,
        toOffset destination: Int,
        in list: [String]
    ) -> [String] {
        var result = list
        result.move(fromOffsets: source, toOffset: destination)
        return result
    }

    static func moving(
        _ fontName: String,
        by delta: Int,
        in list: [String]
    ) -> [String] {
        guard let index = list.firstIndex(of: fontName) else {
            return list
        }
        let target = index + delta
        guard list.indices.contains(target), target != index else {
            return list
        }
        var result = list
        let item = result.remove(at: index)
        result.insert(item, at: target)
        return result
    }
}

/// Ghostty-inspired grouped section for managing ordered fallback fonts.
struct FallbackFontsSection: View {
    let fallbackFonts: [String]
    let update: ((inout [String]) -> Void) -> Void

    @State private var isShowingFontPicker = false
    private static let rowHeight: CGFloat = 32
    private static let maxInlineRows = 10

    private var uniqueFallbackFonts: [String] {
        TerminalProfile.normalizedFallbackFonts(fallbackFonts)
    }

    var body: some View {
        let fonts = uniqueFallbackFonts
        Section {
            HStack(alignment: .center, spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(SettingID.appearanceFallbackFonts.title)
                    Text("Used in order for characters the terminal font doesn't have.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 8)
                Button("Add…") {
                    isShowingFontPicker = true
                }
                .buttonStyle(.bordered)
                .popover(isPresented: $isShowingFontPicker, arrowEdge: .bottom) {
                    FallbackFontPickerPopover(
                        existingFonts: Set(fonts),
                        onSelect: { fontName in
                            add(fontName)
                            isShowingFontPicker = false
                        }
                    )
                }
            }
            .settingsAnchor(.appearanceFallbackFonts)

            if !fonts.isEmpty {
                List {
                    ForEach(fonts, id: \.self) { fontName in
                        FallbackFontRow(
                            fontName: fontName,
                            isInstalled: ProfileApplier.fallbackFont(named: fontName, size: NSFont.systemFontSize) != nil,
                            canMoveUp: fonts.first != fontName,
                            canMoveDown: fonts.last != fontName,
                            onMoveUp: {
                                move(fontName, by: -1)
                            },
                            onMoveDown: {
                                move(fontName, by: 1)
                            },
                            onRemove: {
                                remove(fontName)
                            }
                        )
                        .frame(height: Self.rowHeight)
                        .listRowInsets(EdgeInsets(top: 0, leading: 0, bottom: 0, trailing: 0))
                        .listRowBackground(Color.clear)
                    }
                    .onMove(perform: move)
                }
                .listStyle(.plain)
                .scrollContentBackground(.hidden)
                .scrollDisabled(fonts.count <= Self.maxInlineRows)
                .environment(\.defaultMinListRowHeight, Self.rowHeight)
                .frame(height: CGFloat(min(fonts.count, Self.maxInlineRows)) * Self.rowHeight)
                .settingsAnchor(.appearanceFallbackFonts)
            }
        }
    }

    private func add(_ fontName: String) {
        update {
            $0 = FallbackFontListOperations.adding(fontName, to: TerminalProfile.normalizedFallbackFonts($0))
        }
    }

    private func remove(_ fontName: String) {
        update {
            $0 = FallbackFontListOperations.removing(fontName, from: TerminalProfile.normalizedFallbackFonts($0))
        }
    }

    private func move(fromOffsets source: IndexSet, toOffset destination: Int) {
        update {
            $0 = FallbackFontListOperations.moving(
                fromOffsets: source,
                toOffset: destination,
                in: TerminalProfile.normalizedFallbackFonts($0)
            )
        }
    }

    private func move(_ fontName: String, by delta: Int) {
        update {
            $0 = FallbackFontListOperations.moving(
                fontName,
                by: delta,
                in: TerminalProfile.normalizedFallbackFonts($0)
            )
        }
    }
}

private struct FallbackFontRow: View {
    let fontName: String
    let isInstalled: Bool
    let canMoveUp: Bool
    let canMoveDown: Bool
    let onMoveUp: () -> Void
    let onMoveDown: () -> Void
    let onRemove: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "line.3.horizontal")
                .font(.caption)
                .foregroundStyle(.tertiary)
                .accessibilityHidden(true)

            Text(fontName)
                .foregroundStyle(isInstalled ? .primary : .secondary)

            if !isInstalled {
                Text("Not installed")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }

            Spacer(minLength: 8)

            Button("Remove \(fontName)", systemImage: "minus.circle", action: onRemove)
                .labelStyle(.iconOnly)
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .help("Remove fallback font")
        }
        .padding(.vertical, 2)
        .contextMenu {
            Button("Move Up", action: onMoveUp)
                .disabled(!canMoveUp)
            Button("Move Down", action: onMoveDown)
                .disabled(!canMoveDown)
            Divider()
            Button("Remove", role: .destructive, action: onRemove)
        }
        .accessibilityAction(named: "Move Up") {
            if canMoveUp {
                onMoveUp()
            }
        }
        .accessibilityAction(named: "Move Down") {
            if canMoveDown {
                onMoveDown()
            }
        }
    }
}

/// Searchable popover listing all installed macOS font families (including
/// proportional, CJK, Arabic, symbol and emoji faces).
private struct FallbackFontPickerPopover: View {
    let existingFonts: Set<String>
    let onSelect: (String) -> Void

    @State private var searchText = ""
    @State private var allFamilies: [String]
    @State private var filteredFamilies: [String]
    @FocusState private var searchFocused: Bool

    init(existingFonts: Set<String>, onSelect: @escaping (String) -> Void) {
        self.existingFonts = existingFonts
        self.onSelect = onSelect
        let sorted = NSFontManager.shared.availableFontFamilies.sorted {
            $0.localizedStandardCompare($1) == .orderedAscending
        }
        _allFamilies = State(initialValue: sorted)
        _filteredFamilies = State(initialValue: sorted)
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                TextField("Search fonts", text: $searchText)
                    .textFieldStyle(.plain)
                    .focused($searchFocused)
                if !searchText.isEmpty {
                    Button("Clear search", systemImage: "xmark.circle.fill") {
                        searchText = ""
                    }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)

            Divider()

            if filteredFamilies.isEmpty, !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                ContentUnavailableView.search(text: searchText)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(filteredFamilies, id: \.self) { family in
                    let isAdded = existingFonts.contains(family)
                    Button {
                        onSelect(family)
                    } label: {
                        HStack {
                            Text(family)
                                .lineLimit(1)
                            Spacer(minLength: 8)
                            if isAdded {
                                Image(systemName: "checkmark")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(isAdded)
                    .foregroundStyle(isAdded ? .secondary : .primary)
                }
                .listStyle(.plain)
            }
        }
        .frame(width: 260, height: 320)
        .onAppear {
            searchFocused = true
        }
        .onChange(of: searchText) {
            recomputeFilteredFamilies()
        }
    }

    private func recomputeFilteredFamilies() {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        if query.isEmpty {
            filteredFamilies = allFamilies
        } else {
            filteredFamilies = allFamilies.filter {
                $0.localizedCaseInsensitiveContains(query)
            }
        }
    }
}
