//
//  ModelSignals.swift
//  osaurus
//
//  The model's own probabilities at two points in a turn (vmlx-swift
//  probability hook, Parts 1 and 2): whether it is about to call a tool,
//  and which candidate it would write into a slot. Read-only; nothing here
//  changes how a turn decodes. A reading the engine cannot take faithfully
//  is `.missing` with the reason, never a substitute value.
//

import Foundation

/// A probability reading, or the reason it could not be taken.
public enum SignalReading<Value: Sendable & Codable & Equatable>: Sendable, Codable, Equatable {
    case measured(Value)
    case missing(reason: String)

    public var value: Value? {
        if case .measured(let value) = self { return value }
        return nil
    }

    public var missingReason: String? {
        if case .missing(let reason) = self { return reason }
        return nil
    }

    private enum CodingKeys: String, CodingKey { case status, value, reason }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        switch try container.decode(String.self, forKey: .status) {
        case "measured": self = .measured(try container.decode(Value.self, forKey: .value))
        case "missing": self = .missing(reason: try container.decode(String.self, forKey: .reason))
        case let other:
            throw DecodingError.dataCorruptedError(
                forKey: .status, in: container, debugDescription: "unknown signal status \(other)")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .measured(let value):
            try container.encode("measured", forKey: .status)
            try container.encode(value, forKey: .value)
        case .missing(let reason):
            try container.encode("missing", forKey: .status)
            try container.encode(reason, forKey: .reason)
        }
    }
}

/// Token classes named by meaning; the engine resolves them per model family.
public enum SignalTokenClass: String, Hashable, Sendable, Codable, CaseIterable {
    case toolCallStart
    case reasoningStart
    case endOfTurn
}

/// Where a choice would be written.
public enum SignalChoiceSlot: Hashable, Sendable, Codable {
    case continuation
    case toolArgument(tool: String, argument: String)

    private enum CodingKeys: String, CodingKey { case kind, tool, argument }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        switch try container.decode(String.self, forKey: .kind) {
        case "continuation": self = .continuation
        case "toolArgument":
            self = .toolArgument(
                tool: try container.decode(String.self, forKey: .tool),
                argument: try container.decode(String.self, forKey: .argument))
        case let other:
            throw DecodingError.dataCorruptedError(
                forKey: .kind, in: container, debugDescription: "unknown choice slot \(other)")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .continuation:
            try container.encode("continuation", forKey: .kind)
        case .toolArgument(let tool, let argument):
            try container.encode("toolArgument", forKey: .kind)
            try container.encode(tool, forKey: .tool)
            try container.encode(argument, forKey: .argument)
        }
    }
}

public struct SignalMessage: Sendable, Codable, Equatable {
    public var role: String
    public var content: String

    public init(role: String, content: String) {
        self.role = role
        self.content = content
    }
}

public struct SignalTool: Sendable, Codable, Equatable {
    public var name: String
    public var description: String
    /// JSON Schema of the tool's arguments.
    public var parameters: JSONValue

    public init(name: String, description: String, parameters: JSONValue) {
        self.name = name
        self.description = description
        self.parameters = parameters
    }
}

/// The request an ordinary turn would send: messages, tools, and the cache
/// chain id that turn would carry.
public struct SignalPrompt: Sendable, Codable, Equatable {
    public var modelId: String
    public var messages: [SignalMessage]
    public var tools: [SignalTool]
    public var cacheChainId: String?

    public init(modelId: String, messages: [SignalMessage], tools: [SignalTool], cacheChainId: String?) {
        self.modelId = modelId
        self.messages = messages
        self.tools = tools
        self.cacheChainId = cacheChainId
    }
}

/// Where the reported numbers came from.
public struct SignalSource: Sendable, Codable, Equatable {
    /// True when values come from the raw logits, before any sampler.
    public var rawLogits: Bool
    public var modelId: String
    public var quantization: String?
    public var toolCallFormat: String?
    public var reasoningParser: String?

    public init(rawLogits: Bool, modelId: String, quantization: String?, toolCallFormat: String?, reasoningParser: String?) {
        self.rawLogits = rawLogits
        self.modelId = modelId
        self.quantization = quantization
        self.toolCallFormat = toolCallFormat
        self.reasoningParser = reasoningParser
    }
}

/// What a probe did to and with the prompt cache. A probe on a cold prompt
/// stores the prompt's N - 1 prefix, which a following turn may then reuse;
/// `diskStores` counts the stores the engine recorded while the probe ran,
/// so probe-induced warming is reported apart from a turn's own cache share.
public struct SignalCacheUse: Sendable, Codable, Equatable {
    public var promptTokens: Int
    public var cacheHitTokens: Int
    public var prefillTokens: Int
    /// Engine disk-store counter delta across the probe; nil when the engine
    /// reported no diagnostics.
    public var diskStores: Int?

    public init(promptTokens: Int, cacheHitTokens: Int, prefillTokens: Int, diskStores: Int?) {
        self.promptTokens = promptTokens
        self.cacheHitTokens = cacheHitTokens
        self.prefillTokens = prefillTokens
        self.diskStores = diskStores
    }
}

public struct SignalTopToken: Sendable, Codable, Equatable {
    public var tokenId: Int
    public var text: String
    public var logprob: Double

    public init(tokenId: Int, text: String, logprob: Double) {
        self.tokenId = tokenId
        self.text = text
        self.logprob = logprob
    }
}

/// How a resolved class token relates to the markers the model's tool-call
/// and reasoning parsers publish.
public enum SignalMarkerMatch: String, Sendable, Codable, Equatable {
    /// The token is a whole published marker.
    case whole
    /// The token is only the first piece of a published marker: the marker
    /// is not one token in this vocabulary.
    case inexact
    /// The token is neither a published marker nor a piece of one.
    case unverified
}

/// One resolved class token.
public struct SignalClassToken: Sendable, Codable, Equatable {
    public var tokenId: Int
    public var token: String?
    public var marker: SignalMarkerMatch

    public init(tokenId: Int, token: String?, marker: SignalMarkerMatch) {
        self.tokenId = tokenId
        self.token = token
        self.marker = marker
    }
}

public struct NextTokenSignal: Sendable, Codable, Equatable {
    public var top: [SignalTopToken]
    /// Total log-probability of each requested class, keyed by class name.
    /// A class that resolved to no token, or to any token that is not a
    /// whole marker, is `.missing`.
    public var classLogprob: [String: SignalReading<Double>]
    /// The vocabulary tokens each class resolved to, keyed by class name.
    public var classTokens: [String: [SignalClassToken]]
    public var forwardSteps: Int
    public var latencyMs: Double
    public var cache: SignalCacheUse
    public var source: SignalSource

    public init(
        top: [SignalTopToken], classLogprob: [String: SignalReading<Double>],
        classTokens: [String: [SignalClassToken]],
        forwardSteps: Int, latencyMs: Double, cache: SignalCacheUse, source: SignalSource
    ) {
        self.top = top
        self.classLogprob = classLogprob
        self.classTokens = classTokens
        self.forwardSteps = forwardSteps
        self.latencyMs = latencyMs
        self.cache = cache
        self.source = source
    }
}

public struct ChoiceSignal: Sendable, Codable, Equatable {
    /// Log-probabilities normalized over the candidates.
    public var normalizedLogprob: [String: Double]
    /// Each candidate's conditional sequence log-probability before normalization.
    public var unnormalizedLogprob: [String: Double]
    public var forwardSteps: Int
    public var trieForwardSteps: Int
    public var latencyMs: Double
    public var cache: SignalCacheUse
    public var source: SignalSource

    public init(
        normalizedLogprob: [String: Double], unnormalizedLogprob: [String: Double], forwardSteps: Int,
        trieForwardSteps: Int, latencyMs: Double, cache: SignalCacheUse, source: SignalSource
    ) {
        self.normalizedLogprob = normalizedLogprob
        self.unnormalizedLogprob = unnormalizedLogprob
        self.forwardSteps = forwardSteps
        self.trieForwardSteps = trieForwardSteps
        self.latencyMs = latencyMs
        self.cache = cache
        self.source = source
    }
}

public protocol ModelSignalProvider: Sendable {
    func probeNextToken(_ prompt: SignalPrompt, topK: Int, classes: [SignalTokenClass]) async
        -> SignalReading<NextTokenSignal>
    func probeChoice(_ prompt: SignalPrompt, candidates: [String], slot: SignalChoiceSlot) async
        -> SignalReading<ChoiceSignal>
}

/// For lanes with no probability probe (the cloud lane): every reading is
/// `.missing` with the lane's reason.
public struct UnavailableModelSignalProvider: ModelSignalProvider {
    public let reason: String

    public init(reason: String) {
        self.reason = reason
    }

    public func probeNextToken(_ prompt: SignalPrompt, topK: Int, classes: [SignalTokenClass]) async
        -> SignalReading<NextTokenSignal>
    {
        .missing(reason: reason)
    }

    public func probeChoice(_ prompt: SignalPrompt, candidates: [String], slot: SignalChoiceSlot) async
        -> SignalReading<ChoiceSignal>
    {
        .missing(reason: reason)
    }
}
