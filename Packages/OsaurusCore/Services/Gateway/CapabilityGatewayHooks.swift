//
//  CapabilityGatewayHooks.swift
//  osaurus
//
//  The two places the gateway method lets a ranking act: the order of
//  `discover` results, and one retry when a sharp ranking and a missing call
//  disagree. A stated need orders `discover` through `CapabilityRanker`;
//  without one, the order needs fitted weights, which don't exist, so
//  results stay in index order. The retry is not adopted and never fires.
//  Nothing here reads message text.
//

import Foundation

/// How agent mode exposes installed capabilities to the Orchestrator. The
/// default stays native-all until the gateway passes its Stage 1 gate
/// against that baseline.
public enum OrchestratorCapabilityExposure: String, Sendable {
    /// Behind the `capability` gateway, with only the hot set as native tools.
    case gateway
    /// Every granted capability as a native tool: the native-all baseline.
    case nativeAll

    @TaskLocal public static var current: OrchestratorCapabilityExposure = .nativeAll
}

/// A prior over capability names for one point in a conversation.
public protocol CapabilityPriorProvider: Sendable {
    func prior(over names: [String]) async -> SignalReading<[String: Double]>
}

/// No fitted weights file exists yet.
public struct UnfittedCapabilityPriorProvider: CapabilityPriorProvider {
    public static let reason = "no fitted capability weights"

    public init() {}

    public func prior(over _: [String]) async -> SignalReading<[String: Double]> {
        .missing(reason: Self.reason)
    }
}

public enum CapabilityGatewayHooks {
    @TaskLocal public static var priorProvider: any CapabilityPriorProvider = UnfittedCapabilityPriorProvider()
    /// Orders `discover` results when the call states a need.
    @TaskLocal public static var ranker: any CapabilityRanker = LocalEmbeddingCapabilityRanker()

    /// `discover` order: by a measured prior, highest first and ties in index
    /// order; index order when the prior is missing.
    public static func resultOrder(
        _ entries: [CapabilityEntry], prior: SignalReading<[String: Double]>
    ) -> [CapabilityEntry] {
        guard let scores = prior.value else { return entries }
        return entries.enumerated()
            .sorted { lhs, rhs in
                let l = scores[lhs.element.name] ?? -.infinity
                let r = scores[rhs.element.name] ?? -.infinity
                return l == r ? lhs.offset < rhs.offset : l > r
            }
            .map(\.element)
    }

    /// Whether to retry the turn with the capability's index line restated.
    public static func disagreementRetry(
        callProbability _: SignalReading<Double>, prior _: SignalReading<[String: Double]>
    ) -> SignalReading<Bool> {
        .missing(reason: "no fitted disagreement trigger")
    }
}
