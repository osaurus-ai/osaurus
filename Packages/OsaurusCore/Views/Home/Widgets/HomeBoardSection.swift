//
//  HomeBoardSection.swift
//  osaurus
//
//  Home ▸ Your board: the person's workflows as widgets, two columns, in
//  their order. A wide widget takes a row of its own. Three rows show
//  until Show all; a narrow lane shows one column.
//

import SwiftUI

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
}

struct HomeBoardSection: View {
    @Environment(\.theme) private var theme
    let windowState: ChatWindowState
    @ObservedObject private var board = HomeBoardStore.shared
    @ObservedObject private var installed = InstalledWorkflowStore.shared

    @State private var width: CGFloat = 0
    @State private var expanded = false

    /// The entries whose workflow is installed, with it.
    private var shown: [(entry: HomeBoardEntry, workflow: InstalledWorkflow)] {
        board.entries.compactMap { entry in installed.workflow(id: entry.workflowID).map { (entry, $0) } }
    }

    var body: some View {
        let shown = shown
        let workflows = Dictionary(shown.map { ($0.entry.workflowID, $0.workflow) }, uniquingKeysWith: { first, _ in first })
        let columns = HomeBoardLayout.columns(width: width)
        let rows = HomeBoardLayout.rows(shown.map(\.entry), columns: columns)
        let visible = expanded ? rows : Array(rows.prefix(HomeBoardLayout.visibleRows))
        VStack(alignment: .leading, spacing: theme.space.s8) {
            HomeSectionHeader(title: L("Your board"))
            if shown.isEmpty {
                Text(verbatim: L("Nothing on your board yet."))
                    .textStyle(.body)
                    .foregroundStyle(theme.text.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, theme.space.s16)
                    .padding(.vertical, theme.space.s12)
                    .settingsChrome(.card)
            } else {
                VStack(alignment: .leading, spacing: theme.space.s16) {
                    ForEach(visible, id: \.first?.workflowID) { row in
                        HStack(alignment: .top, spacing: theme.space.s16) {
                            ForEach(row) { entry in
                                if let workflow = workflows[entry.workflowID] {
                                    WidgetFrame(workflow: workflow, size: columns > 1 ? entry.size : .wide, windowState: windowState)
                                }
                            }
                            if columns > 1, row.count == 1, row.first?.size == .small {
                                Color.clear.frame(maxWidth: .infinity, maxHeight: 1)
                            }
                        }
                        .fixedSize(horizontal: false, vertical: true)
                    }
                }
                if rows.count > visible.count {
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
    }
}
