//
//  SyncWorkflowCancelTests.swift
//  OsaurusCoreTests
//
//  The iPhone's Stop on a workflow run page: `cancelWorkflowRun` (SYNC_MOBILE_CONTRACT §5.4).
//

import Foundation
import Testing

@testable import OsaurusCore

@Suite("Workflow run cancel over Sync")
struct SyncWorkflowCancelTests {
    @Test("the Mac says it stops runs from the phone")
    func flag() {
        #expect(SyncDeviceFeedContract.features.contains("workflow_cancel"))
    }

    @Test("cancelWorkflowRun decodes with its runId")
    func decodes() throws {
        let json = #"{"id":"r1","op":"cancelWorkflowRun","runId":"abc","requestedMs":1}"#
        let request = try JSONDecoder().decode(SyncDeviceFeedContract.ManageRequest.self, from: Data(json.utf8))
        #expect(request.op == .cancelWorkflowRun)
        #expect(request.runId == "abc")
    }

    @Test("stopping a run needs a request the user's own device signed, as starting one does")
    func needsSigned() {
        #expect(SyncManageFeed.needsSignedRequest(.cancelWorkflowRun))
        #expect(SyncManageFeed.needsSignedRequest(.runWorkflow))
        #expect(!SyncManageFeed.needsSignedRequest(.cancelCallback))
    }

    @Test("without a run id, or for a run the Mac doesn't have, nothing is stopped")
    @MainActor
    func refused() async {
        var request = SyncDeviceFeedContract.ManageRequest(id: "r1", op: .cancelWorkflowRun, requestedMs: 1)
        var result = await SyncManageFeed.perform(request)
        #expect(result.error == "bad_request")

        request.runId = UUID().uuidString
        result = await SyncManageFeed.perform(request)
        #expect(result.error == "run_not_found")
    }
}
