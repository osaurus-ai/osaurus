//
//  SpaceBoardPage.swift
//  osaurus
//
//  One of the person's Spaces: its icon and name as the page title, both
//  edited in place, and its board with Edit Widgets on the title's row.
//  New Space and the sidebar's Rename open the page with the cursor in the
//  title; Change Icon opens it with the icon picker up.
//

import SwiftUI

struct SpaceBoardPage: View {
    @Environment(\.theme) private var theme
    @ObservedObject var windowState: ChatWindowState
    let spaceID: UUID
    @ObservedObject private var store = SpaceBoardStore.shared

    @State private var editing = false
    @State private var addingWidget = false
    @State private var draftName = ""
    @State private var problem: SpaceNameProblem?
    @State private var pickingIcon = false
    @FocusState private var titleFocused: Bool

    private var board: SpaceBoard { .space(spaceID) }

    var body: some View {
        ScrollView {
            HomeBoardSection(
                windowState: windowState, board: board, editing: $editing, title: AnyView(title),
                finishesWithKeys: !titleFocused, onAddWidget: { addingWidget = true }
            )
            .mainPageColumn(theme)
        }
        .mainPageScroll()
        .scrollIndicators(.automatic)
        .background(theme.surface.canvas)
        .sheet(isPresented: $addingWidget) {
            HomeAddWidgetSheet(windowState: windowState, board: board) { addingWidget = false }
                .environment(\.theme, theme)
        }
        .animation(theme.motion.standard, value: editing)
        .onAppear {
            draftName = store.name(of: board)
            takeRenameRequest()
            takeIconRequest()
        }
        .onChange(of: windowState.spaceRenameRequest) { _, _ in takeRenameRequest() }
        .onChange(of: windowState.spaceIconRequest) { _, _ in takeIconRequest() }
        .onChange(of: store.name(of: board)) { _, name in if !titleFocused { draftName = name } }
        .onChange(of: titleFocused) { _, focused in if focused { problem = nil } }
        .onDisappear { editing = false }
    }

    // MARK: Title

    private var title: some View {
        VStack(alignment: .leading, spacing: theme.space.s4) {
            HStack(spacing: theme.space.s8) {
                SettingsSymbolPicker(
                    source: .catalog(.shared, allowsCustom: false),
                    selection: Binding(
                        get: { store.space(spaceID)?.displayIcon ?? Space.defaultIcon },
                        set: { store.setIcon(spaceID, to: $0) }),
                    isPresented: $pickingIcon,
                    tileSize: theme.space.s40
                )
                .settingsLandingAnchor("spaces.icon")
                SettingsTitleField(
                    placeholder: L("Space name"), text: $draftName, focus: $titleFocused, onCommit: commit, size: .page
                )
                .frame(maxWidth: HomeLayout.leftLaneMinimumWidth, alignment: .leading)
                .accessibilityLabel(Text(verbatim: L("Space name")))
                .accessibilityAddTraits(.isHeader)
                .help(L("Rename Space"))
                .settingsLandingAnchor("spaces.rename")
            }
            if let problem {
                Label(Self.message(problem), systemImage: "exclamationmark.circle")
                    .textStyle(.caption)
                    .foregroundStyle(theme.statusInk(.error))
                    .transition(.opacity)
            }
        }
        .animation(theme.motion.quick, value: problem)
    }

    static func message(_ problem: SpaceNameProblem) -> String {
        switch problem {
        case .empty: L("Enter a name for the Space.")
        case .reserved: L("Home is the name of the default Space.")
        case .duplicate: L("Another Space already uses that name.")
        }
    }

    private func takeRenameRequest() {
        guard windowState.spaceRenameRequest == spaceID else { return }
        windowState.spaceRenameRequest = nil
        DispatchQueue.main.async { titleFocused = true }
    }

    private func takeIconRequest() {
        guard windowState.spaceIconRequest == spaceID else { return }
        windowState.spaceIconRequest = nil
        DispatchQueue.main.async { pickingIcon = true }
    }

    /// Saves a name the Space can take; one it can't puts the old name back
    /// and says why under the title.
    private func commit() {
        if let found = store.nameProblem(draftName, renaming: spaceID) {
            problem = found
        } else {
            store.rename(spaceID, to: draftName)
        }
        draftName = store.name(of: board)
    }
}
