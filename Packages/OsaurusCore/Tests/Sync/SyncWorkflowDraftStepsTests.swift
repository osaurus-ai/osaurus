//
//  SyncWorkflowDraftStepsTests.swift
//  OsaurusCoreTests
//
//  A draft's steps changed from the iPhone (`workflow_step_edit`): the Edit Step sheet's values read and written
//  as the Mac's sheet does (`WorkflowStepEdits`), and the … menu's Bypass and Delete, each only from a signed
//  request and never while the Architect is changing the draft.
//

import Foundation
import Testing

@testable import OsaurusCore

@Suite(.serialized)
@MainActor
struct SyncWorkflowDraftStepsTests {

    private static func failure<T>(_ result: Result<T, SyncWorkflowDrafts.RequestFailure>)
        -> SyncWorkflowDrafts.RequestFailure?
    {
        if case .failure(let failure) = result { return failure }
        return nil
    }

    /// A draft with one agent step, and its chat's and draft's ids as the phone sends them.
    private static func draftWithStep() -> (draft: WorkflowDraft, ids: (String, String)) {
        let store = WorkflowDraftStore.shared
        let session = UUID()
        let draft = store.create(sessionID: session.uuidString)
        store.applyUserEdit(draft.id) {
            let spec = AgentNodeSpec(agent: "", workspace: nil, task: "Hi")
            $0.definition.nodes.append(WorkflowNode(id: "ask", name: "Ask", kind: .agent(spec)))
        }
        return (store.draft(id: draft.id)!, (session.uuidString.lowercased(), draft.id.uuidString.lowercased()))
    }

    @Test("the Mac says it edits a draft's steps, and every step op needs a signed request")
    func flagsAndSigning() {
        #expect(SyncDeviceFeedContract.features.contains("workflow_step_edit"))
        for op: SyncDeviceFeedContract.ManageRequest.Op in [
            .workflowDraftStepForm, .editWorkflowDraftStep, .setWorkflowDraftStepModel, .setWorkflowDraftStepBypassed,
            .deleteWorkflowDraftStep, .testWorkflowDraftFromStep,
        ] {
            #expect(SyncManageFeed.needsSignedRequest(op))
        }
    }

    @Test("a step's values, read and written back unchanged, leave it as it was")
    func editsRoundTrip() throws {
        let nodes = [
            WorkflowNode(id: "a", name: "Ask", kind: .agent(AgentNodeSpec(agent: "Bob", workspace: nil, task: "Hi"))),
            WorkflowNode(id: "b", name: "Skipped", kind: .agent(AgentNodeSpec(agent: "", workspace: nil, task: "")),
                mode: .bypass),
            WorkflowNode(id: "c", name: "Unwritten", intent: "Say hello", kind: nil),
        ]
        for node in nodes {
            #expect(try WorkflowStepEdits(node).apply(to: node) == node)
        }
    }

    @Test("the sheet's form names the step's fields, and Save writes them onto it")
    func formAndSave() throws {
        let store = WorkflowDraftStore.shared
        let (draft, ids) = Self.draftWithStep()
        defer { store.delete(draft.id) }
        let form = try SyncWorkflowDrafts.stepForm(sessionId: ids.0, draftId: ids.1, stepId: "ask").get()
        #expect(form.fields.map(\.key) == ["name", "agent", "agentTask"])
        #expect(form.fields.first { $0.key == "agentTask" }?.value == "Hi")
        #expect(form.bypassed == false)

        let saved = SyncWorkflowDrafts.editStep(
            sessionId: ids.0, draftId: ids.1, stepId: "ask",
            values: ["name": .string("Ask Bob"), "agentTask": .string("Say hello"), "bypassed": .bool(true)])
        #expect(Self.failure(saved) == nil)
        let node = try #require(store.draft(id: draft.id)?.definition.node("ask"))
        #expect(node.name == "Ask Bob")
        #expect(node.mode == .bypass)
        if case .agent(let spec) = node.kind { #expect(spec.task == "Say hello") } else { Issue.record("not an agent") }
    }

    @Test("Save refuses a field the sheet never shows, and a step that's gone")
    func saveRefusals() {
        let store = WorkflowDraftStore.shared
        let (draft, ids) = Self.draftWithStep()
        defer { store.delete(draft.id) }
        #expect(
            Self.failure(
                SyncWorkflowDrafts.editStep(
                    sessionId: ids.0, draftId: ids.1, stepId: "ask", values: ["nope": .string("x")]))
                == .badRequest("Unknown field nope"))
        #expect(
            Self.failure(SyncWorkflowDrafts.editStep(sessionId: ids.0, draftId: ids.1, stepId: "gone", values: [:]))
                == .stepNotFound)
        #expect(
            Self.failure(SyncWorkflowDrafts.editStep(sessionId: ids.0, draftId: ids.1, stepId: nil, values: [:]))
                == .badRequest("Expected stepId"))
    }

    @Test("Bypass, Run and Delete change the step as the Mac's … menu does")
    func bypassAndDelete() throws {
        let store = WorkflowDraftStore.shared
        let (draft, ids) = Self.draftWithStep()
        defer { store.delete(draft.id) }
        _ = try SyncWorkflowDrafts.setStepBypassed(sessionId: ids.0, draftId: ids.1, stepId: "ask", bypassed: true)
            .get()
        #expect(store.draft(id: draft.id)?.definition.node("ask")?.mode == .bypass)
        _ = try SyncWorkflowDrafts.setStepBypassed(sessionId: ids.0, draftId: ids.1, stepId: "ask", bypassed: false)
            .get()
        #expect(store.draft(id: draft.id)?.definition.node("ask")?.mode == .always)
        _ = try SyncWorkflowDrafts.deleteStep(sessionId: ids.0, draftId: ids.1, stepId: "ask").get()
        #expect(store.draft(id: draft.id)?.definition.node("ask") == nil)
    }

    @Test("Test From This Step needs a whole test first, as on the Mac")
    func testFromStepNeedsATest() {
        let store = WorkflowDraftStore.shared
        let (draft, ids) = Self.draftWithStep()
        defer { store.delete(draft.id) }
        let failure = Self.failure(SyncWorkflowDrafts.testFromStep(sessionId: ids.0, draftId: ids.1, stepId: "ask"))
        #expect(failure == .cantTestFromStep(L("Run the whole test once first.")))
    }

    @Test("a draft step sends its badges, kind line and bypass to the phone")
    func recordCarriesStepDetail() throws {
        let store = WorkflowDraftStore.shared
        let (draft, _) = Self.draftWithStep()
        defer { store.delete(draft.id) }
        store.applyUserEdit(draft.id) { $0.definition.nodes[0].mode = .bypass }
        let record = SyncWorkflowDrafts.record(for: try #require(store.draft(id: draft.id)))
        let step = try #require(record.steps.first { $0.id == "ask" })
        #expect(step.meta == WorkflowSummary.kind(try #require(store.draft(id: draft.id)?.definition.node("ask"))))
        #expect(step.bypassed == true)
    }

    @Test("a media field takes a number or a {{…}} binding, and refuses anything else")
    func mediaValues() {
        var spec = MediaSpec()
        #expect(SyncWorkflowDrafts.setMedia("steps", to: "30", in: &spec) == true)
        #expect(spec.steps == .value(30))
        #expect(SyncWorkflowDrafts.setMedia("seed", to: "{{input.seed}}", in: &spec) == true)
        #expect(spec.seed == .bound("{{input.seed}}"))
        #expect(SyncWorkflowDrafts.setMedia("guidance", to: "", in: &spec) == true)
        #expect(spec.guidance == nil)
        #expect(SyncWorkflowDrafts.setMedia("width", to: "wide", in: &spec) == false)
        #expect(SyncWorkflowDrafts.setMedia("format", to: "png", in: &spec) == true)
        #expect(spec.format == nil)
        #expect(SyncWorkflowDrafts.setMedia("seedMode", to: "fixed", in: &spec) == true)
        #expect(SyncWorkflowDrafts.setMedia("nope", to: "1", in: &spec) == nil)
    }

    @Test("a media step's form follows what it makes, from the phone's unsaved values, and Save keeps them")
    func mediaForm() throws {
        let store = WorkflowDraftStore.shared
        let session = UUID()
        let draft = store.create(sessionID: session.uuidString)
        defer { store.delete(draft.id) }
        store.applyUserEdit(draft.id) {
            $0.definition.nodes.append(WorkflowNode(id: "draw", name: "Draw", kind: .media(MediaSpec())))
        }
        let ids = (session.uuidString.lowercased(), draft.id.uuidString.lowercased())
        let image = try SyncWorkflowDrafts.stepForm(sessionId: ids.0, draftId: ids.1, stepId: "draw").get()
        #expect(image.fields.first { $0.key == "mediaAction" }?.reloads == true)
        #expect(image.fields.contains { $0.key == "prompt" })
        #expect(!image.fields.contains { $0.key == "duration" })

        let video = try SyncWorkflowDrafts.stepForm(
            sessionId: ids.0, draftId: ids.1, stepId: "draw", values: ["mediaAction": .string("video")]
        ).get()
        #expect(video.fields.contains { $0.key == "duration" })
        #expect(video.fields.first { $0.key == "mediaAction" }?.value == "video")
        #expect(store.draft(id: draft.id)?.definition.node("draw").flatMap { node -> MediaAction? in
            if case .media(let spec) = node.kind { return spec.action } else { return nil }
        } == MediaAction.generate)

        _ = try SyncWorkflowDrafts.editStep(
            sessionId: ids.0, draftId: ids.1, stepId: "draw",
            values: ["prompt": .string("A fox"), "steps": .string("20")]
        ).get()
        let node = try #require(store.draft(id: draft.id)?.definition.node("draw"))
        guard case .media(let spec) = node.kind else {
            Issue.record("not media")
            return
        }
        #expect(spec.prompt == "A fox")
        #expect(spec.steps == .value(20))

        #expect(
            Self.failure(
                SyncWorkflowDrafts.editStep(
                    sessionId: ids.0, draftId: ids.1, stepId: "draw", values: ["steps": .string("many")]))
                == .invalidInput(L("Use a number, or a {{…}} value from the run.")))
    }
}
