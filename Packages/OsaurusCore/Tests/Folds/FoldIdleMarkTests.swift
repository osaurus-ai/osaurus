//
//  FoldIdleMarkTests.swift
//
//  A pass may start earlier while the user is away.
//

import Foundation
import Testing

@testable import OsaurusCore

@MainActor
struct FoldIdleMarkTests {
    private func between() -> HomeConversation {
        let conversation = HomeConversation(budget: FoldFixture.budget(8000))
        while conversation.historyTokens < conversation.budget.idleWaterTokens {
            FoldFixture.exchange(conversation, "\(conversation.exchanges.count)")
        }
        return conversation
    }

    @Test
    func betweenTheMarksOnlyAnIdlePassStarts() async throws {
        let conversation = between()
        try #require(!conversation.foldIsDue)
        let pass = FoldPass(writer: ScriptedFoldWriter(), episodes: nil)
        #expect(await pass.runIfDue(conversation, trigger: .pressure) == nil)
        let record = try #require(await pass.runIfDue(conversation, trigger: .idle))
        #expect(record.trigger == .idle && record.tokensAfter <= conversation.budget.lowWaterTokens)
        #expect(await pass.runIfDue(conversation, trigger: .idle) == nil)
    }

    @Test
    func anIdlePassThatFailedBelowTheHighMarkWaitsForGrowth() async {
        let conversation = between()
        let failing = FoldPass(writer: ScriptedFoldWriter { _, _ in throw CoreModelError.timedOut }, episodes: nil)
        #expect(await failing.runIfDue(conversation, trigger: .idle)?.problem != nil)
        #expect(await failing.runIfDue(conversation, trigger: .idle) == nil)
        let failedAt = conversation.historyTokens
        while conversation.historyTokens < failedAt + conversation.budget.retryGrowthTokens {
            FoldFixture.exchange(conversation, "\(conversation.exchanges.count)")
        }
        #expect(await failing.runIfDue(conversation, trigger: .idle) != nil)
    }
}
