//
//  ArchitectWidgetTests.swift
//  osaurus
//
//  The Architect's widget contract: never unasked, the presets and
//  `parts` expanding into full widgets, full widgets, replacing and
//  removing by id, a broken path blocking the save, the change lines, a
//  widget-only change keeping test evidence, a sample that is a real test
//  output refused, and the preview's words.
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

private func widget(_ text: String) throws -> WorkflowWidget {
    guard case .setWidget(let widget) = try op(text) else { throw WorkflowDraftOp.ParseError(message: "not a widget") }
    return widget
}

private func message(_ text: String) -> String {
    do {
        _ = try op(text)
        return ""
    } catch let error as WorkflowDraftOp.ParseError {
        return error.message
    } catch {
        return "\(error)"
    }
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

private let listWidget =
    #"{"op": "set_widget", "id": "inbox", "title": "Inbox", "preset": "list", "items": "emails", "row_title": "subject", "detail": "from", "value": "unread", "label": "unread", "sample": {"unread": 2, "emails": [{"subject": "Invoice 1001", "from": "Alex"}]}}"#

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
        #expect(asked.definition.widgets.map(\.id) == ["inbox"])
        let recorded = try WorkflowDraftPatcher.apply([set], to: try mail(), widgetRequested: true)
        #expect(!recorded.widgetRequested)
        #expect(recorded.definition.widgets.count == 1)
    }

    /// A renamed output field breaks the widget that read it; fixing a
    /// widget the workflow already has is upkeep, not a new widget.
    @Test
    func setWidget_replacesAWidgetTheWorkflowHas_withoutANewAsk() throws {
        var def = try mail()
        def.widgets = [try widget(listWidget)]
        let retitled = try op(listWidget.replacingOccurrences(of: #""title": "Inbox""#, with: #""title": "Mail""#))
        let replaced = try WorkflowDraftPatcher.apply([retitled], to: def)
        #expect(replaced.definition.widgets.map(\.title) == ["Mail"])
        #expect(!replaced.widgetRequested)

        let second = try op(listWidget.replacingOccurrences(of: #""id": "inbox""#, with: #""id": "second""#))
        #expect(throws: WorkflowDraftPatcher.Failure(index: 0, message: WorkflowDraftPatcher.widgetNotRequested)) {
            try WorkflowDraftPatcher.apply([second], to: def)
        }
    }

    /// The op's `id` names the widget, so it may sit beside a full widget
    /// that carries the same id or none.
    @Test
    func setWidget_takesItsIdBesideAFullWidget() throws {
        let full = try widget(listWidget)
        let encoded = String(decoding: try JSONEncoder().encode(full), as: UTF8.self)
        let same = try widget(#"{"op": "set_widget", "id": "inbox", "widget": \#(encoded)}"#)
        #expect(same.id == "inbox")
        #expect(
            message(#"{"op": "set_widget", "id": "other", "widget": \#(encoded)}"#).contains("move `id` into `widget`"))
        #expect(message(#"{"op": "set_widget", "title": "Mail", "widget": \#(encoded)}"#).contains("not both"))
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

    // MARK: Presets

    @Test
    func listPreset_expandsIntoACountOverRows() throws {
        let widget = try widget(listWidget)
        #expect(WidgetValidator.shapeIssues(widget).isEmpty)
        var def = try mail()
        def.widgets = [widget]
        #expect(WidgetValidator.issues(def).filter(\.blocksSave).isEmpty, "\(WidgetValidator.issues(def).map(\.message))")
        #expect(widget.kind == .list)
        #expect(widget.size == .half)
        #expect(widget.catalog == WorkflowWidget.catalogID)
        #expect(widget.component("root")?.component == "Column")
        #expect(widget.component("headline")?.properties["value"] == .object(["@path": .string("/unread")]))
        #expect(widget.component("headline")?.properties["detail"] == nil)
        #expect(widget.component("row")?.properties["detail"] == .object(["@path": .string("from")]))
        #expect(widget.component("list")?.children == .template(path: "/emails", componentID: "row"))
        #expect(widget.component("row")?.properties["title"] == .object(["@path": .string("subject")]))
        #expect(widget.sample?.objectValue?["unread"] == .number(2))
    }

    @Test
    func everyPreset_expandsIntoAReadableWidget() throws {
        let presets: [(String, WidgetKind)] = [
            (#""preset": "stat", "value": "unread", "label": "unread", "change": "delta", "format": "compact""#, .stat),
            (#""preset": "stat", "stats": [{"value": "unread", "label": "Unread"}, {"value": "flagged", "label": "Flagged"}]"#, .stat),
            (#""preset": "list", "items": "emails", "row_title": "subject", "leading": "envelope", "tag": "from""#, .list),
            (#""preset": "grouped_list", "groups": "folders", "heading": "name", "items": "emails", "row_title": "subject""#, .list),
            (#""preset": "table", "rows": "emails", "columns": ["subject", {"title": "From", "value": "from"}]"#, .table),
            (#""preset": "chart", "kind": "bar", "data": "days", "x": "day", "series": "count""#, .chart),
            (#""preset": "chart", "kind": "sparkline", "over": "runs", "series": "output/unread""#, .chart),
            (#""preset": "digest", "text": "summary", "heading": "Today""#, .digest),
            (#""preset": "agenda", "items": "events", "time": "starts_at", "row_title": "title""#, .agenda),
            (#""preset": "progress", "value": "done", "total": 10, "label": "Done""#, .progress),
            (#""preset": "media", "file": "cover""#, .media),
            (#""preset": "media", "files": "attachments", "label": "name""#, .list),
            (#""preset": "quick_action", "button": "Check now", "input": {"force": true}"#, .quickAction),
            (#""preset": "capture", "fields": ["topic"], "button": "Research", "show": "summary""#, .capture),
        ]
        for (fields, kind) in presets {
            let text = #"{"op": "set_widget", "title": "Test", "#.appending(fields).appending("}")
            let built = try widget(text)
            #expect(WidgetValidator.shapeIssues(built).isEmpty, "\(text): \(WidgetValidator.shapeIssues(built).map(\.message))")
            #expect(built.kind == kind, "\(text)")
            #expect(built.component(WorkflowWidget.rootID) != nil, "\(text)")
        }
    }

    @Test
    func tablesAndAgendasStartFull() throws {
        let table = try widget(#"{"op": "set_widget", "title": "Mail", "preset": "table", "rows": "emails", "columns": ["received_at"]}"#)
        #expect(table.size == .full)
        #expect(table.component("root")?.properties["columns"]?.arrayValue?.first?.objectValue?["title"] == .string("Received at"))
        let sized = try widget(
            #"{"op": "set_widget", "title": "Mail", "size": "half", "preset": "table", "rows": "emails", "columns": ["subject"]}"#)
        #expect(sized.size == .half, "a declared size wins")
    }

    @Test
    func parts_composeOneWidget() throws {
        let ticker = try widget(
            #"""
            {"op": "set_widget", "id": "aapl", "title": "AAPL", "icon": "chart.line.uptrend.xyaxis", "run_input": {"symbol": "AAPL"},
             "parts": [
               {"preset": "stat", "value": "price", "format": "currency", "currency": "USD", "change": "change_percent", "label": "AAPL"},
               {"preset": "chart", "caption": "Last 5 days", "kind": "line", "data": "history", "x": "date", "series": "close"}]}
            """#)
        #expect(WidgetValidator.shapeIssues(ticker).isEmpty, "\(WidgetValidator.shapeIssues(ticker).map(\.message))")
        #expect(ticker.kind == .chart)
        #expect(ticker.runInput == .object(["symbol": .string("AAPL")]))
        #expect(ticker.component("root")?.children == .ids(["p1_stat", "p2_caption", "p2_chart"]))
        #expect(ticker.component("p2_chart")?.properties["data"] == .string("/history"))
        #expect(ticker.component("p1_stat")?.properties["format"] == .string("currency"))
        let def = try WidgetFixtures.definition("stock-ticker")
        var withParts = def
        withParts.widgets = [ticker]
        #expect(WidgetValidator.issues(withParts).filter(\.blocksSave).isEmpty)
    }

    @Test
    func parts_refuseWhatDoesNotFit() {
        #expect(message(#"{"op": "set_widget", "title": "T", "parts": [{"preset": "stat", "value": "a"}]}"#).contains("2 to 4"))
        #expect(
            message(#"{"op": "set_widget", "title": "T", "preset": "stat", "parts": [{"preset": "stat", "value": "a"}, {"preset": "stat", "value": "b"}]}"#)
                .contains("not both"))
        #expect(
            message(#"{"op": "set_widget", "title": "T", "value": "a", "parts": [{"preset": "stat", "value": "a"}, {"preset": "stat", "value": "b"}]}"#)
                .contains("inside the part"))
        #expect(
            message(#"{"op": "set_widget", "title": "T", "parts": [{"preset": "stat", "value": "a"}, {"preset": "gauge"}]}"#)
                .contains("parts[1]"))
    }

    @Test
    func preset_refusesKeysItDoesNotTake_andNeedsItsFields() {
        #expect(message(#"{"op": "set_widget", "title": "T", "preset": "stat", "value": "unread", "rows": "emails"}"#).contains("has no `rows`"))
        #expect(message(#"{"op": "set_widget", "title": "T", "preset": "list", "items": "emails"}"#).contains("needs `row_title`"))
        #expect(message(#"{"op": "set_widget", "title": "T", "preset": "gauge", "value": "x"}"#).contains("must be one of"))
        #expect(message(#"{"op": "set_widget"}"#).contains("needs `preset`"))
        #expect(message(#"{"op": "set_widget", "preset": "stat", "value": "a"}"#).contains("needs `title`"))
        #expect(message(#"{"op": "set_widget", "title": "T", "size": "small", "preset": "stat", "value": "a"}"#).contains("half or full"))
        #expect(message(#"{"op": "set_widget", "title": "T", "preset": "checklist", "items": "x"}"#).contains("must be one of"))
    }

    @Test
    func preset_saysWhereItsKeysGo_andRefusesTemplates() {
        #expect(
            message(#"{"op": "set_widget", "widget": {"preset": "list", "items": "emails", "row_title": "subject"}}"#)
                .contains("on the op itself"))
        #expect(
            message(#"{"op": "set_widget", "title": "T", "preset": "list", "items": "{{nodes.fetch.output.emails}}", "row_title": "subject"}"#)
                .contains("names a field of the workflow's output"))
        #expect(message(#"{"op": "set_widget", "remove": true}"#).contains("remove_widget"))
    }

    @Test
    func fullWidget_isStored_andAnUnreadableOneRefused() throws {
        let full = try widget(
            #"{"op": "set_widget", "widget": {"id": "n", "title": "Unread", "catalog": "osaurus.home/1", "components": [{"id": "root", "component": "Stat", "value": {"@path": "/unread"}}], "sample": {"unread": 3}}}"#
        )
        #expect(full.id == "n" && full.sample == .object(["unread": .number(3)]))
        #expect(
            message(
                #"{"op": "set_widget", "widget": {"id": "n", "title": "T", "catalog": "osaurus.home/1", "components": [{"id": "root", "component": "Gauge"}]}}"#
            ).contains("could not be read"))
        #expect(message(#"{"op": "set_widget", "preset": "stat", "value": "unread", "widget": {}}"#).contains("not both"))
    }

    // MARK: Replace and remove

    @Test
    func setReplacesByID_andAtMostFive() throws {
        var def = try WorkflowDraftPatcher.apply([try op(listWidget)], to: try mail(), widgetRequested: true).definition
        let retitled = try op(listWidget.replacingOccurrences(of: #""title": "Inbox""#, with: #""title": "Mail""#))
        def = try WorkflowDraftPatcher.apply([retitled], to: def, widgetRequested: true).definition
        #expect(def.widgets.map(\.title) == ["Mail"])
        for n in 2...5 {
            let another = try op(listWidget.replacingOccurrences(of: #""id": "inbox""#, with: #""id": "w\#(n)""#))
            def = try WorkflowDraftPatcher.apply([another], to: def, widgetRequested: true).definition
        }
        #expect(def.widgets.count == 5)
        let sixth = try op(listWidget.replacingOccurrences(of: #""id": "inbox""#, with: #""id": "w6""#))
        #expect(throws: WorkflowDraftPatcher.Failure.self) { try WorkflowDraftPatcher.apply([sixth], to: def, widgetRequested: true) }
    }

    @Test
    func removeDeletesByID_andNamesTheOthers() throws {
        let def = try WorkflowDraftPatcher.apply([try op(listWidget)], to: try mail(), widgetRequested: true).definition
        do {
            _ = try WorkflowDraftPatcher.apply([try op(#"{"op": "remove_widget", "id": "nope"}"#)], to: def)
            Issue.record("removed a widget that is not there")
        } catch let failure as WorkflowDraftPatcher.Failure {
            #expect(failure.message.contains("`inbox`"))
        }
        let removed = try WorkflowDraftPatcher.apply([try op(#"{"op": "remove_widget", "id": "inbox"}"#)], to: def)
        #expect(removed.definition.widgets.isEmpty)
        #expect(throws: WorkflowDraftPatcher.Failure.self) {
            try WorkflowDraftPatcher.apply([.removeWidget(id: "inbox")], to: removed.definition)
        }
    }

    // MARK: Paths, changes, preview

    @Test
    func aBrokenPathBlocksTheSaveInPlainWords() throws {
        var def = try WorkflowDraftPatcher.apply([try op(listWidget)], to: try mail(), widgetRequested: true).definition
        def.outputSchema = try json(#"{"type": "object", "properties": {"unread": {"type": "integer"}}}"#)
        def.widgets[0].sample = nil
        let issues = WidgetValidator.issues(def)
        let missing = issues.first { if case .missingField = $0.kind { true } else { false } }
        #expect(try #require(missing.map(ArchitectWidgetWords.sentence)) == "The list reads \"emails\", which the workflow does not return.")
        #expect(WorkflowValidator.saveIssues(def).contains { $0.message.contains("emails") })
    }

    @Test
    func diff_namesEachWidgetChange() throws {
        let before = try mail()
        let after = try WorkflowDraftPatcher.apply([try op(listWidget)], to: before, widgetRequested: true).definition
        #expect(WorkflowDiff.plainLines(from: before, to: after) == ["Added the Home widget Inbox"])
        #expect(WorkflowDiff.plainLines(from: after, to: before) == ["Removed the Home widget Inbox"])
        var resized = after
        resized.widgets[0].size = .full
        #expect(WorkflowDiff.plainLines(from: after, to: resized) == ["Changed the Home widget Inbox"])
    }

    @Test
    func previewData_isTheLastTestElseTheSample() {
        #expect(ArchitectWidgetWords.shown(hasSample: true, hasLastTest: false) == .sample)
        #expect(ArchitectWidgetWords.shown(hasSample: true, hasLastTest: true) == .lastTest)
        #expect(ArchitectWidgetWords.shown(hasSample: false, hasLastTest: true) == .lastTest)
        #expect(ArchitectWidgetWords.shown(hasSample: false, hasLastTest: false) == nil)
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
        #expect(String(decoding: data, as: UTF8.self).contains("\"widget_requested\":true"))
        let back = try JSONDecoder().decode(WorkflowDraft.self, from: data)
        #expect(back.widgetRequested && back.widgetOfferDismissed)
        let old = try JSONDecoder().decode(WorkflowDraft.self, from: Data(#"{"id": "\#(UUID().uuidString)"}"#.utf8))
        #expect(!old.widgetRequested && !old.widgetOfferDismissed)
    }

    @Test
    func aSampleThatIsARunsOutputIsCaught() {
        let output = JSONValue.object(["unread": .number(4)])
        #expect(WidgetSharing.isRunOutput(output, output))
        #expect(!WidgetSharing.isRunOutput(.object(["unread": .number(2)]), output))
        #expect(!WidgetSharing.isRunOutput(.object([:]), .object([:])), "an empty sample says nothing")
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

    private func testRun(_ draftID: UUID, output: JSONValue) -> WorkflowRun {
        var run = WorkflowRun(
            workflowID: draftID, workflowName: "Mail", templateID: UUID(), templateVersion: 1,
            caller: WorkflowCaller(kind: .test), input: .object([:]), nodeIDs: [], startedAt: Date())
        run.status = .completed
        run.output = output
        run.finishedAt = Date()
        return run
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
        #expect(store.draft(id: draft.id)?.history.last?.lines == ["Added the Home widget Inbox"])
        store.undo(draft.id)
        #expect(store.draft(id: draft.id)?.definition.widgets.isEmpty == true)
        #expect(store.draft(id: draft.id)?.widgetRequested == true)
    }

    @Test
    func widgetOnlyChanges_keepAPassingTestStanding() throws {
        let store = WorkflowDraftStore.shared
        let draft = store.create(sessionID: "architect-\(UUID().uuidString)")
        defer { store.delete(draft.id) }
        store.applyUserEdit(draft.id) {
            $0.definition = try! mail()
            let intake = WF.intake()
            $0.definition.nodes = intake.nodes
            $0.definition.edges = intake.edges
        }
        let start = try #require(store.draft(id: draft.id))
        let stepsAt = WorkflowTestEvidence.stepsChangedAt(start)
        let passed = testRun(draft.id, output: .object(["unread": .number(1), "emails": .array([])]))
        let before = WorkflowTestEvidence.evidence(for: start, runs: [passed], base: nil)
        #expect(before.passed == 1)

        store.requestWidget(draft.id)
        try store.applyArchitectPatch(draft.id, ops: [try op(listWidget)])
        store.applyUserEdit(draft.id) { $0.definition.widgets[0].size = .full }
        try store.applyArchitectPatch(draft.id, ops: [try op(#"{"op": "remove_widget", "id": "inbox"}"#)])
        let after = try #require(store.draft(id: draft.id))
        #expect(WorkflowTestEvidence.stepsChangedAt(after) == stepsAt)
        let evidence = WorkflowTestEvidence.evidence(for: after, runs: [passed], base: nil)
        #expect(evidence.passed == 1, "a widget change never asks for another test")
        #expect(evidence.satisfied)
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
        #expect(refused.contains(#"Their latest message is \"Find my unread mail.\""#), "\(refused.prefix(600))")
        #expect(WorkflowDraftStore.shared.draft(id: draft.id)?.definition.widgets.isEmpty == true)

        let unasked = try await asArchitect(session: session, heard: "Find my unread mail.") {
            try await WorkflowDraftTool().execute(argumentsJSON: #"{"action": "patch", "ops": [\#(listWidget)]}"#)
        }
        #expect(unasked.contains("has not asked for a widget"), "\(unasked.prefix(400))")

        let applied = try await asArchitect(session: session, heard: "Nice. Can you make a widget for it?") {
            try await WorkflowDraftTool().execute(argumentsJSON: ops)
        }
        let result = try #require(JSONValue.parse(applied)?.objectValue, "\(applied.prefix(400))")
        #expect(result["ok"] == .bool(true), "\(applied.prefix(400))")
        let preview = result["result"]?.objectValue?["widget_preview"]?.objectValue?["inbox"]?.objectValue
        #expect(preview?["from"] == .string("sample"), "\(applied.prefix(600))")
        #expect(preview?["lines"]?.arrayValue?.contains(.string("  Item: Invoice 1001 · Alex")) == true, "\(applied.prefix(800))")
        let after = try #require(WorkflowDraftStore.shared.draft(id: draft.id))
        #expect(after.widgetRequested)
        #expect(after.definition.widgets.first?.kind == .list)
    }

    @Test
    func tool_refusesASampleThatIsTheLatestTestsOutput() async throws {
        let session = "architect-\(UUID().uuidString)"
        let store = WorkflowDraftStore.shared
        let draft = store.create(sessionID: session)
        defer {
            store.delete(draft.id)
            WorkflowRunStore.shared.resetForTesting()
        }
        store.applyUserEdit(draft.id) { $0.definition = try! mail() }
        store.requestWidget(draft.id)
        let real = try json(#"{"unread": 2, "emails": [{"subject": "Invoice 1001", "from": "Alex"}]}"#)
        let run = testRun(draft.id, output: real)
        WorkflowRunStore.shared.record(run)
        store.recordTestRun(draft.id, runID: run.id)

        let refused = try await asArchitect(session: session, heard: nil) {
            try await WorkflowDraftTool().execute(argumentsJSON: #"{"action": "patch", "ops": [\#(listWidget)]}"#)
        }
        #expect(refused.contains("latest test's real output"), "\(refused.prefix(400))")
        #expect(store.draft(id: draft.id)?.definition.widgets.isEmpty == true)

        let invented = listWidget.replacingOccurrences(of: "Invoice 1001", with: "Example invoice")
        let applied = try await asArchitect(session: session, heard: nil) {
            try await WorkflowDraftTool().execute(argumentsJSON: #"{"action": "patch", "ops": [\#(invented)]}"#)
        }
        #expect(JSONValue.parse(applied)?.objectValue?["ok"] == .bool(true), "\(applied.prefix(400))")
        let preview = JSONValue.parse(applied)?.objectValue?["result"]?.objectValue?["widget_preview"]?.objectValue?["inbox"]
        #expect(preview?.objectValue?["from"] == .string("last test"), "the preview reads the real test once there is one")
    }
}
