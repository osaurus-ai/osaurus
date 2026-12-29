//
//  TopicFoldJoinTests.swift
//
//  A topic has one fold and one stub, however many calls wrote it.
//

import Foundation
import Testing

@testable import OsaurusCore

@MainActor
struct TopicFoldJoinTests {
    /// Every exchange belongs to one of two topics, which take turns.
    private static let twoTopics = ScriptedFoldWriter { request, call in
        let known = Dictionary(request.topics.map { ($0.title, $0.number) }, uniquingKeysWith: { _, b in b })
        let groups = Dictionary(grouping: request.exchanges.map(\.index)) { $0 % 2 }.sorted { $0.key < $1.key }
        let entries = groups.map { topic, exchanges in
            let earlier = known["T\(topic)"].map(String.init) ?? "null"
            return #"{"exchanges":\#(exchanges),"continues":\#(earlier),"title":"T\#(topic)","line":"Line \#(call).","summary":"Summary \#(topic) of call \#(call).","decisions":["Decision \#(topic) of call \#(call)"],"open_items":[]}"#
        }
        return #"{"topics":[\#(entries.joined(separator: ","))]}"#
    }

    private func folded(passes: Int = 2, writer: ScriptedFoldWriter = twoTopics, episodes: SeenFolds? = nil) async
        -> HomeConversation
    {
        let conversation = HomeConversation(budget: FoldFixture.budget(8000))
        let background = BackgroundFold(conversation: conversation, pass: FoldPass(writer: writer, episodes: episodes))
        while conversation.state.passes.count < passes {
            FoldFixture.exchange(conversation, "\(conversation.exchanges.count)")
            background.turnEnded()
            await background.settled()
            await background.messageArrived()
        }
        return conversation
    }

    private func fold(_ topic: UUID, _ number: Int, _ ids: [UUID], summary: String = "S.", open: [String] = []) -> TopicFold {
        TopicFold(
            id: UUID(), number: number, topicID: topic, title: "T\(number)", line: "L\(number).", summary: summary,
            decisions: ["D\(number)"], openItems: open, references: [], coveredTurnIDs: ids, createdInPass: number)
    }

    @Test
    func aTopicHasOneFoldAndOneStubAcrossCallsAndPasses() async throws {
        let conversation = await folded()
        let state = conversation.state
        #expect(state.folds.count == 2)
        #expect(Set(state.folds.map(\.topicID)).count == 2)
        #expect(state.folds.map(\.number) == [1, 2])
        #expect(state.folds.allSatisfy { $0.pieces.count > 1 })
        #expect(conversation.messages().count { $0.content?.hasPrefix("[Folded topic") == true } == 2)
        #expect(state.passes.allSatisfy { $0.folds.count <= 2 && ($0.pieces ?? 0) >= $0.folds.count })

        // Each covered turn is in one fold, in transcript order.
        let covered = state.folds.flatMap(\.coveredTurnIDs)
        #expect(Set(covered).count == covered.count)
        let order = FoldPass.order(conversation.exchanges)
        for fold in state.folds {
            #expect(fold.coveredTurnIDs.compactMap { order[$0] } == fold.coveredTurnIDs.compactMap { order[$0] }.sorted())
        }
        // The stub stands where the topic began.
        #expect(conversation.messages()[0].content?.hasPrefix("[Folded topic F1 ") == true)
    }

    @Test
    func aTopicLeavesOneEpisodePerPassWithOnlyWhatIsNew() async {
        let episodes = SeenFolds()
        let conversation = await folded(episodes: episodes)
        let expected = conversation.state.passes.reduce(0) { $0 + $1.folds.count }
        // Episodes are written after the pass is applied, so that nobody waits.
        for _ in 0..<500 where await episodes.folds.count < expected { try? await Task.sleep(for: .milliseconds(10)) }
        let seen = await episodes.folds
        #expect(seen.count == expected)
        let summaries = seen.flatMap { $0.pieces.map(\.summary) }
        #expect(Set(summaries).count == summaries.count, "nothing is recorded twice")
        #expect(summaries.count == conversation.state.folds.reduce(0) { $0 + $1.pieces.count })
    }

    @Test
    func theStubStaysBoundedAndTheReadersReachWhatItLeavesOut() async throws {
        let conversation = HomeConversation(budget: FoldFixture.budget(8000))
        for index in 0..<12 { FoldFixture.exchange(conversation, "\(index)") }
        let limit = conversation.budget.config.joinedStubCharacters
        let topic = UUID()
        var folds: [TopicFold] = []
        let order = FoldPass.order(conversation.exchanges)
        for index in 0..<10 {
            let text = "Part \(index). " + String(repeating: "word ", count: 120)
            _ = folds.join(
                fold(topic, index + 1, conversation.exchanges[index].ids, summary: text), order: order, stubCharacters: limit)
        }
        let joined = try #require(folds.first)
        #expect(folds.count == 1)
        #expect(try #require(joined.stub).count < limit + 300)
        #expect(joined.details.contains("Part 9."))
        #expect(!joined.details.contains("Part 0."))
        #expect((0..<10).allSatisfy { joined.fullDetails.contains("Part \($0).") })
        #expect(joined.isPartlyHidden)

        var state = FoldState()
        state.folds = folds
        _ = conversation.apply(state)
        var read = ""
        let parts = try await FoldReader.read("F1", level: .summary, query: nil, part: nil, in: conversation).parts
        for part in 1...parts {
            read += try await FoldReader.read("F1", level: .summary, query: nil, part: part, in: conversation).text
        }
        #expect(read == joined.title + "\n" + joined.fullDetails)

        // The host attaches the closest piece, though the stub is still shown.
        let recall = EmbeddingFoldRecall { texts in texts.map { $0.contains("Part 0.") || $0 == "the start" ? [1, 0] : [0, 1] } }
        let block = try #require(await FoldUnpacker.block(for: "the start", in: conversation, recall: recall).block)
        #expect(block.contains("Part 0."))
        #expect(block.count <= conversation.budget.config.readMaxCharacters + 200)
    }

    @Test
    func theNewestPieceSaysWhetherTheTopicIsSettled() {
        let topic = UUID()
        let ids = (0..<3).map { _ in UUID() }
        let order = Dictionary(uniqueKeysWithValues: ids.enumerated().map { ($0.element, $0.offset) })
        var folds: [TopicFold] = []
        // Written out of order: the topic's order is the transcript's.
        for (index, open) in [(2, []), (0, ["book it"]), (1, ["pay"])] as [(Int, [String])] {
            _ = folds.join(fold(topic, index + 1, [ids[index]], open: open), order: order, stubCharacters: 5000)
        }
        #expect(folds[0].coveredTurnIDs == ids)
        #expect(folds[0].line == "L3.")
        #expect(folds[0].openItems.isEmpty)
        #expect(folds[0].number == 3)
        #expect(folds[0].details.contains("Open earlier:\n- book it\n- pay"))
        #expect(folds[0].pieces.map(\.line) == ["L1.", "L2.", "L3."])
    }

    @Test
    func aJoinedFoldSurvivesSavingAndAnOlderFileStillLoads() async throws {
        let state = await folded().state
        let data = try JSONEncoder().encode(state)
        #expect(try JSONDecoder().decode(FoldState.self, from: data) == state)

        var plain = FoldState()
        plain.folds = [fold(UUID(), 1, [UUID()])]
        let text = String(decoding: try JSONEncoder().encode(plain), as: UTF8.self)
        #expect(!text.contains("earlier"), "a fold that was never joined is saved as before")
        #expect(try JSONDecoder().decode(FoldState.self, from: Data(text.utf8)) == plain)
    }
}

actor SeenFolds: FoldEpisodeSink {
    private(set) var folds: [TopicFold] = []
    func record(_ fold: TopicFold, conversation: UUID, at: Date) { folds.append(fold) }
}
