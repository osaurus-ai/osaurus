//
//  WorkflowsSidebarModel.swift
//  osaurus
//
//  What the Workflows sidebar lists, from plain values so it is testable:
//  Drafts (recent, then older), Pinned, All Workflows (installed and
//  teammates' hosted links) and Workspaces, each workflow with its status
//  and the few words that say how it runs, each draft with where it
//  stands. The view draws it; `WorkflowsOverviewModel` feeds it.
//

import Foundation

/// How All Workflows is ordered. Pinned keeps the order things were pinned.
enum WorkflowsSidebarSort: String, CaseIterable, Sendable {
    case name, lastRun, dateAdded, manual

    var title: String {
        switch self {
        case .name: return L("Name")
        case .lastRun: return L("Last Run")
        case .dateAdded: return L("Date Added")
        case .manual: return L("My Order")
        }
    }

    var icon: String {
        switch self {
        case .name: return "textformat"
        case .lastRun: return "clock"
        case .dateAdded: return "calendar"
        case .manual: return "hand.draw"
        }
    }
}

struct WorkflowsSidebarModel: Equatable {
    /// How a workflow runs, worst first.
    enum Status: Equatable, Sendable {
        /// Can't run until Set Up is finished.
        case needsSetup
        /// An automation's latest run failed, or its target has a problem.
        case problem
        /// At least one automation is on and its latest run did not fail.
        case automated
        /// Nothing starts it but the person.
        case manual
        /// Paused by the person: nothing starts it on its own.
        case paused
    }

    enum RowKind: Equatable, Hashable, Sendable {
        case installed(UUID)
        /// A teammate's workflow that runs on their Mac.
        case hosted(UUID)
    }

    struct Row: Equatable, Identifiable, Sendable {
        let kind: RowKind
        let name: String
        /// Already localized.
        let subtitle: String
        let status: Status
        let isPinned: Bool
        let isPublished: Bool
        /// Kept or installed in the last `newMarkDuration`.
        var isNew = false
        /// Hosted links can't be automated or shared from here.
        var canAutomate: Bool { if case .installed = kind { return true } else { return false } }
        var id: RowKind { kind }

        /// Stable tie-break between two rows with the same name.
        var sortKey: String {
            switch kind {
            case .installed(let id): return "0" + id.uuidString
            case .hosted(let id): return "1" + id.uuidString
            }
        }

        var workflowID: UUID? {
            if case .installed(let id) = kind { return id }
            return nil
        }
    }

    struct DraftRow: Equatable, Identifiable, Sendable {
        let id: UUID
        let name: String
        var updatedAt = Date.distantPast
        /// Changes to a saved workflow rather than a new one.
        var isEditing = false
        var sessionID: UUID?
    }

    /// Where a draft stands, in the sidebar's words: its chat first (still
    /// writing, or asking you something), then its test, then what it is.
    enum DraftState: Equatable, Sendable {
        case building, needsYou, testing, couldNotFinish, editing, readyToKeep, readyToTry, draft

        static func derive(kind: DraftStatus.Kind, chat: SessionActivityMonitor.Status?, isEditing: Bool)
            -> DraftState
        {
            switch chat {
            case .waitingForInput?: return .needsYou
            case .working?: return .building
            case nil: break
            }
            switch kind {
            case .testing: return .testing
            case .needsSetup: return .needsYou
            case .testFailed: return .couldNotFinish
            default: break
            }
            if isEditing { return .editing }
            switch kind {
            case .tested: return .readyToKeep
            case .ready: return .readyToTry
            default: return .draft
            }
        }

        var label: String {
            switch self {
            case .building: return L("Building…")
            case .needsYou: return L("Needs you")
            case .testing: return L("Testing…")
            case .couldNotFinish: return L("Couldn't finish")
            case .editing: return L("Editing")
            case .readyToKeep: return L("Ready to keep")
            case .readyToTry: return L("Ready to try")
            case .draft: return L("Draft")
            }
        }
    }

    /// The newest drafts the sidebar lists; the rest fold into More Drafts.
    static let shownDraftCount = 3
    /// How long a workflow just kept or installed wears its New mark.
    static let newMarkDuration: TimeInterval = 10 * 60

    struct WorkspaceRow: Equatable, Identifiable, Sendable {
        let id: String
        let name: String
    }

    /// Facts about one workflow's automations the model can't derive from
    /// the workflow itself.
    struct AutomationFacts: Equatable, Sendable {
        var event: OsaurusEvent
        /// The latest run that settled (succeeded or failed); nil before one.
        var latestSettled: EventRunStatus?
        /// `EventInspection.targetProblem` found something.
        var hasTargetProblem = false
    }

    var pinned: [Row] = []
    var all: [Row] = []
    /// Newest first: the `shownDraftCount` newest, then the rest.
    var drafts: [DraftRow] = []
    var moreDrafts: [DraftRow] = []
    var workspaces: [WorkspaceRow] = []

    var isEmpty: Bool {
        pinned.isEmpty && all.isEmpty && drafts.isEmpty && moreDrafts.isEmpty && workspaces.isEmpty
    }

    /// `automations` maps a workflow id to its workflow-action automations,
    /// oldest first. A non-empty `query` matches names (and an installed
    /// workflow's tags) the way chat search does.
    static func make(
        workflows: [InstalledWorkflow],
        hostedLinks: [HostedWorkflowLink] = [],
        automations: [UUID: [AutomationFacts]] = [:],
        publishedTemplateIDs: Set<UUID> = [],
        drafts: [WorkflowDraft] = [],
        workspaces: [WorkspaceRow] = [],
        query: String = "",
        sort: WorkflowsSidebarSort = .name,
        lastRunAt: [UUID: Date] = [:],
        manualOrder: [String] = [],
        now: Date = Date(),
        style: AutomationSentence.Style = .current
    ) -> WorkflowsSidebarModel {
        let trimmed = query.trimmingCharacters(in: .whitespaces)
        func matches(_ text: String) -> Bool { trimmed.isEmpty || SearchService.matches(query: trimmed, in: text) }

        func row(_ workflow: InstalledWorkflow) -> Row {
            installedRow(
                workflow, automations: automations[workflow.id] ?? [],
                isPublished: publishedTemplateIDs.contains(workflow.templateID), lastRunAt: lastRunAt[workflow.id],
                now: now, style: style)
        }

        var model = WorkflowsSidebarModel()
        var pinned: [(row: Row, at: Date?)] = []
        var unpinned: [Row] = []
        var added: [String: Date] = [:]
        for workflow in workflows where matches(workflow.searchText) {
            let row = row(workflow)
            added[row.sortKey] = workflow.createdAt
            if workflow.isPinned { pinned.append((row, workflow.pinnedAt)) } else { unpinned.append(row) }
        }
        for link in hostedLinks where matches(link.name) {
            let row = Row(
                kind: .hosted(link.id), name: link.name, subtitle: link.hostLabel, status: .manual,
                isPinned: link.isPinned, isPublished: false)
            added[row.sortKey] = link.addedAt
            if link.isPinned { pinned.append((row, link.pinnedAt)) } else { unpinned.append(row) }
        }
        model.pinned = pinned.sorted { pinOrder($0.at, $0.row, $1.at, $1.row) }.map(\.row)
        model.all = order(unpinned, by: sort, added: added, lastRunAt: lastRunAt, manualOrder: manualOrder)
        let draftRows = drafts.sorted { $0.updatedAt > $1.updatedAt }.compactMap { draft -> DraftRow? in
            let name = draft.name.isEmpty ? L("Untitled Workflow") : draft.name
            guard matches(name) else { return nil }
            return DraftRow(
                id: draft.id, name: name, updatedAt: draft.updatedAt, isEditing: draft.templateID != nil,
                sessionID: draft.sessionID.flatMap(UUID.init(uuidString:)))
        }
        model.drafts = Array(draftRows.prefix(shownDraftCount))
        model.moreDrafts = Array(draftRows.dropFirst(shownDraftCount))
        model.workspaces = workspaces.filter { matches($0.name) }
        return model
    }

    /// Newest first for the date orders, with what never ran (or has no
    /// date) after, by name. My Order follows `manualOrder`; anything not
    /// in it yet goes last, by name.
    static func order(
        _ rows: [Row], by sort: WorkflowsSidebarSort, added: [String: Date] = [:], lastRunAt: [UUID: Date] = [:],
        manualOrder: [String] = []
    ) -> [Row] {
        func newestFirst(_ date: @escaping (Row) -> Date?) -> (Row, Row) -> Bool {
            { lhs, rhs in
                switch (date(lhs), date(rhs)) {
                case let (l?, r?) where l != r: return l > r
                case (_?, nil): return true
                case (nil, _?): return false
                default: return nameOrder(lhs, rhs)
                }
            }
        }
        switch sort {
        case .name:
            return rows.sorted(by: nameOrder)
        case .lastRun:
            return rows.sorted(by: newestFirst { $0.workflowID.flatMap { lastRunAt[$0] } })
        case .dateAdded:
            return rows.sorted(by: newestFirst { added[$0.sortKey] })
        case .manual:
            let position = Dictionary(manualOrder.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
            return rows.sorted { lhs, rhs in
                switch (position[lhs.sortKey], position[rhs.sortKey]) {
                case let (l?, r?): return l < r
                case (_?, nil): return true
                case (nil, _?): return false
                default: return nameOrder(lhs, rhs)
                }
            }
        }
    }

    /// By name; the same name keeps a stable order.
    static func nameOrder(_ lhs: Row, _ rhs: Row) -> Bool {
        let order = lhs.name.localizedStandardCompare(rhs.name)
        return order == .orderedSame ? lhs.sortKey < rhs.sortKey : order == .orderedAscending
    }

    /// Oldest pin first; a pin with no date first.
    static func pinOrder(_ lhsAt: Date?, _ lhs: Row, _ rhsAt: Date?, _ rhs: Row) -> Bool {
        switch (lhsAt, rhsAt) {
        case let (l?, r?) where l != r: return l < r
        case (nil, _?): return true
        case (_?, nil): return false
        default: return nameOrder(lhs, rhs)
        }
    }

    static func installedRow(
        _ workflow: InstalledWorkflow, automations: [AutomationFacts], isPublished: Bool, lastRunAt: Date? = nil,
        now: Date = Date(), style: AutomationSentence.Style = .current
    ) -> Row {
        let status = status(workflow, automations: automations)
        return Row(
            kind: .installed(workflow.id), name: workflow.name,
            subtitle: subtitle(status: status, automations: automations, lastRunAt: lastRunAt, now: now, style: style),
            status: status, isPinned: workflow.isPinned, isPublished: isPublished,
            isNew: now.timeIntervalSince(workflow.createdAt) < newMarkDuration)
    }

    /// The worst state among the workflow's automations that are on. One
    /// turned off by the person counts for nothing.
    static func status(_ workflow: InstalledWorkflow, automations: [AutomationFacts]) -> Status {
        if workflow.needsSetup { return .needsSetup }
        if workflow.isPaused { return .paused }
        let on = automations.filter(\.event.isEnabled)
        if on.contains(where: { $0.latestSettled == .failed || $0.hasTargetProblem }) { return .problem }
        return on.isEmpty ? .manual : .automated
    }

    /// A workflow only the person runs says when it last did: "Last run
    /// today", "Not run yet".
    static func subtitle(
        status: Status, automations: [AutomationFacts], lastRunAt: Date? = nil, now: Date = Date(),
        style: AutomationSentence.Style = .current
    ) -> String {
        if status == .problem { return L("Needs attention") }
        if status == .paused { return L("Paused") }
        let on = automations.filter(\.event.isEnabled)
        guard let first = on.first else {
            if status == .needsSetup { return L("Finish setup to run") }
            guard let lastRunAt else { return L("Not run yet") }
            return L("Last run \(WorkflowRunWords.day(lastRunAt, now: now, style: style))")
        }
        let words = AutomationSentence.short(first.event, style: style)
        let more = on.count - 1
        return more > 0 ? L("\(words) +\(more) more") : words
    }
}
