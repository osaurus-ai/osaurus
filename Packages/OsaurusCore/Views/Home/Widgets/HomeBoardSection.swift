//
//  HomeBoardSection.swift
//  osaurus
//
//  Home ▸ Your board: the person's workflows as widgets, two columns, in
//  their order. A wide widget takes a row of its own. Three rows show
//  until Show all; a narrow lane shows one column. Edit board turns each
//  widget into a tile to drag, resize or remove, with Add widget at the end.
//

import SwiftUI
import UniformTypeIdentifiers

enum HomeBoardLayout {
    static let visibleRows = 3
    /// Narrower than this, every widget takes the full width.
    static let twoColumnMinimumWidth: CGFloat = 520

    /// The board's rows: small widgets pair up in order, and a wide one
    /// starts a row of its own (a small one before it then sits alone).
    static func rows(_ entries: [HomeBoardEntry], columns: Int) -> [[HomeBoardEntry]] {
        guard columns > 1 else { return entries.map { [$0] } }
        var rows: [[HomeBoardEntry]] = []
        var pending: HomeBoardEntry?
        for entry in entries {
            if entry.size == .wide {
                if let small = pending { rows.append([small]) }
                pending = nil
                rows.append([entry])
            } else if let small = pending {
                rows.append([small, entry])
                pending = nil
            } else {
                pending = entry
            }
        }
        if let small = pending { rows.append([small]) }
        return rows
    }

    static func columns(width: CGFloat) -> Int { width > 0 && width < twoColumnMinimumWidth ? 1 : 2 }

    /// Whether the Add widget tile fits beside the last row rather than
    /// under it.
    static func addTileJoinsLastRow(_ rows: [[HomeBoardEntry]], columns: Int) -> Bool {
        guard columns > 1, let last = rows.last else { return false }
        return last.count == 1 && last[0].size == .small
    }
}

/// What a tile on the edit board says under its name.
enum HomeBoardEditWords {
    /// "From Planner. Weekdays at 8:00 AM." / "Run by hand".
    static func line(agentName: String?, automation: OsaurusEvent?, style: AutomationSentence.Style = .current) -> String {
        let how =
            automation.map {
                AutomationSentence.capitalizedFirst(AutomationSentence.short($0, style: style), locale: style.locale)
            } ?? L("Run by hand")
        guard let agentName, !agentName.isEmpty else { return how }
        return L("From \(agentName). \(how).")
    }

    /// The sizes a tile offers: the widget's, or both for the default card.
    static func sizes(_ widget: WorkflowWidget?) -> [WorkflowWidget.Size] {
        guard let widget, !widget.sizes.isEmpty else { return WorkflowWidget.Size.allCases }
        return WorkflowWidget.Size.allCases.filter(widget.sizes.contains)
    }
}

/// What one board entry stands for.
enum HomeBoardItem {
    case installed(InstalledWorkflow)
    case hosted(HostedWorkflowLink)

    var name: String {
        switch self {
        case .installed(let workflow): return workflow.name
        case .hosted(let link): return link.name
        }
    }
}

struct HomeBoardSection: View {
    @Environment(\.theme) private var theme
    let windowState: ChatWindowState
    @Binding var editing: Bool
    let onAddWidget: () -> Void
    @ObservedObject private var board = HomeBoardStore.shared
    @ObservedObject private var installed = InstalledWorkflowStore.shared
    @ObservedObject private var hostedLinks = HostedWorkflowLinkStore.shared

    @State private var width: CGFloat = 0
    @State private var expanded = false
    @State private var dragging: UUID?

    /// The entries whose workflow is still here, with it.
    private var shown: [(entry: HomeBoardEntry, item: HomeBoardItem)] {
        board.entries.compactMap { entry in
            if let workflow = installed.workflow(id: entry.workflowID) { return (entry, .installed(workflow)) }
            if let link = hostedLinks.link(id: entry.workflowID) { return (entry, .hosted(link)) }
            return nil
        }
    }

    var body: some View {
        let shown = shown
        let items = Dictionary(shown.map { ($0.entry.workflowID, $0.item) }, uniquingKeysWith: { first, _ in first })
        let columns = HomeBoardLayout.columns(width: width)
        let rows = HomeBoardLayout.rows(shown.map(\.entry), columns: columns)
        let visible = expanded || editing ? rows : Array(rows.prefix(HomeBoardLayout.visibleRows))
        VStack(alignment: .leading, spacing: theme.space.s8) {
            header(isEmpty: shown.isEmpty)
            if shown.isEmpty && !editing {
                empty
            } else {
                VStack(alignment: .leading, spacing: theme.space.s16) {
                    let joins = editing && HomeBoardLayout.addTileJoinsLastRow(visible, columns: columns)
                    ForEach(Array(visible.enumerated()), id: \.element.first?.workflowID) { index, row in
                        HStack(alignment: .top, spacing: theme.space.s16) {
                            ForEach(row) { entry in
                                if let item = items[entry.workflowID] {
                                    cell(entry, item: item, columns: columns)
                                }
                            }
                            if joins && index == visible.count - 1 {
                                HomeBoardAddTile(action: onAddWidget)
                            } else if columns > 1, row.count == 1, row.first?.size == .small {
                                Color.clear.frame(maxWidth: .infinity, maxHeight: 1)
                            }
                        }
                        .fixedSize(horizontal: false, vertical: true)
                    }
                    if editing && !joins {
                        HStack(alignment: .top, spacing: theme.space.s16) {
                            HomeBoardAddTile(action: onAddWidget)
                            if columns > 1 { Color.clear.frame(maxWidth: .infinity, maxHeight: 1) }
                        }
                    }
                }
                if !editing, rows.count > visible.count {
                    HStack {
                        WorkflowTextLink(title: L("Show all \(shown.count)")) {
                            withAnimation(theme.motion.standard) { expanded = true }
                        }
                        Spacer(minLength: theme.space.s0)
                    }
                }
            }
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
        .task(id: shown.map(\.entry.workflowID)) {
            HomeWidgetModel.shared.track(shown.map(\.entry.workflowID))
        }
        .animation(theme.motion.quick, value: board.entries)
        .onChange(of: editing) { _, now in if !now { dragging = nil } }
    }

    @ViewBuilder
    private func header(isEmpty: Bool) -> some View {
        if editing {
            HomeSectionHeader(
                title: L("Your board"), badge: L("Editing"), label: L("Drag to reorder. Add as many as you like.")
            ) { EmptyView() }
        } else {
            HomeSectionHeader(title: L("Your board")) {
                if !isEmpty {
                    WorkflowTextLink(title: L("Edit board")) { editing = true }
                        .settingsLandingAnchor("home.board.edit")
                }
            }
        }
    }

    private var empty: some View {
        HStack(spacing: theme.space.s12) {
            Text(verbatim: L("Nothing on your board yet."))
                .textStyle(.body)
                .foregroundStyle(theme.text.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
            SettingsButton(.secondary, L("Add a widget"), icon: "plus", size: .compact, verbatim: true, action: onAddWidget)
                .fixedSize()
                .settingsLandingAnchor("home.board.edit")
        }
        .padding(.horizontal, theme.space.s16)
        .padding(.vertical, theme.space.s12)
        .settingsChrome(.card)
    }

    @ViewBuilder
    private func cell(_ entry: HomeBoardEntry, item: HomeBoardItem, columns: Int) -> some View {
        if editing {
            HomeBoardEditTile(entry: entry, item: item, board: board, isDragging: dragging == entry.workflowID)
                .onDrag {
                    dragging = entry.workflowID
                    return NSItemProvider(object: entry.workflowID.uuidString as NSString)
                }
                .onDrop(
                    of: [.text], delegate: HomeBoardDropDelegate(target: entry.workflowID, dragging: $dragging, board: board))
        } else {
            switch item {
            case .installed(let workflow):
                WidgetFrame(workflow: workflow, size: columns > 1 ? entry.size : .wide, windowState: windowState)
            case .hosted(let link):
                HostedWidgetFrame(link: link, windowState: windowState)
            }
        }
    }
}

/// Moves the dragged widget as it passes over another, so the board
/// reflows under the pointer.
private struct HomeBoardDropDelegate: DropDelegate {
    let target: UUID
    @Binding var dragging: UUID?
    let board: HomeBoardStore

    func dropEntered(info: DropInfo) {
        guard let dragging, dragging != target else { return }
        Task { @MainActor in board.move(dragging, onto: target) }
    }

    func dropUpdated(info: DropInfo) -> DropProposal? { DropProposal(operation: .move) }

    func performDrop(info: DropInfo) -> Bool {
        dragging = nil
        return true
    }
}

/// One widget on the edit board: its name, where it comes from and how it
/// runs, its size, and Remove. Removing never touches the workflow.
private struct HomeBoardEditTile: View {
    @Environment(\.theme) private var theme
    let entry: HomeBoardEntry
    let item: HomeBoardItem
    let board: HomeBoardStore
    let isDragging: Bool
    @ObservedObject private var overview = HomeNeedsYouModel.shared.overview

    private var line: String {
        switch item {
        case .installed(let workflow):
            let agent = HomeWidgetWords.agentName(workflow.definition, name: HomeWidgetWords.liveAgentName)
            let on = overview.automations(forWorkflowID: workflow.id).first(where: \.isEnabled)
            return HomeBoardEditWords.line(agentName: agent, automation: on)
        case .hosted(let link):
            return L("From \(link.agentName). Runs on \(link.hostLabel).")
        }
    }

    private var sizes: [WorkflowWidget.Size] {
        guard case .installed(let workflow) = item else { return [.small] }
        return HomeBoardEditWords.sizes(workflow.definition.widget.flatMap { HomeWidgetModel.shared.isDrawable($0) ? $0 : nil })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: theme.space.s8) {
            HStack(spacing: theme.space.s8) {
                Image(systemName: "circle.grid.2x3.fill")
                    .glyphSize(.footnote)
                    .foregroundStyle(theme.text.tertiary)
                    .help(L("Drag to reorder"))
                    .accessibilityHidden(true)
                Text(verbatim: item.name)
                    .textStyle(.body, weight: 600)
                    .foregroundStyle(theme.text.primary)
                    .lineLimit(1)
                Spacer(minLength: theme.space.s8)
                SettingsButton(.secondary, L("Remove"), size: .compact, verbatim: true) {
                    board.remove(entry.workflowID)
                }
                .fixedSize()
                .accessibilityLabel(Text(verbatim: L("Remove \(item.name) from your board")))
            }
            Text(verbatim: line)
                .textStyle(.caption)
                .foregroundStyle(theme.text.secondary)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: theme.space.s8) {
                Text(verbatim: L("Size"))
                    .textStyle(.caption)
                    .foregroundStyle(theme.text.secondary)
                AssignedBaseSegmentedPicker(
                    selection: Binding(get: { entry.size }, set: { board.setSize($0, for: entry.workflowID) }),
                    options: sizes.map { .init($0, $0 == .small ? L("Small") : L("Wide"), verbatim: true) },
                    size: .compact)
                    .fixedSize()
                    .accessibilityLabel(Text(verbatim: L("Size of \(item.name)")))
            }
        }
        .padding(theme.space.s16)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .settingsChrome(.cardHover)
        .opacity(isDragging ? 0.5 : 1)
        .contentShape(Rectangle())
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text(verbatim: item.name))
        .accessibilityAction(named: Text(verbatim: L("Move earlier"))) { board.move(entry.workflowID, by: -1) }
        .accessibilityAction(named: Text(verbatim: L("Move later"))) { board.move(entry.workflowID, by: 1) }
    }
}

/// The last tile of the edit board.
private struct HomeBoardAddTile: View {
    @Environment(\.theme) private var theme
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            VStack(spacing: theme.space.s6) {
                Image(systemName: "plus")
                    .glyphSize(.body)
                Text(verbatim: L("Add widget"))
                    .textStyle(.body, weight: 600)
            }
            .foregroundStyle(theme.text.primary)
            .frame(maxWidth: .infinity, minHeight: theme.space.s64 + theme.space.s32)
            .contentShape(Rectangle())
            .background(
                RoundedRectangle(cornerRadius: theme.radius.large, style: .continuous)
                    .fill(hovering ? theme.surface.hover : Color.clear))
            .overlay(
                RoundedRectangle(cornerRadius: theme.radius.large, style: .continuous)
                    .strokeBorder(theme.border.strong, style: StrokeStyle(lineWidth: theme.stroke.default, dash: [5, 4])))
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
    }
}
