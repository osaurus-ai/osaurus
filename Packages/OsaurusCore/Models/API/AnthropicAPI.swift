//
//  AnthropicAPI.swift
//  osaurus
//
//  Anthropic Messages API compatible request/response models for SDK-compatible clients.
//

import Foundation

// MARK: - Request Models

/// Anthropic Messages API request
struct AnthropicMessagesRequest: Codable, Sendable {
    let model: String
    let max_tokens: Int
    let system: AnthropicSystemContent?
    let messages: [AnthropicMessage]
    let stream: Bool?
    let temperature: Double?
    let top_p: Double?
    let top_k: Int?
    let stop_sequences: [String]?
    let tools: [AnthropicTool]?
    let tool_choice: AnthropicToolChoice?
    let metadata: AnthropicMetadata?
    /// Top-level automatic prompt caching ("cache_control": {"type": "ephemeral"}).
    /// Anthropic places the cache breakpoint on the last cacheable block and
    /// moves it forward as the conversation grows — cache reads bill at 0.1x
    /// input price. Optional + default nil so the server-side Anthropic-compat
    /// decode path and existing construction sites are unaffected; the
    /// synthesized Codable omits the key when nil.
    var cache_control: AnthropicCacheControl? = nil
    /// Extended thinking (`{"type": "enabled", "budget_tokens": N}` / `{"type": "disabled"}` /
    /// `{"type": "adaptive"}`). `enabled` / `disabled` switch the model's thinking rail the same way
    /// `enable_thinking` does on chat completions; `adaptive` or no field keeps the model default.
    /// With `enabled`, `budget_tokens` becomes the request's thinking budget: local reasoning-tag
    /// models close their think block at that count. The usage block reports whether it applied.
    var thinking: AnthropicThinkingConfig? = nil
    /// `{"effort": "low" | "medium" | "high" | "xhigh" | "max"}` and native structured output
    /// (`format: json_schema`, workflow inference nodes only). Effort lives here, not inside
    /// `thinking`. Omitted when nil so the model applies its own default effort.
    var output_config: AnthropicOutputConfig? = nil
}

/// Anthropic `output_config` request field. Unknown keys are ignored on decode.
struct AnthropicOutputConfig: Codable, Sendable, Equatable {
    var effort: String? = nil
    var format: AnthropicOutputFormat? = nil
}

struct AnthropicOutputFormat: Codable, Sendable, Equatable {
    let type: String
    let schema: JSONValue
}

/// `{"type": "ephemeral", "ttl": "1h"?}` cache-control marker. Only
/// "ephemeral" exists in the API today. `ttl` is omitted for the default
/// 5-minute cache (write billed 1.25x input) and `"1h"` for the one-hour
/// cache (write billed 2x input); both are refreshed on every hit and read
/// at 0.1x. See `AnthropicCacheControl.forConversation(lastMessageRole:)`.
/// Anthropic `thinking` request field.
struct AnthropicThinkingConfig: Codable, Sendable, Equatable {
    let type: String
    var budget_tokens: Int? = nil
    /// `"summarized"` returns readable thinking text; `"omitted"` (the default on
    /// Opus 4.7+ and the 5.x models) returns empty thinking blocks. Invalid with
    /// `disabled` and `between_tools`.
    var display: String? = nil
}

struct AnthropicCacheControl: Codable, Sendable, Equatable {
    let type: String
    var ttl: String? = nil

    static let oneHourTTL = "1h"

    init(type: String = "ephemeral", ttl: String? = nil) {
        self.type = type
        self.ttl = ttl
    }

    /// Pick the TTL from the shape of the request. A trailing `user` turn
    /// means a human is in the loop — the next request may arrive after the
    /// 5-minute window, so the 1h write premium (2x vs 1.25x) is cheap
    /// insurance against re-paying the whole prefix at full price. A trailing
    /// `tool` result is a tight agent loop; the next call lands within
    /// seconds, so the default 5m cache is the cheaper write. Mirrors the
    /// Osaurus Router's server-side rule so BYOK and hosted turns behave alike.
    static func forConversation(lastMessageRole: String?) -> AnthropicCacheControl {
        switch lastMessageRole {
        case "tool":
            return AnthropicCacheControl()
        default:
            return AnthropicCacheControl(ttl: oneHourTTL)
        }
    }
}

/// System content can be a string or array of content blocks
enum AnthropicSystemContent: Codable, Sendable {
    case text(String)
    case blocks([AnthropicContentBlock])

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let text = try? container.decode(String.self) {
            self = .text(text)
        } else if let blocks = try? container.decode([AnthropicContentBlock].self) {
            self = .blocks(blocks)
        } else {
            throw DecodingError.typeMismatch(
                AnthropicSystemContent.self,
                DecodingError.Context(
                    codingPath: decoder.codingPath,
                    debugDescription: "Expected String or [AnthropicContentBlock]"
                )
            )
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .text(let text):
            try container.encode(text)
        case .blocks(let blocks):
            try container.encode(blocks)
        }
    }

    /// Extract plain text from system content
    var plainText: String {
        switch self {
        case .text(let text):
            return text
        case .blocks(let blocks):
            return blocks.compactMap { block in
                if case .text(let textBlock) = block {
                    return textBlock.text
                }
                return nil
            }.joined(separator: "\n")
        }
    }
}

/// Anthropic message in conversation
struct AnthropicMessage: Codable, Sendable {
    let role: String  // "user" or "assistant"
    let content: AnthropicMessageContent
}

/// Message content can be a string or array of content blocks
enum AnthropicMessageContent: Codable, Sendable {
    case text(String)
    case blocks([AnthropicContentBlock])

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let text = try? container.decode(String.self) {
            self = .text(text)
        } else if let blocks = try? container.decode([AnthropicContentBlock].self) {
            self = .blocks(blocks)
        } else {
            throw DecodingError.typeMismatch(
                AnthropicMessageContent.self,
                DecodingError.Context(
                    codingPath: decoder.codingPath,
                    debugDescription: "Expected String or [AnthropicContentBlock]"
                )
            )
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .text(let text):
            try container.encode(text)
        case .blocks(let blocks):
            try container.encode(blocks)
        }
    }

    /// Extract plain text from message content
    var plainText: String {
        switch self {
        case .text(let text):
            return text
        case .blocks(let blocks):
            return blocks.compactMap { block in
                if case .text(let textBlock) = block {
                    return textBlock.text
                }
                return nil
            }.joined(separator: "\n")
        }
    }

    /// Get all content blocks
    var blocks: [AnthropicContentBlock] {
        switch self {
        case .text(let text):
            return [.text(AnthropicTextBlock(text: text))]
        case .blocks(let blocks):
            return blocks
        }
    }
}

/// Content block types
enum AnthropicContentBlock: Codable, Sendable {
    case text(AnthropicTextBlock)
    case image(AnthropicImageBlock)
    case toolUse(AnthropicToolUseBlock)
    case toolResult(AnthropicToolResultBlock)
    case thinking(AnthropicThinkingBlock)
    case redactedThinking(AnthropicRedactedThinkingBlock)

    private enum CodingKeys: String, CodingKey {
        case type
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let type = try container.decode(String.self, forKey: .type)

        switch type {
        case "text":
            self = .text(try AnthropicTextBlock(from: decoder))
        case "image":
            self = .image(try AnthropicImageBlock(from: decoder))
        case "tool_use":
            self = .toolUse(try AnthropicToolUseBlock(from: decoder))
        case "tool_result":
            self = .toolResult(try AnthropicToolResultBlock(from: decoder))
        case "thinking":
            self = .thinking(try AnthropicThinkingBlock(from: decoder))
        case "redacted_thinking":
            self = .redactedThinking(try AnthropicRedactedThinkingBlock(from: decoder))
        default:
            throw DecodingError.dataCorruptedError(
                forKey: .type,
                in: container,
                debugDescription: "Unknown content block type: \(type)"
            )
        }
    }

    func encode(to encoder: Encoder) throws {
        switch self {
        case .text(let block):
            try block.encode(to: encoder)
        case .image(let block):
            try block.encode(to: encoder)
        case .toolUse(let block):
            try block.encode(to: encoder)
        case .toolResult(let block):
            try block.encode(to: encoder)
        case .thinking(let block):
            try block.encode(to: encoder)
        case .redactedThinking(let block):
            try block.encode(to: encoder)
        }
    }
}

struct AnthropicThinkingBlock: Codable, Sendable {
    let type: String
    let thinking: String
    let signature: String?
    let originalJSON: JSONValue?
    private enum CodingKeys: String, CodingKey { case type, thinking, signature }
    init(thinking: String, signature: String? = nil) {
        type = "thinking"; self.thinking = thinking; self.signature = signature; originalJSON = nil
    }
    init(from decoder: Decoder) throws {
        originalJSON = try JSONValue(from: decoder)
        let values = try decoder.container(keyedBy: CodingKeys.self)
        type = try values.decode(String.self, forKey: .type)
        thinking = try values.decode(String.self, forKey: .thinking)
        signature = try values.decodeIfPresent(String.self, forKey: .signature)
    }
    var jsonValue: JSONValue {
        if let originalJSON { return originalJSON }
        var fields: [String: JSONValue] = ["type": .string(type), "thinking": .string(thinking)]
        if let signature { fields["signature"] = .string(signature) }
        return .object(fields)
    }
    func encode(to encoder: Encoder) throws { try jsonValue.encode(to: encoder) }
}

struct AnthropicRedactedThinkingBlock: Codable, Sendable {
    let type: String
    let data: String
    let originalJSON: JSONValue?
    private enum CodingKeys: String, CodingKey { case type, data }
    init(from decoder: Decoder) throws {
        originalJSON = try JSONValue(from: decoder)
        let values = try decoder.container(keyedBy: CodingKeys.self)
        type = try values.decode(String.self, forKey: .type)
        data = try values.decode(String.self, forKey: .data)
    }
    var jsonValue: JSONValue { originalJSON ?? .object(["type": .string(type), "data": .string(data)]) }
    func encode(to encoder: Encoder) throws { try jsonValue.encode(to: encoder) }
}

/// Text content block
struct AnthropicTextBlock: Codable, Sendable {
    let type: String
    let text: String

    init(text: String) {
        self.type = "text"
        self.text = text
    }

    private enum CodingKeys: String, CodingKey {
        case type, text
    }
}

/// Image content block
struct AnthropicImageBlock: Codable, Sendable {
    let type: String
    let source: AnthropicImageSource

    struct AnthropicImageSource: Codable, Sendable {
        let type: String  // "base64" or "url"
        let media_type: String?  // e.g., "image/png"
        let data: String?  // base64 data
        let url: String?  // URL if type is "url"
    }
}

/// Tool use content block (assistant requesting tool invocation)
struct AnthropicToolUseBlock: Codable, Sendable {
    let type: String
    let id: String
    let name: String
    let input: [String: AnyCodableValue]

    init(id: String, name: String, input: [String: AnyCodableValue]) {
        self.type = "tool_use"
        self.id = id
        self.name = name
        self.input = input
    }

    private enum CodingKeys: String, CodingKey {
        case type, id, name, input
    }
}

/// Tool result content block (user providing tool output)
struct AnthropicToolResultBlock: Codable, Sendable {
    let type: String
    let tool_use_id: String
    let content: AnthropicToolResultContent?
    let is_error: Bool?
}

/// Tool result content can be a string or array of content blocks
enum AnthropicToolResultContent: Codable, Sendable {
    case text(String)
    case blocks([AnthropicContentBlock])

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let text = try? container.decode(String.self) {
            self = .text(text)
        } else if let blocks = try? container.decode([AnthropicContentBlock].self) {
            self = .blocks(blocks)
        } else {
            throw DecodingError.typeMismatch(
                AnthropicToolResultContent.self,
                DecodingError.Context(
                    codingPath: decoder.codingPath,
                    debugDescription: "Expected String or [AnthropicContentBlock]"
                )
            )
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .text(let text):
            try container.encode(text)
        case .blocks(let blocks):
            try container.encode(blocks)
        }
    }

    var plainText: String {
        switch self {
        case .text(let text):
            return text
        case .blocks(let blocks):
            return blocks.compactMap { block in
                if case .text(let textBlock) = block {
                    return textBlock.text
                }
                return nil
            }.joined(separator: "\n")
        }
    }
}

/// Tool definition
struct AnthropicTool: Codable, Sendable {
    let name: String
    let description: String?
    let input_schema: JSONValue?
    /// Anthropic's GA per-tool opt-in for streaming argument values as they
    /// are generated instead of buffering each complete value server-side.
    let eager_input_streaming: Bool?
}

/// Tool choice specification
enum AnthropicToolChoice: Codable, Sendable {
    case auto
    case any
    case none
    case tool(name: String)

    private enum CodingKeys: String, CodingKey {
        case type, name
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let type = try container.decode(String.self, forKey: .type)
        switch type {
        case "auto":
            self = .auto
        case "any":
            self = .any
        case "none":
            self = .none
        case "tool":
            let name = try container.decode(String.self, forKey: .name)
            self = .tool(name: name)
        default:
            self = .auto
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .auto:
            try container.encode("auto", forKey: .type)
        case .any:
            try container.encode("any", forKey: .type)
        case .none:
            try container.encode("none", forKey: .type)
        case .tool(let name):
            try container.encode("tool", forKey: .type)
            try container.encode(name, forKey: .name)
        }
    }
}

/// Request metadata
struct AnthropicMetadata: Codable, Sendable {
    let user_id: String?
}

// MARK: - Response Models

/// Anthropic Messages API response (non-streaming)
struct AnthropicMessagesResponse: Codable, Sendable {
    let id: String
    let type: String
    let role: String
    let content: [AnthropicResponseContentBlock]
    let model: String
    let stop_reason: String?
    let stop_sequence: String?
    let usage: AnthropicUsage

    init(
        id: String,
        model: String,
        content: [AnthropicResponseContentBlock],
        stopReason: String?,
        usage: AnthropicUsage
    ) {
        self.id = id
        self.type = "message"
        self.role = "assistant"
        self.content = content
        self.model = model
        self.stop_reason = stopReason
        self.stop_sequence = nil
        self.usage = usage
    }
}

/// Response content block (simplified for encoding)
enum AnthropicResponseContentBlock: Codable, Sendable {
    case text(type: String, text: String)
    case toolUse(type: String, id: String, name: String, input: [String: AnyCodableValue])
    case thinking(AnthropicThinkingBlock)
    case redactedThinking(AnthropicRedactedThinkingBlock)

    private enum CodingKeys: String, CodingKey {
        case type, text, id, name, input
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let type = try container.decode(String.self, forKey: .type)
        switch type {
        case "text":
            let text = try container.decode(String.self, forKey: .text)
            self = .text(type: type, text: text)
        case "tool_use":
            let id = try container.decode(String.self, forKey: .id)
            let name = try container.decode(String.self, forKey: .name)
            let input = try container.decode([String: AnyCodableValue].self, forKey: .input)
            self = .toolUse(type: type, id: id, name: name, input: input)
        case "thinking":
            self = .thinking(try AnthropicThinkingBlock(from: decoder))
        case "redacted_thinking":
            self = .redactedThinking(try AnthropicRedactedThinkingBlock(from: decoder))
        default:
            throw DecodingError.dataCorruptedError(
                forKey: .type,
                in: container,
                debugDescription: "Unknown response content block type: \(type)"
            )
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .text(let type, let text):
            try container.encode(type, forKey: .type)
            try container.encode(text, forKey: .text)
        case .toolUse(let type, let id, let name, let input):
            try container.encode(type, forKey: .type)
            try container.encode(id, forKey: .id)
            try container.encode(name, forKey: .name)
            try container.encode(input, forKey: .input)
        case .thinking(let block):
            try block.encode(to: encoder)
        case .redactedThinking(let block):
            try block.encode(to: encoder)
        }
    }

    static func textBlock(_ text: String) -> AnthropicResponseContentBlock {
        .text(type: "text", text: text)
    }

    static func toolUseBlock(id: String, name: String, input: [String: AnyCodableValue])
        -> AnthropicResponseContentBlock
    {
        .toolUse(type: "tool_use", id: id, name: name, input: input)
    }
}

/// Token usage information
struct AnthropicUsage: Codable, Sendable {
    let input_tokens: Int
    let output_tokens: Int
    /// Prompt-caching split reported by Anthropic when `cache_control` is in
    /// play: tokens written to the cache this request (billed 1.25x) and
    /// tokens read from it (billed 0.1x). Optional — absent on the
    /// server-side compat writer and on providers that don't cache.
    var cache_creation_input_tokens: Int? = nil
    var cache_read_input_tokens: Int? = nil
    /// Osaurus extension, present only when the request set
    /// `thinking.budget_tokens`: whether the local runtime armed the cap.
    var reasoning_budget: ReasoningBudgetReport? = nil

    init(inputTokens: Int, outputTokens: Int) {
        self.input_tokens = inputTokens
        self.output_tokens = outputTokens
    }

    /// Usage from an OpenAI-style split, where `prompt_tokens` includes the
    /// prefix-cache hit (`cached_tokens`, e.g. a local model's restored
    /// prompt prefix). Anthropic reports cache reads separately: total input
    /// is `input_tokens + cache_creation_input_tokens + cache_read_input_tokens`,
    /// so the cached part moves out of `input_tokens` into
    /// `cache_read_input_tokens` (omitted when nothing was cached).
    init(promptTokens: Int, outputTokens: Int, cachedPromptTokens: Int?) {
        let split = Self.split(promptTokens: promptTokens, cachedPromptTokens: cachedPromptTokens)
        self.init(inputTokens: split.input, outputTokens: outputTokens)
        self.cache_read_input_tokens = split.cacheRead
    }

    static func split(promptTokens: Int, cachedPromptTokens: Int?) -> (input: Int, cacheRead: Int?) {
        let prompt = max(0, promptTokens)
        let cached = min(max(0, cachedPromptTokens ?? 0), prompt)
        return (prompt - cached, cached > 0 ? cached : nil)
    }
}

/// Anthropic error response
struct AnthropicError: Codable, Sendable {
    let type: String
    let error: AnthropicErrorDetail

    init(type: String = "error", message: String, errorType: String = "invalid_request_error") {
        self.type = type
        self.error = AnthropicErrorDetail(type: errorType, message: message)
    }

    struct AnthropicErrorDetail: Codable, Sendable {
        let type: String
        let message: String
    }
}

// MARK: - Streaming Event Models

/// Base streaming event
protocol AnthropicStreamEvent: Codable, Sendable {
    var type: String { get }
}

/// message_start event
struct MessageStartEvent: Codable, Sendable {
    let type: String
    let message: MessageStartPayload

    struct MessageStartPayload: Codable, Sendable {
        let id: String
        let type: String
        let role: String
        let content: [AnthropicResponseContentBlock]
        let model: String
        let stop_reason: String?
        let stop_sequence: String?
        let usage: AnthropicUsage
    }

    init(id: String, model: String, inputTokens: Int) {
        self.type = "message_start"
        self.message = MessageStartPayload(
            id: id,
            type: "message",
            role: "assistant",
            content: [],
            model: model,
            stop_reason: nil,
            stop_sequence: nil,
            usage: AnthropicUsage(inputTokens: inputTokens, outputTokens: 0)
        )
    }
}

/// content_block_start event
struct ContentBlockStartEvent: Codable, Sendable {
    let type: String
    let index: Int
    let content_block: ContentBlockStart

    enum ContentBlockStart: Codable, Sendable {
        case text(TextBlockStart)
        case toolUse(ToolUseBlockStart)
        case thinking(ThinkingBlockStart)

        struct TextBlockStart: Codable, Sendable {
            let type: String
            let text: String

            init() {
                self.type = "text"
                self.text = ""
            }
        }

        struct ToolUseBlockStart: Codable, Sendable {
            let type: String
            let id: String
            let name: String
            let input: [String: AnyCodableValue]

            init(id: String, name: String, input: [String: AnyCodableValue] = [:]) {
                self.type = "tool_use"
                self.id = id
                self.name = name
                self.input = input
            }
        }

        /// Anthropic extended-thinking content block start. The block opens
        /// empty and is filled by subsequent `thinking_delta` events.
        struct ThinkingBlockStart: Codable, Sendable {
            let type: String
            let thinking: String

            init() {
                self.type = "thinking"
                self.thinking = ""
            }
        }

        private enum CodingKeys: String, CodingKey {
            case type, text, id, name, input, thinking
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            let type = try container.decode(String.self, forKey: .type)
            switch type {
            case "text":
                self = .text(TextBlockStart())
            case "tool_use":
                let id = try container.decode(String.self, forKey: .id)
                let name = try container.decode(String.self, forKey: .name)
                let input =
                    try container.decodeIfPresent(
                        [String: AnyCodableValue].self,
                        forKey: .input
                    ) ?? [:]
                self = .toolUse(ToolUseBlockStart(id: id, name: name, input: input))
            case "thinking":
                self = .thinking(ThinkingBlockStart())
            default:
                self = .text(TextBlockStart())
            }
        }

        func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            switch self {
            case .text(let block):
                try container.encode(block.type, forKey: .type)
                try container.encode(block.text, forKey: .text)
            case .toolUse(let block):
                try container.encode(block.type, forKey: .type)
                try container.encode(block.id, forKey: .id)
                try container.encode(block.name, forKey: .name)
                try container.encode(block.input, forKey: .input)
            case .thinking(let block):
                try container.encode(block.type, forKey: .type)
                try container.encode(block.thinking, forKey: .thinking)
            }
        }
    }

    init(index: Int, textBlock: Bool = true) {
        self.type = "content_block_start"
        self.index = index
        self.content_block = .text(ContentBlockStart.TextBlockStart())
    }

    init(index: Int, toolId: String, toolName: String) {
        self.type = "content_block_start"
        self.index = index
        self.content_block = .toolUse(ContentBlockStart.ToolUseBlockStart(id: toolId, name: toolName))
    }

    /// Initializer for Anthropic extended-thinking content blocks.
    init(thinkingBlockAt index: Int) {
        self.type = "content_block_start"
        self.index = index
        self.content_block = .thinking(ContentBlockStart.ThinkingBlockStart())
    }
}

/// content_block_delta event
struct ContentBlockDeltaEvent: Codable, Sendable {
    let type: String
    let index: Int
    let delta: ContentBlockDelta

    enum ContentBlockDelta: Codable, Sendable {
        case textDelta(TextDelta)
        case inputJsonDelta(InputJsonDelta)
        case thinkingDelta(ThinkingDelta)
        case signatureDelta(SignatureDelta)
        case opaque(JSONValue)

        struct TextDelta: Codable, Sendable {
            let type: String
            let text: String

            init(text: String) {
                self.type = "text_delta"
                self.text = text
            }
        }

        struct InputJsonDelta: Codable, Sendable {
            let type: String
            let partial_json: String

            init(partialJson: String) {
                self.type = "input_json_delta"
                self.partial_json = partialJson
            }
        }

        /// Anthropic extended-thinking incremental delta — appended to the
        /// currently-open `thinking` content block.
        struct ThinkingDelta: Codable, Sendable {
            let type: String
            let thinking: String

            init(thinking: String) {
                self.type = "thinking_delta"
                self.thinking = thinking
            }
        }

        struct SignatureDelta: Codable, Sendable {
            let type: String
            let signature: String
            init(signature: String) { type = "signature_delta"; self.signature = signature }
        }

        private enum CodingKeys: String, CodingKey {
            case type, text, partial_json, thinking, signature
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            let type = try container.decode(String.self, forKey: .type)
            switch type {
            case "text_delta":
                let text = try container.decode(String.self, forKey: .text)
                self = .textDelta(TextDelta(text: text))
            case "input_json_delta":
                let json = try container.decode(String.self, forKey: .partial_json)
                self = .inputJsonDelta(InputJsonDelta(partialJson: json))
            case "thinking_delta":
                let thinking = try container.decode(String.self, forKey: .thinking)
                self = .thinkingDelta(ThinkingDelta(thinking: thinking))
            case "signature_delta":
                self = .signatureDelta(SignatureDelta(signature: try container.decode(String.self, forKey: .signature)))
            default:
                self = .opaque(try JSONValue(from: decoder))
            }
        }

        func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            switch self {
            case .textDelta(let delta):
                try container.encode(delta.type, forKey: .type)
                try container.encode(delta.text, forKey: .text)
            case .inputJsonDelta(let delta):
                try container.encode(delta.type, forKey: .type)
                try container.encode(delta.partial_json, forKey: .partial_json)
            case .thinkingDelta(let delta):
                try container.encode(delta.type, forKey: .type)
                try container.encode(delta.thinking, forKey: .thinking)
            case .signatureDelta(let delta):
                try container.encode(delta.type, forKey: .type)
                try container.encode(delta.signature, forKey: .signature)
            case .opaque(let value):
                try value.encode(to: encoder)
            }
        }
    }

    init(index: Int, text: String) {
        self.type = "content_block_delta"
        self.index = index
        self.delta = .textDelta(ContentBlockDelta.TextDelta(text: text))
    }

    init(index: Int, partialJson: String) {
        self.type = "content_block_delta"
        self.index = index
        self.delta = .inputJsonDelta(ContentBlockDelta.InputJsonDelta(partialJson: partialJson))
    }

    /// Initializer for Anthropic extended-thinking deltas. Pairs with
    /// `ContentBlockStartEvent(thinkingBlockAt:)`.
    init(thinkingAt index: Int, text: String) {
        self.type = "content_block_delta"
        self.index = index
        self.delta = .thinkingDelta(ContentBlockDelta.ThinkingDelta(thinking: text))
    }
    init(signatureAt index: Int, signature: String) {
        type = "content_block_delta"
        self.index = index
        delta = .signatureDelta(.init(signature: signature))
    }

}

/// content_block_stop event
struct ContentBlockStopEvent: Codable, Sendable {
    let type: String
    let index: Int

    init(index: Int) {
        self.type = "content_block_stop"
        self.index = index
    }
}

/// message_delta event
struct MessageDeltaEvent: Codable, Sendable {
    let type: String
    let delta: MessageDelta
    let usage: MessageDeltaUsage

    struct MessageDelta: Codable, Sendable {
        let stop_reason: String?
        let stop_sequence: String?
    }

    struct MessageDeltaUsage: Codable, Sendable {
        let output_tokens: Int
        let input_tokens: Int?
        var cache_read_input_tokens: Int? = nil
        var reasoning_budget: ReasoningBudgetReport? = nil
    }

    init(
        stopReason: String?, outputTokens: Int, inputTokens: Int? = nil, cacheReadInputTokens: Int? = nil,
        reasoningBudget: ReasoningBudgetReport? = nil
    ) {
        self.type = "message_delta"
        self.delta = MessageDelta(stop_reason: stopReason, stop_sequence: nil)
        self.usage = MessageDeltaUsage(
            output_tokens: outputTokens, input_tokens: inputTokens,
            cache_read_input_tokens: cacheReadInputTokens, reasoning_budget: reasoningBudget)
    }
}

/// message_stop event
struct MessageStopEvent: Codable, Sendable {
    let type: String

    init() {
        self.type = "message_stop"
    }
}

/// ping event (for keep-alive)
struct PingEvent: Codable, Sendable {
    let type: String

    init() {
        self.type = "ping"
    }
}

// MARK: - Helper: Generic Codable Value

/// A type-erased codable value for handling arbitrary JSON
struct AnyCodableValue: Codable, @unchecked Sendable {
    let value: Any

    init(_ value: Any) {
        self.value = value
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            value = NSNull()
        } else if let bool = try? container.decode(Bool.self) {
            value = bool
        } else if let int = try? container.decode(Int.self) {
            value = int
        } else if let double = try? container.decode(Double.self) {
            value = double
        } else if let string = try? container.decode(String.self) {
            value = string
        } else if let array = try? container.decode([AnyCodableValue].self) {
            value = array.map { $0.value }
        } else if let dict = try? container.decode([String: AnyCodableValue].self) {
            value = dict.mapValues { $0.value }
        } else {
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Unable to decode value"
            )
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch value {
        case is NSNull:
            try container.encodeNil()
        case let bool as Bool:
            try container.encode(bool)
        case let int as Int:
            try container.encode(int)
        case let double as Double:
            try container.encode(double)
        case let string as String:
            try container.encode(string)
        case let array as [Any]:
            try container.encode(array.map { AnyCodableValue($0) })
        case let dict as [String: Any]:
            try container.encode(dict.mapValues { AnyCodableValue($0) })
        default:
            try container.encodeNil()
        }
    }
}

// MARK: - Conversion Helpers

extension AnthropicMessagesRequest {
    func toResponsesInferenceRequest() throws -> ResponsesInferenceRequest {
        let systemBlocks: [AnthropicContentBlock]
        if let system, case .blocks(let blocks) = system { systemBlocks = blocks } else { systemBlocks = [] }
        let misplaced = systemBlocks + messages.filter { $0.role != "assistant" }.flatMap { $0.content.blocks }
        guard !misplaced.contains(where: {
            switch $0 { case .thinking, .redactedThinking: return true; default: return false }
        }) else {
            throw NSError(domain: "OsaurusAnthropicRequest", code: 400,
                userInfo: [NSLocalizedDescriptionKey: "Thinking blocks must belong to an assistant message."])
        }
        if thinking?.type == "enabled", let budget = thinking?.budget_tokens, budget <= 0 {
            throw NSError(domain: "OsaurusAnthropicRequest", code: 400,
                userInfo: [NSLocalizedDescriptionKey: "thinking.budget_tokens must be a positive integer."])
        }
        return ResponsesInferenceRequest(chatCompletion: toChatCompletionRequest())
    }

    /// Convert Anthropic request to OpenAI-compatible ChatCompletionRequest
    func toChatCompletionRequest() -> ChatCompletionRequest {
        var openAIMessages: [ChatMessage] = []

        // Add system message if present
        if let system = system {
            openAIMessages.append(ChatMessage(role: "system", content: system.plainText))
        }

        // Convert messages
        for msg in messages {
            switch msg.role {
            case "user":
                // Check for tool_result blocks
                let blocks = msg.content.blocks
                for block in blocks {
                    if case .toolResult(let result) = block {
                        let content = result.content?.plainText ?? ""
                        openAIMessages.append(
                            ChatMessage(
                                role: "tool",
                                content: content,
                                tool_calls: nil,
                                tool_call_id: result.tool_use_id
                            )
                        )
                    }
                }
                let userVisibleParts = msg.content.chatMessageParts
                if !userVisibleParts.isEmpty {
                    let plainText = msg.content.plainText
                    openAIMessages.append(
                        ChatMessage(
                            role: "user",
                            content: plainText.isEmpty ? nil : plainText,
                            contentParts: userVisibleParts
                        )
                    )
                }
            case "assistant":
                // Check for tool_use blocks
                let blocks = msg.content.blocks
                var toolCalls: [ToolCall] = []
                var textContent = ""
                var reasoning = ""
                var thinkingBlocks: [JSONValue] = []

                for block in blocks {
                    switch block {
                    case .text(let textBlock):
                        textContent += textBlock.text
                    case .thinking(let value):
                        reasoning += value.thinking
                        thinkingBlocks.append(value.jsonValue)
                    case .redactedThinking(let value):
                        thinkingBlocks.append(value.jsonValue)
                    case .toolUse(let toolUse):
                        // Sorted keys: replayed into next-turn
                        // `tool_calls[].function.arguments`. See
                        // `JSONDeterminism.swift`.
                        let argsData =
                            try? JSONSerialization.data(
                                withJSONObject: toolUse.input.mapValues { $0.value },
                                options: .osaurusCanonical
                            )
                        let argsString = argsData.flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
                        toolCalls.append(
                            ToolCall(
                                id: toolUse.id,
                                type: "function",
                                function: ToolCallFunction(name: toolUse.name, arguments: argsString)
                            )
                        )
                    default:
                        break
                    }
                }

                openAIMessages.append(ChatMessage(role: "assistant", content: textContent.isEmpty ? nil : textContent,
                    tool_calls: toolCalls.isEmpty ? nil : toolCalls, tool_call_id: nil,
                    reasoning_content: reasoning.isEmpty ? nil : reasoning,
                    anthropic_thinking_blocks: thinkingBlocks.isEmpty ? nil : thinkingBlocks))
            default:
                openAIMessages.append(ChatMessage(role: msg.role, content: msg.content.plainText))
            }
        }

        // Convert tools
        var openAITools: [Tool]? = nil
        if let tools = tools {
            openAITools = tools.map { tool in
                Tool(
                    type: "function",
                    function: ToolFunction(
                        name: tool.name,
                        description: tool.description,
                        parameters: tool.input_schema
                    )
                )
            }
        }

        // Convert tool_choice
        var openAIToolChoice: ToolChoiceOption? = nil
        if let choice = tool_choice {
            switch choice {
            case .auto:
                openAIToolChoice = .auto
            case .none:
                openAIToolChoice = ToolChoiceOption.none
            case .any:
                openAIToolChoice = .required
            case .tool(let name):
                openAIToolChoice = .function(
                    ToolChoiceOption.FunctionName(
                        type: "function",
                        function: ToolChoiceOption.Name(name: name)
                    )
                )
            }
        }

        var request = ChatCompletionRequest(
            model: model,
            messages: openAIMessages,
            temperature: temperature.map { Float($0) },
            max_tokens: max_tokens,
            stream: stream,
            top_p: top_p.map { Float($0) },
            frequency_penalty: nil,
            presence_penalty: nil,
            stop: stop_sequences,
            n: nil,
            tools: openAITools,
            tool_choice: openAIToolChoice,
            session_id: nil
        )
        request.top_k = top_k
        let trimmedEffort = output_config?.effort?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let trimmedEffort, !trimmedEffort.isEmpty {
            request.reasoning_effort = trimmedEffort
        }
        if let format = output_config?.format, format.type == "json_schema" {
            request.response_format = ResponseFormat(
                type: "json_schema",
                json_schema: ResponseJSONSchema(name: "output", description: nil, schema: format.schema, strict: true)
            )
        }
        switch thinking?.type {
        case "enabled":
            request.enable_thinking = true
            if let budget = thinking?.budget_tokens, budget > 0 { request.thinking_token_budget = budget }
        case "adaptive":
            request.enable_thinking = (trimmedEffort?.lowercased() == "none") ? false : true
        case "disabled":
            request.enable_thinking = false
        default:
            break
        }
        return request
    }
}

private extension AnthropicMessageContent {
    var chatMessageParts: [MessageContentPart] {
        switch self {
        case .text(let text):
            return [.text(text)]
        case .blocks(let blocks):
            return blocks.compactMap { block in
                switch block {
                case .text(let textBlock):
                    return .text(textBlock.text)
                case .image(let imageBlock):
                    return imageBlock.source.chatImagePart
                case .toolUse, .toolResult, .thinking, .redactedThinking:
                    return nil
                }
            }
        }
    }
}

private extension AnthropicImageBlock.AnthropicImageSource {
    var chatImagePart: MessageContentPart? {
        switch type {
        case "base64":
            guard let data, !data.isEmpty else { return nil }
            let mime = media_type?.trimmingCharacters(in: .whitespacesAndNewlines)
            let normalizedMime = (mime?.isEmpty == false) ? mime! : "image/png"
            return .imageUrl(url: "data:\(normalizedMime);base64,\(data)", detail: nil)
        case "url":
            guard let url, !url.isEmpty else { return nil }
            return .imageUrl(url: url, detail: nil)
        default:
            return nil
        }
    }
}

// MARK: - Models API Response

/// Response from the Anthropic `/v1/models` endpoint
struct AnthropicModelsResponse: Codable, Sendable {
    let data: [AnthropicModelInfo]
    let has_more: Bool
    let first_id: String?
    let last_id: String?
}

/// A single model entry from the Anthropic Models API
struct AnthropicModelInfo: Codable, Sendable {
    let id: String
    let display_name: String
    let created_at: String
    let type: String
    /// Per-model capability contract. Nil when the host (e.g. a proxy) omits
    /// it or publishes a shape this build can't read.
    var capabilities: AnthropicModelCapabilities? = nil
    /// Maximum input context window in tokens.
    var max_input_tokens: Int? = nil
    /// Maximum accepted `max_tokens` value.
    var max_tokens: Int? = nil
    /// `active`, `deprecated`, or `retired`.
    var lifecycle: String? = nil

    private enum CodingKeys: String, CodingKey {
        case id, display_name, created_at, type, capabilities, max_input_tokens, max_tokens, lifecycle
    }

    init(
        id: String,
        display_name: String,
        created_at: String,
        type: String = "model",
        capabilities: AnthropicModelCapabilities? = nil,
        max_input_tokens: Int? = nil,
        max_tokens: Int? = nil,
        lifecycle: String? = nil
    ) {
        self.id = id
        self.display_name = display_name
        self.created_at = created_at
        self.type = type
        self.capabilities = capabilities
        self.max_input_tokens = max_input_tokens
        self.max_tokens = max_tokens
        self.lifecycle = lifecycle
    }

    /// Optional metadata decodes leniently: a malformed capability object
    /// drops that metadata instead of failing the whole model list.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        display_name = try c.decode(String.self, forKey: .display_name)
        created_at = try c.decode(String.self, forKey: .created_at)
        type = try c.decode(String.self, forKey: .type)
        capabilities = try? c.decodeIfPresent(AnthropicModelCapabilities.self, forKey: .capabilities)
        max_input_tokens = (try? c.decodeIfPresent(Int.self, forKey: .max_input_tokens)) ?? nil
        max_tokens = (try? c.decodeIfPresent(Int.self, forKey: .max_tokens)) ?? nil
        lifecycle = (try? c.decodeIfPresent(String.self, forKey: .lifecycle)) ?? nil
    }

    var isDeprecated: Bool { lifecycle?.lowercased() == "deprecated" }
}

/// `{"supported": Bool}` leaf of the Models API capability object.
struct AnthropicCapabilitySupport: Codable, Sendable, Equatable, Hashable {
    var supported: Bool? = nil

    var isSupported: Bool { supported == true }
}

/// The subset of the Models API `capabilities` object Osaurus reads.
struct AnthropicModelCapabilities: Codable, Sendable, Equatable, Hashable {
    struct ThinkingTypes: Codable, Sendable, Equatable, Hashable {
        var adaptive: AnthropicCapabilitySupport? = nil
        var enabled: AnthropicCapabilitySupport? = nil
        var disabled: AnthropicCapabilitySupport? = nil
        var between_tools: AnthropicCapabilitySupport? = nil
    }

    struct Thinking: Codable, Sendable, Equatable, Hashable {
        var supported: Bool? = nil
        var types: ThinkingTypes? = nil
    }

    struct Effort: Codable, Sendable, Equatable, Hashable {
        var supported: Bool? = nil
        var low: AnthropicCapabilitySupport? = nil
        var medium: AnthropicCapabilitySupport? = nil
        var high: AnthropicCapabilitySupport? = nil
        var xhigh: AnthropicCapabilitySupport? = nil
        var max: AnthropicCapabilitySupport? = nil

        /// Supported effort ids, lowest to highest.
        var supportedLevels: [String] {
            guard supported == true else { return [] }
            let ladder: [(String, AnthropicCapabilitySupport?)] = [
                ("low", low), ("medium", medium), ("high", high), ("xhigh", xhigh), ("max", max),
            ]
            return ladder.compactMap { $0.1?.isSupported == true ? $0.0 : nil }
        }
    }

    var thinking: Thinking? = nil
    var effort: Effort? = nil
}
