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
}
