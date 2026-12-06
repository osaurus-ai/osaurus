//
//  WorkflowEvalSeedTests.swift
//  OsaurusCoreTests
//
//  An Architect eval's seed is a saved workflow the chat opens. It has to be
//  saved the way Save saves one, or the draft has no saved version to be
//  compared with and every edit, a widget included, looks like new steps.
//

import Foundation
import Testing

@testable import OsaurusCore

@Suite(.serialized)
@MainActor
struct WorkflowEvalSeedTests {

    static let seed = WorkflowEvalHarness.ArchitectCase.Seed(
        name: "Stock Quote",
        definition: JSONValue.parse(
            #"""
            {
              "edges": [], "examples": [], "model_slots": [], "requirement_notes": {}, "secrets": [],
              "input_schema": {"type": "object", "properties": {}},
              "nodes": [
                {"id": "quote", "kind": "http", "name": "Read Quote",
                 "http": {"method": "GET", "url": "https://example.com/v1/quote"},
                 "output_schema": {}, "timeout": 30}
              ],
              "output": {"price": "{{nodes.quote.output.body.price}}"},
              "output_schema": {"type": "object", "properties": {"price": {"type": "number", "title": "Price"}},
                "required": ["price"]}
            }
            """#)!)

    static func ops(_ json: String) throws -> [WorkflowDraftOp] {
        let list = try #require(JSONValue.parse(json)?.arrayValue)
        return try list.map(WorkflowDraftOp.parse)
    }

    @Test
    func aSeedIsASavedVersionSoAWidgetOnlyEditNeedsNoNewTestAndAStepEditDoes() async throws {
        let lease = await acquireSubagentStoreSandbox("workflow-eval-seed")
        defer { lease.release() }

        let installed = try WorkflowEvalHarness.install(Self.seed, model: nil).get()
        defer {
            InstalledWorkflowStore.shared.delete(id: installed.id)
            try? TemplateStore.shared.delete(id: installed.templateID)
        }
        #expect(
            TemplateStore.shared.latest(id: installed.templateID)?.workflow == installed.definition,
            "the library holds the version the install points at")

        let sessionID = UUID().uuidString
        ArchitectLauncher.seed(sessionID: sessionID, from: installed.template)
        let drafts = WorkflowDraftStore.shared
        let draft = try #require(drafts.draft(forSession: sessionID))
        defer { drafts.delete(draft.id) }
        #expect(drafts.testEvidence(draft.id).blocker == nil, "nothing has changed yet")

        _ = try drafts.applyArchitectPatch(
            draft.id,
            ops: Self.ops(
                #"""
                [{"op": "request_widget", "quote": "show the price on my Home"},
                 {"op": "set_widget", "id": "price", "title": "Price", "preset": "stat", "value": "price",
                  "label": "Price", "sample": {"price": 12.5}}]
                """#))
        let widgetOnly = drafts.testEvidence(draft.id)
        #expect(!widgetOnly.nonTrivial, "\(widgetOnly.changeLines)")
        #expect(widgetOnly.blocker == nil)

        _ = try drafts.applyArchitectPatch(
            draft.id, ops: Self.ops(#"[{"op": "update_node", "id": "quote", "fields": {"timeout": 10}}]"#))
        #expect(drafts.testEvidence(draft.id).blocker != nil, "a changed step still waits for a test")
    }
}
