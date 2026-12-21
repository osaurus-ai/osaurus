//
//  LocalTextBackend.swift
//  osaurus
//
//  Engine-neutral protocol and value types for local LLM / VLM text & multimodal
//  execution, next-token/choice probing, tokenization, chat templates, and
//  prefix-cache / memory / concurrency controls.
//

import Foundation

// MARK: - Chat & Media Messages

/// Media attachment carried on a `LocalChatMessage` without engine-specific types.
public enum LocalMediaAttachment: Sendable, Equatable {
    case imageURL(URL)
    case imageData(Data, mimeType: String)
    case videoURL(URL)
    case audioURL(URL)
    case audioData(Data, sampleRate: Int)
}

/// Template-facing chat message independent of vMLX or TREX SDK types.
public struct LocalChatMessage: Sendable, Equatable {
    public enum Role: String, Codable, Sendable, Equatable {
        case system
        case developer
        case user
        case assistant
        case tool
    }

    public struct ToolCallRecord: Codable, Sendable, Equatable {
        public var id: String?
        public var name: String
        /// Raw argument JSON exactly as emitted by the model or client.
        public var argumentsJSON: String

        public init(id: String? = nil, name: String, argumentsJSON: String) {
            self.id = id
            self.name = name
            self.argumentsJSON = argumentsJSON
        }
    }

    public var role: Role
    public var content: String
    public var reasoningContent: String?
    public var toolCalls: [ToolCallRecord]
    public var toolCallId: String?
    public var mediaAttachments: [LocalMediaAttachment]

    public var mediaCount: Int { mediaAttachments.count }

    public init(
        role: Role,
        content: String,
        reasoningContent: String? = nil,
        toolCalls: [ToolCallRecord] = [],
        toolCallId: String? = nil,
        mediaAttachments: [LocalMediaAttachment] = []
    ) {
        self.role = role
        self.content = content
        self.reasoningContent = reasoningContent
        self.toolCalls = toolCalls
        self.toolCallId = toolCallId
        self.mediaAttachments = mediaAttachments
    }
}

// MARK: - Sampling & Prefix Cache Plans

/// Resolved sampling parameters (request > server defaults > bundle defaults).
public struct LocalResolvedSampling: Codable, Sendable, Equatable {
    public var temperature: Float
    public var maxTokens: Int
    public var topP: Float
    public var topK: Int
    public var minP: Float
    public var repetitionPenalty: Float?
    public var presencePenalty: Float?
    public var frequencyPenalty: Float?
    public var seed: UInt64?

    public init(
        temperature: Float = 0.7,
        maxTokens: Int = 2048,
        topP: Float = 1.0,
        topK: Int = 0,
        minP: Float = 0.0,
        repetitionPenalty: Float? = nil,
        presencePenalty: Float? = nil,
        frequencyPenalty: Float? = nil,
        seed: UInt64? = nil
    ) {
        self.temperature = temperature
        self.maxTokens = maxTokens
        self.topP = topP
        self.topK = topK
        self.minP = minP
        self.repetitionPenalty = repetitionPenalty
        self.presencePenalty = presencePenalty
        self.frequencyPenalty = frequencyPenalty
        self.seed = seed
    }
}

/// Prefix-cache storage tier plan resolved from Settings → Server → Cache.
public enum LocalPrefixCachePlan: Sendable, Equatable {
    case off
    case ram(budgetBytes: UInt64?)
    /// Backend-owned SSD prefix cache directory (never shared across engines).
    case ssd(directory: URL, budgetBytes: UInt64)
    case tiered(ramBudgetBytes: UInt64?, ssdDirectory: URL, ssdBudgetBytes: UInt64)

    public var signature: String {
        switch self {
        case .off:
            return "off"
        case .ram(let budget):
            return "ram:\(budget.map(String.init) ?? "auto")"
        case .ssd(let directory, let budget):
            return "ssd:\(directory.path):\(budget)"
        case .tiered(let ramBudget, let ssdDirectory, let ssdBudget):
            return "tiered:\(ramBudget.map(String.init) ?? "auto"):\(ssdDirectory.path):\(ssdBudget)"
        }
    }
}

/// Scope for `LocalTextBackend.clearPrefixCache(modelName:scope:)`.
public enum LocalPrefixCacheClearScope: String, Sendable, Equatable {
    case ramOnly
    case diskOnly
    case all
}

// MARK: - Load, Generation, Probing & Telemetry Requests/Results

/// Explicit model load request (supports cancellation via Swift structured concurrency).
public struct LocalModelLoadRequest: Sendable, Equatable {
    public var modelId: String
    public var modelName: String
    public var directory: URL
    public var prefixCache: LocalPrefixCachePlan
    public var maxBatchSize: Int
    public var speculationEnabled: Bool?
    public var interactive: Bool
    public var suppressProgressUI: Bool
    public var loadSignature: String

    public init(
        modelId: String,
        modelName: String,
        directory: URL,
        prefixCache: LocalPrefixCachePlan = .off,
        maxBatchSize: Int = 1,
        speculationEnabled: Bool? = nil,
        interactive: Bool = true,
        suppressProgressUI: Bool = false,
        loadSignature: String = ""
    ) {
        self.modelId = modelId
        self.modelName = modelName
        self.directory = directory
        self.prefixCache = prefixCache
        self.maxBatchSize = maxBatchSize
        self.speculationEnabled = speculationEnabled
        self.interactive = interactive
        self.suppressProgressUI = suppressProgressUI
        self.loadSignature = loadSignature
    }
}

/// Summary returned once a local text/VLM model is resident.
public struct LocalLoadedModelInfo: Sendable, Equatable {
    public var modelId: String
    public var modelName: String
    public var directory: URL
    public var residentWeightBytes: UInt64
    public var ssdResidentBytes: UInt64
    public var speculationSummary: String?
    public var loadReceiptJSON: String?

    public init(
        modelId: String,
        modelName: String,
        directory: URL,
        residentWeightBytes: UInt64,
        ssdResidentBytes: UInt64 = 0,
        speculationSummary: String? = nil,
        loadReceiptJSON: String? = nil
    ) {
        self.modelId = modelId
        self.modelName = modelName
        self.directory = directory
        self.residentWeightBytes = residentWeightBytes
        self.ssdResidentBytes = ssdResidentBytes
        self.speculationSummary = speculationSummary
        self.loadReceiptJSON = loadReceiptJSON
    }
}

/// Generation request supporting both chat completions (`messages`) and raw
/// `/v1/completions` prompts (`rawPrompt != nil`).
public struct LocalGenerationRequest: Sendable, Equatable {
    public var modelId: String
    public var modelName: String
    public var directory: URL
    public var messages: [LocalChatMessage]
    /// Non-nil for `/v1/completions` raw prompts (bypasses chat template).
    public var rawPrompt: String?
    /// OpenAI-style tool definitions passed to the bundle's chat template.
    public var tools: [[String: JSONValue]]?
    /// Chat-template kwargs (`enable_thinking`, `reasoning_effort`, `tool_choice`, ...).
    public var templateContext: [String: JSONValue]
    public var sampling: LocalResolvedSampling
    public var maxTokensExplicit: Bool
    public var admissionPositionLimit: Int?
    public var stopSequences: [String]
    public var prefixCache: LocalPrefixCachePlan
    public var sessionId: String?
    public var conversationChainId: String?
    public var suppressProgressUI: Bool
    public var interactive: Bool
    public var maxBatchSize: Int
    public var speculationEnabled: Bool?
    /// Auxiliary housekeeping turns restore prefixes without persisting new checkpoints.
    public var auxiliaryCacheIntent: Bool

    public init(
        modelId: String,
        modelName: String,
        directory: URL,
        messages: [LocalChatMessage] = [],
        rawPrompt: String? = nil,
        tools: [[String: JSONValue]]? = nil,
        templateContext: [String: JSONValue] = [:],
        sampling: LocalResolvedSampling = LocalResolvedSampling(),
        maxTokensExplicit: Bool = false,
        admissionPositionLimit: Int? = nil,
        stopSequences: [String] = [],
        prefixCache: LocalPrefixCachePlan = .off,
        sessionId: String? = nil,
        conversationChainId: String? = nil,
        suppressProgressUI: Bool = false,
        interactive: Bool = true,
        maxBatchSize: Int = 1,
        speculationEnabled: Bool? = nil,
        auxiliaryCacheIntent: Bool = false
    ) {
        self.modelId = modelId
        self.modelName = modelName
        self.directory = directory
        self.messages = messages
        self.rawPrompt = rawPrompt
        self.tools = tools
        self.templateContext = templateContext
        self.sampling = sampling
        self.maxTokensExplicit = maxTokensExplicit
        self.admissionPositionLimit = admissionPositionLimit
        self.stopSequences = stopSequences
        self.prefixCache = prefixCache
        self.sessionId = sessionId
        self.conversationChainId = conversationChainId
        self.suppressProgressUI = suppressProgressUI
        self.interactive = interactive
        self.maxBatchSize = maxBatchSize
        self.speculationEnabled = speculationEnabled
        self.auxiliaryCacheIntent = auxiliaryCacheIntent
    }
}

/// Request to score the next-token distribution at the end of a prompt.
public struct LocalNextTokenProbeRequest: Sendable, Equatable {
    public var modelName: String
    public var messages: [LocalChatMessage]
    public var rawPrompt: String?
    public var templateContext: [String: JSONValue]
    public var topK: Int

    public init(
        modelName: String,
        messages: [LocalChatMessage] = [],
        rawPrompt: String? = nil,
        templateContext: [String: JSONValue] = [:],
        topK: Int = 16
    ) {
        self.modelName = modelName
        self.messages = messages
        self.rawPrompt = rawPrompt
        self.templateContext = templateContext
        self.topK = topK
    }
}

public struct LocalTokenLogProb: Codable, Sendable, Equatable {
    public var tokenId: Int
    public var token: String
    public var logProb: Float

    public init(tokenId: Int, token: String, logProb: Float) {
        self.tokenId = tokenId
        self.token = token
        self.logProb = logProb
    }
}

public struct LocalNextTokenProbeResult: Codable, Sendable, Equatable {
    public var promptTokenCount: Int
    public var topTokens: [LocalTokenLogProb]

    public init(promptTokenCount: Int, topTokens: [LocalTokenLogProb]) {
        self.promptTokenCount = promptTokenCount
        self.topTokens = topTokens
    }
}

/// Request to score a fixed list of candidate continuations against a prompt.
public struct LocalChoiceProbeRequest: Sendable, Equatable {
    public var modelName: String
    public var messages: [LocalChatMessage]
    public var rawPrompt: String?
    public var templateContext: [String: JSONValue]
    public var choices: [String]

    public init(
        modelName: String,
        messages: [LocalChatMessage] = [],
        rawPrompt: String? = nil,
        templateContext: [String: JSONValue] = [:],
        choices: [String]
    ) {
        self.modelName = modelName
        self.messages = messages
        self.rawPrompt = rawPrompt
        self.templateContext = templateContext
        self.choices = choices
    }
}

public struct LocalChoiceScore: Codable, Sendable, Equatable {
    public var choice: String
    public var logProb: Float
    public var tokenCount: Int

    public init(choice: String, logProb: Float, tokenCount: Int) {
        self.choice = choice
        self.logProb = logProb
        self.tokenCount = tokenCount
    }
}

public struct LocalChoiceProbeResult: Codable, Sendable, Equatable {
    public var promptTokenCount: Int
    public var scores: [LocalChoiceScore]
    public var bestIndex: Int?

    public init(promptTokenCount: Int, scores: [LocalChoiceScore], bestIndex: Int?) {
        self.promptTokenCount = promptTokenCount
        self.scores = scores
        self.bestIndex = bestIndex
    }
}

/// Request to render a chat conversation through the model bundle's chat template.
public struct LocalChatTemplateRequest: Sendable, Equatable {
    public var modelName: String
    public var messages: [LocalChatMessage]
    public var tools: [[String: JSONValue]]?
    public var templateContext: [String: JSONValue]
    public var addGenerationPrompt: Bool

    public init(
        modelName: String,
        messages: [LocalChatMessage],
        tools: [[String: JSONValue]]? = nil,
        templateContext: [String: JSONValue] = [:],
        addGenerationPrompt: Bool = true
    ) {
        self.modelName = modelName
        self.messages = messages
        self.tools = tools
        self.templateContext = templateContext
        self.addGenerationPrompt = addGenerationPrompt
    }
}

/// Engine-neutral prefix-cache usage and hit/miss counters.
public struct LocalPrefixCacheUsage: Codable, Sendable, Equatable {
    public var ramBytes: UInt64
    public var ramBudgetBytes: UInt64?
    public var ramEntryCount: Int
    public var diskBytes: UInt64
    public var diskBudgetBytes: UInt64?
    public var diskEntryCount: Int
    public var hitCount: UInt64
    public var missCount: UInt64
    public var restoredTokenCount: UInt64
    public var diskDirectory: URL?

    public init(
        ramBytes: UInt64 = 0,
        ramBudgetBytes: UInt64? = nil,
        ramEntryCount: Int = 0,
        diskBytes: UInt64 = 0,
        diskBudgetBytes: UInt64? = nil,
        diskEntryCount: Int = 0,
        hitCount: UInt64 = 0,
        missCount: UInt64 = 0,
        restoredTokenCount: UInt64 = 0,
        diskDirectory: URL? = nil
    ) {
        self.ramBytes = ramBytes
        self.ramBudgetBytes = ramBudgetBytes
        self.ramEntryCount = ramEntryCount
        self.diskBytes = diskBytes
        self.diskBudgetBytes = diskBudgetBytes
        self.diskEntryCount = diskEntryCount
        self.hitCount = hitCount
        self.missCount = missCount
        self.restoredTokenCount = restoredTokenCount
        self.diskDirectory = diskDirectory
    }
}

/// Engine-neutral GPU/RAM/SSD memory telemetry snapshot.
public struct LocalMemoryTelemetry: Codable, Sendable, Equatable {
    public var activeGPUBytes: UInt64
    public var cachePoolBytes: UInt64
    public var peakGPUBytes: UInt64
    public var residentWeightBytes: UInt64
    public var kvCacheRAMBytes: UInt64
    public var kvCacheDiskBytes: UInt64
    public var ssdStreamedBytes: UInt64

    public init(
        activeGPUBytes: UInt64 = 0,
        cachePoolBytes: UInt64 = 0,
        peakGPUBytes: UInt64 = 0,
        residentWeightBytes: UInt64 = 0,
        kvCacheRAMBytes: UInt64 = 0,
        kvCacheDiskBytes: UInt64 = 0,
        ssdStreamedBytes: UInt64 = 0
    ) {
        self.activeGPUBytes = activeGPUBytes
        self.cachePoolBytes = cachePoolBytes
        self.peakGPUBytes = peakGPUBytes
        self.residentWeightBytes = residentWeightBytes
        self.kvCacheRAMBytes = kvCacheRAMBytes
        self.kvCacheDiskBytes = kvCacheDiskBytes
        self.ssdStreamedBytes = ssdStreamedBytes
    }
}

/// Engine-neutral summary of a loaded model's KV / recurrent / SWA cache topology.
public struct LocalCacheTopologySnapshot: Codable, Sendable, Equatable {
    public var modelName: String
    public var layerCount: Int
    public var kvLayerCount: Int
    public var recurrentLayerCount: Int
    public var slidingWindowLayerCount: Int
    public var kvQuantizationBits: Int?
    public var supportsExactDiskRestore: Bool
    public var summary: String

    public init(
        modelName: String,
        layerCount: Int,
        kvLayerCount: Int,
        recurrentLayerCount: Int = 0,
        slidingWindowLayerCount: Int = 0,
        kvQuantizationBits: Int? = nil,
        supportsExactDiskRestore: Bool = false,
        summary: String = ""
    ) {
        self.modelName = modelName
        self.layerCount = layerCount
        self.kvLayerCount = kvLayerCount
        self.recurrentLayerCount = recurrentLayerCount
        self.slidingWindowLayerCount = slidingWindowLayerCount
        self.kvQuantizationBits = kvQuantizationBits
        self.supportsExactDiskRestore = supportsExactDiskRestore
        self.summary = summary
    }
}

// MARK: - LocalTextBackend Protocol

/// Engine seam for local LLM & VLM text/multimodal inference.
protocol LocalTextBackend: Sendable {
    var engine: LocalInferenceEngine { get }

    /// Loads (or reuses) a model bundle. Respects structured `Task` cancellation
    /// so in-flight loads abort cleanly on model switch or user cancel.
    func load(
        _ request: LocalModelLoadRequest,
        onProgress: (@Sendable (Double) -> Void)?
    ) async throws -> LocalLoadedModelInfo

    /// Streams chat or raw-completion events. Cancelling the consuming task or
    /// ending stream iteration aborts the generation cleanly.
    func generate(_ request: LocalGenerationRequest) async throws -> ModelRuntimeEventStream

    /// Evaluates next-token log-probabilities for the prompt tail.
    func probeNextToken(_ request: LocalNextTokenProbeRequest) async throws -> LocalNextTokenProbeResult

    /// Scores candidate continuations against the prompt.
    func probeChoice(_ request: LocalChoiceProbeRequest) async throws -> LocalChoiceProbeResult

    /// Tokenizes raw text using the resident model's tokenizer.
    func tokenize(modelName: String, text: String, addSpecialTokens: Bool) async throws -> [Int]

    /// Renders a chat prompt using the resident model's chat template.
    func applyChatTemplate(_ request: LocalChatTemplateRequest) async throws -> String

    /// Current prefix-cache occupancy and hit/miss counters.
    func cacheUsage(modelName: String?) async -> LocalPrefixCacheUsage

    /// Current active/pool/weight/KV/SSD memory telemetry.
    func memoryTelemetry(modelName: String?) async -> LocalMemoryTelemetry

    /// Cache-layer topology of a resident model, or `nil` if not loaded.
    func cacheTopology(modelName: String) async -> LocalCacheTopologySnapshot?

    /// Clears RAM and/or SSD prefix cache entries.
    func clearPrefixCache(modelName: String?, scope: LocalPrefixCacheClearScope) async throws

    /// Reclaims RAM caches/pools under memory pressure; returns reclaimed bytes.
    @discardableResult
    func evictRamForPressure(targetFreeBytes: UInt64?) async -> UInt64

    /// Updates active conversation chain IDs protected from SSD quota eviction.
    func setProtectedChains(_ chainIds: Set<String>) async

    /// Updates the SSD prefix-cache byte quota live without unloading models.
    func updateDiskQuota(budgetBytes: UInt64, directory: URL?) async

    /// Updates maximum continuous-batch concurrency.
    func updateMaxBatchSize(_ maxBatchSize: Int, modelName: String?) async

    /// Toggles speculative decoding for subsequent requests.
    func setSpeculationEnabled(_ enabled: Bool, modelName: String?) async

    /// Cancels active generations (all models when `modelName` is `nil`).
    func cancel(modelName: String?) async

    /// Unloads one resident model; returns `true` if it was resident.
    @discardableResult
    func unload(modelName: String) async -> Bool

    /// Unloads all resident models on this backend.
    func unloadAll() async

    /// Names of models currently resident on this backend.
    func residentModelNames() async -> [String]

    /// Drains active work and releases all backend resources for clean process exit.
    func shutdown() async
}
