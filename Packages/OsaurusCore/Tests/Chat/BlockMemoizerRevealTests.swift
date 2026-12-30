//
//  BlockMemoizerRevealTests.swift
//
//  The thread holds only the latest blocks (80 while streaming, 400 idle).
//  The minimap must still list every user message, and jumping to one must
//  bring its row back.
//

import Foundation
import Testing

@testable import OsaurusCore

@MainActor
struct BlockMemoizerRevealTests {
    private func conversation(exchanges: Int) -> [ChatTurn] {
        (0 ..< exchanges).flatMap { i in
            [
                ChatTurn(role: .user, content: "question \(i)"),
                ChatTurn(role: .assistant, content: "answer \(i)"),
            ]
        }
    }

    private func blocks(_ memoizer: BlockMemoizer, _ turns: [ChatTurn], streaming: Bool) -> [ContentBlock] {
        memoizer.blocks(
            from: turns, streamingTurnId: streaming ? turns.last?.id : nil, agentName: "Assistant")
    }

    @Test
    func minimapListsEveryUserMessageWhileTheThreadIsWindowed() {
        let turns = conversation(exchanges: 300)
        let visible = blocks(BlockMemoizer(), turns, streaming: true)
        #expect(!visible.contains { $0.turnId == turns[0].id })

        let markers = ChatMinimap.markers(for: turns, sessionSource: .chat)
        #expect(markers.map(\.id) == turns.filter { $0.role == .user }.map(\.id))
        #expect(markers.first?.preview == "question 0")
    }

    @Test(arguments: [true, false])
    func revealBringsBackATurnTrimmedFromTheCache(streaming: Bool) {
        let turns = conversation(exchanges: 300)
        let memoizer = BlockMemoizer()
        let windowed = blocks(memoizer, turns, streaming: streaming)
        #expect(!windowed.contains { $0.turnId == turns[0].id })

        memoizer.reveal(turnId: turns[0].id)
        let revealed = blocks(memoizer, turns, streaming: streaming)
        #expect(revealed.contains { $0.id == "usermsg-\(turns[0].id.uuidString)" })
        #expect(Set(revealed.map(\.id)).count == revealed.count)

        #expect(memoizer.endReveal())
        #expect(blocks(memoizer, turns, streaming: streaming) == windowed)
        #expect(!memoizer.endReveal())
    }

    @Test
    func revealedTurnStaysThroughDeltasAndNewTurns() {
        var turns = conversation(exchanges: 300)
        let memoizer = BlockMemoizer()
        _ = blocks(memoizer, turns, streaming: true)
        memoizer.reveal(turnId: turns[10].id)

        _ = blocks(memoizer, turns, streaming: true)
        turns[turns.count - 1].appendContent(" and more")
        #expect(blocks(memoizer, turns, streaming: true).contains { $0.turnId == turns[10].id })

        turns += conversation(exchanges: 1)
        #expect(blocks(memoizer, turns, streaming: true).contains { $0.turnId == turns[10].id })
        #expect(blocks(memoizer, turns, streaming: false).contains { $0.turnId == turns[10].id })
    }

    @Test
    func clearDropsTheRevealUnlessTheSameConversationReloads() {
        let turns = conversation(exchanges: 300)
        let memoizer = BlockMemoizer()
        memoizer.reveal(turnId: turns[0].id)

        memoizer.clear(keepingReveal: true)
        #expect(blocks(memoizer, turns, streaming: false).contains { $0.turnId == turns[0].id })

        memoizer.clear()
        #expect(!blocks(memoizer, turns, streaming: false).contains { $0.turnId == turns[0].id })
    }

    @Test
    func revealingAMissingTurnKeepsTheNormalWindow() {
        let turns = conversation(exchanges: 300)
        let memoizer = BlockMemoizer()
        let windowed = blocks(memoizer, turns, streaming: false)
        memoizer.reveal(turnId: UUID())
        #expect(blocks(memoizer, turns, streaming: false) == windowed)
    }
}
