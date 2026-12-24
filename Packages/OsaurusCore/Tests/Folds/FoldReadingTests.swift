//
//  FoldReadingTests.swift
//
//  `read_fold` and host unpacking. No model runs.
//

import Foundation
import Testing

@testable import OsaurusCore

@Suite @MainActor
struct FoldReadingTests {
    private func folded(_ edit: (inout FoldConfig) -> Void = { _ in }) async -> HomeConversation {
        let conversation = HomeConversation(budget: FoldFixture.budget(2000, edit))
        FoldFixture.exchange(conversation, "long", result: 900)
        for index in 0..<9 { FoldFixture.exchange(conversation, "\(index)") }
        _ = await FoldPass(writer: ScriptedFoldWriter(), episodes: nil).run(conversation, trigger: .idle)
        return conversation
    }

    @Test
    func thePartsOfAFoldHoldEveryCharacterOfItsTurns() async throws {
        let conversation = await folded { $0.readMaxCharacters = 500 }
        for fold in conversation.state.folds {
            let first = try await FoldReader.read(fold.handle, level: .turns, query: nil, part: nil, in: conversation)
            var all = first.text
            for part in 1..<first.parts {
                let next = try await FoldReader.read(fold.handle, level: .turns, query: nil, part: part + 1, in: conversation)
                #expect(next.text.count <= 500)
                all += next.text
            }
            for turn in conversation.turns where fold.coveredTurnIDs.contains(turn.id) {
                guard let content = turn.message.content else { continue }
                #expect(all.contains(content), "\(fold.handle) lost a turn")
            }
        }
        let result = try #require(conversation.state.resultFolds.first)
        let read = try await FoldReader.read(result.handle, level: .turns, query: nil, part: nil, in: conversation)
        #expect(read.text.contains("result long"))
        #expect(read.parts > 1)
    }

    @Test
    func aQueryReturnsTheClosestPart() async throws {
        let conversation = HomeConversation(budget: FoldFixture.budget(2000) { $0.readMaxCharacters = 60 })
        conversation.appendUser("What did the plumber say about the boiler?")
        conversation.append([ChatMessage(role: "assistant", content: "The valve costs 84 euros and comes on Friday.")])
        for index in 0..<9 { FoldFixture.exchange(conversation, "\(index)") }
        _ = await FoldPass(writer: ScriptedFoldWriter(), episodes: nil).run(conversation, trigger: .idle)
        let embed: FoldReader.Embed = { texts in texts.map { $0.contains("valve") ? [1, 0] : [0, 1] } }
        let hit = try await FoldReader.read("F1", level: .turns, query: "valve price", part: nil, in: conversation, embed: embed)
        #expect(hit.text.contains("84 euros"))
        #expect(hit.part == 2)
        // With no reading, the first part and a way to read more.
        struct Down: Error {}
        let none = try await FoldReader.read(
            "F1", level: .turns, query: "valve price", part: nil, in: conversation, embed: { _ in throw Down() })
        #expect(none.part == 1)
        #expect(none.parts > 1)
    }

    @Test
    func theToolAnswersOnlyInsideItsConversation() async throws {
        let conversation = await folded()
        let tool = ReadFoldTool()
        #expect(try await tool.execute(argumentsJSON: #"{"fold":"F1"}"#).contains(#""ok":false"#))
        try await ReadFoldTool.$conversation.withValue(conversation) {
            let summary = try await tool.execute(argumentsJSON: #"{"fold":"F1","level":"summary"}"#)
            #expect(summary.contains("Decision"))
            #expect(try await tool.execute(argumentsJSON: #"{"fold":"F1"}"#).contains("User: question"))
            #expect(try await tool.execute(argumentsJSON: #"{"fold":"F99"}"#).contains("Folds: F1"))
            #expect(try await tool.execute(argumentsJSON: #"{"fold":"F1","part":99}"#).contains(#""ok":false"#))
        }
    }

    @Test
    func theHostAttachesOnlyWhatThePromptNoLongerShowsInFull() async throws {
        let conversation = await folded()
        let close = FixedRecall(scores: [1: 0.99, 2: 0.7])
        #expect(await FoldUnpacker.block(for: "the trip", in: conversation, recall: close).block == nil)

        var state = conversation.state
        state.folds[0].depth = .outOfContext
        _ = conversation.apply(state)
        let block = try #require(await FoldUnpacker.block(for: "the trip", in: conversation, recall: close).block)
        #expect(block.contains(state.folds[0].summary))
        #expect(!block.contains("question"), "summaries only, never original turns")
        let far = FixedRecall(scores: [1: conversation.budget.config.unpackMinSimilarity - 0.01])
        #expect(await FoldUnpacker.block(for: "the trip", in: conversation, recall: far).block == nil)
        #expect(await FoldUnpacker.block(for: "the trip", in: conversation, recall: FixedRecall(scores: [:])).block == nil)
    }

    @Test
    func unpackedContentAppendsAndLeavesAtTheNextPass() async throws {
        let conversation = await folded()
        let before = FoldFixture.bytes(conversation.messages())
        conversation.appendUser("And the trip?", prefix: "[time]\n", unpacked: "[Earlier topic F1]")
        let call = ToolCall(id: "c", type: "function", function: ToolCallFunction(name: "read_fold", arguments: "{}"))
        conversation.append([
            ChatMessage(role: "assistant", content: nil, tool_calls: [call], tool_call_id: nil),
            ChatMessage(role: "tool", content: "original turns", tool_calls: nil, tool_call_id: "c"),
            ChatMessage(role: "assistant", content: "Lisbon."),
        ])
        let with = conversation.messages()
        #expect(FoldFixture.bytes(with).starts(with: before))
        #expect(with[with.count - 4].content == "[time]\n[Earlier topic F1]\n\nAnd the trip?")

        FoldFixture.exchange(conversation, "next")
        let record = await FoldPass(writer: ScriptedFoldWriter(), episodes: nil).run(conversation, trigger: .idle)
        #expect(record.droppedUnpacks == 2)
        let after = conversation.messages().compactMap(\.content)
        #expect(after.contains("[time]\nAnd the trip?"))
        #expect(after.contains(ReadFoldTool.droppedStub))
        #expect(!after.contains("original turns"))
    }

    @Test
    func noticesKeepTheirPlaceAndAreNotResults() {
        let conversation = HomeConversation(budget: FoldFixture.budget(2000))
        let call = ToolCall(id: "c", type: "function", function: ToolCallFunction(name: "time", arguments: "{}"))
        conversation.appendUser("Time?")
        let rest = [
            ChatMessage(role: "assistant", content: nil, tool_calls: [call], tool_call_id: nil),
            ChatMessage(role: "tool", content: "noon", tool_calls: nil, tool_call_id: "c"),
            ChatMessage(role: "tool", content: "[System Notice] 1 left", tool_calls: nil, tool_call_id: "c"),
            ChatMessage(role: "user", content: "[System Notice] answer now"),
            ChatMessage(role: "assistant", content: "Noon."),
        ]
        conversation.append(rest)
        #expect(conversation.turns.map(\.kind) == [.user, .assistant, .toolResult, .notice, .notice, .assistant])
        #expect(conversation.exchanges.count == 1)
        #expect(FoldFixture.bytes(Array(conversation.messages().dropFirst())) == FoldFixture.bytes(rest))
    }
}
