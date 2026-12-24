//
//  AgentModeFoldCaseTests.swift
//
//  The fold dev cases must be answerable from what they script, and long
//  enough to fold at least twice. No model runs.
//

import Foundation
import Testing

@testable import OsaurusCore
@testable import OsaurusEvalsKit

@Suite @MainActor
struct AgentModeFoldCaseTests {
    private static let directory = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Fixtures/FoldCases")

    /// One topic per exchange, with nothing of the exchange in it.
    private struct EmptyWriter: FoldWriter {
        func write(_ request: FoldRequest, config: FoldConfig) async throws -> String {
            let topics = request.exchanges.map { #"{"exchanges":[\#($0.index)],"title":"T","summary":"S."}"# }
            return #"{"topics":[\#(topics.joined(separator: ","))]}"#
        }
    }

    @Test
    func everyFactIsInItsExchangeAndEveryQuestionHasOne() throws {
        let cases = try AgentModeFoldCase.load(Self.directory, filter: nil)
        #expect(cases.count == 6)
        for foldCase in cases {
            let ids = Set(foldCase.facts.map(\.id))
            #expect(ids.count == foldCase.facts.count)
            for fact in foldCase.facts {
                let text = foldCase.exchanges[fact.exchange].messages.map(\.content).joined(separator: "\n")
                #expect(fact.isIn(text), "\(foldCase.id) \(fact.id)")
            }
            for question in foldCase.questions {
                #expect((question.kind == "absent") == (question.fact == nil))
                if let fact = question.fact { #expect(ids.contains(fact)) }
            }
            #expect(foldCase.questions.contains { $0.kind == "absent" })
        }
    }

    @Test
    func everyConversationFoldsAtLeastTwiceBeforeItsQuestions() async throws {
        let config = try #require(AgentModeRuntimeConfig.bundled?.folds)
        for foldCase in try AgentModeFoldCase.load(Self.directory, filter: nil) {
            let home = OrchestratorEvalHome(
                conversation: HomeConversation(budget: FoldBudget(config: config, contextWindow: foldCase.contextWindow)),
                pass: FoldPass(writer: EmptyWriter(), episodes: nil), recall: EmbeddingFoldRecall())
            for exchange in foldCase.exchanges {
                home.script(exchange.messages)
                if exchange.idleAfter { await home.idle() } else { await home.settle() }
            }
            #expect(home.passes.filter { $0.folds > 0 }.count >= 2, "\(foldCase.id): \(home.passes.count) passes")
            // A stub that says nothing still loses nothing: the turns hold it.
            let states = foldCase.facts.map { AgentModeFolds.state(of: $0, in: home.folds()) }
            #expect(states.contains { $0.fold != nil && !$0.inStub })
            #expect(!states.contains { $0.isLost })
        }
    }
}
