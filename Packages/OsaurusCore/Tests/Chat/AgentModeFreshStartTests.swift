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

    /// A chat with a saved topic about a boat and one more exchange, a fact
    /// from the boat, and one that both support.
    private func deleting(forgets: Bool, _ check: @MainActor (ChatSession) throws -> Void) async throws {
        try await AgentModeChat.run { window in
            let session = window.session
            let id = try #require(session.sessionId)
            let agent = Agent.defaultId.uuidString
            let engine = ScriptedChatEngine()
            try await AgentModeChat.send(["The boat is Peregrine."], to: session, engine: engine)
            session.saveAsTopic()
            try await AgentModeChat.send(["The dentist is Dr. Vale."], to: session, engine: engine)
            try await AgentModeChat.wait("the turns") {
                try MemoryDatabase.shared.loadTranscriptForConversation(conversationId: id.uuidString).count == 4
            }
            let users = AgentModeChat.userTurns(session)
            for (content, turns) in [("The boat is Peregrine.", [users[0]]), ("The user lives in Porto.", users)] {
                let fact = PinnedFact(agentId: agent, content: content)
                try MemoryDatabase.shared.insertPinnedFact(fact)
                try MemoryDatabase.shared.recordSources(
                    turns.map { MemorySource(conversation: id, turn: $0) }, of: .fact, item: fact.id)
            }
            let later = try #require(session.turns.first { $0.id == users[1] })
            later.injectedContextPrefix = "[Memory]\nThe boat is Peregrine.\n[/Memory]\n\n[Current Time]\nNoon\n[/Current Time]\n\n"
            let topic = try #require(session.homeThread?.folds.first)
            session.delete(topic, forgets: forgets)
            await session.removal?.value
            #expect(session.turns.map(\.content) == ["The dentist is Dr. Vale.", "Answer 2."])
            #expect(session.homeThread?.folds.isEmpty == true)
            let rows = try MemoryDatabase.shared.loadTranscriptForConversation(conversationId: id.uuidString)
            #expect(rows.count == 2 && !rows.map(\.content).joined().contains("Peregrine"))
            try check(session)
        }
    }

    private func facts() throws -> Set<String> {
        Set(try MemoryDatabase.shared.loadPinnedFacts(agentId: Agent.defaultId.uuidString).map(\.content))
    }

    @Test func aDeletedTopicLeavesMemoryAloneUnlessAsked() async throws {
        try await deleting(forgets: false) { session in
            let left = try facts()
            #expect(left == ["The boat is Peregrine.", "The user lives in Porto."])
            #expect(session.turns.first?.injectedContextPrefix?.contains("Peregrine") == true)
        }
    }

    @Test func aDeletedTopicTakesWhatOnlyItTaughtMemory() async throws {
        try await deleting(forgets: true) { session in
            let left = try facts()
            #expect(left == ["The user lives in Porto."])
            #expect(session.turns.first?.injectedContextPrefix == "[Current Time]\nNoon\n[/Current Time]\n\n")
        }
    }

    // MARK: In place of compaction

    private let long = String(repeating: "A long line about nothing in particular. ", count: 60)

    @Test func bothDialogsSayInsightsKeepsItsRecord() {
        let line = L("What Insights has recorded. You can clear the activity log there.")
        for hasUnrecorded in [false, true] {
            #expect(RemovalNotice.discard(hasUnrecorded: hasUnrecorded).contains(line))
            #expect(RemovalNotice.delete("Ghent", hasUnrecorded: hasUnrecorded).contains(line))
        }
    }

    @Test func agentModeOffersStartFreshAndNeverCompacts() async throws {
        try await AgentModeChat.run { window in
            let session = window.session
            #expect(StartFresh(window)?.isAvailable == false, "nothing to file yet")
            let engine = ScriptedChatEngine()
            try await AgentModeChat.send(["First. " + long], to: session, engine: engine)
            #expect(StartFresh(window)?.isAvailable == true, "from the first message on")
            try await AgentModeChat.send(["Second. " + long, "Third. " + long, "Fourth. " + long], to: session, engine: engine)
            #expect(session.hasCompactableConversation && !session.canManuallyCompactConversation)
            session.requestManualCompaction()
            session.retryCompaction()
            #expect(session.compactionState == .idle && !session.showCompactionDialog && session.conversationSummary == nil)

            // The numbers follow what is sent.
            @MainActor func tokens(_ id: String) -> Int { session.estimatedContextBreakdown.messages.first { $0.id == id }?.tokens ?? 0 }
            let before = tokens("conversation")
            #expect(before > 2000 && tokens("topics") == 0 && StartFresh(window)?.filedTokens == 0)
            let offer = try #require(StartFresh(window))
            offer.save()
            #expect(tokens("conversation") == 0 && tokens("output") == 0)
            #expect((1 ..< 200).contains(tokens("topics")))
            #expect((StartFresh(window)?.filedTokens ?? 0) >= before && StartFresh(window)?.isAvailable == false)

            let command = try #require(SlashCommand.builtIns.first { $0.name == "compact" })
            #expect(command.savingTopic.description != command.description && command.savingTopic.id == command.id)
            #expect(SlashCommand.builtIns.filter { $0.savingTopic != $0 } == [command])
        }
    }

    @Test func routerModeKeepsCompaction() async throws {
        try await AgentModeChat.run(.router) { window in
            let session = window.session
            let engine = ScriptedChatEngine()
            try await AgentModeChat.send(["First.", "Second.", "Third.", "Fourth."].map { $0 + " " + long }, to: session, engine: engine)
            #expect(StartFresh(window) == nil)
            #expect(session.hasCompactableConversation && session.canManuallyCompactConversation)
            #expect(session.filedTokens == 0)
            #expect(!session.estimatedContextBreakdown.messages.contains { $0.id == "topics" })
            session.requestManualCompaction()
            #expect(session.compactionState != .idle, "it runs, or says why it can't")
        }
    }
}
