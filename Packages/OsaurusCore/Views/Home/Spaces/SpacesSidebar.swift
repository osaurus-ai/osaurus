//
//  SpacesSidebar.swift
//  osaurus
//
//  The Spaces destination's sidebar, in the column the chat sidebar uses:
//  Home, then the person's Spaces under a group with New Space's +. Space
//  rows read like chat rows: one line, the widget count where a chat shows
//  its age, the ⋯ menu in its place on hover. Drag a row to reorder.
//  Deleting is undone from the toast.
//

import SwiftUI

struct SpacesSidebar: View {
    @Environment(\.theme) private var theme
    @ObservedObject var windowState: ChatWindowState
    @ObservedObject private var store = SpaceBoardStore.shared
    let width: CGFloat
    let selection: SpaceBoard

    @AppStorage("spacesSidebar.spacesCollapsed") private var spacesCollapsed = false
    /// The Spaces while a row is dragged; nil otherwise.
    @State private var dragOrder: [Space]?
    @State private var draggingID: UUID?
    @State private var dragOffset: CGFloat = 0
    /// How far live swaps have already moved the dragged row this drag.
    @State private var dragSwapped: CGFloat = 0

    /// "No widgets" / "1 widget" / "4 widgets".
    static func countLine(_ count: Int) -> String {
        count == 0 ? L("No widgets") : count == 1 ? L("1 widget") : L("\(count) widgets")
    }

    var body: some View {
        SidebarContainer(
            attachedEdge: .leading, topPadding: theme.space.s16, width: width, roundBottomCorners: false,
            showsBorder: false
        ) {
            ScrollView {
                VStack(alignment: .leading, spacing: theme.space.s2) {
                    NavigatorLinkRow(icon: "house", title: L("Home"), isSelected: selection == .home) {
                        windowState.selectSpace(.home)
                    }
                    group
                }
                .padding(.horizontal, theme.space.s16)
                .padding(.bottom, theme.space.s16)
            }
            .sidebarScrollEdgeFade()
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text(verbatim: L("Spaces")))
    }

    // MARK: Spaces

    @ViewBuilder
    private var group: some View {
        NavigatorGroupHeader(
            title: L("Spaces"), isCollapsed: spacesCollapsed,
            help: spacesCollapsed ? L("Show Spaces") : L("Hide Spaces"),
            onToggle: { withAnimation(theme.motion.quick) { spacesCollapsed.toggle() } }
        ) { _ in
            SettingsIconButton("plus", help: L("New Space"), size: .extraSmall, role: .tertiary, action: newSpace)
                .accessibilityLabel(Text(verbatim: L("New Space")))
                .settingsLandingAnchor("spaces.new")
        }
        .padding(.top, theme.space.s14)
        if !spacesCollapsed {
            if store.spaces.isEmpty {
                NavigatorLinkRow(icon: "plus", title: L("New Space"), action: newSpace)
            } else {
                let spaces = dragOrder ?? store.spaces
                ForEach(spaces, id: \.id) { space in row(space, count: spaces.count) }
            }
        }
    }

    private func newSpace() {
        spacesCollapsed = false
        windowState.createSpace()
    }

    private func row(_ space: Space, count: Int) -> some View {
        let isDragging = draggingID == space.id
        return SpacesSidebarRow(
            space: space, isSelected: selection == .space(space.id),
            onOpen: { windowState.selectSpace(.space(space.id)) },
            onRename: { windowState.renameSpace(space.id) },
            onChangeIcon: { windowState.changeSpaceIcon(space.id) },
            onMove: count > 1 ? { offset in move(space.id, by: offset) } : nil,
            onDelete: { delete(space) }
        )
        .offset(y: isDragging ? dragOffset : 0)
        .zIndex(isDragging ? 1 : 0)
        .gesture(
            DragGesture(minimumDistance: 4, coordinateSpace: .global)
                .onChanged { drag(space.id, translation: $0.translation.height) }
                .onEnded { _ in endDrag() },
            including: count > 1 ? .all : .subviews)
    }

    // MARK: Reorder

    private func move(_ id: UUID, by offset: Int) {
        withAnimation(theme.motion.quick) { store.moveSpace(id, by: offset) }
    }

    private func drag(_ id: UUID, translation: CGFloat) {
        if draggingID != id {
            draggingID = id
            dragOrder = store.spaces
            dragOffset = 0
            dragSwapped = 0
        }
        guard var order = dragOrder, var index = order.firstIndex(where: { $0.id == id }) else { return }
        let pitch = NavigatorRowMetrics.rowHeight + theme.space.s2
        var offset = translation - dragSwapped
        while index < order.count - 1, offset > pitch / 2 {
            order.swapAt(index, index + 1)
            index += 1
            dragSwapped += pitch
            offset -= pitch
        }
        while index > 0, offset < -pitch / 2 {
            order.swapAt(index, index - 1)
            index -= 1
            dragSwapped -= pitch
            offset += pitch
        }
        if index == 0 { offset = max(offset, 0) }
        if index == order.count - 1 { offset = min(offset, 0) }
        withAnimation(theme.motion.quick) { dragOrder = order }
        dragOffset = offset
    }

    private func endDrag() {
        if let id = draggingID, let order = dragOrder,
            let from = store.spaces.firstIndex(where: { $0.id == id }),
            let to = order.firstIndex(where: { $0.id == id })
        {
            store.moveSpace(id, by: to - from)
        }
        withAnimation(theme.motion.springAnimation(responseMultiplier: 0.8)) { dragOffset = 0 }
        draggingID = nil
        dragOrder = nil
    }

    // MARK: Delete

    private func delete(_ space: Space) {
        guard let removed = withAnimation(theme.motion.quick, { store.delete(space.id) }) else { return }
        let schedules = WidgetAutomations.deleteBound(to: Set(removed.space.entries.map(\.id)))
        if windowState.spacesSelection == .space(space.id) { windowState.spacesSelection = .home }
        let actionID = "spaces.undo.\(UUID().uuidString)"
        ToastManager.shared.registerActionHandler(for: actionID) { _ in
            Task { @MainActor in
                SpaceBoardStore.shared.restore(removed.space, at: removed.index)
                WidgetAutomations.restore(schedules)
                ToastManager.shared.unregisterActionHandler(for: actionID)
            }
        }
        ToastManager.shared.action(
            L("Deleted \(removed.space.name)"), action: .custom(id: actionID), buttonTitle: L("Undo"))
    }
}

/// One Space: its icon and name, with the widget count where a chat row
/// shows its age. The ⋯ takes the count's place on hover; it stays mounted
/// so its menu stays open once the pointer moves into it.
private struct SpacesSidebarRow: View {
    @Environment(\.theme) private var theme
    let space: Space
    let isSelected: Bool
    let onOpen: () -> Void
    let onRename: () -> Void
    let onChangeIcon: () -> Void
    /// Nil when the Space is the only one.
    let onMove: ((Int) -> Void)?
    let onDelete: () -> Void
    @State private var isHovered = false
    @State private var containsFocus = false

    var body: some View {
        let count = space.entries.count
        let control = theme.assignedMetric(
            SettingsButtonSize.extraSmall.assignment("height"), fallback: theme.space.s24)
        HStack(spacing: theme.space.s0) {
            Image(systemName: space.displayIcon)
                .glyphSize(.footnote)
                .foregroundStyle(isSelected ? theme.text.primary : theme.text.secondary)
                .frame(width: NavigatorRowMetrics.iconColumn)
                .padding(.leading, NavigatorRowMetrics.leadingInset)
                .padding(.trailing, NavigatorRowMetrics.iconGap)
                .accessibilityHidden(true)
            Text(verbatim: space.name)
                .textStyle(.label)
                .foregroundStyle(isSelected ? theme.text.primary : theme.text.secondary)
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(maxWidth: .infinity, alignment: .leading)
                .navigatorKeyboardRow(activate: onOpen)
            ZStack(alignment: .trailing) {
                if count > 0 {
                    Text(verbatim: "\(count)")
                        .textStyle(.caption)
                        .monospacedDigit()
                        .foregroundStyle(theme.text.tertiary)
                        .opacity(isHovered || containsFocus ? 0 : 1)
                        .accessibilityHidden(true)
                }
                AssignedActionMenu(accessibilityLabel: L("More actions")) {
                    menuItems
                } label: {
                    Image(systemName: "ellipsis")
                }
                .buttonStyle(SettingsIconButtonStyle(size: .extraSmall, role: .tertiary))
                .frame(width: control, height: control)
                .help(L("More actions"))
                .opacity(isHovered || containsFocus ? 1 : 0)
                .allowsHitTesting(isHovered || containsFocus)
            }
            .padding(.leading, theme.space.s4)
            .padding(.trailing, NavigatorRowMetrics.trailingInset)
        }
        .frame(height: NavigatorRowMetrics.rowHeight)
        .sidebarRowChrome(isSelected: isSelected, isHovered: isHovered, compactChatStyle: true)
        .contentShape(Rectangle())
        .onTapGesture(perform: onOpen)
        .onPreferenceChange(AssignedDescendantFocusKey.self) { containsFocus = $0 }
        .onHover { isHovered = $0 }
        .help(Text(verbatim: "\(space.name) · \(SpacesSidebar.countLine(count))"))
        .assignedContextMenu { menuItems }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: space.name))
        .accessibilityValue(Text(verbatim: SpacesSidebar.countLine(count)))
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction { onOpen() }
        .accessibilityAction(named: Text(verbatim: L("Rename Space"))) { onRename() }
        .accessibilityAction(named: Text(verbatim: L("Change Icon"))) { onChangeIcon() }
        .accessibilityAction(named: Text(verbatim: L("Move up"))) { onMove?(-1) }
        .accessibilityAction(named: Text(verbatim: L("Move down"))) { onMove?(1) }
        .accessibilityAction(named: Text(verbatim: L("Delete Space"))) { onDelete() }
    }

    @ViewBuilder
    private var menuItems: some View {
        Button(action: onRename) { Label(L("Rename Space"), systemImage: "pencil") }
        Button(action: onChangeIcon) { Label(L("Change Icon…"), systemImage: "square.grid.2x2") }
        Divider()
        Button(role: .destructive, action: onDelete) { Label(L("Delete Space"), systemImage: "trash") }
    }
}
