//
//  BackgroundFold.swift
//  osaurus
//
//  Writes the folds of the next pass while the conversation goes on, so the
//  user doesn't wait for them. They are written on a copy: nothing that is
//  sent changes until they are applied in one step, at a turn boundary. While
//  a turn runs no fold call does, because on a local model both would share
//  the machine.
//

import Foundation

@MainActor
final class BackgroundFold {
    private enum Progress {
        case writing
        /// Applying it at the high mark reaches the low one.
        case enough
        /// Everything that may fold is in it, and it isn't enough.
        case exhausted
    }

    /// Whether the conversation's model may write folds now. While it may not,
    /// passes wait and the history stays as it is.
    var mayFold: () -> Bool = { true }

    private let conversation: HomeConversation
    private let pass: FoldPass
    /// Called when a saved topic's summary is in.
    var onSaved: () -> Void = {}
    private var prepared: FoldPass.Prepared?
    /// What is written of the topic being saved.
    private var saving: (id: UUID, draft: FoldPass.SavedDraft)?
    private var progress = Progress.writing
    /// The newest work, which may be stopped and still winding down.
    private var work: Task<Void, Never>?
    private var isTurnRunning = false
    /// Calls stopped for a message, and seconds spent writing, since the last
    /// pass.
    private var cancelledCalls = 0
    private var secondsWriting = 0.0
    /// The history's size when a call last failed. Writing goes on once it
    /// has grown by the retry step.
    private var failedAt: Int?

    init(conversation: HomeConversation, pass: FoldPass) {
        self.conversation = conversation
        // Its calls are short, so a topic is written in many pieces.
        var pass = pass
        pass.joinsTopics = true
        self.pass = pass
    }

    var isPreparing: Bool { work.map { !$0.isCancelled } ?? false }

    /// Waits until the work under way ends.
    func settled() async { await work?.value }

    // MARK: Turn boundaries

    /// The user sent a message. The call under way stops, and none starts
    /// until `turnEnded`. A finished pass is applied if one is due. If it
    /// isn't finished, the turn goes out with the history as it is. Only at
    /// the full budget does the user wait, as for any pressure pass.
    @discardableResult
    func messageArrived(now: Date = Date()) async -> [FoldPassRecord] {
        let started = ContinuousClock.now
        isTurnRunning = true
        work?.cancel()
        guard conversation.foldIsDue, mayFold() else { return [] }
        let budget = conversation.budget
        guard conversation.historyTokens >= budget.historyTokens else {
            guard progress != .writing || prepared?.problem != nil else { return [] }
            return apply(trigger: .pressure, now: now).map { [$0] } ?? []
        }
        // What needs no model comes first: the folds written so far, and long
        // tool results.
        let mayWait = pass.mayRetry(conversation, from: budget.historyTokens)
        var records: [FoldPassRecord] = []
        if prepared?.base != conversation.state { discard() }
        prepared = pass.foldingResults(prepared ?? pass.prepare(conversation), of: conversation)
        if let record = apply(trigger: .pressure, now: now) { records.append(record) }
        if mayWait, conversation.historyTokens >= budget.historyTokens {
            await work?.value
            var record = await pass.run(conversation, trigger: .pressure, now: now)
            record.waitedSeconds = (ContinuousClock.now - started) / .seconds(1)
            conversation.updateLastPass(record)
            records.append(record)
        }
        return records
    }

    /// The reply has finished, and every tool result is in.
    func turnEnded() {
        isTurnRunning = false
        start(from: conversation.budget.prepareWaterTokens, isAway: false)
    }

    /// The user is away, so nobody waits: finishes the pass, from the lower
    /// idle mark, applies it, and does the idle rebuild. Returns whether what
    /// is sent changed. A message that arrives meanwhile ends it.
    @discardableResult
    func userAway(now: Date = Date()) async -> Bool {
        await work?.value
        start(from: conversation.budget.idleWaterTokens, isAway: true)
        await work?.value
        guard !isTurnRunning, mayFold() else { return false }
        let isDue = conversation.historyTokens >= conversation.budget.idleWaterTokens
        let record = isDue ? apply(trigger: .idle, now: now) : nil
        return FoldPass.idleRebuild(conversation) || record != nil
    }

    /// Drops what is being prepared. What was applied stays.
    func stop() {
        work?.cancel()
        discard()
    }

    // MARK: Work

    private func start(from mark: Int, isAway: Bool) {
        guard !isTurnRunning, !isPreparing, mayFold() else { return }
        let folds = mayPrepare(from: mark, isAway: isAway)
        guard folds || conversation.savingFold != nil else { return }
        let stopped = work
        work = Task {
            await stopped?.value
            await writeSaved(isAway: isAway)
            if folds { await write(isAway: isAway) } else if !Task.isCancelled { work = nil }
        }
    }

    /// Whether the next pass may be worked on, which this makes ready for.
    private func mayPrepare(from mark: Int, isAway: Bool) -> Bool {
        guard conversation.historyTokens >= mark else { return false }
        if let base = prepared?.base, base != conversation.state { discard() }
        guard progress != .enough else { return false }
        // A due pass always gets another try while the user is away.
        let isForced = isAway && conversation.foldIsDue
        if let failedAt {
            guard isForced || conversation.historyTokens >= failedAt + conversation.budget.retryGrowthTokens else {
                return false
            }
            self.failedAt = nil
            prepared?.problem = nil
        }
        guard isForced || prepared != nil || pass.mayRetry(conversation, from: mark) else { return false }
        progress = .writing
        return true
    }

    /// The user started fresh or removed a topic: what was being prepared no
    /// longer applies, and the summary of a saved topic is written next.
    func turnsMoved() {
        work?.cancel()
        discard()
        resumeSaving()
    }

    /// Goes on with a summary that isn't written yet.
    func resumeSaving() {
        guard conversation.savingFold != nil else { return }
        start(from: conversation.budget.prepareWaterTokens, isAway: false)
    }

    /// Writes the summaries of saved topics, oldest first. One that fails is
    /// tried again after the next turn, or when the user is away.
    private func writeSaved(isAway: Bool) async {
        while !Task.isCancelled, mayFold(), let fold = conversation.savingFold {
            let draft = saving.flatMap { $0.id == fold.id ? $0.draft : nil } ?? .init()
            do {
                if let next = try await pass.writingMore(draft, for: fold, of: conversation, isAway: isAway) {
                    saving = (fold.id, next)
                    continue
                }
            } catch {
                if !Task.isCancelled { foldLogger.error("saved topic has no summary yet: \(error, privacy: .public)") }
                return
            }
            // A message that arrived meanwhile goes out as it was.
            guard !isTurnRunning else { return }
            saving = nil
            // With nothing in it that a model reads, it stays as it is.
            conversation.finishSaving(fold.id, as: draft.fold ?? fold)
            if prepared != nil { discard() }
            onSaved()
            guard let saved = conversation.state.folds.first(where: { $0.id == fold.id }) else { continue }
            let first = saved.coveredTurnIDs.first
            let at = conversation.turns.first { $0.id == first }?.at ?? Date()
            Task { [pass, id = conversation.id] in await pass.remember([(saved, at)], of: id) }
        }
    }

    private func write(isAway: Bool) async {
        let started = ContinuousClock.now
        defer {
            secondsWriting += (ContinuousClock.now - started) / .seconds(1)
            if !Task.isCancelled { work = nil }
        }
        while !Task.isCancelled, mayFold() {
            let current = pass.foldingResults(prepared ?? pass.prepare(conversation), of: conversation, isAway: isAway)
            prepared = current
            if pass.isEnough(current, for: conversation, isAway: isAway) {
                progress = .enough
                return
            }
            do {
                let next = try await pass.writingMore(current, of: conversation, isAway: isAway)
                // Kept even when a message has arrived since, unless the pass
                // it belongs to has been applied or dropped.
                guard prepared?.id == current.id else { return }
                guard let next else {
                    progress = .exhausted
                    return
                }
                prepared = next
            } catch {
                if Task.isCancelled || error is CancellationError {
                    cancelledCalls += 1
                } else if prepared?.id == current.id, mayFold() {
                    prepared?.problem = "no usable fold: \(error)"
                    failedAt = conversation.historyTokens
                }
                return
            }
        }
    }

    private func apply(trigger: FoldPassRecord.Trigger, now: Date) -> FoldPassRecord? {
        guard let prepared, prepared.hasFolds || progress == .exhausted else { return nil }
        let started = ContinuousClock.now
        guard let applied = pass.apply(prepared, to: conversation, trigger: trigger, now: now) else {
            // The fold state moved on, or something it covers is on hold.
            discard()
            return nil
        }
        var record = applied.record
        record.isPrepared = true
        record.cancelledCalls = cancelledCalls
        record.seconds = secondsWriting
        record.waitedSeconds = trigger == .pressure ? (ContinuousClock.now - started) / .seconds(1) : 0
        conversation.updateLastPass(record)
        failedAt = nil
        discard()
        Task { [pass, id = conversation.id] in await pass.remember(applied.written, of: id) }
        return record
    }

    private func discard() {
        prepared = nil
        progress = .writing
        cancelledCalls = 0
        secondsWriting = 0
    }
}
