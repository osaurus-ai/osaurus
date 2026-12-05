//
//  WidgetAutomationsTests.swift
//  osaurusTests
//
//  A widget's own schedule: made from the workflow's defaults with the
//  widget's inputs left out of the trigger, bound to that one widget, and
//  shown on it and no other copy.
//

import Foundation
import Testing

@testable import OsaurusCore

@MainActor
struct WidgetAutomationsTests {
    private let schema: JSONValue = .object([
        "type": .string("object"),
        "properties": .object([
            "symbol": .object(["type": .string("string"), "title": .string("Symbol")])
        ]),
        "required": .array([.string("symbol")]),
    ])

    private func workflow() -> InstalledWorkflow {
        InstalledWorkflow(
            template: Template(id: UUID(), name: "Stock Quote", payload: .workflow(WorkflowDefinition(inputSchema: schema))),
            bindings: InstallBindings())
    }

    private func event(widget: UUID?, workflowID: UUID = UUID()) -> OsaurusEvent {
        OsaurusEvent(
            name: "E", source: .schedule(ScheduleSourceConfig(frequency: .daily(hour: 9, minute: 0))),
            action: .workflow(WorkflowEventAction(workflowID: workflowID, widgetInstanceID: widget)))
    }

    @Test func aWidgetsScheduleTakesItsInputsFromTheWidget() {
        let workflow = workflow()
        let entry = HomeBoardEntry(workflowID: workflow.id, widgetID: "quote", size: .half)
        let source = EventSource.schedule(ScheduleSourceConfig(frequency: .daily(hour: 9, minute: 0)))
        let runAs = UUID()
        let made = WidgetAutomations.schedule(
            for: entry, workflow: workflow, source: source, scope: ["symbol": .string("NVDA")], runAs: runAs)
        let action = made.action.workflow
        #expect(action?.widgetInstanceID == entry.id)
        #expect(action?.workflowID == workflow.id)
        #expect(action?.runAsAgentId == runAs)
        #expect(action?.inputMapping["symbol"] == nil, "the widget supplies it")
        #expect(made.isEnabled, "the required input is covered by the widget")
        #expect(made.name.contains("NVDA"), "named for the copy it refreshes")

        let unscoped = WidgetAutomations.schedule(for: entry, workflow: workflow, source: source, scope: [:], runAs: nil)
        #expect(!unscoped.isEnabled, "nothing fills the required input yet")
    }

    @Test func aWidgetSeesItsWorkflowsAutomationsAndOnlyItsOwnBoundOnes() {
        let mine = UUID(), other = UUID()
        let shared = event(widget: nil), own = event(widget: mine), others = event(widget: other)
        let all = [shared, own, others]
        #expect(WidgetAutomations.shown(all, forWidget: mine).map(\.id) == [shared.id, own.id])
        #expect(WidgetAutomations.shown(all, forWidget: nil).map(\.id) == [shared.id])
        #expect(WidgetAutomations.bound(to: [mine, other], in: all).map(\.id) == [own.id, others.id])
        #expect(WidgetAutomations.bound(to: [], in: all).isEmpty)
    }
}
