//
//  OpenResponsesAPI.swift
//  osaurus
//
//  Open Responses API compatible request/response models.
//  Based on the Open Responses specification: https://www.openresponses.org
//

import Foundation

// MARK: - Request Models

/// Reasoning configuration for reasoning models.
public struct OpenResponsesReasoningConfig: Codable, Sendable {
    /// Optional on the wire: the Responses API defaults it server-side, and
    /// real clients rely on that — Codex CLI sends `reasoning: {summary: …}`
    /// with no `effort` for models it has no metadata for. Requiring it
    /// rejected every Codex turn against `/v1/responses` with
    /// "missing required key `effort` at reasoning".
    public let effort: String?
    /// Requests a human-readable reasoning summary, streamed as
    /// `response.reasoning_summary_text.delta` events. Without it the
    /// Responses API returns only the opaque `encrypted_content` blob, so the
    /// UI has no reasoning to display. "auto" lets the server pick the
    /// summary granularity (works without org verification).
    public let summary: String?
    /// Which prior reasoning items the model may use on a follow-up turn.
    /// Osaurus manually replays complete history, so `all_turns` preserves the
    /// same reasoning continuity as the Codex client.
    public let context: String?
    /// OpenRouter-style thinking budget: an explicit ceiling on reasoning
    /// tokens for local reasoning-tag models. Decoded only; OpenAI's
    /// Responses API has no such field, so it is never encoded.
    public let max_tokens: Int?

    public init(effort: String?, summary: String? = nil, context: String? = nil, max_tokens: Int? = nil) {
        self.effort = effort
        self.summary = summary
        self.context = context
        self.max_tokens = max_tokens
    }

    private enum CodingKeys: String, CodingKey {
        case effort, summary, context, max_tokens
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encodeIfPresent(effort, forKey: .effort)
        try container.encodeIfPresent(summary, forKey: .summary)
        try container.encodeIfPresent(context, forKey: .context)
    }
}

/// OpenAI Responses output formatting. This differs from Chat Completions'
/// top-level `response_format`: JSON mode is `text.format` on `/responses`.
public struct OpenResponsesTextConfig: Codable, Sendable {
    public let format: OpenResponsesTextFormat?

    public init(format: OpenResponsesTextFormat?) {
        self.format = format
    }
}

public struct OpenResponsesTextFormat: Codable, Sendable {
    public let type: String
    /// `json_schema` only: schema name, description, body, and strict flag.
    public let name: String?
    public let description: String?
    public let schema: JSONValue?
    public let strict: Bool?

    public init(type: String, name: String? = nil, description: String? = nil,
                schema: JSONValue? = nil, strict: Bool? = nil) {
        self.type = type
        self.name = name
        self.description = description
        self.schema = schema
        self.strict = strict
    }
}

/// Open Responses API create request
public struct OpenResponsesRequest: Codable, Sendable {
    /// Model identifier
    public let model: String
    /// Input content - can be a string or array of input items
    public let input: OpenResponsesInput
    /// Whether to stream the response
    public let stream: Bool?
    /// Available tools for the model to use
    public let tools: [OpenResponsesTool]?
    /// Tool choice configuration
    public let tool_choice: OpenResponsesToolChoice?
    /// Temperature for sampling
    public let temperature: Float?
    /// Maximum tokens to generate
    public let max_output_tokens: Int?
    /// Top-p sampling parameter
    public let top_p: Float?
    /// Instructions/system prompt
    public let instructions: String?
    /// Previous response ID for multi-turn conversations
    public let previous_response_id: String?
    /// Optional metadata
    public let metadata: [String: String]?
    /// Reasoning configuration for reasoning models
    public let reasoning: OpenResponsesReasoningConfig?
    /// Osaurus owns and replays conversation history locally. Disable remote
    /// response-object storage so the wire contract matches that stateless
    /// architecture and encrypted reasoning can be replayed.
    public let store: Bool?
    /// Additional response fields needed for stateless reasoning continuity.
    public let include: [String]?
    /// Whether the provider may issue independent function calls in parallel.
    public let parallel_tool_calls: Bool?
    /// Stable conversation-scoped cache-routing key.
    public let prompt_cache_key: String?
    /// Responses-native output formatting (`text.format`).
    public let text: OpenResponsesTextConfig?
    /// Optional local/OpenAI-compatible extensions; omitted by standard clients.
    public var top_k: Int? = nil
    public var min_p: Float? = nil
    /// Optional extensions for local and compatible Responses endpoints.
    public var seed: Int? = nil
    public var repetition_penalty: Float? = nil
    public var frequency_penalty: Float? = nil
    public var presence_penalty: Float? = nil
    public var enable_thinking: Bool? = nil
    public var chat_template_kwargs: [String: JSONValue]? = nil
}

/// Input can be a string or array of input items
public enum OpenResponsesInput: Codable, Sendable {
    case text(String)
    case items([OpenResponsesInputItem])

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let text = try? container.decode(String.self) {
            self = .text(text)
        } else if let items = try? container.decode([OpenResponsesInputItem].self) {
            self = .items(items)
        } else {
            throw DecodingError.typeMismatch(
                OpenResponsesInput.self,
                DecodingError.Context(
                    codingPath: decoder.codingPath,
                    debugDescription: "Expected String or [OpenResponsesInputItem]"
                )
            )
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .text(let text):
            try container.encode(text)
        case .items(let items):
            try container.encode(items)
        }
    }
}

/// Input item types
public enum OpenResponsesInputItem: Codable, Sendable {
    case message(OpenResponsesMessageItem)
    /// A prior model-issued function call included in input for multi-turn history.
    /// The Responses API requires clients to echo previous `function_call` output items
    /// back as input items alongside the matching `function_call_output` result.
    case functionCall(OpenResponsesFunctionCall)
    case functionCallOutput(OpenResponsesFunctionCallOutputItem)
    /// A prior reasoning item echoed back so a reasoning model can resume its
    /// chain instead of re-deriving it. Carries the opaque `id` +
    /// `encrypted_content` returned with `store:false` +
    /// `include:["reasoning.encrypted_content"]`. Must appear immediately
    /// before the `function_call`(s) it produced.
    case reasoning(OpenResponsesReasoningInputItem)
    /// Provider-native output Item replayed verbatim. Responses is explicitly
    /// item-based, and preserving the original JSON retains assistant `phase`,
    /// item identifiers, and future item fields that ChatMessage cannot model.
    case raw(JSONValue)

    private enum CodingKeys: String, CodingKey {
        case type
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let type: String?
        if container.contains(.type) {
            type = try container.decode(String.self, forKey: .type)
        } else {
            type = nil
        }

        switch type {
        case "message":
            self = .message(try OpenResponsesMessageItem(from: decoder))
        case "function_call":
            self = .functionCall(try OpenResponsesFunctionCall(from: decoder))
        case "function_call_output":
            self = .functionCallOutput(try OpenResponsesFunctionCallOutputItem(from: decoder))
        case "reasoning":
            self = .reasoning(try OpenResponsesReasoningInputItem(from: decoder))
        case nil:
            // OpenAI Responses clients omit this discriminator for plain message input items.
            self = .message(try OpenResponsesMessageItem(from: decoder))
        default:
            self = .raw(try JSONValue(from: decoder))
        }
    }

    public func encode(to encoder: Encoder) throws {
        switch self {
        case .message(let item):
            try item.encode(to: encoder)
        case .functionCall(let item):
            try item.encode(to: encoder)
        case .functionCallOutput(let item):
            try item.encode(to: encoder)
        case .reasoning(let item):
            try item.encode(to: encoder)
        case .raw(let item):
            try item.encode(to: encoder)
        }
    }
}

/// Reasoning item re-emitted as input for multi-turn continuity. The Responses
/// API accepts `{ "type": "reasoning", "id": ..., "summary": [],
/// "encrypted_content": ... }` and matches it to the model's prior turn.
public struct OpenResponsesReasoningInputItem: Codable, Sendable {
    public let type: String
    public let id: String
    public let summary: [OpenResponsesReasoningSummaryText]
    public let encrypted_content: String?
    let originalJSON: JSONValue?

    private enum CodingKeys: String, CodingKey { case type, id, summary, encrypted_content }

    public init(
        id: String,
        encryptedContent: String?,
        summary: [OpenResponsesReasoningSummaryText] = []
    ) {
        self.type = "reasoning"
        self.id = id
        self.summary = summary
        self.encrypted_content = encryptedContent
        self.originalJSON = nil
    }

    public init(from decoder: Decoder) throws {
        originalJSON = try JSONValue(from: decoder)
        let values = try decoder.container(keyedBy: CodingKeys.self)
        type = try values.decode(String.self, forKey: .type)
        id = try values.decode(String.self, forKey: .id)
        summary = try values.decodeIfPresent([OpenResponsesReasoningSummaryText].self, forKey: .summary) ?? []
        encrypted_content = try values.decodeIfPresent(String.self, forKey: .encrypted_content)
    }

    public func encode(to encoder: Encoder) throws {
        if let originalJSON { try originalJSON.encode(to: encoder); return }
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(type, forKey: .type)
        try values.encode(id, forKey: .id)
        try values.encode(summary, forKey: .summary)
        try values.encodeIfPresent(encrypted_content, forKey: .encrypted_content)
    }
}

/// Message input item
public struct OpenResponsesMessageItem: Codable, Sendable {
    public let type: String
    public let role: String
    public let content: OpenResponsesMessageContent
    /// Present when replaying a provider-authored output message.
    public let id: String?
    public let status: OpenResponsesItemStatus?
    /// GPT-5.3 Codex and later distinguish intermediate commentary from the
    /// final answer. OpenAI requires clients to preserve this on follow-ups.
    public let phase: String?
    let originalJSON: JSONValue?

    private enum CodingKeys: String, CodingKey {
        case type
        case role
        case content
        case id
        case status
        case phase
    }

    public init(
        role: String,
        content: OpenResponsesMessageContent,
        id: String? = nil,
        status: OpenResponsesItemStatus? = nil,
        phase: String? = nil
    ) {
        self.type = "message"
        self.role = role
        self.content = content
        self.id = id
        self.status = status
        self.phase = phase
        self.originalJSON = nil
    }

    public init(from decoder: Decoder) throws {
        originalJSON = try JSONValue(from: decoder)
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let decodedType: String
        if container.contains(.type) {
            decodedType = try container.decode(String.self, forKey: .type)
        } else {
            decodedType = "message"
        }
        guard decodedType == "message" else {
            throw DecodingError.dataCorruptedError(
                forKey: .type,
                in: container,
                debugDescription: "Expected message input item type"
            )
        }

        self.type = "message"
        self.role = try container.decode(String.self, forKey: .role)
        self.content = try container.decode(OpenResponsesMessageContent.self, forKey: .content)
        self.id = try container.decodeIfPresent(String.self, forKey: .id)
        self.status = try container.decodeIfPresent(OpenResponsesItemStatus.self, forKey: .status)
        self.phase = try container.decodeIfPresent(String.self, forKey: .phase)
    }

    public func encode(to encoder: Encoder) throws {
        if case .object(var fields) = originalJSON {
            // Easy input messages may omit this discriminator. Normalize
            // that omission while retaining every provider-authored field.
            if fields["type"] == nil { fields["type"] = .string(type) }
            try JSONValue.object(fields).encode(to: encoder)
            return
        }
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(type, forKey: .type)
        try values.encode(role, forKey: .role)
        try values.encode(content, forKey: .content)
        try values.encodeIfPresent(id, forKey: .id)
        try values.encodeIfPresent(status, forKey: .status)
        try values.encodeIfPresent(phase, forKey: .phase)
    }
}

/// Message content can be string or array of content parts
public enum OpenResponsesMessageContent: Codable, Sendable {
    case text(String)
    case parts([OpenResponsesContentPart])

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let text = try? container.decode(String.self) {
            self = .text(text)
        } else if let parts = try? container.decode([OpenResponsesContentPart].self) {
            self = .parts(parts)
        } else {
            throw DecodingError.typeMismatch(
                OpenResponsesMessageContent.self,
                DecodingError.Context(
                    codingPath: decoder.codingPath,
                    debugDescription: "Expected String or [OpenResponsesContentPart]"
                )
            )
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .text(let text):
            try container.encode(text)
        case .parts(let parts):
            try container.encode(parts)
        }
    }

    /// Extract plain text from content
    public var plainText: String {
        switch self {
        case .text(let text):
            return text
        case .parts(let parts):
            return parts.compactMap { part in
                switch part {
                case .inputText(let textPart): return textPart.text
                case .outputText(let textPart): return textPart.text
                case .inputImage: return nil
                }
            }.joined(separator: "\n")
        }
    }
}

/// Content part types
public enum OpenResponsesContentPart: Codable, Sendable {
    case inputText(OpenResponsesInputTextPart)
    case inputImage(OpenResponsesInputImagePart)
    /// A prior assistant message replayed as input. Responses clients echo
    /// the model's own `message` items back verbatim, so their content parts
    /// arrive as `output_text`, not `input_text`. Codex CLI does this on every
    /// resumed thread; rejecting the part failed the whole `input` array.
    /// Kept as its own case so re-encoding preserves the original type.
    case outputText(OpenResponsesOutputText)

    private enum CodingKeys: String, CodingKey {
        case type
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let type = try container.decode(String.self, forKey: .type)

        switch type {
        case "input_text":
            self = .inputText(try OpenResponsesInputTextPart(from: decoder))
        case "input_image":
            self = .inputImage(try OpenResponsesInputImagePart(from: decoder))
        case "output_text":
            self = .outputText(try OpenResponsesOutputText(from: decoder))
        default:
            throw DecodingError.dataCorruptedError(
                forKey: .type,
                in: container,
                debugDescription: "Unknown content part type: \(type)"
            )
        }
    }

    public func encode(to encoder: Encoder) throws {
        switch self {
        case .inputText(let part):
            try part.encode(to: encoder)
        case .inputImage(let part):
            try part.encode(to: encoder)
        case .outputText(let part):
            try part.encode(to: encoder)
        }
    }
}

/// Text content part
public struct OpenResponsesInputTextPart: Codable, Sendable {
    public let type: String
    public let text: String

    public init(text: String) {
        self.type = "input_text"
        self.text = text
    }
}

/// Image content part
public struct OpenResponsesInputImagePart: Codable, Sendable {
    public let type: String
    public let image_url: String?
    public let detail: String?

    public init(imageUrl: String, detail: String? = nil) {
        self.type = "input_image"
        self.image_url = imageUrl
        self.detail = detail
    }
}

extension OpenResponsesMessageContent {
    fileprivate var chatPlainText: String? {
        let text = plainText
        return text.isEmpty ? nil : text
    }

    fileprivate var chatContentParts: [MessageContentPart]? {
        guard case .parts(let parts) = self else { return nil }
        var converted: [MessageContentPart] = []
        var hasMedia = false

        for part in parts {
            switch part {
            case .inputText(let textPart):
                converted.append(.text(textPart.text))
            case .outputText(let textPart):
                converted.append(.text(textPart.text))
            case .inputImage(let imagePart):
                guard let imageURL = imagePart.image_url, !imageURL.isEmpty else {
                    continue
                }
                converted.append(.imageUrl(url: imageURL, detail: imagePart.detail))
                hasMedia = true
            }
        }

        return hasMedia ? converted : nil
    }
}

/// Function call output item (tool result)
public struct OpenResponsesFunctionCallOutputItem: Codable, Sendable {
    public let type: String
    public let call_id: String
    public let output: String
    let originalJSON: JSONValue?
    private enum CodingKeys: String, CodingKey { case type, call_id, output }

    public init(callId: String, output: String) {
        self.type = "function_call_output"
        self.call_id = callId
        self.output = output
        self.originalJSON = nil
    }

    public init(from decoder: Decoder) throws {
        originalJSON = try JSONValue(from: decoder)
        let values = try decoder.container(keyedBy: CodingKeys.self)
        type = try values.decode(String.self, forKey: .type)
        call_id = try values.decode(String.self, forKey: .call_id)
        output = try values.decode(String.self, forKey: .output)
    }

    public func encode(to encoder: Encoder) throws {
        if let originalJSON { try originalJSON.encode(to: encoder); return }
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(type, forKey: .type)
        try values.encode(call_id, forKey: .call_id)
        try values.encode(output, forKey: .output)
    }
}

// MARK: - Tool Definitions

/// Tool definition.
///
/// Function tools are decoded into typed fields. Every other tool type
/// (`custom`, `web_search`, `mcp`, namespace tools, ...) is tolerated on
/// decode and kept verbatim in `raw` so a request carrying them is never
/// rejected outright: Codex and similar Responses clients send hosted tools
/// alongside their function tools even for trivial prompts. Conversion to the
/// internal chat request (`toChatCompletionRequest`) currently drops them;
/// `raw` exists so a Responses-native upstream can forward them later.
public struct OpenResponsesTool: Codable, Sendable {
    public let type: String
    public let name: String?
    public let description: String?
    public let parameters: JSONValue?
    /// Explicitly choose strict or best-effort behavior instead of relying on
    /// provider-side schema normalization.
    public let strict: Bool?
    /// Original JSON object for non-function tools. `nil` for function tools.
    public let raw: JSONValue?

    public var isFunction: Bool { type == "function" }

    public init(name: String, description: String?, parameters: JSONValue?, strict: Bool? = nil) {
        self.type = "function"
        self.name = name
        self.description = description
        self.parameters = parameters
        self.strict = strict
        self.raw = nil
    }

    private enum CodingKeys: String, CodingKey {
        case type, name, description, parameters, strict
    }

    public init(from decoder: Decoder) throws {
        let value = try JSONValue(from: decoder)
        guard case .object(let fields) = value else {
            throw DecodingError.typeMismatch(
                OpenResponsesTool.self,
                DecodingError.Context(
                    codingPath: decoder.codingPath,
                    debugDescription: "Expected a tool object"
                )
            )
        }

        let type: String
        if case .string(let declared) = fields["type"] {
            type = declared
        } else {
            type = "function"
        }
        self.type = type

        if case .string(let name) = fields["name"] {
            self.name = name
        } else {
            self.name = nil
        }
        if case .string(let description) = fields["description"] {
            self.description = description
        } else {
            self.description = nil
        }
        if let parameters = fields["parameters"], parameters != .null {
            self.parameters = parameters
        } else {
            self.parameters = nil
        }
        if case .bool(let strict) = fields["strict"] {
            self.strict = strict
        } else {
            self.strict = nil
        }

        if type == "function" {
            guard let name = self.name, !name.isEmpty else {
                throw DecodingError.keyNotFound(
                    CodingKeys.name,
                    DecodingError.Context(
                        codingPath: decoder.codingPath,
                        debugDescription: "Function tools require a non-empty `name`"
                    )
                )
            }
            self.raw = nil
        } else {
            self.raw = value
        }
    }

    public func encode(to encoder: Encoder) throws {
        if let raw {
            try raw.encode(to: encoder)
            return
        }
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(type, forKey: .type)
        try container.encodeIfPresent(name, forKey: .name)
        try container.encodeIfPresent(description, forKey: .description)
        let parameters =
            parameters?.withEmptyPropertiesIfMissing
            ?? .object(["type": .string("object"), "properties": .object([:])])
        try container.encode(parameters, forKey: .parameters)
        try container.encodeIfPresent(strict, forKey: .strict)
    }
}

/// Tool choice configuration
public enum OpenResponsesToolChoice: Codable, Sendable {
    case auto
    case none
    case required
    case function(name: String)

    private enum CodingKeys: String, CodingKey {
        case type, name
    }

    public init(from decoder: Decoder) throws {
        // Try decoding as string first
        if let container = try? decoder.singleValueContainer(),
            let str = try? container.decode(String.self)
        {
            switch str {
            case "auto": self = .auto
            case "none": self = .none
            case "required": self = .required
            default: self = .auto
            }
            return
        }

        // Try decoding as object
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let type = try container.decode(String.self, forKey: .type)
        switch type {
        case "auto": self = .auto
        case "none": self = .none
        case "required": self = .required
        case "function":
            let name = try container.decode(String.self, forKey: .name)
            self = .function(name: name)
        default:
            self = .auto
        }
    }

    public func encode(to encoder: Encoder) throws {
        switch self {
        case .auto:
            var container = encoder.singleValueContainer()
            try container.encode("auto")
        case .none:
            var container = encoder.singleValueContainer()
            try container.encode("none")
        case .required:
            var container = encoder.singleValueContainer()
            try container.encode("required")
        case .function(let name):
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode("function", forKey: .type)
            try container.encode(name, forKey: .name)
        }
    }
}

// MARK: - Response Models

/// Open Responses API response
public struct OpenResponsesResponse: Codable, Sendable {
    public let id: String
    public let object: String
    public let created_at: Int
    public let status: OpenResponsesStatus
    public let model: String
    public let output: [OpenResponsesOutputItem]
    public let output_text: String?
    public let usage: OpenResponsesUsage?
    public let metadata: [String: String]?
    public let incomplete_details: OpenResponsesIncompleteDetails?
    public var error: OpenResponsesError? = nil
    /// Osaurus extension, present only when the request sent a thinking
    /// budget: `{"reasoning_budget": {"requested_tokens": N, "applied": Bool}}`.
    public var generation_metrics: [String: JSONValue]? = nil

    public init(
        id: String,
        createdAt: Int,
        status: OpenResponsesStatus,
        model: String,
        output: [OpenResponsesOutputItem],
        usage: OpenResponsesUsage?,
        outputText: String? = nil,
        metadata: [String: String]? = nil,
        incompleteReason: String? = nil
    ) {
        self.id = id
        self.object = "response"
        self.created_at = createdAt
        self.status = status
        self.model = model
        self.output = output
        self.output_text = outputText ?? Self.text(from: output)
        self.usage = usage
        self.metadata = metadata
        self.incomplete_details = incompleteReason.map { OpenResponsesIncompleteDetails(reason: $0) }
    }

    private static func text(from output: [OpenResponsesOutputItem]) -> String? {
        let parts = output.flatMap { item -> [String] in
            guard case .message(let message) = item else { return [] }
            return message.content.compactMap { content in
                guard case .outputText(let text) = content else { return nil }
                return text.text
            }
        }
        let joined = parts.joined()
        return joined.isEmpty ? nil : joined
    }
}

public struct OpenResponsesIncompleteDetails: Codable, Sendable {
    public let reason: String
}

/// Response status
public enum OpenResponsesStatus: String, Codable, Sendable {
    case inProgress = "in_progress"
    case completed = "completed"
    case failed = "failed"
    case cancelled = "cancelled"
    case incomplete = "incomplete"
}

/// Output item types
public enum OpenResponsesOutputItem: Codable, Sendable {
    case message(OpenResponsesOutputMessage)
    case functionCall(OpenResponsesFunctionCall)
    case reasoning(OpenResponsesReasoningItem)
    case raw(JSONValue)

    private enum CodingKeys: String, CodingKey {
        case type
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let type = try container.decode(String.self, forKey: .type)

        switch type {
        case "message":
            self = .message(try OpenResponsesOutputMessage(from: decoder))
        case "function_call":
            self = .functionCall(try OpenResponsesFunctionCall(from: decoder))
        case "reasoning":
            self = .reasoning(try OpenResponsesReasoningItem(from: decoder))
        default:
            self = .raw(try JSONValue(from: decoder))
        }
    }

    public func encode(to encoder: Encoder) throws {
        switch self {
        case .message(let item):
            try item.encode(to: encoder)
        case .functionCall(let item):
            try item.encode(to: encoder)
        case .reasoning(let item):
            try item.encode(to: encoder)
        case .raw(let item):
            try item.encode(to: encoder)
        }
    }
}

/// Reasoning output item — opens before the message item and accumulates
/// `summary[i].text` chunks via `response.reasoning_summary_text.delta`.
public struct OpenResponsesReasoningItem: Codable, Sendable {
    public let type: String
    public let id: String
    public let status: OpenResponsesItemStatus
    public let summary: [OpenResponsesReasoningSummaryText]
    public let encrypted_content: String?
    let originalJSON: JSONValue?
    private enum CodingKeys: String, CodingKey { case type, id, status, summary, encrypted_content }

    public init(id: String, status: OpenResponsesItemStatus, summary: [OpenResponsesReasoningSummaryText], encryptedContent: String? = nil) {
        self.type = "reasoning"
        self.id = id
        self.status = status
        self.summary = summary
        self.encrypted_content = encryptedContent
        self.originalJSON = nil
    }

    public init(from decoder: Decoder) throws {
        originalJSON = try JSONValue(from: decoder)
        let values = try decoder.container(keyedBy: CodingKeys.self)
        type = try values.decode(String.self, forKey: .type)
        id = try values.decode(String.self, forKey: .id)
        status = try values.decodeIfPresent(OpenResponsesItemStatus.self, forKey: .status) ?? .completed
        summary = try values.decodeIfPresent([OpenResponsesReasoningSummaryText].self, forKey: .summary) ?? []
        encrypted_content = try values.decodeIfPresent(String.self, forKey: .encrypted_content)
    }

    public func encode(to encoder: Encoder) throws {
        if let originalJSON { try originalJSON.encode(to: encoder); return }
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(type, forKey: .type)
        try values.encode(id, forKey: .id)
        try values.encode(status, forKey: .status)
        try values.encode(summary, forKey: .summary)
        try values.encodeIfPresent(encrypted_content, forKey: .encrypted_content)
    }
}

/// Single piece of a reasoning summary — analogous to `OpenResponsesOutputText`
/// but lives on the reasoning item's `summary` array.
public struct OpenResponsesReasoningSummaryText: Codable, Sendable {
    public let type: String
    public let text: String

    public init(text: String) {
        self.type = "summary_text"
        self.text = text
    }
}

/// Output message item
public struct OpenResponsesOutputMessage: Codable, Sendable {
    public let type: String
    public let id: String
    public let status: OpenResponsesItemStatus
    public let role: String
    public let content: [OpenResponsesOutputContent]
    public let phase: String?
    let originalJSON: JSONValue?
    private enum CodingKeys: String, CodingKey { case type, id, status, role, content, phase }

    public init(id: String, status: OpenResponsesItemStatus, content: [OpenResponsesOutputContent], phase: String? = nil) {
        self.type = "message"
        self.id = id
        self.status = status
        self.role = "assistant"
        self.content = content
        self.phase = phase
        self.originalJSON = nil
    }

    public init(from decoder: Decoder) throws {
        originalJSON = try JSONValue(from: decoder)
        let values = try decoder.container(keyedBy: CodingKeys.self)
        type = try values.decode(String.self, forKey: .type)
        id = try values.decode(String.self, forKey: .id)
        status = try values.decode(OpenResponsesItemStatus.self, forKey: .status)
        role = try values.decode(String.self, forKey: .role)
        content = try values.decode([OpenResponsesOutputContent].self, forKey: .content)
        phase = try values.decodeIfPresent(String.self, forKey: .phase)
    }

    public func encode(to encoder: Encoder) throws {
        if let originalJSON { try originalJSON.encode(to: encoder); return }
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(type, forKey: .type)
        try values.encode(id, forKey: .id)
        try values.encode(status, forKey: .status)
        try values.encode(role, forKey: .role)
        try values.encode(content, forKey: .content)
        try values.encodeIfPresent(phase, forKey: .phase)
    }
}

/// Item status
public enum OpenResponsesItemStatus: String, Codable, Sendable {
    case inProgress = "in_progress"
    case completed = "completed"
    case incomplete = "incomplete"
}

/// Output content types
public enum OpenResponsesOutputContent: Codable, Sendable {
    case outputText(OpenResponsesOutputText)
    case refusal(OpenResponsesRefusal)

    private enum CodingKeys: String, CodingKey {
        case type
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let type = try container.decode(String.self, forKey: .type)

        switch type {
        case "output_text":
            self = .outputText(try OpenResponsesOutputText(from: decoder))
        case "refusal":
            self = .refusal(try OpenResponsesRefusal(from: decoder))
        default:
            throw DecodingError.dataCorruptedError(
                forKey: .type,
                in: container,
                debugDescription: "Unknown output content type: \(type)"
            )
        }
    }

    public func encode(to encoder: Encoder) throws {
        switch self {
        case .outputText(let content):
            try content.encode(to: encoder)
        case .refusal(let content):
            try content.encode(to: encoder)
        }
    }
}

/// Output text content
public struct OpenResponsesOutputText: Codable, Sendable {
    public let type: String
    public let text: String

    public init(text: String) {
        self.type = "output_text"
        self.text = text
    }
}

/// A model safety refusal is content, not a transport decode failure.
public struct OpenResponsesRefusal: Codable, Sendable {
    public let type: String
    public let refusal: String

    public init(refusal: String) {
        self.type = "refusal"
        self.refusal = refusal
    }
}

/// Function call output item
public struct OpenResponsesFunctionCall: Codable, Sendable {
    public let type: String
    public let id: String
    /// Always set on items Osaurus emits. Optional on decode because the
    /// Responses API makes it optional on *input* items, and Codex CLI echoes
    /// prior `function_call`s back without it — requiring it failed every
    /// Codex follow-up turn after a tool call ("wrong type at input").
    public let status: OpenResponsesItemStatus?
    public let call_id: String
    public let name: String
    public let arguments: String
    let originalJSON: JSONValue?
    private enum CodingKeys: String, CodingKey { case type, id, status, call_id, name, arguments }

    public init(id: String, status: OpenResponsesItemStatus?, callId: String, name: String, arguments: String) {
        self.type = "function_call"
        self.id = id
        self.status = status
        self.call_id = callId
        self.name = name
        self.arguments = arguments
        self.originalJSON = nil
    }

    public init(from decoder: Decoder) throws {
        originalJSON = try JSONValue(from: decoder)
        let values = try decoder.container(keyedBy: CodingKeys.self)
        type = try values.decode(String.self, forKey: .type)
        id = try values.decode(String.self, forKey: .id)
        status = try values.decodeIfPresent(OpenResponsesItemStatus.self, forKey: .status)
        call_id = try values.decode(String.self, forKey: .call_id)
        name = try values.decode(String.self, forKey: .name)
        arguments = try values.decode(String.self, forKey: .arguments)
    }

    public func encode(to encoder: Encoder) throws {
        if let originalJSON { try originalJSON.encode(to: encoder); return }
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(type, forKey: .type)
        try values.encode(id, forKey: .id)
        try values.encodeIfPresent(status, forKey: .status)
        try values.encode(call_id, forKey: .call_id)
        try values.encode(name, forKey: .name)
        try values.encode(arguments, forKey: .arguments)
    }
}

/// Token usage information
public struct OpenResponsesUsage: Codable, Sendable {
    public let input_tokens: Int
    public let output_tokens: Int
    public let total_tokens: Int

    /// Optional measured runtime decode rate; absent when upstream did not report one.
    public let tokens_per_second: Double?
    public let input_tokens_details: InputTokenDetails?
    public let output_tokens_details: OutputTokenDetails?
    public struct InputTokenDetails: Codable, Sendable {
        public let cached_tokens: Int
    }
    public struct OutputTokenDetails: Codable, Sendable {
        public let reasoning_tokens: Int
    }

    public init(
        inputTokens: Int,
        outputTokens: Int,
        tokensPerSecond: Double? = nil,
        cachedInputTokens: Int? = nil,
        reasoningTokens: Int? = nil
    ) {
        self.input_tokens = inputTokens
        self.output_tokens = outputTokens
        self.total_tokens = inputTokens + outputTokens
        self.tokens_per_second = tokensPerSecond.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
        self.input_tokens_details = cachedInputTokens.map { .init(cached_tokens: $0) }
        self.output_tokens_details = reasoningTokens.map { .init(reasoning_tokens: $0) }
    }
}

// MARK: - Streaming Event Models

/// response.created event
public struct ResponseCreatedEvent: Codable, Sendable {
    public let type: String
    public let sequence_number: Int
    public let response: OpenResponsesResponse

    public init(sequenceNumber: Int, response: OpenResponsesResponse) {
        self.type = "response.created"
        self.sequence_number = sequenceNumber
        self.response = response
    }
}

/// response.in_progress event
public struct ResponseInProgressEvent: Codable, Sendable {
    public let type: String
    public let sequence_number: Int
    public let response: OpenResponsesResponse

    public init(sequenceNumber: Int, response: OpenResponsesResponse) {
        self.type = "response.in_progress"
        self.sequence_number = sequenceNumber
        self.response = response
    }
}

/// response.output_item.added event
public struct OutputItemAddedEvent: Codable, Sendable {
    public let type: String
    public let sequence_number: Int?  // Osaurus-specific; not sent by all providers (e.g. OpenAI)
    public let output_index: Int
    public let item: OpenResponsesOutputItem

    public init(sequenceNumber: Int, outputIndex: Int, item: OpenResponsesOutputItem) {
        self.type = "response.output_item.added"
        self.sequence_number = sequenceNumber
        self.output_index = outputIndex
        self.item = item
    }
}

/// response.content_part.added event
public struct ContentPartAddedEvent: Codable, Sendable {
    public let type: String
    public let sequence_number: Int
    public let item_id: String
    public let output_index: Int
    public let content_index: Int
    public let part: OpenResponsesOutputContent

    public init(
        sequenceNumber: Int,
        itemId: String,
        outputIndex: Int,
        contentIndex: Int,
        part: OpenResponsesOutputContent
    ) {
        self.type = "response.content_part.added"
        self.sequence_number = sequenceNumber
        self.item_id = itemId
        self.output_index = outputIndex
        self.content_index = contentIndex
        self.part = part
    }
}

/// response.output_text.delta event
public struct OutputTextDeltaEvent: Codable, Sendable {
    public let type: String
    public let sequence_number: Int
    public let item_id: String
    public let output_index: Int
    public let content_index: Int
    public let delta: String

    public init(sequenceNumber: Int, itemId: String, outputIndex: Int, contentIndex: Int, delta: String) {
        self.type = "response.output_text.delta"
        self.sequence_number = sequenceNumber
        self.item_id = itemId
        self.output_index = outputIndex
        self.content_index = contentIndex
        self.delta = delta
    }
}

/// response.output_text.done event
public struct OutputTextDoneEvent: Codable, Sendable {
    public let type: String
    public let sequence_number: Int
    public let item_id: String
    public let output_index: Int
    public let content_index: Int
    public let text: String

    public init(sequenceNumber: Int, itemId: String, outputIndex: Int, contentIndex: Int, text: String) {
        self.type = "response.output_text.done"
        self.sequence_number = sequenceNumber
        self.item_id = itemId
        self.output_index = outputIndex
        self.content_index = contentIndex
        self.text = text
    }
}

/// response.reasoning_summary_text.delta event — incremental reasoning text
/// appended to the currently-open reasoning item.
public struct ReasoningSummaryTextDeltaEvent: Codable, Sendable {
    public let type: String
    public let sequence_number: Int
    public let item_id: String
    public let output_index: Int
    public let summary_index: Int
    public let delta: String

    public init(sequenceNumber: Int, itemId: String, outputIndex: Int, summaryIndex: Int, delta: String) {
        self.type = "response.reasoning_summary_text.delta"
        self.sequence_number = sequenceNumber
        self.item_id = itemId
        self.output_index = outputIndex
        self.summary_index = summaryIndex
        self.delta = delta
    }
}

/// response.reasoning_summary_text.done event — final accumulated reasoning text.
public struct ReasoningSummaryTextDoneEvent: Codable, Sendable {
    public let type: String
    public let sequence_number: Int
    public let item_id: String
    public let output_index: Int
    public let summary_index: Int
    public let text: String

    public init(sequenceNumber: Int, itemId: String, outputIndex: Int, summaryIndex: Int, text: String) {
        self.type = "response.reasoning_summary_text.done"
        self.sequence_number = sequenceNumber
        self.item_id = itemId
        self.output_index = outputIndex
        self.summary_index = summaryIndex
        self.text = text
    }
}

/// response.output_item.done event
public struct OutputItemDoneEvent: Codable, Sendable {
    public let type: String
    public let sequence_number: Int?  // Osaurus-specific; not sent by all providers (e.g. OpenAI)
    public let output_index: Int
    public let item: OpenResponsesOutputItem

    public init(sequenceNumber: Int, outputIndex: Int, item: OpenResponsesOutputItem) {
        self.type = "response.output_item.done"
        self.sequence_number = sequenceNumber
        self.output_index = outputIndex
        self.item = item
    }
}

/// response.function_call_arguments.delta event
public struct FunctionCallArgumentsDeltaEvent: Codable, Sendable {
    public let type: String
    public let sequence_number: Int?  // Osaurus-specific; not sent by all providers (e.g. OpenAI)
    public let item_id: String?  // Not present in all provider implementations
    public let output_index: Int
    public let call_id: String
    public let delta: String

    public init(sequenceNumber: Int, itemId: String, outputIndex: Int, callId: String, delta: String) {
        self.type = "response.function_call_arguments.delta"
        self.sequence_number = sequenceNumber
        self.item_id = itemId
        self.output_index = outputIndex
        self.call_id = callId
        self.delta = delta
    }
}

/// response.function_call_arguments.done event
public struct FunctionCallArgumentsDoneEvent: Codable, Sendable {
    public let type: String
    public let sequence_number: Int?  // Osaurus-specific; not sent by all providers (e.g. OpenAI)
    public let item_id: String?  // Not present in all provider implementations
    public let output_index: Int
    public let call_id: String
    public let arguments: String

    public init(sequenceNumber: Int, itemId: String, outputIndex: Int, callId: String, arguments: String) {
        self.type = "response.function_call_arguments.done"
        self.sequence_number = sequenceNumber
        self.item_id = itemId
        self.output_index = outputIndex
        self.call_id = callId
        self.arguments = arguments
    }
}

/// response.completed event
public struct ResponseCompletedEvent: Codable, Sendable {
    public let type: String
    public let sequence_number: Int
    public let response: OpenResponsesResponse

    public init(sequenceNumber: Int, response: OpenResponsesResponse) {
        self.type = "response.completed"
        self.sequence_number = sequenceNumber
        self.response = response
    }
}

/// response.failed event
public struct ResponseFailedEvent: Codable, Sendable {
    public let type: String
    public let sequence_number: Int
    public let response: OpenResponsesResponse
    public let error: OpenResponsesError?

    public init(sequenceNumber: Int, response: OpenResponsesResponse, error: OpenResponsesError?) {
        self.type = "response.failed"
        self.sequence_number = sequenceNumber
        self.response = response
        self.error = error
    }
}

// MARK: - Error Models

/// Open Responses error
public struct OpenResponsesError: Codable, Sendable {
    public let type: String
    public let code: String
    public let message: String

    public init(code: String, message: String) {
        self.type = "error"
        self.code = code
        self.message = message
    }
}

/// Error response wrapper
public struct OpenResponsesErrorResponse: Codable, Sendable {
    public let error: OpenResponsesError

    public init(code: String, message: String) {
        self.error = OpenResponsesError(code: code, message: message)
    }
}

// MARK: - Conversion Helpers

/// Public Responses boundary projection. Native history and provider Items
/// travel together; portable messages remain available to the real template,
/// media preparation and privacy pipeline.
private struct OpenResponsesAssistantInput {
    var text = ""
    var reasoning = ""
    var calls: [ToolCall] = []
    var items: [JSONValue] = []
    var reasoningID: String?
    var encryptedReasoning: String?

    var message: ChatMessage? {
        guard !items.isEmpty || !text.isEmpty || !reasoning.isEmpty || !calls.isEmpty else { return nil }
        return ChatMessage(
            role: "assistant", content: text.isEmpty ? nil : text,
            tool_calls: calls.isEmpty ? nil : calls, tool_call_id: nil,
            reasoning_content: reasoning.isEmpty ? nil : reasoning,
            reasoning_item_id: reasoningID, reasoning_encrypted: encryptedReasoning,
            responses_output_items: items.isEmpty ? nil : items
        )
    }
}

extension OpenResponsesRequest {
    /// Canonical builtin harness input, without an intermediate Chat
    /// Completions schema. Never silently weaken a named-tool contract.
    func toResponsesInferenceRequest() throws -> ResponsesInferenceRequest {
        try ChatTemplateParameters.validate(chat_template_kwargs)
        if let reason = RequestValidator.repetitionPenaltyReason(repetition_penalty)
            ?? RequestValidator.reasoningBudgetReason(reasoning?.max_tokens)
        {
            throw NSError(domain: "OsaurusGenerationParameters", code: 400,
                userInfo: [NSLocalizedDescriptionKey: reason])
        }
        var messages: [ChatMessage] = []
        var assistant = OpenResponsesAssistantInput()
        func flushAssistant() {
            if let message = assistant.message { messages.append(message) }
            assistant = OpenResponsesAssistantInput()
        }
        func nativeJSON<T: Encodable>(_ value: T) throws -> JSONValue {
            try JSONDecoder().decode(JSONValue.self, from: JSONEncoder.osaurusCanonical().encode(value))
        }
        if let instructions, !instructions.isEmpty { messages.append(ChatMessage(role: "system", content: instructions)) }
        switch input {
        case .text(let text): messages.append(ChatMessage(role: "user", content: text))
        case .items(let items):
            for item in items {
                switch item {
                case .message(let value):
                    let raw = try value.originalJSON ?? nativeJSON(value)
                    if value.role.lowercased() == "assistant" {
                        assistant.text += value.content.chatPlainText ?? ""
                        assistant.items.append(raw)
                        if case .object(let fields) = raw,
                            case .string(let text) = fields["reasoning_content"]
                        { assistant.reasoning += text }
                    } else {
                        flushAssistant()
                        var message = ChatMessage(role: value.role, content: value.content.chatPlainText,
                            contentParts: value.content.chatContentParts)
                        message.responses_output_items = [raw]
                        messages.append(message)
                    }
                case .reasoning(let value):
                    assistant.reasoning += value.summary.map(\.text).joined()
                    assistant.reasoningID = value.id
                    assistant.encryptedReasoning = value.encrypted_content
                    assistant.items.append(try value.originalJSON ?? nativeJSON(value))
                case .functionCall(let value):
                    assistant.calls.append(ToolCall(id: value.call_id, type: "function",
                        function: ToolCallFunction(name: value.name, arguments: value.arguments)))
                    assistant.items.append(try value.originalJSON ?? nativeJSON(value))
                case .functionCallOutput(let value):
                    flushAssistant()
                    messages.append(ChatMessage(role: "tool", content: value.output,
                        tool_calls: nil, tool_call_id: value.call_id,
                        responses_output_items: [try value.originalJSON ?? nativeJSON(value)]))
                case .raw(let value):
                    // Provider-native state has no invented template text.
                    // It remains on the assistant carrier for the provider
                    // adapter and the same outbound privacy pipeline.
                    assistant.items.append(value)
                }
            }
            flushAssistant()
        }
        let functions = tools?.compactMap { value -> Tool? in
            guard let name = value.name else { return nil }
            return Tool(type: "function", function: ToolFunction(name: name, description: value.description,
                parameters: value.parameters, strict: value.strict))
        }
        var request = ResponsesInferenceRequest(model: model, input: messages)
        request.tools = functions?.isEmpty == false ? functions : nil
        if let tool_choice {
            switch tool_choice {
            case .auto: request.toolChoice = .auto
            case .none: request.toolChoice = ToolChoiceOption.none
            case .required: request.toolChoice = .required
            case .function(let name):
                request.toolChoice = .function(.init(type: "function", function: .init(name: name)))
            }
        }
        request.providerOptions = ResponsesProviderOptions(tools: tools, toolChoice: tool_choice,
            reasoning: reasoning, store: store, include: include,
            parallelToolCalls: parallel_tool_calls, metadata: metadata, text: text)
        request.generation.temperature = temperature
        request.generation.topP = top_p
        request.generation.maxOutputTokens = max_output_tokens
        request.generation.reasoningEffort = reasoning?.effort
        request.generation.reasoningBudgetTokens = reasoning?.max_tokens
        request.generation.topK = top_k
        request.generation.minP = min_p
        request.generation.seed = seed
        request.generation.repetitionPenalty = repetition_penalty
        request.generation.frequencyPenalty = frequency_penalty
        request.generation.presencePenalty = presence_penalty
        request.generation.enableThinking = enable_thinking
        request.generation.templateKwargs = chat_template_kwargs
        request.generation.parallelToolCalls = parallel_tool_calls
        if let format = text?.format {
            request.generation.outputFormat = ResponseFormat(type: format.type,
                json_schema: format.schema.map { ResponseJSONSchema(name: format.name ?? "",
                    description: format.description, schema: $0, strict: format.strict) })
        }
        let normalizedPromptCacheKey = prompt_cache_key.flatMap {
            let key = $0.trimmingCharacters(in: .whitespacesAndNewlines)
            return key.isEmpty ? nil : key
        }
        request.generation.promptCacheKey = normalizedPromptCacheKey
        request.sessionID = normalizedPromptCacheKey
        return request
    }
}

extension ResponsesGenerationResult {
    /// Optional measurements stay sparse independently of the complete
    /// token-count tuple required by the Chat Completions usage object.
    /// The thinking-budget report for a request that sent one: the local
    /// runtime's resolution, or not applied when the route reported none.
    func reasoningBudgetReport(requestedTokens: Int?) -> ReasoningBudgetReport? {
        guard let requestedTokens else { return nil }
        return completion.reasoningBudget ?? ReasoningBudgetReport(requestedTokens: requestedTokens, applied: false)
    }

    func generationMetrics(requestedReasoningBudget: Int?) -> [String: JSONValue] {
        var metrics = reportedGenerationMetrics
        if let report = reasoningBudgetReport(requestedTokens: requestedReasoningBudget) {
            metrics["reasoning_budget"] = report.jsonValue
        }
        return metrics
    }

    var reportedGenerationMetrics: [String: JSONValue] {
        var metrics: [String: JSONValue] = ["unclosed_reasoning": .bool(completion.unclosedReasoning)]
        if let count = inputTokenCount { metrics["prompt_tokens"] = .number(Double(count)) }
        if let count = completion.tokenCount { metrics["completion_tokens"] = .number(Double(count)) }
        if let input = inputTokenCount, let output = completion.tokenCount {
            metrics["total_tokens"] = .number(Double(input + output))
        }
        if let rate = completion.tokensPerSecond { metrics["tokens_per_second"] = .number(rate) }
        if let rate = completion.promptTokensPerSecond { metrics["prefill_tokens_per_second"] = .number(rate) }
        if let cached = completion.cachedInputTokenCount {
            metrics["prompt_tokens_details"] = .object(["cached_tokens": .number(Double(cached))])
        }
        return metrics
    }

    var reportedChatUsage: Usage? {
        guard let inputTokenCount, let output = completion.tokenCount else { return nil }
        let completionDetails: Usage.CompletionTokensDetails? =
            completion.completionMetadata?.reasoningTokens
            .flatMap { $0 > 0 ? Usage.CompletionTokensDetails(reasoning_tokens: $0) : nil }
        return Usage(prompt_tokens: inputTokenCount, completion_tokens: output,
            total_tokens: inputTokenCount + output, tokens_per_second: completion.tokensPerSecond,
            prompt_tokens_details: completion.cachedInputTokenCount.map { .init(cached_tokens: $0) },
            completion_tokens_details: completionDetails)
    }

    func compatibilityAssistantMessage() throws -> ChatMessage {
        switch completion.status {
        case .completed: return try completedAssistantInput()
        case .cancelled:
            throw NSError(domain: "OsaurusUpstreamCancellation", code: 499,
                userInfo: [NSLocalizedDescriptionKey: "The upstream model or provider cancelled generation."])
        case .incomplete:
            guard completion.stopReason == "length" else { throw CollectionError.incomplete(completion.stopReason) }
            return ChatMessage(role: "assistant", content: text, tool_calls: nil, tool_call_id: nil,
                reasoning_content: reasoning.isEmpty ? nil : reasoning)
        }
    }

    /// Explicit Chat Completions wire boundary for older clients. Native
    /// harness state is never reconstructed from this projection.
    func chatCompletionsHTTPBody(
        model: String, prefixHash: String? = nil, requestedReasoningBudget: Int? = nil
    ) throws -> String {
        let assistant: ChatMessage
        let finish: String
        switch completion.status {
        case .cancelled:
            throw NSError(domain: "OsaurusUpstreamCancellation", code: 499,
                userInfo: [NSLocalizedDescriptionKey: "The upstream model or provider cancelled generation."])
        case .incomplete:
            guard completion.stopReason == "length" else {
                throw ResponsesGenerationResult.CollectionError.incomplete(completion.stopReason)
            }
            finish = "length"
            assistant = ChatMessage(role: "assistant", content: text, tool_calls: nil, tool_call_id: nil,
                reasoning_content: reasoning.isEmpty ? nil : reasoning)
        case .completed:
            finish = completion.functionCalls.isEmpty ? "stop" : "tool_calls"
            assistant = try completedAssistantInput()
        }
        let messageData = try JSONEncoder.osaurusCanonical().encode(assistant)
        let message = try JSONSerialization.jsonObject(with: messageData)
        var choiceObject: [String: Any] = ["index": 0, "message": message, "finish_reason": finish]
        if !completion.logprobs.isEmpty {
            let chatLogprobs = ChatLogprobs(from: completion.logprobs)
            let logprobsData = try JSONEncoder.osaurusCanonical().encode(chatLogprobs)
            choiceObject["logprobs"] = try JSONSerialization.jsonObject(with: logprobsData)
        }
        var object: [String: Any] = ["id": completion.responseID, "object": "chat.completion",
            "created": Int(Date().timeIntervalSince1970), "model": model,
            "choices": [choiceObject]]
        object["generation_metrics"] = try JSONSerialization.jsonObject(
            with: JSONEncoder.osaurusCanonical().encode(
                generationMetrics(requestedReasoningBudget: requestedReasoningBudget)))
        if let reportedChatUsage {
            object["usage"] = try JSONSerialization.jsonObject(with: JSONEncoder.osaurusCanonical().encode(reportedChatUsage))
        }
        if let prefixHash { object["prefix_hash"] = prefixHash }
        return String(decoding: try JSONSerialization.data(withJSONObject: object, options: .osaurusCanonical), as: UTF8.self)
    }
}

extension ResponsesGenerationResult {
    /// Explicit public Responses wire projection. Native status and sparse
    /// measured usage are authoritative; no estimated token count is usage.
    func openResponsesResponse(
        responseID: String, model: String, metadata: [String: String]? = nil,
        requestedReasoningBudget: Int? = nil
    ) -> OpenResponsesResponse {
        let status: OpenResponsesStatus
        let itemStatus: OpenResponsesItemStatus
        switch completion.status {
        case .completed: status = .completed; itemStatus = .completed
        case .incomplete: status = .incomplete; itemStatus = .incomplete
        case .cancelled: status = .cancelled; itemStatus = .incomplete
        }
        var output: [OpenResponsesOutputItem] = []
        if !providerOutputItems.isEmpty {
            output = providerOutputItems.map(OpenResponsesOutputItem.raw)
        } else {
            if !reasoning.isEmpty || reasoningItem != nil {
                output.append(.reasoning(.init(id: reasoningItem?.id ?? "rs_" + responseID,
                    status: itemStatus,
                    summary: reasoning.isEmpty ? [] : [.init(text: reasoning)],
                    encryptedContent: reasoningItem?.encryptedContent)))
            }
            if !text.isEmpty {
                output.append(.message(.init(id: "msg_" + responseID, status: itemStatus,
                    content: [.outputText(.init(text: text))])))
            }
            output.append(contentsOf: completion.functionCalls.map {
                .functionCall(.init(id: $0.id, status: itemStatus, callId: $0.callID,
                    name: $0.name, arguments: $0.arguments))
            })
        }
        let usage: OpenResponsesUsage?
        if let inputTokenCount, let count = completion.tokenCount {
            let reasoningTokens = completion.completionMetadata?.reasoningTokens.flatMap { $0 > 0 ? $0 : nil }
            usage = .init(inputTokens: inputTokenCount, outputTokens: count,
                tokensPerSecond: completion.tokensPerSecond, cachedInputTokens: completion.cachedInputTokenCount,
                reasoningTokens: reasoningTokens)
        } else { usage = nil }
        var response = OpenResponsesResponse(id: responseID, createdAt: Int(Date().timeIntervalSince1970),
            status: status, model: model, output: output, usage: usage,
            outputText: text.isEmpty ? nil : text, metadata: metadata,
            incompleteReason: status == .incomplete
                ? (completion.stopReason == "length" ? "max_output_tokens" : completion.stopReason) : nil)
        response.generation_metrics = reasoningBudgetReport(requestedTokens: requestedReasoningBudget)
            .map { ["reasoning_budget": $0.jsonValue] }
        return response
    }
}

extension OpenResponsesRequest {
    /// Explicit legacy Chat Completions compatibility projection. Builtin
    /// Responses inference uses toResponsesInferenceRequest and retains native
    /// Items/options instead of this lossy older-wire shape.
    func toChatCompletionRequest() -> ChatCompletionRequest {
        var messages: [ChatMessage] = []

        // Add instructions as system message if present
        if let instructions = instructions, !instructions.isEmpty {
            messages.append(ChatMessage(role: "system", content: instructions))
        }

        // Convert input to messages
        switch input {
        case .text(let text):
            messages.append(ChatMessage(role: "user", content: text))
        case .items(let items):
            for item in items {
                switch item {
                case .message(let messageItem):
                    messages.append(
                        ChatMessage(
                            role: messageItem.role,
                            content: messageItem.content.chatPlainText,
                            contentParts: messageItem.content.chatContentParts
                        )
                    )
                case .functionCall(let callItem):
                    // A prior model-issued function call echoed back as input for multi-turn history.
                    // Convert to an assistant message with tool_calls so the downstream Chat
                    // Completions API can match it to the following function_call_output item.
                    let toolCall = ToolCall(
                        id: callItem.call_id,
                        type: "function",
                        function: ToolCallFunction(name: callItem.name, arguments: callItem.arguments)
                    )
                    messages.append(
                        ChatMessage(
                            role: "assistant",
                            content: nil,
                            tool_calls: [toolCall],
                            tool_call_id: nil
                        )
                    )
                case .functionCallOutput(let outputItem):
                    messages.append(
                        ChatMessage(
                            role: "tool",
                            content: outputItem.output,
                            tool_calls: nil,
                            tool_call_id: outputItem.call_id
                        )
                    )
                case .reasoning:
                    // Reasoning input items are a Responses-native continuity
                    // mechanism (opaque encrypted blob). The internal Chat
                    // Completions path has no equivalent, so skip them here;
                    // the assistant tool_calls / outputs that follow carry the
                    // actionable history.
                    continue
                case .raw:
                    // Unknown provider-native Items have no Chat Completions
                    // equivalent. Preserve them on the outbound Responses path;
                    // the local Chat Completions adapter intentionally ignores
                    // them rather than inventing text.
                    continue
                }
            }
        }

        // Convert tools
        // Only function tools have a chat-completions equivalent. Hosted and
        // custom tool types (web_search, custom, mcp, ...) are dropped here
        // rather than failing the whole request: Osaurus executes tools
        // locally and forwards function declarations only.
        var openAITools: [Tool]? = nil
        if let tools = tools {
            let functionTools = tools.compactMap { tool -> Tool? in
                guard tool.isFunction, let name = tool.name else { return nil }
                return Tool(
                    type: "function",
                    function: ToolFunction(
                        name: name,
                        description: tool.description,
                        parameters: tool.parameters,
                        strict: tool.strict
                    )
                )
            }
            let droppedTypes = tools.filter { !$0.isFunction }.map(\.type)
            if !droppedTypes.isEmpty {
                debugLog(
                    "[OpenResponses] dropped \(droppedTypes.count) non-function tool(s) "
                        + "(\(droppedTypes.joined(separator: ", "))); only function tools are forwarded"
                )
            }
            openAITools = functionTools.isEmpty ? nil : functionTools
        }
        let forwardedToolNames = Set(openAITools?.map(\.function.name) ?? [])

        // Convert tool choice
        var openAIToolChoice: ToolChoiceOption? = nil
        if let choice = tool_choice {
            switch choice {
            case .auto:
                openAIToolChoice = .auto
            case .none:
                openAIToolChoice = ToolChoiceOption.none
            case .required:
                openAIToolChoice = .required
            case .function(let name):
                // A forced choice naming a dropped (non-function) tool would
                // make upstreams 400 and local runtimes force a call with no
                // schema, so fall back to auto when the name is not forwarded.
                if forwardedToolNames.contains(name) {
                    openAIToolChoice = .function(
                        ToolChoiceOption.FunctionName(
                            type: "function",
                            function: ToolChoiceOption.Name(name: name)
                        )
                    )
                } else {
                    debugLog(
                        "[OpenResponses] tool_choice names `\(name)`, which is not a forwarded function tool; using auto"
                    )
                    openAIToolChoice = openAITools == nil ? nil : .auto
                }
            }
        }

        var request = ChatCompletionRequest(
            model: model,
            messages: messages,
            temperature: temperature,
            max_tokens: max_output_tokens,
            stream: stream,
            top_p: top_p,
            top_k: top_k,
            frequency_penalty: frequency_penalty,
            presence_penalty: presence_penalty,
            stop: nil,
            n: nil,
            tools: openAITools,
            tool_choice: openAIToolChoice,
            // Codex CLI sends its thread id as `prompt_cache_key` on every
            // turn of a thread. That is the conversation identity the local
            // runtime keys on: the disk-cache chain (so a thread's own resume
            // rows outlive other chats' rows under a tight cap), frozen
            // memory prefixes, and tool-state scoping. Without it every turn
            // was its own chat and a Codex thread had no chain at all.
            session_id: prompt_cache_key.flatMap { key in
                let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
                return trimmed.isEmpty ? nil : trimmed
            }
        )
        request.reasoning_effort = reasoning?.effort
        request.thinking_token_budget = reasoning?.max_tokens
        request.min_p = min_p
        request.seed = seed
        request.repetition_penalty = repetition_penalty
        request.enable_thinking = enable_thinking
        request.chat_template_kwargs = chat_template_kwargs
        request.parallel_tool_calls = parallel_tool_calls
        request.prompt_cache_key = request.session_id
        if let format = text?.format {
            request.response_format = ResponseFormat(type: format.type,
                json_schema: format.schema.map {
                    ResponseJSONSchema(name: format.name ?? "", description: format.description,
                        schema: $0, strict: format.strict)
                })
        }
        return request
    }
}

extension ChatCompletionResponse {
    /// Convert internal ChatCompletionResponse to Open Responses format
    func toOpenResponsesResponse(responseId: String) -> OpenResponsesResponse {
        var outputItems: [OpenResponsesOutputItem] = []

        for choice in choices {
            let itemId = "item_\(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(24))"

            // Check for tool calls
            if let toolCalls = choice.message.tool_calls, !toolCalls.isEmpty {
                for toolCall in toolCalls {
                    let funcCall = OpenResponsesFunctionCall(
                        id: itemId,
                        status: .completed,
                        callId: toolCall.id,
                        name: toolCall.function.name,
                        arguments: toolCall.function.arguments
                    )
                    outputItems.append(.functionCall(funcCall))
                }
            } else if let content = choice.message.content {
                // Regular text message
                let outputMessage = OpenResponsesOutputMessage(
                    id: itemId,
                    status: .completed,
                    content: [.outputText(OpenResponsesOutputText(text: content))]
                )
                outputItems.append(.message(outputMessage))
            }
        }

        return OpenResponsesResponse(
            id: responseId,
            createdAt: created,
            status: .completed,
            model: model,
            output: outputItems,
            usage: OpenResponsesUsage(
                inputTokens: usage.prompt_tokens,
                outputTokens: usage.completion_tokens,
                tokensPerSecond: usage.tokens_per_second
            )
        )
    }
}
