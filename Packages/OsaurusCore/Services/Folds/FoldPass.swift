//
//  FoldPass.swift
//  osaurus
//
//  One compaction run, between turns only: the caller starts it after the
//  model stream and every tool result have drained. Everything it folds is
//  applied together, so the cache is invalidated once, from the earliest
//  changed position. The model is asked in pieces short enough to finish. When
//  one can't be used, the pass keeps what the earlier ones gave, leaves the
//  other turns as they are, and says so in its record.
//

import Foundation
import os

private let foldLogger = Logger(subsystem: "ai.osaurus", category: "topic_folds")

@MainActor
struct FoldPass {
    let writer: any FoldWriter
    let episodes: (any FoldEpisodeSink)?

    /// Runs a pass if the history has reached the high-water mark. When the
    /// last pass left it there, another would likely end the same way, so the
    /// user isn't made to wait for one until the history has grown.
    @discardableResult
    func runIfDue(_ conversation: HomeConversation, trigger: FoldPassRecord.Trigger, now: Date = Date()) async -> FoldPassRecord? {
        guard conversation.foldIsDue else { return nil }
        if trigger == .pressure, let last = conversation.state.passes.last,
            last.tokensAfter >= conversation.budget.highWaterTokens,
            conversation.historyTokens < last.tokensAfter + conversation.budget.retryGrowthTokens
        {
            return nil
        }
        return await run(conversation, trigger: trigger, now: now)
    }

    /// Runs a pass while the user is away, when nobody waits for it: from the
    /// lower idle mark, and always once one is due. When the last pass left
    /// the history at the idle mark, another would likely end the same way, so
    /// there is none below the high-water mark until the history has grown.
    @discardableResult
    func runWhileAway(_ conversation: HomeConversation, now: Date = Date()) async -> FoldPassRecord? {
        let mark = conversation.budget.idleWaterTokens
        if !conversation.foldIsDue {
            guard conversation.historyTokens >= mark else { return nil }
            if let last = conversation.state.passes.last, last.tokensAfter >= mark,
                conversation.historyTokens < last.tokensAfter + conversation.budget.retryGrowthTokens
            {
                return nil
            }
        }
        return await run(conversation, trigger: .idle, now: now)
    }

    func run(_ conversation: HomeConversation, trigger: FoldPassRecord.Trigger, now: Date = Date()) async -> FoldPassRecord {
        let started = ContinuousClock.now
        let budget = conversation.budget
        let turns = conversation.turns
        let exchanges = conversation.exchanges
        var next = conversation.state
        var record = FoldPassRecord(
            number: next.passes.count + 1, trigger: trigger, at: now, tokensBefore: conversation.historyTokens, tokensAfter: 0)
        func tokens() -> Int { ContextBudgetManager.estimateTokens(for: HomeConversation.render(turns, state: next)) }

        let unpacks = FoldPlanner.unpacks(exchanges, state: next)
        next.droppedUnpackTurnIDs.formUnion(unpacks)
        record.droppedUnpacks = unpacks.count

        let foldable = FoldPlanner.foldable(exchanges, state: next, holds: conversation.holds, budget: budget)
        for turn in FoldPlanner.bulkyResults(exchanges, in: foldable, state: next, budget: budget) {
            if tokens() <= budget.lowWaterTokens { break }
            let fold = ResultFold(
                number: (next.resultFolds.last?.number ?? 0) + 1, turnID: turn.id, tool: turn.tool ?? "tool",
                characters: turn.message.content?.count ?? 0)
            next.resultFolds.append(fold)
            record.resultFolds.append(fold.number)
        }

        var written: [(fold: TopicFold, at: Date)] = []
        if tokens() > budget.lowWaterTokens {
            if foldable.isEmpty {
                record.problem = "nothing left to fold"
            } else {
                func fold(_ groups: [FoldDraft.Group]) {
                    for group in FoldPlanner.order(groups) {
                        if tokens() <= budget.lowWaterTokens { break }
                        let fold = Self.fold(group, exchanges: exchanges, state: next, pass: record.number)
                        next.folds.append(fold)
                        record.folds.append(fold.number)
                        written.append((fold, exchanges[group.exchanges[0]].turns[0].at))
                    }
                }
                // Settled topics fold as they come; the others wait until
                // every piece has been asked for.
                var waiting = foldable.map {
                    FoldRequest.Exchange(index: $0, lines: FoldRequest.lines(exchanges[$0].turns, config: budget.config))
                }
                var unsettled: [FoldDraft.Group] = []
                while tokens() > budget.lowWaterTokens, !waiting.isEmpty {
                    let piece = Array(waiting.prefix(FoldPlanner.requestCount(waiting, budget: budget)))
                    waiting.removeFirst(piece.count)
                    do {
                        let groups = try await draft(piece, of: exchanges, state: next, budget: budget).groups
                        fold(groups.filter(\.isSettled))
                        unsettled += groups.filter { !$0.isSettled }
                    } catch {
                        record.problem = "no usable fold: \(error)"
                        break
                    }
                }
                fold(unsettled)
            }
        }

        // Shortening stubs waits for an idle rebuild unless there is nothing
        // else left: stubs alone would otherwise outgrow the budget while the
        // user stays, and start a pass every turn.
        if record.problem == nil || foldable.isEmpty {
            while tokens() > budget.lowWaterTokens, let (index, depth) = FoldPlanner.nextToShorten(next) {
                next.folds[index].depth = depth
                record.shortenedStubs += 1
            }
            if tokens() > budget.lowWaterTokens { record.problem = "everything foldable was folded" }
        }

        record.tokensAfter = tokens()
        next.passes.append(record)
        if let change = conversation.apply(next) {
            record.earliestChangedMessage = change.message
            record.earliestChangedByte = change.byte
            record.tokensReevaluated = change.tokensAfter
        }
        record.seconds = (ContinuousClock.now - started) / .seconds(1)
        conversation.updateLastPass(record)
        foldLogger.info(
            "fold pass \(record.number) \(record.trigger.rawValue, privacy: .public): \(record.tokensBefore) to \(record.tokensAfter) tokens, folds \(record.folds.count), results \(record.resultFolds.count), shortened \(record.shortenedStubs), first change at byte \(record.earliestChangedByte ?? -1), re-evaluated \(record.tokensReevaluated), problem \(record.problem ?? "none", privacy: .public)"
        )
        for (fold, at) in written { await episodes?.record(fold, conversation: conversation.id, at: at) }
        return record
    }

    /// One call, and a second only if the first reply couldn't be used.
    private func draft(
        _ piece: [FoldRequest.Exchange], of exchanges: [HomeConversation.Exchange], state: FoldState, budget: FoldBudget
    ) async throws -> FoldDraft {
        let tail = FoldPlanner.liveTailStart(exchanges, budget: budget)
        let topics = state.topics
        let request = FoldRequest(
            exchanges: piece, topics: topics,
            recent: exchanges[tail...].compactMap { $0.turns.first?.message.content }.map {
                FoldRequest.clip($0, to: budget.config.foldResultCharacters)
            })
        let numbers = Set(topics.map(\.number))
        let candidates = piece.map(\.index)
        do {
            return try FoldDraft.parse(try await writer.write(request, config: budget.config), candidates: candidates, topics: numbers)
        } catch is FoldDraft.ParseError {
            return try FoldDraft.parse(try await writer.write(request, config: budget.config), candidates: candidates, topics: numbers)
        }
    }

    private static func fold(
        _ group: FoldDraft.Group, exchanges: [HomeConversation.Exchange], state: FoldState, pass: Int
    ) -> TopicFold {
        TopicFold(
            id: UUID(), number: (state.folds.map(\.number).max() ?? 0) + 1,
            topicID: group.continues.flatMap { state.fold(number: $0)?.topicID } ?? UUID(), title: group.title,
            line: group.line, summary: group.summary, decisions: group.decisions, openItems: group.openItems,
            references: group.references, coveredTurnIDs: group.exchanges.flatMap { exchanges[$0].ids }, createdInPass: pass)
    }

    /// The changes to stubs that wait for the user to be away: a settled
    /// topic's stub shrinks to its title line and later leaves the prompt,
    /// and an older fold shrinks once a newer one continues its topic.
    /// Returns whether anything changed.
    @discardableResult
    static func idleRebuild(_ conversation: HomeConversation) -> Bool {
        var next = conversation.state
        let config = conversation.budget.config
        let newest = Set(next.topics.map(\.number))
        let settled = Set(next.topics.filter(\.openItems.isEmpty).map(\.topicID))
        for index in next.folds.indices {
            let fold = next.folds[index]
            let age = next.passes.count - fold.createdInPass
            var depth = fold.depth
            if !newest.contains(fold.number) { depth = max(depth, .title) }
            if settled.contains(fold.topicID) {
                if age >= config.titleAfterPasses { depth = max(depth, .title) }
                if age >= config.outOfContextAfterPasses { depth = .outOfContext }
            }
            next.folds[index].depth = depth
        }
        guard next != conversation.state else { return false }
        _ = conversation.apply(next)
        return true
    }
}

/// Where a fold's memory episode goes. The fold and the episode come from the
/// same model call.
protocol FoldEpisodeSink: Sendable {
    func record(_ fold: TopicFold, conversation: UUID, at: Date) async
}

struct MemoryFoldEpisodes: FoldEpisodeSink {
    let agentId: String
    let model: String
    var database = MemoryDatabase.shared

    static func episode(_ fold: TopicFold, conversation: UUID, agentId: String, model: String, at: Date) -> Episode {
        Episode(
            agentId: agentId, conversationId: conversation.uuidString, summary: fold.summary, topicsCSV: fold.title,
            decisions: fold.decisions.joined(separator: "\n"), actionItems: fold.openItems.joined(separator: "\n"),
            tokenCount: ContextBudgetManager.estimateTokens(for: fold.summary), model: model,
            conversationAt: ISO8601DateFormatter().string(from: at))
    }

    func record(_ fold: TopicFold, conversation: UUID, at: Date) async {
        var episode = Self.episode(fold, conversation: conversation, agentId: agentId, model: model, at: at)
        do {
            episode.id = try database.insertEpisode(episode)
            await MemorySearchService.shared.indexEpisode(episode)
        } catch {
            foldLogger.error("fold \(fold.number) has no episode: \(error.localizedDescription, privacy: .public)")
        }
    }
}
