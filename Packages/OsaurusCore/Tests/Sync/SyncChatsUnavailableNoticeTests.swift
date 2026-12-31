//
//  SyncChatsUnavailableNoticeTests.swift
//  OsaurusCoreTests
//
//  The chat sidebar says why the chats aren't there when the sync store
//  didn't open or a database waits for its recovery phrase.
//

import Testing

@testable import OsaurusCore

@MainActor
struct SyncChatsUnavailableNoticeTests {
    @Test
    func noProblemShowsNothing() {
        #expect(SyncChatsUnavailableNotice.problem(openError: nil, waitingDatabases: 0) == nil)
    }

    @Test
    func aFailedOpenShowsEvenWithDatabasesWaiting() {
        #expect(SyncChatsUnavailableNotice.problem(openError: "locked", waitingDatabases: 0) == .notOpened)
        #expect(SyncChatsUnavailableNotice.problem(openError: "locked", waitingDatabases: 2) == .notOpened)
    }

    @Test
    func chatsFromANewerVersionAskForTheUpdate() {
        #expect(
            SyncChatsUnavailableNotice.problem(openError: "newer", needsUpdate: true, waitingDatabases: 1) == .needsUpdate)
        #expect(SyncChatsUnavailableNotice.problem(openError: nil, needsUpdate: true, waitingDatabases: 0) == nil)
    }

    @Test
    func aDatabaseWaitingForItsPhraseShows() {
        #expect(SyncChatsUnavailableNotice.problem(openError: nil, waitingDatabases: 1) == .setAside)
    }
}
