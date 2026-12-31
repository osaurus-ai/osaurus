//
//  SyncUpdateNoticeTests.swift
//  OsaurusCoreTests
//

import OsaurusSync
import Testing

@testable import OsaurusCore

struct SyncUpdateNoticeTests {
    @Test
    func everybodyIsNamedAndStrangersOnce() {
        let names = SyncUpdateNotice.names(["mac", "x", "pc", "y"]) { ["mac": "Mac Studio", "pc": "Office PC"][$0] }
        #expect(names == ["Mac Studio", "Office PC", "someone you share a chat with"])
        #expect(SyncUpdateNotice.message(names).contains("Mac Studio, Office PC, and someone you share a chat with"))
        #expect(SyncUpdateNotice.afterRecovery([]) == nil)
        #expect(SyncUpdateNotice.afterRecovery(["Bob"])?.contains("on Bob") == true)
    }

    /// Storage offers no Reset for sync in any case; these kinds also get the update.
    @Test
    func onlyAVersionProblemOffersTheUpdate() {
        let newer = SyncError.NewerDatabase(code: SyncErrorCode.newerDatabase, detail: "")
        let corrupt = SyncError.Corrupt(code: SyncErrorCode.corrupt, detail: "")
        #expect(newer.openIssueKind(afterNewerBuild: false) == .forwardVersion)
        #expect(corrupt.openIssueKind(afterNewerBuild: false) != .forwardVersion)
        #expect(corrupt.openIssueKind(afterNewerBuild: true) == .forwardVersion)
        #expect(!StorageRecoveryService.Store.sync.offersReset)
    }
}
