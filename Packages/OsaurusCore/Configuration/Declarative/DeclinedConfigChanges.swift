//
//  DeclinedConfigChanges.swift
//  osaurus
//
//  What the user has declined during one agent-mode turn. The turn binds one
//  (`ChatExecutionContext.declinedConfigChanges`), and a change that matches
//  is refused without a second card. It compares what would change, not how
//  the document was written, and it ends with the turn: asked again later,
//  the user sees the card.
//

import Foundation

public final class DeclinedConfigChanges: @unchecked Sendable {
    struct Change: Equatable {
        let actions: [ConfigPlanAction]
        /// `actions` shorten long values; the diff holds them in full.
        let diff: String?
        let prune: Bool

        init(_ plan: ConfigPlan, prune: Bool = false) {
            actions = plan.actions
            diff = plan.diffText
            self.prune = prune
        }
    }

    private let lock = NSLock()
    private var declined: [Change] = []

    public init() {}

    func record(_ change: Change) { lock.withLock { declined.append(change) } }
    func contains(_ change: Change) -> Bool { lock.withLock { declined.contains(change) } }

    static func refusal(tool: String) -> String {
        ToolEnvelope.failure(
            kind: .userDenied,
            message: "The user already declined this same change in this turn, so it was not shown again. Nothing was applied.",
            tool: tool, retryable: false)
    }
}
