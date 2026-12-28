//
//  SyncFinishChatsTests.swift
//  OsaurusCoreTests
//
//  A chat that reaches the new main device only after a recovery, against
//  real cores: the page lists it, a wrong phrase changes nothing, and the
//  right one finishes it.
//

import Foundation
import OsaurusRepository
import OsaurusSync
import Testing

@testable import OsaurusCore

@Suite(.serialized)
@MainActor
struct SyncFinishChatsTests {
    private typealias Bed = SyncAccountBed

    /// The tablet has a chat from the lost PC that the laptop never got. The laptop becomes the main device without the
    /// PC, then the tablet brings the chat.
    @Test
    func aChatThatComesInAfterARecoveryIsFinishedWithThePhrase() async throws {
        try await ChatHistoryTestStorage.run {
            let pc = try Bed.Peer("pc")
            let laptop = try Bed.Peer("laptop", platform: .macOs)
            let tablet = try Bed.Peer("tablet", platform: .ios)
            let phrase = try Bed.upgrade(pc.core, seed: 91)
            try await Bed.add(laptop.core, to: pc.core)
            try await Bed.add(tablet.core, to: pc.core)
            try await Bed.waitUntil("the laptop lists the tablet") {
                try laptop.core.accountStatus().members.contains { $0.device == tablet.key }
            }
            try await laptop.core.close()
            try laptop.reopen(online: false)
            let scope = try Bed.chat("Late", in: pc.core)
            try await Bed.arrives(scope, at: tablet.core, from: pc.core)
            try await pc.core.close()

            let options = try laptop.core.checkpointOptions()
            _ = try laptop.core.makeMainDevice(
                phrase: phrase, options: options.id, keep: [laptop.key, tablet.key], peopleOut: [], rejoin: [])
            #expect(SyncFinishChats.chats(laptop.core).isEmpty)
            try await laptop.core.close()
            try laptop.reopen()
            try Bed.link(laptop.core, tablet.core)
            try await Bed.arrives(scope, at: laptop.core, from: tablet.core)
            try await Bed.waitUntil("it is listed") { SyncFinishChats.chats(laptop.core).map(\.scope) == [scope] }
            let chats = SyncFinishChats.chats(laptop.core)
            #expect(SyncFinishChats.names(chats) == "Late", "only this account is in it")
            #expect(SyncFinishChats.chats(tablet.core).isEmpty, "only the main device has any")

            let strange = try MasterKeyMnemonic.mnemonic(forKey: Data(repeating: 7, count: 32)).joined(separator: " ")
            let wrong = await SyncFinishChats.finish(phrase: strange, core: laptop.core)
            #expect(wrong == .failed(SyncAccountPhrase.wrong))
            #expect(SyncFinishChats.chats(laptop.core).count == 1)

            let done = await SyncFinishChats.finish(phrase: phrase, core: laptop.core)
            #expect(done == .done(leftAsTheyWere: []))
            #expect(SyncFinishChats.chats(laptop.core).isEmpty)
            #expect(try laptop.core.conversation(scope: scope)?.messageCount == 1)
            try await laptop.core.close()
            try await tablet.core.close()
        }
    }

    @Test
    func theNoticeNamesWhoElseIsInAChat() {
        let chats = [
            SyncFinishChats.Chat(scope: "a", title: "Trip", people: ["u:0123456789"]),
            SyncFinishChats.Chat(scope: "b", title: "Notes", people: []),
        ]
        #expect(SyncFinishChats.names(chats) == "Trip (with someone else (01234567)); Notes")
    }
}
