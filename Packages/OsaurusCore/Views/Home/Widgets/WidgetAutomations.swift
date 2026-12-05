//
//  WidgetAutomations.swift
//  osaurus
//
//  Automations bound to one placed widget (`WorkflowEventAction.widgetInstanceID`):
//  a widget's own schedule, which runs its workflow with that widget's
//  inputs and updates only it. They go when their widget goes, and come
//  back with it on Undo. Whether a widget still exists is the only thing
//  asked, so a widget removed any way (by hand, with its Space, with its
//  workflow) is handled the same.
//

import Foundation

@MainActor
enum WidgetAutomations {
    /// Automations bound to any of `ids`.
    static func bound(to ids: Set<UUID>, in events: [OsaurusEvent] = EventManager.shared.events) -> [OsaurusEvent] {
        guard !ids.isEmpty else { return [] }
        return events.filter { $0.action.workflow?.widgetInstanceID.map(ids.contains) ?? false }
    }

    /// Deletes the automations bound to `ids` and returns them, for Undo.
    @discardableResult
    static func deleteBound(to ids: Set<UUID>) -> [OsaurusEvent] {
        let removed = bound(to: ids)
        for event in removed { _ = EventManager.shared.delete(id: event.id) }
        return removed
    }

    /// Puts automations `deleteBound` removed back, with their ids.
    static func restore(_ events: [OsaurusEvent]) {
        for event in events where EventManager.shared.event(for: event.id) == nil {
            _ = EventManager.shared.create(event)
        }
    }

    /// The inputs `event`'s widget supplies on every run, which its trigger
    /// is not asked for. Empty for a workflow automation or a gone widget.
    static func suppliedInputs(_ event: OsaurusEvent, store: SpaceBoardStore = .shared) -> [String: JSONValue] {
        guard let id = event.action.workflow?.widgetInstanceID, let found = store.entry(id: id) else { return [:] }
        return store.scope(of: found.entry)
    }

    /// What a widget is told about: its workflow's automations and its own,
    /// never another copy's.
    static func shown(_ events: [OsaurusEvent], forWidget id: UUID?) -> [OsaurusEvent] {
        events.filter { event in
            guard let bound = event.action.workflow?.widgetInstanceID else { return true }
            return bound == id
        }
    }

    /// "Stock Quote (NVDA) on Home", "Stock Quote (TSLA) in Work"; nil when
    /// the widget is gone.
    static func widgetName(_ id: UUID, store: SpaceBoardStore = .shared) -> String? {
        guard let found = store.entry(id: id),
            let workflow = InstalledWorkflowStore.shared.workflow(id: found.entry.workflowID)
        else { return nil }
        let name = HomeBoardEditWords.name(found.entry, workflow: workflow)
        switch found.board {
        case .home: return L("\(name) on Home")
        case .space: return L("\(name) in \(store.name(of: found.board))")
        }
    }

    /// A new schedule that refreshes one widget: the workflow's automation
    /// defaults, named for the widget, bound to it, running as `runAs`.
    /// Inputs the widget holds are not asked of the trigger, so it starts
    /// on when they cover what the workflow requires.
    static func schedule(
        for entry: HomeBoardEntry, workflow: InstalledWorkflow, source: EventSource, scope: [String: JSONValue],
        runAs: UUID?, now: Date = Date()
    ) -> OsaurusEvent {
        let schema = workflow.definition.inputSchema
        let mapping = AutomationDefaults.inputMapping(schema: schema, kind: source.kind).filter { scope[$0.key] == nil }
        let missing = AutomationDefaults.missingInputs(schema: schema, mapping: mapping).filter { scope[$0.key] == nil }
        let label = WidgetParameters.label(scope, inputSchema: schema)
        return OsaurusEvent(
            name: AutomationDefaults.name(
                workflowName: label.map { L("\(workflow.name) (\($0))") } ?? workflow.name, kind: source.kind),
            isEnabled: missing.isEmpty,
            source: source,
            action: .workflow(
                WorkflowEventAction(
                    workflowID: workflow.id, inputMapping: mapping, runAsAgentId: runAs, widgetInstanceID: entry.id)),
            createdAt: now, updatedAt: now)
    }
}
