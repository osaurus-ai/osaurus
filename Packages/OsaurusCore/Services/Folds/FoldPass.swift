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

let foldLogger = Logger(subsystem: "ai.osaurus", category: "topic_folds")

@MainActor
struct FoldPass {
    let writer: any FoldWriter
    let episodes: (any FoldEpisodeSink)?
    /// One fold for each topic. The background pass sets it.
    var joinsTopics = false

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

    /// A fold and when its first turn was sent.
    typealias Written = (fold: TopicFold, at: Date)

    /// A pass under way, on a copy of the fold state.
    struct Progress {
        var next: FoldState
        var record: FoldPassRecord
        var written: [Written] = []
        /// Set when folds are joined by topic.
        let joinedStubCharacters: Int?
        let started = ContinuousClock.now

        mutating func add(_ fold: TopicFold, exchanges: [HomeConversation.Exchange]) {
            let first = fold.coveredTurnIDs.first
            let at = exchanges.lazy.flatMap(\.turns).first(where: { $0.id == first })?.at
            guard let joinedStubCharacters else {
                next.folds.append(fold)
                record.folds.append(fold.number)
                if let at { written.append((fold, at)) }
                return
            }
            let order = FoldPass.order(exchanges)
            let number = next.folds.join(fold, order: order, stubCharacters: joinedStubCharacters)
            if !record.folds.contains(number) { record.folds.append(number) }
            record.pieces = (record.pieces ?? 0) + 1
            // One episode for what this pass adds to a topic.
            if let index = written.firstIndex(where: { $0.fold.topicID == fold.topicID }) {
                written[index].fold = written[index].fold.joined(with: fold, order: order, stubCharacters: joinedStubCharacters)
                if let at { written[index].at = min(written[index].at, at) }
            } else if let at {
                written.append((fold, at))
            }
        }
    }

    /// Starts a pass by dropping unpacked content.
    func begin(_ conversation: HomeConversation, trigger: FoldPassRecord.Trigger, now: Date) -> Progress {
        var next = conversation.state
        next.showChanges()
        var record = FoldPassRecord(
            number: next.passes.count + 1, trigger: trigger, at: now, tokensBefore: conversation.historyTokens, tokensAfter: 0)
        let unpacks = FoldPlanner.unpacks(conversation.exchanges, state: next)
        next.droppedUnpackTurnIDs.formUnion(unpacks)
        record.droppedUnpacks = unpacks.count
        return Progress(
            next: next, record: record,
            joinedStubCharacters: joinsTopics ? conversation.budget.config.joinedStubCharacters : nil)
    }

    func run(_ conversation: HomeConversation, trigger: FoldPassRecord.Trigger, now: Date = Date()) async -> FoldPassRecord {
        let budget = conversation.budget
        let turns = conversation.turns
        let exchanges = conversation.exchanges
        var progress = begin(conversation, trigger: trigger, now: now)
        func tokens() -> Int { ContextBudgetManager.estimateTokens(for: HomeConversation.render(turns, state: progress.next)) }

        let foldable = FoldPlanner.foldable(exchanges, state: progress.next, holds: conversation.holds, budget: budget)
        for turn in FoldPlanner.bulkyResults(exchanges, in: foldable, state: progress.next, budget: budget) {
            if tokens() <= budget.lowWaterTokens { break }
            let fold = Self.resultFold(turn, state: progress.next)
            progress.next.resultFolds.append(fold)
            progress.record.resultFolds.append(fold.number)
        }

        if tokens() > budget.lowWaterTokens {
            if foldable.isEmpty {
                progress.record.problem = "nothing left to fold"
            } else {
                func fold(_ groups: [FoldDraft.Group]) {
                    for group in FoldPlanner.order(groups) {
                        if tokens() <= budget.lowWaterTokens { break }
                        progress.add(
                            Self.fold(group, exchanges: exchanges, state: progress.next, pass: progress.record.number),
                            exchanges: exchanges)
                    }
                }
                // Settled topics fold as they come; the others wait until
                // every piece has been asked for.
                var waiting = foldable.map {
                    FoldRequest.Exchange(index: $0, lines: FoldRequest.lines(exchanges[$0].turns, config: budget.config))
                }
                var unsettled: [FoldDraft.Group] = []
                while tokens() > budget.lowWaterTokens, !waiting.isEmpty {
                    let piece = Array(waiting.prefix(FoldPlanner.requestCount(waiting, limit: budget.config.foldRequestTokens)))
                    waiting.removeFirst(piece.count)
                    do {
                        let groups = try await draft(piece, of: exchanges, state: progress.next, budget: budget).groups
                        fold(groups.filter(\.isSettled))
                        unsettled += groups.filter { !$0.isSettled }
                    } catch {
                        progress.record.problem = "no usable fold: \(error)"
                        break
                    }
                }
                fold(unsettled)
            }
        }

        let record = conclude(
            progress, on: conversation, mayShorten: progress.record.problem == nil || foldable.isEmpty)
        await remember(progress.written, of: conversation.id)
        return record
    }

    /// Applies the pass and logs what it did.
    func conclude(_ progress: Progress, on conversation: HomeConversation, mayShorten: Bool) -> FoldPassRecord {
        var next = progress.next
        var record = progress.record
        let budget = conversation.budget
        let turns = conversation.turns
        func tokens() -> Int { ContextBudgetManager.estimateTokens(for: HomeConversation.render(turns, state: next)) }

        // Shortening stubs waits for an idle rebuild unless there is nothing
        // else left: stubs alone would otherwise outgrow the budget while the
        // user stays, and start a pass every turn.
        if mayShorten {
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
        record.seconds = (ContinuousClock.now - progress.started) / .seconds(1)
        record.waitedSeconds = record.trigger == .pressure ? record.seconds : 0
        conversation.updateLastPass(record)
        foldLogger.info(
            "fold pass \(record.number) \(record.trigger.rawValue, privacy: .public): \(record.tokensBefore) to \(record.tokensAfter) tokens, folds \(record.folds.count), results \(record.resultFolds.count), shortened \(record.shortenedStubs), first change at byte \(record.earliestChangedByte ?? -1), re-evaluated \(record.tokensReevaluated), problem \(record.problem ?? "none", privacy: .public)"
        )
        return record
    }

    /// Writes the memory episode of each fold.
    func remember(_ written: [Written], of conversation: UUID) async {
        for (fold, at) in written { await episodes?.record(fold, conversation: conversation, at: at) }
    }

    /// One call, and a second only if the first reply couldn't be used.
    func draft(
        _ piece: [FoldRequest.Exchange], of exchanges: [HomeConversation.Exchange], state: FoldState, budget: FoldBudget
    ) async throws -> FoldDraft {
        let tail = FoldPlanner.liveTailStart(exchanges, budget: budget)
        let topics = state.topics.filter { $0.isClosed != true }
        let request = FoldRequest(
            exchanges: piece, topics: topics,
            recent: exchanges[tail...].compactMap { $0.turns.first?.message.content }.map {
                FoldRequest.clip($0, to: budget.config.foldResultCharacters)
            })
        return try await draft(request, config: budget.config)
    }

    func draft(_ request: FoldRequest, config: FoldConfig) async throws -> FoldDraft {
        let numbers = Set(request.topics.map(\.number))
        let candidates = request.exchanges.map(\.index)
        do {
            return try FoldDraft.parse(try await writer.write(request, config: config), candidates: candidates, topics: numbers)
        } catch is FoldDraft.ParseError {
            return try FoldDraft.parse(try await writer.write(request, config: config), candidates: candidates, topics: numbers)
        }
    }

    /// Each turn's place in the transcript.
    nonisolated static func order(_ exchanges: [HomeConversation.Exchange]) -> [UUID: Int] {
        Dictionary(exchanges.flatMap(\.ids).enumerated().map { ($0.element, $0.offset) }, uniquingKeysWith: { a, _ in a })
    }

    static func resultFold(_ turn: HomeTurn, state: FoldState) -> ResultFold {
        ResultFold(
            number: (state.resultFolds.last?.number ?? 0) + 1, turnID: turn.id, tool: turn.tool ?? "tool",
            characters: turn.message.content?.count ?? 0)
    }

    static func fold(
        _ group: FoldDraft.Group, exchanges: [HomeConversation.Exchange], state: FoldState, pass: Int
    ) -> TopicFold {
        TopicFold(
            id: UUID(), number: nextNumber(state),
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
        next.showChanges()
        // A late summary is in its stub now, so the message that carried it
        // doesn't have to.
        if next != conversation.state {
            next.droppedUnpackTurnIDs.formUnion(FoldPlanner.unpacks(conversation.exchanges, state: next))
        }
        let config = conversation.budget.config
        let newest = Set(next.topics.map(\.number))
        let settled = Set(next.topics.filter(\.openItems.isEmpty).map(\.topicID))
        for index in next.folds.indices where next.folds[index].isSaving != true {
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
        let pieces = fold.pieces
        let summary = pieces.map(\.summary).joined(separator: "\n")
        return Episode(
            agentId: agentId, conversationId: conversation.uuidString, summary: summary, topicsCSV: fold.title,
            decisions: pieces.flatMap(\.decisions).joined(separator: "\n"),
            actionItems: pieces.flatMap(\.openItems).joined(separator: "\n"),
            tokenCount: ContextBudgetManager.estimateTokens(for: summary), model: model,
            conversationAt: ISO8601DateFormatter().string(from: at))
    }

    func record(_ fold: TopicFold, conversation: UUID, at: Date) async {
        var episode = Self.episode(fold, conversation: conversation, agentId: agentId, model: model, at: at)
        /// Whether the user has discarded all of it meanwhile.
        func isForgotten() throws -> Bool {
            try database.removedTurns(of: fold.coveredTurnIDs, forgotten: true).count == Set(fold.coveredTurnIDs).count
        }
        do {
            guard try !isForgotten() else { return }
            episode.id = try database.insertEpisode(episode)
            try database.recordSources(
                fold.coveredTurnIDs.map { MemorySource(conversation: conversation, turn: $0) }, of: .episode,
                item: String(episode.id))
            await MemorySearchService.shared.indexEpisode(episode)
            if try isForgotten() {
                try await MemoryService.shared.remove(
                    MemoryRemoval(
                        agentId: agentId, conversation: conversation, turns: Set(fold.coveredTurnIDs), forgets: true),
                    from: database)
            }
        } catch {
            foldLogger.error("fold \(fold.number) has no episode: \(error.localizedDescription, privacy: .public)")
        }
    }
}
