//
//  SyncWorkflowArchitectTests.swift
//  OsaurusCoreTests
//
//  Building workflows from the iPhone (`workflow_architect`, `mac_paths`): the Architect's chats are hosted but
//  never listed, its draft and save card reach the chat, the requests that save or list need a signed request,
//  and a form's path is taken only when this Mac listed it.
//

import Foundation
import Testing

@testable import OsaurusCore

@Suite(.serialized)
@MainActor
struct SyncWorkflowArchitectTests {

    private static func failure<T>(_ result: Result<T, SyncWorkflowDrafts.RequestFailure>)
        -> SyncWorkflowDrafts.RequestFailure?
    {
        if case .failure(let failure) = result { return failure }
        return nil
    }

    @Test("the Mac says it builds workflows and lists its folders")
    func flags() {
        #expect(SyncDeviceFeedContract.features.contains("workflow_architect"))
        #expect(SyncDeviceFeedContract.features.contains("mac_paths"))
    }

    @Test("a chat may run as the Architect, which stays out of the agent lists")
    func hosting() {
        let architect = Agent.architect
        #expect(!SyncHostRunner.canHost(architect))
        #expect(SyncHostRunner.canHostChat(architect))
        #expect(SyncHostRunner.canHostChat(Agent.default))
        #expect(!SyncHostRunner.canHostChat(Agent.configurator))
    }

    @Test("saving, Not Now, editing and listing folders take signed requests only")
    func signedOnly() {
        for op: SyncDeviceFeedContract.ManageRequest.Op in [
            .saveWorkflowDraft, .dismissWorkflowSave, .editWorkflow, .listMacFolder, .runWorkflow,
        ] {
            #expect(SyncManageFeed.needsSignedRequest(op))
        }
        #expect(!SyncManageFeed.needsSignedRequest(.setFavorite))
    }

    @Test("a test run's form reaches the phone only while the chat is run for it")
    func testFormsReachThePhone() {
        let caller = WorkflowCaller(kind: .test, sessionID: UUID().uuidString)
        #expect(!WorkflowDialogNotifier.reachesPhone(caller, hasReader: true))
        #expect(WorkflowDialogNotifier.reachesPhone(caller, hasReader: true, hostedForPhone: true))
        #expect(!WorkflowDialogNotifier.reachesPhone(caller, hasReader: false, hostedForPhone: true))
        let event = WorkflowCaller(kind: .event)
        #expect(!WorkflowDialogNotifier.reachesPhone(event, hasReader: true, hostedForPhone: true))
    }

    // MARK: Draft and save card

    @Test("the draft's record carries the proposed save until Not Now")
    func saveCard() throws {
        let store = WorkflowDraftStore.shared
        let session = UUID()
        let draft = store.create(sessionID: session.uuidString)
        defer { store.delete(draft.id) }
        store.applyUserEdit(draft.id) { $0.name = "Morning brief" }

        #expect(SyncWorkflowDrafts.record(for: try #require(store.draft(id: draft.id))).save == nil)

        store.recordOpenSave(
            .init(draftID: draft.id, name: "Morning brief", version: 1, changelog: "First version.", updates: nil))
        let record = SyncWorkflowDrafts.record(for: try #require(store.draft(id: draft.id)))
        #expect(record.draftId == draft.id.uuidString.lowercased())
        #expect(record.name == "Morning brief")
        #expect(record.save?.version == 1)
        #expect(record.save?.changelog == "First version.")

        // Only this chat's draft, by its session id in any spelling.
        #expect(
            Self.failure(SyncWorkflowDrafts.dismissSave(sessionId: UUID().uuidString, draftId: draft.id.uuidString))
                == .draftNotFound)
        let dismissed = SyncWorkflowDrafts.dismissSave(
            sessionId: session.uuidString.lowercased(), draftId: draft.id.uuidString.lowercased())
        #expect(Self.failure(dismissed) == nil)
        #expect(store.openSaves[draft.id] == nil)
        #expect(store.draft(id: draft.id)?.pendingUserEdits.last == "The user chose not to save yet.")
        #expect(SyncWorkflowDrafts.record(for: try #require(store.draft(id: draft.id))).save == nil)
    }

    @Test("the Drafts list names each draft's chat and whether a save waits")
    func draftList() throws {
        let store = WorkflowDraftStore.shared
        let session = UUID()
        let draft = store.create(sessionID: session.uuidString)
        defer { store.delete(draft.id) }
        store.applyUserEdit(draft.id) { $0.name = "" }

        let stored = try #require(store.draft(id: draft.id))
        let unnamed = try #require(SyncWorkflowDrafts.managed([stored]).first)
        #expect(unnamed.id == draft.id.uuidString.lowercased())
        #expect(unnamed.sessionId == session.uuidString.lowercased())
        #expect(unnamed.name == "Untitled Workflow")
        #expect(unnamed.steps == 0)
        #expect(unnamed.saveWaiting == nil)
        #expect(unnamed.needsTest == nil)

        store.recordOpenSave(.init(draftID: draft.id, name: "x", version: 1, changelog: "y", updates: nil))
        let waiting = SyncWorkflowDrafts.managed([try #require(store.draft(id: draft.id))])
        #expect(waiting.first?.saveWaiting == true)
    }

    @Test("Delete Draft takes the draft away, and only one that is there")
    func deleteDraft() {
        let store = WorkflowDraftStore.shared
        let draft = store.create(sessionID: UUID().uuidString)
        defer { store.delete(draft.id) }
        #expect(Self.failure(SyncWorkflowDrafts.delete(draftId: UUID().uuidString)) == .draftNotFound)
        #expect(Self.failure(SyncWorkflowDrafts.delete(draftId: nil)) == .badRequest("Expected draftId"))
        #expect(Self.failure(SyncWorkflowDrafts.delete(draftId: draft.id.uuidString.lowercased())) == nil)
        #expect(store.draft(id: draft.id) == nil)
        #expect(SyncManageFeed.needsSignedRequest(.deleteWorkflowDraft))
    }

    @Test("A draft's record carries the Architect's latest why in every phase, and loses it with an undo")
    func recordCarriesWhy() throws {
        let store = WorkflowDraftStore.shared
        let draft = store.create(sessionID: UUID().uuidString)
        defer { store.delete(draft.id) }
        #expect(SyncWorkflowDrafts.record(for: try #require(store.draft(id: draft.id))).why == nil)
        try store.applyArchitectPatch(
            draft.id, ops: [.setInfo(name: "Digest", summary: nil)], why: "Names it after what it sends you")
        try store.applyArchitectPatch(draft.id, ops: [.setInfo(name: "Daily Digest", summary: nil)])
        // The latest change without one leaves the one before it standing.
        let record = SyncWorkflowDrafts.record(for: try #require(store.draft(id: draft.id)))
        #expect(record.why == "Names it after what it sends you")
        store.undo(draft.id)
        store.undo(draft.id)
        #expect(SyncWorkflowDrafts.record(for: try #require(store.draft(id: draft.id))).why == nil)
    }

    @Test("Undo Last Change puts back the draft as it was, and only when there is a change")
    func undoDraft() throws {
        let store = WorkflowDraftStore.shared
        let session = UUID()
        let draft = store.create(sessionID: session.uuidString)
        defer { store.delete(draft.id) }
        let ids = (session.uuidString.lowercased(), draft.id.uuidString.lowercased())
        #expect(Self.failure(SyncWorkflowDrafts.undo(sessionId: ids.0, draftId: ids.1)) == .nothingToUndo)
        store.applyUserEdit(draft.id) { $0.name = "Renamed" }
        let record = SyncWorkflowDrafts.record(for: try #require(store.draft(id: draft.id)))
        #expect(record.canUndo == true)
        #expect(Self.failure(SyncWorkflowDrafts.undo(sessionId: UUID().uuidString, draftId: ids.1)) == .draftNotFound)
        #expect(Self.failure(SyncWorkflowDrafts.undo(sessionId: ids.0, draftId: ids.1)) == nil)
        #expect(store.draft(id: draft.id)?.name != "Renamed")
        #expect(SyncManageFeed.needsSignedRequest(.undoWorkflowDraft))
    }

    @Test("saving without a proposal still needs a draft the Mac would save")
    func saveNeedsProposal() {
        let store = WorkflowDraftStore.shared
        let session = UUID()
        let draft = store.create(sessionID: session.uuidString)
        defer { store.delete(draft.id) }
        // No steps: the builder's Add is refused as the Mac's is.
        guard case .failure(.notSaved) = SyncWorkflowDrafts.save(
            sessionId: session.uuidString, draftId: draft.id.uuidString, trigger: false)
        else {
            Issue.record("saved an empty draft")
            return
        }
        guard case .failure(.badRequest) = SyncWorkflowDrafts.save(sessionId: nil, draftId: nil, trigger: false) else {
            Issue.record("took a request with no ids")
            return
        }
    }

    @Test("the builder reads where a draft stands as the Mac's preview does, and tries only what can run")
    func builderPhaseAndTry() throws {
        let store = WorkflowDraftStore.shared
        let session = UUID()
        let draft = store.create(sessionID: session.uuidString)
        defer { store.delete(draft.id) }
        let record = SyncWorkflowDrafts.record(for: try #require(store.draft(id: draft.id)))
        #expect(record.phase == "imagining")
        #expect(record.lastTry == nil)
        #expect(record.steps.isEmpty)
        // Nothing to run yet: refused in the validator's words, and no run started.
        guard case .failure(.invalidInput) = SyncWorkflowDrafts.tryDraft(
            sessionId: session.uuidString, draftId: draft.id.uuidString, input: .object([:]))
        else {
            Issue.record("tried an empty draft")
            return
        }
        #expect(store.draft(id: draft.id)?.testRunIDs.isEmpty == true)
        let stopped = SyncWorkflowDrafts.stopTry(sessionId: session.uuidString, draftId: draft.id.uuidString)
        #expect(Self.failure(stopped) == nil)
        #expect(SyncManageFeed.needsSignedRequest(.tryWorkflowDraft))
        #expect(SyncManageFeed.needsSignedRequest(.stopWorkflowDraftTry))
    }

    @Test("a change to the draft takes its proposal back")
    func changeClearsProposal() throws {
        let store = WorkflowDraftStore.shared
        let draft = store.create(sessionID: UUID().uuidString)
        defer { store.delete(draft.id) }
        store.recordOpenSave(.init(draftID: draft.id, name: "x", version: 1, changelog: "y", updates: nil))
        try store.applyArchitectPatch(draft.id, ops: [.setInfo(name: "Renamed", summary: nil)])
        #expect(store.openSaves[draft.id] == nil)
    }

    @Test("editing an unknown workflow is refused")
    func editUnknown() {
        #expect(
            Self.failure(
                SyncWorkflowDrafts.edit(workflowId: UUID().uuidString, sessionId: UUID().uuidString, fresh: false))
                == .workflowNotFound)
        #expect(
            Self.failure(SyncWorkflowDrafts.edit(workflowId: nil, sessionId: nil, fresh: true))
                == .badRequest("Expected workflowId and sessionId"))
    }

    // MARK: Files with a test

    /// A draft in `session` whose form takes a photo (a file) and a note.
    private static func draftTakingAPhoto(session: UUID) -> WorkflowDraft {
        let store = WorkflowDraftStore.shared
        let draft = store.create(sessionID: session.uuidString)
        let photo: JSONValue = .object(["type": .string("string"), "format": .string("file")])
        store.applyUserEdit(draft.id) {
            $0.definition.inputSchema = WF.object(["photo": photo, "note": WF.string], required: ["photo"])
        }
        return store.draft(id: draft.id) ?? draft
    }

    @Test("a test's files are taken only for its file fields, and only from a device")
    func testFilesForFileFieldsOnly() async {
        let session = UUID()
        let draft = Self.draftTakingAPhoto(session: session)
        defer { WorkflowDraftStore.shared.delete(draft.id) }
        let fields = WorkflowFormFields.fields(fromInputSchema: draft.definition.inputSchema)
        let ref = SyncWorkflowInputs.FileRef(message: "m", blob: "h1")

        let none = await SyncWorkflowInputs.attached(nil, fields: fields, draftId: draft.id, device: "aa11")
        #expect(none == .success([:]))
        let onNote = await SyncWorkflowInputs.attached(["note": ref], fields: fields, draftId: draft.id, device: "aa11")
        #expect(onNote == .failure(.invalidInput("A file was sent for a field that doesn't take one.")))
        let noDevice = await SyncWorkflowInputs.attached(["photo": ref], fields: fields, draftId: draft.id, device: nil)
        #expect(noDevice == .failure(.invalidInput("A file can only come from a device of yours.")))

        var request = SyncDeviceFeedContract.ManageRequest(id: "r1", op: .tryWorkflowDraft, requestedMs: 1)
        request.sessionId = session.uuidString
        request.draftId = draft.id.uuidString
        request.files = ["note": ref]
        #expect(await SyncManageFeed.perform(request, device: "aa11").error == "invalid_input")
        request.draftId = UUID().uuidString
        request.files = ["photo": ref]
        #expect(await SyncManageFeed.perform(request, device: "aa11").error == "draft_not_found")
        #expect(WorkflowDraftStore.shared.draft(id: draft.id)?.testRunIDs.isEmpty == true)
    }

    @Test("a file saved for a test's file field fills it, past the form's own check")
    func savedFileFillsTheField() {
        let session = UUID()
        let draft = Self.draftTakingAPhoto(session: session)
        defer { WorkflowDraftStore.shared.delete(draft.id) }
        let ids = (session.uuidString, draft.id.uuidString)

        // Without the photo the form's own check refuses it.
        guard
            case .failure(.invalidInput(let missing)) = SyncWorkflowDrafts.tryDraft(
                sessionId: ids.0,
                draftId: ids.1,
                input: .object(["note": .string("hi")])
            )
        else {
            Issue.record("tried without its photo")
            return
        }
        #expect(missing == "is required")

        // With it, the form passes and the draft's own state decides (here: no steps yet, refused by the validator).
        let saved = FileManager.default.temporaryDirectory.appendingPathComponent("me.jpg").path
        let result = SyncWorkflowDrafts.tryDraft(
            sessionId: ids.0,
            draftId: ids.1,
            input: .object(["note": .string("hi")]),
            paths: ["photo": saved]
        )
        if case .failure(.invalidInput(let reason)) = result { #expect(reason != "is required") }
        #expect(WorkflowDraftStore.shared.draft(id: draft.id)?.testRunIDs.isEmpty == true)
    }
}
