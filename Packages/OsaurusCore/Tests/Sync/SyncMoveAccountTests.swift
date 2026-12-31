//
//  SyncMoveAccountTests.swift
//  OsaurusCoreTests
//
//  Moving this Mac to a new account, against real cores: asked twice where
//  the old one loses its main device, chats kept, and the new account's
//  phrase never the old one's, whatever wallet this Mac has.
//

import Foundation
import OsaurusSync
import Testing

@testable import OsaurusCore

@Suite(.serialized)
@MainActor
struct SyncMoveAccountTests {
    private typealias Bed = SyncAccountBed

    @Test
    func theMainDeviceMovesOnlyWhenAskedTwiceAndKeepsItsChats() async throws {
        try await ChatHistoryTestStorage.run {
            let account = SyncAccountModel.shared
            defer { account.dismissPhraseAfterLeaving() }
            let mac = try await Bed.mac()
            let oldPhrase = try Bed.upgrade(mac, seed: 20)
            let pc = try Bed.Peer("pc")
            try await Bed.add(pc.core, to: mac)
            let scope = try Bed.chat("Trip", in: mac)
            try await Bed.arrives(scope, at: pc.core, from: mac)
            SyncWalletLink.record(userKey: try mac.userKey())
            let key = mac.deviceKey()

            do {
                try await account.moveToNewAccount(withoutMain: false)
                Issue.record("the main device left without asking")
            } catch {
                #expect((error as? SyncError)?.code == SyncErrorCode.mainDeviceCantLeave)
            }
            let refused = try #require(SyncService.shared.core)
            #expect(refused.deviceKey() == key)
            #expect(try refused.accountStatus().standing == .active)
            #expect(try refused.leftAccounts().isEmpty)
            #expect(account.phraseAfterLeaving.isEmpty)

            try await account.moveToNewAccount(withoutMain: true)
            let moved = try #require(SyncService.shared.core)
            #expect(moved.deviceKey() != key)
            #expect(try moved.accountVersion() == 1)
            #expect(try moved.conversation(scope: scope)?.readOnly == true)
            #expect(try moved.conversation(scope: scope)?.messageCount == 1)
            #expect(account.phraseAfterLeaving.count == 24)
            #expect(account.phraseAfterLeaving.joined(separator: " ") != oldPhrase)
            #expect(!SyncConfigurationStore.load().walletLinked, "the wallet's phrase isn't this identity's")
            let left = try moved.leftAccounts()
            #expect(left.map(\.device) == [key])
            #expect(left.first?.others.map(\.device) == [pc.key])

            // The Devices page offers to start an account or to join one.
            account.refresh()
            try await Bed.waitUntil("the page knows it's in no account") { !account.leftAccounts.isEmpty && account.isAlone }
            #expect(account.card == .newAccount(canStart: account.isOffered))
            try await pc.core.close()
        }
    }

    /// The wallet derives one root, so an account started from it again would have the phrase that leaked.
    @Test
    func theNewAccountHasAnotherPhraseEvenWithTheSameWallet() async throws {
        try await ChatHistoryTestStorage.run {
            let account = SyncAccountModel.shared
            defer { account.dismissPhraseAfterLeaving() }
            let wallet = Data((0..<32).map { UInt8($0) &+ 7 })
            let mac = try await Bed.mac()
            let first = try await SyncVersion2.rootEntropy(for: mac) { wallet }
            #expect(first.source == .wallet)
            _ = try mac.upgradeAccount(rootEntropy: first.entropy, devices: [])
            let oldPhrase = try mac.recoveryPhrase()
            let oldUser = try mac.userKey()
            try mac.confirmPhraseSaved()

            // Alone in the account, so there is nothing to ask twice.
            try await account.moveToNewAccount(withoutMain: false)
            let moved = try #require(SyncService.shared.core)
            let second = try await SyncVersion2.rootEntropy(for: moved) {
                Issue.record("the wallet was asked for")
                return wallet
            }
            #expect(second.source == .random)
            #expect(second.entropy != first.entropy)
            _ = try moved.upgradeAccount(rootEntropy: second.entropy, devices: [])
            #expect(try moved.recoveryPhrase() != oldPhrase)
            #expect(try moved.userKey() != oldUser)
            #expect(try moved.accountStatus().standing == .active)
        }
    }

    @Test
    func aMovedMacJoinsAnAccountAnotherDeviceStarted() async throws {
        try await ChatHistoryTestStorage.run {
            let account = SyncAccountModel.shared
            defer { account.dismissPhraseAfterLeaving() }
            let mac = try await Bed.mac()
            try Bed.upgrade(mac, seed: 21)
            let scope = try Bed.chat("Trip", in: mac)
            try await account.moveToNewAccount(withoutMain: false)
            let moved = try #require(SyncService.shared.core)
            try await moved.resume()

            let pc = try Bed.Peer("pc")
            try Bed.upgrade(pc.core, seed: 22)
            try await Bed.add(moved, to: pc.core)
            account.refresh()
            try await Bed.waitUntil("the Mac is a member there") { account.isMember }
            #expect(account.card == .hidden)
            #expect(try moved.conversation(scope: scope)?.fromLeftAccount == true)
            #expect(try pc.core.conversation(scope: scope) == nil, "nothing moves by itself")
            try await pc.core.close()
        }
    }

    @Test
    func theCardForAMacInNoAccount() {
        func card(offered: Bool, alone: Bool, version: UInt32 = 1) -> SyncVersion2.Card {
            SyncVersion2.card(
                offered: offered, isOpen: true, revoked: false, needsReset: false, accountVersion: version, blockers: [],
                holdsUnsavedPhrase: false, revealed: [], leftAccount: true, isAlone: alone)
        }
        #expect(card(offered: true, alone: true) == .newAccount(canStart: true))
        #expect(card(offered: false, alone: true) == .newAccount(canStart: false))
        #expect(card(offered: true, alone: false) == .ready, "in a version 1 account with others, the usual upgrade")
        #expect(card(offered: true, alone: true, version: 2) == .hidden)
    }
}
