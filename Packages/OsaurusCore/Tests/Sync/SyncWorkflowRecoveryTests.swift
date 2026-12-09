//
//  SyncWorkflowRecoveryTests.swift
//  OsaurusCoreTests
//
//  Recovering a failed run from the iPhone (`workflow_recovery`): Retry from Failed Step only from a signed request,
//  and Ask Osaurus to Fix It refused for a run this Mac doesn't have.
//

import Foundation
import Testing

@testable import OsaurusCore

@Suite(.serialized)
@MainActor
struct SyncWorkflowRecoveryTests {

    @Test("the Mac says it recovers runs, and Retry needs a signed request")
    func flagsAndSigning() {
        #expect(SyncDeviceFeedContract.features.contains("workflow_recovery"))
        #expect(SyncManageFeed.needsSignedRequest(.retryWorkflowRun))
    }

    @Test("Fix It for a run that isn't here is refused before anything opens")
    func fixUnknownRun() {
        let result = SyncWorkflowDrafts.edit(
            workflowId: UUID().uuidString, sessionId: UUID().uuidString, fresh: true,
            repairRunId: UUID().uuidString)
        // The workflow is checked first: unknown here too.
        if case .failure(let failure) = result {
            #expect(failure == .workflowNotFound)
        } else {
            Issue.record("expected a refusal")
        }
    }
}
