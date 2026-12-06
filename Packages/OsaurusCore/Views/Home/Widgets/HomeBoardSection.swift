//
//  HomeBoardSection.swift
//  osaurus
//
//  A board of widgets, Home ▸ Widgets or a Space's: two columns, in the
//  person's order. A full widget takes a row of its own; a narrow lane
//  shows one column.
//  Rows draw as they scroll into view. Edit Widgets keeps each widget live
//  under a toolbar to drag, resize, remove or move it; Add widget and Done
//  sit in the board's own title row, pinned while it scrolls.
//

import SwiftUI
import UniformTypeIdentifiers

enum HomeBoardLayout {
    /// Narrower than this, every widget takes the full width.
    static let twoColumnMinimumWidth: CGFloat = 520

    /// The board's rows: half widgets pair up in order, and a full one
    /// starts a row of its own (a half one before it then sits alone).
    static func rows(_ entries: [HomeBoardEntry], columns: Int) -> [[HomeBoardEntry]] {
        guard columns > 1 else { return entries.map { [$0] } }
        var rows: [[HomeBoardEntry]] = []
        var pending: HomeBoardEntry?
        for entry in entries {
            if entry.size == .full {
                if let half = pending { rows.append([half]) }
                pending = nil
                rows.append([entry])
            } else if let half = pending {
                rows.append([half, entry])
                pending = nil
            } else {
                pending = entry
            }
        }
        if let half = pending { rows.append([half]) }
        return rows
    }

    static func columns(width: CGFloat) -> Int { width > 0 && width < twoColumnMinimumWidth ? 1 : 2 }
}

extension HomeBoardLayout {
    /// How far the board's title row moves down to stay at the top of the
    /// scroll view while the board scrolls under it, never past the
    /// board's own bottom.
    static func pinOffset(sectionMinY: CGFloat, sectionHeight: CGFloat, headerHeight: CGFloat) -> CGFloat {
        min(max(0, -sectionMinY), max(0, sectionHeight - headerHeight))
    }

    /// Where a dragged widget lands on `target`: after it when dragged
    /// forward, before it when dragged back (`SpaceBoardStore.move(_:onto:in:)`).
    static func landsAfter(from: Int?, target: Int) -> Bool {
        guard let from else { return false }
        return target > from
    }

    /// The Add widget slot fills the last row's empty half, else starts a
    /// row of its own.
    static func slotJoinsLastRow(_ rows: [[HomeBoardEntry]], columns: Int) -> Bool {
        guard columns > 1, let last = rows.last else { return false }
        return last.count == 1 && last.first?.size == .half
    }
}

/// What a widget on the edit board says about itself.
enum HomeBoardEditWords {
    /// "From Planner. Weekdays at 8:00 AM." / "Run by hand."
    static func line(agentName: String?, automation: OsaurusEvent?, style: AutomationSentence.Style = .current) -> String {
        let how =
            automation.map {
                AutomationSentence.capitalizedFirst(AutomationSentence.short($0, style: style), locale: style.locale)
            } ?? L("Run by hand")
        guard let agentName, !agentName.isEmpty else { return L("\(how).") }
        return L("From \(agentName). \(how).")
    }

    /// The widget's name: its title, else the workflow's name, with its
    /// inputs when it has some: "Stock Quote (NVDA)".
    static func name(_ entry: HomeBoardEntry, workflow: InstalledWorkflow) -> String {
        let widget = entry.isLastResult ? nil : workflow.definition.widgets.first { $0.id == entry.widgetID }
        let trimmed = widget?.title.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let title = trimmed.isEmpty ? workflow.name : trimmed
        guard let inputs = WidgetParameters.label(entry.scope(widget), inputSchema: workflow.definition.inputSchema),
            inputs != title
        else { return title }
        return L("\(title) (\(inputs))")
    }
}

struct HomeBoardSection: View {
    @Environment(\.theme) private var theme
    let windowState: ChatWindowState
    let board: SpaceBoard
    @Binding var editing: Bool
    /// Stands in for the "Widgets" heading on a Space's page, where the
    /// Space's name is the heading.
    var title: AnyView?
    /// Off while the title is being renamed, so Return and Escape reach
    /// its field instead of Done.
    var finishesWithKeys = true
    let onAddWidget: () -> Void
    @ObservedObject private var store = SpaceBoardStore.shared
    @ObservedObject private var installed = InstalledWorkflowStore.shared
    @ObservedObject private var overview = HomeNeedsYouModel.shared.overview

    @State private var width: CGFloat = 0
    @State private var dragging: UUID?
    /// The widget the drag is over; the insertion bar shows beside it.
    @State private var dropTarget: UUID?
    @State private var frame: CGRect = .zero
    @State private var headerHeight: CGFloat = 0

    private static let slotHeight: CGFloat = 140

    /// The entries whose workflow is still here, with it.
    private var shown: [(entry: HomeBoardEntry, workflow: InstalledWorkflow)] {
        store.entries(in: board).compactMap { entry in installed.workflow(id: entry.workflowID).map { (entry, $0) } }
    }

    var body: some View {
        let shown = shown
        let workflows = Dictionary(shown.map { ($0.entry.id, $0.workflow) }, uniquingKeysWith: { first, _ in first })
        let entries = shown.map(\.entry)
        let columns = HomeBoardLayout.columns(width: width)
        let rows = HomeBoardLayout.rows(entries, columns: columns)
        let slotJoins = HomeBoardLayout.slotJoinsLastRow(rows, columns: columns)
        let pin =
            editing
            ? HomeBoardLayout.pinOffset(sectionMinY: frame.minY, sectionHeight: frame.height, headerHeight: headerHeight)
            : 0
        VStack(alignment: .leading, spacing: theme.space.s12) {
            header(isEmpty: shown.isEmpty, pinned: pin > 0)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { headerHeight = $0 }
                .offset(y: pin)
                .zIndex(1)
            if shown.isEmpty && !editing {
                empty
            } else {
                LazyVStack(alignment: .leading, spacing: theme.space.s16) {
                    ForEach(rows, id: \.first?.id) { row in
                        HStack(alignment: .top, spacing: theme.space.s16) {
                            ForEach(row) { entry in
                                if let workflow = workflows[entry.id] {
                                    cell(entry, workflow: workflow, entries: entries, columns: columns)
                                }
                            }
                            if columns > 1, row.count == 1, row.first?.size == .half {
                                if editing, slotJoins, row.first?.id == rows.last?.first?.id {
                                    addSlot
                                } else {
                                    Color.clear.frame(maxWidth: .infinity, maxHeight: 1)
                                }
                            }
                        }
                        .fixedSize(horizontal: false, vertical: true)
                    }
                    if editing, !slotJoins {
                        HStack(alignment: .top, spacing: theme.space.s16) {
                            addSlot
                            if columns > 1 { Color.clear.frame(maxWidth: .infinity, maxHeight: 1) }
                        }
                    }
                }
            }
        }
        .onGeometryChange(for: CGRect.self) { [editing] in editing ? $0.frame(in: .scrollView) : .zero } action: {
            frame = $0
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
        .task(id: Set(shown.map(\.entry.id))) {
            HomeWidgetModel.shared.track(shown.map(\.entry))
        }
        .animation(theme.motion.quick, value: store.entries(in: board))
        .onChange(of: editing) { _, now in
            if !now {
                dragging = nil
                dropTarget = nil
            }
        }
    }

    // MARK: Title row

    /// "Widgets" (or the Space's title) with Edit Widgets at its right
    /// edge; editing, Add widget and Done take that place. Return and
    /// Escape both finish.
    private func header(isEmpty: Bool, pinned: Bool) -> some View {
        Group {
            if let title {
                HStack(alignment: .center, spacing: theme.space.s8) {
                    title
                    Spacer(minLength: theme.space.s8)
                    if editing { StatusChip(L("Editing"), tone: .accent) }
                    controls(isEmpty: isEmpty)
                }
            } else {
                HomeSectionHeader(title: L("Widgets"), badge: editing ? L("Editing") : nil) {
                    controls(isEmpty: isEmpty)
                }
            }
        }
        // While pinned the row covers the widgets under it with room above
        // and below; the room is drawn outside it, so editing moves nothing.
        .background {
            if editing { theme.surface.canvas.padding(.vertical, -theme.space.s8) }
        }
        .overlay(alignment: .bottom) {
            if pinned { ThemeHairlineDivider(color: theme.border.subtle).offset(y: theme.space.s8) }
        }
    }

    @ViewBuilder
    private func controls(isEmpty: Bool) -> some View {
        if editing {
            SettingsButton(.secondary, L("Add widget"), icon: "plus", size: .compact, verbatim: true) {
                onAddWidget()
            }
            .fixedSize()
            .lessonAnchor("lessons.addWidget")
            SettingsButton(.primary, L("Done"), size: .compact, verbatim: true) { editing = false }
                .keyboardShortcut(finishesWithKeys ? .defaultAction : nil)
                .fixedSize()
                .background {
                    Button { editing = false } label: { EmptyView() }
                        .keyboardShortcut(finishesWithKeys ? .cancelAction : nil)
                        .opacity(0)
                        .accessibilityHidden(true)
                }
        } else if !isEmpty {
            SettingsButton(.secondary, L("Edit Widgets"), size: .compact, verbatim: true) { editing = true }
                .fixedSize()
                .settingsLandingAnchor("home.board.edit")
        }
    }

    @ViewBuilder
    private var empty: some View {
        if board == .home {
            HStack(spacing: theme.space.s12) {
                VStack(alignment: .leading, spacing: theme.space.s2) {
                    Text(verbatim: L("No widgets yet"))
                        .textStyle(.body, weight: 600)
                        .foregroundStyle(theme.text.primary)
                    Text(verbatim: L("Add the results you want to see every day."))
                        .textStyle(.body)
                        .foregroundStyle(theme.text.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                SettingsButton(.secondary, L("Edit Widgets"), size: .compact, verbatim: true) { editing = true }
                    .fixedSize()
                    .settingsLandingAnchor("home.board.edit")
            }
            .padding(.horizontal, theme.space.s16)
            .padding(.vertical, theme.space.s12)
            .settingsChrome(.card)
        } else {
            SettingsEmptyState(
                inline: "square.grid.2x2", title: "This Space is empty",
                hint: "Add widgets from your workflows to see their latest results together.",
                action: .init(title: L("Add widget"), icon: "plus", handler: onAddWidget, lessonAnchor: "lessons.addWidget")
            )
            .frame(maxWidth: .infinity, minHeight: Self.slotHeight * 2)
            .overlay { Self.dashedOutline(theme) }
        }
    }

    /// The end of the grid while editing: a dashed tile where the next
    /// widget lands.
    private var addSlot: some View {
        Button(action: onAddWidget) {
            VStack(spacing: theme.space.s6) {
                Image(systemName: "plus")
                    .glyphSize(.large, weight: .medium)
                    .accessibilityHidden(true)
                Text(verbatim: L("Add widget"))
                    .textStyle(.body, weight: 600)
            }
            .foregroundStyle(theme.text.secondary)
            .frame(maxWidth: .infinity, minHeight: Self.slotHeight)
            .overlay { Self.dashedOutline(theme) }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(L("Add widget"))
    }

    static func dashedOutline(_ theme: any ThemeProtocol) -> some View {
        RoundedRectangle(cornerRadius: theme.radius.large)
            .strokeBorder(theme.border.strong, style: StrokeStyle(lineWidth: theme.stroke.default, dash: [5, 4]))
    }

    // MARK: Widgets

    @ViewBuilder
    private func cell(
        _ entry: HomeBoardEntry, workflow: InstalledWorkflow, entries: [HomeBoardEntry], columns: Int
    ) -> some View {
        let index = entries.firstIndex { $0.same(entry) } ?? 0
        let canMoveUp = index > 0
        let canMoveDown = index < entries.count - 1
        if editing {
            let name = HomeBoardEditWords.name(entry, workflow: workflow)
            let from = dragging.flatMap { id in entries.firstIndex { $0.id == id } }
            let after = HomeBoardLayout.landsAfter(from: from, target: index)
            let beside = columns > 1 && entry.size == .half
            WidgetFrame(workflow: workflow, entry: entry, windowState: windowState, board: board)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
                .overlay { Color.clear.contentShape(Rectangle()) }
                .overlay { Self.dashedOutline(theme) }
                .overlay(alignment: .topTrailing) {
                    HomeBoardEditToolbar(
                        entry: entry, name: name, line: line(workflow, entry: entry, name: name), store: store,
                        board: board,
                        canMoveUp: canMoveUp, canMoveDown: canMoveDown, onRemove: { remove(entry, name: name) }
                    )
                    .padding(theme.space.s8)
                }
                .overlay(alignment: beside ? (after ? .trailing : .leading) : (after ? .bottom : .top)) {
                    if dropTarget == entry.id, dragging != entry.id {
                        insertionBar(beside: beside, after: after)
                    }
                }
                .opacity(dragging == entry.id && dropTarget != nil ? 0.4 : 1)
                .accessibilityElement(children: .contain)
                .accessibilityLabel(Text(verbatim: name))
                .accessibilityAction(named: Text(verbatim: L("Move up"))) { store.move(entry, by: -1, in: board) }
                .accessibilityAction(named: Text(verbatim: L("Move down"))) { store.move(entry, by: 1, in: board) }
                .onDrag {
                    dragging = entry.id
                    return NSItemProvider(object: entry.id.uuidString as NSString)
                }
                .onDrop(
                    of: [.text],
                    delegate: HomeBoardDropDelegate(
                        target: entry, dragging: $dragging, dropTarget: $dropTarget, store: store, board: board))
        } else {
            WidgetFrame(workflow: workflow, entry: entry, windowState: windowState, board: board)
        }
    }

    /// Where the dragged widget will land: a bar in the gap beside the
    /// widget, or above or below a full-width one.
    private func insertionBar(beside: Bool, after: Bool) -> some View {
        let shift = (theme.space.s8 + theme.space.s2) * (after ? 1 : -1)
        return Rectangle()
            .fill(theme.border.focus)
            .frame(width: beside ? theme.space.s4 : nil, height: beside ? nil : theme.space.s4)
            .offset(x: beside ? shift : 0, y: beside ? 0 : shift)
            .accessibilityHidden(true)
    }

    private func line(_ workflow: InstalledWorkflow, entry: HomeBoardEntry, name: String) -> String {
        let agent = HomeWidgetWords.agentName(workflow.definition, name: HomeWidgetWords.liveAgentName)
        let own = WidgetAutomations.shown(overview.automations(forWorkflowID: workflow.id), forWidget: entry.id)
        let on =
            own.first { $0.isEnabled && $0.action.workflow?.widgetInstanceID == entry.id }
            ?? own.first(where: \.isEnabled)
        let how = HomeBoardEditWords.line(agentName: agent, automation: on)
        return name == workflow.name ? how : L("\(workflow.name). \(how)")
    }

    /// Removes the widget and its own schedules, never the workflow, with
    /// Undo in a toast that puts both back.
    private func remove(_ entry: HomeBoardEntry, name: String) {
        guard let index = store.entries(in: board).firstIndex(where: { $0.same(entry) }) else { return }
        store.remove(entry, from: board)
        let schedules = WidgetAutomations.deleteBound(to: [entry.id])
        let board = board
        let actionID = "home.board.undo.\(UUID().uuidString)"
        ToastManager.shared.registerActionHandler(for: actionID) { _ in
            Task { @MainActor in
                SpaceBoardStore.shared.insert(entry, at: index, in: board)
                WidgetAutomations.restore(schedules)
                ToastManager.shared.unregisterActionHandler(for: actionID)
            }
        }
        let message =
            board == .home
            ? L("Removed \(name) from Home") : L("Removed \(name) from \(store.name(of: board))")
        ToastManager.shared.action(message, action: .custom(id: actionID), buttonTitle: L("Undo"))
    }
}

/// Shows where the dragged widget will land as it passes over another, and
/// moves it there on drop.
private struct HomeBoardDropDelegate: DropDelegate {
    let target: HomeBoardEntry
    @Binding var dragging: UUID?
    @Binding var dropTarget: UUID?
    let store: SpaceBoardStore
    let board: SpaceBoard

    func dropEntered(info: DropInfo) {
        guard let dragging, dragging != target.id else { return }
        dropTarget = target.id
    }

    func dropExited(info: DropInfo) {
        if dropTarget == target.id { dropTarget = nil }
    }

    func dropUpdated(info: DropInfo) -> DropProposal? { DropProposal(operation: .move) }

    func performDrop(info: DropInfo) -> Bool {
        defer {
            dragging = nil
            dropTarget = nil
        }
        guard let dragging, dragging != target.id else { return false }
        Task { @MainActor in
            guard let moving = store.entries(in: board).first(where: { $0.id == dragging }) else { return }
            store.move(moving, onto: target, in: board)
        }
        return true
    }
}

/// The controls over a widget on the edit board: a handle to drag it,
/// Half or Full, Remove, and More with Move Up and Move Down. Removing
/// never touches the workflow.
private struct HomeBoardEditToolbar: View {
    @Environment(\.theme) private var theme
    let entry: HomeBoardEntry
    let name: String
    /// Where it comes from and how it runs.
    let line: String
    let store: SpaceBoardStore
    let board: SpaceBoard
    let canMoveUp: Bool
    let canMoveDown: Bool
    let onRemove: () -> Void

    var body: some View {
        let half = entry.size == .half
        HStack(spacing: theme.space.s2) {
            Image(systemName: "line.3.horizontal")
                .glyphSize(.footnote)
                .foregroundStyle(theme.text.tertiary)
                .padding(.horizontal, theme.space.s6)
                .help(L("Drag to reorder. \(line)"))
                .accessibilityHidden(true)
            SettingsIconButton(
                half ? "arrow.left.and.right" : "arrow.right.and.line.vertical.and.arrow.left",
                help: half ? L("Full width") : L("Half width"), size: .compact
            ) { store.setSize(half ? .full : .half, for: entry, in: board) }
            .accessibilityLabel(Text(verbatim: half ? L("Make \(name) full width") : L("Make \(name) half width")))
            SettingsIconButton(
                "minus.circle", help: L("Remove Widget"), size: .compact, isDestructive: true, action: onRemove
            )
            .accessibilityLabel(
                Text(
                    verbatim: board == .home
                        ? L("Remove \(name) from Home") : L("Remove \(name) from \(store.name(of: board))")))
            SettingsOverflowMenu(help: "More", size: .compact) {
                Button { store.move(entry, by: -1, in: board) } label: { Label(L("Move up"), systemImage: "arrow.up") }
                    .disabled(!canMoveUp)
                Button { store.move(entry, by: 1, in: board) } label: { Label(L("Move down"), systemImage: "arrow.down") }
                    .disabled(!canMoveDown)
            }
        }
        .padding(theme.space.s4)
        .settingsChrome(.overlay)
    }
}
