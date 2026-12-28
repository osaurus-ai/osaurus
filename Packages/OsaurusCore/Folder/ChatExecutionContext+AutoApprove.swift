//
//  ChatExecutionContext+AutoApprove.swift
//  osaurus
//
//  Skipping approval cards for headless evals and tests. In its own file so
//  `AutoApproveReleaseTests` can compile exactly this, with and without
//  `DEBUG`.
//

extension ChatExecutionContext {
    /// Headless auto-approval for `.ask`-gated tools. Bound `true` only by
    /// the eval harness (`AgentLoopEvaluator`), whose runs operate on
    /// isolated temp workspaces with no UI run loop — presenting the
    /// approval `NSPanel` from the eval CLI would hang the run on a card
    /// nobody can click. Never bound by chat/HTTP/plugin surfaces.
    ///
    /// Scope is deliberately narrow: it skips ONLY the `.ask` user prompt
    /// in `ToolRegistry.runPermissionGate`. `.deny` policies still throw,
    /// and missing system permissions (automation/accessibility) still
    /// block. Module-internal so out-of-module callers (HTTP clients,
    /// plugins, eval kit) cannot bind it.
    ///
    /// Development builds only. A release build has a constant `false` and
    /// nothing to bind, so no code path in it can answer an approval card.
    #if DEBUG
        @TaskLocal static var autoApproveToolPrompts: Bool = false
    #else
        static var autoApproveToolPrompts: Bool { false }
    #endif

    /// Runs an eval's `operation` with `autoApproveToolPrompts` set. In a
    /// release build it runs with nothing approved.
    nonisolated(nonsending) static func withAutoApprovedToolPrompts<R>(
        _ isApproved: Bool = true, operation: nonisolated(nonsending) () async throws -> R
    ) async rethrows -> R {
        #if DEBUG
            try await $autoApproveToolPrompts.withValue(isApproved, operation: operation)
        #else
            try await operation()
        #endif
    }
}
