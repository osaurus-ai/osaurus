//
//  MediaGenerationTypes.swift
//  osaurus
//
//  Provider-neutral catalog, selection, request, and progress types for local
//  and hosted image/video generation.
//

import Foundation

enum MediaGenerationKind: String, Codable, Sendable, Hashable {
    case image
    case textToVideo = "text_to_video"
    case imageToVideo = "image_to_video"

    init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        switch raw.lowercased().filter(\.isLetter) {
        case "image":
            self = .image
        case "texttovideo":
            self = .textToVideo
        case "imagetovideo":
            self = .imageToVideo
        default:
            throw DecodingError.dataCorruptedError(
                in: try decoder.singleValueContainer(),
                debugDescription: "Unknown media generation operation: \(raw)"
            )
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }

    var isVideo: Bool {
        self == .textToVideo || self == .imageToVideo
    }
}

public enum MediaGenerationBackend: Sendable, Hashable {
    case local
    case remoteProvider(UUID)
    case osaurusCloud
}

extension MediaGenerationBackend: Codable {
    private enum CodingKeys: String, CodingKey {
        case kind
        case providerID = "provider_id"
    }

    private enum Kind: String, Codable {
        case local
        case remoteProvider = "remote_provider"
        case osaurusCloud = "osaurus_cloud"
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        switch try container.decode(Kind.self, forKey: .kind) {
        case .local:
            self = .local
        case .remoteProvider:
            self = .remoteProvider(try container.decode(UUID.self, forKey: .providerID))
        case .osaurusCloud:
            self = .osaurusCloud
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .local:
            try container.encode(Kind.local, forKey: .kind)
        case .remoteProvider(let providerID):
            try container.encode(Kind.remoteProvider, forKey: .kind)
            try container.encode(providerID, forKey: .providerID)
        case .osaurusCloud:
            try container.encode(Kind.osaurusCloud, forKey: .kind)
        }
    }
}

public struct MediaModelTarget: Codable, Sendable, Hashable {
    public var backend: MediaGenerationBackend
    public var modelID: String

    public init(backend: MediaGenerationBackend, modelID: String) {
        self.backend = backend
        self.modelID = modelID.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public var isValid: Bool { !modelID.isEmpty }
}

struct MediaPrice: Codable, Sendable, Hashable {
    var usd: Double
    var diem: Double?
}

struct MediaModelPricing: Codable, Sendable, Hashable {
    var generation: MediaPrice?
    var resolutions: [String: MediaPrice]
    var quality: [String: [String: MediaPrice]]

    init(
        generation: MediaPrice? = nil,
        resolutions: [String: MediaPrice] = [:],
        quality: [String: [String: MediaPrice]] = [:]
    ) {
        self.generation = generation
        self.resolutions = resolutions
        self.quality = quality
    }

    private enum CodingKeys: String, CodingKey {
        case generation, resolutions, quality
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        generation = try? container.decodeIfPresent(MediaPrice.self, forKey: .generation)
        resolutions =
            (try? container.decode([String: MediaPrice].self, forKey: .resolutions))
            ?? [:]
        quality =
            (try? container.decode([String: [String: MediaPrice]].self, forKey: .quality))
            ?? [:]
    }

    var minimumUSD: Double? {
        let values =
            [generation?.usd].compactMap { $0 }
            + resolutions.values.map(\.usd)
            + quality.values.flatMap { $0.values.map(\.usd) }
        return values.min()
    }
}

struct MediaModelConstraints: Codable, Sendable, Hashable {
    var aspectRatios: [String]
    var defaultAspectRatio: String?
    var resolutions: [String]
    var defaultResolution: String?
    var qualities: [String]
    var defaultQuality: String?
    var backgrounds: [String]
    var defaultBackground: String?
    var tasks: [String]
    var thinkingLevels: [String]
    var defaultThinkingLevel: String?
    var durations: [String]
    var defaultSteps: Int?
    var maxSteps: Int?
    var dimensionDivisor: Int?
    var promptCharacterLimit: Int?
    var supportsAudio: Bool
    var audioConfigurable: Bool
    var supportsImageEdit: Bool
    var supportsUpscale: Bool
    var supportsNegativePrompt: Bool
    var maxSourceImages: Int?
    var supportsTurbo: Bool

    init(
        aspectRatios: [String] = [],
        defaultAspectRatio: String? = nil,
        resolutions: [String] = [],
        defaultResolution: String? = nil,
        qualities: [String] = [],
        defaultQuality: String? = nil,
        backgrounds: [String] = [],
        defaultBackground: String? = nil,
        tasks: [String] = [],
        thinkingLevels: [String] = [],
        defaultThinkingLevel: String? = nil,
        durations: [String] = [],
        defaultSteps: Int? = nil,
        maxSteps: Int? = nil,
        dimensionDivisor: Int? = nil,
        promptCharacterLimit: Int? = nil,
        supportsAudio: Bool = false,
        audioConfigurable: Bool = false,
        supportsImageEdit: Bool = false,
        supportsUpscale: Bool = false,
        supportsNegativePrompt: Bool = true,
        maxSourceImages: Int? = nil,
        supportsTurbo: Bool = false
    ) {
        self.aspectRatios = aspectRatios
        self.defaultAspectRatio = defaultAspectRatio
        self.resolutions = resolutions
        self.defaultResolution = defaultResolution
        self.qualities = qualities
        self.defaultQuality = defaultQuality
        self.backgrounds = backgrounds
        self.defaultBackground = defaultBackground
        self.tasks = tasks
        self.thinkingLevels = thinkingLevels
        self.defaultThinkingLevel = defaultThinkingLevel
        self.durations = durations
        self.defaultSteps = defaultSteps
        self.maxSteps = maxSteps
        self.dimensionDivisor = dimensionDivisor
        self.promptCharacterLimit = promptCharacterLimit
        self.supportsAudio = supportsAudio
        self.audioConfigurable = audioConfigurable
        self.supportsImageEdit = supportsImageEdit
        self.supportsUpscale = supportsUpscale
        self.supportsNegativePrompt = supportsNegativePrompt
        self.maxSourceImages = maxSourceImages
        self.supportsTurbo = supportsTurbo
    }

    private enum CodingKeys: String, CodingKey {
        case aspectRatios
        case snakeAspectRatios = "aspect_ratios"
        case defaultAspectRatio
        case snakeDefaultAspectRatio = "default_aspect_ratio"
        case resolutions
        case defaultResolution
        case snakeDefaultResolution = "default_resolution"
        case qualities
        case quality
        case defaultQuality
        case snakeDefaultQuality = "default_quality"
        case backgrounds
        case defaultBackground
        case snakeDefaultBackground = "default_background"
        case tasks
        case thinkingLevels
        case snakeThinkingLevels = "thinking_levels"
        case defaultThinkingLevel
        case snakeDefaultThinkingLevel = "default_thinking_level"
        case durations
        case duration
        case defaultSteps
        case snakeDefaultSteps = "default_steps"
        case maxSteps
        case snakeMaxSteps = "max_steps"
        case steps
        case dimensionDivisor
        case snakeDimensionDivisor = "dimension_divisor"
        case widthHeightDivisor
        case promptCharacterLimit
        case snakePromptCharacterLimit = "prompt_character_limit"
        case supportsAudio
        case snakeSupportsAudio = "supports_audio"
        case audio
        case audioConfigurable
        case snakeAudioConfigurable = "audio_configurable"
        case supportsImageEdit
        case snakeSupportsImageEdit = "supports_image_edit"
        case supportsUpscale
        case snakeSupportsUpscale = "supports_upscale"
        case supportsNegativePrompt
        case snakeSupportsNegativePrompt = "supports_negative_prompt"
        case maxSourceImages
        case snakeMaxSourceImages = "max_source_images"
        case supportsTurbo
        case snakeSupportsTurbo = "supports_turbo"
    }

    private struct StepLimits: Decodable {
        var `default`: Int?
        var max: Int?
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        aspectRatios =
            (try? container.decode([String].self, forKey: .aspectRatios))
            ?? (try? container.decode([String].self, forKey: .snakeAspectRatios))
            ?? []
        defaultAspectRatio =
            (try? container.decodeIfPresent(String.self, forKey: .defaultAspectRatio))
            ?? (try? container.decodeIfPresent(String.self, forKey: .snakeDefaultAspectRatio))
        resolutions = (try? container.decode([String].self, forKey: .resolutions)) ?? []
        defaultResolution =
            (try? container.decodeIfPresent(String.self, forKey: .defaultResolution))
            ?? (try? container.decodeIfPresent(String.self, forKey: .snakeDefaultResolution))
        qualities =
            (try? container.decode([String].self, forKey: .qualities))
            ?? (try? container.decode([String].self, forKey: .quality))
            ?? []
        defaultQuality =
            (try? container.decodeIfPresent(String.self, forKey: .defaultQuality))
            ?? (try? container.decodeIfPresent(String.self, forKey: .snakeDefaultQuality))
        backgrounds = (try? container.decode([String].self, forKey: .backgrounds)) ?? []
        defaultBackground =
            (try? container.decodeIfPresent(String.self, forKey: .defaultBackground))
            ?? (try? container.decodeIfPresent(String.self, forKey: .snakeDefaultBackground))
        tasks = (try? container.decode([String].self, forKey: .tasks)) ?? []
        thinkingLevels =
            (try? container.decode([String].self, forKey: .thinkingLevels))
            ?? (try? container.decode([String].self, forKey: .snakeThinkingLevels))
            ?? []
        defaultThinkingLevel =
            (try? container.decodeIfPresent(String.self, forKey: .defaultThinkingLevel))
            ?? (try? container.decodeIfPresent(String.self, forKey: .snakeDefaultThinkingLevel))
        durations =
            Self.decodeStringValues(container, forKey: .durations)
            + Self.decodeStringValues(container, forKey: .duration)
        let stepLimits = try? container.decode(StepLimits.self, forKey: .steps)
        defaultSteps =
            (try? container.decodeIfPresent(Int.self, forKey: .defaultSteps))
            ?? (try? container.decodeIfPresent(Int.self, forKey: .snakeDefaultSteps))
            ?? stepLimits?.default
        maxSteps =
            (try? container.decodeIfPresent(Int.self, forKey: .maxSteps))
            ?? (try? container.decodeIfPresent(Int.self, forKey: .snakeMaxSteps))
            ?? stepLimits?.max
        dimensionDivisor =
            (try? container.decodeIfPresent(Int.self, forKey: .dimensionDivisor))
            ?? (try? container.decodeIfPresent(Int.self, forKey: .snakeDimensionDivisor))
            ?? (try? container.decodeIfPresent(Int.self, forKey: .widthHeightDivisor))
        promptCharacterLimit =
            (try? container.decodeIfPresent(Int.self, forKey: .promptCharacterLimit))
            ?? (try? container.decodeIfPresent(Int.self, forKey: .snakePromptCharacterLimit))
        supportsAudio =
            (try? container.decodeIfPresent(Bool.self, forKey: .supportsAudio))
            ?? (try? container.decodeIfPresent(Bool.self, forKey: .snakeSupportsAudio))
            ?? (try? container.decodeIfPresent(Bool.self, forKey: .audio))
            ?? false
        audioConfigurable =
            (try? container.decodeIfPresent(Bool.self, forKey: .audioConfigurable))
            ?? (try? container.decodeIfPresent(Bool.self, forKey: .snakeAudioConfigurable))
            ?? supportsAudio
        supportsImageEdit =
            (try? container.decodeIfPresent(Bool.self, forKey: .supportsImageEdit))
            ?? (try? container.decodeIfPresent(Bool.self, forKey: .snakeSupportsImageEdit))
            ?? false
        supportsUpscale =
            (try? container.decodeIfPresent(Bool.self, forKey: .supportsUpscale))
            ?? (try? container.decodeIfPresent(Bool.self, forKey: .snakeSupportsUpscale))
            ?? false
        supportsNegativePrompt =
            (try? container.decodeIfPresent(Bool.self, forKey: .supportsNegativePrompt))
            ?? (try? container.decodeIfPresent(Bool.self, forKey: .snakeSupportsNegativePrompt))
            ?? true
        maxSourceImages =
            (try? container.decodeIfPresent(Int.self, forKey: .maxSourceImages))
            ?? (try? container.decodeIfPresent(Int.self, forKey: .snakeMaxSourceImages))
        supportsTurbo =
            (try? container.decodeIfPresent(Bool.self, forKey: .supportsTurbo))
            ?? (try? container.decodeIfPresent(Bool.self, forKey: .snakeSupportsTurbo))
            ?? false
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(aspectRatios, forKey: .aspectRatios)
        try container.encodeIfPresent(defaultAspectRatio, forKey: .defaultAspectRatio)
        try container.encode(resolutions, forKey: .resolutions)
        try container.encodeIfPresent(defaultResolution, forKey: .defaultResolution)
        try container.encode(qualities, forKey: .qualities)
        try container.encodeIfPresent(defaultQuality, forKey: .defaultQuality)
        if !backgrounds.isEmpty { try container.encode(backgrounds, forKey: .backgrounds) }
        try container.encodeIfPresent(defaultBackground, forKey: .defaultBackground)
        if !tasks.isEmpty { try container.encode(tasks, forKey: .tasks) }
        if !thinkingLevels.isEmpty { try container.encode(thinkingLevels, forKey: .thinkingLevels) }
        try container.encodeIfPresent(defaultThinkingLevel, forKey: .defaultThinkingLevel)
        try container.encode(durations, forKey: .durations)
        try container.encodeIfPresent(defaultSteps, forKey: .defaultSteps)
        try container.encodeIfPresent(maxSteps, forKey: .maxSteps)
        try container.encodeIfPresent(dimensionDivisor, forKey: .dimensionDivisor)
        try container.encodeIfPresent(promptCharacterLimit, forKey: .promptCharacterLimit)
        try container.encode(supportsAudio, forKey: .supportsAudio)
        try container.encode(audioConfigurable, forKey: .audioConfigurable)
        if supportsImageEdit { try container.encode(supportsImageEdit, forKey: .supportsImageEdit) }
        if supportsUpscale { try container.encode(supportsUpscale, forKey: .supportsUpscale) }
        if !supportsNegativePrompt {
            try container.encode(supportsNegativePrompt, forKey: .supportsNegativePrompt)
        }
        try container.encodeIfPresent(maxSourceImages, forKey: .maxSourceImages)
        if supportsTurbo { try container.encode(supportsTurbo, forKey: .supportsTurbo) }
    }

    private static func decodeStringValues(
        _ container: KeyedDecodingContainer<CodingKeys>,
        forKey key: CodingKeys
    ) -> [String] {
        if let strings = try? container.decode([String].self, forKey: key) {
            return strings
        }
        if let integers = try? container.decode([Int].self, forKey: key) {
            return integers.map(String.init)
        }
        if let string = try? container.decode(String.self, forKey: key) {
            return [string]
        }
        if let integer = try? container.decode(Int.self, forKey: key) {
            return [String(integer)]
        }
        return []
    }
}

struct MediaModelInfo: Codable, Identifiable, Sendable, Hashable {
    var target: MediaModelTarget
    var displayName: String
    var providerName: String
    var kind: MediaGenerationKind
    var constraints: MediaModelConstraints
    var pricing: MediaModelPricing?
    var privacy: String?
    var offline: Bool
    var deprecatedAt: Date?

    var id: String {
        switch target.backend {
        case .local:
            return "local:\(target.modelID)"
        case .remoteProvider(let providerID):
            return "provider:\(providerID.uuidString):\(target.modelID)"
        case .osaurusCloud:
            return "cloud:\(target.modelID)"
        }
    }

    var isAvailable: Bool {
        !offline && (deprecatedAt.map { $0 > Date() } ?? true)
    }
}

struct MediaSourceImage: Sendable, Equatable {
    var data: Data
    var mimeType: String
}

struct MediaImageGenerationRequest: Sendable, Equatable {
    var target: MediaModelTarget
    var prompt: String
    var negativePrompt: String?
    var width: Int?
    var height: Int?
    var aspectRatio: String?
    var resolution: String?
    var quality: String?
    var background: String? = nil
    var task: String? = nil
    var thinkingLevel: String? = nil
    var sourceImages: [MediaSourceImage] = []
    var steps: Int?
    var guidance: Double?
    var seed: Int?
    var count: Int
    var format: ImageOutputFormat
    var sampler: String? = nil
    var scheduler: String? = nil
    var shift: Float? = nil
    var seeds: [UInt64]? = nil
    var batchSize: Int = 1
    var previewInterval: Int? = nil
    var previewMaxPixel: Int = 256
    var adapters: [ImageAdapterParameters] = []
    var turbo: Bool? = nil
    var strength: Double? = nil
    var promptOptimizer: Bool? = nil
    var aigcWatermark: Bool? = nil
    var creativity: String? = nil
    var intensity: Int? = nil
    var complexity: Int? = nil
    var movement: Int? = nil
    var styleReferences: [String] = []
}

struct MediaVideoGenerationRequest: Sendable, Equatable {
    var target: MediaModelTarget
    var prompt: String
    var negativePrompt: String?
    var sourceImage: Data?
    var sourceImageMIMEType: String?
    var lastFrameImage: Data? = nil
    var lastFrameImageMIMEType: String? = nil
    var referenceImages: [MediaSourceImage] = []
    var referenceVideoURLs: [String] = []
    var referenceAudioURLs: [String] = []
    var duration: String
    var aspectRatio: String?
    var resolution: String?
    var audio: Bool?
    var turbo: Bool? = nil
    var promptOptimizer: Bool? = nil
    var aigcWatermark: Bool? = nil
    var width: Int? = nil
    var height: Int? = nil
    var frameCount: Int? = nil
    var fps: Int? = nil
    var steps: Int? = nil
    var guidance: Float? = nil
    var seed: UInt64? = nil
}

struct MediaVideoQuote: Codable, Sendable, Equatable {
    var usd: Double
}

struct VideoEffectiveParameters: Codable, Sendable, Equatable {
    var width: Int
    var height: Int
    var frameCount: Int
    var fps: Int
    var steps: Int
    var guidance: Float
    var seed: UInt64
    var sampler: String?
    var scheduler: String?
    var shift: Float?
}

struct GeneratedMedia: Sendable, Equatable {
    var url: URL
    var mimeType: String
    var modelID: String
    var kind: MediaGenerationKind
    var settledCostUSD: Double? = nil
    var effectiveVideo: VideoEffectiveParameters? = nil
}

/// Price-affecting video fields bound to an HTTP quote receipt. Prompts and
/// source bytes are deliberately excluded because providers do not price from
/// their contents; only the operation (source present or absent) is relevant.
struct MediaVideoQuoteKey: Sendable, Equatable {
    var target: MediaModelTarget
    var isImageToVideo: Bool
    var duration: String
    var aspectRatio: String?
    var resolution: String?
    var audio: Bool?

    init(request: MediaVideoGenerationRequest) {
        target = request.target
        isImageToVideo = request.sourceImage != nil
        duration = request.duration
        aspectRatio = request.aspectRatio
        resolution = request.resolution
        audio = request.audio
    }
}

enum MediaGenerationEvent: Sendable, Equatable {
    case queued(jobID: String?)
    case running(progress: Double?, etaSeconds: Double?)
    case completed(GeneratedMedia)
    case failed(String)
    case cancelled
}

enum MediaGenerationError: LocalizedError, Sendable, Equatable {
    case invalidTarget
    case providerUnavailable
    case modelUnavailable(String)
    case invalidRequest(String)
    case authenticationRequired
    case insufficientFunds
    case contentPolicy(String)
    case regionRestricted
    case queuedJobContinues(String)
    case unsupported(String)
    case invalidResponse
    case transport(String)
    case server(status: Int, message: String)

    var errorDescription: String? {
        switch self {
        case .invalidTarget: return "The selected media model is invalid."
        case .providerUnavailable: return "The selected media provider is unavailable."
        case .modelUnavailable(let model): return "Media model unavailable: \(model)"
        case .invalidRequest(let message): return message
        case .authenticationRequired: return "The media provider API key is missing or invalid."
        case .insufficientFunds: return "The media provider has insufficient balance."
        case .contentPolicy(let message): return message
        case .regionRestricted: return "This media model is unavailable in your region."
        case .queuedJobContinues(let jobID):
            return "The paid video job \(jobID) is still running and will be recovered automatically."
        case .unsupported(let message): return message
        case .invalidResponse: return "The media provider returned an invalid response."
        case .transport(let message): return message
        case .server(_, let message): return message
        }
    }
}
