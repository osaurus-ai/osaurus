//
//  FoldedTopicRows.swift
//  osaurus
//
//  Shows each folded topic of the Orchestrator's conversation as one row.
//  Display only: the transcript keeps every turn, in order.
//

import Foundation

struct FoldedTopicRows {
    /// The turns to draw, without those behind a closed row.
    let turns: [ChatTurn]
    /// Each row, and the turn it stands before; nil at the end.
    private let rows: [(block: ContentBlock, before: UUID?)]

    static func blockId(_ fold: TopicFold) -> String { "topic-\(fold.id.uuidString)" }

    static func label(title: String, messages: Int, isSaving: Bool) -> String {
        "\(title) · \(L("\(messages) messages"))" + (isSaving ? " · " + L("Saving…") : "")
    }

    /// The messages a person sees: each of theirs, and one reply to it however
    /// many steps the reply took.
    private static func messages(in fold: TopicFold, _ turns: [UUID: ChatTurn]) -> Int {
        var count = 0
        var isInReply = false
        for turn in fold.coveredTurnIDs.compactMap({ turns[$0] }) {
            if turn.role == .user {
                count += 1
                isInReply = false
            } else if turn.role == .assistant, !turn.contentIsEmpty, !isInReply {
                count += 1
                isInReply = true
            }
        }
        return count
    }

    /// An open topic's turns are drawn together under its row, though other
    /// topics may have come between them.
    init(turns all: [ChatTurn], folds: [TopicFold], expandedIds: Set<String>) {
        var foldAt: [UUID: TopicFold] = [:]
        var covered: Set<UUID> = []
        for fold in folds {
            if let first = fold.coveredTurnIDs.first { foldAt[first] = fold }
            covered.formUnion(fold.coveredTurnIDs)
        }
        let byID = Dictionary(all.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var drawn: [ChatTurn] = []
        var rows: [(block: ContentBlock, before: UUID?)] = []
        var waiting: [ContentBlock] = []
        func draw(_ turn: ChatTurn) {
            rows += waiting.map { ($0, turn.id) }
            waiting = []
            drawn.append(turn)
        }
        for turn in all {
            if let fold = foldAt[turn.id] {
                let id = Self.blockId(fold)
                waiting.append(
                    ContentBlock(
                        id: id, turnId: turn.id,
                        kind: .foldedTopic(
                            title: fold.title, messages: Self.messages(in: fold, byID), isSaving: fold.isSaving == true),
                        position: .only))
                if expandedIds.contains(id) {
                    let turns = fold.coveredTurnIDs.compactMap { byID[$0] }
                    turns.forEach(draw)
                    waiting.append(
                        ContentBlock(
                            id: "topicend-\(fold.id.uuidString)", turnId: turns.last?.id ?? turn.id,
                            kind: .topicEnd(topic: id), position: .only))
                }
            }
            if !covered.contains(turn.id) { draw(turn) }
        }
        self.turns = drawn
        self.rows = rows + waiting.map { ($0, nil) }
    }

    /// Puts the rows among the blocks drawn for `turns`. A row whose turn was
    /// cut from the top of a long transcript stays, at the top.
    func inserted(into blocks: [ContentBlock]) -> [ContentBlock] {
        guard !rows.isEmpty else { return blocks }
        let shown = Set(blocks.map(\.turnId))
        var before: [UUID: [ContentBlock]] = [:]
        var top: [ContentBlock] = []
        var end: [ContentBlock] = []
        for row in rows {
            guard let turn = row.before else { end.append(row.block); continue }
            if shown.contains(turn) {
                before[turn, default: []].append(row.block)
            } else if case .foldedTopic = row.block.kind {
                top.append(row.block)
            }
        }
        var out = top
        for block in blocks {
            if let rows = before.removeValue(forKey: block.turnId) { out += rows }
            out.append(block)
        }
        return out + end
    }
}
