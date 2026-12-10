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

    // MARK: Mac paths

    @Test("only the home folder, nothing hidden and nothing in Library, is listed")
    func allowedPaths() {
        let home = URL(fileURLWithPath: "/Users/someone")
        #expect(SyncMacFolders.allowed("/Users/someone/Documents/Reports", home: home) != nil)
        #expect(SyncMacFolders.allowed("/Users/someone", home: home) != nil)
        #expect(SyncMacFolders.allowed("/Users/someone/Documents/../..", home: home) == nil)
        #expect(SyncMacFolders.allowed("/Users/someoneelse/Documents", home: home) == nil)
        #expect(SyncMacFolders.allowed("/etc", home: home) == nil)
        #expect(SyncMacFolders.allowed("/Users/someone/.ssh", home: home) == nil)
        #expect(SyncMacFolders.allowed("/Users/someone/Documents/.hidden/x", home: home) == nil)
        #expect(SyncMacFolders.allowed("/Users/someone/Library/Keychains", home: home) == nil)
    }

    @Test("a form takes a path back only when this Mac listed it")
    func listedPathsOnly() throws {
        SyncMacFolders._resetForTesting()
        defer { SyncMacFolders._resetForTesting() }
        let home = SyncMacFolders.home.path
        let fields = [DialogField(key: "dir", label: "Folder", type: .folder)]
        let typed = WorkflowDialogAttention.phoneValues(["dir": .string(home)], fields: fields, prefill: [:])
        #expect(typed["dir"] == nil)

        let places = try SyncMacFolders.list(path: nil).get()
        #expect(places.entries.first?.path == home)
        let picked = WorkflowDialogAttention.phoneValues(["dir": .string(home)], fields: fields, prefill: [:])
        #expect(picked["dir"] == .string(home))

        // Long after it was listed, it isn't taken.
        #expect(!SyncMacFolders.wasListed(home, now: Date().addingTimeInterval(SyncMacFolders.listedFor + 60)))
    }

    @Test("a path listed to one phone is an answer only that phone can give")
    func listedPerDevice() throws {
        SyncMacFolders._resetForTesting()
        defer { SyncMacFolders._resetForTesting() }
        let home = SyncMacFolders.home.path
        _ = try SyncMacFolders.list(path: nil, device: "phone-a").get()
        #expect(SyncMacFolders.wasListed(home, device: "phone-a"))
        #expect(!SyncMacFolders.wasListed(home, device: "phone-b"))
        #expect(!SyncMacFolders.wasListed(home))

        let fields = [DialogField(key: "dir", label: "Folder", type: .folder)]
        let fromB = WorkflowDialogAttention.phoneValues(
            ["dir": .string(home)], fields: fields, prefill: [:], device: "phone-b")
        #expect(fromB["dir"] == nil)
        let fromA = WorkflowDialogAttention.phoneValues(
            ["dir": .string(home)], fields: fields, prefill: [:], device: "phone-a")
        #expect(fromA["dir"] == .string(home))
    }

    @Test("asking for a folder outside the home folder is refused")
    func listOutsideHome() {
        #expect(SyncMacFolders.list(path: "/etc") == .failure(.notAllowed))
        #expect(SyncMacFolders.list(path: "~/Library") == .failure(.notAllowed))
    }
}
