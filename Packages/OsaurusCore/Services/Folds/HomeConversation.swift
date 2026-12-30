//
//  HomeConversation.swift
//  osaurus
//
//  The agent-mode Orchestrator's one conversation: an append-only list of
//  turns, and the messages it sends for them. Between fold passes and idle
//  rebuilds, `messages()` only ever grows at the end, so each request
//  extends the one before it. Folding changes what is sent, never a turn.
//

import Foundation

/// One message of the conversation, with what was attached when it was sent.
struct HomeTurn: Codable, Sendable, Identifiable {
    enum Kind: String, Codable, Sendable {
        /// Starts an exchange.
        case user
        case assistant
        case toolResult
        /// A host line that joined the conversation during the tool loop.
        case notice
    }

    let id: UUID
    let kind: Kind
    let at: Date
    let message: ChatMessage
    /// The injected block a user turn was sent with, frozen.
    var prefix: String?
    /// Fold summaries the host attached to a user turn, frozen; dropped at
    /// the next fold pass.
    var unpacked: String?
    /// The tool behind a result.
    var tool: String?
}

/// Why an exchange may not fold yet.
enum FoldHold: String, Codable, Sendable {
    case pendingApproval, unansweredQuestion, inFlightRun
}

@MainActor
final class HomeConversation {
    let id: UUID
    let budget: FoldBudget
    private(set) var turns: [HomeTurn] = []
    private(set) var state: FoldState
    private(set) var holds: [UUID: FoldHold] = [:]
    private let store: FoldStore?

    /// `turns` is the stored transcript; its folds come from `store`.
    init(id: UUID = UUID(), budget: FoldBudget, turns: [HomeTurn] = [], store: FoldStore? = nil) {
        self.id = id
        self.budget = budget
        self.turns = turns
        self.store = store
        state = store?.load(id) ?? FoldState()
    }

    /// The same conversation, to continue separately. Not stored.
    func copy() -> HomeConversation {
        let copy = HomeConversation(budget: budget, turns: turns)
        copy.state = state
        copy.holds = holds
        return copy
    }

    // MARK: Turns

    @discardableResult
    func appendUser(_ text: String, prefix: String? = nil, unpacked: String? = nil, at: Date = Date()) -> UUID {
        append(
            HomeTurn(
                id: UUID(), kind: .user, at: at, message: ChatMessage(role: "user", content: text), prefix: prefix,
                unpacked: unpacked))
    }

    /// Adds the rest of an exchange as the tool loop sent it. A host notice
    /// is what the loop adds beyond calls, results, and answers: a user-role
    /// message, or a second message for a call that already has its result.
    func append(_ messages: [ChatMessage], at: Date = Date()) {
        var tools: [String: String] = [:]
        var answered: Set<String> = []
        for message in messages {
            for call in message.tool_calls ?? [] { tools[call.id] = call.function.name }
            let kind: HomeTurn.Kind
            switch message.role {
            case "assistant": kind = .assistant
            case "tool": kind = answered.insert(message.tool_call_id ?? "").inserted ? .toolResult : .notice
            default: kind = .notice
            }
            append(
                HomeTurn(
                    id: UUID(), kind: kind, at: at, message: message,
                    tool: kind == .toolResult ? message.tool_call_id.flatMap { tools[$0] } : nil))
        }
    }

    /// Takes the chat's turns in place of the ones here. `existing` are all
    /// its turns, sent or not: a fold with a turn that is gone, because the
    /// user deleted or edited it, goes too.
    func replaceTurns(_ next: [HomeTurn], existing: Set<UUID>) {
        turns = next
        var kept = state
        kept.folds.removeAll { !existing.isSuperset(of: $0.coveredTurnIDs) }
        kept.resultFolds.removeAll { !existing.contains($0.turnID) }
        if kept != state { _ = apply(kept) }
    }

    /// Takes turns out together with what folding knew of them.
    func remove(_ gone: Set<UUID>, leaving next: FoldState) {
        let sent = verbatimResultCalls
        turns.removeAll { gone.contains($0.id) }
        for id in gone { release(id) }
        _ = apply(next)
        CapabilityDescribedLog.forget(callIds: sent.subtracting(verbatimResultCalls))
    }

    @discardableResult
    private func append(_ turn: HomeTurn) -> UUID {
        turns.append(turn)
        return turn.id
    }

    /// Keeps the exchange holding this turn from folding until released.
    func hold(_ turnID: UUID, for reason: FoldHold) { holds[turnID] = reason }
    func release(_ turnID: UUID) { holds[turnID] = nil }

    /// The turns from each user message up to the next.
    nonisolated struct Exchange {
        let turns: [HomeTurn]
        var ids: [UUID] { turns.map(\.id) }
    }

    var exchanges: [Exchange] {
        var out: [[HomeTurn]] = []
        for turn in turns {
            if turn.kind == .user || out.isEmpty { out.append([turn]) } else { out[out.count - 1].append(turn) }
        }
        return out.map(Exchange.init)
    }

    // MARK: What is sent

    /// The history after the system prompt, folds in place.
    func messages() -> [ChatMessage] { Self.render(turns, state: state) }

    static func render(_ turns: [HomeTurn], state: FoldState) -> [ChatMessage] {
        var stubAt: [UUID: TopicFold] = [:]
        var covered: Set<UUID> = []
        // A saved topic also covers turns that are never sent.
        let sent = Set(turns.map(\.id))
        for fold in state.folds {
            if let first = fold.coveredTurnIDs.first(where: sent.contains) { stubAt[first] = fold }
            covered.formUnion(fold.coveredTurnIDs)
        }
        let results = Dictionary(state.resultFolds.map { ($0.turnID, $0) }, uniquingKeysWith: { a, _ in a })
        var out: [ChatMessage] = []
        // Before the first turn sent as it was. Changes only when a pass or an
        // idle rebuild takes a stub out.
        let hidden = state.folds.count { $0.depth == .outOfContext }
        var saysHidden = hidden == 0
        for turn in turns {
            if let fold = stubAt[turn.id], let stub = fold.stub {
                out.append(ChatMessage(role: "user", content: stub))
            }
            guard !covered.contains(turn.id) else { continue }
            if !saysHidden {
                out.append(ChatMessage(role: "user", content: hiddenLine(hidden)))
                saysHidden = true
            }
            out.append(message(for: turn, result: results[turn.id], dropsUnpacked: state.droppedUnpackTurnIDs.contains(turn.id)))
        }
        if !saysHidden { out.append(ChatMessage(role: "user", content: hiddenLine(hidden))) }
        return out
    }

    /// Stands for the folds that no longer have a stub.
    static func hiddenLine(_ count: Int) -> String {
        "[Older folded topics not shown: \(count). Search them with \(ReadFoldTool.toolName) and a query.]"
    }

    private static func message(for turn: HomeTurn, result: ResultFold?, dropsUnpacked: Bool) -> ChatMessage {
        switch turn.kind {
        case .user:
            let unpacked = dropsUnpacked ? nil : turn.unpacked
            // A message with media is sent as it is, as in any chat.
            guard turn.message.contentParts == nil else { return turn.message }
            guard turn.prefix != nil || unpacked != nil else { return turn.message }
            return ChatMessage(
                role: "user", content: userContent(turn.message.content ?? "", prefix: turn.prefix, unpacked: unpacked))
        case .toolResult:
            let replacement = result?.stub ?? (dropsUnpacked ? ReadFoldTool.droppedStub : nil)
            guard let replacement else { return turn.message }
            return ChatMessage(role: "tool", content: replacement, tool_calls: nil, tool_call_id: turn.message.tool_call_id)
        case .assistant, .notice:
            return turn.message
        }
    }

    /// A user turn's bytes, from the pieces that are frozen with it.
    static func userContent(_ text: String, prefix: String?, unpacked: String?) -> String {
        (prefix ?? "") + (unpacked.map { $0 + "\n\n" } ?? "") + text
    }

    /// The calls whose results are still sent as they came.
    private var verbatimResultCalls: Set<String> {
        let folded = Set(state.folds.flatMap(\.coveredTurnIDs) + state.resultFolds.map(\.turnID))
        return Set(turns.lazy.filter { $0.kind == .toolResult && !folded.contains($0.id) }.compactMap(\.message.tool_call_id))
    }

    var historyTokens: Int { ContextBudgetManager.estimateTokens(for: messages()) }
    var foldIsDue: Bool { historyTokens >= budget.highWaterTokens }

    // MARK: Changes to what is sent

    /// Applies one fold pass or idle rebuild, saves it, and returns where the
    /// rendered history first changed.
    func apply(_ next: FoldState) -> (message: Int, byte: Int, tokensAfter: Int)? {
        let before = messages()
        let sent = verbatimResultCalls
        state = next
        let after = messages()
        // A contract that folded away has to be read again before it's used.
        CapabilityDescribedLog.forget(callIds: sent.subtracting(verbatimResultCalls))
        do { try store?.save(state, for: id) } catch {
            print("[Osaurus][Folds] saving folds failed: \(error.localizedDescription)")
        }
        return Self.firstChange(before, after)
    }

    /// Rewrites the newest pass record once its cost is known.
    func updateLastPass(_ record: FoldPassRecord) {
        guard !state.passes.isEmpty else { return }
        state.passes[state.passes.count - 1] = record
        try? store?.save(state, for: id)
    }

    static func rendered(_ message: ChatMessage) -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return (try? encoder.encode(message)) ?? Data()
    }

    static func firstChange(_ before: [ChatMessage], _ after: [ChatMessage]) -> (message: Int, byte: Int, tokensAfter: Int)? {
        var bytes = 0
        for index in 0..<max(before.count, after.count) {
            let old = index < before.count ? rendered(before[index]) : Data()
            let new = index < after.count ? rendered(after[index]) : Data()
            if old != new {
                let same = zip(old, new).prefix { $0 == $1 }.count
                return (index, bytes + same, ContextBudgetManager.estimateTokens(for: Array(after.dropFirst(index))))
            }
            bytes += old.count
        }
        return nil
    }
}
