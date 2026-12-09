//
//  SyncWorkflowPublishTests.swift
//  OsaurusCoreTests
//
//  The iPhone's Publish (`workflow_publish`): the phone asks, this Mac
//  publishes with its own Osaurus ID. Nothing here reaches the registry.
//

import Foundation
import Testing

@testable import OsaurusCore

@Suite(.serialized)
@MainActor
struct SyncWorkflowPublishTests {

    private static func failure<T>(_ result: Result<T, SyncWorkflowPublish.Failure>) -> SyncWorkflowPublish.Failure? {
        if case .failure(let failure) = result { return failure }
        return nil
    }

    @Test("the Mac says it publishes for the phone, and every publish op needs a signed request")
    func flagsAndSigning() {
        #expect(SyncDeviceFeedContract.features.contains("workflow_publish"))
        for op: SyncDeviceFeedContract.ManageRequest.Op in [
            .workflowPublishForm, .publishWorkflow, .setWorkflowVisibility, .editWorkflowListing, .unpublishWorkflow,
        ] {
            #expect(SyncManageFeed.needsSignedRequest(op))
        }
    }

    @Test("publishWorkflow decodes with its choices")
    func decodes() throws {
        let json = #"""
            {"id":"r1","op":"publishWorkflow","workflowId":"w","visibility":"password","name":"Brief",
             "description":"Morning news","topics":["writing","research"],"version":4,"exampleRunIds":["r9"],
             "sealId":"s","sealed":{"enc":"e","ct":"c"},"requestedMs":1}
            """#
        let request = try JSONDecoder().decode(SyncDeviceFeedContract.ManageRequest.self, from: Data(json.utf8))
        #expect(request.op == .publishWorkflow)
        #expect(request.visibility == "password")
        #expect(request.topics == ["writing", "research"])
        #expect(request.version == 4)
        #expect(request.exampleRunIds == ["r9"])
        #expect(request.sealId == "s")
        #expect(request.description == "Morning news")
    }

    @Test("a request without its workflow, or for one that isn't here, is refused")
    func refusals() async {
        #expect(Self.failure(SyncWorkflowPublish.form(workflowId: nil)) == .badRequest("Expected workflowId"))
        #expect(Self.failure(SyncWorkflowPublish.form(workflowId: UUID().uuidString)) == .workflowNotFound)
        #expect(
            Self.failure(
                await SyncWorkflowPublish.publish(
                    workflowId: UUID().uuidString, visibility: "public", name: nil, summary: nil, topics: nil,
                    version: nil, sealId: nil, sealed: nil))
                == .workflowNotFound)
        #expect(
            Self.failure(
                await SyncWorkflowPublish.setVisibility(
                    workflowId: UUID().uuidString, visibility: "hidden", sealId: nil, sealed: nil))
                == .workflowNotFound)
        #expect(
            Self.failure(
                await SyncWorkflowPublish.editListing(
                    workflowId: UUID().uuidString, name: "x", summary: nil, topics: nil))
                == .workflowNotFound)
        #expect(
            Self.failure(await SyncWorkflowPublish.unpublish(workflowId: nil)) == .badRequest("Expected workflowId"))
    }

    @Test("over the manage feed, the refusals come back as codes the phone knows")
    func feedCodes() async {
        var request = SyncDeviceFeedContract.ManageRequest(id: "r1", op: .workflowPublishForm, requestedMs: 1)
        #expect(await SyncManageFeed.perform(request).error == "bad_request")
        request.workflowId = UUID().uuidString
        #expect(await SyncManageFeed.perform(request).error == "workflow_not_found")
        request.op = .unpublishWorkflow
        #expect(await SyncManageFeed.perform(request).error == "workflow_not_found")
    }

    @Test("an older version than the store's comes back with the version to publish as")
    func versionNotNewer() {
        let result = SyncManageFeed.publishFailure(.versionNotNewer(next: 5))
        #expect(!result.ok)
        #expect(result.error == "version_not_newer")
        #expect(result.data == .object(["nextVersion": .number(5)]))
    }

    @Test("a sealed password opens only for the workflow and key it was sealed for")
    func sealInfoBindsTheWorkflow() throws {
        let recipient = PairingKeyEnvelope.generateRecipientKey()
        let info = SyncWorkflowPublish.sealInfo(sealId: "a", workflowId: "W")
        let sealed = try PairingKeyEnvelope.seal(
            secret: "hunter22", recipientPublicKeyBase64url: recipient.publicKeyBase64url, info: info)
        #expect(try PairingKeyEnvelope.open(sealed, privateKey: recipient.privateKey, info: info) == "hunter22")
        // Ids are compared in lowercase, as the phone may send either.
        let lower = SyncWorkflowPublish.sealInfo(sealId: "A", workflowId: "w")
        #expect(try PairingKeyEnvelope.open(sealed, privateKey: recipient.privateKey, info: lower) == "hunter22")
        let other = SyncWorkflowPublish.sealInfo(sealId: "a", workflowId: "other")
        #expect(throws: (any Error).self) {
            try PairingKeyEnvelope.open(sealed, privateKey: recipient.privateKey, info: other)
        }
        // Not a workflow key's seal: the two can't be swapped.
        let secretInfo = SyncWorkflowSetup.secretSealInfo(sealId: "a", workflowId: "w", key: "password")
        #expect(throws: (any Error).self) {
            try PairingKeyEnvelope.open(sealed, privateKey: recipient.privateKey, info: secretInfo)
        }
    }
}
