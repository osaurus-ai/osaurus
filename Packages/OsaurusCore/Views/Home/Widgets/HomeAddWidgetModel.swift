//
//  HomeAddWidgetModel.swift
//  osaurus
//
//  What the Add widget sheet lists, from plain values so it is testable:
//  one card per workflow (and per teammate's workflow kept here), which
//  source lists it, and the search and sort over them. Built for someone
//  with fifty or more workflows.
//

import Foundation

enum HomeAddWidgetSource: String, CaseIterable, Identifiable, Sendable {
    /// A designed widget, not on the board yet.
    case suggested
    case onBoard
    case all

    var id: String { rawValue }

    var title: String {
        switch self {
        case .suggested: return L("Suggested")
        case .onBoard: return L("On your board")
        case .all: return L("Your workflows")
        }
    }
}

enum HomeAddWidgetSort: String, CaseIterable, Identifiable, Sendable {
    case recentlyRun, name, runsOnItsOwn

    var id: String { rawValue }

    var title: String {
        switch self {
        case .recentlyRun: return L("Recently run")
        case .name: return L("Name")
        case .runsOnItsOwn: return L("Runs on its own")
        }
    }
}

extension WidgetKind {
    var title: String {
        switch self {
        case .number: return L("Number")
        case .list: return L("List")
        case .table: return L("Table")
        case .chart: return L("Chart")
        case .text: return L("Text")
        case .form: return L("Form")
        case .basic: return L("Basic")
        }
    }
}

struct HomeAddWidgetItem: Equatable, Identifiable, Sendable {
    let id: UUID
    let name: String
    /// The widget's own title, else the workflow's name.
    let title: String
    let kind: WidgetKind
    let size: WorkflowWidget.Size
    /// Already localized: "Ran today, 8:00 AM", "Run by hand".
    let line: String
    let lastRunAt: Date?
    let runsOnItsOwn: Bool
    let isOnBoard: Bool
    let isHosted: Bool

    var hasDesignedWidget: Bool { kind != .basic }
}

enum HomeAddWidgetModel {
    static func items(
        workflows: [InstalledWorkflow],
        hostedLinks: [HostedWorkflowLink] = [],
        onBoard: Set<UUID>,
        lastRunAt: [UUID: Date] = [:],
        automations: [UUID: [WorkflowsSidebarModel.AutomationFacts]] = [:],
        isDrawable: (WorkflowWidget) -> Bool = { $0.isDrawable && WidgetValidator.shapeIssues($0).isEmpty },
        now: Date = Date(),
        style: AutomationSentence.Style = .current
    ) -> [HomeAddWidgetItem] {
        var items = workflows.map { workflow in
            let widget = workflow.definition.widget.flatMap { isDrawable($0) ? $0 : nil }
            let title = widget?.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let on = (automations[workflow.id] ?? []).map(\.event).filter(\.isEnabled)
            return HomeAddWidgetItem(
                id: workflow.id, name: workflow.name, title: title.isEmpty ? workflow.name : title,
                kind: widget?.kind ?? .basic, size: widget?.initialSize ?? .small,
                line: line(
                    needsSetup: workflow.needsSetup, lastRunAt: lastRunAt[workflow.id], automation: on.first,
                    now: now, style: style),
                lastRunAt: lastRunAt[workflow.id], runsOnItsOwn: !on.isEmpty, isOnBoard: onBoard.contains(workflow.id),
                isHosted: false)
        }
        items += hostedLinks.map { link in
            HomeAddWidgetItem(
                id: link.id, name: link.name, title: link.name, kind: .basic, size: .small,
                line: L("Runs on \(link.hostLabel)"), lastRunAt: nil, runsOnItsOwn: false,
                isOnBoard: onBoard.contains(link.id), isHosted: true)
        }
        return items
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

    static func listed(_ items: [HomeAddWidgetItem], in source: HomeAddWidgetSource) -> [HomeAddWidgetItem] {
        switch source {
        case .suggested: return items.filter { $0.hasDesignedWidget && !$0.isOnBoard }
        case .onBoard: return items.filter(\.isOnBoard)
        case .all: return items
        }
    }

    /// Every word of `query` appears in the workflow's or the widget's name.
    static func matches(_ item: HomeAddWidgetItem, query: String) -> Bool {
        let words = query.split(whereSeparator: \.isWhitespace)
        guard !words.isEmpty else { return true }
        let text = item.title == item.name ? item.name : "\(item.name) \(item.title)"
        return words.allSatisfy { text.range(of: $0, options: [.caseInsensitive, .diacriticInsensitive]) != nil }
    }

    static func counts(_ items: [HomeAddWidgetItem], query: String) -> [HomeAddWidgetSource: Int] {
        let found = items.filter { matches($0, query: query) }
        return Dictionary(uniqueKeysWithValues: HomeAddWidgetSource.allCases.map { ($0, listed(found, in: $0).count) })
    }

    static func shown(
        _ items: [HomeAddWidgetItem], source: HomeAddWidgetSource, query: String, sort: HomeAddWidgetSort
    ) -> [HomeAddWidgetItem] {
        let found = listed(items, in: source).filter { matches($0, query: query) }
        switch sort {
        case .name: return found.sorted(by: nameOrder)
        case .recentlyRun: return found.sorted(by: recentFirst)
        case .runsOnItsOwn:
            return found.sorted { lhs, rhs in
                lhs.runsOnItsOwn != rhs.runsOnItsOwn ? lhs.runsOnItsOwn : recentFirst(lhs, rhs)
            }
        }
    }

    /// Where the sheet opens: Suggested while it has something.
    static func initialSource(_ items: [HomeAddWidgetItem]) -> HomeAddWidgetSource {
        listed(items, in: .suggested).isEmpty ? .all : .suggested
    }

    static func nameOrder(_ lhs: HomeAddWidgetItem, _ rhs: HomeAddWidgetItem) -> Bool {
        let order = lhs.title.localizedStandardCompare(rhs.title)
        return order == .orderedSame ? lhs.id.uuidString < rhs.id.uuidString : order == .orderedAscending
    }

    /// Newest run first; what never ran goes last, by name.
    static func recentFirst(_ lhs: HomeAddWidgetItem, _ rhs: HomeAddWidgetItem) -> Bool {
        switch (lhs.lastRunAt, rhs.lastRunAt) {
        case let (l?, r?) where l != r: return l > r
        case (_?, nil): return true
        case (nil, _?): return false
        default: return nameOrder(lhs, rhs)
        }
    }
}
