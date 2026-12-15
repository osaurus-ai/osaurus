//
//  WidgetRunTests.swift
//  osaurusTests
//
//  Running from a widget: the run form showing only the widget's fields,
//  the inline ask field's rule, the progress bar's share, and the key that
//  cross-fades a new result in.
//

import Foundation
import Testing

@testable import OsaurusCore

@MainActor
struct WidgetRunTests {
    private let schema: JSONValue = .object([
        "type": .string("object"),
        "properties": .object([
            "topic": .object(["type": .string("string"), "title": .string("Topic"), "maxLength": .number(500)]),
            "depth": .object(["type": .string("integer"), "title": .string("Depth")]),
            "when": .object(["type": .string("string"), "format": .string("date")]),
        ]),
        "required": .array([.string("topic"), .string("depth")]),
        "x-order": .array([.string("topic"), .string("depth"), .string("when")]),
    ])

    private func workflow() -> InstalledWorkflow {
        InstalledWorkflow(
            template: Template(id: UUID(), name: "Research", payload: .workflow(WorkflowDefinition(inputSchema: schema))),
            bindings: InstallBindings())
    }

    private func field(_ name: String) -> WidgetRunField? {
        WidgetRunField.make(.string(name), inputSchema: schema)
    }

    @Test func aFieldSubsetShowsOnlyThoseFields_andAHiddenProblemComesIntoView() {
        let form = WorkflowRunForm(
            workflow: workflow(), prefill: ["topic": .string("Heat pumps")], only: ["topic"],
            labels: ["topic": "What to look into"])
        #expect(form.shownFields.map(\.key) == ["topic"])
        #expect(form.shownFields.first?.label == "What to look into")
        #expect(form.fields.count == 3, "the other fields still go into the run")

        form.issues = ["depth": "Required"]
        #expect(form.shownFields.map(\.key) == ["topic", "depth"])
    }

    @Test func everyFieldShowsWithoutASubset() {
        let form = WorkflowRunForm(workflow: workflow(), prefill: [:])
        #expect(form.shownFields.map(\.key) == ["topic", "depth", "when"])
    }

    @Test func oneShortTextFieldDrawsAsAnAskField() throws {
        let topic = try #require(field("topic"))
        #expect(WidgetAskField.field([topic], inputSchema: schema)?.name == "topic")
        #expect(WidgetAskField.field([topic, try #require(field("when"))], inputSchema: schema) == nil, "two fields")
        #expect(WidgetAskField.field([try #require(field("depth"))], inputSchema: schema) == nil, "a number")
        #expect(WidgetAskField.field([try #require(field("when"))], inputSchema: schema) == nil, "a date")
        #expect(WidgetAskField.field([], inputSchema: schema) == nil)
    }

    @Test func theBarFillsWithFinishedSteps() {
        func summary(_ nodes: [NodeRunStatus]) -> WorkflowLiveRuns.Summary {
            var run = WorkflowRun(
                workflowID: UUID(), workflowName: "Brief", templateID: UUID(), templateVersion: 1,
                caller: WorkflowCaller(kind: .user), input: .object([:]), nodeIDs: nodes.indices.map { "n\($0)" })
            for (index, status) in nodes.enumerated() { run.nodes[index].status = status }
            run.status = .running
            return WorkflowLiveRuns.Summary(run)
        }
        #expect(WidgetFrame.fraction(summary([.running, .pending, .pending, .pending])) == 0)
        #expect(WidgetFrame.fraction(summary([.done, .done, .running, .pending])) == 0.5)
        #expect(WidgetFrame.fraction(summary([])) == nil, "no steps yet: an indefinite bar")
    }

    @Test func aNewResultChangesTheKey_advancingStepsDoNot() {
        func run(_ status: WorkflowRunStatus, nodes: [NodeRunStatus] = [.done]) -> WorkflowRun {
            var run = WorkflowRun(
                workflowID: UUID(), workflowName: "Brief", templateID: UUID(), templateVersion: 1,
                caller: WorkflowCaller(kind: .user), input: .object([:]), nodeIDs: nodes.indices.map { "n\($0)" })
            for (index, status) in nodes.enumerated() { run.nodes[index].status = status }
            run.status = status
            return run
        }
        let old = run(.completed)
        let early = WorkflowLiveRuns.Summary(run(.running, nodes: [.running, .pending]))
        let later = WorkflowLiveRuns.Summary(run(.running, nodes: [.done, .running]))
        #expect(
            WidgetFrame.contentKey(.running(early, shown: old)) == WidgetFrame.contentKey(.running(later, shown: old)))
        let fresh = run(.completed)
        #expect(WidgetFrame.contentKey(.running(later, shown: old)) != WidgetFrame.contentKey(.upToDate(fresh)))
        #expect(WidgetFrame.contentKey(.upToDate(old)) != WidgetFrame.contentKey(.upToDate(fresh)))
    }
}
