//
//  FoldPrepared.swift
//  osaurus
//
//  A fold pass in two steps: folds written on a copy of the fold state, and
//  one synchronous step that applies them. `FoldPass.run` does both at once.
//

import Foundation

extension FoldPass {
    /// Folds written ahead of the pass that will apply them.
    struct Prepared {
        let id = UUID()
        /// The state they were written for. They are of no use in another.
        let base: FoldState
        /// `base` with the long results and the settled topics folded.
        fileprivate(set) var next: FoldState
        /// What the model wrote, in order. `next` holds it joined by topic.
        fileprivate(set) var folds: [TopicFold] = []
        /// Topics with open items or recent mentions, which fold last.
        fileprivate(set) var unsettled: [FoldDraft.Group] = []
        /// Exchanges the model has placed in a topic.
        fileprivate(set) var placed: Set<Int> = []
        var problem: String?

        fileprivate var results: ArraySlice<ResultFold> { next.resultFolds.dropFirst(base.resultFolds.count) }
        var hasFolds: Bool { !(results.isEmpty && folds.isEmpty && unsettled.isEmpty) }
    }

    func prepare(_ conversation: HomeConversation) -> Prepared {
        Prepared(base: conversation.state, next: conversation.state)
    }

    /// Whether the history may be worked on again. When the last pass left it
    /// at this mark, another would likely end the same way until it has grown.
    func mayRetry(_ conversation: HomeConversation, from mark: Int) -> Bool {
        guard let last = conversation.state.passes.last, last.tokensAfter >= mark else { return true }
        return conversation.historyTokens >= last.tokensAfter + conversation.budget.retryGrowthTokens
    }

    /// Whether applying it would reach the low mark: now if the user is away,
    /// otherwise once the history has reached the high mark.
    func isEnough(_ prepared: Prepared, for conversation: HomeConversation, isAway: Bool = false) -> Bool {
        let budget = conversation.budget
        let growth = isAway ? 0 : max(0, budget.highWaterTokens - conversation.historyTokens)
        return tokens(conversation, prepared.next) + growth <= budget.lowWaterTokens
    }

    private func tokens(_ conversation: HomeConversation, _ state: FoldState) -> Int {
        ContextBudgetManager.estimateTokens(for: HomeConversation.render(conversation.turns, state: state))
    }

    private func foldable(_ prepared: Prepared, in conversation: HomeConversation) -> [Int] {
        FoldPlanner.foldable(
            conversation.exchanges, state: prepared.next, holds: conversation.holds, budget: conversation.budget
        ).filter { !prepared.placed.contains($0) }
    }

    /// Folds long tool results, which needs no model.
    func foldingResults(_ prepared: Prepared, of conversation: HomeConversation, isAway: Bool = false) -> Prepared {
        var out = prepared
        let turns = FoldPlanner.bulkyResults(
            conversation.exchanges, in: foldable(prepared, in: conversation), state: prepared.next, budget: conversation.budget)
        for turn in turns {
            if isEnough(out, for: conversation, isAway: isAway) { break }
            out.next.resultFolds.append(Self.resultFold(turn, state: out.next))
        }
        return out
    }

    /// Asks the model for one more piece. Nil when nothing is left to fold.
    func writingMore(_ prepared: Prepared, of conversation: HomeConversation, isAway: Bool) async throws -> Prepared? {
        let budget = conversation.budget
        let exchanges = conversation.exchanges
        let waiting = foldable(prepared, in: conversation).map {
            FoldRequest.Exchange(index: $0, lines: FoldRequest.lines(exchanges[$0].turns, config: budget.config))
        }
        guard !waiting.isEmpty else { return nil }
        // Nobody interrupts while the user is away, so a call may be longer.
        let limit = isAway ? budget.config.foldRequestTokens : budget.config.backgroundRequestTokens
        let piece = Array(waiting.prefix(FoldPlanner.requestCount(waiting, limit: limit)))
        let groups = try await draft(piece, of: exchanges, state: prepared.next, budget: budget).groups
        var out = prepared
        for group in FoldPlanner.order(groups.filter(\.isSettled)) {
            let fold = Self.fold(group, exchanges: exchanges, state: out.next, pass: out.base.passes.count + 1)
            out.folds.append(fold)
            if joinsTopics {
                _ = out.next.folds.join(
                    fold, order: Self.order(exchanges), stubCharacters: budget.config.joinedStubCharacters)
            } else {
                out.next.folds.append(fold)
            }
        }
        out.unsettled += groups.filter { !$0.isSettled }
        out.placed.formUnion(piece.map(\.index))
        return out
    }

    /// Whether anything it folds has to stay now.
    private func isHeld(_ prepared: Prepared, in conversation: HomeConversation) -> Bool {
        let folding = Set(prepared.folds.flatMap(\.coveredTurnIDs) + prepared.results.map(\.turnID))
        return conversation.exchanges.enumerated().contains { index, exchange in
            exchange.ids.contains { conversation.holds[$0] != nil }
                && (prepared.placed.contains(index) || exchange.ids.contains(where: folding.contains))
        }
    }

    /// Applies what was written, in the order a pass folds and only down to
    /// the low mark. Nil, with nothing changed, when the fold state has
    /// changed since or something it folds is on hold.
    func apply(
        _ prepared: Prepared, to conversation: HomeConversation, trigger: FoldPassRecord.Trigger, now: Date = Date()
    ) -> (record: FoldPassRecord, written: [Written])? {
        guard prepared.base == conversation.state, !isHeld(prepared, in: conversation) else { return nil }
        let exchanges = conversation.exchanges
        var progress = begin(conversation, trigger: trigger, now: now)
        func isLow() -> Bool { tokens(conversation, progress.next) <= conversation.budget.lowWaterTokens }
        for result in prepared.results where !isLow() {
            progress.next.resultFolds.append(result)
            progress.record.resultFolds.append(result.number)
        }
        for fold in prepared.folds where !isLow() { progress.add(fold, exchanges: exchanges) }
        for group in FoldPlanner.order(prepared.unsettled) where !isLow() {
            progress.add(
                Self.fold(group, exchanges: exchanges, state: progress.next, pass: progress.record.number), exchanges: exchanges)
        }
        progress.record.problem = prepared.problem
        let isExhausted = FoldPlanner.foldable(
            exchanges, state: progress.next, holds: conversation.holds, budget: conversation.budget
        ).isEmpty
        return (conclude(progress, on: conversation, mayShorten: isExhausted), progress.written)
    }
}
