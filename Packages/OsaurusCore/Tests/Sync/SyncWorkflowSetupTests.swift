//
//  SyncWorkflowSetupTests.swift
//  OsaurusCoreTests
//
//  Setting a saved workflow's models from the iPhone (`workflow_setup`): only from a signed request, and refused
//  for a workflow or slot this Mac doesn't have.
//

import Foundation
import Testing

@testable import OsaurusCore

@Suite(.serialized)
@MainActor
struct SyncWorkflowSetupTests {

    private static func failure<T>(_ result: Result<T, SyncWorkflowSetup.Failure>) -> SyncWorkflowSetup.Failure? {
        if case .failure(let failure) = result { return failure }
        return nil
    }

    @Test("the Mac says it sets workflows up, and both ops need a signed request")
    func flagsAndSigning() {
        #expect(SyncDeviceFeedContract.features.contains("workflow_setup"))
        #expect(SyncManageFeed.needsSignedRequest(.workflowModelChoices))
        #expect(SyncManageFeed.needsSignedRequest(.setWorkflowModel))
        #expect(SyncManageFeed.needsSignedRequest(.workflowSecretSealKey))
        #expect(SyncManageFeed.needsSignedRequest(.setWorkflowSecret))
    }

    @Test("a request without its workflow or slot, or for one that isn't here, is refused")
    func refusals() {
        #expect(
            Self.failure(SyncWorkflowSetup.setModel(workflowId: nil, slot: "main", model: nil))
                == .badRequest("Expected workflowId, or sessionId and draftId"))
        #expect(
            Self.failure(SyncWorkflowSetup.setModel(workflowId: UUID().uuidString, slot: nil, model: nil))
                == .workflowNotFound)
        #expect(
            Self.failure(SyncWorkflowSetup.setModel(workflowId: UUID().uuidString, slot: "main", model: "x"))
                == .workflowNotFound)
        #expect(
            Self.failure(SyncWorkflowSetup.modelChoices(workflowId: UUID().uuidString, slot: "main"))
                == .workflowNotFound)
    }

    @Test("a key is refused without its workflow, or with no one-use key to open it")
    func secretRefusals() async {
        #expect(
            Self.failure(SyncWorkflowSetup.secretSealKey(workflowId: nil, key: "API_KEY"))
                == .badRequest("Expected workflowId, or sessionId and draftId"))
        #expect(
            Self.failure(SyncWorkflowSetup.secretSealKey(workflowId: UUID().uuidString, key: "API_KEY"))
                == .workflowNotFound)
        #expect(
            Self.failure(
                await SyncWorkflowSetup.setSecret(
                    workflowId: UUID().uuidString, key: "API_KEY", sealId: UUID().uuidString,
                    sealed: .init(enc: "", ct: "")))
                == .workflowNotFound)
    }

    @Test("a sealed key opens only for the key and workflow it was sealed for")
    func sealInfoBindsTheKey() throws {
        let recipient = PairingKeyEnvelope.generateRecipientKey()
        let info = SyncWorkflowSetup.secretSealInfo(sealId: "a", workflowId: "w", key: "API_KEY")
        let sealed = try PairingKeyEnvelope.seal(
            secret: "sk-test", recipientPublicKeyBase64url: recipient.publicKeyBase64url, info: info)
        #expect(try PairingKeyEnvelope.open(sealed, privateKey: recipient.privateKey, info: info) == "sk-test")
        let other = SyncWorkflowSetup.secretSealInfo(sealId: "a", workflowId: "w", key: "OTHER_KEY")
        #expect(throws: (any Error).self) {
            try PairingKeyEnvelope.open(sealed, privateKey: recipient.privateKey, info: other)
        }
    }

    @Test("a draft's setup is refused for a draft that isn't here")
    func draftRefusals() {
        let ids = (UUID().uuidString, UUID().uuidString)
        if case .failure(let failure) = SyncWorkflowSetup.draftSetup(sessionId: ids.0, draftId: ids.1) {
            #expect(failure == .draftNotFound)
        } else {
            Issue.record("expected a refusal")
        }
        #expect(
            Self.failure(
                SyncWorkflowSetup.setModel(workflowId: nil, sessionId: ids.0, draftId: ids.1, slot: "main", model: nil))
                == .draftNotFound)
        #expect(SyncManageFeed.needsSignedRequest(.workflowDraftSetup))
    }
}
