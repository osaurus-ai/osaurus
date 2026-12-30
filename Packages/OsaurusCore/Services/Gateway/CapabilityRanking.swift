//
//  CapabilityRanking.swift
//  osaurus
//
//  How `discover` orders capabilities for a stated need, and the record of
//  every reading behind an order. Local embeddings are the one source the
//  product requires; the fitted weights that will combine with them do not
//  exist yet, so the order is plain similarity. A reading that could not be
//  taken is missing with its reason, and the results then stay in index
//  order. Nothing here falls back to matching words.
//

import Foundation

/// Where a ranking over capabilities came from.
public enum CapabilityRankingSource: String, Codable, Sendable, CaseIterable {
    /// Similarity between the discover query and each use-when line.
    case localEmbeddings
    /// A short constrained call that asks the chat model to choose.
    case selectionCall
    /// Log-probabilities a provider returned.
    case providerLogprobs
    /// The local runtime's next-token and choice probes.
    case localProbes
}

public enum CapabilityRankingBasis: String, Codable, Sendable {
    /// The chat model's own probabilities.
    case measured
    /// A stand-in for them, such as embedding similarity.
    case estimated
    case missing
}

/// One ranking over capability names, with where it came from.
public struct CapabilityRankingReading: Codable, Sendable, Equatable {
    public let source: CapabilityRankingSource
    public let basis: CapabilityRankingBasis
    /// The model that produced the scores: for embeddings, the embedding model.
    public let modelId: String?
    /// Whether fitted weights were combined into the scores.
    public let weightsFitted: Bool
    /// Higher is better. Empty when the reading is missing.
    public let scores: [String: Double]
    public let missingReason: String?

    public static func estimated(
        source: CapabilityRankingSource, modelId: String, scores: [String: Double]
    ) -> CapabilityRankingReading {
        .init(
            source: source, basis: .estimated, modelId: modelId, weightsFitted: false, scores: scores,
            missingReason: nil)
    }

    public static func missing(
        source: CapabilityRankingSource, modelId: String?, reason: String
    ) -> CapabilityRankingReading {
        .init(
            source: source, basis: .missing, modelId: modelId, weightsFitted: false, scores: [:],
            missingReason: reason)
    }

    /// The scores in the shape `CapabilityGatewayHooks.resultOrder` reads.
    public var prior: SignalReading<[String: Double]> {
        basis == .missing ? .missing(reason: missingReason ?? "missing") : .measured(scores)
    }
}

/// Orders capabilities for a stated need.
public protocol CapabilityRanker: Sendable {
    func rank(query: String, entries: [CapabilityEntry]) async -> CapabilityRankingReading
}

/// Cosine similarity between the query and each entry's use-when line,
/// under the embedding model the app already runs.
public struct LocalEmbeddingCapabilityRanker: CapabilityRanker {
    private let modelId: String
    private let embed: @Sendable ([String]) async throws -> [[Float]]

    public init() {
        self.init(modelId: EmbeddingService.modelId) { try await EmbeddingService.shared.embed(texts: $0) }
    }

    init(modelId: String, embed: @escaping @Sendable ([String]) async throws -> [[Float]]) {
        self.modelId = modelId
        self.embed = embed
    }

    public func rank(query: String, entries: [CapabilityEntry]) async -> CapabilityRankingReading {
        func missing(_ reason: String) -> CapabilityRankingReading {
            .missing(source: .localEmbeddings, modelId: modelId, reason: reason)
        }
        guard !entries.isEmpty else { return missing("no entries to rank") }
        let vectors: [[Float]]
        do {
            vectors = try await embed([query] + entries.map(\.useWhen))
        } catch {
            return missing("embedding failed: \(error.localizedDescription)")
        }
        guard vectors.count == entries.count + 1 else { return missing("embedder returned \(vectors.count) vectors") }
        var scores: [String: Double] = [:]
        for (entry, vector) in zip(entries, vectors.dropFirst()) {
            scores[entry.name] = Self.cosine(vectors[0], vector)
        }
        // A query the embedder has no vocabulary for embeds to zero and is
        // similar to nothing; that is no reading, not a low score.
        guard !scores.isEmpty else { return missing("the query has no embedding") }
        return .estimated(source: .localEmbeddings, modelId: modelId, scores: scores)
    }

    /// Nil when either vector is zero, not finite, or of another width.
    static func cosine(_ a: [Float], _ b: [Float]) -> Double? {
        guard a.count == b.count else { return nil }
        var dot = 0.0
        var aa = 0.0
        var bb = 0.0
        for (x, y) in zip(a, b) {
            dot += Double(x) * Double(y)
            aa += Double(x) * Double(x)
            bb += Double(y) * Double(y)
        }
        let value = dot / (aa * bb).squareRoot()
        return value.isFinite ? value : nil
    }
}

/// One gateway call as it was carried out.
public struct CapabilityGatewayEvent: Codable, Sendable, Equatable {
    public enum Outcome: String, Codable, Sendable {
        case discovered
        case described
        /// An invoke of an undescribed capability: its contract was
        /// returned and nothing ran.
        case contractReturned
        /// An invoke past the look-before-invoke check whose arguments
        /// don't match the contract. Nothing ran.
        case invalidArguments
        case ran
    }

    public let outcome: Outcome
    /// The capability named; nil for discover.
    public let name: String?
    public let kind: CapabilityKind?
    /// Discover only: the Orchestrator's stated need, when it gave one.
    public let query: String?
    /// Discover only: the reading that ordered the results.
    public let reading: CapabilityRankingReading?

    init(
        _ outcome: Outcome, entry: CapabilityEntry? = nil, query: String? = nil,
        reading: CapabilityRankingReading? = nil
    ) {
        self.outcome = outcome
        name = entry?.name
        kind = entry?.kind
        self.query = query
        self.reading = reading
    }
}

public enum CapabilityGatewayObserver {
    /// Called after every gateway call run under it. Observing changes
    /// nothing about the call.
    @TaskLocal public static var current: (@Sendable (CapabilityGatewayEvent) -> Void)?
}

/// Which contracts each conversation can still see. A contract that has
/// since changed, or whose result has folded, counts as not shown. Kept in memory only: after a relaunch
/// the first invoke returns the contract once more.
@MainActor
enum CapabilityDescribedLog {
    private struct Shown {
        let contract: JSONValue
        /// The call whose result holds the contract.
        let callId: String?
    }

    private static var shown: [String: [String: Shown]] = [:]

    static func record(_ entry: CapabilityEntry, sessionId: String?, callId: String? = nil) {
        shown[sessionId ?? "", default: [:]][entry.name] = Shown(contract: entry.contract, callId: callId)
    }

    static func contains(_ entry: CapabilityEntry, sessionId: String?) -> Bool {
        shown[sessionId ?? ""]?[entry.name]?.contract == entry.contract
    }

    static func names(sessionId: String?) -> Set<String> { Set((shown[sessionId ?? ""] ?? [:]).keys) }

    /// The results of these calls left the prompt, and the contracts they
    /// held with them.
    static func forget(callIds: Set<String>) {
        guard !callIds.isEmpty else { return }
        shown = shown.mapValues { $0.filter { !callIds.contains($0.value.callId ?? "") } }
    }

    static func _resetForTests() {
        shown = [:]
    }
}

extension CapabilityEntry {
    /// What `describe` returns: the entry, its argument schema, and an
    /// installed workflow's steps.
    @MainActor
    var contract: JSONValue {
        var contract: [String: JSONValue] = [
            "name": .string(name),
            "kind": .string(kind.rawValue),
            "use_when": .string(useWhen),
            "arguments": parameters ?? .object(["type": .string("object"), "properties": .object([:])]),
        ]
        if case .workflow(let id) = backing, let steps = OrchestratorTargets.steps(ofWorkflow: id) {
            contract["steps"] = .array(steps.map(JSONValue.string))
        }
        return .object(contract)
    }
}
