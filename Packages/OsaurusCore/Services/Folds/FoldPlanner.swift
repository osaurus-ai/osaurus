//
//  FoldPlanner.swift
//  osaurus
//
//  Which spans may fold, by rule and size only. Bulky tool results go first,
//  then settled topics, then the oldest turns. The newest exchanges and
//  anything held (a pending approval, an unanswered question, a running
//  job) stay. Nothing here reads what a message says.
//

import Foundation

enum FoldPlanner {
    /// The first exchange of the live tail.
    static func liveTailStart(_ exchanges: [HomeConversation.Exchange], budget: FoldBudget) -> Int {
        var start = exchanges.count
        var tokens = 0
        while start > 0 {
            tokens += exchanges[start - 1].turns.reduce(0) { $0 + ContextBudgetManager.estimateTokens(forMessage: $1.message) }
            let kept = exchanges.count - start
            if kept >= budget.config.liveTailMinExchanges, tokens > budget.liveTailTokens { break }
            start -= 1
        }
        return start
    }

    /// Exchanges that may fold now, oldest first, by index.
    static func foldable(
        _ exchanges: [HomeConversation.Exchange], state: FoldState, holds: [UUID: FoldHold], budget: FoldBudget
    ) -> [Int] {
        let covered = Set(state.folds.flatMap(\.coveredTurnIDs))
        return exchanges.indices.prefix(liveTailStart(exchanges, budget: budget)).filter { index in
            exchanges[index].ids.allSatisfy { !covered.contains($0) && holds[$0] == nil }
        }
    }

    /// Long results in those exchanges that still stand in full, oldest first.
    static func bulkyResults(
        _ exchanges: [HomeConversation.Exchange], in foldable: [Int], state: FoldState, budget: FoldBudget
    ) -> [HomeTurn] {
        let folded = Set(state.resultFolds.map(\.turnID))
        return foldable.flatMap { exchanges[$0].turns }.filter {
            $0.kind == .toolResult && !folded.contains($0.id) && !state.droppedUnpackTurnIDs.contains($0.id)
                && ContextBudgetManager.estimateTokens(for: $0.message.content) >= budget.config.bulkyResultTokens
        }
    }

    /// How many of these exchanges, oldest first, fit in one fold call of
    /// `limit` tokens. At least one, however long it is.
    static func requestCount(_ exchanges: [FoldRequest.Exchange], limit: Int) -> Int {
        var tokens = 0
        for (count, exchange) in exchanges.enumerated() {
            tokens += exchange.lines.reduce(0) { $0 + ContextBudgetManager.estimateTokens(for: $1) }
            if count > 0, tokens > limit { return count }
        }
        return exchanges.count
    }

    /// Turns that carry unpacked fold content, except in the newest exchange.
    static func unpacks(_ exchanges: [HomeConversation.Exchange], state: FoldState) -> Set<UUID> {
        var ids: Set<UUID> = []
        for turn in exchanges.dropLast().flatMap(\.turns) {
            let isRead = turn.kind == .toolResult && turn.tool == ReadFoldTool.toolName
            if turn.unpacked != nil || isRead { ids.insert(turn.id) }
        }
        return ids.subtracting(state.droppedUnpackTurnIDs)
    }

    /// Folds to shorten when every span that may fold has folded and the
    /// history is still too long, each with its next depth. Oldest first:
    /// folds a newer one of their topic replaces, then settled topics, then
    /// stubs that are already title lines, then topics with open items.
    static func nextToShorten(_ state: FoldState) -> (index: Int, depth: FoldDepth)? {
        let newest = Set(state.topics.map(\.number))
        func first(_ depth: FoldDepth, where matches: (TopicFold) -> Bool) -> Int? {
            state.folds.firstIndex { $0.depth == depth && $0.isSaving != true && matches($0) }
        }
        if let index = first(.summary, where: { !newest.contains($0.number) }) { return (index, .title) }
        if let index = first(.summary, where: \.openItems.isEmpty) { return (index, .title) }
        if let index = first(.title, where: { !newest.contains($0.number) || $0.openItems.isEmpty }) {
            return (index, .outOfContext)
        }
        return first(.summary, where: { _ in true }).map { ($0, .title) }
    }

    /// Drafted groups in the order they fold: settled before active, then
    /// oldest first.
    static func order(_ groups: [FoldDraft.Group]) -> [FoldDraft.Group] {
        groups.sorted { a, b in
            a.isSettled != b.isSettled ? a.isSettled : (a.exchanges.first ?? 0) < (b.exchanges.first ?? 0)
        }
    }
}
