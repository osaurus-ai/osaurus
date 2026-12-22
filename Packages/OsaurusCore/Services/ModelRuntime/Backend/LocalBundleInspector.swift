//
//  LocalBundleInspector.swift
//  osaurus
//
//  Engine-neutral protocol for zero-GPU-load model bundle inspection: weight
//  format detection, modalities, GPU vs. SSD-resident byte accounting, and
//  speculative-decoding / reasoning capability discovery from headers and
//  metadata alone.
//

import Foundation

/// On-disk weight / quantization container format detected from bundle metadata
/// and tensor headers (never from directory names alone).
public enum LocalBundleFormat: String, Codable, CaseIterable, Sendable, Equatable, Hashable {
    case mlx
    case jang
    case jangh
    case janght
    case jangtq
    case gguf
    case safetensors
    case fp8
    case nvfp4
    case mxfp4
    case mxfp8
    case bonsai
    case exl3
    case unknown
}

/// Modalities supported by a local model bundle.
public struct LocalBundleModalities: Codable, Sendable, Equatable {
    public var text: Bool
    public var vision: Bool
    public var audio: Bool
    public var video: Bool
    public var imageGeneration: Bool
    public var videoGeneration: Bool
    public var embedding: Bool
    public var decision: Bool

    public init(
        text: Bool = true,
        vision: Bool = false,
        audio: Bool = false,
        video: Bool = false,
        imageGeneration: Bool = false,
        videoGeneration: Bool = false,
        embedding: Bool = false,
        decision: Bool = false
    ) {
        self.text = text
        self.vision = vision
        self.audio = audio
        self.video = video
        self.imageGeneration = imageGeneration
        self.videoGeneration = videoGeneration
        self.embedding = embedding
        self.decision = decision
    }
}

/// Speculative-decoding capabilities discovered from bundle tensors/subfolders.
public struct LocalBundleSpeculationCapability: Codable, Sendable, Equatable {
    public var supportsNativeMTP: Bool
    public var nativeMTPHeadCount: Int?
    /// Bundled drafter kind when present (`"dspark"`, `"dflash2"`, `"uno"`, etc.).
    public var bundledDrafterKind: String?
    public var bundledDrafterDirectory: URL?

    public init(
        supportsNativeMTP: Bool = false,
        nativeMTPHeadCount: Int? = nil,
        bundledDrafterKind: String? = nil,
        bundledDrafterDirectory: URL? = nil
    ) {
        self.supportsNativeMTP = supportsNativeMTP
        self.nativeMTPHeadCount = nativeMTPHeadCount
        self.bundledDrafterKind = bundledDrafterKind
        self.bundledDrafterDirectory = bundledDrafterDirectory
    }
}

/// Reasoning / thinking contract discovered from the bundle's chat template and
/// `generation_config.json`.
public struct LocalBundleReasoningCapability: Codable, Sendable, Equatable {
    public var supportsThinking: Bool
    public var hasEnableThinkingKwarg: Bool
    public var defaultThinkingOn: Bool
    public var declaredDefaultThinkingOn: Bool?
    public var preservesOmittedThinking: Bool
    public var templateInjectsThinkTag: Bool
    public var reasoningEffortLevels: [String]

    public var isToggleableThinking: Bool {
        supportsThinking && hasEnableThinkingKwarg
    }

    public init(
        supportsThinking: Bool = false,
        hasEnableThinkingKwarg: Bool = false,
        defaultThinkingOn: Bool = false,
        declaredDefaultThinkingOn: Bool? = nil,
        preservesOmittedThinking: Bool = false,
        templateInjectsThinkTag: Bool = false,
        reasoningEffortLevels: [String] = []
    ) {
        self.supportsThinking = supportsThinking
        self.hasEnableThinkingKwarg = hasEnableThinkingKwarg
        self.defaultThinkingOn = defaultThinkingOn
        self.declaredDefaultThinkingOn = declaredDefaultThinkingOn
        self.preservesOmittedThinking = preservesOmittedThinking
        self.templateInjectsThinkTag = templateInjectsThinkTag
        self.reasoningEffortLevels = reasoningEffortLevels
    }
}

/// Complete zero-GPU-load inspection report for one local model bundle.
public struct LocalBundleInspection: Codable, Sendable, Equatable {
    public var directory: URL
    public var modelType: String?
    public var format: LocalBundleFormat
    public var supportedEngines: Set<LocalInferenceEngine>
    public var modalities: LocalBundleModalities
    public var totalWeightBytes: UInt64
    public var gpuResidentWeightBytes: UInt64
    /// Bytes kept SSD-resident (e.g. PLE / Engram n-gram tables streamed via `pread`).
    public var ssdResidentBytes: UInt64
    /// Sum of routed MoE expert weight bytes (excluding embeddings, shared experts,
    /// attention, and PLE/Engram tables); `0` on dense models.
    public var routedExpertBytes: UInt64
    public var speculation: LocalBundleSpeculationCapability
    public var reasoning: LocalBundleReasoningCapability
    public var contextLength: Int?
    public var supportsTools: Bool = true
    public var toolCallSyntax: String? = nil
    public var isMoE: Bool = false
    public var supportsExpertOffload: Bool = false
    public var moeLayerCount: Int = 0
    public var expertsPerLayer: Int = 0
    public var expertsTopK: Int = 0
    public var expertStagingBytes: UInt64 = 0

    public init(
        directory: URL,
        modelType: String? = nil,
        format: LocalBundleFormat = .unknown,
        supportedEngines: Set<LocalInferenceEngine> = [],
        modalities: LocalBundleModalities = LocalBundleModalities(),
        totalWeightBytes: UInt64 = 0,
        gpuResidentWeightBytes: UInt64 = 0,
        ssdResidentBytes: UInt64 = 0,
        routedExpertBytes: UInt64 = 0,
        speculation: LocalBundleSpeculationCapability = LocalBundleSpeculationCapability(),
        reasoning: LocalBundleReasoningCapability = LocalBundleReasoningCapability(),
        contextLength: Int? = nil,
        supportsTools: Bool = true,
        toolCallSyntax: String? = nil,
        isMoE: Bool = false,
        supportsExpertOffload: Bool = false,
        moeLayerCount: Int = 0,
        expertsPerLayer: Int = 0,
        expertsTopK: Int = 0,
        expertStagingBytes: UInt64 = 0
    ) {
        self.directory = directory
        self.modelType = modelType
        self.format = format
        self.supportedEngines = supportedEngines
        self.modalities = modalities
        self.totalWeightBytes = totalWeightBytes
        self.gpuResidentWeightBytes = gpuResidentWeightBytes
        self.ssdResidentBytes = ssdResidentBytes
        self.routedExpertBytes = routedExpertBytes
        self.speculation = speculation
        self.reasoning = reasoning
        self.contextLength = contextLength
        self.supportsTools = supportsTools
        self.toolCallSyntax = toolCallSyntax
        self.isMoE = isMoE
        self.supportsExpertOffload = supportsExpertOffload
        self.moeLayerCount = moeLayerCount
        self.expertsPerLayer = expertsPerLayer
        self.expertsTopK = expertsTopK
        self.expertStagingBytes = expertStagingBytes
    }
}

/// Engine seam for zero-GPU-load bundle inspection (headers and metadata only).
public protocol LocalBundleInspector: Sendable {
    var engine: LocalInferenceEngine { get }

    /// Inspects `directory` from config/header metadata without allocating GPU memory.
    func inspect(directory: URL) throws -> LocalBundleInspection

    /// Fast predicate indicating whether `engine` can load the bundle at `directory`.
    func canLoad(directory: URL) -> Bool
}
