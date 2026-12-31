//
//  SyncLeaveAccountTests.swift
//  OsaurusCoreTests
//
//  Leaving a version 2 account from this Mac, against real cores: the others
//  hear of it, a Mac nobody hears still leaves with its chats, the main
//  device with others is refused, and what a removal says about chats it
//  couldn't reach.
//

import Foundation
import OsaurusSync
import Testing

@testable import OsaurusCore

@Suite(.serialized)
@MainActor
struct SyncLeaveAccountTests {
    private typealias Bed = SyncAccountBed

    @Test
    func leavingTellsTheOthersAndKeepsTheChats() async throws {
        try await ChatHistoryTestStorage.run {
            let account = SyncAccountModel.shared
            defer { account.dismissPhraseAfterLeaving() }
            let mac = try await Bed.mac()
            let pc = try Bed.Peer("pc")
            try Bed.upgrade(pc.core, seed: 90)
            try await Bed.add(mac, to: pc.core)
            let scope = try Bed.chat("Trip", in: pc.core)
            try await Bed.arrives(scope, at: mac, from: pc.core)
            account.refresh()
            try await Bed.waitUntil("the Mac is a member") { account.isMember }
            #expect(!account.isMainDevice)

            let key = mac.deviceKey()
            try await account.leaveAccount(wait: .seconds(60))
            let core = try #require(SyncService.shared.core)
            #expect(core.deviceKey() != key)
            #expect(try core.accountVersion() == 1)
            #expect(try core.conversation(scope: scope)?.readOnly == true)
            #expect(try core.conversation(scope: scope)?.messageCount == 1)
            #expect(account.phraseAfterLeaving.count == 24)
            #expect(!account.leftUnheard)
            try await Bed.waitUntil("the PC lists it as left") {
                try pc.core.accountStatus().members.first { $0.device == key }?.standing == .left
            }
            try await pc.core.close()
        }
    }

    @Test
    func leavingWithNobodyInReachStillKeepsTheChatsAndSaysSo() async throws {
        try await ChatHistoryTestStorage.run {
            let account = SyncAccountModel.shared
            defer { account.dismissPhraseAfterLeaving() }
            let mac = try await Bed.mac()
            let pc = try Bed.Peer("pc")
            try Bed.upgrade(pc.core, seed: 91)
            try await Bed.add(mac, to: pc.core)
            let scope = try Bed.chat("Trip", in: pc.core)
            try await Bed.arrives(scope, at: mac, from: pc.core)
            try await pc.core.close()

            try await account.leaveAccount(wait: .seconds(2))
            let core = try #require(SyncService.shared.core)
            #expect(try core.accountVersion() == 1)
            #expect(try core.conversation(scope: scope)?.messageCount == 1)
            #expect(account.leftUnheard)
            #expect(account.phraseAfterLeaving.count == 24)
        }
    }

    @Test
    func theMainDeviceOfAnAccountWithOthersStays() async throws {
        try await ChatHistoryTestStorage.run {
            let account = SyncAccountModel.shared
            defer { account.dismissPhraseAfterLeaving() }
            let mac = try await Bed.mac()
            try Bed.upgrade(mac, seed: 92)
            let pc = try Bed.Peer("pc")
            try await Bed.add(pc.core, to: mac)
            account.refresh()
            try await Bed.waitUntil("the Mac is the main device") { account.isMainDevice }

            let key = mac.deviceKey()
            do {
                try await account.leaveAccount(wait: .seconds(2))
                Issue.record("the main device left")
            } catch {
                #expect((error as? SyncError)?.code == SyncErrorCode.mainDeviceCantLeave)
            }
            let core = try #require(SyncService.shared.core)
            #expect(core === mac, "nothing was closed")
            #expect(core.deviceKey() == key)
            #expect(try core.accountStatus().standing == .active)
            #expect(account.phraseAfterLeaving.isEmpty)

            // Alone in the account, it may leave.
            _ = try core.removeDevices(devices: [pc.key])
            try await account.leaveAccount(wait: .seconds(2))
            #expect(try SyncService.shared.core?.accountVersion() == 1)
            try await pc.core.close()
        }
    }

    @Test
    func aRemovalThatReachedEveryChatSaysNothing() async throws {
        try await ChatHistoryTestStorage.run {
            let account = SyncAccountModel.shared
            let mac = try await Bed.mac()
            try Bed.upgrade(mac, seed: 93)
            let pc = try Bed.Peer("pc")
            try await Bed.add(pc.core, to: mac)
            let scope = try Bed.chat("Trip", in: mac)
            try await Bed.arrives(scope, at: pc.core, from: mac)
            let device = try #require(try mac.devices().first { $0.id == pc.key })
            let left = try await SyncStatusModel.shared.remove([device])
            #expect(left.isEmpty)
            account.removalLeft(left)
            #expect(account.chatsNotReached.isEmpty)

            // As the core would give them: by title, or as untitled when this Mac has none.
            account.removalLeft([scope, "unknown"])
            #expect(account.chatsNotReached == ["Trip", "An untitled chat"])
            #expect(SyncChatsNotReachedNotice.message(account.chatsNotReached).contains("Trip and An untitled chat"))
            account.dismissChatsNotReached()
            #expect(account.chatsNotReached.isEmpty)
            try await pc.core.close()
        }
    }
}
