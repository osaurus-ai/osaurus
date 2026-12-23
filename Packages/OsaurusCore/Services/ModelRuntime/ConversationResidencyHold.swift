//
//  ConversationResidencyHold.swift
//  osaurus
//
//  Keeps a model resident while a conversation loop is mid-turn.
//

import Foundation
import os

/// A conversation loop's claim on the local models it generates with. `AgentToolLoop.run` takes one for its whole
/// run (chat, agents, the API agent loop, plugins, subagents); `ModelRuntime` registers every model a generation
/// inside the loop uses. While a model is held, its idle-unload timer does not run, so a tool call that takes longer
/// than the idle setting (default 30 s), or a permission prompt the user answers slowly, does not unload the model
/// between two steps of one turn. MiniMax-M3.1-Flash-JANGHT1.9 (95 GB) paid 13.6-14.4 s per such reload on an M5 Max,
/// plus the re-prefill. When the loop exits the hold is released and the idle timer starts THEN, so the user's
/// setting keeps its meaning for a truly idle model ("unload N seconds after the last use").
///
/// The hold affects only the idle timer. Explicit unloads, model switches, memory-pressure eviction and settings
/// changes are unchanged, and nothing is ever refused because of it.
final class ConversationResidencyHold: Sendable {
    /// Distinguishes an interactive chat turn's hold from a workflow run's own
    /// step-scoped hold so post-media conditional restore reloads a displaced
    /// LLM only when a live `.chat` hold actually needs it.
    enum Origin: Sendable, Equatable, Hashable {
        case chat
        case workflow(UUID)
    }

    let id = UUID()
    let origin: Origin
    private let released = OSAllocatedUnfairLock(initialState: false)

    init(origin: Origin = .chat) {
        self.origin = origin
    }

    /// False once the loop has exited. A generation that starts after that (a background request spawned inside the
    /// loop that outlives it) must not re-register the hold: nothing would release it again.
    var isActive: Bool { !released.withLock { $0 } }

    func markReleased() {
        released.withLock { $0 = true }
    }
}

enum ConversationResidencyHoldContext {
    /// The hold of the conversation loop the current task runs in (nil outside one).
    @TaskLocal static var current: ConversationResidencyHold?

    /// Detaches from any enclosing parent conversation hold before entering an
    /// auxiliary or child model boundary (subagents, context compaction, System
    /// One decision requests, auxiliary handoffs) so auxiliary/child models are
    /// never accidentally pinned onto the parent conversation's residency hold.
    static func withDetachedHold<Value>(
        isolation: isolated (any Actor)? = #isolation,
        _ body: () async throws -> Value
    ) async rethrows -> Value {
        try await $current.withValue(nil) {
            try await body()
        }
    }

    /// Detaches from any enclosing chat hold and binds a fresh workflow-run-scoped
    /// hold so models loaded by the workflow's steps belong to the workflow run
    /// rather than pinning onto a calling chat's hold.
    static func withWorkflowHold<Value>(
        _ hold: ConversationResidencyHold,
        isolation: isolated (any Actor)? = #isolation,
        _ body: () async throws -> Value
    ) async rethrows -> Value {
        try await $current.withValue(hold) {
            try await body()
        }
    }
}

/// Which models which live holds keep resident. Mutated only on `ModelRuntime`'s actor; a value type so the tests
/// drive the exact production bookkeeping.
struct ConversationResidencyHolds: Sendable {
    private var modelsByHold: [UUID: Set<String>] = [:]
    private var holdsByModel: [String: Set<UUID>] = [:]
    private var originsByHold: [UUID: ConversationResidencyHold.Origin] = [:]

    /// Records that `hold`'s loop generated with `model`. Ignored once the hold was released.
    @discardableResult
    mutating func register(_ hold: ConversationResidencyHold, model: String) -> Bool {
        guard hold.isActive else { return false }
        modelsByHold[hold.id, default: []].insert(model)
        holdsByModel[model, default: []].insert(hold.id)
        originsByHold[hold.id] = hold.origin
        return true
    }

    func holds(_ model: String, excluding excludedHold: ConversationResidencyHold? = nil) -> Bool {
        guard let ids = holdsByModel[model], !ids.isEmpty else { return false }
        guard let excludedID = excludedHold?.id else { return true }
        return ids.contains { $0 != excludedID }
    }

    /// Case-insensitive hold check across registered model keys, optionally
    /// excluding a specific hold (such as the current workflow run's own hold).
    func holdsMatching(_ model: String, excluding excludedHold: ConversationResidencyHold? = nil) -> Bool {
        let excludedID = excludedHold?.id
        for (registeredModel, ids) in holdsByModel
        where registeredModel.caseInsensitiveCompare(model) == .orderedSame {
            if let excludedID {
                if ids.contains(where: { $0 != excludedID }) { return true }
            } else if !ids.isEmpty {
                return true
            }
        }
        return false
    }

    /// True when at least one active `.chat`-origin hold currently pins `model`.
    func hasLiveChatHold(for model: String) -> Bool {
        for (registeredModel, ids) in holdsByModel
        where registeredModel.caseInsensitiveCompare(model) == .orderedSame {
            if ids.contains(where: { originsByHold[$0] == .chat }) {
                return true
            }
        }
        return false
    }

    /// True when any active hold of the specified origin pins `model`.
    func holds(_ model: String, origin: ConversationResidencyHold.Origin) -> Bool {
        for (registeredModel, ids) in holdsByModel
        where registeredModel.caseInsensitiveCompare(model) == .orderedSame {
            if ids.contains(where: { originsByHold[$0] == origin }) {
                return true
            }
        }
        return false
    }

    func holdCount(for model: String) -> Int {
        holdsByModel[model]?.count ?? 0
    }

    /// Ends `hold`. Returns the models no live hold keeps anymore (their idle timers may start now).
    mutating func release(_ hold: ConversationResidencyHold) -> [String] {
        hold.markReleased()
        originsByHold.removeValue(forKey: hold.id)
        guard let models = modelsByHold.removeValue(forKey: hold.id) else { return [] }
        var freed: [String] = []
        for model in models.sorted() {
            holdsByModel[model]?.remove(hold.id)
            if holdsByModel[model]?.isEmpty ?? true {
                holdsByModel.removeValue(forKey: model)
                freed.append(model)
            }
        }
        return freed
    }
}
