//
//  ModelThroughputLedger.swift
//  osaurus
//
//  The last few decode rates seen for each model, for budgets that have to
//  scale with the model rather than assume one speed (the Architect's draft
//  phase). Fed by every generation step that reports a rate and by hidden
//  agent runs; nothing is persisted. A local model decodes at one speed; a
//  shared remote one can be three times slower on the next request, so a
//  budget reads the slowest recent rate (`cautiousTokensPerSecond`) and a
//  budget that was missed is recorded too (`recordMiss`). Finished Architect
//  drafts record their size (`recordDraftTokens`), since a model that plans
//  in more words needs more of them.
//

import Foundation
import os

enum ModelThroughputLedger {
    /// Steps shorter than this decode too few tokens for a rate worth
    /// keeping (a bare tool call, a one-word reply).
    static let minimumTokens = 32

    /// Rates kept per model, newest last.
    static let window = 4

    private struct State {
        var rates: [String: [Double]] = [:]
        var draftTokens: [String: [Int]] = [:]
        var latest: String?

        mutating func append(_ rate: Double, to key: String) {
            rates[key] = Array(((rates[key] ?? []) + [rate]).suffix(ModelThroughputLedger.window))
        }
    }

    private static let state = OSAllocatedUnfairLock(initialState: State())

    static func record(model: String, tokensPerSecond: Double, tokens: Int? = nil) {
        guard tokensPerSecond.isFinite, tokensPerSecond > 0 else { return }
        if let tokens, tokens < minimumTokens { return }
        let key = key(model)
        guard !key.isEmpty else { return }
        state.withLock {
            $0.append(tokensPerSecond, to: key)
            $0.latest = key
        }
    }

    /// A budget sized for `assumedTokensPerSecond` ran out before `model`
    /// finished: the next one is sized for half that rate, though never for
    /// less than `floor` unless a real measurement says so. With no model,
    /// the resident one.
    static func recordMiss(model: String?, assumedTokensPerSecond: Double, floor: Double) {
        guard assumedTokensPerSecond.isFinite, assumedTokensPerSecond > 0 else { return }
        let rate = max(assumedTokensPerSecond / 2, min(assumedTokensPerSecond, floor))
        state.withLock { state in
            guard let key = model.map(key) ?? state.latest, !key.isEmpty else { return }
            state.append(rate, to: key)
        }
    }

    /// A draft by `model` (nil: the resident one) finished in `tokens`
    /// output tokens.
    static func recordDraftTokens(model: String?, tokens: Int) {
        guard tokens > 0 else { return }
        state.withLock { state in
            guard let key = model.map(key) ?? state.latest, !key.isEmpty else { return }
            state.draftTokens[key] = Array(((state.draftTokens[key] ?? []) + [tokens]).suffix(window))
        }
    }

    /// The largest of the last `window` finished drafts for `model`.
    static func largestRecentDraftTokens(for model: String?) -> Int? {
        state.withLock { state in
            guard let key = model.map(key) ?? state.latest else { return nil }
            return state.draftTokens[key]?.max()
        }
    }

    /// The last rate for `model`; with no model, the last rate for whichever
    /// model decoded most recently (the resident one).
    static func tokensPerSecond(for model: String?) -> Double? {
        recent(for: model).last
    }

    /// The slowest of the last `window` rates for `model`: what a deadline
    /// should be sized for.
    static func cautiousTokensPerSecond(for model: String?) -> Double? {
        recent(for: model).min()
    }

    private static func recent(for model: String?) -> [Double] {
        state.withLock { state in
            guard let key = model.map(key) ?? state.latest else { return [] }
            return state.rates[key] ?? []
        }
    }

    static func reset() {
        state.withLock { $0 = State() }
    }

    /// Bundle ids and picker names for one model differ in case and in the
    /// publisher prefix (`mlx-community/Qwen3-4B-4bit` vs `qwen3-4b-4bit`).
    private static func key(_ model: String) -> String {
        let trimmed = model.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return trimmed.split(separator: "/").last.map(String.init) ?? trimmed
    }
}
