//
//  SettingsSymbolPicker.swift
//  osaurus
//
//  Choosing an SF Symbol:
//
//  - `SettingsSymbolPicker`      the icon tile that opens the grid in a popover
//  - `SettingsSymbolPickerGrid`  search box above a grid of symbols
//
//  Fed either a fixed list (Spaces) or the `SymbolCatalog`, which adds
//  category headers, keyword search ("gym" finds `dumbbell`), and a field
//  for any other SF Symbol name.
//

import AppKit
import SwiftUI

/// What a symbol picker offers.
enum SettingsSymbolSource {
    /// A fixed set, searched by the words in each name.
    case list([String])
    /// The curated catalog; `allowsCustom` adds a field for any SF Symbol name.
    case catalog(SymbolCatalog, allowsCustom: Bool)
}

/// An icon tile that shows `selection` and opens a searchable grid to pick
/// another. `isPresented` lets a menu command open it.
struct SettingsSymbolPicker: View {
    @Environment(\.theme) private var theme

    let source: SettingsSymbolSource
    @Binding var selection: String
    @Binding var isPresented: Bool
    /// The tile's side; the default is a page title's icon.
    var tileSize: CGFloat? = nil
    var help: LocalizedStringKey = "Change Icon"

    init(
        symbols: [String], selection: Binding<String>, isPresented: Binding<Bool>, tileSize: CGFloat? = nil,
        help: LocalizedStringKey = "Change Icon"
    ) {
        self.init(source: .list(symbols), selection: selection, isPresented: isPresented, tileSize: tileSize, help: help)
    }

    init(
        source: SettingsSymbolSource, selection: Binding<String>, isPresented: Binding<Bool>,
        tileSize: CGFloat? = nil, help: LocalizedStringKey = "Change Icon"
    ) {
        self.source = source
        self._selection = selection
        self._isPresented = isPresented
        self.tileSize = tileSize
        self.help = help
    }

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
            SettingsSymbolPickerGrid(source: source, selection: selection) { picked in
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

    let source: SettingsSymbolSource
    let selection: String
    let onPick: (String) -> Void
    let onCancel: () -> Void

    @State private var query = ""
    @State private var customName = ""
    @State private var showsCustom = false

    private static let columnCount = 8

    init(symbols: [String], selection: String, onPick: @escaping (String) -> Void, onCancel: @escaping () -> Void) {
        self.init(source: .list(symbols), selection: selection, onPick: onPick, onCancel: onCancel)
    }

    init(
        source: SettingsSymbolSource, selection: String, onPick: @escaping (String) -> Void,
        onCancel: @escaping () -> Void
    ) {
        self.source = source
        self.selection = selection
        self.onPick = onPick
        self.onCancel = onCancel
    }

    /// The grid's groups: one untitled group for a list or a search, the
    /// catalog's categories otherwise.
    private var groups: [(id: String, title: String?, symbols: [String])] {
        switch source {
        case .list(let symbols):
            let prepared = SearchService.PreparedQuery(query)
            guard !prepared.tokens.isEmpty else { return [("all", nil, symbols)] }
            return [("matches", nil, symbols.filter { SearchService.matches(prepared, in: Self.words($0)) })]
        case .catalog(let catalog, _):
            if query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return catalog.categories.map {
                    ($0.id, String(localized: String.LocalizationValue($0.title), bundle: .module), $0.symbols)
                }
            }
            return [("matches", nil, catalog.search(query))]
        }
    }

    private var allowsCustom: Bool {
        if case .catalog(_, let allows) = source { return allows }
        return false
    }

    /// "chart.line.uptrend.xyaxis" matches "chart", "line" or "uptrend".
    static func words(_ symbol: String) -> String {
        symbol.replacingOccurrences(of: ".", with: " ")
    }

    static func isDrawable(_ name: String) -> Bool {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return !trimmed.isEmpty && NSImage(systemSymbolName: trimmed, accessibilityDescription: nil) != nil
    }

    private var cell: CGFloat { theme.space.s32 }
    private var spacing: CGFloat { theme.space.s6 }
    private var gridWidth: CGFloat {
        CGFloat(Self.columnCount) * cell + CGFloat(Self.columnCount - 1) * spacing
    }
    private var inset: CGFloat { theme.space.s12 }
    /// Extra popover width for the scroller. A legacy scroller takes this
    /// from the scroll view, which would otherwise squeeze and off-center
    /// the grid; an overlay one floats over this margin instead of a column.
    private static let scrollerGutter = NSScroller.scrollerWidth(for: .regular, scrollerStyle: .legacy)

    var body: some View {
        let groups = groups
        let first = groups.lazy.flatMap(\.symbols).first
        VStack(spacing: theme.space.s0) {
            SearchField(
                text: $query, placeholder: "Search icons", fillsAvailableWidth: true,
                onSubmit: { if let first { onPick(first) } },
                onCancel: onCancel,
                autofocus: true
            )
            .padding(.horizontal, inset)
            .padding(.vertical, theme.space.s10)
            Divider()
            if first == nil {
                Text("No matches", bundle: .module)
                    .font(SettingsFont.caption)
                    .foregroundColor(theme.text.tertiary)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, theme.space.s24)
            } else {
                ScrollView {
                    LazyVGrid(
                        columns: Array(repeating: GridItem(.fixed(cell), spacing: spacing), count: Self.columnCount),
                        alignment: .leading,
                        spacing: spacing
                    ) {
                        ForEach(groups, id: \.id) { group in
                            Section {
                                ForEach(group.symbols, id: \.self) { symbolButton($0) }
                            } header: {
                                if let title = group.title {
                                    Text(verbatim: title)
                                        .font(SettingsFont.caption)
                                        .foregroundColor(theme.text.tertiary)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .padding(.top, theme.space.s8)
                                        .accessibilityAddTraits(.isHeader)
                                }
                            }
                        }
                    }
                    .padding(.horizontal, inset)
                    .padding(.top, theme.space.s4)
                    .padding(.bottom, inset)
                    .frame(maxWidth: .infinity)
                }
                .frame(height: (cell + spacing) * 6 + theme.space.s24)
            }
            if allowsCustom {
                Divider()
                customRow
                    .padding(.horizontal, inset)
                    .padding(.vertical, theme.space.s8)
            }
        }
        .frame(width: gridWidth + 2 * inset + Self.scrollerGutter)
    }

    private func symbolButton(_ symbol: String) -> some View {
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

    @ViewBuilder
    private var customRow: some View {
        if showsCustom {
            let drawable = Self.isDrawable(customName)
            HStack(spacing: theme.space.s8) {
                Image(systemName: drawable ? customName.trimmingCharacters(in: .whitespacesAndNewlines) : "questionmark.square.dashed")
                    .font(SettingsFont.glyph)
                    .foregroundStyle(drawable ? theme.text.primary : theme.text.tertiary)
                    .frame(width: cell, height: cell)
                    .accessibilityHidden(true)
                SettingsTextField(
                    placeholder: L("SF Symbol name"), text: $customName, monospaced: true,
                    isInvalid: !customName.isEmpty && !drawable, autofocus: true,
                    onSubmit: { if drawable { onPick(customName.trimmingCharacters(in: .whitespacesAndNewlines)) } })
                SettingsButton(.primary, "Use", size: .compact) {
                    onPick(customName.trimmingCharacters(in: .whitespacesAndNewlines))
                }
                .disabled(!drawable)
            }
        } else {
            SettingsButton(.tertiary, "Use a symbol name…", icon: "character.cursor.ibeam", size: .compact) {
                customName = selection
                showsCustom = true
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}
