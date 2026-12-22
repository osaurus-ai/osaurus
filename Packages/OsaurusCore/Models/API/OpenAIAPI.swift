//
//  OpenAIAPI.swift
//  osaurus
//
//  Created by Terence on 8/17/25.
//

import Foundation

// MARK: - OpenAI API Compatible Structures

/// OpenAI-compatible model object
struct OpenAIModel: Codable, Sendable {
    let id: String
    var object: String = "model"
    var created: Int = 0
    var owned_by: String = "osaurus"
    var permission: [ModelPermission]? = nil
    var root: String? = nil
    var parent: String? = nil
    var name: String? = nil
    var model: String? = nil
    var modified_at: String? = nil
    var size: Int? = nil
    var digest: String? = nil
    var details: ModelDetails? = nil

    /// Initialize from a model name (for local models)
    init(modelName: String) {
        self.id = modelName
        self.object = "model"
        self.created = Int(Date().timeIntervalSince1970)
        self.owned_by = "osaurus"
        self.root = modelName
    }

    /// Full initializer
    init(
        id: String,
        object: String = "model",
        created: Int = 0,
        owned_by: String = "osaurus",
        permission: [ModelPermission]? = nil,
        root: String? = nil,
        parent: String? = nil,
        name: String? = nil,
        model: String? = nil,
        modified_at: String? = nil,
        size: Int? = nil,
        digest: String? = nil,
        details: ModelDetails? = nil
    ) {
        self.id = id
        self.object = object
        self.created = created
        self.owned_by = owned_by
        self.permission = permission
        self.root = root
        self.parent = parent
        self.name = name
        self.model = model
        self.modified_at = modified_at
        self.size = size
        self.digest = digest
        self.details = details
    }

    // Explicit Codable implementation to avoid ambiguity
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        object = try container.decodeIfPresent(String.self, forKey: .object) ?? "model"
        created = try container.decodeIfPresent(Int.self, forKey: .created) ?? 0
        owned_by = try container.decodeIfPresent(String.self, forKey: .owned_by) ?? "unknown"
        permission = try container.decodeIfPresent([ModelPermission].self, forKey: .permission)
        root = try container.decodeIfPresent(String.self, forKey: .root)
        parent = try container.decodeIfPresent(String.self, forKey: .parent)
        name = try container.decodeIfPresent(String.self, forKey: .name)
        model = try container.decodeIfPresent(String.self, forKey: .model)
        modified_at = try container.decodeIfPresent(String.self, forKey: .modified_at)
        // Some OpenAI-compatible servers expose provider-local metadata in
        // `size` as a fractional value. That field is informational for
        // Osaurus model discovery, so preserve the model row instead of
        // rejecting the whole `/models` response.
        size = try? container.decodeIfPresent(Int.self, forKey: .size)
        digest = try container.decodeIfPresent(String.self, forKey: .digest)
        details = try container.decodeIfPresent(ModelDetails.self, forKey: .details)
    }

    private enum CodingKeys: String, CodingKey {
        case id, object, created, owned_by, permission, root, parent
        case name, model, modified_at, size, digest, details
    }
}

/// Model permission object (OpenAI format)
struct ModelPermission: Codable, Sendable {
    var id: String?
    var object: String?
    var created: Int?
    var allow_create_engine: Bool?
    var allow_sampling: Bool?
    var allow_logprobs: Bool?
    var allow_search_indices: Bool?
    var allow_view: Bool?
    var allow_fine_tuning: Bool?
    var organization: String?
    var group: String?
    var is_blocking: Bool?
}

struct ModelDetails: Codable, Sendable {
    let parent_model: String?
    let format: String?
    let family: String?
    let families: [String]?
    let parameter_size: String?
    let quantization_level: String?
}

extension ModelDetails {
    /// Ollama-compatible details for local MLX models.
    ///
    /// Prefer resolved bundle metadata when the model id maps to a downloaded
    /// directory. Fall back to strict family-name helpers for local aliases
    /// such as `_dsv4_band_pe2`, because `/api/tags` is often used by clients
    /// before the user loads the model and those aliases still need honest
    /// family metadata instead of `unknown`.
    static func localMLXModelDetails(for modelId: String) -> ModelDetails {
        let modelInfo = ModelInfo.load(modelId: modelId)
        let family = localMLXFamily(for: modelId, architecture: modelInfo?.model.architecture)

        return ModelDetails(
            parent_model: "",
            format: "safetensors",
            family: family,
            families: [family],
            parameter_size: modelInfo?.model.parameters ?? ModelMetadataParser.parameterCount(from: modelId) ?? "",
            quantization_level: modelInfo?.model.quantization ?? ModelMetadataParser.quantizationOllama(from: modelId)
                ?? ""
        )
    }

    private static func localMLXFamily(for modelId: String, architecture: String?) -> String {
        if let architecture,
            !architecture.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
            architecture.lowercased() != "unknown"
        {
            return architecture
        }

        if ModelFamilyNames.isDSV4Family(modelId) { return "deepseek_v4" }
        if ModelFamilyNames.isQwenFamily(modelId) { return "qwen" }
        if ModelFamilyNames.isGemmaFamily(modelId) { return "gemma" }
        if ModelFamilyNames.isMiniMaxFamily(modelId) { return "minimax" }
        if ModelFamilyNames.isLingFamily(modelId) { return "ling" }
        if ModelFamilyNames.isZayaVLFamily(modelId) { return "zaya_vl" }
        if ModelFamilyNames.isZayaFamily(modelId) { return "zaya" }
        if ModelFamilyNames.isNemotronOmniFamily(modelId) { return "nemotron_omni" }

        return "unknown"
    }
}

/// Response for /models endpoint
struct ModelsResponse: Codable, Sendable {
    var object: String = "list"
    let data: [OpenAIModel]

    private enum CodingKeys: String, CodingKey {
        case object, data
    }

    /// Memberwise initializer
    init(object: String = "list", data: [OpenAIModel]) {
        self.object = object
        self.data = data
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        // Make object optional for providers like OpenRouter that don't include it
        self.object = try container.decodeIfPresent(String.self, forKey: .object) ?? "list"
        self.data = try container.decode([OpenAIModel].self, forKey: .data)
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(object, forKey: .object)
        try container.encode(data, forKey: .data)
    }
}

struct LocalAudioSamples: Sendable, Equatable {
    let samples: [Float]
    let sampleRate: Int
    let preencodedAttachmentId: UUID?

    init(
        samples: [Float],
        sampleRate: Int,
        preencodedAttachmentId: UUID? = nil
    ) {
        self.samples = samples
        self.sampleRate = sampleRate
        self.preencodedAttachmentId = preencodedAttachmentId
    }
}

// MARK: - Multimodal Content Parts

/// OpenAI-compatible content part for multimodal messages.
///
/// Supports four shapes:
///   - `text` / `input_text` — plain text
///   - `image_url` — `{url, detail?}`. URL may be `data:image/...;base64,...` or `https://...`
///   - `input_audio` — `{data: <base64>, format: "wav"|"mp3"|"flac"|...}`. Mirrors the
///     OpenAI Realtime / GPT-4o audio shape; valid WAV bytes decode directly to
///     `UserInput.Audio.samples(...)` for local MLX, while other containers fall
///     back to a temp file handed to vmlx as `UserInput.Audio.url(...)` so
///     `nemotronOmniLoadAudioFile` can use AVAudioConverter.
///   - `video_url` — `{url}`. Mirrors the convention adopted by LM Studio / Ollama
///     for video inputs since OpenAI hasn't published a canonical chat-completions
///     video shape. URL may be `data:video/...;base64,...` or `https://...`.
enum MessageContentPart: Codable, Sendable {
    case text(String)
    case imageUrl(url: String, detail: String?)
    case audioInput(data: String, format: String)
    case videoUrl(url: String)

    private enum CodingKeys: String, CodingKey {
        case type
        case text
        case input_text
        case image_url
        case input_audio
        case video_url
    }

    private struct ImageUrlContent: Codable {
        let url: String
        let detail: String?
    }

    private struct InputAudioContent: Codable {
        let data: String
        let format: String
    }

    private struct VideoUrlContent: Codable {
        let url: String
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let type = try container.decode(String.self, forKey: .type)

        switch type {
        case "text":
            if let text = try? container.decode(String.self, forKey: .text) {
                self = .text(text)
            } else if let inputText = try? container.decode(String.self, forKey: .input_text) {
                self = .text(inputText)
            } else {
                self = .text("")
            }
        case "image_url":
            let imageUrl = try container.decode(ImageUrlContent.self, forKey: .image_url)
            self = .imageUrl(url: imageUrl.url, detail: imageUrl.detail)
        case "input_audio":
            let audio = try container.decode(InputAudioContent.self, forKey: .input_audio)
            self = .audioInput(data: audio.data, format: audio.format)
        case "video_url":
            let video = try container.decode(VideoUrlContent.self, forKey: .video_url)
            self = .videoUrl(url: video.url)
        default:
            // Fallback to text for unknown types
            if let text = try? container.decode(String.self, forKey: .text) {
                self = .text(text)
            } else {
                self = .text("")
            }
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .text(let text):
            try container.encode("text", forKey: .type)
            try container.encode(text, forKey: .text)
        case .imageUrl(let url, let detail):
            try container.encode("image_url", forKey: .type)
            try container.encode(ImageUrlContent(url: url, detail: detail), forKey: .image_url)
        case .audioInput(let data, let format):
            try container.encode("input_audio", forKey: .type)
            try container.encode(InputAudioContent(data: data, format: format), forKey: .input_audio)
        case .videoUrl(let url):
            try container.encode("video_url", forKey: .type)
            try container.encode(VideoUrlContent(url: url), forKey: .video_url)
        }
    }
}

/// Chat message in OpenAI format
struct ChatMessage: Codable, Sendable {
    let role: String
    let content: String?
    /// Multimodal content parts (images, text) - populated when content is an array
    let contentParts: [MessageContentPart]?
    /// In-process live voice samples aligned to audio input parts. This is
    /// deliberately not Codable: OpenAI-compatible JSON keeps the portable
    /// `input_audio` payload, while local MLX requests can bypass the
    /// WAV/base64/temp-file round trip.
    let localAudioSamples: [LocalAudioSamples?]
    /// Present when assistant requests tool invocations
    let tool_calls: [ToolCall]?
    /// Required for role=="tool" messages to associate with a prior tool call
    let tool_call_id: String?
    /// Optional participant or tool name (`role == "tool"` / OpenAI `name`).
    var name: String? = nil
    /// Reasoning/thinking text from thinking-capable OpenAI-compat providers
    /// (DeepSeek thinking mode, Qwen, vLLM, …). Echoed back on follow-ups
    /// for providers that require it (issue #959); `RemoteProviderService`
    /// strips it on the wire for everyone else.
    let reasoning_content: String?
    /// Opaque OpenAI Responses reasoning-item identifier (`rs_…`) captured from
    /// the prior turn. In-memory only — NOT part of the OpenAI chat-completions
    /// JSON. `toOpenResponsesRequest` re-emits it as a `reasoning` input item.
    let reasoning_item_id: String?
    /// Server-encrypted reasoning blob paired with `reasoning_item_id`. In-memory
    /// only; re-sent verbatim on the Responses path for chain continuity.
    let reasoning_encrypted: String?
    /// Provider-native Responses output Items captured from
    /// `response.output_item.done`. Kept off the Chat Completions JSON wire and
    /// replayed verbatim on later Responses turns so item ids, assistant phase,
    /// encrypted reasoning, and future typed fields survive.
    var responses_output_items: [JSONValue]? = nil
    /// In-process provider-tagged signed/opaque thinking blocks. Never encoded
    /// on the OpenAI Chat Completions wire or replayed as Responses Items.
    var anthropic_thinking_blocks: [JSONValue]? = nil

    /// Extract image URLs from content parts (supports both data URLs and http URLs)
    var imageUrls: [String] {
        guard let parts = contentParts else { return [] }
        return parts.compactMap { part in
            if case .imageUrl(let url, _) = part {
                return url
            }
            return nil
        }
    }

    /// Extract base64 image data from data URLs in content parts
    var imageDataFromParts: [Data] {
        imageUrls.compactMap { url in
            // Parse data URL: data:image/png;base64,<base64data>
            guard url.hasPrefix("data:image/") else { return nil }
            guard let commaIndex = url.firstIndex(of: ",") else { return nil }
            let base64String = String(url[url.index(after: commaIndex)...])
            return Data(base64Encoded: base64String)
        }
    }

    /// Extract `(base64, format)` pairs from `input_audio` content parts.
    /// `format` is whatever the client sent (e.g. `"wav"`, `"mp3"`); valid
    /// WAV data can bypass temp-file materialization, and fallback containers
    /// pass the format through to the temp-file extension for AVAudioConverter.
    var audioInputs: [(data: String, format: String)] {
        audioInputsWithLocalSamples.map { (data: $0.data, format: $0.format) }
    }

    var audioInputsWithLocalSamples: [(data: String, format: String, localSamples: LocalAudioSamples?)] {
        guard let parts = contentParts else { return [] }
        var audioIndex = 0
        return parts.compactMap { part in
            if case .audioInput(let data, let format) = part {
                let local = audioIndex < localAudioSamples.count ? localAudioSamples[audioIndex] : nil
                audioIndex += 1
                return (data, format, local)
            }
            return nil
        }
    }

    /// Extract video URLs (data: or http(s):) from `video_url` content parts.
    var videoUrls: [String] {
        guard let parts = contentParts else { return [] }
        return parts.compactMap { part in
            if case .videoUrl(let url) = part {
                return url
            }
            return nil
        }
    }
}

// Allow decoding OpenAI-style array-of-parts content while preserving string encoding
extension ChatMessage {
    private enum CodingKeys: String, CodingKey {
        case role
        case content
        case tool_calls
        case tool_call_id
        case name
        case reasoning_content
    }

    private enum AltReasoningCodingKeys: String, CodingKey {
        case reasoning
        case thinking
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.role = try container.decode(String.self, forKey: .role)
        self.tool_calls = try? container.decode([ToolCall].self, forKey: .tool_calls)
        self.tool_call_id = try? container.decode(String.self, forKey: .tool_call_id)
        self.name = try? container.decode(String.self, forKey: .name)
        let primaryReasoning = try? container.decode(String.self, forKey: .reasoning_content)
        if let primaryReasoning, !primaryReasoning.isEmpty {
            self.reasoning_content = primaryReasoning
        } else if let altContainer = try? decoder.container(keyedBy: AltReasoningCodingKeys.self) {
            let altReasoning = try? altContainer.decode(String.self, forKey: .reasoning)
            let altThinking = try? altContainer.decode(String.self, forKey: .thinking)
            self.reasoning_content =
                ((altReasoning?.isEmpty == false) ? altReasoning : nil)
                ?? ((altThinking?.isEmpty == false) ? altThinking : nil)
                ?? primaryReasoning
        } else {
            self.reasoning_content = primaryReasoning
        }
        // Responses-only carriers; never present in OpenAI chat-completions JSON.
        self.reasoning_item_id = nil
        self.reasoning_encrypted = nil
        self.localAudioSamples = []

        if let stringContent = try? container.decode(String.self, forKey: .content) {
            self.content = stringContent
            self.contentParts = nil
        } else if let parts = try? container.decode([MessageContentPart].self, forKey: .content) {
            // Store the parts for multimodal access
            self.contentParts = parts
            // Also extract text for backward compatibility
            let texts = parts.compactMap { part -> String? in
                if case .text(let text) = part { return text }
                return nil
            }
            // OpenAI-style array-of-parts text should be concatenated verbatim. Newlines should be
            // represented explicitly in the text segments themselves, not inserted by the decoder.
            self.content = texts.isEmpty ? nil : texts.joined()
        } else {
            self.content = nil
            self.contentParts = nil
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(role, forKey: .role)
        // If we have content parts with any non-text media, encode as array;
        // otherwise as string. Round-trip preserves audio/video/image parts
        // so a request that came in with `input_audio` or `video_url` is
        // re-serialized in the same shape.
        if let parts = contentParts,
            parts.contains(where: {
                switch $0 {
                case .imageUrl, .audioInput, .videoUrl: return true
                case .text: return false
                }
            })
        {
            try container.encode(parts, forKey: .content)
        } else if let content = content {
            // Only encode content if it's not nil (OpenAI rejects null content)
            try container.encode(content, forKey: .content)
        }
        // Note: content is intentionally omitted when nil (e.g., assistant messages with tool_calls)
        try container.encodeIfPresent(tool_calls, forKey: .tool_calls)
        try container.encodeIfPresent(tool_call_id, forKey: .tool_call_id)
        try container.encodeIfPresent(name, forKey: .name)
        // Stripped at the transport layer for providers that don't need it.
        try container.encodeIfPresent(reasoning_content, forKey: .reasoning_content)
    }
}

extension ChatMessage {
    init(role: String, content: String) {
        self.role = role
        self.content = content
        self.contentParts = nil
        self.localAudioSamples = []
        self.tool_calls = nil
        self.tool_call_id = nil
        self.reasoning_content = nil
        self.reasoning_item_id = nil
        self.reasoning_encrypted = nil
    }

    /// Initialize with optional tool calls, tool call id, and reasoning content.
    /// `reasoning_content` is echoed back to thinking-capable providers
    /// (e.g. DeepSeek) on multi-turn follow-ups. `reasoning_item_id` /
    /// `reasoning_encrypted` carry the OpenAI Responses reasoning item for
    /// round-trip continuity (re-emitted by `toOpenResponsesRequest`).
    init(
        role: String,
        content: String?,
        tool_calls: [ToolCall]?,
        tool_call_id: String?,
        reasoning_content: String? = nil,
        reasoning_item_id: String? = nil,
        reasoning_encrypted: String? = nil,
        responses_output_items: [JSONValue]? = nil,
        anthropic_thinking_blocks: [JSONValue]? = nil
    ) {
        self.role = role
        self.content = content
        self.contentParts = nil
        self.localAudioSamples = []
        self.tool_calls = tool_calls
        self.tool_call_id = tool_call_id
        self.reasoning_content = reasoning_content
        self.reasoning_item_id = reasoning_item_id
        self.reasoning_encrypted = reasoning_encrypted
        self.responses_output_items = responses_output_items
        self.anthropic_thinking_blocks = anthropic_thinking_blocks
    }

    /// Initialize from a route adapter that already normalized OpenAI-style
    /// multimodal content parts. Keeps media available to `imageUrls`,
    /// `videoUrls`, and `audioInputs` instead of flattening the message to text.
    init(role: String, content: String?, contentParts: [MessageContentPart]?) {
        self.role = role
        self.content = content
        self.contentParts = contentParts
        self.localAudioSamples = []
        self.tool_calls = nil
        self.tool_call_id = nil
        self.reasoning_content = nil
        self.reasoning_item_id = nil
        self.reasoning_encrypted = nil
    }

    /// Initialize with multimodal content (text and images)
    init(role: String, text: String, imageData: [Data]) {
        self.role = role
        var parts: [MessageContentPart] = []

        // Add text part
        if !text.isEmpty {
            parts.append(.text(text))
        }

        // Add image parts as base64 data URLs
        for data in imageData {
            let base64 = data.base64EncodedString()
            let dataUrl = "data:image/png;base64,\(base64)"
            parts.append(.imageUrl(url: dataUrl, detail: nil))
        }

        self.contentParts = parts.isEmpty ? nil : parts
        self.content = text.isEmpty ? nil : text
        self.localAudioSamples = []
        self.tool_calls = nil
        self.tool_call_id = nil
        self.reasoning_content = nil
        self.reasoning_item_id = nil
        self.reasoning_encrypted = nil
    }

    /// Multimodal init covering image + audio + video. Used by the
    /// chat composer when the loaded model's capabilities advertise the
    /// modality. Audio bytes encode as `input_audio` with explicit
    /// format hint; video bytes encode as `video_url` with
    /// `data:video/<container>` URL. All three flow into the
    /// OpenAI-compatible JSON shape that `makeMLXChatMessages` lowers through
    /// `extractAudioSources` / `extractVideoSources`.
    init(
        role: String,
        text: String,
        imageData: [Data],
        audios: [(data: Data, format: String)],
        localAudioSamples: [LocalAudioSamples?] = [],
        videos: [(data: Data, mimeSubtype: String)]
    ) {
        self.role = role
        var parts: [MessageContentPart] = []

        if !text.isEmpty {
            parts.append(.text(text))
        }

        for data in imageData {
            let base64 = data.base64EncodedString()
            parts.append(.imageUrl(url: "data:image/png;base64,\(base64)", detail: nil))
        }

        for (data, format) in audios {
            // OpenAI audio shape: bare base64 string + format hint.
            // The format string round-trips to vmlx's
            // `materializeMediaDataUrl` audio canonicalization (mp4 → m4a
            // for audio mime, NOT for video — audit fix locked in
            // `MaterializeMediaDataUrlMCDCTests`).
            parts.append(.audioInput(data: data.base64EncodedString(), format: format))
        }

        for (data, mimeSubtype) in videos {
            // Video data URL with the container subtype (`mp4` / `mov` /
            // `webm` / `quicktime`) so the materializer keeps the right
            // file extension (NOT downgraded to .m4a — see audit fix).
            let base64 = data.base64EncodedString()
            parts.append(
                .videoUrl(url: "data:video/\(mimeSubtype);base64,\(base64)")
            )
        }

        self.contentParts = parts.isEmpty ? nil : parts
        self.content = text.isEmpty ? nil : text
        self.localAudioSamples = localAudioSamples
        self.tool_calls = nil
        self.tool_call_id = nil
        self.reasoning_content = nil
        self.reasoning_item_id = nil
        self.reasoning_encrypted = nil
    }
}

/// Chat completion request
/// OpenAI-legacy `/v1/completions` request. Unlike chat, `prompt` is a raw
/// string fed to the model verbatim (no chat template) — what FIM autocomplete
/// tools (Continue, etc.) rely on for `<|fim_*|>` prompts.
struct CompletionRequest: Decodable, Sendable {
    let model: String
    /// Raw prompt sent to the generation path. For OpenAI insertion/FIM
    /// clients that send `prefix` instead of `prompt`, this falls back to the
    /// prefix because the local raw completion contract accepts one string.
    let prompt: String
    /// OpenAI-compatible FIM/insertion request fields. `suffix` and `middle`
    /// are decoded so callers get a precise compatibility error instead of the
    /// field being silently ignored by the raw left-to-right completion path.
    let prefix: String?
    let suffix: String?
    let middle: String?
    let maxTokens: Int?
    let temperature: Float?
    let topP: Float?
    let topK: Int?
    let minP: Float?
    let repetitionPenalty: Float?
    let frequencyPenalty: Float?
    let presencePenalty: Float?
    let seed: Int?
    let logprobs: Int?
    let stop: [String]
    let stream: Bool?
    let streamOptions: StreamOptions?
    let contextLengthCap: Int?
    let cacheSalt: String?
    let promptCacheKey: String?
    let skipPrefixCache: Bool

    private enum CodingKeys: String, CodingKey {
        case model, prompt, prefix, suffix, middle, temperature, stop, stream, seed, logprobs
        case maxTokens = "max_tokens"
        case topP = "top_p"
        case topK = "top_k"
        case minP = "min_p"
        case repetitionPenalty = "repetition_penalty"
        case frequencyPenalty = "frequency_penalty"
        case presencePenalty = "presence_penalty"
        case streamOptions = "stream_options"
        case contextLengthCap = "context_length_cap"
        case cacheSalt = "cache_salt"
        case promptCacheKey = "prompt_cache_key"
        case skipPrefixCache = "skip_prefix_cache"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        model = (try? c.decode(String.self, forKey: .model)) ?? ""
        let decodedPrefix = Self.decodeStringOrFirstArray(from: c, forKey: .prefix)
        prefix = decodedPrefix
        suffix = Self.decodeStringOrFirstArray(from: c, forKey: .suffix)
        middle = Self.decodeStringOrFirstArray(from: c, forKey: .middle)
        // `prompt` may be a string or an array of strings. FIM clients send a
        // single string; for an array we take the first entry. Some OpenAI-
        // compatible insertion clients use `prefix` instead of `prompt`; treat
        // that as the raw prompt only when `prompt` is absent.
        prompt = Self.decodeStringOrFirstArray(from: c, forKey: .prompt) ?? decodedPrefix ?? ""
        maxTokens = try? c.decodeIfPresent(Int.self, forKey: .maxTokens)
        temperature = try? c.decodeIfPresent(Float.self, forKey: .temperature)
        topP = try? c.decodeIfPresent(Float.self, forKey: .topP)
        topK = try? c.decodeIfPresent(Int.self, forKey: .topK)
        minP = try? c.decodeIfPresent(Float.self, forKey: .minP)
        repetitionPenalty = try? c.decodeIfPresent(Float.self, forKey: .repetitionPenalty)
        frequencyPenalty = try? c.decodeIfPresent(Float.self, forKey: .frequencyPenalty)
        presencePenalty = try? c.decodeIfPresent(Float.self, forKey: .presencePenalty)
        seed = try? c.decodeIfPresent(Int.self, forKey: .seed)
        logprobs = try? c.decodeIfPresent(Int.self, forKey: .logprobs)
        // `stop` may be a string or an array of strings.
        if let s = try? c.decode(String.self, forKey: .stop) {
            stop = [s]
        } else if let arr = try? c.decode([String].self, forKey: .stop) {
            stop = arr
        } else {
            stop = []
        }
        stream = try? c.decodeIfPresent(Bool.self, forKey: .stream)
        streamOptions = try c.decodeIfPresent(StreamOptions.self, forKey: .streamOptions)
        contextLengthCap = try? c.decodeIfPresent(Int.self, forKey: .contextLengthCap)
        cacheSalt = try? c.decodeIfPresent(String.self, forKey: .cacheSalt)
        promptCacheKey = try? c.decodeIfPresent(String.self, forKey: .promptCacheKey)
        skipPrefixCache = (try? c.decodeIfPresent(Bool.self, forKey: .skipPrefixCache)) ?? false
    }

    private static func decodeStringOrFirstArray(
        from container: KeyedDecodingContainer<CodingKeys>,
        forKey key: CodingKeys
    ) -> String? {
        if let s = try? container.decode(String.self, forKey: key) {
            return s
        }
        if let arr = try? container.decode([String].self, forKey: key) {
            return arr.first
        }
        return nil
    }

    /// FIM completions are short; default generously when the client omits
    /// `max_tokens` (OpenAI's legacy default of 16 is too small for most
    /// autocomplete use).
    var resolvedMaxTokens: Int { maxTokens ?? 256 }

    /// The current local raw-completion generation contract accepts one prompt
    /// string. A prompt that already contains model-native FIM tokens is routed
    /// verbatim; separate `suffix` / `middle` fields cannot be honored without
    /// a runtime-level suffix channel, so reject them explicitly instead of
    /// ignoring suffix context and generating a misleading left-to-right
    /// continuation.
    var unsupportedFIMReason: String? {
        var unsupportedFields: [String] = []
        if let suffix, !suffix.isEmpty {
            unsupportedFields.append("suffix")
        }
        if let middle, !middle.isEmpty {
            unsupportedFields.append("middle")
        }
        guard !unsupportedFields.isEmpty else { return nil }
        let fields = unsupportedFields.map { "'\($0)'" }.joined(separator: ", ")
        return "FIM fields \(fields) are not supported by the local /v1/completions runtime. "
            + "Send a single raw prompt containing the model's native FIM tokens, or omit "
            + "separate suffix/middle fields."
    }
}

struct ChatCompletionRequest: Codable, Sendable {
    let model: String
    var messages: [ChatMessage]
    var temperature: Float?
    let max_tokens: Int?
    /// OpenAI newer alias for max_tokens; accepted on inbound requests alongside max_tokens.
    var max_completion_tokens: Int? = nil
    let stream: Bool?
    var top_p: Float?
    var top_k: Int? = nil
    /// Extension sampling knob (mlx/llama.cpp ecosystems): minimum
    /// probability cutoff relative to the top token. Mapped to
    /// `GenerationParameters.minPOverride`.
    var min_p: Float? = nil
    /// Explicit multiplicative repetition penalty; absent preserves the model default.
    var repetition_penalty: Float? = nil
    var frequency_penalty: Float?
    var presence_penalty: Float?
    var stop: [String]?
    let n: Int?
    /// OpenAI tools/function-calling definitions
    let tools: [Tool]?
    /// OpenAI tool_choice ("none" | "auto" | {"type":"function","function":{"name":...}})
    let tool_choice: ToolChoiceOption?
    /// Optional session identifier for chat/history grouping. Not a KV cache key —
    /// vmlx-swift's `CacheCoordinator` is content-addressed and discovers
    /// reusable prefixes autonomously.
    var session_id: String? = nil
    /// Osaurus Connect: continue one of the Mac's own chat sessions — its
    /// turns become the model context and the new turns are appended back
    /// (docs/MOBILE_PROTOCOL.md §14.5). Owner callers only.
    var osaurus_session_id: String? = nil
    /// Osaurus Connect: `osaurus_session_id` names a chat the phone starts
    /// with this run; the Mac creates it when it has no such chat
    /// (docs/MOBILE_PROTOCOL.md §14.5). The owner's paired phone only.
    var osaurus_create_session: Bool? = nil
    /// Osaurus Connect: the phone's name for this run. The owner's phone run
    /// keeps going when its connection drops, and the phone rejoins it by
    /// this id (docs/MOBILE_PROTOCOL.md §6.4). Owner callers only.
    var osaurus_run_id: String? = nil
    /// Osaurus Connect: this run is a turn of a voice call on the phone. It
    /// keeps the call's turns lean (no web search for local models, the
    /// call's warm model kept). The phone sends its own spoken-reply note as
    /// a system message; the Mac adds none (docs/MOBILE_PROTOCOL.md §6.5).
    /// Owner callers only.
    var osaurus_voice_call: Bool? = nil
    /// Osaurus Connect: how the Privacy Filter treats this voice-call turn,
    /// as the user chose when the call started: `off` sends it as written,
    /// `auto` redacts every detection without a review. Honoured only from
    /// the owner on the Secure Channel
    /// (docs/MOBILE_PROTOCOL.md §6.5).
    var osaurus_privacy: String? = nil
    /// Shared-agent runs: `"host"` means the caller sends only its new
    /// message with `session_id`, and the host's transcript of that
    /// conversation is the history (docs/MOBILE_PROTOCOL.md §21.3). Absent:
    /// the caller replays the conversation, as before.
    var osaurus_history: String? = nil
    /// Shared-agent runs: a colleague's agent identifying itself, signed by
    /// its agent key (docs/MOBILE_PROTOCOL.md §21.5).
    var osaurus_caller: OsaurusCallerDeclaration? = nil
    /// Deterministic-sampling seed (OpenAI v1.x). When set, identical
    /// requests should yield identical completions on the same backend.
    var seed: Int? = nil
    /// OpenAI JSON mode or an explicit JSON schema for constrained output.
    /// Unsupported schema features are rejected at request validation.
    var response_format: ResponseFormat? = nil
    /// `{"include_usage": true}` instructs the SSE producer to emit a
    /// final chunk carrying `usage` (prompt/completion/total tokens).
    var stream_options: StreamOptions? = nil
    /// OpenAI `logprobs`/`top_logprobs`. Supported natively on TREX (0...20)
    /// and explicitly rejected with a typed 400 on vMLX / remote proxies.
    var logprobs: Bool? = nil
    var top_logprobs: Int? = nil
    /// OpenAI `parallel_tool_calls`. Omitted (`nil`) preserves bundle/engine default.
    var parallel_tool_calls: Bool? = nil
    /// OpenAI `logit_bias` keyed by stringified token ID (`-100.0...100.0`).
    var logit_bias: [String: Float]? = nil
    /// TREX local-runtime extensions (decoded only; never forwarded to remote OpenAI wires).
    var suppressed_tokens: [Int]? = nil
    var do_sample: Bool? = nil
    var ignore_eos: Bool = false
    var cache_salt: String? = nil
    var prompt_cache_key: String? = nil
    var skip_prefix_cache: Bool = false
    var tool_argument_constraints: [LocalToolArgumentConstraint] = []
    var choice_priors: [LocalChoicePrior] = []
    /// Host execution state is independent of the public chat/Responses wire body.
    /// Copy it as one value across adapters so new controls cannot be dropped.
    var inferenceContext = InferenceRequestContext()

    /// Model-specific options from the active ModelProfile (not serialized to JSON).
    var modelOptions: [String: ModelOptionValue]? {
        get { inferenceContext.modelOptions }
        set { inferenceContext.modelOptions = newValue }
    }
    /// Optional TTFT trace for diagnostic timing (not serialized to JSON).
    var ttftTrace: TTFTTrace? {
        get { inferenceContext.ttftTrace }
        set { inferenceContext.ttftTrace = newValue }
    }
    /// Local-only correlation id tying this request to the chat assistant
    /// turn that produced it, so the Insights tab can be opened focused on a
    /// specific response. Not decoded from OpenAI JSON, not forwarded to
    /// remote providers.
    var turnId: UUID? {
        get { inferenceContext.turnId }
        set { inferenceContext.turnId = newValue }
    }
    /// Per-request thinking toggle. Translated to `modelOptions["disableThinking"]`
    /// at request entry; absent preserves server defaults.
    var enable_thinking: Bool? = nil
    /// OpenAI-compatible reasoning effort. Local Hy3 uses this as the native
    /// `reasoning_effort` chat-template kwarg; remote providers forward it
    /// natively where supported.
    var reasoning_effort: String? = nil
    /// Explicit ceiling on reasoning tokens (vLLM `thinking_token_budget`,
    /// OpenRouter `reasoning.max_tokens`, Anthropic `thinking.budget_tokens`).
    /// Absent leaves reasoning length to the model. Decoded only; never
    /// encoded onto a provider wire.
    var thinking_token_budget: Int? = nil
    /// Request-local variables rendered by the active bundle's chat template.
    var chat_template_kwargs: [String: JSONValue]? = nil
    /// Local-only marker for app/UI requests whose sampling values came from
    /// profile defaults. Not decoded from OpenAI JSON and not forwarded to
    /// remote providers.
    var samplingParametersAreImplicit: Bool {
        get { inferenceContext.samplingParametersAreImplicit }
        set { inferenceContext.samplingParametersAreImplicit = newValue }
    }
    /// Local-only marker set by agent-driven surfaces (the `/agents/{id}/run`
    /// endpoint, dispatch, and agent-bound Chat sessions) so `message_sent`
    /// telemetry can label the turn `is_agent`. Not decoded from OpenAI JSON
    /// and not forwarded to remote providers.
    var isAgentRequest: Bool {
        get { inferenceContext.isAgentRequest }
        set { inferenceContext.isAgentRequest = newValue }
    }
    /// Stable per-logical-step idempotency token. Set by the chat surface and
    /// reused across connect-phase and transient agent-loop retries so the
    /// Osaurus Router can dedupe billing on a re-POST. Not decoded from inbound
    /// OpenAI JSON; forwarded ONLY to the router (in the signed request body).
    var idempotencyKey: String? {
        get { inferenceContext.idempotencyKey }
        set { inferenceContext.idempotencyKey = newValue }
    }
    /// Local-only marker set by a chat session that targets a paired/discovered
    /// remote Osaurus *agent* (Mode 2). When true the request is routed to the
    /// remote `/agents/{address}/run` endpoint so the agent runs fully
    /// server-side (its own model + context + tools) and only text deltas
    /// stream back. When false an `.osaurus` provider is used as a plain
    /// OpenAI-compatible inference backend (`/chat/completions`, Mode 1). Not
    /// decoded from OpenAI JSON and not forwarded to remote providers.
    var runAsRemoteAgent: Bool {
        get { inferenceContext.runAsRemoteAgent }
        set { inferenceContext.runAsRemoteAgent = newValue }
    }
    /// Local-only: the remote agent's live effective model (the model the peer
    /// will actually run), carried purely so the Insights log records *that*
    /// instead of the local prefixed fallback (e.g. `coco/foundation`) the
    /// picker pinned when the agent's real model isn't in the device catalog.
    /// Only meaningful for Mode 2 (`runAsRemoteAgent`); over the wire Mode 2
    /// omits `model` entirely (the peer resolves its own effective model).
    /// Not decoded from OpenAI JSON and not forwarded to remote providers.
    var remoteAgentLogModel: String? {
        get { inferenceContext.remoteAgentLogModel }
        set { inferenceContext.remoteAgentLogModel = newValue }
    }
    /// Local-only: the `RemoteProvider` id of the remote agent this Mode 2 run
    /// targets. With `runAsRemoteAgent`, `ChatEngine` routes directly to this
    /// provider's service instead of by model string, so a stale `selectedModel`
    /// (e.g. a leftover prefix like `fugu/...`) can't redirect an agent run to a
    /// different provider. Not decoded from OpenAI JSON, not sent to providers.
    var remoteAgentProviderId: UUID? {
        get { inferenceContext.remoteAgentProviderId }
        set { inferenceContext.remoteAgentProviderId = newValue }
    }
    /// Local-only, Mode 2: the local agent on whose behalf the remote agent
    /// runs, so the request carries an `osaurus_caller` signed by that
    /// agent. Not decoded from OpenAI JSON, not sent to providers.
    var remoteAgentCallerId: UUID? {
        get { inferenceContext.remoteAgentCallerId }
        set { inferenceContext.remoteAgentCallerId = newValue }
    }
    /// Local-only: when true, model-load and prefill progress are not surfaced
    /// through `InferenceProgressManager` (background warm-up requests).
    var suppressProgressUI: Bool {
        get { inferenceContext.suppressProgressUI }
        set { inferenceContext.suppressProgressUI = newValue }
    }
    /// Local-only: when true, the prompt is truncated to the processor's
    /// canonical history cache boundary (rendered without the generation
    /// prompt) before prefill. Background warm-up requests set this so the
    /// KV the engine stores is an exact token-prefix of the next real send —
    /// required for sliding-window models whose caches cannot be trimmed to
    /// a boundary at store time.
    var warmupPrefill: Bool {
        get { inferenceContext.warmupPrefill }
        set { inferenceContext.warmupPrefill = newValue }
    }
    /// Local-only: byte-exact reusable leading system-prompt text from
    /// `SystemPromptComposer.staticPrefix`. vmlx uses this only as a
    /// tokenizer-validated SSD-prefix boundary hint after the full prompt has
    /// already been rendered; it is not decoded from OpenAI JSON and is not
    /// forwarded to remote providers.
    var cacheStableSystemPrefix: String? {
        get { inferenceContext.cacheStableSystemPrefix }
        set { inferenceContext.cacheStableSystemPrefix = newValue }
    }
    /// Local admission contract, checked against exact prepared tokens before prefill.
    var admissionPositionLimit: Int? {
        get { inferenceContext.admissionPositionLimit }
        set { inferenceContext.admissionPositionLimit = newValue }
    }
    /// Internal delegation ceiling, not a user output reservation. Never decoded from API JSON.
    var admissionOutputTokensAreImplicit: Bool {
        get { inferenceContext.admissionOutputTokensAreImplicit }
        set { inferenceContext.admissionOutputTokensAreImplicit = newValue }
    }
    /// Local-only: when true, this request's model load must not disturb a model
    /// that is already resident or already loading — the runtime refuses the load
    /// instead of evicting. Set by housekeeping that nobody is waiting on
    /// (speculative warm-up, transcript cleanup, memory distillation). Never
    /// set for a request a human is waiting on: those are
    /// entitled to the GPU.
    ///
    /// Not decoded from OpenAI JSON, not sent to providers.
    var backgroundModelLoad: Bool {
        get { inferenceContext.backgroundModelLoad }
        set { inferenceContext.backgroundModelLoad = newValue }
    }
    /// Internal direct-Send capability, never decoded from or encoded to the wire.
    var alignmentRepairModel: String? {
        get { inferenceContext.alignmentRepairModel }
        set { inferenceContext.alignmentRepairModel = newValue }
    }
    /// Local-only: a nested subagent may reuse a model that another surface
    /// already owns (for example an HTTP API model under manual multi-model
    /// residency). In that case the child request must not relabel the
    /// resident as Chat UI-owned, because the surrounding chat handoff would
    /// then be allowed to unload unrelated API/plugin work. New child-loaded
    /// models still acquire the normal Chat UI ownership marker.
    ///
    /// Not decoded from OpenAI JSON, not sent to providers.
    var preserveExistingResidencyOwner: Bool {
        get { inferenceContext.preserveExistingResidencyOwner }
        set { inferenceContext.preserveExistingResidencyOwner = newValue }
    }
    var auxiliaryCacheIntent: Bool {
        get { inferenceContext.auxiliaryCacheIntent }
        set { inferenceContext.auxiliaryCacheIntent = newValue }
    }

    /// Resolved max tokens, preferring max_tokens then max_completion_tokens.
    var resolvedMaxTokens: Int? { max_tokens ?? max_completion_tokens }

    private enum CodingKeys: String, CodingKey {
        case model, messages, temperature, max_tokens, max_completion_tokens, stream, top_p, top_k
        case min_p, repetition_penalty
        case frequency_penalty, presence_penalty, stop, n
        case tools, tool_choice, session_id
        case seed, response_format, stream_options
        case logprobs, top_logprobs, parallel_tool_calls, logit_bias
        case enable_thinking, reasoning_effort, chat_template_kwargs
    }

    /// Local TREX generation extensions, decoded only: never encoded onto remote
    /// OpenAI-compatible provider wires so remote payloads remain strictly compliant.
    private enum TrexExtensionCodingKeys: String, CodingKey {
        case suppressed_tokens, do_sample, ignore_eos
        case cache_salt, prompt_cache_key, skip_prefix_cache
        case tool_argument_constraints, choice_priors
    }

    private struct InboundChoicePrior: Decodable {
        let tool: String?
        let argument: String
        let logWeight: [String: Double]
        let capNats: Double

        private enum CodingKeys: String, CodingKey {
            case tool, argument
            case log_weight, logWeight
            case cap_nats, capNats
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            tool = try c.decodeIfPresent(String.self, forKey: .tool)
            argument = try c.decode(String.self, forKey: .argument)
            if let lw = try c.decodeIfPresent([String: Double].self, forKey: .log_weight) {
                logWeight = lw
            } else {
                logWeight = try c.decode([String: Double].self, forKey: .logWeight)
            }
            if let cap = try c.decodeIfPresent(Double.self, forKey: .cap_nats) {
                capNats = cap
            } else {
                capNats = try c.decodeIfPresent(Double.self, forKey: .capNats) ?? 0
            }
        }

        var local: LocalChoicePrior {
            LocalChoicePrior(tool: tool, argument: argument, logWeight: logWeight, capNats: capNats)
        }
    }

    private struct InboundToolArgumentConstraint: Decodable {
        let tool: String
        let schemaJSON: String
        let choicePrior: LocalChoicePrior?

        private enum CodingKeys: String, CodingKey {
            case tool
            case schema, schema_json, schemaJSON
            case choice_prior, choicePrior
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            tool = try c.decode(String.self, forKey: .tool)
            if let raw = try c.decodeIfPresent(String.self, forKey: .schema_json)
                ?? c.decodeIfPresent(String.self, forKey: .schemaJSON)
            {
                schemaJSON = raw
            } else if let raw = try? c.decodeIfPresent(String.self, forKey: .schema) {
                schemaJSON = raw
            } else {
                let schemaValue = try c.decode(JSONValue.self, forKey: .schema)
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.sortedKeys]
                schemaJSON = String(decoding: try encoder.encode(schemaValue), as: UTF8.self)
            }
            let prior =
                try c.decodeIfPresent(InboundChoicePrior.self, forKey: .choice_prior)
                ?? c.decodeIfPresent(InboundChoicePrior.self, forKey: .choicePrior)
            choicePrior = prior?.local
        }

        var local: LocalToolArgumentConstraint {
            LocalToolArgumentConstraint(tool: tool, schemaJSON: schemaJSON, choicePrior: choicePrior)
        }
    }

    /// Osaurus Connect fields, decoded only: they belong to this Mac and are
    /// never encoded into a request forwarded to a provider.
    private enum OsaurusCodingKeys: String, CodingKey {
        case osaurus_session_id, osaurus_create_session, osaurus_run_id, osaurus_voice_call, osaurus_privacy
        case osaurus_history, osaurus_caller
    }

    /// vLLM / SGLang / vmlx-py carry template switches in `chat_template_kwargs`.
    /// Legacy alias handling remains separate from preserving the complete dictionary.
    private enum TemplateKwargsCodingKeys: String, CodingKey {
        case chat_template_kwargs
    }

    /// Thinking budget and OpenRouter/DeepSeek/Anthropic-style reasoning objects, decoded only.
    private enum ReasoningBudgetCodingKeys: String, CodingKey {
        case thinking_token_budget, reasoning, thinking
    }

    private struct ReasoningBudgetObject: Decodable {
        let max_tokens: Int?
        let effort: String?
    }

    private struct InboundThinkingObject: Decodable {
        let type: String?
        let budget_tokens: Int?
    }

    func withModel(_ newModel: String) -> ChatCompletionRequest {
        var copy = ChatCompletionRequest(
            model: newModel,
            messages: messages,
            temperature: temperature,
            max_tokens: max_tokens,
            stream: stream,
            top_p: top_p,
            top_k: top_k,
            frequency_penalty: frequency_penalty,
            presence_penalty: presence_penalty,
            stop: stop,
            n: n,
            tools: tools,
            tool_choice: tool_choice,
            session_id: session_id,
            seed: seed,
            response_format: response_format,
            stream_options: stream_options
        )
        copy.max_completion_tokens = max_completion_tokens
        // Preserve admission, residency, routing and attribution as one value.
        copy.inferenceContext = inferenceContext
        copy.min_p = min_p
        copy.repetition_penalty = repetition_penalty
        copy.enable_thinking = enable_thinking
        copy.reasoning_effort = reasoning_effort
        copy.thinking_token_budget = thinking_token_budget
        copy.chat_template_kwargs = chat_template_kwargs
        copy.logprobs = logprobs
        copy.top_logprobs = top_logprobs
        copy.parallel_tool_calls = parallel_tool_calls
        copy.logit_bias = logit_bias
        copy.suppressed_tokens = suppressed_tokens
        copy.do_sample = do_sample
        copy.ignore_eos = ignore_eos
        copy.cache_salt = cache_salt
        copy.prompt_cache_key = prompt_cache_key
        copy.skip_prefix_cache = skip_prefix_cache
        copy.tool_argument_constraints = tool_argument_constraints
        copy.choice_priors = choice_priors
        return copy
    }

    func withContext(
        messages newMessages: [ChatMessage],
        tools newTools: [Tool]?,
        toolChoice newToolChoice: ToolChoiceOption?
    ) -> ChatCompletionRequest {
        var copy = ChatCompletionRequest(
            model: model,
            messages: newMessages,
            temperature: temperature,
            max_tokens: max_tokens,
            stream: stream,
            top_p: top_p,
            top_k: top_k,
            frequency_penalty: frequency_penalty,
            presence_penalty: presence_penalty,
            stop: stop,
            n: n,
            tools: newTools,
            tool_choice: newToolChoice,
            session_id: session_id,
            seed: seed,
            response_format: response_format,
            stream_options: stream_options
        )
        copy.max_completion_tokens = max_completion_tokens
        // Preserve admission, residency, routing and attribution as one value.
        copy.inferenceContext = inferenceContext
        copy.min_p = min_p
        copy.repetition_penalty = repetition_penalty
        copy.enable_thinking = enable_thinking
        copy.reasoning_effort = reasoning_effort
        copy.thinking_token_budget = thinking_token_budget
        copy.chat_template_kwargs = chat_template_kwargs
        copy.logprobs = logprobs
        copy.top_logprobs = top_logprobs
        copy.parallel_tool_calls = parallel_tool_calls
        copy.logit_bias = logit_bias
        copy.suppressed_tokens = suppressed_tokens
        copy.do_sample = do_sample
        copy.ignore_eos = ignore_eos
        copy.cache_salt = cache_salt
        copy.prompt_cache_key = prompt_cache_key
        copy.skip_prefix_cache = skip_prefix_cache
        copy.tool_argument_constraints = tool_argument_constraints
        copy.choice_priors = choice_priors
        return copy
    }
}

extension ChatCompletionRequest {
    /// Custom decode so `stop` accepts the OpenAI-legal single string as
    /// well as an array of strings — a bare string used to fail the whole
    /// request decode and surface as a generic 400 "Invalid request
    /// format". Declared in an extension so the synthesized memberwise
    /// initializer (used by HTTPHandler/ChatEngine sub-request builders)
    /// survives. Decodes exactly the `CodingKeys` set; local-only fields
    /// keep their defaults.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        model = try container.decode(String.self, forKey: .model)
        messages = try container.decode([ChatMessage].self, forKey: .messages)
        temperature = try container.decodeIfPresent(Float.self, forKey: .temperature)
        max_tokens = try container.decodeIfPresent(Int.self, forKey: .max_tokens)
        max_completion_tokens = try container.decodeIfPresent(
            Int.self, forKey: .max_completion_tokens)
        stream = try container.decodeIfPresent(Bool.self, forKey: .stream)
        top_p = try container.decodeIfPresent(Float.self, forKey: .top_p)
        top_k = try container.decodeIfPresent(Int.self, forKey: .top_k)
        min_p = try container.decodeIfPresent(Float.self, forKey: .min_p)
        repetition_penalty = try container.decodeIfPresent(Float.self, forKey: .repetition_penalty)
        if let reason = RequestValidator.repetitionPenaltyReason(repetition_penalty) {
            throw DecodingError.dataCorruptedError(forKey: .repetition_penalty, in: container,
                debugDescription: reason)
        }
        frequency_penalty = try container.decodeIfPresent(Float.self, forKey: .frequency_penalty)
        presence_penalty = try container.decodeIfPresent(Float.self, forKey: .presence_penalty)
        if let singleStop = try? container.decode(String.self, forKey: .stop) {
            stop = [singleStop]
        } else {
            stop = try container.decodeIfPresent([String].self, forKey: .stop)
        }
        n = try container.decodeIfPresent(Int.self, forKey: .n)
        tools = try container.decodeIfPresent([Tool].self, forKey: .tools)
        tool_choice = try container.decodeIfPresent(ToolChoiceOption.self, forKey: .tool_choice)
        session_id = try container.decodeIfPresent(String.self, forKey: .session_id)
        seed = try container.decodeIfPresent(Int.self, forKey: .seed)
        response_format = try container.decodeIfPresent(ResponseFormat.self, forKey: .response_format)
        stream_options = try container.decodeIfPresent(StreamOptions.self, forKey: .stream_options)
        logprobs = try container.decodeIfPresent(Bool.self, forKey: .logprobs)
        top_logprobs = try container.decodeIfPresent(Int.self, forKey: .top_logprobs)
        parallel_tool_calls = try container.decodeIfPresent(Bool.self, forKey: .parallel_tool_calls)
        logit_bias = try container.decodeIfPresent([String: Float].self, forKey: .logit_bias)
        enable_thinking = try container.decodeIfPresent(Bool.self, forKey: .enable_thinking)
        reasoning_effort = try container.decodeIfPresent(String.self, forKey: .reasoning_effort)
        chat_template_kwargs = try? container.decodeIfPresent([String: JSONValue].self, forKey: .chat_template_kwargs)
        try ChatTemplateParameters.validate(chat_template_kwargs)
        if let trexContainer = try? decoder.container(keyedBy: TrexExtensionCodingKeys.self) {
            suppressed_tokens = try? trexContainer.decodeIfPresent([Int].self, forKey: .suppressed_tokens)
            do_sample = try? trexContainer.decodeIfPresent(Bool.self, forKey: .do_sample)
            ignore_eos = (try? trexContainer.decodeIfPresent(Bool.self, forKey: .ignore_eos)) ?? false
            cache_salt = try? trexContainer.decodeIfPresent(String.self, forKey: .cache_salt)
            prompt_cache_key = try? trexContainer.decodeIfPresent(String.self, forKey: .prompt_cache_key)
            skip_prefix_cache = (try? trexContainer.decodeIfPresent(Bool.self, forKey: .skip_prefix_cache)) ?? false
            tool_argument_constraints =
                (try? trexContainer.decodeIfPresent(
                    [InboundToolArgumentConstraint].self, forKey: .tool_argument_constraints
                ))?.map(\.local) ?? []
            choice_priors =
                (try? trexContainer.decodeIfPresent(
                    [InboundChoicePrior].self, forKey: .choice_priors
                ))?.map(\.local) ?? []
        }
        // DeepSeek-V4.1: clients written for vmlx-py / vLLM switch thinking with
        // `chat_template_kwargs.enable_thinking` (or DeepSeek's `thinking`) and
        // the effort with `chat_template_kwargs.reasoning_effort`. Without this the
        // kwargs were dropped and an explicit `false` still rendered the thinking
        // rail. The top-level fields win when both are sent. Other families keep
        // their request contract unchanged. V4.1 is detected from the installed
        // bundle's `model_type` (name fallback), and only when the kwargs would
        // change something, so other requests never touch the bundle lookup.
        let kwargsContainer = try decoder.container(keyedBy: TemplateKwargsCodingKeys.self)
        if let kwargs = try? kwargsContainer.decodeIfPresent(
            [String: JSONValue].self, forKey: .chat_template_kwargs),
            (enable_thinking == nil
                && (kwargs["enable_thinking"] != nil || kwargs["thinking"] != nil))
                || (reasoning_effort == nil && kwargs["reasoning_effort"] != nil),
            DSV41ModelDetection.isDSV41(modelId: model)
        {
            if enable_thinking == nil {
                if case .bool(let enabled)? = kwargs["enable_thinking"] {
                    enable_thinking = enabled
                } else if case .bool(let enabled)? = kwargs["thinking"] {
                    enable_thinking = enabled
                }
            }
            if reasoning_effort == nil, case .string(let effort)? = kwargs["reasoning_effort"] {
                reasoning_effort = effort
            }
        }
        let budgetContainer = try decoder.container(keyedBy: ReasoningBudgetCodingKeys.self)
        let reasoningObject = try? budgetContainer.decodeIfPresent(ReasoningBudgetObject.self, forKey: .reasoning)
        let thinkingObject = try? budgetContainer.decodeIfPresent(InboundThinkingObject.self, forKey: .thinking)
        if reasoning_effort == nil,
            let nestedEffort = reasoningObject?.effort?.trimmingCharacters(in: .whitespacesAndNewlines),
            !nestedEffort.isEmpty
        {
            reasoning_effort = nestedEffort
        }
        if enable_thinking == nil, let thinkingType = thinkingObject?.type?.lowercased() {
            switch thinkingType {
            case "enabled":
                enable_thinking = true
            case "disabled":
                enable_thinking = false
            default:
                break
            }
        }
        thinking_token_budget =
            try budgetContainer.decodeIfPresent(Int.self, forKey: .thinking_token_budget)
            ?? reasoningObject?.max_tokens
            ?? thinkingObject?.budget_tokens
        if let reason = RequestValidator.reasoningBudgetReason(thinking_token_budget) {
            throw DecodingError.dataCorruptedError(forKey: .thinking_token_budget, in: budgetContainer,
                debugDescription: reason)
        }
        let osaurus = try decoder.container(keyedBy: OsaurusCodingKeys.self)
        osaurus_session_id = try osaurus.decodeIfPresent(String.self, forKey: .osaurus_session_id)
        osaurus_create_session = try osaurus.decodeIfPresent(Bool.self, forKey: .osaurus_create_session)
        osaurus_run_id = try osaurus.decodeIfPresent(String.self, forKey: .osaurus_run_id)
        osaurus_voice_call = try osaurus.decodeIfPresent(Bool.self, forKey: .osaurus_voice_call)
        osaurus_privacy = try osaurus.decodeIfPresent(String.self, forKey: .osaurus_privacy)
        osaurus_history = try osaurus.decodeIfPresent(String.self, forKey: .osaurus_history)
        osaurus_caller = try? osaurus.decodeIfPresent(OsaurusCallerDeclaration.self, forKey: .osaurus_caller)
    }
}

/// OpenAI output-format envelope. Preserve the full schema for validation
/// and request-local constrained decoding rather than dropping unknown fields.
struct ResponseFormat: Codable, Sendable, Equatable {
    let type: String
    /// Set only for `type == "json_schema"`: API callers asking the local
    /// runtime for constrained decoding, and workflow inference nodes
    /// forwarding their output schema to a cloud provider.
    var json_schema: ResponseJSONSchema? = nil

    /// The strict provider-wire form of a workflow node schema (see
    /// `StructuredOutputSchema.strictWire`).
    static func jsonSchema(_ schema: JSONValue, name: String = StructuredOutputSchema.defaultName) -> ResponseFormat {
        ResponseFormat(
            type: "json_schema",
            json_schema: ResponseJSONSchema(name: name, schema: StructuredOutputSchema.strictWire(schema), strict: true))
    }
}

/// OpenAI `response_format.json_schema` body.
struct ResponseJSONSchema: Codable, Sendable, Equatable {
    let name: String
    var description: String? = nil
    let schema: JSONValue
    var strict: Bool? = nil

    func encodedSchema() throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return String(decoding: try encoder.encode(schema), as: UTF8.self)
    }
}

/// OpenAI `stream_options` shape. Today we only honor `include_usage`.
struct StreamOptions: Codable, Sendable, Equatable {
    let include_usage: Bool?
}

/// One alternative token candidate in OpenAI `choices[].logprobs.content[].top_logprobs`.
public struct ChatTopLogprob: Codable, Sendable, Equatable {
    public let token: String
    public let logprob: Double
    public let bytes: [Int]?

    public init(token: String, logprob: Double, bytes: [Int]? = nil) {
        self.token = token
        self.logprob = logprob
        self.bytes = bytes
    }

    public init(from local: LocalTopTokenLogprob) {
        self.token = local.token
        self.logprob = Self.finiteLogprob(Double(local.logprob))
        if !local.bytes.isEmpty {
            self.bytes = local.bytes.map(Int.init)
        } else if !local.token.isEmpty {
            self.bytes = Array(local.token.utf8).map(Int.init)
        } else {
            self.bytes = nil
        }
    }

    fileprivate static func finiteLogprob(_ value: Double) -> Double {
        if value.isFinite { return value }
        return value.sign == .minus ? -1e9 : 0.0
    }
}

/// One emitted token entry in OpenAI `choices[].logprobs.content[]`.
public struct ChatLogprobsToken: Codable, Sendable, Equatable {
    public let token: String
    public let logprob: Double
    public let bytes: [Int]?
    public let top_logprobs: [ChatTopLogprob]

    public init(
        token: String,
        logprob: Double,
        bytes: [Int]? = nil,
        top_logprobs: [ChatTopLogprob] = []
    ) {
        self.token = token
        self.logprob = logprob
        self.bytes = bytes
        self.top_logprobs = top_logprobs
    }

    public init(from local: LocalStreamTokenLogprob) {
        self.token = local.token
        self.logprob = ChatTopLogprob.finiteLogprob(Double(local.logprob))
        if !local.bytes.isEmpty {
            self.bytes = local.bytes.map(Int.init)
        } else if !local.token.isEmpty {
            self.bytes = Array(local.token.utf8).map(Int.init)
        } else {
            self.bytes = nil
        }
        self.top_logprobs = local.topLogprobs.map(ChatTopLogprob.init(from:))
    }
}

/// OpenAI Chat Completions `choices[].logprobs` container.
public struct ChatLogprobs: Codable, Sendable, Equatable {
    public let content: [ChatLogprobsToken]?

    public init(content: [ChatLogprobsToken]?) {
        self.content = content
    }

    public init(from items: [LocalStreamTokenLogprob]) {
        self.content = items.map(ChatLogprobsToken.init(from:))
    }
}

/// OpenAI legacy `/v1/completions` `choices[].logprobs` container.
public struct CompletionLogprobs: Codable, Sendable, Equatable {
    public let tokens: [String]
    public let token_logprobs: [Double]
    public let top_logprobs: [[String: Double]]
    public let text_offset: [Int]

    public init(
        tokens: [String],
        token_logprobs: [Double],
        top_logprobs: [[String: Double]],
        text_offset: [Int]
    ) {
        self.tokens = tokens
        self.token_logprobs = token_logprobs
        self.top_logprobs = top_logprobs
        self.text_offset = text_offset
    }

    public init(from items: [LocalStreamTokenLogprob], startingOffset: Int = 0) {
        var tokens: [String] = []
        var tokenLogprobs: [Double] = []
        var topLogprobs: [[String: Double]] = []
        var offsets: [Int] = []
        var offset = startingOffset
        tokens.reserveCapacity(items.count)
        tokenLogprobs.reserveCapacity(items.count)
        topLogprobs.reserveCapacity(items.count)
        offsets.reserveCapacity(items.count)
        for item in items {
            let lp = ChatTopLogprob.finiteLogprob(Double(item.logprob))
            tokens.append(item.token)
            tokenLogprobs.append(lp)
            var topMap: [String: Double] = [:]
            for alt in item.topLogprobs {
                topMap[alt.token] = ChatTopLogprob.finiteLogprob(Double(alt.logprob))
            }
            if topMap.isEmpty {
                topMap[item.token] = lp
            }
            topLogprobs.append(topMap)
            offsets.append(offset)
            offset += item.token.count
        }
        self.tokens = tokens
        self.token_logprobs = tokenLogprobs
        self.top_logprobs = topLogprobs
        self.text_offset = offsets
    }
}

/// Chat completion choice
struct ChatChoice: Codable, Sendable {
    let index: Int
    let message: ChatMessage
    let finish_reason: String
    /// Omitted from JSON when `nil` so non-logprob responses remain byte-identical.
    var logprobs: ChatLogprobs? = nil
}

/// Token usage information
struct Usage: Codable, Sendable {
    let prompt_tokens: Int
    let completion_tokens: Int
    let total_tokens: Int
    let tokens_per_second: Double?
    /// OpenAI Chat Completions prompt-cache split (`cached_tokens` is the
    /// subset of `prompt_tokens` served from the prompt cache at the
    /// discounted rate). Also emitted by Azure, OpenRouter, xAI, DeepSeek
    /// (`prompt_cache_hit_tokens` is NOT mapped here). Optional and omitted
    /// when nil so the server-side writers keep their exact wire bytes.
    var prompt_tokens_details: PromptTokensDetails? = nil
    /// OpenAI Chat Completions output breakdown (e.g., `reasoning_tokens`).
    /// Omitted when `nil` so non-reasoning responses remain byte-identical.
    var completion_tokens_details: CompletionTokensDetails? = nil

    struct PromptTokensDetails: Codable, Sendable, Equatable {
        var cached_tokens: Int? = nil
        var audio_tokens: Int? = nil

        init(cached_tokens: Int? = nil, audio_tokens: Int? = nil) {
            self.cached_tokens = cached_tokens
            self.audio_tokens = audio_tokens
        }
    }

    struct CompletionTokensDetails: Codable, Sendable, Equatable {
        var reasoning_tokens: Int? = nil

        init(reasoning_tokens: Int? = nil) {
            self.reasoning_tokens = reasoning_tokens
        }
    }

    init(
        prompt_tokens: Int,
        completion_tokens: Int,
        total_tokens: Int,
        tokens_per_second: Double? = nil,
        prompt_tokens_details: PromptTokensDetails? = nil,
        completion_tokens_details: CompletionTokensDetails? = nil
    ) {
        self.prompt_tokens = prompt_tokens
        self.completion_tokens = completion_tokens
        self.total_tokens = total_tokens
        self.tokens_per_second = tokens_per_second
        self.prompt_tokens_details = prompt_tokens_details
        self.completion_tokens_details = completion_tokens_details
    }

    /// `prompt_tokens_details` for a local response whose prompt prefix was
    /// restored from the runtime's prefix cache: `cached_tokens` clamped to
    /// `[0, promptTokens]`. `nil` (field omitted, wire unchanged) for a cold
    /// prompt.
    static func cachedPromptDetails(_ cachedTokens: Int?, promptTokens: Int) -> PromptTokensDetails? {
        guard let cachedTokens, cachedTokens > 0 else { return nil }
        return PromptTokensDetails(cached_tokens: min(cachedTokens, max(0, promptTokens)))
    }

    /// Provider-reported prompt-cache hits, clamped to `[0, prompt_tokens]`.
    /// `nil` when the provider sent no `prompt_tokens_details.cached_tokens`.
    var cachedPromptTokens: Int? {
        guard let cached = prompt_tokens_details?.cached_tokens else { return nil }
        return min(max(0, cached), max(0, prompt_tokens))
    }
}

/// Chat completion response
struct ChatCompletionResponse: Codable, Sendable {
    let id: String
    var object: String = "chat.completion"
    let created: Int
    let model: String
    let choices: [ChatChoice]
    let usage: Usage
    var system_fingerprint: String? = nil
    /// Content hash of the system prompt + canonical tool schemas used for this request.
    /// Informational only — clients can use it to detect when the system
    /// prefix changed across requests. KV reuse itself is handled
    /// autonomously by vmlx's `CacheCoordinator` (content-addressed).
    var prefix_hash: String? = nil
}

// MARK: - Streaming Response Structures

/// Delta content for streaming
struct DeltaContent: Codable, Sendable {
    let role: String?
    let content: String?
    let refusal: String?
    /// Incremental tool_calls information (OpenAI-compatible)
    let tool_calls: [DeltaToolCall]?
    /// Reasoning/thinking text streamed in a separate channel by OpenAI-compatible
    /// providers (DeepSeek, Qwen, Together, vLLM). Absent on providers that only
    /// emit content. The stream parser wraps these chunks with synthetic `<think>`
    /// tags so the rest of the pipeline can route them as reasoning.
    let reasoning_content: String?

    init(
        role: String? = nil,
        content: String? = nil,
        refusal: String? = nil,
        tool_calls: [DeltaToolCall]? = nil,
        reasoning_content: String? = nil
    ) {
        self.role = role
        self.content = content
        self.refusal = refusal
        self.tool_calls = tool_calls
        self.reasoning_content = reasoning_content
    }

    private enum CodingKeys: String, CodingKey {
        case role, content, refusal, tool_calls, reasoning_content
    }

    /// One entry of Mistral's structured `content` array. Mistral streams
    /// reasoning models as `content: [{type:"thinking", thinking:[{type:"text",
    /// text:…}]}, {type:"text", text:…}]` rather than the OpenAI-standard plain
    /// `content` string plus separate `reasoning_content`. Decoded here so
    /// thinking chunks route to `reasoning_content` and text chunks to `content`,
    /// letting the rest of the streaming pipeline handle Mistral like every other
    /// separate-channel reasoning provider.
    private struct MistralContentChunk: Decodable {
        let type: String?
        let text: String?
        let thinking: [InnerText]?

        struct InnerText: Decodable {
            let type: String?
            let text: String?
        }
    }

    private enum AltDeltaReasoningCodingKeys: String, CodingKey {
        case reasoning
        case thinking
    }

    init(from decoder: Decoder) throws {
        // Preserve the synthesized decoder's throwing `decodeIfPresent`
        // semantics for every field: a present-but-malformed value must throw so
        // the stream parser's split-JSON recovery path can retry, rather than
        // being silently dropped. Only `content` adds a string-or-array fallback.
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.role = try container.decodeIfPresent(String.self, forKey: .role)
        self.refusal = try container.decodeIfPresent(String.self, forKey: .refusal)
        self.tool_calls = try container.decodeIfPresent([DeltaToolCall].self, forKey: .tool_calls)
        let primaryReasoning = try container.decodeIfPresent(String.self, forKey: .reasoning_content)
        // Ollama `/v1/chat/completions` (`openai/openai.go`), OpenRouter, LM Studio,
        // and llama.cpp stream separate-channel reasoning on `delta.reasoning` (or
        // `delta.thinking`) rather than `delta.reasoning_content`.
        let altContainer = try? decoder.container(keyedBy: AltDeltaReasoningCodingKeys.self)
        let altReasoning = (try? altContainer?.decodeIfPresent(String.self, forKey: .reasoning)) ?? nil
        let altThinking = (try? altContainer?.decodeIfPresent(String.self, forKey: .thinking)) ?? nil
        let explicitReasoning: String?
        if let primaryReasoning, !primaryReasoning.isEmpty {
            explicitReasoning = primaryReasoning
        } else if let altReasoning, !altReasoning.isEmpty {
            explicitReasoning = altReasoning
        } else if let altThinking, !altThinking.isEmpty {
            explicitReasoning = altThinking
        } else {
            explicitReasoning = primaryReasoning
        }

        do {
            // Standard OpenAI-compatible shape: `content` is a string (or absent).
            self.content = try container.decodeIfPresent(String.self, forKey: .content)
            self.reasoning_content = explicitReasoning
        } catch DecodingError.typeMismatch(_, _) {
            // Mistral reasoning models stream `content` as a structured array of
            // thinking/text chunks. Route thinking to `reasoning_content` and
            // text to `content`. A genuine structural error (not a type mismatch)
            // propagates from here so recovery can retry.
            let chunks = try container.decode([MistralContentChunk].self, forKey: .content)
            var visible = ""
            var thinking = ""
            for chunk in chunks {
                if chunk.type == "thinking" {
                    for part in chunk.thinking ?? [] { thinking += part.text ?? "" }
                } else {
                    visible += chunk.text ?? ""
                }
            }
            self.content = visible.isEmpty ? nil : visible
            let mergedReasoning = (explicitReasoning ?? "") + thinking
            self.reasoning_content = mergedReasoning.isEmpty ? nil : mergedReasoning
        }
    }
}

/// Streaming choice
struct StreamChoice: Codable, Sendable {
    let index: Int
    /// Optional on decode: OpenAI-compatible providers (DeepSeek among them)
    /// omit `delta` on the final finish/usage chunk. Osaurus's own stream
    /// writers always populate it.
    let delta: DeltaContent?
    let finish_reason: String?
    /// Omitted from JSON when `nil` so non-logprob chunks remain byte-identical.
    var logprobs: ChatLogprobs? = nil

    init(
        index: Int,
        delta: DeltaContent,
        finish_reason: String?,
        logprobs: ChatLogprobs? = nil
    ) {
        self.index = index
        self.delta = delta
        self.finish_reason = finish_reason
        self.logprobs = logprobs
    }
}

/// Chat completion chunk for streaming
struct ChatCompletionChunk: Codable, Sendable {
    let id: String
    var object: String = "chat.completion.chunk"
    let created: Int
    let model: String
    let choices: [StreamChoice]
    var system_fingerprint: String? = nil
    /// Included only in the first chunk; see `ChatCompletionResponse.prefix_hash`.
    var prefix_hash: String? = nil
    /// Final usage chunk (OpenAI `stream_options.include_usage`). Populated
    /// only on the dedicated penultimate SSE chunk; nil on every other.
    var usage: Usage? = nil
    /// Osaurus extension chunk for determinate local prefill progress. Emitted
    /// with empty choices before the first token when the runtime reports it.
    var osaurus_prefill: PrefillProgressState? = nil
    /// Osaurus extension chunk on `/agents/{id}/run`: a step that has to load
    /// its local model first says so (`loading`), then `ready` once it is
    /// in memory, so a client can say why the reply hasn't started.
    var osaurus_model_load: ModelLoadState? = nil
    /// Osaurus extension chunk on a hosted `/agents/{id}/run`: the small
    /// files the agent shared with `share_artifact`, emitted once with empty
    /// choices right before the finish chunk (see `RemoteRunArtifacts`).
    var osaurus_artifacts: [RemoteRunArtifact]? = nil
}

/// `osaurus_model_load` on an agent run's stream (MOBILE_PROTOCOL §6.5).
struct ModelLoadState: Codable, Sendable, Equatable {
    /// `loading` or `ready`.
    let state: String
    let model: String
}

// MARK: - Error Response

/// OpenAI-compatible error response
struct OpenAIError: Codable, Error, Sendable {
    let error: ErrorDetail

    struct ErrorDetail: Codable, Sendable {
        let message: String
        let type: String
        let param: String?
        let code: String?
    }
}

// MARK: - Helper Extensions

extension ChatCompletionRequest {
    /// Convert OpenAI format messages to internal Message format
    func toInternalMessages() -> [Message] {
        return messages.map { chatMessage in
            let role: MessageRole =
                switch chatMessage.role {
                case "system": .system
                case "user": .user
                case "assistant": .assistant
                default: .user
                }
            return Message(role: role, content: chatMessage.content ?? "")
        }
    }
}

extension OpenAIModel {
    /// Create an OpenAI model from an internal model name
    init(from modelName: String) {
        self.id = modelName
        self.created = Int(Date().timeIntervalSince1970)
        self.root = modelName
    }
}

// MARK: - Tools: Request/Response Models

/// Tool definition (currently only type=="function")
struct Tool: Codable, Sendable, Hashable {
    let type: String  // "function"
    let function: ToolFunction
}

struct ToolFunction: Codable, Sendable, Hashable {
    let name: String
    let description: String?
    let parameters: JSONValue?
    /// Caller-declared strict-schema flag. Carried internally so a Responses
    /// client's explicit `strict: false` (Codex) is not overridden by schema
    /// inference when the request is re-encoded for a Responses upstream.
    /// Never written to the chat-completions wire, so upstream bytes are
    /// unchanged and strict third-party schemas never see the key. Decoded
    /// leniently: a non-boolean value is ignored rather than failing the
    /// request, matching the pre-existing behavior of unknown keys.
    var strict: Bool? = nil

    init(name: String, description: String?, parameters: JSONValue?, strict: Bool? = nil) {
        self.name = name
        self.description = description
        self.parameters = parameters
        self.strict = strict
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        name = try container.decode(String.self, forKey: .name)
        description = try container.decodeIfPresent(String.self, forKey: .description)
        parameters = try container.decodeIfPresent(JSONValue.self, forKey: .parameters)
        strict = try? container.decodeIfPresent(Bool.self, forKey: .strict)
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(name, forKey: .name)
        try container.encodeIfPresent(description, forKey: .description)
        let params =
            parameters?.withEmptyPropertiesIfMissing
            ?? .object(["type": .string("object"), "properties": .object([:])])
        try container.encode(params, forKey: .parameters)
    }

    private enum CodingKeys: String, CodingKey {
        case name, description, parameters, strict
    }
}

/// tool_choice option
enum ToolChoiceOption: Codable, Sendable, Equatable {
    case auto
    case none
    case required
    case function(FunctionName)

    struct FunctionName: Codable, Sendable, Equatable {
        let type: String
        let function: Name
    }
    struct Name: Codable, Sendable, Equatable { let name: String }

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let str = try? container.decode(String.self) {
            switch str {
            case "auto": self = .auto
            case "none": self = .none
            case "required": self = .required
            default:
                throw DecodingError.dataCorruptedError(
                    in: container,
                    debugDescription:
                        "Unsupported tool_choice string '\(str)'. Expected 'auto', 'none', 'required', or a typed function selector."
                )
            }
            return
        }
        let obj = try container.decode(FunctionName.self)
        self = .function(obj)
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .auto:
            try container.encode("auto")
        case .none:
            try container.encode("none")
        case .required:
            try container.encode("required")
        case .function(let obj):
            try container.encode(obj)
        }
    }
}

/// Assistant tool call in responses
public struct ToolCall: Codable, Sendable, Equatable {
    public let id: String
    public let type: String  // "function"
    public let function: ToolCallFunction
    /// Optional thought signature for Gemini thinking-mode models (e.g. Gemini 2.5)
    public let geminiThoughtSignature: String?

    public init(id: String, type: String, function: ToolCallFunction, geminiThoughtSignature: String? = nil) {
        self.id = id
        self.type = type
        self.function = function
        self.geminiThoughtSignature = geminiThoughtSignature
    }
}

public struct ToolCallFunction: Codable, Sendable, Equatable {
    public let name: String
    /// Arguments serialized as JSON string per OpenAI spec
    public let arguments: String

    public init(name: String, arguments: String) {
        self.name = name
        self.arguments = arguments
    }
}

// Streaming deltas for tool calls
struct DeltaToolCall: Codable, Sendable {
    let index: Int?
    let id: String?
    let type: String?
    let function: DeltaToolCallFunction?
}

struct DeltaToolCallFunction: Codable, Sendable {
    let name: String?
    let arguments: String?
}

// MARK: - Generic JSON value for tool parameters

/// Simple JSON value representation to carry arbitrary JSON schema/arguments
public enum JSONValue: Codable, Sendable, Hashable {
    case string(String)
    case number(Double)
    case bool(Bool)
    case object([String: JSONValue])
    case array([JSONValue])
    case null

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let b = try? container.decode(Bool.self) {
            self = .bool(b)
        } else if let n = try? container.decode(Double.self) {
            self = .number(n)
        } else if let s = try? container.decode(String.self) {
            self = .string(s)
        } else if let arr = try? container.decode([JSONValue].self) {
            self = .array(arr)
        } else if let dict = try? container.decode([String: JSONValue].self) {
            self = .object(dict)
        } else {
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Unsupported JSON value"
            )
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null:
            try container.encodeNil()
        case .bool(let b):
            try container.encode(b)
        case .number(let n):
            try container.encode(n)
        case .string(let s):
            try container.encode(s)
        case .array(let arr):
            try container.encode(arr)
        case .object(let obj):
            try container.encode(obj)
        }
    }
}

// MARK: - JSONValue Conversions

extension JSONValue {
    /// MCP allows an object schema to omit `properties` (common for no-arg
    /// tools), but OpenAI-style validators reject a tool whose
    /// `parameters.properties` is missing. Fills in `properties: {}` on a
    /// top-level object schema; every other shape is returned unchanged.
    var withEmptyPropertiesIfMissing: JSONValue {
        guard case .object(var schema) = self,
            case .string("object")? = schema["type"]
        else { return self }
        switch schema["properties"] {
        case nil, .null?:
            schema["properties"] = .object([:])
            return .object(schema)
        default:
            return self
        }
    }

    /// Existing generic bridge, which omits null object members.
    var sendableValue: any Sendable {
        sendableValue(omittingNullMembers: true)
    }

    /// INVARIANT: model templates receive the complete schema. Null defaults,
    /// enums, unions and boolean constraints must survive every host bridge;
    /// Jinja owns value coercion, rather than callers rewriting model inputs.
    var chatTemplateValue: any Sendable {
        sendableValue(omittingNullMembers: false)
    }

    private func sendableValue(omittingNullMembers: Bool) -> any Sendable {
        switch self {
        case .null: return NSNull()
        case .bool(let value): return value
        case .number(let value): return value
        case .string(let value): return value
        case .array(let values):
            return values.map { $0.sendableValue(omittingNullMembers: omittingNullMembers) }
        case .object(let values):
            var result: [String: any Sendable] = [:]
            for (key, value) in values {
                if omittingNullMembers, case .null = value { continue }
                result[key] = value.sendableValue(omittingNullMembers: omittingNullMembers)
            }
            return result
        }
    }

    /// Convert JSONValue to Foundation JSON-compatible Any (for JSONSerialization).
    /// Unlike `sendableValue`, this preserves null as `NSNull` in dictionaries
    /// since `JSONSerialization` handles it correctly.
    var anyValue: Any {
        switch self {
        case .null:
            return NSNull()
        case .bool(let b):
            return b
        case .number(let n):
            return n
        case .string(let s):
            return s
        case .array(let arr):
            return arr.map { $0.anyValue }
        case .object(let obj):
            var dict: [String: Any] = [:]
            for (k, v) in obj { dict[k] = v.anyValue }
            return dict
        }
    }
}

extension ToolFunction {
    /// Convert to MLXLMCommon.ToolSpec-compatible function dictionary
    fileprivate func toFunctionSpec() -> [String: any Sendable] {
        var fn: [String: any Sendable] = [
            "name": name
        ]
        if let description {
            fn["description"] = description
        }
        if let parameters {
            fn["parameters"] = parameters.chatTemplateValue
        }
        return fn
    }
}

extension Tool {
    /// Convert to Tokenizers.ToolSpec (`[String: any Sendable]`) for MLX chat templates.
    ///
    /// The dictionary is normalised via `canonicalize` so every leaf is
    /// JSON-encodable and the values bridge cleanly through Foundation.
    /// Byte-stability of the resulting `<tools>` block in the rendered
    /// prompt is enforced at *encode time* by `JSONEncoder.osaurusCanonical()`
    /// / `.osaurusCanonical` writing options (see
    /// `docs/JSON_DETERMINISM.md`). Without those, key iteration order
    /// from a fresh dictionary literal silently invalidates the MLX paged
    /// KV cache prefix.
    func toTokenizerToolSpec() -> [String: any Sendable] {
        var raw: [String: any Sendable] = [
            "type": type,
            "function": function.toFunctionSpec(),
        ]
        if let order = ToolWirePropertyOrder.order(for: function.name), !order.isEmpty {
            raw[ToolWirePropertyOrder.localTemplateSidecarKey] = order
        }
        return Self.canonicalize(raw) ?? raw
    }

    /// Canonical JSON bytes for hash/evidence paths that need to distinguish
    /// compact bootstrap schemas from full tool schemas. This mirrors the
    /// tokenizer-tool shape so prefix evidence tracks the bytes handed to the
    /// chat template, not just the callable names.
    ///
    /// Memoized per tool value: the computation round-trips the schema through
    /// `JSONSerialization` several times, and the chat preview recomputes the
    /// prefix hash for the whole toolset on the main actor on every
    /// prompt-shape signal. Re-serializing large MCP/plugin schemas each time
    /// blocked the main thread past the app-hang watchdog (APPLE-MACOS-1QA).
    /// The cache key is the full `Tool` value, so any schema edit misses and
    /// recomputes; returned bytes are identical to the uncached path.
    func canonicalHashPayload() -> Data {
        if let cached = ToolCanonicalPayloadCache.shared.payload(for: self) {
            return cached
        }
        let data = computeCanonicalHashPayload()
        ToolCanonicalPayloadCache.shared.store(data, for: self)
        return data
    }

    /// Uncached canonical payload computation. Internal for tests.
    func computeCanonicalHashPayload() -> Data {
        let spec = toTokenizerToolSpec()
        // Keep the `isValidJSONObject` guard: `data(withJSONObject:)` raises an
        // Objective-C exception (not a Swift error) on invalid input.
        if JSONSerialization.isValidJSONObject(spec),
            let data = try? JSONSerialization.data(withJSONObject: spec, options: .osaurusCanonical)
        {
            return data
        }

        let encoder = JSONEncoder.osaurusCanonical()
        return (try? encoder.encode(self)) ?? Data("\(type)\0\(function.name)".utf8)
    }

    /// Normalise a `Sendable` JSON value into a Foundation-bridged dict.
    /// Round-trips through `JSONSerialization` so every leaf comes back as
    /// `NSNumber` / `NSString` / `NSArray` / `NSDictionary`, which avoids
    /// surprises in downstream chat-template renderers. Falls back to
    /// `JSONCanonicalization.normalizeObject` on the extremely unlikely
    /// serialisation failure so callers never see the raw unsorted input
    /// — preserving the determinism guarantee documented in
    /// `docs/JSON_DETERMINISM.md`.
    fileprivate static func canonicalize(_ value: [String: any Sendable]) -> [String: any Sendable]? {
        if JSONSerialization.isValidJSONObject(value),
            let data = try? JSONSerialization.data(withJSONObject: value, options: .osaurusCanonical),
            let reparsed = try? JSONSerialization.jsonObject(with: data, options: []) as? [String: any Sendable]
        {
            return reparsed
        }
        return JSONCanonicalization.normalizeObject(value)
    }
}
