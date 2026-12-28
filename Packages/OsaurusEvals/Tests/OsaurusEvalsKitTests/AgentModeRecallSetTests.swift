//
//  AgentModeRecallSetTests.swift
//
//  The two recall sets of the Stage 4 follow-up: answerable from what they
//  script, folded at least twice at a real window size, and never folded in
//  the unfolded arm. No model runs.
//

import Foundation
import Testing

@testable import OsaurusCore
@testable import OsaurusEvalsKit

@Suite @MainActor
struct AgentModeRecallSetTests {
    private static let fixtures = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Fixtures")

    private struct EmptyWriter: FoldWriter {
        func write(_ request: FoldRequest, config: FoldConfig) async throws -> String {
            let topics = request.exchanges.map { #"{"exchanges":[\#($0.index)],"title":"T","summary":"S."}"# }
            return #"{"topics":[\#(topics.joined(separator: ","))]}"#
        }
    }

    private static func load(_ set: String) throws -> [AgentModeFoldCase] {
        try AgentModeFoldCase.load(fixtures.appendingPathComponent(set), filter: nil)
    }

    @Test(arguments: ["FoldRecallSet1", "FoldRecallSet2", "FoldRecallSet3"])
    func everyFactIsInItsExchangeAndOneConversationMixesLanguages(set: String) throws {
        let cases = try Self.load(set)
        #expect(cases.count == 3)
        #expect(cases.contains { $0.tags.contains { $0.hasPrefix("lang:") } })
        for foldCase in cases {
            #expect([32_768, 131_072].contains(foldCase.contextWindow))
            #expect(Set(foldCase.facts.map(\.id)).count == foldCase.facts.count)
            for fact in foldCase.facts {
                let text = foldCase.exchanges[fact.exchange].messages.map(\.content).joined(separator: "\n")
                #expect(fact.isIn(text), "\(foldCase.id) \(fact.id)")
            }
            #expect(Set(foldCase.questions.compactMap(\.fact)) == Set(foldCase.facts.map(\.id)))
            #expect(foldCase.questions.contains { $0.kind == "absent" })
        }
    }

    @Test(arguments: ["FoldRecallSet1", "FoldRecallSet2", "FoldRecallSet3"])
    func everyConversationFoldsAtLeastTwiceBeforeItsQuestions(set: String) async throws {
        let config = try #require(AgentModeRuntimeConfig.bundled?.folds)
        for foldCase in try Self.load(set) {
            let home = OrchestratorEvalHome(
                conversation: HomeConversation(budget: FoldBudget(config: config, contextWindow: foldCase.contextWindow)),
                pass: FoldPass(writer: EmptyWriter(), episodes: nil), recall: EmbeddingFoldRecall())
            for exchange in foldCase.exchanges {
                home.script(exchange.messages)
                if exchange.idleAfter { await home.idle() } else { await home.settle() }
            }
            #expect(home.passes.filter { $0.folds > 0 }.count >= 2, "\(foldCase.id): \(home.passes.count) passes")
            let states = foldCase.facts.map { AgentModeFolds.state(of: $0, in: home.folds()) }
            #expect(states.filter { $0.fold != nil }.count * 2 > states.count, "\(foldCase.id)")
            #expect(!states.contains { $0.isLost })
        }
    }

    @Test(arguments: ["FoldRecallSet1", "FoldRecallSet2", "FoldRecallSet3"])
    func theUnfoldedArmNeverFolds(set: String) async throws {
        for foldCase in try Self.load(set) {
            let home = try #require(OrchestratorEvalHome(model: "none", contextWindow: 200_000, unfolded: true))
            for exchange in foldCase.exchanges { home.script(exchange.messages) }
            // The live turns that follow add a few thousand tokens.
            #expect(home.historyTokens < 100_000)
            #expect(!home.foldIsDue)
            await home.idle()
            #expect(home.passes.isEmpty)
        }
    }
}
