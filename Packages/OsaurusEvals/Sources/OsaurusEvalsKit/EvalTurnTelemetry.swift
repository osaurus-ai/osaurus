//
//  EvalTurnTelemetry.swift
//  OsaurusEvalsKit
//
//  Per-turn telemetry for the agent-mode arms: tokens and cache share, the
//  tool calls, the probability readings, and whether the rendered request
//  extended the previous one byte for byte. A reading that was not taken is
//  nil or `.missing`, never zero.
//
//  A probe on a cold prompt stores the prompt's N - 1 prefix, so a turn
//  after a probe can show cache reuse the probe created. Cache share is
//  therefore compared only between turns with the same probe setting.
//

import CryptoKit
import Foundation
import OsaurusCore

public struct EvalTurnTelemetry: Sendable, Codable, Equatable {
    /// Prompt tokens of the turn's request. Local reads the runtime's
    /// prompt count; cloud reads `usage.prompt_tokens`.
    public let promptTokens: Int?
    /// Prompt tokens served from cache. Local reads
    /// `cachedInputTokenCount`; cloud reads
    /// `usage.prompt_tokens_details.cached_tokens`.
    public let cachedTokens: Int?
    /// `cachedTokens / promptTokens`; nil unless both were measured.
    public let cacheShare: Double?
    public let completionTokens: Int?
    public let ttftMs: Double?
    public let latencyMs: Double?
    /// Tool names called on this turn, in order.
    public let toolCalls: [String]
    /// Whether any probe ran against this turn's prompt.
    public let probesRan: Bool
    public let nextToken: SignalReading<NextTokenSignal>?
    public let choice: SignalReading<ChoiceSignal>?
    /// SHA-256 of the rendered request, lowercase hex.
    public let requestSHA256: String
    /// Whether the rendered request starts with the previous turn's
    /// rendered request; nil on the first turn of a conversation.
    public let extendsPrevious: Bool?

    public init(
        promptTokens: Int?,
        cachedTokens: Int?,
        completionTokens: Int?,
        ttftMs: Double?,
        latencyMs: Double?,
        toolCalls: [String],
        probesRan: Bool,
        nextToken: SignalReading<NextTokenSignal>?,
        choice: SignalReading<ChoiceSignal>?,
        requestSHA256: String,
        extendsPrevious: Bool?
    ) {
        self.promptTokens = promptTokens
        self.cachedTokens = cachedTokens
        if let promptTokens, let cachedTokens, promptTokens > 0 {
            self.cacheShare = Double(cachedTokens) / Double(promptTokens)
        } else {
            self.cacheShare = nil
        }
        self.completionTokens = completionTokens
        self.ttftMs = ttftMs
        self.latencyMs = latencyMs
        self.toolCalls = toolCalls
        self.probesRan = probesRan
        self.nextToken = nextToken
        self.choice = choice
        self.requestSHA256 = requestSHA256
        self.extendsPrevious = extendsPrevious
    }
}

/// Hashes each rendered request of one conversation and checks that it
/// extends the one before it.
public struct EvalRequestChain: Sendable {
    private var previous: Data?

    public init() {}

    public mutating func record(_ rendered: Data) -> (sha256: String, extendsPrevious: Bool?) {
        let sha = SHA256.hash(data: rendered).map { String(format: "%02x", $0) }.joined()
        let extends = previous.map { rendered.starts(with: $0) }
        previous = rendered
        return (sha, extends)
    }
}

/// Aggregates over a set of turns. Missing readings are counted with their
/// reasons; they never count as zero or as a pass.
public struct EvalTurnAggregate: Sendable, Codable, Equatable {
    public struct CacheShare: Sendable, Codable, Equatable {
        /// Turns with both token counts measured.
        public let measuredTurns: Int
        /// Turns missing either count.
        public let missingTurns: Int
        /// Token-weighted share over the measured turns; nil when none.
        public let share: Double?
    }

    public struct Readings: Sendable, Codable, Equatable {
        public let measured: Int
        public let missingByReason: [String: Int]
        /// Probed turns that recorded no reading of this kind at all.
        public let notTaken: Int
    }

    public let turns: Int
    public let probedTurns: Int
    /// Cache share split by probe setting, so arms are compared like for like.
    public let cacheShareWithProbes: CacheShare
    public let cacheShareWithoutProbes: CacheShare
    public let nextToken: Readings
    public let choice: Readings
    /// Turns after the first whose request did not extend the previous one.
    public let extensionBreaks: Int

    public init(_ turns: [EvalTurnTelemetry]) {
        self.turns = turns.count
        self.probedTurns = turns.filter(\.probesRan).count
        self.cacheShareWithProbes = Self.cacheShare(turns.filter(\.probesRan))
        self.cacheShareWithoutProbes = Self.cacheShare(turns.filter { !$0.probesRan })
        let probed = turns.filter(\.probesRan)
        self.nextToken = Self.readings(probed.map(\.nextToken))
        self.choice = Self.readings(probed.map(\.choice))
        self.extensionBreaks = turns.filter { $0.extendsPrevious == false }.count
    }

    private static func cacheShare(_ turns: [EvalTurnTelemetry]) -> CacheShare {
        var prompt = 0
        var cached = 0
        var measured = 0
        for turn in turns {
            guard let p = turn.promptTokens, let c = turn.cachedTokens else { continue }
            prompt += p
            cached += c
            measured += 1
        }
        return CacheShare(
            measuredTurns: measured,
            missingTurns: turns.count - measured,
            share: prompt > 0 ? Double(cached) / Double(prompt) : nil)
    }

    private static func readings<V>(_ values: [SignalReading<V>?]) -> Readings {
        var measured = 0
        var missing: [String: Int] = [:]
        var notTaken = 0
        for value in values {
            switch value {
            case .measured?: measured += 1
            case .missing(let reason)?: missing[reason, default: 0] += 1
            case nil: notTaken += 1
            }
        }
        return Readings(measured: measured, missingByReason: missing, notTaken: notTaken)
    }
}

/// Cache-share comparison between two arms. Arms whose probe settings differ
/// are not compared; each side's probe-induced warming is reported instead.
public enum EvalCacheShareComparison: Sendable, Equatable {
    case comparable(lhs: Double?, rhs: Double?, probesOn: Bool)
    case probeSettingsDiffer(lhsProbedTurns: Int, rhsProbedTurns: Int)

    public static func compare(_ lhs: EvalTurnAggregate, _ rhs: EvalTurnAggregate) -> Self {
        let lhsAll = lhs.probedTurns == lhs.turns
        let rhsAll = rhs.probedTurns == rhs.turns
        let lhsNone = lhs.probedTurns == 0
        let rhsNone = rhs.probedTurns == 0
        if lhsAll && rhsAll {
            return .comparable(lhs: lhs.cacheShareWithProbes.share, rhs: rhs.cacheShareWithProbes.share, probesOn: true)
        }
        if lhsNone && rhsNone {
            return .comparable(
                lhs: lhs.cacheShareWithoutProbes.share, rhs: rhs.cacheShareWithoutProbes.share, probesOn: false)
        }
        return .probeSettingsDiffer(lhsProbedTurns: lhs.probedTurns, rhsProbedTurns: rhs.probedTurns)
    }
}
