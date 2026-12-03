//
//  ArchitectWidgetTests.swift
//  osaurus
//
//  The Architect's widget contract: the opt-in record and its refusal, the
//  starting shapes expanding into full blocks, full blocks and removal,
//  the change lines, a widget change leaving a passing test standing, and
//  the preview's words.
//

import Foundation
import Testing

@testable import OsaurusCore

private func json(_ text: String) throws -> JSONValue {
    try #require(JSONValue.parse(text), "\(text)")
}

private func op(_ text: String) throws -> WorkflowDraftOp {
    try WorkflowDraftOp.parse(try json(text))
}

private func mail() throws -> WorkflowDefinition {
    var def = WorkflowDefinition()
    def.outputSchema = try json(
        #"""
        {"type": "object", "properties": {
          "unread": {"type": "integer", "title": "Unread"},
          "emails": {"type": "array", "items": {"type": "object", "properties": {
            "subject": {"type": "string"}, "from": {"type": "string"}, "received_at": {"type": "string"}}}}},
         "required": ["unread", "emails"]}
        """#)
    return def
}

private let listWidget = #"{"op": "set_widget", "shape": "list", "items": "emails", "title": "subject", "subtitle": "from", "value": "unread", "label": "unread", "sample": {"unread": 2, "emails": [{"subject": "Invoice 1001", "from": "Alex"}]}}"#

@Suite
struct ArchitectWidgetOpTests {
    @Test
    func setWidget_isRefusedUntilThePersonAsks() throws {
        let set = try op(listWidget)
        #expect(throws: WorkflowDraftPatcher.Failure(index: 0, message: WorkflowDraftPatcher.widgetNotRequested)) {
            try WorkflowDraftPatcher.apply([set], to: try mail())
        }
        let asked = try WorkflowDraftPatcher.apply([.requestWidget(quote: "show this on my Home"), set], to: try mail())
        #expect(asked.widgetRequested)
        #expect(asked.definition.widget != nil)
        let recorded = try WorkflowDraftPatcher.apply([set], to: try mail(), widgetRequested: true)
        #expect(!recorded.widgetRequested)
        #expect(recorded.definition.widget != nil)
    }

    @Test
    func quote_mustBeThePersonsWords() {
        let said = "Great, thanks! Can you show this on my Home, please?"
        #expect(WorkflowDraftOp.quote("show this on my home", isFrom: said))
        #expect(WorkflowDraftOp.quote("“Show this on my Home”", isFrom: said))
        #expect(!WorkflowDraftOp.quote("make a widget", isFrom: said))
        #expect(!WorkflowDraftOp.quote("show my Home", isFrom: said))
        #expect(!WorkflowDraftOp.quote("", isFrom: said))
        #expect(WorkflowDraftOp.quote("Zeige das auf meiner Startseite", isFrom: "Bitte zeige das auf meiner Startseite."))
    }

    @Test
    func requestWidget_needsAQuote() {
        #expect(throws: WorkflowDraftOp.ParseError.self) { try op(#"{"op": "request_widget"}"#) }
    }

    @Test
    func listShape_expandsIntoACountOverRows() throws {
        guard case .setWidget(let widget?) = try op(listWidget) else {
            Issue.record("not a widget")
            return
        }
        #expect(WidgetValidator.shapeIssues(widget).isEmpty)
        #expect(WidgetValidator.bindingIssues(widget, definition: try mail()).isEmpty)
        #expect(widget.kind == .list)
        #expect(Set(widget.roots.values) == ["root"])
        #expect(widget.component("root")?.component == "Column")
        #expect(widget.component("headline")?.properties["value"] == .object(["@path": .string("/output/unread")]))
        #expect(widget.component("list")?.children == .template(path: "/output/emails", componentID: "row"))
        #expect(widget.component("row")?.properties["title"] == .object(["@path": .string("subject")]))
        #expect(widget.sample?.placeholder == true)
        #expect(widget.sample?.output.objectValue?["unread"] == .number(2))
    }

    @Test
    func everyShape_expandsIntoAReadableBlock() throws {
        let shapes = [
            #"{"op": "set_widget", "shape": "number", "value": "/output/unread", "label": "unread", "detail": "${/output/unread} new", "trend": "up"}"#,
            #"{"op": "set_widget", "shape": "list", "items": "emails", "title": "subject", "leading": "envelope", "badge": "from"}"#,
            #"{"op": "set_widget", "shape": "table", "rows": "emails", "columns": ["subject", {"title": "From", "value": "from"}]}"#,
            #"{"op": "set_widget", "shape": "chart", "kind": "bar", "data": "emails", "x": "from", "series": "unread"}"#,
            #"{"op": "set_widget", "shape": "key_values", "items": [{"label": "Unread", "value": "unread"}]}"#,
            #"{"op": "set_widget", "shape": "text", "text": "summary"}"#,
            #"{"op": "set_widget", "shape": "checklist", "items": "tasks", "title": "name", "done": "done"}"#,
        ]
        let kinds: [WidgetKind] = [.number, .list, .table, .chart, .text, .text, .list]
        for (text, kind) in zip(shapes, kinds) {
            guard case .setWidget(let widget?) = try op(text) else {
                Issue.record("not a widget: \(text)")
                continue
            }
            #expect(WidgetValidator.shapeIssues(widget).isEmpty, "\(text)")
            #expect(widget.kind == kind, "\(text)")
        }
    }

    @Test
    func tableShape_startsWide() throws {
        guard case .setWidget(let widget?) = try op(#"{"op": "set_widget", "shape": "table", "rows": "emails", "columns": ["received_at"]}"#)
        else {
            Issue.record("not a widget")
            return
        }
        #expect(widget.initialSize == .wide)
        let columns = widget.component("root")?.properties["columns"]?.arrayValue
        #expect(columns?.first?.objectValue?["title"] == .string("Received at"))
    }

    @Test
    func shape_refusesKeysItDoesNotTake_andNeedsItsBindings() throws {
        #expect(throws: WorkflowDraftOp.ParseError.self) {
            try op(#"{"op": "set_widget", "shape": "number", "value": "unread", "rows": "emails"}"#)
        }
        #expect(throws: WorkflowDraftOp.ParseError.self) { try op(#"{"op": "set_widget", "shape": "list", "items": "emails"}"#) }
        #expect(throws: WorkflowDraftOp.ParseError.self) { try op(#"{"op": "set_widget", "shape": "gauge", "value": "x"}"#) }
        #expect(throws: WorkflowDraftOp.ParseError.self) { try op(#"{"op": "set_widget"}"#) }
    }

    @Test
    func shape_saysWhereItsKeysGo_andRefusesTemplates() throws {
        func message(_ text: String) -> String {
            do {
                _ = try op(text)
                return ""
            } catch let error as WorkflowDraftOp.ParseError {
                return error.message
            } catch {
                return "\(error)"
            }
        }
        #expect(
            message(#"{"op": "set_widget", "widget": {"shape": "list", "items": "emails", "title": "subject"}}"#)
                .contains("on the op itself"))
        #expect(
            message(#"{"op": "set_widget", "shape": "list", "items": "{{nodes.fetch.output.emails}}", "title": "subject"}"#)
                .contains("`items` names a field"))
    }

    @Test
    func fullBlock_isStored_andAnUnreadableOneRefused() throws {
        let block = #"{"op": "set_widget", "widget": {"version": 1, "catalog": "osaurus.widget/1", "sizes": ["small"], "roots": {"small": "root"}, "components": [{"id": "root", "component": "Stat", "value": {"@path": "/output/unread"}}], "sample": {"output": {"unread": 3}}}}"#
        guard case .setWidget(let widget?) = try op(block) else {
            Issue.record("not a widget")
            return
        }
        #expect(widget.sample?.placeholder == true)
        #expect(throws: WorkflowDraftOp.ParseError.self) {
            try op(#"{"op": "set_widget", "widget": {"version": 1, "catalog": "osaurus.widget/1", "sizes": ["small"], "roots": {"small": "root"}, "components": [{"id": "root", "component": "Gauge"}]}}"#)
        }
        #expect(throws: WorkflowDraftOp.ParseError.self) {
            try op(#"{"op": "set_widget", "shape": "number", "value": "unread", "widget": {}}"#)
        }
    }

    @Test
    func remove_deletesTheBlock_andNeedsOne() throws {
        let set = try op(listWidget)
        let def = try WorkflowDraftPatcher.apply([set], to: try mail(), widgetRequested: true).definition
        let removed = try WorkflowDraftPatcher.apply([try op(#"{"op": "set_widget", "remove": true}"#)], to: def)
        #expect(removed.definition.widget == nil)
        #expect(throws: WorkflowDraftPatcher.Failure.self) {
            try WorkflowDraftPatcher.apply([.setWidget(nil)], to: removed.definition)
        }
    }

    @Test
    func brokenBinding_isAWarningNamingTheField() throws {
        let def = try WorkflowDraftPatcher.apply([try op(listWidget)], to: try mail(), widgetRequested: true).definition
        var reshaped = def
        reshaped.outputSchema = try json(#"{"type": "object", "properties": {"unread": {"type": "integer"}}}"#)
        let issues = WidgetValidator.issues(try #require(reshaped.widget), definition: reshaped)
        let missing = issues.first { if case .missingField = $0.kind { true } else { false } }
        let sentence = try #require(missing.map(ArchitectWidgetWords.sentence))
        #expect(sentence == "The list reads \"emails\", which the workflow does not return.")
        #expect(WorkflowValidator.warnings(reshaped).contains { $0.message.contains("emails") })
    }

    @Test
    func diff_namesTheWidgetChange() throws {
        let before = try mail()
        let after = try WorkflowDraftPatcher.apply([try op(listWidget)], to: before, widgetRequested: true).definition
        #expect(WorkflowDiff.plainLines(from: before, to: after) == ["Added a Home widget"])
        #expect(WorkflowDiff.plainLines(from: after, to: before) == ["Removed the Home widget"])
    }

    @Test
    func previewData_followsThePick_thenTheLastTest() {
        #expect(ArchitectWidgetWords.shown(nil, hasSample: true, hasLastTest: false) == .sample)
        #expect(ArchitectWidgetWords.shown(nil, hasSample: true, hasLastTest: true) == .lastTest)
        #expect(ArchitectWidgetWords.shown(.sample, hasSample: true, hasLastTest: true) == .sample)
        #expect(ArchitectWidgetWords.shown(.sample, hasSample: false, hasLastTest: true) == .lastTest)
        #expect(ArchitectWidgetWords.shown(nil, hasSample: false, hasLastTest: false) == nil)
    }

    @Test
    func offer_showsOnceATryPassed_untilAskedOrDismissed() throws {
        var draft = WorkflowDraft(definition: try mail())
        #expect(ArchitectWidgetOffer.shows(draft, phase: .worked))
        #expect(!ArchitectWidgetOffer.shows(draft, phase: .readyToTry))
        #expect(!ArchitectWidgetOffer.shows(draft, phase: .building))
        draft.widgetOfferDismissed = true
        #expect(!ArchitectWidgetOffer.shows(draft, phase: .worked))
        draft.widgetOfferDismissed = false
        draft.widgetRequested = true
        #expect(!ArchitectWidgetOffer.shows(draft, phase: .worked))
    }

    @Test
    func draftFlags_roundTrip() throws {
        var draft = WorkflowDraft()
        draft.widgetRequested = true
        draft.widgetOfferDismissed = true
        let data = try JSONEncoder().encode(draft)
        let text = String(decoding: data, as: UTF8.self)
        #expect(text.contains("\"widget_requested\":true"))
        let back = try JSONDecoder().decode(WorkflowDraft.self, from: data)
        #expect(back.widgetRequested && back.widgetOfferDismissed)
        let old = try JSONDecoder().decode(WorkflowDraft.self, from: Data(#"{"id": "\#(UUID().uuidString)"}"#.utf8))
        #expect(!old.widgetRequested && !old.widgetOfferDismissed)
    }
}

@Suite(.serialized)
@MainActor
struct ArchitectWidgetStoreTests {
    private func asArchitect<T>(session: String, heard: String?, _ body: @MainActor () async throws -> T) async rethrows
        -> T
    {
        try await ChatExecutionContext.$currentAgentId.withValue(Agent.architectId) {
            try await ChatExecutionContext.$currentSessionId.withValue(session) {
                try await ChatExecutionContext.$currentUserRequest.withValue(heard) { try await body() }
            }
        }
    }

    @Test
    func requestAlone_recordsTheAsk_withoutAnEdit_andUndoKeepsIt() throws {
        let store = WorkflowDraftStore.shared
        let draft = store.create(sessionID: "architect-\(UUID().uuidString)")
        defer { store.delete(draft.id) }
        store.applyUserEdit(draft.id) { $0.definition = try! mail() }
        let edits = store.draft(id: draft.id)?.history.count ?? 0
        try store.applyArchitectPatch(draft.id, ops: [.requestWidget(quote: "make a widget")])
        #expect(store.draft(id: draft.id)?.widgetRequested == true)
        #expect(store.draft(id: draft.id)?.history.count == edits)
        try store.applyArchitectPatch(draft.id, ops: [try op(listWidget)])
        #expect(store.draft(id: draft.id)?.history.last?.lines == ["Added a Home widget"])
        store.undo(draft.id)
        #expect(store.draft(id: draft.id)?.definition.widget == nil)
        #expect(store.draft(id: draft.id)?.widgetRequested == true)
    }

    @Test
    func widgetChange_leavesAPassingTestStanding() throws {
        let store = WorkflowDraftStore.shared
        let draft = store.create(sessionID: "architect-\(UUID().uuidString)")
        defer { store.delete(draft.id) }
        store.applyUserEdit(draft.id) { $0.definition = try! mail() }
        let stepsAt = WorkflowTestEvidence.stepsChangedAt(try #require(store.draft(id: draft.id)))
        store.requestWidget(draft.id)
        try store.applyArchitectPatch(draft.id, ops: [try op(listWidget)])
        #expect(WorkflowTestEvidence.stepsChangedAt(try #require(store.draft(id: draft.id))) == stepsAt)
    }

    @Test
    func tool_refusesAQuoteThePersonDidNotSay() async throws {
        let session = "architect-\(UUID().uuidString)"
        let draft = WorkflowDraftStore.shared.create(sessionID: session)
        defer { WorkflowDraftStore.shared.delete(draft.id) }
        WorkflowDraftStore.shared.applyUserEdit(draft.id) { $0.definition = try! mail() }
        let ops = #"{"action": "patch", "ops": [{"op": "request_widget", "quote": "make a widget"}, \#(listWidget)]}"#
        let refused = try await asArchitect(session: session, heard: "Find my unread mail.") {
            try await WorkflowDraftTool().execute(argumentsJSON: ops)
        }
        #expect(refused.contains("did not say"), "\(refused.prefix(400))")
        #expect(WorkflowDraftStore.shared.draft(id: draft.id)?.definition.widget == nil)

        let unasked = try await asArchitect(session: session, heard: "Find my unread mail.") {
            try await WorkflowDraftTool().execute(argumentsJSON: #"{"action": "patch", "ops": [\#(listWidget)]}"#)
        }
        #expect(unasked.contains("has not asked for a widget"), "\(unasked.prefix(400))")

        let applied = try await asArchitect(session: session, heard: "Nice. Can you make a widget for it?") {
            try await WorkflowDraftTool().execute(argumentsJSON: ops)
        }
        #expect(JSONValue.parse(applied)?.objectValue?["ok"] == .bool(true), "\(applied.prefix(400))")
        let after = try #require(WorkflowDraftStore.shared.draft(id: draft.id))
        #expect(after.widgetRequested)
        #expect(after.definition.widget?.kind == .list)
    }
}
