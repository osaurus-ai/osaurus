//
//  AgentModeSourcesTests.swift
//
//  What a real agent-mode turn leaves in memory names that turn. In router
//  mode it leaves what it always did.
//

import Foundation
import Testing

@testable import OsaurusCore

@Suite(.serialized, .timeLimit(.minutes(2)))
@MainActor
struct AgentModeSourcesTests {
    private func transcript(_ session: ChatSession) throws -> [TranscriptTurn] {
        try MemoryDatabase.shared.loadTranscriptForConversation(conversationId: try #require(session.sessionId).uuidString)
    }

    @Test func aTurnsMemoryNamesItsUserMessage() async throws {
        try await AgentModeChat.run { window in
            let engine = ScriptedChatEngine { _, step in
                step == 2 ? .call("working_notes", #"{"action": "add", "text": "Ask before booking anything."}"#) : nil
            }
            try await AgentModeChat.send(["Hello there.", "Always ask before you book."], to: window.session, engine: engine)
            let users = AgentModeChat.userTurns(window.session)
            try await AgentModeChat.wait("both turns") { try transcript(window.session).count == 4 }
            let rows = try transcript(window.session)
            let sources = try MemoryDatabase.shared.sources(of: .transcript, items: rows.map { String($0.id) })
            #expect(rows.map { sources[String($0.id)]?.first?.turn } == [users[0], users[0], users[1], users[1]])
            let results = window.session.turns.filter { $0.role == .tool }.map(\.content)
            #expect(results.count == 1 && results[0].contains("Saved."), "\(results)")
            #expect(OrchestratorNotes.read() == "Ask before booking anything.")
            #expect(OrchestratorNotes.edits().map(\.turn) == [users[1]])
            #expect(MemorySource.running == nil)
        }
    }

    @Test func aRouterTurnRecordsNoSource() async throws {
        try await AgentModeChat.run(.router) { window in
            try await AgentModeChat.send(["Hello there."], to: window.session, engine: ScriptedChatEngine())
            try await AgentModeChat.wait("the turn") { try transcript(window.session).count == 2 }
            #expect(try !MemoryDatabase.shared.hasSourceTables())
            #expect(!FileManager.default.fileExists(atPath: OsaurusPaths.orchestratorNotesSourcesFile().path))
        }
    }
}
