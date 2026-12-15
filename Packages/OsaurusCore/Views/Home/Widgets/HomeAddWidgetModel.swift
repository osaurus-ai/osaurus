//
//  HomeAddWidgetModel.swift
//  osaurus
//
//  What the Add widget gallery lists, from plain values so it is testable:
//  every workflow with its widgets (a workflow with none offers its Last
//  result), the search over them, newest run first. Built for someone with
//  fifty or more workflows.
//

import Foundation

extension WidgetKind {
    var title: String {
        switch self {
        case .stat: return L("Stat")
        case .list: return L("List")
        case .table: return L("Table")
        case .chart: return L("Chart")
        case .digest: return L("Digest")
        case .agenda: return L("Agenda")
        case .progress: return L("Progress")
        case .media: return L("Media")
        case .capture: return L("Capture")
        case .quickAction: return L("Quick action")
        case .lastResult: return L("Last result")
        }
    }
}

/// One card in the sheet: a workflow's widget, or its Last result.
struct HomeAddWidgetItem: Equatable, Identifiable, Sendable {
    let workflowID: UUID
    let widgetID: String
    let title: String
    let summary: String?
    let kind: WidgetKind
    let size: WorkflowWidget.Size
    let isOnBoard: Bool

    var id: String { "\(workflowID.uuidString)/\(widgetID)" }
    var isLastResult: Bool { widgetID == HomeBoardEntry.lastResultID }
}

/// One workflow in the sheet, with its cards.
struct HomeAddWidgetGroup: Equatable, Identifiable, Sendable {
    let workflowID: UUID
    let name: String
    /// Already localized: "Ran today, 8:00 AM", "Run by hand".
    let line: String
    let lastRunAt: Date?
    /// It has widgets of its own, so Design a widget is not offered.
    let hasWidgets: Bool
    let items: [HomeAddWidgetItem]

    var id: UUID { workflowID }
    var onBoardCount: Int { items.filter(\.isOnBoard).count }
}

enum HomeAddWidgetModel {
    static func groups(
        workflows: [InstalledWorkflow],
        onBoard: Set<String>,
        lastRunAt: [UUID: Date] = [:],
        automations: [UUID: [WorkflowsSidebarModel.AutomationFacts]] = [:],
        isDrawable: (WorkflowWidget) -> Bool = { $0.isDrawable && WidgetValidator.shapeIssues($0).isEmpty },
        now: Date = Date(),
        style: AutomationSentence.Style = .current
    ) -> [HomeAddWidgetGroup] {
        let groups = workflows.map { workflow in
            let widgets = workflow.definition.widgets.filter(isDrawable)
            var items = widgets.map { widget in
                let title = widget.title.trimmingCharacters(in: .whitespacesAndNewlines)
                return HomeAddWidgetItem(
                    workflowID: workflow.id, widgetID: widget.id, title: title.isEmpty ? workflow.name : title,
                    summary: widget.summary, kind: widget.kind, size: widget.size,
                    isOnBoard: onBoard.contains("\(workflow.id.uuidString)/\(widget.id)"))
            }
            if items.isEmpty {
                items.append(
                    HomeAddWidgetItem(
                        workflowID: workflow.id, widgetID: HomeBoardEntry.lastResultID, title: L("Last result"),
                        summary: nil, kind: .lastResult, size: .half,
                        isOnBoard: onBoard.contains("\(workflow.id.uuidString)/\(HomeBoardEntry.lastResultID)")))
            }
            let on = (automations[workflow.id] ?? []).map(\.event)
                .filter { $0.isEnabled && $0.action.workflow?.widgetInstanceID == nil }
            return HomeAddWidgetGroup(
                workflowID: workflow.id, name: workflow.name,
                line: line(
                    needsSetup: workflow.needsSetup, lastRunAt: lastRunAt[workflow.id], automation: on.first,
                    now: now, style: style),
                lastRunAt: lastRunAt[workflow.id], hasWidgets: !widgets.isEmpty, items: items)
        }
        return groups.sorted(by: recentFirst)
    }

    /// "Ran today, 8:00 AM"; before a first run, how it starts.
    static func line(
        needsSetup: Bool, lastRunAt: Date?, automation: OsaurusEvent?, now: Date = Date(),
        style: AutomationSentence.Style = .current
    ) -> String {
        if needsSetup { return L("Needs setup") }
        if let lastRunAt { return HomeWidgetWords.ran(lastRunAt, now: now, style: style) }
        if let automation {
            return AutomationSentence.capitalizedFirst(AutomationSentence.short(automation, style: style), locale: style.locale)
        }
        return L("Run by hand")
    }

    /// The workflows the search finds, by their name or any of their
    /// widgets' titles and summaries. A found workflow shows all its widgets.
    static func shown(_ groups: [HomeAddWidgetGroup], query: String) -> [HomeAddWidgetGroup] {
        groups.filter { group in
            let text = ([group.name] + group.items.flatMap { [$0.title, $0.summary ?? ""] }).joined(separator: " ")
            return matches(query, in: text)
        }
    }

    /// "1 widget · Ran today, 8:00 AM" / "No widget · Run by hand".
    static func rowLine(_ group: HomeAddWidgetGroup) -> String {
        let widgets =
            !group.hasWidgets
            ? L("No widget") : group.items.count == 1 ? L("1 widget") : L("\(group.items.count) widgets")
        return L("\(widgets) · \(group.line)")
    }

    /// A workflow's only widget, named like the workflow, goes without its
    /// title: the workflow's name is right above it.
    static func showsTitle(_ item: HomeAddWidgetItem, in group: HomeAddWidgetGroup) -> Bool {
        guard group.items.count == 1, !item.isLastResult else { return true }
        return item.title.compare(group.name, options: [.caseInsensitive, .diacriticInsensitive]) != .orderedSame
    }

    /// What a widget's preview is drawn from.
    enum PreviewSource: Equatable {
        /// The latest finished run, which the widget can draw.
        case latestRun
        /// Its made-up sample: it has not run yet, or its last run is from
        /// before its output changed.
        case sample
        /// A button or field that reads no result.
        case noResultNeeded
        case none

        static func make(hasRun: Bool, hasSample: Bool, drawsWithoutResult: Bool) -> PreviewSource {
            if hasRun { return .latestRun }
            if hasSample { return .sample }
            return drawsWithoutResult ? .noResultNeeded : .none
        }

        var caption: String {
            switch self {
            case .latestRun: return L("From its latest run")
            case .sample: return L("Made-up data until its next run")
            case .noResultNeeded: return L("Ready to use")
            case .none: return L("Fills in after its first run")
            }
        }
    }

    /// Which workflow the gallery opens on: the first with something not yet
    /// on the board, else the first.
    static func firstSelection(_ groups: [HomeAddWidgetGroup]) -> UUID? {
        (groups.first { $0.onBoardCount < $0.items.count } ?? groups.first)?.workflowID
    }

    /// Every word of `query` appears in `text`.
    static func matches(_ query: String, in text: String) -> Bool {
        let words = query.split(whereSeparator: \.isWhitespace)
        return words.allSatisfy { text.range(of: $0, options: [.caseInsensitive, .diacriticInsensitive]) != nil }
    }

    /// Newest run first; what never ran goes last, by name.
    static func recentFirst(_ lhs: HomeAddWidgetGroup, _ rhs: HomeAddWidgetGroup) -> Bool {
        switch (lhs.lastRunAt, rhs.lastRunAt) {
        case let (l?, r?) where l != r: return l > r
        case (_?, nil): return true
        case (nil, _?): return false
        default:
            let order = lhs.name.localizedStandardCompare(rhs.name)
            return order == .orderedSame ? lhs.workflowID.uuidString < rhs.workflowID.uuidString : order == .orderedAscending
        }
    }
}
