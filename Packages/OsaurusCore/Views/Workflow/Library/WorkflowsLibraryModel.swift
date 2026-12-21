//
//  WorkflowsLibraryModel.swift
//  osaurus
//
//  What a library page shows, from plain values so it is testable: which
//  workflows belong to the page (everything, a smart group, or one
//  collection), the filter chips that would match something, search,
//  sort, and multi-select. Installed workflows and teammates' hosted
//  links are both items; a hosted one runs on its owner's Mac.
//

import Foundation

/// A library page: everything, one of the computed smart groups, or a
/// collection the person made.
enum WorkflowLibraryScope: Hashable, Sendable {
    case all
    case runsOnItsOwn
    case needsAttention
    case sharedByMe
    case fromStore
    case collection(UUID)

    /// The smart groups, in sidebar order.
    static let smartGroups: [WorkflowLibraryScope] = [.all, .runsOnItsOwn, .needsAttention, .sharedByMe, .fromStore]

    /// The deep-link word (`workflows.library.<token>`); collections link
    /// by id instead.
    var token: String? {
        switch self {
        case .all: return "all"
        case .runsOnItsOwn: return "automated"
        case .needsAttention: return "attention"
        case .sharedByMe: return "shared"
        case .fromStore: return "store"
        case .collection: return nil
        }
    }

    init?(token: String) {
        guard let scope = Self.smartGroups.first(where: { $0.token == token }) else { return nil }
        self = scope
    }

    /// The Settings search `subTab` that lands here.
    var subTab: String {
        if case .collection(let id) = self { return "workflows.collection.\(id.uuidString)" }
        return "workflows.library.\(token ?? "all")"
    }

    var collectionID: UUID? {
        if case .collection(let id) = self { return id }
        return nil
    }

    /// A smart group's title; a collection's is its name.
    var title: String {
        switch self {
        case .all: return L("All Workflows")
        case .runsOnItsOwn: return L("Runs on Its Own")
        case .needsAttention: return L("Needs Attention")
        case .sharedByMe: return L("Shared by Me")
        case .fromStore: return L("From the Store")
        case .collection: return L("Collection")
        }
    }

    var subtitle: String {
        switch self {
        case .all: return L("Every workflow on this Mac.")
        case .runsOnItsOwn: return L("Workflows with an automation: a schedule, a folder, or an event.")
        case .needsAttention: return L("Automations that failed, or can't run until something is set up.")
        case .sharedByMe: return L("Workflows you've published to the Osaurus Store.")
        case .fromStore: return L("Added from the Osaurus Store.")
        case .collection:
            return L("New workflows started here are filed here. Being in a collection never changes who can start a workflow.")
        }
    }

    var icon: String {
        switch self {
        case .all: return "square.grid.2x2"
        case .runsOnItsOwn: return "repeat"
        case .needsAttention: return "exclamationmark.triangle"
        case .sharedByMe: return "globe"
        case .fromStore: return "storefront"
        case .collection: return WorkflowCollection.defaultGlyph
        }
    }
}

/// A chip under a library page's search. Several narrow together.
enum WorkflowLibraryFilter: Hashable, Sendable {
    case runsOnItsOwn, needsAttention, neverRun, agentsCanStart, madeByYou, fromStore, starters
    case tag(String)

    static let fixed: [WorkflowLibraryFilter] = [
        .runsOnItsOwn, .needsAttention, .neverRun, .agentsCanStart, .madeByYou, .fromStore, .starters,
    ]

    var title: String {
        switch self {
        case .runsOnItsOwn: return L("Runs on its own")
        case .needsAttention: return L("Needs attention")
        case .neverRun: return L("Never run")
        case .agentsCanStart: return L("Agents can start")
        case .madeByYou: return L("Made by you")
        case .fromStore: return L("From the Store")
        case .starters: return L("Starters")
        case .tag(let tag): return "#\(tag)"
        }
    }

    var icon: String? {
        self == .agentsCanStart ? "person.crop.circle.badge.checkmark" : nil
    }
}

/// One workflow on a library page.
struct WorkflowLibraryItem: Equatable, Identifiable, Sendable {
    typealias Kind = WorkflowsSidebarModel.RowKind

    let kind: Kind
    let name: String
    let summary: String
    let face: WorkflowFace
    let status: WorkflowsSidebarModel.Status
    /// "Last run today", "Every weekday at 8:00 AM", "Needs attention".
    let statusLine: String
    let lastRunAt: Date?
    let addedAt: Date
    let collectionID: UUID?
    let origin: WorkflowOrigin
    let tags: [String]
    /// At least one of its automations is on.
    let isAutomated: Bool
    /// The Orchestrator or an agent can start it.
    let agentsCanStart: Bool
    let isPublished: Bool
    let isPinned: Bool
    /// The words of its automations, for search.
    var automationWords = ""

    var id: Kind { kind }
    var workflowID: UUID? { if case .installed(let id) = kind { return id } else { return nil } }
    var isHosted: Bool { if case .hosted = kind { return true } else { return false } }
    var needsSetup: Bool { status == .needsSetup }

    /// An automation failed or can't start, or one that's on can't run
    /// until setup is finished.
    var needsAttention: Bool {
        status == .problem || (status == .needsSetup && isAutomated)
    }

    var sortKey: String {
        switch kind {
        case .installed(let id): return "0" + id.uuidString
        case .hosted(let id): return "1" + id.uuidString
        }
    }

    /// A drag's payload word for this item.
    var dragToken: String {
        switch kind {
        case .installed(let id): return "i:\(id.uuidString)"
        case .hosted(let id): return "h:\(id.uuidString)"
        }
    }

    func matches(_ filter: WorkflowLibraryFilter) -> Bool {
        switch filter {
        case .runsOnItsOwn: return isAutomated
        case .needsAttention: return needsAttention
        case .neverRun: return lastRunAt == nil && !isHosted
        case .agentsCanStart: return agentsCanStart
        case .madeByYou: return origin == .mine
        case .fromStore: return origin == .store
        case .starters: return origin == .starter
        case .tag(let tag): return tags.contains { $0.caseInsensitiveCompare(tag) == .orderedSame }
        }
    }
}

enum WorkflowsLibraryModel {
    /// Every installed workflow and hosted link as a library item.
    /// `agentWorkflowIDs` are the workflows some agent may start.
    static func items(
        workflows: [InstalledWorkflow],
        hostedLinks: [HostedWorkflowLink] = [],
        automations: [UUID: [WorkflowsSidebarModel.AutomationFacts]] = [:],
        publishedTemplateIDs: Set<UUID> = [],
        lastRunAt: [UUID: Date] = [:],
        agentWorkflowIDs: Set<UUID> = [],
        origin: (InstalledWorkflow) -> WorkflowOrigin = { $0.origin ?? .mine },
        now: Date = Date(),
        style: AutomationSentence.Style = .current
    ) -> [WorkflowLibraryItem] {
        let installed = workflows.map { workflow -> WorkflowLibraryItem in
            let facts = automations[workflow.id] ?? []
            let status = WorkflowsSidebarModel.status(workflow, automations: facts)
            let on = facts.filter(\.event.isEnabled)
            return WorkflowLibraryItem(
                kind: .installed(workflow.id), name: workflow.name, summary: workflow.summary ?? "",
                face: workflow.face, status: status,
                statusLine: WorkflowsSidebarModel.subtitle(
                    status: status, automations: facts, lastRunAt: lastRunAt[workflow.id], now: now, style: style),
                lastRunAt: lastRunAt[workflow.id], addedAt: workflow.createdAt, collectionID: workflow.collectionID,
                origin: origin(workflow), tags: workflow.tags, isAutomated: !on.isEmpty,
                agentsCanStart: workflow.orchestratorVisible || agentWorkflowIDs.contains(workflow.id),
                isPublished: publishedTemplateIDs.contains(workflow.templateID), isPinned: workflow.isPinned,
                automationWords: on.map { AutomationSentence.short($0.event, style: style) }.joined(separator: " "))
        }
        let hosted = hostedLinks.map { link in
            WorkflowLibraryItem(
                kind: .hosted(link.id), name: link.name, summary: link.summary ?? "",
                face: WorkflowFace.derived(name: link.name, tags: [], summary: link.summary), status: .manual,
                statusLine: L("Runs on \(link.hostLabel)"), lastRunAt: nil, addedAt: link.addedAt,
                collectionID: link.collectionID, origin: .workspace, tags: [], isAutomated: false,
                agentsCanStart: link.orchestratorVisible || agentWorkflowIDs.contains(link.id), isPublished: false,
                isPinned: link.isPinned)
        }
        return installed + hosted
    }

    static func inScope(_ item: WorkflowLibraryItem, _ scope: WorkflowLibraryScope) -> Bool {
        switch scope {
        case .all: return true
        case .runsOnItsOwn: return item.isAutomated
        case .needsAttention: return item.needsAttention
        case .sharedByMe: return item.isPublished
        case .fromStore: return item.origin == .store
        case .collection(let id): return item.collectionID == id
        }
    }

    static func count(_ items: [WorkflowLibraryItem], in scope: WorkflowLibraryScope) -> Int {
        items.filter { inScope($0, scope) }.count
    }

    /// The chips worth showing for `items`: each fixed filter that matches
    /// at least one of them (or is on), then their tags by name.
    static func availableFilters(
        _ items: [WorkflowLibraryItem], active: Set<WorkflowLibraryFilter> = []
    ) -> [WorkflowLibraryFilter] {
        let fixed = WorkflowLibraryFilter.fixed.filter { filter in
            active.contains(filter) || items.contains { $0.matches(filter) }
        }
        var seen = Set<String>()
        let tags = items.flatMap(\.tags)
            .filter { seen.insert($0.lowercased()).inserted }
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
            .map(WorkflowLibraryFilter.tag)
        return fixed + tags
    }

    /// What the page lists: in scope, matching every chip and the search,
    /// in `sort` order. Search reads the name, summary, tags, collection,
    /// where it came from and what starts it.
    static func shown(
        _ items: [WorkflowLibraryItem],
        scope: WorkflowLibraryScope,
        query: String = "",
        filters: Set<WorkflowLibraryFilter> = [],
        sort: WorkflowsSidebarSort = .lastRun,
        manualOrder: [String] = [],
        collectionNames: [UUID: String] = [:]
    ) -> [WorkflowLibraryItem] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let prepared = SearchService.PreparedQuery(trimmed)
        let list = items.filter { item in
            guard inScope(item, scope), filters.allSatisfy(item.matches) else { return false }
            guard !trimmed.isEmpty else { return true }
            let text = [
                item.name, item.summary, item.tags.joined(separator: " "),
                item.collectionID.flatMap { collectionNames[$0] } ?? "", item.origin.label, item.automationWords,
            ].joined(separator: " ")
            return SearchService.matches(prepared, in: text)
        }
        return order(list, by: sort, manualOrder: manualOrder)
    }

    /// Newest first for the date orders, never-run last, ties by name. My
    /// Order follows `manualOrder`; anything not in it goes last, by name.
    static func order(
        _ items: [WorkflowLibraryItem], by sort: WorkflowsSidebarSort, manualOrder: [String] = []
    ) -> [WorkflowLibraryItem] {
        func byName(_ lhs: WorkflowLibraryItem, _ rhs: WorkflowLibraryItem) -> Bool {
            let order = lhs.name.localizedStandardCompare(rhs.name)
            return order == .orderedSame ? lhs.sortKey < rhs.sortKey : order == .orderedAscending
        }
        func newestFirst(_ date: @escaping (WorkflowLibraryItem) -> Date?) -> (WorkflowLibraryItem, WorkflowLibraryItem) -> Bool {
            { lhs, rhs in
                switch (date(lhs), date(rhs)) {
                case let (l?, r?) where l != r: return l > r
                case (_?, nil): return true
                case (nil, _?): return false
                default: return byName(lhs, rhs)
                }
            }
        }
        switch sort {
        case .name: return items.sorted(by: byName)
        case .lastRun: return items.sorted(by: newestFirst(\.lastRunAt))
        case .dateAdded: return items.sorted(by: newestFirst { $0.addedAt })
        case .manual:
            let position = Dictionary(manualOrder.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
            return items.sorted { lhs, rhs in
                switch (position[lhs.sortKey], position[rhs.sortKey]) {
                case let (l?, r?): return l < r
                case (_?, nil): return true
                case (nil, _?): return false
                default: return byName(lhs, rhs)
                }
            }
        }
    }

    /// My Order after dropping `moved` before `target` (at the end when
    /// nil), from the order on screen.
    static func reorder(_ shown: [WorkflowLibraryItem], moving moved: Set<String>, before target: String?) -> [String] {
        let keys = shown.map(\.sortKey)
        let moving = keys.filter { moved.contains($0) }
        var rest = keys.filter { !moved.contains($0) }
        let index = target.flatMap { t in rest.firstIndex(of: t) } ?? rest.endIndex
        rest.insert(contentsOf: moving, at: index)
        return rest
    }

    // MARK: Selection

    /// A click on `item` at `index` with ⌘ or ⇧ held, or while anything is
    /// selected (a plain click then toggles too). Returns the new
    /// selection and anchor; nil means the click opens the item.
    static func click(
        _ item: WorkflowLibraryItem.Kind, at index: Int, in shown: [WorkflowLibraryItem],
        selection: Set<WorkflowLibraryItem.Kind>, anchor: Int?, command: Bool, shift: Bool
    ) -> (selection: Set<WorkflowLibraryItem.Kind>, anchor: Int?)? {
        if shift, let anchor, shown.indices.contains(anchor) {
            let range = min(anchor, index)...max(anchor, index)
            return (selection.union(range.filter { shown.indices.contains($0) }.map { shown[$0].kind }), anchor)
        }
        guard command || shift || !selection.isEmpty else { return nil }
        var next = selection
        if next.contains(item) { next.remove(item) } else { next.insert(item) }
        return (next, index)
    }

    /// Parses a drag payload (`WorkflowLibraryItem.dragToken`s, one per
    /// line) back into item kinds.
    static func kinds(fromDragPayload payload: String) -> [WorkflowLibraryItem.Kind] {
        payload.split(whereSeparator: \.isNewline).compactMap { token in
            let parts = token.split(separator: ":", maxSplits: 1).map(String.init)
            guard parts.count == 2, let id = UUID(uuidString: parts[1]) else { return nil }
            switch parts[0] {
            case "i": return .installed(id)
            case "h": return .hosted(id)
            default: return nil
            }
        }
    }

    static func dragPayload(_ kinds: [WorkflowLibraryItem.Kind]) -> String {
        kinds.map { kind in
            switch kind {
            case .installed(let id): return "i:\(id.uuidString)"
            case .hosted(let id): return "h:\(id.uuidString)"
            }
        }.joined(separator: "\n")
    }
}
