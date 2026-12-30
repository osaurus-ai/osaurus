//
//  AgentModeFreshStartTests.swift
//
//  Starting fresh in a real chat, with a scripted model.
//

import Foundation
import Testing

@testable import OsaurusCore

@Suite(.serialized, .timeLimit(.minutes(2)))
@MainActor
struct AgentModeFreshStartTests {
    private func history(_ request: ChatCompletionRequest) -> [String] {
        request.messages.filter { $0.role != "system" }.compactMap(\.content)
    }

    @Test func aSavedTopicLeavesTheContextAndTheChatShowsItsRow() async throws {
        try await AgentModeChat.run { window in
            let session = window.session
            let engine = ScriptedChatEngine()
            #expect(!session.canStartFresh)
            try await AgentModeChat.send(["The dentist is Dr. Vale.", "The boat is Peregrine."], to: session, engine: engine)
            #expect(session.canStartFresh)
            session.saveAsTopic()
            #expect(!session.canStartFresh, "nothing has come since")
            #expect(session.turns.count == 4, "the transcript keeps every turn")
            let fold = try #require(session.homeThread?.folds.first)
            #expect(fold.coveredTurnIDs == session.turns.map(\.id) && fold.isSaving == true)
            session.rebuildVisibleBlocks()
            #expect(session.visibleBlocks.map(\.kind) == [
                .foldedTopic(title: "The dentist is Dr. Vale.", messages: 4, isSaving: true)
            ])

            try await AgentModeChat.send(["What is new?", "And now?"], to: session, engine: engine)
            let requests = await engine.requests
            let first = history(requests[2])
            #expect(first.count == 2 && first[0].hasPrefix("[Folded topic F1") && first[1].hasSuffix("What is new?"))
            #expect(!first.joined().contains("Peregrine"))
            #expect(Array(history(requests[3]).prefix(2)) == first)

            // Memory never reads turns from both sides of it together.
            try await AgentModeChat.wait("the turns") {
                try MemoryDatabase.shared.loadTranscriptForConversation(conversationId: try #require(session.sessionId).uuidString)
                    .count == 8
            }
            let rows = try MemoryDatabase.shared.loadTranscriptForConversation(
                conversationId: try #require(session.sessionId).uuidString)
            let sources = try MemoryDatabase.shared.sources(of: .transcript, items: rows.map { String($0.id) })
            #expect(rows.map { sources[String($0.id)]?.first?.segment } == [0, 0, 0, 0, 1, 1, 1, 1])
        }
    }

    @Test func itWaitsForTheReply() async throws {
        try await AgentModeChat.run { window in
            let session = window.session
            var tried = false
            let engine = ScriptedChatEngine()
            try await AgentModeChat.send(["Hello."], to: session, engine: engine)
            session.send("Again.")
            for _ in 0..<400 where !session.isStreaming { try await Task.sleep(for: .milliseconds(1)) }
            if session.isStreaming {
                tried = true
                #expect(!session.canStartFresh)
                session.saveAsTopic()
                #expect(session.homeThread?.folds.isEmpty == true)
            }
            await session.currentSendTaskForTesting?.value
            #expect(tried)
        }
    }

    @Test func routerModeHasNone() async throws {
        try await AgentModeChat.run(.router) { window in
            let session = window.session
            try await AgentModeChat.send(["Hello there."], to: session, engine: ScriptedChatEngine())
            #expect(!session.canStartFresh)
            session.saveAsTopic()
            #expect(session.homeThread == nil && TopicActions(window) == nil)
            #expect(!FileManager.default.fileExists(atPath: OsaurusPaths.orchestratorFoldsDirectory().path))
        }
    }

    @Test func discardedTurnsAreGoneFromTheChatMemoryAndNotes() async throws {
        try await AgentModeChat.run { window in
            let session = window.session
            let id = try #require(session.sessionId)
            let engine = ScriptedChatEngine { _, step in
                step == 2 ? .call("working_notes", #"{"action": "add", "text": "The boat is Peregrine."}"#) : nil
            }
            func rows() throws -> Int {
                try MemoryDatabase.shared.loadTranscriptForConversation(conversationId: id.uuidString).count
            }
            try await AgentModeChat.send(["The dentist is Dr. Vale.", "The boat is Peregrine."], to: session, engine: engine)
            try await AgentModeChat.wait("the turns") { try rows() == 4 }
            let users = AgentModeChat.userTurns(session)
            try MemoryDatabase.shared.insertPinnedFact(
                PinnedFact(agentId: Agent.defaultId.uuidString, content: "The user's boat is named Peregrine."))
            let fact = try #require(try MemoryDatabase.shared.loadPinnedFacts(agentId: Agent.defaultId.uuidString).first)
            try MemoryDatabase.shared.recordSources(
                [MemorySource(conversation: id, turn: users[1])], of: .fact, item: fact.id)

            session.discardUnfiled()
            #expect(session.turns.isEmpty && !session.canStartFresh)
            await session.removal?.value
            #expect(try rows() == 0)
            #expect(try MemoryDatabase.shared.loadPinnedFacts(agentId: Agent.defaultId.uuidString).isEmpty)
            #expect(OrchestratorNotes.read().isEmpty)
            #expect(CapabilityIndexStore.notes() == nil, "the prompt has no copy")
            try await AgentModeChat.wait("the stored chat") { ChatSessionStore.load(id: id)?.turns.isEmpty == true }

            try await AgentModeChat.send(["What is new?"], to: session, engine: engine)
            let last = try #require(await engine.requests.last)
            #expect(!last.messages.compactMap(\.content).joined().contains("Peregrine"))
            #expect(session.turns.count == 2)
        }
    }

    @Test func onlyADiscardEmptiesAStoredChat() async throws {
        try await AgentModeChat.run { window in
            let session = window.session
            let id = try #require(session.sessionId)
            try await AgentModeChat.send(["Hello."], to: session, engine: ScriptedChatEngine())
            try await AgentModeChat.wait("the chat's own save") { ChatSessionStore.pendingSave(id: id) == nil }
            #expect(ChatSessionStore.load(id: id)?.turns.count == 2)
            // A sidebar row has no turns, because it didn't load them.
            var row = session.toSessionData()
            row.turns = []
            ChatSessionStore.save(row)
            #expect(ChatSessionStore.load(id: id)?.turns.count == 2)
            row.isEmptied = true
            ChatSessionStore.save(row)
            #expect(ChatSessionStore.load(id: id)?.turns.isEmpty == true)
        }
    }
}
