//
//  SyncWayBackTests.swift
//  OsaurusCoreTests
//
//  A Mac signed out of its version 1 account: what each state says, and what
//  the phrase does, against real cores over loopback. Nothing here deletes a
//  chat.
//

import Foundation
import OsaurusSync
import Testing

@testable import OsaurusCore

@Suite(.serialized)
@MainActor
struct SyncWayBackTests {
    private func open(_ name: String) throws -> SyncCore {
        let directory = OsaurusPaths.root().appendingPathComponent(name, isDirectory: true)
            .appendingPathComponent("sync", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var network = localNetworkConfig()
        network.enabled = true
        return try SyncCore.open(
            dataDirectory: directory,
            deviceName: name,
            platform: .windows,
            network: network,
            keyStore: SyncKeyStores.make(dataDirectory: directory)
        )
    }

    private func waitUntil(_ what: String, timeout: TimeInterval = 60, _ condition: () throws -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while (try? condition()) != true {
            guard Date() < deadline else {
                Issue.record("timed out waiting for \(what)")
                throw CancellationError()
            }
            try await Task.sleep(for: .milliseconds(100))
        }
    }

    private func link(_ a: SyncCore, _ b: SyncCore) throws {
        if let address = b.localAddress() { try a.addPeerAddress(address: address) }
        if let address = a.localAddress() { try b.addPeerAddress(address: address) }
    }

    // MARK: - Words

    @Test
    func aSignedOutMacIsSentToThePhraseAndPairingNotToSigningOut() {
        let message = SyncWayBack.message(.untried)
        #expect(message.contains("restore it from your recovery phrase or pair it again"))
        #expect(message.contains("never synced with this account needs pairing even after the phrase"))
        #expect(message.contains("neither brings it back"))
        #expect(!message.localizedCaseInsensitiveContains("sign out"))
        #expect(!message.localizedCaseInsensitiveContains("delete"))
    }

    @Test
    func onlyAMacItsOwnAccountRemovedHearsOfTheLastResortAndWhatItDeletes() {
        let message = SyncWayBack.message(.stillRemoved)
        #expect(message.contains("neither the phrase nor pairing can bring it back"))
        #expect(message.contains("Sign Out and Remove Chats"))
        #expect(message.contains("deletes every chat on this Mac, and chats that are only here are lost"))
    }

    @Test
    func signingOutWarnsOnASignedOutMacAndReadsAsBeforeOnAnyOther() {
        #expect(
            SyncWayBack.removeChatsDescription(removed: true).contains(
                "Chats that are only on this Mac are lost for good."
            )
        )
        #expect(
            SyncWayBack.removeChatsConfirmation(removed: true).contains(
                "try your recovery phrase or pairing this Mac again first"
            )
        )
        #expect(!SyncWayBack.keepChatsDescription(removed: true).contains("Sign Out and Remove Chats"))

        #expect(
            SyncWayBack.removeChatsDescription(removed: false)
                == "Deletes this Mac's copy of every chat and its sync keys. Your other devices keep theirs."
        )
        #expect(!SyncWayBack.removeChatsConfirmation(removed: false).contains("recovery phrase or pairing"))
        #expect(SyncWayBack.keepChatsDescription(removed: false).contains("you can pair it again later"))
    }

    @Test
    func aMacThatIsBackIsToldToPairWhenItKnowsNoOtherDevice() {
        defer { ToastManager.shared.dismissAll() }
        for (knows, expected) in [
            (true, "It syncs with your account again."), (false, "pair this Mac with one of them"),
        ] {
            ToastManager.shared.dismissAll()
            SyncAccountActions.announce(.restored, knowsOtherDevices: knows)
            #expect(
                ToastManager.shared.toasts.contains {
                    $0.title == "This Mac Is Back" && $0.message?.contains(expected) == true
                }
            )
        }
        ToastManager.shared.dismissAll()
        SyncAccountActions.announce(.stillRemoved, knowsOtherDevices: true)
        #expect(ToastManager.shared.toasts.map(\.title) == ["Your Account Removed This Mac"])
    }

    @Test
    func pairingThatCantBringItBackSaysWhy() {
        #expect(SyncStatusModel.unansweredMessage(removed: true, mode: .anywhere) == SyncWayBack.pairingUnanswered)
        #expect(
            SyncStatusModel.unansweredMessage(removed: false, mode: .anywhere)
                == SyncStatusModel.unreachableMessage(mode: .anywhere)
        )
        #expect(
            SyncStatusModel.pairingFailureMessage("this device has been revoked") == SyncWayBack.pairingOtherAccount
        )
        #expect(
            SyncStatusModel.pairingFailureMessage("the code is invalid or expired") != SyncWayBack.pairingOtherAccount
        )
    }

    // MARK: - The phrase

    @Test
    func theWalletsPhraseIsTakenForTheAccountItMade() throws {
        let master = Data(repeating: 9, count: 32)
        let typed = try MasterKeyMnemonic.mnemonic(forKey: master).joined(separator: " ")
        let derived = try SyncWalletLink.phrase(masterKey: master)
        let account = try SyncWalletLink.rootKey(entropy: MasterKeyMnemonic.key(fromMnemonic: derived))
        #expect(SyncWayBack.phrase("  \(typed.uppercased())\n", account: account) == derived.joined(separator: " "))
        #expect(SyncWayBack.phrase(derived.joined(separator: " "), account: account) == derived.joined(separator: " "))
        #expect(SyncWayBack.phrase(typed, account: "another") == typed)
        #expect(SyncWayBack.phrase("not a phrase", account: account) == "not a phrase")
    }

    /// By its own account, with and without a new phrase: no phrase lets it back in, the notice says so, and its chats stay.
    @Test(arguments: [false, true])
    func aMacItsOwnAccountRemovedStaysOutAndKeepsItsChats(newPhrase: Bool) async throws {
        try await ChatHistoryTestStorage.run {
            let mac = try SyncService.shared.open()
            try await mac.resume()
            let pc = try open("pc")
            try link(mac, pc)
            try await SyncTestPairing.pair(mac, into: pc)
            try await waitUntil("one account") { try mac.userKey() == pc.userKey() }
            let notes = try pc.createConversation(title: "Notes", replication: .synced)
            pc.syncNow()
            try await waitUntil("the chat arrives") { try mac.conversation(scope: notes) != nil }
            let model = SyncStatusModel.shared
            model.start()
            let phrase = try mac.recoveryPhrase().joined(separator: " ")

            if newPhrase {
                _ = try pc.revokeAndRotate(devices: [mac.deviceKey()])
            } else {
                try pc.revokeDevice(device: mac.deviceKey())
            }
            pc.syncNow()
            mac.syncNow()
            try await waitUntil("the Mac hears of it") { try SyncWayBack.isRemoved(mac) }
            model.refresh()
            try await waitUntil("the page knows") { model.revoked }
            #expect(model.wayBack == .untried)

            var others = [try MasterKeyMnemonic.mnemonic(forKey: Data(repeating: 7, count: 32)).joined(separator: " ")]
            if newPhrase { others.append(try pc.recoveryPhrase().joined(separator: " ")) }
            let user = try mac.userKey()
            for other in others {
                #expect(throws: SyncWayBack.PhraseError.otherAccount) { try model.recover(phrase: other) }
                #expect(try mac.userKey() == user)
                #expect(model.wayBack == .untried)
            }

            #expect(try model.recover(phrase: phrase) == .stillRemoved)
            #expect(model.wayBack == .stillRemoved)
            #expect(model.revoked)
            try await Task.sleep(for: .milliseconds(500))
            #expect(model.wayBack == .stillRemoved, "a refresh keeps the answer")
            #expect(try mac.conversation(scope: notes)?.title == "Notes")

            // Starting over is still there, and the next notice starts from the beginning.
            try await model.signOut(keepConversations: false)
            try await waitUntil("signed out") { !model.revoked && model.wayBack == .untried }
            try await pc.close()
        }
    }

    /// A Mac in its account reads a phrase as before: it moves to the account the phrase belongs to.
    @Test
    func aMacThatIsntSignedOutStillMovesByPhrase() async throws {
        try await ChatHistoryTestStorage.run {
            let mac = try SyncService.shared.open()
            try await mac.resume()
            let words = try MasterKeyMnemonic.mnemonic(forKey: Data(repeating: 5, count: 32))
            #expect(try SyncStatusModel.shared.recover(phrase: words.joined(separator: " ")) == .restored)
            #expect(try mac.recoveryPhrase() == words)
            // The refresh `recover` starts reads the core in the background: it's done before the core goes.
            let key = mac.deviceKey()
            try await waitUntil("the page read this core") { SyncStatusModel.shared.devices.contains { $0.id == key } }
            try await Task.sleep(for: .milliseconds(300))
        }
    }
}
