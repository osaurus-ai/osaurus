//
//  SyncMoveChatsTests.swift
//  OsaurusCoreTests
//
//  Chats kept from an account this Mac left, against real cores: a moved
//  chat stays the same chat here, what would be lost is asked first, and
//  another device's move doesn't leave two of it.
//

import Foundation
import OsaurusSync
import Testing

@testable import OsaurusCore

@Suite(.serialized)
@MainActor
struct SyncMoveChatsTests {
    private typealias Bed = SyncAccountBed

    /// A chat as the app writes it.
    private func save(_ title: String, _ text: String) throws -> UUID {
        let session = ChatSessionData(
            title: title, turns: [ChatTurnData(role: .user, content: text, createdAt: Date())])
        try SyncConversationStore.shared.saveSession(session)
        return session.id
    }

    /// This Mac out of its account and in a new one it started.
    private func moved(_ seed: UInt8) async throws -> SyncCore {
        try await SyncAccountModel.shared.moveToNewAccount(withoutMain: false)
        let core = try #require(SyncService.shared.core)
        try await core.resume()
        try Bed.upgrade(core, seed: seed)
        return core
    }

    private func waiting(_ core: SyncCore) async throws -> ChatToMove {
        SyncMoveModel.shared.start()
        SyncMoveModel.shared.refresh()
        try await Bed.waitUntil("the chat is listed to move") { SyncMoveModel.shared.chats.count == 1 }
        return try #require(SyncMoveModel.shared.chats.first)
    }

    @Test
    func aMovedChatIsTheSameChatHere() async throws {
        try await ChatHistoryTestStorage.run {
            defer { SyncAccountModel.shared.dismissPhraseAfterLeaving() }
            let mac = try await Bed.mac()
            try Bed.upgrade(mac, seed: 30)
            let id = try save("Trip", "Pack the tent")
            let new = try await moved(31)
            let chat = try await waiting(new)
            #expect(chat.state == .ready(into: nil))
            #expect(SyncMoveModel.movable([chat]).count == 1)
            #expect(SyncMoveModel.shared.hasAccount)

            let result = await SyncMoveModel.shared.move(chat, options: MoveOptions())
            guard case let .moved(scope) = result else {
                Issue.record("it didn't move: \(result)")
                return
            }
            #expect(scope != chat.scope)
            #expect(try new.conversation(scope: scope)?.fromLeftAccount == false)
            #expect(SyncConversationStore.shared.forget(scope: chat.scope) == nil, "the chat goes on, so it isn't deleted")
            #expect(SyncConversationStore.shared.scope(forSession: id) == scope)
            #expect(SyncConversationStore.shared.loadSession(id: id)?.turns.map(\.content) == ["Pack the tent"])
            try await Bed.waitUntil("nothing is left to move") { SyncMoveModel.shared.chats.isEmpty }
        }
    }

    /// Two devices leave with the same chat, and the other one moves it first.
    @Test
    func aChatAnotherDeviceMovedShowsOnce() async throws {
        try await ChatHistoryTestStorage.run {
            defer { SyncAccountModel.shared.dismissPhraseAfterLeaving() }
            let mac = try await Bed.mac()
            try Bed.upgrade(mac, seed: 32)
            let pc = try Bed.Peer("pc")
            try await Bed.add(pc.core, to: mac)
            let id = try save("Trip", "Pack the tent")
            let old = try #require(SyncConversationStore.shared.scope(forSession: id))
            try await Bed.arrives(old, at: pc.core, from: mac)

            try await SyncAccountModel.shared.moveToNewAccount(withoutMain: true)
            let new = try #require(SyncService.shared.core)
            try await new.resume()
            try await pc.core.moveToNewAccount(withoutMain: false)
            try pc.reopen()
            try await pc.core.resume()
            try Bed.upgrade(pc.core, seed: 33)
            try await Bed.add(new, to: pc.core)
            guard case let .moved(scope) = try pc.core.moveChat(scope: old, options: MoveOptions()) else {
                Issue.record("the other device didn't move it")
                return
            }
            try await Bed.arrives(scope, at: new, from: pc.core)

            let all = try new.conversations().filter { SyncConversationMapper.sessionId(of: $0) == id }
            #expect(all.count == 2, "this Mac's own copy is still there to move")
            #expect(SyncConversationStore.onePerChat(all).map(\.scope) == [scope])
            #expect(SyncConversationStore.shared.sessionId(forScope: old) == id)
            #expect(SyncConversationStore.shared.sessionId(forScope: scope) == id)
            #expect(SyncConversationStore.shared.scope(forSession: id) == scope)

            let chat = try await waiting(new)
            // The new account's main device says where it went, so the first try may only ask it.
            var result = await SyncMoveModel.shared.move(chat, options: MoveOptions())
            for _ in 0..<60 where result == .waits {
                #expect(SyncMoveModel.shared.notes[old] != nil, "a chat that waits says why")
                pc.core.syncNow()
                try await Task.sleep(for: .milliseconds(500))
                result = await SyncMoveModel.shared.move(chat, options: MoveOptions())
            }
            #expect(result == .moved(scope: scope), "this Mac's copy goes into the moved chat")
            #expect(SyncConversationStore.shared.loadSession(id: id)?.turns.map(\.content) == ["Pack the tent"])
            try await pc.core.close()
        }
    }

    /// A chat the iPhone started with this Mac names it by its key, which leaving changes.
    @Test
    func thisMacStillRunsTheChatsItRanBefore() async throws {
        try await ChatHistoryTestStorage.run {
            defer { SyncAccountModel.shared.dismissPhraseAfterLeaving() }
            let mac = try await Bed.mac()
            try Bed.upgrade(mac, seed: 34)
            let before = mac.deviceKey()
            let id = UUID()
            var session = ChatSessionData(
                id: id, title: "From the iPhone", turns: [ChatTurnData(role: .user, content: "Hi", createdAt: Date())])
            session.hostDevice = before
            try SyncConversationStore.shared.saveSession(session)

            let new = try await moved(35)
            #expect(new.deviceKey() != before)
            #expect(SyncConversationStore.shared.loadSession(id: id)?.hostDevice == new.deviceKey(), "the kept copy too")
            let chat = try await waiting(new)
            guard case let .moved(scope) = await SyncMoveModel.shared.move(chat, options: MoveOptions()) else {
                Issue.record("it didn't move")
                return
            }
            try await Bed.waitUntil("the other devices see it under this Mac") {
                try new.conversation(scope: scope)?.tag(SyncConversationMapper.TagKey.hostDevice) == new.deviceKey()
            }
        }
    }

    @Test
    func whatWouldBeLostIsAskedWithItsCount() throws {
        func blocked(
            main: Bool = false, arriving: Bool = false, deleted: Bool = false, resume: Bool = false, files: UInt32 = 0,
            unreadable: UInt32 = 0, differing: UInt32 = 0, readers: [String] = [], refused: String? = nil
        ) -> MoveOutcome {
            .blocked(
                needsMainDevice: main, arriving: arriving, deleted: deleted, canResume: resume, files: files,
                unreadable: unreadable, differing: differing, readers: readers, refused: refused)
        }
        func ask(_ outcome: MoveOutcome, _ asked: MoveOptions = MoveOptions()) -> SyncMoveQuestion? {
            SyncMoveQuestion(outcome, title: "Trip", asked: asked) { _ in "Bob" }
        }

        let missing = try #require(ask(blocked(files: 2, unreadable: 3)))
        #expect(missing.message.contains("2") && missing.message.contains("3"))
        #expect(missing.agreed.withoutMissing && !missing.agreed.keepTheirs && missing.agreed.shownTo.isEmpty)

        let differing = try #require(ask(blocked(differing: 4), missing.agreed))
        #expect(differing.message.contains("4"))
        #expect(differing.agreed.keepTheirs && differing.agreed.withoutMissing, "what was agreed to before stays")

        let readers = try #require(ask(blocked(readers: ["u:bob"])))
        #expect(readers.message.contains("Bob"))
        #expect(readers.agreed.shownTo == ["u:bob"])
        #expect(!readers.agreed.withoutMissing && !readers.agreed.keepTheirs)

        #expect(try #require(ask(blocked(deleted: true))).agreed.startAgain)
        #expect(try #require(ask(blocked(resume: true))).agreed.insteadOfResuming)

        // These wait: there is nothing to agree to.
        for outcome in [blocked(main: true), blocked(arriving: true), blocked(refused: "busy")] {
            #expect(ask(outcome) == nil)
            #expect(SyncMoveQuestion.note(outcome) != nil)
        }
        #expect(ask(.moved(scope: "x")) == nil)
    }

    @Test
    func theFirstTryAgreesToNothing() {
        let options = MoveOptions()
        #expect(!options.withoutMissing && !options.keepTheirs && !options.startAgain && !options.insteadOfResuming)
        #expect(options.shownTo.isEmpty)
    }

    @Test
    func whoWroteAMovedMessageIsALabelNotItsAuthor() {
        let badges = DispatchEnvelope.badges(for: nil, author: nil, movedFrom: "Bob")
        #expect(badges.count == 1)
        #expect(badges.first?.label.contains("Bob") == true)
        #expect(DispatchEnvelope.badges(for: nil, author: nil, movedFrom: "").count == 1, "no name is known")
        #expect(DispatchEnvelope.badges(for: nil, author: nil).isEmpty)
    }
}
