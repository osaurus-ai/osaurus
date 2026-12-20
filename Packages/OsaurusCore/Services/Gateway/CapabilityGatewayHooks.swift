//
//  CapabilityGatewayHooks.swift
//  osaurus
//
//  The three places the gateway method lets probabilities act: the order of
//  `discover` results, a capped bias on the constrained name choice, and a
//  retry when a sharp prior and a low call probability disagree. Each needs
//  a fitted weights file, and the bias also needs the runtime's prior hook
//  (vmlx-swift Part 4). Neither exists, so every hook is inert: results
//  stay in index order, no bias is applied, and no retry fires. Nothing
//  here reads message text.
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

    /// The bias the constrained name choice would receive.
    public static func decodingBias(prior _: SignalReading<[String: Double]>) -> SignalReading<[String: Double]> {
        .missing(reason: "runtime prior hook (vmlx-swift Part 4) is not pinned")
    }

    /// Whether to retry the turn with the capability's index line restated.
    public static func disagreementRetry(
        callProbability _: SignalReading<Double>, prior _: SignalReading<[String: Double]>
    ) -> SignalReading<Bool> {
        .missing(reason: "no fitted disagreement trigger")
    }
}
