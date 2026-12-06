//
//  SettingsSymbolPicker.swift
//  osaurus
//
//  Choosing an SF Symbol from a fixed set:
//
//  - `SettingsSymbolPicker`      the icon tile that opens the grid in a popover
//  - `SettingsSymbolPickerGrid`  search box above a grid of symbols
//

import SwiftUI

/// An icon tile that shows `selection` and opens a searchable grid of
/// `symbols` to pick another. `isPresented` lets a menu command open it.
struct SettingsSymbolPicker: View {
    @Environment(\.theme) private var theme

    let symbols: [String]
    @Binding var selection: String
    @Binding var isPresented: Bool
    /// The tile's side; the default is a page title's icon.
    var tileSize: CGFloat? = nil
    var help: LocalizedStringKey = "Change Icon"

    var body: some View {
        Button {
            isPresented.toggle()
        } label: {
            Image(systemName: selection)
                .font(SettingsFont.glyph)
                .foregroundStyle(theme.text.primary)
                .frame(width: tileSize ?? theme.space.s32, height: tileSize ?? theme.space.s32)
        }
        .assignedSettingsIconButtonStyle(isActive: isPresented)
        .help(Text(help, bundle: .module))
        .accessibilityLabel(Text(help, bundle: .module))
        .accessibilityValue(Text(verbatim: SettingsSymbolPickerGrid.words(selection)))
        .popover(isPresented: $isPresented, arrowEdge: .bottom) {
            SettingsSymbolPickerGrid(symbols: symbols, selection: selection) { picked in
                isPresented = false
                if picked != selection { selection = picked }
            } onCancel: {
                isPresented = false
            }
            .environment(\.theme, theme)
        }
    }
}

/// The popover's content: a search box and the matching symbols.
struct SettingsSymbolPickerGrid: View {
    @Environment(\.theme) private var theme

    let symbols: [String]
    let selection: String
    let onPick: (String) -> Void
    let onCancel: () -> Void

    @State private var query = ""

    private static let columnCount = 8

    /// "chart.line.uptrend.xyaxis" matches "chart", "line" or "uptrend".
    private var matches: [String] {
        let prepared = SearchService.PreparedQuery(query)
        guard !prepared.tokens.isEmpty else { return symbols }
        return symbols.filter { SearchService.matches(prepared, in: Self.words($0)) }
    }

    /// The words search matches a symbol by, which its tooltip shows.
    static func words(_ symbol: String) -> String {
        symbol.replacingOccurrences(of: ".", with: " ")
    }

    private var cell: CGFloat { theme.space.s32 }
    private var spacing: CGFloat { theme.space.s6 }
    private var gridWidth: CGFloat {
        CGFloat(Self.columnCount) * cell + CGFloat(Self.columnCount - 1) * spacing
    }

    var body: some View {
        let matches = matches
        VStack(spacing: theme.space.s0) {
            SearchField(
                text: $query, placeholder: "Search icons", fillsAvailableWidth: true,
                onSubmit: { if let first = matches.first { onPick(first) } },
                onCancel: onCancel,
                autofocus: true
            )
            .padding(theme.space.s8)
            Divider()
            if matches.isEmpty {
                Text("No matches", bundle: .module)
                    .font(SettingsFont.caption)
                    .foregroundColor(theme.text.tertiary)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, theme.space.s24)
            } else {
                ScrollView {
                    LazyVGrid(
                        columns: Array(repeating: GridItem(.fixed(cell), spacing: spacing), count: Self.columnCount),
                        spacing: spacing
                    ) {
                        ForEach(matches, id: \.self) { symbol in
                            Button {
                                onPick(symbol)
                            } label: {
                                Image(systemName: symbol)
                                    .frame(width: cell, height: cell)
                            }
                            .assignedSettingsIconButtonStyle(isActive: symbol == selection)
                            .help(Text(verbatim: Self.words(symbol)))
                            .accessibilityRemoveTraits(.isSelected)
                            .accessibilityAddTraits(symbol == selection ? .isSelected : [])
                        }
                    }
                    .padding(theme.space.s8)
                }
                .frame(height: (cell + spacing) * 6 + theme.space.s16)
            }
        }
        .frame(width: gridWidth + theme.space.s16)
    }
}
