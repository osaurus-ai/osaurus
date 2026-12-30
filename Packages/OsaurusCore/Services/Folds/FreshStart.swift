//
//  FreshStart.swift
//  osaurus
//
//  What the user does with the part of the Orchestrator's conversation that
//  isn't in a topic yet. Saving files it as one topic at once; the summary is
//  written later and reaches the prompt with the next message, then in its
//  stub at the next fold. Nothing sent before that changes. Discarding takes
//  it out of the chat, with the topics that folded from it. Any topic can be
//  deleted the same way.
//

import Foundation

extension FoldState {
    /// Lets the prompt show what changed in the stubs since they were sent. A
    /// summary that no message has carried goes straight into its stub.
    mutating func showChanges() {
        for index in folds.indices where folds[index].isSaving != true {
            folds[index].sentStub = nil
            folds[index].isUnannounced = nil
        }
    }

    /// Changes a fold without changing the stub that was sent for it.
    fileprivate mutating func edit(_ id: UUID, _ change: (inout TopicFold) -> Void) {
        guard let index = folds.firstIndex(where: { $0.id == id }) else { return }
        let sent = folds[index].stub
        change(&folds[index])
        folds[index].sentStub = folds[index].sentStub ?? sent
    }
}

extension TopicFold {
    /// Stands for a saved topic until its summary is written.
    static func savingStub(_ handle: String, messages: Int) -> String {
        "[Folded topic \(handle) · \(messages) messages]\nThe user saved this topic and started fresh. Its summary "
            + "follows; until then \(ReadFoldTool.toolName) has the original messages."
    }
}

extension HomeConversation {
    /// The turns from before the newest fresh start.
    var filed: Set<UUID> { state.filed ?? [] }

    /// Starts tracking what is filed. Topics that are there already count as
    /// filed; nothing recorded what memory kept of the turns so far.
    func trackFiled() {
        guard state.filed == nil else { return }
        var next = state
        next.filed = Set(next.folds.flatMap(\.coveredTurnIDs))
        next.unrecordedUntil = turns.last?.at
        _ = apply(next)
    }

    /// Files everything since the last fresh start: topics that have folded
    /// stay as they are, and the rest of `all`, the chat's turns in order,
    /// becomes one topic. Returns false when there is nothing to file.
    func save(_ all: [UUID], title: String) -> Bool {
        guard !filed.isSuperset(of: all) else { return false }
        var next = state
        let covered = Set(next.folds.flatMap(\.coveredTurnIDs))
        let rest = all.filter { !covered.contains($0) }
        if !rest.isEmpty {
            let number = FoldPass.nextNumber(next)
            next.folds.append(
                TopicFold(
                    id: UUID(), number: number, topicID: UUID(), title: title, line: "", summary: "", decisions: [],
                    openItems: [], references: [], coveredTurnIDs: rest, createdInPass: next.passes.count, isSaving: true,
                    sentStub: TopicFold.savingStub("F\(number)", messages: rest.count)))
        }
        next.startFresh(all)
        _ = apply(next)
        return true
    }

    /// Takes out everything since the last fresh start, and returns it. `all`
    /// are the chat's turns, in order.
    func discard(_ all: [UUID]) -> Set<UUID> {
        let gone = Set(all).subtracting(filed)
        guard !gone.isEmpty else { return [] }
        var next = state
        next.remove(gone)
        next.startFresh(all.filter { !gone.contains($0) })
        remove(gone, leaving: next)
        return gone
    }

    /// Takes a topic out with all its turns, and returns them.
    func delete(topic: UUID) -> Set<UUID> {
        let gone = Set(state.folds.filter { $0.topicID == topic }.flatMap(\.coveredTurnIDs))
        guard !gone.isEmpty else { return [] }
        var next = state
        next.remove(gone)
        // It may have held the message that carried another's summary.
        next.showChanges()
        remove(gone, leaving: next)
        return gone
    }

    /// The oldest topic whose summary isn't written yet.
    var savingFold: TopicFold? { state.folds.first { $0.isSaving == true } }

    /// Takes in the summary of a saved topic. What is sent stays the same.
    func finishSaving(_ id: UUID, as written: TopicFold) {
        var next = state
        next.edit(id) {
            if $0.isRenamed != true { $0.title = written.title }
            $0.line = written.line
            $0.summary = written.summary
            $0.decisions = written.decisions
            $0.openItems = written.openItems
            $0.references = written.references
            $0.earlier = written.earlier
            $0.isSaving = nil
            $0.isUnannounced = true
        }
        _ = apply(next)
    }

    func rename(_ id: UUID, to title: String) {
        var next = state
        next.edit(id) {
            $0.title = title
            $0.isRenamed = true
        }
        _ = apply(next)
    }

    /// Summaries that came after their stubs were sent, to go with the next
    /// message. Each goes once.
    func announceSummaries() -> String? {
        let late = state.folds.filter { $0.isUnannounced == true }
        guard !late.isEmpty else { return nil }
        var next = state
        for index in next.folds.indices { next.folds[index].isUnannounced = nil }
        _ = apply(next)
        return late.map { FoldUnpacker.block($0, $0.details) }.joined(separator: "\n")
    }
}

extension FoldState {
    /// Forgets turns. A topic keeps what was written about its other turns.
    mutating func remove(_ gone: Set<UUID>) {
        lastNumber = FoldPass.nextNumber(self) - 1
        folds = folds.compactMap { $0.without(gone) }
        resultFolds.removeAll { gone.contains($0.turnID) }
        droppedUnpackTurnIDs.subtract(gone)
        filed?.subtract(gone)
    }

    /// Everything up to now is filed, and no topic goes on past this point.
    /// The context changes here anyway, and the messages that carried late
    /// summaries leave it, so the stubs take those in.
    mutating func startFresh(_ all: [UUID]) {
        showChanges()
        filed = (filed ?? []).union(all)
        freshStarts = (freshStarts ?? 0) + 1
        for index in folds.indices { folds[index].isClosed = true }
    }
}

// MARK: - Writing the summary

extension FoldPass {
    /// What is written so far of a saved topic. A long one takes several calls.
    struct SavedDraft {
        fileprivate(set) var fold: TopicFold?
        /// How many of its exchanges are in it.
        fileprivate(set) var exchanges = 0
        /// The most exchanges any part gave its title.
        fileprivate var titled = 0
    }

    /// Asks for the next part of a saved topic. Nil when it is complete.
    func writingMore(
        _ draft: SavedDraft, for saved: TopicFold, of conversation: HomeConversation, isAway: Bool
    ) async throws -> SavedDraft? {
        let config = conversation.budget.config
        let exchanges = conversation.exchanges
        let covered = Set(saved.coveredTurnIDs)
        let waiting = exchanges.indices.filter { exchanges[$0].ids.contains(where: covered.contains) }
            .dropFirst(draft.exchanges)
            .map { FoldRequest.Exchange(index: $0, lines: FoldRequest.lines(exchanges[$0].turns, config: config)) }
        guard !waiting.isEmpty else { return nil }
        let limit = isAway ? config.foldRequestTokens : config.backgroundRequestTokens
        let piece = Array(waiting.prefix(FoldPlanner.requestCount(waiting, limit: limit)))
        let request = FoldRequest(exchanges: piece, topics: draft.fold.map { [$0] } ?? [], recent: [], isOneTopic: true)
        let groups = try await self.draft(request, config: config).groups
        var out = draft
        out.exchanges += piece.count
        for group in FoldPlanner.order(groups) {
            var part = Self.fold(group, exchanges: exchanges, state: conversation.state, pass: saved.createdInPass)
            // Parts of the one topic, also when the model wrote several.
            if let fold = out.fold {
                part = fold.joined(with: part, order: Self.order(exchanges), stubCharacters: config.joinedStubCharacters)
            }
            if group.exchanges.count >= out.titled || group.continues != nil {
                part.title = group.title
                out.titled = group.exchanges.count
            }
            out.fold = part
        }
        return out
    }

    /// One more than any fold has had.
    nonisolated static func nextNumber(_ state: FoldState) -> Int {
        max(state.folds.map(\.number).max() ?? 0, state.lastNumber ?? 0) + 1
    }
}
