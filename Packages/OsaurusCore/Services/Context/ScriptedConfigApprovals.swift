//
//  ScriptedConfigApprovals.swift
//  osaurus
//
//  Answers the real approval card in a headless eval. While one is bound,
//  `osaurus_config` and `osaurus_import` park their plan in
//  `ConfigApprovalQueue` as they do in a chat window, and the script
//  answers each card in turn. A card nobody scripted is declined and
//  recorded as such, so nothing is applied that the case didn't allow.
//
//  Debug builds only: a release build has no code that answers a card for
//  the user (`ScriptedConfigApprovalsReleaseTests`).
//

#if DEBUG
import Combine
import Foundation

/// Whether a script answers the cards of the current task. Outside the class
/// because a task-local on a main-actor type can't be read from other tasks.
private enum ScriptedConfigApprovalsBinding {
    @TaskLocal static var isBound = false
}

@MainActor
public final class ScriptedConfigApprovals {
    public enum Answer: String, Codable, Sendable {
        case approve, decline
    }

    /// One card as the user would have seen it.
    public struct Card: Codable, Sendable, Equatable {
        public let summary: String
        public let diff: String?
        public let prune: Bool
        public let answer: Answer
        public let scripted: Bool
    }

    private var remaining: [Answer]
    public private(set) var cards: [Card] = []
    private var subscription: AnyCancellable?

    public init(_ answers: [Answer]) {
        remaining = answers
    }

    /// Whether a card for `tool` is answered by the script in this task.
    nonisolated static func answers(_ tool: String) -> Bool {
        ScriptedConfigApprovalsBinding.isBound && (tool == "osaurus_config" || tool == OsaurusImportTool.toolName)
    }

    /// Runs `body` with the script answering every card it raises.
    public func answering<T: Sendable>(_ body: @MainActor () async -> T) async -> T {
        let queue = ConfigApprovalQueue.shared
        queue.surfaceDidMount()
        subscription = queue.$pending.sink { [weak self] pending in
            guard let request = pending.first else { return }
            // `$pending` publishes before the queue has stored the change.
            Task { @MainActor in self?.answer(request) }
        }
        defer {
            subscription = nil
            queue.surfaceDidUnmount()
        }
        return await ScriptedConfigApprovalsBinding.$isBound.withValue(true) { await body() }
    }

    private func answer(_ request: ConfigApprovalRequest) {
        guard ConfigApprovalQueue.shared.pending.contains(where: { $0.id == request.id }) else { return }
        let scripted = !remaining.isEmpty
        let answer = scripted ? remaining.removeFirst() : .decline
        cards.append(
            Card(
                summary: request.plan.summaryText(), diff: request.plan.diffText, prune: request.prune, answer: answer,
                scripted: scripted))
        ConfigApprovalQueue.shared.resolve(id: request.id, outcome: answer == .approve ? .approved : .denied)
    }
}
#endif
