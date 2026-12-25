//
//  FoldSearchTests.swift
//
//  `read_fold` with only a query. No model runs.
//

import Foundation
import Testing

@testable import OsaurusCore

@Suite @MainActor
struct FoldSearchTests {
    /// The plumber's exchange folds first, among others, and leaves the prompt.
    private func folded() async throws -> (HomeConversation, TopicFold) {
        let conversation = HomeConversation(budget: FoldFixture.budget(2000))
        conversation.appendUser("What did the plumber say about the boiler?")
        conversation.append([ChatMessage(role: "assistant", content: "The valve costs 84 euros and comes on Friday.")])
        for index in 0..<9 { FoldFixture.exchange(conversation, "\(index)") }
        _ = await FoldPass(writer: ScriptedFoldWriter(), episodes: nil).run(conversation, trigger: .idle)
        var state = conversation.state
        for index in state.folds.indices { state.folds[index].depth = .outOfContext }
        _ = conversation.apply(state)
        let plumber = try #require(state.folds.first { $0.coveredTurnIDs.contains(conversation.turns[0].id) })
        return (conversation, plumber)
    }

    private let valve: FoldReader.Embed = { texts in texts.map { $0.contains("valve") ? [1, 0] : [0, 1] } }

    @Test
    func aTopicThatLeftThePromptIsFoundByQueryAlone() async throws {
        let (conversation, plumber) = try await folded()
        #expect(!conversation.messages().compactMap(\.content).joined().contains(plumber.handle + " "))
        let hits = try await FoldReader.search("valve price", in: conversation, embed: valve)
        #expect(hits.first?.handle == plumber.handle)
        #expect(hits.first?.result.text.contains("84 euros") == true)
        #expect(hits.count <= conversation.budget.config.searchMaxFolds)
        #expect(Set(hits.map(\.handle)).count == hits.count)
    }

    @Test
    func aSearchReturnsNoMoreThanOneRead() async throws {
        let (conversation, _) = try await folded()
        let hits = try await FoldReader.search("valve price", in: conversation, embed: valve)
        #expect(hits.reduce(0) { $0 + $1.result.text.count } <= conversation.budget.config.readMaxCharacters)
    }

    @Test
    func withoutAReadingNothingIsGuessed() async throws {
        struct Down: Error {}
        let (conversation, plumber) = try await folded()
        await #expect(throws: FoldReader.ReadError.noReading(conversation.state.folds.map(\.handle))) {
            try await FoldReader.search("valve price", in: conversation, embed: { _ in throw Down() })
        }
        #expect(plumber.number == 1)
    }

    @Test
    func theToolNeedsAFoldOrAQuery() async throws {
        let (conversation, _) = try await folded()
        try await ReadFoldTool.$conversation.withValue(conversation) {
            let refused = try await ReadFoldTool().execute(argumentsJSON: "{}")
            #expect(refused.contains(#""ok":false"#))
        }
    }
}
