//
//  DeletedChatTranscriptTests.swift
//
//  A deleted chat can't be quoted by `search_memory` any more.
//

import Foundation
import Testing

@testable import OsaurusCore

@Suite(.serialized, .timeLimit(.minutes(2)))
@MainActor
struct DeletedChatTranscriptTests {
    private func record(_ text: String, chat: UUID, agent: UUID, project: UUID? = nil) async throws {
        try await BuiltInMemoryProvider().recordTurn(
            MemoryTurnRecord(
                agentId: agent.uuidString, conversationId: chat.uuidString, transcriptConversationId: chat.uuidString,
                userMessage: text, assistantMessage: "Noted: \(text)", userChunkIndex: 0, projectId: project,
                writesAgentTranscript: true, distill: .none))
    }

    private func rows(_ chat: UUID) throws -> Int {
        try MemoryDatabase.shared.loadTranscriptForConversation(conversationId: chat.uuidString).count
    }

    private func found(_ word: String, agentId: String) async throws -> Int {
        try await BuiltInMemoryProvider().search(
            MemorySearchRequest(scope: .transcript, query: word, agentId: agentId)
        ).count
    }

    @Test func deletingOneChatTakesItOutOfTheAgentsAndTheProjectsTranscript() async throws {
        try await AgentModeChat.run(.router) { _ in
            let (agent, project, deleted, kept) = (UUID(), UUID(), UUID(), UUID())
            let projectKey = MemoryNamespace.project(project).key
            try await record("The boat is Peregrine.", chat: deleted, agent: agent, project: project)
            try await record("The dentist is Vale.", chat: kept, agent: agent)
            #expect(try rows(deleted) == 4, "the agent's copy and the project's")
            #expect(try await found("Peregrine", agentId: agent.uuidString) > 0)
            #expect(try await found("Peregrine", agentId: projectKey) > 0)

            ChatSessionsManager.shared.delete(id: deleted)
            try await AgentModeChat.wait("the transcript to go") { try rows(deleted) == 0 }
            #expect(try await found("Peregrine", agentId: agent.uuidString) == 0)
            #expect(try await found("Peregrine", agentId: projectKey) == 0)
            #expect(try rows(kept) == 2)
            #expect(try await found("Vale", agentId: agent.uuidString) > 0)
        }
    }

    @Test func deletingSeveralChatsTakesOutEachOfThem() async throws {
        try await AgentModeChat.run(.router) { _ in
            let agent = UUID()
            let chats = [UUID(), UUID(), UUID()]
            for chat in chats { try await record("The boat is Peregrine.", chat: chat, agent: agent) }

            await ChatSessionsManager.shared.delete(ids: Set(chats.prefix(2)))
            try await AgentModeChat.wait("the transcripts to go") { try rows(chats[0]) == 0 && rows(chats[1]) == 0 }
            #expect(try rows(chats[2]) == 2)
        }
    }

    @Test func aTurnWrittenAfterItsChatWasDeletedDoesNotStay() async throws {
        try await AgentModeChat.run(.router) { _ in
            let (agent, chat) = (UUID(), UUID())
            await MemoryService.shared.removeTranscripts(ofDeletedChats: [chat.uuidString])
            try await record("The boat is Peregrine.", chat: chat, agent: agent, project: UUID())
            #expect(try rows(chat) == 0)
        }
    }

    @Test func whatWasLearnedStays() async throws {
        try await AgentModeChat.run(.router) { _ in
            let (agent, chat) = (UUID(), UUID())
            try await record("The boat is Peregrine.", chat: chat, agent: agent)
            try MemoryDatabase.shared.insertPinnedFact(
                PinnedFact(agentId: agent.uuidString, content: "The user's boat is Peregrine."))
            await MemoryService.shared.removeTranscripts(ofDeletedChats: [chat.uuidString])
            #expect(try rows(chat) == 0)
            #expect(try MemoryDatabase.shared.loadPinnedFacts(agentId: agent.uuidString).count == 1)
        }
    }
}
