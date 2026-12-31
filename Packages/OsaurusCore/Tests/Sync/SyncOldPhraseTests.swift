//
//  SyncOldPhraseTests.swift
//  OsaurusCoreTests
//
//  A recovery phrase entered for chats whose key was lost, on version 1 and 2,
//  against real cores. No answer deletes anything.
//

import Foundation
import OsaurusRepository
import OsaurusSync
import Testing

@testable import OsaurusCore

@Suite(.serialized)
@MainActor
struct SyncOldPhraseTests {
    private typealias Bed = SyncAccountBed

    /// A core from `folder` with keys of its own, as after a relaunch or, with new keys, a lost Keychain.
    private func open(_ folder: URL, _ keys: MemoryKeyStore) throws -> SyncCore {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return try SyncCore.open(
            dataDirectory: folder, deviceName: "Mac", platform: .macOs, network: localNetworkConfig(),
            allowVersion2: true, keyStore: keys)
    }

    private func temporary(_ body: (URL) async throws -> Void) async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("old-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        try await body(folder)
    }

    @Test
    func theWalletsPhraseIsTakenForTheAccountItMade() throws {
        let master = Data(repeating: 9, count: 32)
        let typed = try MasterKeyMnemonic.mnemonic(forKey: master)
        let first = try SyncWalletLink.phrase(masterKey: master)
        let second = try MasterKeyMnemonic.mnemonic(forKey: SyncWalletLink.rootEntropy(masterKey: master))
        for derived in [first, second] {
            #expect(
                SyncOldPhrase.phrase(typed.joined(separator: " "), account: SyncOldPhrase.account(of: derived)) == derived)
        }
        #expect(SyncOldPhrase.phrase(typed.joined(separator: " "), account: "another") == typed)
        #expect(SyncOldPhrase.phrase(typed.joined(separator: " "), account: nil) == typed)
    }

    @Test
    func lockedChatsOfAVersion1AccountComeBack() async throws {
        try await temporary { folder in
            let before = try open(folder, MemoryKeyStore())
            let scope = try Bed.chat("Trip", in: before)
            let phrase = try before.recoveryPhrase().joined(separator: " ")
            try await before.close()

            let core = try open(folder, MemoryKeyStore())
            #expect(try core.recoveryAvailable())
            // Without the phrase nothing is deleted, and one entered later is still tried.
            try core.dismissLockedDatabases()
            #expect(try core.lockedDatabases().count == 1)
            #expect(try SyncOldPhrase.recover(phrase, linked: nil, core: core) == .restored)
            try await Bed.waitUntil("the chat is back") { try core.conversation(scope: scope)?.messageCount == 1 }
            try await core.close()
        }
    }

    @Test
    func aVersion2PhraseOpensTheOldChatsOnlyAndOnlyWhenAsked() async throws {
        try await temporary { folder in
            let before = try open(folder, MemoryKeyStore())
            let phrase = try Bed.upgrade(before, seed: 31)
            let scope = try Bed.chat("Trip", in: before)
            try await before.close()

            let keys = MemoryKeyStore()
            let core = try open(folder, keys)
            let device = core.deviceKey()
            #expect(try SyncOldPhrase.recover(phrase, linked: nil, core: core) == .opensOldChats)
            #expect(try core.recoveryAvailable(), "nothing changed yet")

            try await core.startOverFromPhrase(phrase: phrase)
            let after = try open(folder, keys)
            #expect(after.deviceKey() != device)
            let chat = try #require(try after.conversation(scope: scope))
            #expect(chat.messageCount == 1 && chat.readOnly)
            try await after.close()
        }
        #expect(SyncOldPhrase.warning(inAccount: true).contains("leaves the account it is in now"))
        #expect(!SyncOldPhrase.warning(inAccount: false).contains("leaves the account it is in now"))
    }
}
