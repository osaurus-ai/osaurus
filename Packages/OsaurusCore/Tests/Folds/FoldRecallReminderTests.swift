//
//  FoldRecallReminderTests.swift
//
//  An attached summary says that it is one, in the same words every time.
//

import Foundation
import Testing

@testable import OsaurusCore

@MainActor
struct FoldRecallReminderTests {
    @Test
    func everyAttachedSummaryEndsWithTheSameReminder() async throws {
        let conversation = HomeConversation(budget: FoldFixture.budget(4000))
        while !conversation.foldIsDue { FoldFixture.exchange(conversation, "\(conversation.exchanges.count)") }
        _ = await FoldPass(writer: ScriptedFoldWriter(), episodes: nil).runIfDue(conversation, trigger: .pressure)
        var state = conversation.state
        try #require(state.folds.count >= 2)
        for index in state.folds.indices { state.folds[index].depth = .outOfContext }
        _ = conversation.apply(state)

        for (message, number) in [("What did it cost?", 1), ("¿Y el viaje?", 2)] {
            let recall = FixedRecall(scores: [number: 0.99])
            let block = try #require(await FoldUnpacker.block(for: message, in: conversation, recall: recall).block)
            #expect(block.hasSuffix("\n" + FoldUnpacker.end))
        }
        #expect(FoldUnpacker.end.contains(ReadFoldTool.toolName))
    }
}
