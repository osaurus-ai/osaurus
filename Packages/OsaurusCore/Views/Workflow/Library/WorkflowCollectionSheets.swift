//
//  WorkflowCollectionSheets.swift
//  osaurus
//
//  Naming a collection (New Collection…, Rename Collection…) and
//  choosing its color and glyph (Change Color and Glyph…).
//

import SwiftUI

/// What the collection name sheet was opened for.
struct WorkflowCollectionNameRequest: Identifiable {
    enum Purpose {
        /// A new collection; what's in `moving` goes into it.
        case create(moving: [WorkflowLibraryItem.Kind])
        case rename(WorkflowCollection)
    }

    let id = UUID()
    let purpose: Purpose
}

struct WorkflowCollectionNameSheet: View {
    @Environment(\.theme) private var theme
    let request: WorkflowCollectionNameRequest
    let onSave: (String) -> Void
    let onCancel: () -> Void

    @State private var name = ""

    private var isRename: Bool { if case .rename = request.purpose { return true } else { return false } }
    private var cleaned: String? { WorkflowCollection.cleanedName(name) }

    var body: some View {
        VStack(spacing: theme.space.s0) {
            SettingsSheetHeader(
                icon: isRename ? "pencil" : "folder.badge.plus",
                title: isRename ? "Rename Collection" : "New Collection",
                subtitleText: subtitle,
                onClose: onCancel
            )
            VStack(alignment: .leading, spacing: theme.space.s8) {
                SettingsFieldLabel("Collection Name")
                SettingsTextField(
                    placeholder: L("e.g., Finance"), text: $name, icon: "folder", autofocus: true,
                    onSubmit: save)
                Text("A collection is only a place in your library. It never changes who can start a workflow.", bundle: .module)
                    .font(SettingsFont.rowDescription)
                    .foregroundStyle(theme.text.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(theme.space.s24)
            .frame(maxWidth: .infinity, alignment: .topLeading)
            Spacer(minLength: theme.space.s0)
            SettingsSheetFooter(
                primary: SettingsSheetFooter.Action(
                    label: isRename ? "Rename" : "Create", isEnabled: cleaned != nil, handler: save),
                secondary: SettingsSheetFooter.Action(label: "Cancel", handler: onCancel),
                hint: nil
            )
        }
        .fittedSheetFrame(width: 440, height: 280)
        .settingsSheetSurface()
        .overlay(
            RoundedRectangle(cornerRadius: theme.radius.xlarge)
                .stroke(theme.border.subtle, lineWidth: theme.stroke.default)
        )
        .onAppear {
            if case .rename(let collection) = request.purpose, name.isEmpty { name = collection.name }
        }
    }

    private var subtitle: String {
        switch request.purpose {
        case .rename(let collection): return collection.name
        case .create(let moving):
            if moving.isEmpty { return L("Group workflows however you like.") }
            return moving.count == 1 ? L("The workflow moves into it.") : L("The \(moving.count) workflows move into it.")
        }
    }

    private func save() {
        guard let cleaned else { return }
        onSave(cleaned)
    }
}

/// Change Color and Glyph…: the palette and a searchable symbol grid,
/// saved together.
struct WorkflowCollectionLookSheet: View {
    @Environment(\.theme) private var theme
    let collection: WorkflowCollection
    let onSave: (String, WorkflowColor) -> Void
    let onCancel: () -> Void

    @State private var glyph = WorkflowCollection.defaultGlyph
    @State private var color = WorkflowColor.blue

    var body: some View {
        VStack(spacing: theme.space.s0) {
            SettingsSheetHeader(
                icon: "paintpalette", title: "Change Color and Glyph", subtitleText: collection.name, onClose: onCancel)
            VStack(alignment: .leading, spacing: theme.space.s16) {
                HStack(spacing: theme.space.s12) {
                    WorkflowFaceTile(face: WorkflowFace(glyph: glyph, color: color), size: theme.space.s40)
                    HStack(spacing: theme.space.s8) {
                        ForEach(WorkflowColor.allCases, id: \.self) { option in
                            swatch(option)
                        }
                    }
                }
                SettingsSymbolPickerGrid(
                    source: .catalog(SymbolCatalog.shared, allowsCustom: false), selection: glyph,
                    onPick: { glyph = $0 }, onCancel: onCancel)
                    .settingsChrome(.canvas)
            }
            .padding(theme.space.s24)
            SettingsSheetFooter(
                primary: SettingsSheetFooter.Action(
                    label: "Save", isEnabled: glyph != collection.glyph || color != collection.color,
                    handler: { onSave(glyph, color) }),
                secondary: SettingsSheetFooter.Action(label: "Cancel", handler: onCancel),
                hint: nil
            )
        }
        .fixedSize()
        .settingsSheetSurface()
        .overlay(
            RoundedRectangle(cornerRadius: theme.radius.xlarge)
                .stroke(theme.border.subtle, lineWidth: theme.stroke.default)
        )
        .onAppear {
            glyph = collection.glyph
            color = collection.color
        }
    }

    private func swatch(_ option: WorkflowColor) -> some View {
        Button { color = option } label: {
            Circle()
                .fill(theme.dataInk(option.ink))
                .frame(width: theme.space.s16, height: theme.space.s16)
                .padding(theme.space.s2)
                .overlay {
                    if option == color {
                        Circle().strokeBorder(theme.text.primary, lineWidth: theme.stroke.focus)
                    }
                }
        }
        .buttonStyle(.plain)
        .help(Text(verbatim: option.title))
        .accessibilityLabel(Text(verbatim: option.title))
        .accessibilityAddTraits(option == color ? .isSelected : [])
    }
}

extension WorkflowColor {
    var title: String {
        switch self {
        case .blue: return L("Blue")
        case .green: return L("Green")
        case .orange: return L("Orange")
        case .purple: return L("Purple")
        case .teal: return L("Teal")
        case .pink: return L("Pink")
        case .indigo: return L("Indigo")
        case .cyan: return L("Cyan")
        case .gray: return L("Gray")
        }
    }
}
