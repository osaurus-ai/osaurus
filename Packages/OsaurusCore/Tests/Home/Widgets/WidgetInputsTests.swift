//
//  WidgetInputsTests.swift
//  osaurusTests
//
//  A widget's own inputs: what `/form` holds, the values kept on this
//  Mac, the `form` shape, running a workflow that needs a topic from its
//  widget, and a chart over the last thirty runs.
//

import Foundation
import Testing

@testable import OsaurusCore

private func json(_ text: String) -> JSONValue {
    try! JSONDecoder().decode(JSONValue.self, from: Data(text.utf8))
}

private let researchSchema = json(
    """
    {"type": "object",
     "properties": {
       "topic": {"type": "string", "title": "Topic", "description": "What should Scout look into?"},
       "depth": {"type": "string", "title": "Depth", "enum": ["quick", "thorough"], "default": "quick"},
       "sources": {"type": "boolean", "title": "Include sources"}
     },
     "required": ["topic", "depth"]}
    """)

private func formWidget() throws -> WorkflowWidget {
    let o = try #require(
        json(#"{"fields": ["topic", "depth", "sources"], "button": "Research it", "show": "summary"}"#).objectValue)
    return try WidgetShape.expand("form", o, inputSchema: researchSchema)
}

struct WidgetInputsTests {
    // MARK: /form

    @Test func formHoldsWhatTheWidgetShows() throws {
        let widget = try formWidget()
        let start = WidgetForm.values(widget, typed: [:])
        #expect(start["topic"] == nil, "empty text is left out")
        #expect(start["depth"] == .string("quick"), "the schema's default")
        #expect(start["sources"] == .bool(false), "a toggle is off until turned on")

        let typed = WidgetForm.values(
            widget, typed: ["topic": .string("Standing desks"), "depth": .string("thorough"), "sources": .bool(true)])
        #expect(typed == ["topic": .string("Standing desks"), "depth": .string("thorough"), "sources": .bool(true)])

        let blank = WidgetForm.values(widget, typed: ["topic": .string("   "), "depth": .string("gone")])
        #expect(blank["topic"] == nil)
        #expect(blank["depth"] == .string("quick"), "an option the widget no longer has falls back to the first")
    }

    @Test func aChoiceWithNoDefaultShowsItsFirstOption() throws {
        let widget = try WorkflowWidget.decode(
            json(
                """
                {"version": 1, "catalog": "osaurus.widget/1", "sizes": ["small"], "roots": {"small": "root"},
                 "components": [
                   {"id": "root", "component": "Choice", "label": "Size", "name": "size",
                    "options": [{"label": "S", "value": "s"}, {"label": "L", "value": "l"}]}
                 ]}
                """))
        #expect(WidgetForm.values(widget, typed: [:]) == ["size": .string("s")])
    }

    // MARK: The form shape

    @Test func formShapeReadsTheInputSchema() throws {
        let widget = try formWidget()
        #expect(widget.kind == .form)
        #expect(WidgetValidator.shapeIssues(widget).isEmpty, "\(WidgetValidator.shapeIssues(widget))")
        let topic = try #require(widget.component("field_topic"))
        #expect(topic.component == "TextField")
        #expect(topic.string("label") == "Topic")
        #expect(topic.string("placeholder") == "What should Scout look into?")
        let depth = try #require(widget.component("field_depth"))
        #expect(depth.component == "Choice")
        #expect(depth["options"]?.arrayValue?.count == 2)
        #expect(widget.component("field_sources")?.component == "Toggle")
        #expect(widget.formDefaults == ["depth": .string("quick")])
        #expect(widget.component("run")?.string("label") == "Research it")
        #expect(widget.component("result")?.component == "Markdown")

        var definition = WorkflowDefinition(widget: widget)
        definition.inputSchema = researchSchema
        definition.outputSchema = json(#"{"type": "object", "properties": {"summary": {"type": "string"}}}"#)
        #expect(WidgetValidator.issues(widget, definition: definition).isEmpty)
    }

    @Test func formShapeRefusesAChoiceWithoutOptions() throws {
        let o = try #require(json(#"{"fields": [{"name": "topic", "kind": "choice"}], "button": "Go"}"#).objectValue)
        #expect(throws: WidgetShape.Failure.self) { try WidgetShape.expand("form", o, inputSchema: researchSchema) }
        let noButton = try #require(json(#"{"fields": ["topic"]}"#).objectValue)
        #expect(throws: WidgetShape.Failure.self) { try WidgetShape.expand("form", noButton, inputSchema: researchSchema) }
    }

    @Test func setWidgetFormExpandsAgainstTheDraftsInputs() throws {
        var definition = WorkflowDefinition()
        definition.inputSchema = researchSchema
        let op = try WorkflowDraftOp.parse(
            json(#"{"op": "set_widget", "shape": "form", "fields": ["depth"], "button": "Go"}"#))
        let result = try WorkflowDraftPatcher.apply([op], to: definition, widgetRequested: true)
        #expect(result.definition.widget?.component("field_depth")?.component == "Choice")
        #expect(throws: (any Error).self) { try WorkflowDraftPatcher.apply([op], to: definition) }
    }

    // MARK: Running from the widget

    /// A workflow that needs a topic runs from its widget by typing it:
    /// the run button passes `/form` as the inputs, and those fit the
    /// workflow's input form. With nothing typed, the topic is missing and
    /// the usual form opens instead.
    @Test @MainActor func typingATopicFillsTheRun() throws {
        let widget = try formWidget()
        let button = try #require(WidgetForm.runButton(widget))
        func inputs(_ typed: [String: JSONValue]) throws -> [String: JSONValue] {
            let data = WidgetDataModel.make(run: nil, form: WidgetForm.values(widget, typed: typed))
            let action = WidgetAction.resolve(button["action"], resolver: WidgetResolver(data: data))
            guard case .run(let inputs)? = action else {
                Issue.record("not a run: \(String(describing: action))")
                return [:]
            }
            return inputs
        }
        let fields = WorkflowFormFields.fields(fromInputSchema: researchSchema)
        func fits(_ inputs: [String: JSONValue]) -> Bool {
            let values = WorkflowFormFields.initialValues(fields, prefill: inputs)
            let input = WorkflowFormFields.inputValue(values, fields: fields, schema: researchSchema)
            return JSONSchemaValidator.validate(input, against: researchSchema).isEmpty
        }

        let typed = try inputs(["topic": .string("Standing desks under $600")])
        #expect(typed["topic"] == .string("Standing desks under $600"))
        #expect(typed["depth"] == .string("quick"))
        #expect(fits(typed))

        let empty = try inputs([:])
        #expect(empty["topic"] == nil)
        #expect(!fits(empty), "a required input left empty opens the usual form")
    }

    // MARK: Kept on this Mac

    @Test @MainActor func typedValuesSurviveAReloadAndLeaveWithTheWorkflow() throws {
        let name = "home-widget-forms-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let widget = try formWidget()
        let kept = UUID(), gone = UUID()

        let store = HomeWidgetFormStore(defaults: defaults, installed: nil)
        store.workflowsChanged([kept, gone])
        store.set(.string("Desks"), name: "topic", for: kept)
        store.set(.string("Chairs"), name: "topic", for: gone)

        let reloaded = HomeWidgetFormStore(defaults: defaults, installed: nil)
        #expect(reloaded.values(for: kept, widget: widget)["topic"] == .string("Desks"))
        #expect(reloaded.values(for: gone, widget: widget)["topic"] == .string("Chairs"))

        reloaded.workflowsChanged([kept, gone])
        reloaded.workflowsChanged([kept])
        #expect(reloaded.typed[gone] == nil)
        #expect(HomeWidgetFormStore(defaults: defaults, installed: nil).typed[gone] == nil)
        #expect(HomeWidgetFormStore(defaults: defaults, installed: nil).typed[kept] != nil)
    }

    // MARK: History

    /// A chart over the last thirty runs draws from `/history`, oldest
    /// first, leaving out the run the widget shows.
    @Test @MainActor func chartOverTheLastThirtyRuns() throws {
        let workflowID = UUID()
        let now = Date()
        let runs = (0..<31).map { index -> WorkflowRun in
            let started = now.addingTimeInterval(Double(index - 31) * 86_400)
            var run = WorkflowRun(
                workflowID: workflowID, workflowName: "Sales", templateID: UUID(), templateVersion: 1,
                caller: WorkflowCaller(kind: .event), input: .object([:]), nodeIDs: ["a"], startedAt: started)
            run.status = .completed
            run.finishedAt = started.addingTimeInterval(30)
            run.output = .object(["total": .number(Double(index))])
            return run
        }
        let model = HomeWidgetModel()
        model.merge(runs, into: workflowID)

        let o = try #require(json(#"{"kind": "line", "data": "/history", "series": "output.total"}"#).objectValue)
        let widget = try WidgetShape.expand("chart", o)
        #expect(widget.historyCount == 30)
        #expect(WidgetValidator.shapeIssues(widget).isEmpty)

        let shown = try #require(runs.last)
        let history = model.history(for: workflowID, count: widget.historyCount, after: shown)
        #expect(history.count == 30)
        let resolver = WidgetResolver(data: WidgetDataModel.make(run: shown, history: history))
        let chart = try #require(widget.component("root"))
        let rows = WidgetChartView.rows(chart.string("data"), limit: 30, resolver: resolver)
        let points = WidgetChartView.points(rows: rows, x: nil, series: [("output/total", "Total")], resolver: resolver)
        #expect(points.map(\.y) == (0..<30).map(Double.init), "oldest first, the shown run left out")
    }
}
