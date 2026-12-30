//
//  MemoryRemovalTests.swift
//
//  Taking exchanges out of memory: what only they supported goes, what
//  something else supports stays, and nothing brings them back.
//

import Foundation
import Testing

@testable import OsaurusCore

@Suite(.serialized)
@MainActor
struct MemoryRemovalTests {
    private typealias Fixture = MemorySourceFixture

    @discardableResult
    private func remove(_ turns: UUID..., from home: UUID, forgets: Bool = true) async throws -> RemovedMemory {
        try await MemoryService.shared.remove(
            MemoryRemoval(agentId: Fixture.agent, conversation: home, turns: Set(turns), forgets: forgets))
    }

    private func rows(_ home: UUID) throws -> [String] {
        try MemoryDatabase.shared.loadTranscriptForConversation(conversationId: home.uuidString).map(\.content)
    }

    @Test func aFactGoesWithItsOnlyTurnAndStaysWithAnother() async throws {
        let (first, second) = (UUID(), UUID())
        try await Fixture.run { home in
            let (cat, boat) = ("The user's cat is named Miso.", "The user's boat is named Peregrine.")
            _ = try await Fixture.remember(cat, turn: first, in: home)
            _ = try await Fixture.remember(boat, turn: first, in: home)
            _ = try await Fixture.remember(boat, turn: second, in: home)
            try await remove(first, from: home)
            #expect(try Fixture.facts() == [boat])
            #expect(await MemorySearchService.shared.searchPinnedFacts(query: "Miso", agentId: Fixture.agent).isEmpty)
            #expect(await MemorySearchService.shared.searchPinnedFacts(query: "Peregrine", agentId: Fixture.agent).count == 1)
            try await remove(second, from: home)
            #expect(try Fixture.facts().isEmpty)
        }
    }

    @Test func aFactAnotherChatRepeatedOrKnewBeforeStays() async throws {
        let turn = UUID()
        try await Fixture.run { home in
            let (cat, dog) = ("The user's cat is named Miso.", "The user walks a neighbour's dog on Sundays.")
            _ = try await Fixture.remember(cat, turn: turn, in: home)
            _ = try await Fixture.remember(cat, turn: nil, in: home)
            _ = try await Fixture.remember(dog, turn: nil, in: home)
            _ = try await Fixture.remember(dog, turn: turn, in: home)
            try await remove(turn, from: home)
            #expect(Set(try Fixture.facts()) == [cat, dog])
        }
    }

    @Test func aReplacedFactComesBackWhenTheNewerOneGoes() async throws {
        let turns = [UUID(), UUID(), UUID()]
        try await Fixture.run { home in
            for (turn, city) in zip(turns, ["Porto", "Lisbon", "Faro"]) {
                _ = try await Fixture.remember("The user lives in \(city).", key: "user/home_city", turn: turn, in: home)
            }
            #expect(try Fixture.facts() == ["The user lives in Faro."])
            // One in the middle: what it had replaced stays replaced.
            try await remove(turns[1], from: home)
            #expect(try Fixture.facts() == ["The user lives in Faro."])
            let removed = try await remove(turns[2], from: home)
            #expect(removed.restoredFacts.count == 1)
            #expect(try Fixture.facts() == ["The user lives in Porto."])
            #expect(await MemorySearchService.shared.searchPinnedFacts(query: "Porto", agentId: Fixture.agent).count == 1)
        }
    }

    @Test func aReplacedFactThatGoesTooDoesNotComeBack() async throws {
        let turns = [UUID(), UUID(), UUID()]
        try await Fixture.run { home in
            for (turn, city) in zip(turns, ["Porto", "Lisbon", "Faro"]) {
                _ = try await Fixture.remember("The user lives in \(city).", key: "user/home_city", turn: turn, in: home)
            }
            try await remove(turns[1], turns[2], from: home)
            #expect(try Fixture.facts() == ["The user lives in Porto."])
        }
    }

    @Test func anIdentityEntryGoesAndTheOneItReplacedComesBack() async throws {
        let turn = UUID()
        try await Fixture.run { home in
            let database = MemoryDatabase.shared
            var identity = Identity()
            identity.overrides = ["User is a nurse", "User lives in Lisbon"]
            try database.saveIdentity(identity)
            try database.recordSources([MemorySource(conversation: home, turn: turn)], of: .identity, item: "User lives in Lisbon")
            try database.recordReplacedIdentity(["User lives in Porto"], by: "User lives in Lisbon")
            try await remove(turn, from: home)
            #expect(try database.loadIdentity()?.overrides == ["User is a nurse", "User lives in Porto"])
        }
    }

    @Test func theTranscriptAlwaysGoesAndWhatWasLearnedOnlyWhenAsked() async throws {
        let (first, second) = (UUID(), UUID())
        try await Fixture.run { home in
            try await Fixture.record("The dentist is Dr. Vale.", in: home, turn: first)
            try await Fixture.record("The boat is Peregrine.", in: home, turn: second, chunk: 3)
            _ = try await Fixture.remember("The user's dentist is Dr. Vale.", turn: first, in: home)
            try await remove(first, from: home, forgets: false)
            #expect(try rows(home).count == 2 && !rows(home).joined().contains("Vale"))
            #expect(await MemorySearchService.shared.searchTranscript(query: "Vale", agentId: Fixture.agent).isEmpty)
            #expect(try Fixture.facts() == ["The user's dentist is Dr. Vale."])
            #expect(
                try MemoryDatabase.shared.loadPendingSignals(conversationId: home.uuidString).count == 2,
                "memory still learns from it")
            try await remove(first, from: home)
            #expect(try Fixture.facts().isEmpty)
            #expect(try MemoryDatabase.shared.loadPendingSignals(conversationId: home.uuidString).count == 1)
        }
    }

    @Test func aTurnWithoutARecordIsFoundByItsText() async throws {
        try await Fixture.run { home in
            try await Fixture.record("Again.", in: home, turn: nil)
            try await Fixture.record("Again.", in: home, turn: nil, chunk: 3)
            try await Fixture.record("Again.", in: home, turn: UUID(), chunk: 5)
            var removal = MemoryRemoval(agentId: Fixture.agent, conversation: home, turns: [UUID()], forgets: true)
            removal.unrecorded = [.init(role: "user", content: "Again. " + Fixture.filler, at: Date())]
            try await MemoryService.shared.remove(removal)
            let left = try MemoryDatabase.shared.loadTranscriptForConversation(conversationId: home.uuidString)
            #expect(left.count(where: { $0.role == "user" }) == 2, "one row for one turn, and none that has a record")
        }
    }

    @Test func whatIsStillOnItsWayDoesNotComeBack() async throws {
        let turn = UUID()
        try await Fixture.run { home in
            try await remove(turn, from: home)
            try await Fixture.record("The dentist is Dr. Vale.", in: home, turn: turn)
            #expect(try rows(home).isEmpty)
            #expect(try MemoryDatabase.shared.loadPendingSignals(conversationId: home.uuidString).isEmpty)
            let fold = TopicFold(
                id: UUID(), number: 1, topicID: UUID(), title: "Dentist", line: "", summary: "Dr. Vale.", decisions: [],
                openItems: [], references: [], coveredTurnIDs: [turn], createdInPass: 1)
            await MemoryFoldEpisodes(agentId: Fixture.agent, model: "fixture").record(fold, conversation: home, at: Date())
            #expect(try MemoryDatabase.shared.loadEpisodes(agentId: Fixture.agent, limit: 5).isEmpty)
        }
    }

    @Test func aTurnRemovedWhileTheDistillerReadsItLeavesNothing() async throws {
        let (first, second) = (UUID(), UUID())
        let home = UUID()
        let prompts = PromptLog()
        try await Fixture.run(home: home, reply: { prompt in
            prompts.add(prompt)
            guard prompt.contains("Vale") else {
                return Fixture.reply(facts: #"[{"content": "The user's boat is named Peregrine."}]"#)
            }
            _ = try? MemoryDatabase.shared.remove(
                MemoryRemoval(
                    agentId: Agent.defaultId.uuidString, conversation: home, turns: [first], forgets: true))
            return Fixture.reply(
                facts: #"[{"content": "The user's dentist is Dr. Vale."}]"#, identity: #"[{"content": "User sees Dr. Vale"}]"#)
        }) { home in
            try await Fixture.record("The dentist is Dr. Vale.", in: home, turn: first)
            try await Fixture.record("The boat is Peregrine.", in: home, turn: second, chunk: 3)
            await Fixture.distill(home)
            #expect(try Fixture.facts() == ["The user's boat is named Peregrine."])
            #expect(try MemoryDatabase.shared.loadIdentity()?.overrides.isEmpty != false)
            #expect(prompts.all.count == 2 && prompts.all.last?.contains("Vale") == false)
        }
    }

    @Test func anOldTopicsEpisodeIsFoundByItsSummary() async throws {
        try await Fixture.run { home in
            func fold(_ summary: String, _ covered: [UUID]) -> TopicFold {
                TopicFold(
                    id: UUID(), number: 1, topicID: UUID(), title: "Boat", line: "", summary: summary, decisions: [], openItems: [],
                    references: [], coveredTurnIDs: covered, createdInPass: 1)
            }
            let turns = [UUID(), UUID(), UUID()]
            let pieces = ["One.", "Two.", "Three."].enumerated().map { fold($1, [turns[$0]]) }
            let order = Dictionary(uniqueKeysWithValues: turns.enumerated().map { ($1, $0) })
            let lastTwo = pieces[1].joined(with: pieces[2], order: order, stubCharacters: 1000)
            let topic = pieces[0].joined(with: lastTwo, order: order, stubCharacters: 1000)
            // One for the first pass, one for the second, and another topic's.
            for part in [pieces[0], lastTwo, fold("Other.", [UUID()])] {
                _ = try MemoryDatabase.shared.insertEpisode(
                    MemoryFoldEpisodes.episode(part, conversation: home, agentId: Fixture.agent, model: "m", at: Date()))
            }
            var removal = MemoryRemoval(agentId: Fixture.agent, conversation: home, turns: Set(turns), forgets: true)
            removal.unrecordedEpisodes = topic.episodeSummaries
            #expect(try await MemoryService.shared.remove(removal).episodes.count == 2)
            #expect(try MemoryDatabase.shared.loadEpisodes(agentId: Fixture.agent, limit: 5).map(\.summary) == ["Other."])
        }
    }

    // MARK: Notes

    private func note(_ text: String, replacing old: String? = nil, turn: UUID) throws {
        let source = MemorySource(conversation: UUID(), turn: turn)
        if let old {
            _ = try OrchestratorNotes.replace(old, with: text, limit: 1000, source: source)
        } else {
            _ = try OrchestratorNotes.add(text, limit: 1000, source: source)
        }
    }

    @Test func aNoteGoesAndTheLineItChangedComesBack() async throws {
        let turns = [UUID(), UUID(), UUID(), UUID()]
        try await Fixture.run { _ in
            try note("Short answers.", turn: turns[0])
            try note("Metric units.", turn: turns[1])
            try note("Long", replacing: "Short", turn: turns[2])
            try note("Tea, not coffee.", turn: turns[3])
            #expect(try OrchestratorNotes.remove([turns[1], turns[2]]))
            #expect(OrchestratorNotes.read() == "Short answers.\nTea, not coffee.")
            #expect(try OrchestratorNotes.remove([turns[3]]))
            #expect(OrchestratorNotes.read() == "Short answers.")
            #expect(OrchestratorNotes.edits().map(\.turn) == [turns[0]])
            #expect(try !OrchestratorNotes.remove([UUID()]))
        }
    }

    @Test func aDeletedNoteComesBackInItsPlace() async throws {
        let turns = [UUID(), UUID(), UUID()]
        try await Fixture.run { _ in
            for line in ["One.", "Two.", "Three."] { try note(line, turn: turns[0]) }
            try note("", replacing: "Two.", turn: turns[1])
            try note("Drei.", replacing: "Three.", turn: turns[2])
            #expect(OrchestratorNotes.read() == "One.\nDrei.")
            try OrchestratorNotes.remove([turns[1]])
            #expect(OrchestratorNotes.read() == "One.\nTwo.\nDrei.")
            try OrchestratorNotes.remove([turns[2]])
            #expect(OrchestratorNotes.read() == "One.\nTwo.\nThree.")
        }
    }

    @Test func aLineALaterTurnWroteOverStaysAndNoLongerLeadsBack() async throws {
        let (first, second) = (UUID(), UUID())
        try await Fixture.run { _ in
            try note("The code is 4417.", turn: first)
            try note("The code is 9.", replacing: "The code is 4417.", turn: second)
            try OrchestratorNotes.remove([first])
            #expect(OrchestratorNotes.read() == "The code is 9.")
            try OrchestratorNotes.remove([second])
            #expect(OrchestratorNotes.read().isEmpty)
        }
    }

    // MARK: Configuration history

    @Test func theHistoryKeepsTheChangeWithoutTheRequest() throws {
        let turn = UUID()
        let history = ConfigHistoryDatabase()
        try history.openInMemory()
        _ = try history.append(yaml: "chat: {}\n", caller: .adminAPI, requestText: "Set it up.")
        let asked = try #require(
            try history.append(
                yaml: "chat: {a: 1}\n", caller: .orchestrator(sessionId: "chat"), requestText: "Change it.",
                source: MemorySource(conversation: UUID(), turn: turn)))
        try history.removeRequests(of: [turn, UUID()])
        let rows = try history.list()
        #expect(rows.count == 2)
        let row = try #require(rows.first { $0.id == asked.id })
        #expect(row.isConversationRemoved && row.requestText == nil && row.yaml == asked.yaml)
        #expect(OsaurusConfigTool.historyRow(row, previous: 0)["request"] as? String == "Conversation removed")
        #expect(rows.first { $0.id != asked.id }?.requestText == "Set it up.")
    }
}
