//
//  MemorySourceTests.swift
//
//  In agent mode every memory write records the exchanges it came from.
//

import Foundation
import Testing

@testable import OsaurusCore

@MainActor
enum MemorySourceFixture {
    static let agent = Agent.defaultId.uuidString

    static func run(_ body: @MainActor @Sendable (UUID) async throws -> Void) async throws {
        try await run(.agent, reply: { _ in "{}" }, body)
    }

    /// An isolated root with empty memory, its distiller scripted by `reply`.
    static func run(
        _ mode: OrchestratorMode = .agent, home: UUID = UUID(), reply: @escaping @Sendable (String) -> String,
        _ body: @MainActor @Sendable (UUID) async throws -> Void
    ) async throws {
        try await ChatHistoryTestStorage.run {
            MemoryConfigurationStore.invalidateCache()
            MemoryDatabase.shared.close()
            try MemoryDatabase.shared.openInMemory()
            var memory = MemoryConfiguration.default
            memory.enabled = true
            memory.extractionMode = .manual
            MemoryConfigurationStore.save(memory)
            var chat = ChatConfigurationStore.load()
            chat.coreModelName = "fixture-distiller"
            chat.coreModelProvider = nil
            ChatConfigurationStore.save(chat)
            var config = DefaultAgentConfigurationStore.load()
            config.orchestratorMode = mode
            config.agentModeConversations = AgentModeConversations(home: home)
            DefaultAgentConfigurationStore.save(config)
            await MemoryService.shared.setDistillGenerateOverrideForTests { prompt, _ in reply(prompt) }
            let result: Result<Void, Error>
            do { result = .success(try await body(home)) } catch { result = .failure(error) }
            await MemoryService.shared.setDistillGenerateOverrideForTests(nil)
            MemoryDatabase.shared.close()
            MemoryConfigurationStore.invalidateCache()
            try result.get()
        }
    }

    static let filler = String(repeating: "Some more words about it. ", count: 12)

    /// One exchange, as the chat records it at the end of a run.
    static func record(
        _ text: String, in conversation: UUID, turn: UUID?, segment: Int = 0, chunk: Int = 1
    ) async throws {
        try await MemoryCoordinator.shared.recordTurn(
            MemoryTurnRecord(
                agentId: agent, conversationId: conversation.uuidString, transcriptConversationId: conversation.uuidString,
                userMessage: text + " " + filler, assistantMessage: "Noted: \(text)", userChunkIndex: chunk,
                writesAgentTranscript: true, distill: .session(.user),
                source: turn.map { MemorySource(conversation: conversation, turn: $0, segment: segment) }))
    }

    static func distill(_ conversation: UUID) async {
        _ = await MemoryService.shared.flushSessionAndWait(agentId: agent, conversationId: conversation.uuidString)
    }

    static func remember(_ content: String, key: String? = nil, turn: UUID?, in conversation: UUID) async throws -> MemoryStoreResult {
        await MemoryCoordinator.shared.store(
            MemoryStoreRequest(
                agentId: agent, content: content, key: key,
                source: turn.map { MemorySource(conversation: conversation, turn: $0) }))
    }

    /// The text of every active fact.
    static func facts() throws -> [String] { try MemoryDatabase.shared.loadPinnedFacts(agentId: agent).map(\.content) }

    static func turns(behind content: String) throws -> Set<UUID> {
        let fact = try #require(try MemoryDatabase.shared.loadPinnedFacts(agentId: agent).first { $0.content == content })
        return Set(try MemoryDatabase.shared.sources(of: .fact, items: [fact.id])[fact.id, default: []].map(\.turn))
    }

    nonisolated static func reply(facts: String = "[]", identity: String = "[]") -> String {
        #"{"episode":{"summary":"A talk.","topics":[],"decisions":[],"action_items":[],"salience":0.5},"entities":[],"pinned_candidates":\#(facts),"identity_facts":\#(identity)}"#
    }
}

@Suite(.serialized)
@MainActor
struct MemorySourceTests {
    private typealias Fixture = MemorySourceFixture

    @Test func aFactRecordsTheTurnsTheDistillerNamesForIt() async throws {
        let (first, second) = (UUID(), UUID())
        try await Fixture.run(reply: { prompt in
            #expect(prompt.contains("[1] User: The dentist") && prompt.contains("[2] User: The boat"))
            return Fixture.reply(
                facts: """
                    [{"content": "The user's dentist is Dr. Vale.", "turns": [1]},
                     {"content": "The user's boat is named Peregrine.", "turns": [2]},
                     {"content": "The user plans a quiet summer."}]
                    """,
                identity: #"[{"content": "User lives in Porto", "turns": [2]}]"#)
        }) { home in
            try await Fixture.record("The dentist is Dr. Vale.", in: home, turn: first)
            try await Fixture.record("The boat is Peregrine.", in: home, turn: second, chunk: 3)
            await Fixture.distill(home)
            #expect(try Fixture.turns(behind: "The user's dentist is Dr. Vale.") == [first])
            #expect(try Fixture.turns(behind: "The user's boat is named Peregrine.") == [second])
            #expect(try Fixture.turns(behind: "The user plans a quiet summer.") == [first, second], "it names none")
            let entry = "User lives in Porto"
            #expect(try MemoryDatabase.shared.loadIdentity()?.overrides == [entry])
            #expect(try MemoryDatabase.shared.sources(of: .identity, items: [entry])[entry]?.map(\.turn) == [second])
        }
    }

    @Test func aRepeatedFactRecordsWhoRepeatsItOnlyIfItHadSources() async throws {
        let (first, second) = (UUID(), UUID())
        try await Fixture.run { home in
            let cat = "The user's cat is named Miso."
            _ = try await Fixture.remember(cat, turn: first, in: home)
            #expect(try await Fixture.remember(cat, turn: second, in: home).statusName == "duplicate")
            #expect(try Fixture.turns(behind: cat) == [first, second])
            _ = try await Fixture.remember(cat, turn: nil, in: home)
            #expect(try Fixture.turns(behind: cat) == [first, second, MemoryDatabase.noUUID], "another chat says it too")

            let dog = "The user walks a neighbour's dog on Sundays."
            _ = try await Fixture.remember(dog, turn: nil, in: home)
            _ = try await Fixture.remember(dog, turn: first, in: home)
            #expect(try Fixture.turns(behind: dog).isEmpty, "memory knew it before")
        }
    }

    @Test func turnsOnBothSidesOfAFreshStartAreNeverDistilledTogether() async throws {
        let turns = [UUID(), UUID(), UUID()]
        let prompts = PromptLog()
        try await Fixture.run(reply: { prompt in
            prompts.add(prompt)
            let content = prompt.contains("Third") ? "The user keeps bees at the cabin." : "The user's dentist is Dr. Vale."
            return Fixture.reply(facts: #"[{"content": "\#(content)"}]"#)
        }) { home in
            try await Fixture.record("First.", in: home, turn: turns[0])
            try await Fixture.record("Second.", in: home, turn: turns[1], chunk: 3)
            try await Fixture.record("Third.", in: home, turn: turns[2], segment: 1, chunk: 5)
            await Fixture.distill(home)
            #expect(prompts.all.count == 2)
            #expect(prompts.all.first?.contains("Third") == false)
            #expect(prompts.all.last?.contains("Second") == false)
            #expect(try Fixture.turns(behind: "The user's dentist is Dr. Vale.") == [turns[0], turns[1]])
            #expect(try Fixture.turns(behind: "The user keeps bees at the cabin.") == [turns[2]])
            #expect(try MemoryDatabase.shared.loadPendingSignals(conversationId: home.uuidString).isEmpty)
        }
    }

    @Test func transcriptRowsNameTheirTurnAndNeverShareAnIndex() async throws {
        let (first, second) = (UUID(), UUID())
        try await Fixture.run { home in
            try await Fixture.record("First.", in: home, turn: first, chunk: 7)
            // The chat is shorter by now: turns were removed from it.
            try await Fixture.record("Second.", in: home, turn: second, chunk: 1)
            let rows = try MemoryDatabase.shared.loadTranscriptForConversation(conversationId: home.uuidString)
            #expect(rows.map(\.chunkIndex) == [7, 8, 9, 10])
            let sources = try MemoryDatabase.shared.sources(of: .transcript, items: rows.map { String($0.id) })
            #expect(rows.compactMap { sources[String($0.id)]?.first?.turn } == [first, first, second, second])
        }
    }

    @Test func aFoldsEpisodeRecordsTheTurnsItCovers() async throws {
        try await Fixture.run { home in
            let covered = [UUID(), UUID()]
            let fold = TopicFold(
                id: UUID(), number: 1, topicID: UUID(), title: "Boat", line: "The boat.", summary: "They named the boat.",
                decisions: [], openItems: [], references: [], coveredTurnIDs: covered, createdInPass: 1)
            await MemoryFoldEpisodes(agentId: Fixture.agent, model: "fixture").record(fold, conversation: home, at: Date())
            let episode = try #require(try MemoryDatabase.shared.loadEpisodes(agentId: Fixture.agent, limit: 5).first)
            let sources = try MemoryDatabase.shared.sources(of: .episode, items: [String(episode.id)])
            #expect(sources[String(episode.id)]?.map(\.turn) == covered)
        }
    }

    @Test func aNoteRecordsItsTurnAndWhatItReplaced() async throws {
        let (first, second) = (UUID(), UUID())
        try await Fixture.run { home in
            func note(_ arguments: String, turn: UUID) async throws {
                let result = try await ChatExecutionContext.$currentAgentId.withValue(Agent.defaultId) {
                    try await ChatExecutionContext.$homeTurn.withValue(MemorySource(conversation: home, turn: turn)) {
                        try await WorkingNotesTool().execute(argumentsJSON: arguments)
                    }
                }
                #expect(ToolEnvelope.isSuccess(result), "\(result)")
            }
            try await note(#"{"action": "add", "text": "Short answers."}"#, turn: first)
            try await note(#"{"action": "replace", "old": "Short", "text": "Long"}"#, turn: second)
            #expect(OrchestratorNotes.read() == "Long answers.")
            let edits = OrchestratorNotes.edits()
            #expect(edits.map(\.turn) == [first, second])
            #expect(edits.map(\.added) == [["Short answers."], ["Long answers."]])
            #expect(edits.last?.removed == ["Short answers."])
        }
    }

    @Test func aConfigurationChangeRecordsItsTurn() throws {
        let turn = UUID()
        let history = ConfigHistoryDatabase()
        try history.openInMemory()
        let asked = try #require(
            try history.append(
                yaml: "chat: {}\n", caller: .orchestrator(sessionId: "chat"), requestText: "Change it.",
                source: MemorySource(conversation: UUID(), turn: turn)))
        let other = try #require(try history.append(yaml: "chat: {a: 1}\n", caller: .adminAPI))
        #expect(try history.turns() == [asked.id: turn])
        #expect(try history.turns()[other.id] == nil)
    }

    @Test func withTheFlagOffNothingIsRecorded() async throws {
        try await Fixture.run(.router, reply: { prompt in
            #expect(!prompt.contains("[1]"))
            return Fixture.reply(facts: #"[{"content": "The user's dentist is Dr. Vale."}]"#)
        }) { home in
            try await Fixture.record("First.", in: home, turn: nil)
            await Fixture.distill(home)
            _ = try await Fixture.remember("The user's cat is named Miso.", turn: nil, in: home)
            _ = try await Fixture.remember("The user's cat is named Miso.", turn: nil, in: home)
            #expect(try Fixture.facts().count == 2)
            #expect(try !MemoryDatabase.shared.hasSourceTables())
            #expect(try MemoryDatabase.shared.loadEpisodes(agentId: Fixture.agent, limit: 5).count == 1, "as on main")
        }
    }
}

final class PromptLog: @unchecked Sendable {
    private let lock = NSLock()
    private var prompts: [String] = []
    func add(_ prompt: String) { lock.withLock { prompts.append(prompt) } }
    var all: [String] { lock.withLock { prompts } }
}
