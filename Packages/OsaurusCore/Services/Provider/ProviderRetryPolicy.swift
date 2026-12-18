//
//  ProviderRetryPolicy.swift
//  osaurus
//
//  When a run that failed on its provider gets one more attempt: an
//  automation turn or a delegated child whose provider dropped, refused for
//  load, or answered 5xx before the model did anything. A run that already
//  called a tool is never repeated, so a retry cannot redo a side effect.
//

import Foundation

enum ProviderRetryPolicy {
    /// Route failure kinds (`WorkflowFailure.routeFailure`) another attempt
    /// can cure without anything changing.
    static let retryableKinds: Set<String> = [
        "provider_disconnected", "provider_rate_limited", "provider_http_5xx", "provider_error",
    ]

    /// How long to wait before the one retry: long enough for a dropped
    /// connection to come back after a wake, short enough to stay on time.
    static let backoffSeconds: TimeInterval = 20

    /// Whether a failed run gets its one retry. Pure.
    static func shouldRetry(_ failure: NodeRunFailure?, turns: [ChatTurnData]) -> Bool {
        guard let failure, failure.retryable, retryableKinds.contains(failure.kind) else { return false }
        return madeNoToolCalls(turns)
    }

    /// No assistant turn after the last user turn called a tool. Pure.
    static func madeNoToolCalls(_ turns: [ChatTurnData]) -> Bool {
        let lastUser = turns.lastIndex { $0.role == .user } ?? -1
        return !turns[(lastUser + 1)...].contains { $0.role == .assistant && $0.toolCalls?.isEmpty == false }
    }

    /// Waits out the backoff, then for the model's provider to have a live
    /// service again. Cancellation ends the wait early.
    static func waitBeforeRetry(model: String?, backoff: TimeInterval = backoffSeconds) async {
        try? await Task.sleep(for: .seconds(backoff))
        guard let model, !Task.isCancelled else { return }
        _ = await RemoteProviderManager.shared.awaitService(forModel: model)
    }
}
