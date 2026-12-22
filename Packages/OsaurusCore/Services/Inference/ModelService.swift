//
//  ModelService.swift
//  osaurus
//
//  Created by Terence on 10/14/25.
//

import Foundation

struct GenerationParameters: Sendable {
    let responsesProviderOptions: ResponsesProviderOptions?
    let temperature: Float?
    let maxTokens: Int
    /// Whether `maxTokens` came from an explicit client request. When false,
    /// local MLX services may replace the hardcoded app fallback with the
    /// model bundle's `generation_config.json.max_new_tokens`.
    let maxTokensExplicit: Bool
    /// `maxTokens` is ChatEngine's placeholder for an omitted output budget.
    /// When no runtime setting or bundle `max_new_tokens` applies either,
    /// local MLX replaces it with the positions left in the loaded model's
    /// window after the prompt. Other implicit defaults (raw completions'
    /// 256, Foundation, remotes) keep their own values.
    var implicitOutputFillsContext = false
    let admissionOutputTokensAreImplicit: Bool
    /// Optional per-request top_p override (falls back to server configuration when nil)
    let topPOverride: Float?
    /// Optional per-request top_k override (falls back to model/server configuration when nil).
    let topKOverride: Int?
    /// Optional per-request min_p override (falls back to model configuration when nil).
    let minPOverride: Float?
    /// Explicit multiplicative repetition penalty, independent of the additive
    /// frequency/presence controls below. Nil preserves the bundle default.
    let repetitionPenalty: Float?
    /// True when sampling fields were filled from app/UI defaults rather than
    /// an explicit client request. Local MLX must treat these as defaults to
    /// preserve, not as permission to rewrite the sampler into a compatibility
    /// mode. If an acceleration path cannot honor them, it should fall back to
    /// normal autoregressive decode.
    let samplingParametersAreImplicit: Bool
    /// Raw OpenAI `frequency_penalty`, forwarded as-is to remote services
    /// that support it (most OpenAI-compatible upstreams).
    let frequencyPenalty: Float?
    /// Raw OpenAI `presence_penalty`, forwarded as-is to remote services
    /// that support it. Has no MLX analog so local services ignore it.
    let presencePenalty: Float?
    /// Deterministic sampling seed. When non-nil, services that support
    /// it (MLX via `MLXRandom.seed`, OpenAI-compatible remotes) will
    /// produce reproducible output for identical inputs.
    let seed: UInt64?
    /// Whether the response must be a JSON object (`response_format:
    /// {type: json_object}`). Local services inject a system instruction
    /// + post-validate; remotes forward natively when the upstream
    /// supports it.
    let jsonMode: Bool
    /// Explicit constrained-decoding schema for the local MLX runtime, as
    /// the JSON text handed to vmlx `GenerateParameters.jsonSchema`. Set by
    /// API callers (`response_format: json_schema`) and derived by
    /// `MLXService` from `responseSchema`; never implemented with prompt
    /// injection.
    var jsonSchema: String?
    /// JSON Schema the response must satisfy, sent through the backend's
    /// native structured-output mode (see `StructuredOutputSchema`): a
    /// cloud provider's schema mode, Apple Foundation Models, or local MLX
    /// grammar-constrained decoding. Set only by workflow inference nodes;
    /// backends without native support throw
    /// `StructuredOutputError.unsupportedModel` instead of generating.
    var responseSchema: JSONValue? = nil
    /// Model-specific options resolved from the active `ModelProfile` (e.g. aspect ratio).
    /// Mutable so `MLXService` can select a model's native non-reasoning
    /// mode for schema-constrained requests.
    var modelOptions: [String: ModelOptionValue]
    /// JSON variables for the active chat template, scoped to this generation.
    let templateKwargs: [String: JSONValue]?
    /// Explicit API thinking budget. Local MLX hands it to vmlx's per-request
    /// reasoning ceiling; nil leaves reasoning length to the model and is
    /// never derived from `maxTokens`.
    var reasoningBudgetTokens: Int? = nil
    let speculativeDecoding: Bool?
    /// Per-agent host override for the paged in-RAM KV cache tier (`nil` inherits Server settings).
    let keepCacheInRAM: Bool?
    /// Per-agent host override for TREX routed MoE expert SSD offloading (`nil` inherits Server settings).
    let expertOffload: TrexExpertOffloadOverride?
    /// Session identifier for chat/history grouping. Not threaded into the
    /// MLX cache layer — vmlx's `CacheCoordinator` handles prefix reuse
    /// autonomously via content addressing.
    let sessionId: String?
    /// Stable identity for one local inference step. Live Activity and
    /// cancellation use this instead of a model name so disconnecting one
    /// client cannot stop unrelated requests sharing the same model.
    var activityID: UUID
    /// User-visible trigger attribution. Separate from `requestSource`, which
    /// also controls residency ownership and therefore must remain `.chatUI`
    /// for delegated handoff/reload semantics.
    let activitySource: RequestSource
    /// Optional TTFT trace for diagnostic timing instrumentation.
    let ttftTrace: TTFTTrace?
    /// Stable per-logical-step idempotency token. Forwarded only to the
    /// Osaurus Router (in the request body, so it's covered by the request
    /// signature) so connect-phase and transient agent-loop retries that re-POST
    /// the same logical request can be deduped server-side and billed once.
    /// Local services and other remotes ignore it.
    let idempotencyKey: String?
    /// True when the request targets a paired/discovered remote Osaurus *agent*
    /// (Mode 2). `RemoteProviderService` uses this to route `.osaurus` providers
    /// to `/agents/{address}/run` (the agent runs fully server-side) rather than
    /// the plain OpenAI-compatible `/chat/completions` inference path (Mode 1).
    /// Ignored by local services and non-Osaurus remotes.
    let runAsRemoteAgent: Bool
    /// Mode 2 only: the local agent on whose behalf the remote agent runs
    /// (a helper this Mac's agent sent to a teammate's agent). The request
    /// then carries an `osaurus_caller` declaration signed by that agent's
    /// key. Nil when a person is the caller.
    var remoteAgentCallerId: UUID? = nil
    /// When true, model-load and prefill progress are not surfaced through
    /// `InferenceProgressManager` (background warm-up requests).
    let suppressProgressUI: Bool
    /// When true, the prompt is truncated to the processor's canonical
    /// history cache boundary before prefill (see
    /// `ChatCompletionRequest.warmupPrefill`).
    let warmupPrefill: Bool
    /// Runtime-only byte-exact stable leading system prompt. This is not a
    /// user/API control and is consumed only by local MLX as a validated SSD
    /// prefix-boundary hint.
    let cacheStableSystemPrefix: String?
    let admissionPositionLimit: Int?
    /// Where the request originated (chat UI, HTTP API, plugin, P2P).
    /// `ModelRuntime` records this per model so chat-window close can
    /// accelerate idle unload of chat-sourced models without touching models
    /// kept warm by API clients. Defaults to `.httpAPI` — the conservative
    /// choice (never accelerated) for paths that don't set it explicitly.
    let requestSource: RequestSource
    /// How the Privacy Filter confirms fresh detections for this request.
    /// `.autoScrub` is set by callers nobody can answer a review sheet for
    /// (Computer Use, workflow steps, Ask a Model) so they never wait on one.
    let privacyReviewMode: PrivacyReviewMode
    /// Whether this generation's model load may disturb a model someone else is
    /// using. `.interactive` (the default) keeps today's behaviour: a human is
    /// waiting, so the load may evict a resident model or cancel an in-flight
    /// one. Housekeeping generations — memory distillation,
    /// voice-transcript cleanup, speculative warm-up — must pass `.background`,
    /// which makes `ModelRuntime` refuse the load rather than take the GPU out
    /// from under an active chat.
    ///
    /// This rides on `GenerationParameters` rather than being a separate
    /// argument so it survives the whole ChatEngine → MLXService → ModelRuntime
    /// path without every layer having to re-plumb it.
    let loadIntent: ModelLoadIntent
    let alignmentRepairModel: String?

    func authorizesAlignmentRepair(for modelID: String) -> Bool {
        alignmentRepairModel == modelID && requestSource == .chatUI
            && activitySource == .chatUI && loadIntent == .interactive
            && !auxiliaryCacheIntent && !warmupPrefill && !suppressProgressUI
            && !runAsRemoteAgent && !preserveExistingResidencyOwner
    }

    /// Preserve a non-nil residency owner when this request reuses an already
    /// resident model. Nested subagents set this so using an API/plugin-owned
    /// resident cannot silently convert it into a chat-owned unload target.
    let preserveExistingResidencyOwner: Bool

    /// Internal utility generation (chat title, follow-up suggestions, memory
    /// distillation, transcript cleanup): its prompt embeds per-turn content
    /// and is never an exact prefix of a future request, so the engine must
    /// not persist its prompt boundaries — measured live, one chat turn wrote
    /// six ~150MB hybrid KV records for its title/suggestion prompts alone.
    /// The request still restores whatever prefix the cache already holds.
    /// Rides on `GenerationParameters` for the same reason `loadIntent` does.
    let auxiliaryCacheIntent: Bool

    /// Plain completion APIs retain the full EOF/error and content contract.
    /// Native loops preview calls immediately and dispatch the whole batch at
    /// logical completion. Both modes preserve every call and terminal stats.
    /// Internal transport policy only; never forwarded to a model or provider.
    let collectCompleteToolResponse: Bool

    /// One-shot callers that must not act on a cut-off reply (compaction
    /// replaces conversation history with it) ask services to fail with a
    /// typed error when the output budget ended the generation.
    let requireCompleteOutput: Bool

    /// Emit per-token log-probabilities when the active engine supports them (TREX).
    public var logprobs: Bool? = nil
    /// Number of top alternative token log-probabilities per emitted token (`0...20`).
    public var topLogprobs: Int? = nil
    /// Additive per-token logit bias keyed by token ID (`-100.0...100.0`).
    public var logitBias: [Int: Float]? = nil
    /// Token IDs excluded from every next-token distribution.
    public var suppressedTokens: [Int]? = nil
    /// Explicit sampling toggle (`nil` lets temperature/bundle defaults decide).
    public var doSample: Bool? = nil
    /// Continue generating past EOS/stop tokens until `maxTokens` or stop string.
    public var ignoreEos: Bool = false
    /// Per-request prefix-cache isolation salt mixed into the cache digest.
    public var cacheSalt: String? = nil
    /// OpenAI prompt-cache session affinity key.
    public var promptCacheKey: String? = nil
    /// Bypass prefix-cache lookup and capture for this request.
    public var skipPrefixCache: Bool = false
    /// Per-tool JSON schema constraints and optional capped choice priors.
    public var toolArgumentConstraints: [LocalToolArgumentConstraint] = []
    /// Top-level per-argument capped choice priors.
    public var choicePriors: [LocalChoicePrior] = []
    /// Control whether the model may emit multiple parallel tool calls in one turn.
    public var parallelToolCalls: Bool? = nil

    init(
        temperature: Float?,
        maxTokens: Int,
        maxTokensExplicit: Bool = true,
        admissionOutputTokensAreImplicit: Bool = false,
        topPOverride: Float? = nil,
        topKOverride: Int? = nil,
        minPOverride: Float? = nil,
        repetitionPenalty: Float? = nil,
        samplingParametersAreImplicit: Bool = false,
        frequencyPenalty: Float? = nil,
        presencePenalty: Float? = nil,
        seed: UInt64? = nil,
        jsonMode: Bool = false,
        jsonSchema: String? = nil,
        modelOptions: [String: ModelOptionValue] = [:],
        templateKwargs: [String: JSONValue]? = nil,
        speculativeDecoding: Bool? = nil,
        keepCacheInRAM: Bool? = nil,
        expertOffload: TrexExpertOffloadOverride? = nil,
        sessionId: String? = nil,
        activityID: UUID = UUID(),
        activitySource: RequestSource? = nil,
        ttftTrace: TTFTTrace? = nil,
        idempotencyKey: String? = nil,
        runAsRemoteAgent: Bool = false,
        suppressProgressUI: Bool = false,
        warmupPrefill: Bool = false,
        cacheStableSystemPrefix: String? = nil,
        admissionPositionLimit: Int? = nil,
        requestSource: RequestSource = .httpAPI,
        privacyReviewMode: PrivacyReviewMode = .interactive,
        loadIntent: ModelLoadIntent = .interactive,
        alignmentRepairModel: String? = nil,
        preserveExistingResidencyOwner: Bool = false,
        auxiliaryCacheIntent: Bool = false,
        collectCompleteToolResponse: Bool = false,
        requireCompleteOutput: Bool = false,
        responsesProviderOptions: ResponsesProviderOptions? = nil,
        logprobs: Bool? = nil,
        topLogprobs: Int? = nil,
        logitBias: [Int: Float]? = nil,
        suppressedTokens: [Int]? = nil,
        doSample: Bool? = nil,
        ignoreEos: Bool = false,
        cacheSalt: String? = nil,
        promptCacheKey: String? = nil,
        skipPrefixCache: Bool = false,
        toolArgumentConstraints: [LocalToolArgumentConstraint] = [],
        choicePriors: [LocalChoicePrior] = [],
        parallelToolCalls: Bool? = nil
    ) {
        self.responsesProviderOptions = responsesProviderOptions
        self.temperature = temperature
        self.maxTokens = maxTokens
        self.maxTokensExplicit = maxTokensExplicit
        self.admissionOutputTokensAreImplicit = admissionOutputTokensAreImplicit
        self.topPOverride = topPOverride
        self.topKOverride = topKOverride
        self.minPOverride = minPOverride
        self.repetitionPenalty = repetitionPenalty
        self.samplingParametersAreImplicit = samplingParametersAreImplicit
        self.frequencyPenalty = frequencyPenalty
        self.presencePenalty = presencePenalty
        self.seed = seed
        self.jsonMode = jsonMode
        self.jsonSchema = jsonSchema
        self.modelOptions = modelOptions
        self.templateKwargs = templateKwargs
        self.speculativeDecoding = speculativeDecoding
        self.keepCacheInRAM = keepCacheInRAM
        self.expertOffload = expertOffload
        self.sessionId = sessionId
        self.activityID = activityID
        self.activitySource = activitySource ?? requestSource
        self.ttftTrace = ttftTrace
        self.idempotencyKey = idempotencyKey
        self.runAsRemoteAgent = runAsRemoteAgent
        self.suppressProgressUI = suppressProgressUI
        self.warmupPrefill = warmupPrefill
        self.cacheStableSystemPrefix = cacheStableSystemPrefix
        self.admissionPositionLimit = admissionPositionLimit
        self.requestSource = requestSource
        self.privacyReviewMode = privacyReviewMode
        self.loadIntent = loadIntent
        self.alignmentRepairModel = alignmentRepairModel
        self.preserveExistingResidencyOwner = preserveExistingResidencyOwner
        self.auxiliaryCacheIntent = auxiliaryCacheIntent
        self.collectCompleteToolResponse = collectCompleteToolResponse
        self.requireCompleteOutput = requireCompleteOutput
        self.logprobs = logprobs
        self.topLogprobs = topLogprobs
        self.logitBias = logitBias
        self.suppressedTokens = suppressedTokens
        self.doSample = doSample
        self.ignoreEos = ignoreEos
        self.cacheSalt = cacheSalt
        self.promptCacheKey = promptCacheKey
        self.skipPrefixCache = skipPrefixCache
        self.toolArgumentConstraints = toolArgumentConstraints
        self.choicePriors = choicePriors
        self.parallelToolCalls = parallelToolCalls
    }
}

struct ServiceToolInvocation: Error, Sendable {
    let toolName: String
    let jsonArguments: String
    /// Optional tool call ID preserved from the streaming response (OpenAI format: "call_xxx")
    /// If nil, the caller should generate a new ID
    let toolCallId: String?
    /// Optional thought signature for Gemini thinking-mode models (e.g. Gemini 2.5)
    let geminiThoughtSignature: String?

    init(toolName: String, jsonArguments: String, toolCallId: String? = nil, geminiThoughtSignature: String? = nil) {
        self.toolName = toolName
        self.jsonArguments = jsonArguments
        self.toolCallId = toolCallId
        self.geminiThoughtSignature = geminiThoughtSignature
    }
}

/// Batch of tool invocations parsed out of a single model completion.
///
/// Local (MLX) models can emit multiple tool-call blocks per response.
/// vmlx-swift's `BatchEngine.generate` surfaces each as its own
/// `Generation.toolCall(ToolCall)` event; `GenerationEventMapper`
/// translates them to `ModelRuntimeEvent.toolInvocation(...)`, and
/// `ModelRuntime.streamWithTools` collects them for both HTTP completions and
/// native Chat/agent requests. Native previews can arrive before the full batch;
/// execution starts only once the response is complete. Remote providers may
/// also return this batch form.
///
/// `invocations` is guaranteed non-empty. Consumers should `catch let invs as
/// ServiceToolInvocations` BEFORE `catch let inv as ServiceToolInvocation`
/// because some provider paths still throw the single form for genuinely
/// one-at-a-time streams (OpenAI server-side tool calls).
struct ServiceToolInvocations: Error, Sendable {
    let invocations: [ServiceToolInvocation]
}

/// Parsed calls remain provisional when the response exhausts its output
/// budget. Never signal an executable batch from an incomplete response.
struct ServiceToolResponseExhausted: Error, LocalizedError, Sendable {
    let toolCallCount: Int

    var errorDescription: String? {
        "The model reached its output token limit before finishing the tool response. "
            + "The queued tools were not run."
    }
}

/// In-band signaling for tool name and argument detection during streaming.
/// The stream type is `AsyncThrowingStream<String, Error>`, so we encode the
/// detected tool name (and argument fragments) as sentinel strings using a
/// Unicode non-character prefix that can never appear in normal LLM output.
public enum StreamingToolHint: Sendable {
    private static let sentinel: Character = "\u{FFFE}"
    private static let toolPrefix = "\u{FFFE}tool:"
    private static let argsPrefix = "\u{FFFE}args:"
    private static let donePrefix = "\u{FFFE}done:"

    public static func encode(_ toolName: String) -> String { toolPrefix + toolName }
    public static func encodeArgs(_ fragment: String) -> String { argsPrefix + fragment }

    /// Encodes a completed server-side tool call so the client can display it in the chat log.
    public static func encodeDone(callId: String, name: String, arguments: String, result: String) -> String {
        struct Payload: Encodable { let id, name, arguments, result: String }
        let json =
            (try? JSONEncoder().encode(Payload(id: callId, name: name, arguments: arguments, result: result)))
            .map { String(decoding: $0, as: UTF8.self) } ?? "{}"
        return donePrefix + json
    }

    /// Decoded payload from a done sentinel.
    public struct ToolCallDone: Sendable, Equatable {
        public let callId: String
        public let name: String
        public let arguments: String
        public let result: String
    }

    public static func decodeDone(_ delta: String) -> ToolCallDone? {
        guard delta.hasPrefix(donePrefix) else { return nil }
        let json = String(delta.dropFirst(donePrefix.count))
        struct Payload: Decodable { let id, name, arguments, result: String }
        guard let data = json.data(using: .utf8),
            let p = try? JSONDecoder().decode(Payload.self, from: data)
        else { return nil }
        return ToolCallDone(callId: p.id, name: p.name, arguments: p.arguments, result: p.result)
    }

    /// O(1) check — only inspects the first character. Covers both tool and args sentinels.
    public static func isSentinel(_ delta: String) -> Bool { delta.first == sentinel }

    /// Extracts the tool name from a sentinel delta, or nil if not a sentinel.
    public static func decode(_ delta: String) -> String? {
        guard delta.hasPrefix(toolPrefix) else { return nil }
        return String(delta.dropFirst(toolPrefix.count))
    }

    /// Extracts an argument fragment from a sentinel delta, or nil if not an args sentinel.
    public static func decodeArgs(_ delta: String) -> String? {
        guard delta.hasPrefix(argsPrefix) else { return nil }
        return String(delta.dropFirst(argsPrefix.count))
    }
}

/// In-band signaling for the server-side agent tool loop's sanitized
/// `osaurus_agent_tool` trace, so a Mode 2 client observing a REMOTE agent
/// run can show tool progress (a transient "running <tool>" chip) during the
/// otherwise-silent remote tool-execution phase instead of just seeing final
/// prose. Shares the `\u{FFFE}` sentinel so the generic sentinel passthrough in
/// `ChatEngine` forwards it without counting it as visible tokens. The payload
/// mirrors the writer's sanitized trace — phase, tool name, call id, and
/// error/end flags only; never raw tool arguments or results.
public enum StreamingAgentToolHint: Sendable {
    private static let prefix = "\u{FFFE}agenttool:"

    public struct Trace: Codable, Sendable, Equatable {
        public let phase: String
        public let name: String
        public let callId: String?
        public let isError: Bool
        public let endRun: Bool

        public init(phase: String, name: String, callId: String?, isError: Bool, endRun: Bool) {
            self.phase = phase
            self.name = name
            self.callId = callId
            self.isError = isError
            self.endRun = endRun
        }
    }

    public static func encode(_ trace: Trace) -> String {
        let json =
            (try? JSONEncoder().encode(trace))
            .map { String(decoding: $0, as: UTF8.self) } ?? "{}"
        return prefix + json
    }

    public static func decode(_ delta: String) -> Trace? {
        guard delta.hasPrefix(prefix) else { return nil }
        let json = String(delta.dropFirst(prefix.count))
        guard let data = json.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(Trace.self, from: data)
    }
}

/// In-band signaling for `osaurus_owner_approval`: a teammate's host is
/// waiting on its owner to approve one of the run's tool calls. Tool name and
/// owner label only.
public enum StreamingOwnerApprovalHint: Sendable {
    private static let prefix = "\u{FFFE}ownerapproval:"

    public struct Status: Codable, Sendable, Equatable {
        /// `waiting` | `approved` | `denied` | `timed_out`
        public let phase: String
        public let approvalId: String
        public let name: String
        public let owner: String
        public let expiresAt: String?

        public init(phase: String, approvalId: String, name: String, owner: String, expiresAt: String?) {
            self.phase = phase
            self.approvalId = approvalId
            self.name = name
            self.owner = owner
            self.expiresAt = expiresAt
        }
    }

    public static func encode(_ status: Status) -> String {
        let json =
            (try? JSONEncoder().encode(status))
            .map { String(decoding: $0, as: UTF8.self) } ?? "{}"
        return prefix + json
    }

    public static func decode(_ delta: String) -> Status? {
        guard delta.hasPrefix(prefix) else { return nil }
        guard let data = String(delta.dropFirst(prefix.count)).data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(Status.self, from: data)
    }
}

/// In-band signaling for `osaurus_participant_message`: the owner of the
/// remote shared agent said something in this conversation mid-run.
public enum StreamingParticipantMessageHint: Sendable {
    private static let prefix = "\u{FFFE}participant:"

    public struct Message: Codable, Sendable, Equatable {
        public let id: String
        public let text: String
        public let authorKind: String
        public let authorHandle: String?
        public let authorWallet: String?

        public init(id: String, text: String, authorKind: String, authorHandle: String?, authorWallet: String?) {
            self.id = id
            self.text = text
            self.authorKind = authorKind
            self.authorHandle = authorHandle
            self.authorWallet = authorWallet
        }
    }

    public static func encode(_ message: Message) -> String {
        let json =
            (try? JSONEncoder().encode(message))
            .map { String(decoding: $0, as: UTF8.self) } ?? "{}"
        return prefix + json
    }

    public static func decode(_ delta: String) -> Message? {
        guard delta.hasPrefix(prefix) else { return nil }
        guard let data = String(delta.dropFirst(prefix.count)).data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(Message.self, from: data)
    }
}

/// In-band signaling for streamed reasoning text. Mirrors `StreamingToolHint`
/// so the existing `\u{FFFE}` sentinel filter in HTTP handlers and ChatView
/// catches it the same way. Used by:
///   - `ModelRuntime.streamWithTools` once `BatchEngine.generate` starts
///     emitting `Generation.reasoning(String)` (forward-compat — see
///     `GenerationEventMapper`).
///   - `RemoteProviderService` for OpenAI-compatible providers that stream
///     reasoning on a dedicated `reasoning_content` field (DeepSeek, Qwen,
///     vLLM, etc.) — replaces the previous synthetic `<think>` wrapping.
enum StreamingReasoningHint: Sendable {
    private static let reasoningPrefix = "\u{FFFE}reasoning:"

    static func encode(_ text: String) -> String { reasoningPrefix + text }

    static func decode(_ delta: String) -> String? {
        guard delta.hasPrefix(reasoningPrefix) else { return nil }
        return String(delta.dropFirst(reasoningPrefix.count))
    }
}

/// In-band signaling for an OpenAI Responses reasoning *item* — the opaque
/// `id` + `encrypted_content` pair captured when the request opts into
/// `store:false` + `include:["reasoning.encrypted_content"]`. Unlike
/// `StreamingReasoningHint` (visible reasoning text), this carries the
/// encrypted blob the client must echo back next turn for chain continuity.
/// Shares the `\u{FFFE}` sentinel so existing filters drop it from visible
/// output; ChatView decodes it and stores it on the assistant turn.
enum StreamingReasoningItemHint: Sendable {
    private static let prefix = "\u{FFFE}reasoning_item:"

    struct Item: Sendable, Equatable {
        let id: String
        let encryptedContent: String
    }

    static func encode(id: String, encryptedContent: String) -> String {
        struct Payload: Encodable { let id, encrypted: String }
        let json =
            (try? JSONEncoder().encode(Payload(id: id, encrypted: encryptedContent)))
            .map { String(decoding: $0, as: UTF8.self) } ?? "{}"
        return prefix + json
    }

    static func decode(_ delta: String) -> Item? {
        guard delta.hasPrefix(prefix) else { return nil }
        let json = String(delta.dropFirst(prefix.count))
        struct Payload: Decodable { let id, encrypted: String }
        guard let data = json.data(using: .utf8),
            let p = try? JSONDecoder().decode(Payload.self, from: data)
        else { return nil }
        return Item(id: p.id, encryptedContent: p.encrypted)
    }
}

/// In-band transport for one completed, provider-authored Responses output
/// Item. The item is kept as generic JSON so newer OpenAI item fields survive
/// without waiting for Osaurus's typed response models to catch up. ChatView
/// persists these in wire order and the Responses adapter replays them
/// verbatim on subsequent requests.
enum StreamingResponsesOutputItemHint: Sendable {
    private static let prefix = "\u{FFFE}responses_output_item:"

    static func encode(_ item: JSONValue) -> String {
        guard let data = try? JSONEncoder.osaurusCanonical().encode(item) else {
            return prefix + "null"
        }
        return prefix + String(decoding: data, as: UTF8.self)
    }

    static func decode(_ delta: String) -> JSONValue? {
        guard delta.hasPrefix(prefix) else { return nil }
        let json = String(delta.dropFirst(prefix.count))
        guard let data = json.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(JSONValue.self, from: data)
    }
}

/// In-band signaling for local prefill progress before the first generated
/// token. Payload is JSON so additional fields can be added later without
/// changing the sentinel prefix or colliding with visible model text.
enum StreamingPrefillProgressHint: Sendable {
    private static let prefillPrefix = "\u{FFFE}prefill:"

    static func encode(_ progress: PrefillProgressState) -> String {
        guard let data = try? JSONEncoder().encode(progress),
            let json = String(data: data, encoding: .utf8)
        else { return prefillPrefix + "{}" }
        return prefillPrefix + json
    }

    static func decode(_ delta: String) -> PrefillProgressState? {
        guard delta.hasPrefix(prefillPrefix) else { return nil }
        let json = String(delta.dropFirst(prefillPrefix.count))
        guard let data = json.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(PrefillProgressState.self, from: data)
    }
}

/// In-band signaling for a tool call that is still being generated. Carries the
/// raw, format-specific envelope delta (not parsed arguments) so the native
/// chat can show a live "building tool call" preview instead of a frozen
/// indicator while a long call — e.g. a large `write_file` — is streamed inside
/// the buffered tool-call envelope. Mirrors `StreamingToolHint`'s `\u{FFFE}`
/// sentinel so HTTP handlers and ChatView drop it from visible model text; the
/// committed call still arrives afterwards as a `\u{FFFE}tool:` / `\u{FFFE}args:`
/// pair, so this hint never replaces the actionable tool event.
enum StreamingToolCallProgressHint: Sendable {
    private static let progressPrefix = "\u{FFFE}toolprogress:"

    static func encode(_ envelopeDelta: String) -> String { progressPrefix + envelopeDelta }

    static func decode(_ delta: String) -> String? {
        guard delta.hasPrefix(progressPrefix) else { return nil }
        return String(delta.dropFirst(progressPrefix.count))
    }
}

/// In-band signaling for generation benchmarks (tok/s, token count).
/// Uses the same `\u{FFFE}` sentinel pattern as `StreamingToolHint`.
///
/// Wire format: `<sentinel>stats:<tokenCount>;<tokensPerSecond>[;<flags>]`.
/// The optional third field carries comma-separated flags so future
/// observability signals can be added without breaking older decoders —
/// current flags are `unclosed`, set when vmlx's
/// `GenerateCompletionInfo.unclosedReasoning == true` (the model ended
/// the stream still inside a `<think>` block, i.e. trapped-thinking),
/// and `stop=<reason>`, which preserves vmlx's terminal stop reason so
/// HTTP writers can distinguish `length` from a natural `stop`.
enum StreamingStatsHint: Sendable {
    private static let statsPrefix = "\u{FFFE}stats:"
    private static let posixLocale = Locale(identifier: "en_US_POSIX")
    private static let unclosedFlag = "unclosed"
    private static let stopFlagPrefix = "stop="
    /// Prompt-processing (prefill) speed in tokens/sec, carried as an
    /// optional flag so older decoders ignore it and the healthy 2-field
    /// wire is unchanged when absent. Distinct scale from the leading
    /// decode `tokensPerSecond` — prefill measures how fast the prompt
    /// (incl. KV-reused prefix) was processed before the first generated
    /// token, the headline TTFT driver for long-context Mac runs.
    private static let prefillFlagPrefix = "prefill="
    /// Provider-reported prompt usage and the subset served from cache. These
    /// stay optional because local runtimes and many compatible providers do
    /// not report them.
    private static let inputTokensFlagPrefix = "input="
    private static let cachedInputTokensFlagPrefix = "cached_input="
    /// Native-MTP decode-path evidence for this generation, carried as one
    /// flag so older decoders skip it whole. Format:
    /// `mtp=<depth>/<activeDepth>/<verifyCalls>/<accepted>/<bonus>/<rejected>/<arFallback>/<downshifts>[/<percent-encoded reason>]`.
    /// Absent = native MTP did not produce these tokens (not requested OR
    /// gate-excluded — same meaning as `GenerateCompletionInfo.nativeMTPStats
    /// == nil`). The fallback reason is percent-encoded because vmlx emits
    /// reasons like `adaptive_accept_ratio=0.33_depth=1` whose `=` would
    /// otherwise be ambiguous and a future `,` would split the flag list.
    private static let mtpFlagPrefix = "mtp="

    static func encode(
        tokenCount: Int,
        tokensPerSecond: Double,
        unclosedReasoning: Bool = false,
        stopReason: String? = nil,
        prefillTokensPerSecond: Double? = nil,
        inputTokenCount: Int? = nil,
        cachedInputTokenCount: Int? = nil,
        mtp: MTPStatsSummary? = nil
    ) -> String {
        let tps = String(format: "%.4f", locale: posixLocale, tokensPerSecond)
        var flags: [String] = []
        if unclosedReasoning {
            flags.append(unclosedFlag)
        }
        if let stopReason {
            let normalized = stopReason.trimmingCharacters(in: .whitespacesAndNewlines)
            if !normalized.isEmpty {
                flags.append("\(stopFlagPrefix)\(normalized)")
            }
        }
        if let prefillTokensPerSecond, prefillTokensPerSecond.isFinite, prefillTokensPerSecond > 0 {
            let pf = String(format: "%.4f", locale: posixLocale, prefillTokensPerSecond)
            flags.append("\(prefillFlagPrefix)\(pf)")
        }
        if let inputTokenCount, inputTokenCount >= 0 {
            flags.append("\(inputTokensFlagPrefix)\(inputTokenCount)")
        }
        if let cachedInputTokenCount, cachedInputTokenCount >= 0 {
            flags.append("\(cachedInputTokensFlagPrefix)\(cachedInputTokenCount)")
        }
        if let mtp {
            var fields = [
                "\(mtp.depth)", "\(mtp.activeDepth)", "\(mtp.verifyCalls)",
                "\(mtp.acceptedDraftTokens)", "\(mtp.bonusTokens)",
                "\(mtp.rejectedTokens)", "\(mtp.arFallbackTokens)",
                "\(mtp.adaptiveDownshifts)",
            ]
            if let reason = mtp.adaptiveFallbackReason,
                let encoded = reason.addingPercentEncoding(
                    withAllowedCharacters: .alphanumerics),
                !encoded.isEmpty {
                fields.append(encoded)
            }
            flags.append("\(mtpFlagPrefix)\(fields.joined(separator: "/"))")
        }
        let suffix = flags.isEmpty ? "" : ";\(flags.joined(separator: ","))"
        return "\(statsPrefix)\(tokenCount);\(tps)\(suffix)"
    }

    static func decode(
        _ delta: String
    ) -> (
        tokenCount: Int,
        tokensPerSecond: Double,
        unclosedReasoning: Bool,
        stopReason: String?,
        prefillTokensPerSecond: Double?,
        inputTokenCount: Int?,
        cachedInputTokenCount: Int?,
        mtp: MTPStatsSummary?
    )? {
        guard delta.hasPrefix(statsPrefix) else { return nil }
        let payload = delta.dropFirst(statsPrefix.count)
        // Split into at most 3 parts: count, tps, optional flags. `maxSplits=2`
        // means a future flags-string containing extra `;` separators stays
        // in the third field intact — forward-compat for new flags.
        let parts = payload.split(separator: ";", maxSplits: 2)
        guard parts.count >= 2,
            let count = Int(parts[0]),
            let tps = Double(parts[1])
        else { return nil }
        let flags = parts.count >= 3 ? parts[2].split(separator: ",") : []
        let unclosed = flags.contains { $0 == Substring(unclosedFlag) }
        let stopReason = flags.compactMap { flag -> String? in
            guard flag.hasPrefix(stopFlagPrefix) else { return nil }
            let value = flag.dropFirst(stopFlagPrefix.count)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return value.isEmpty ? nil : value
        }.first
        let prefillTokensPerSecond = flags.compactMap { flag -> Double? in
            guard flag.hasPrefix(prefillFlagPrefix) else { return nil }
            return Double(flag.dropFirst(prefillFlagPrefix.count))
        }.first
        let inputTokenCount = flags.compactMap { flag -> Int? in
            guard flag.hasPrefix(inputTokensFlagPrefix) else { return nil }
            return Int(flag.dropFirst(inputTokensFlagPrefix.count))
        }.first
        let cachedInputTokenCount = flags.compactMap { flag -> Int? in
            guard flag.hasPrefix(cachedInputTokensFlagPrefix) else { return nil }
            return Int(flag.dropFirst(cachedInputTokensFlagPrefix.count))
        }.first
        let mtp = flags.compactMap { flag -> MTPStatsSummary? in
            guard flag.hasPrefix(mtpFlagPrefix) else { return nil }
            let fields = flag.dropFirst(mtpFlagPrefix.count).split(separator: "/")
            guard fields.count >= 8,
                let depth = Int(fields[0]), let active = Int(fields[1]),
                let verify = Int(fields[2]), let accepted = Int(fields[3]),
                let bonus = Int(fields[4]), let rejected = Int(fields[5]),
                let arFallback = Int(fields[6]), let downshifts = Int(fields[7])
            else { return nil }
            let reason = fields.count >= 9
                ? String(fields[8]).removingPercentEncoding : nil
            return MTPStatsSummary(
                depth: depth, activeDepth: active, verifyCalls: verify,
                acceptedDraftTokens: accepted, bonusTokens: bonus,
                rejectedTokens: rejected, arFallbackTokens: arFallback,
                adaptiveDownshifts: downshifts, adaptiveFallbackReason: reason)
        }.first
        return (
            count,
            tps,
            unclosed,
            stopReason,
            prefillTokensPerSecond,
            inputTokenCount,
            cachedInputTokenCount,
            mtp
        )
    }
}

/// Prepared input accounting is independent of terminal completion stats.
/// In particular, receiving this hint must not disarm stream cancellation or
/// invent an output-token count for a tool call dispatched before EOS.
enum StreamingInputTokenHint: Sendable {
    private static let prefix = "\u{FFFE}input_tokens:"

    static func encode(_ count: Int) -> String { prefix + String(count) }

    static func decode(_ delta: String) -> Int? {
        guard delta.hasPrefix(prefix), let count = Int(delta.dropFirst(prefix.count)), count >= 0 else {
            return nil
        }
        return count
    }
}

/// In-band signaling for an Osaurus Router billing event (cost, token counts,
/// status). Shares the `\u{FFFE}` sentinel so the generic filters in HTTP
/// handlers and `ChatEngine` drop it from visible output and skip it for token
/// counting; `ChatView` decodes it to keep + surface the billed turn and to
/// write the on-device billing ledger row. Payload is JSON so fields can be
/// added later without changing the sentinel prefix.
enum StreamingBillingHint: Sendable {
    private static let billingPrefix = "\u{FFFE}billing:"

    static func encode(_ summary: RouterBillingSummary) -> String {
        guard let data = try? JSONEncoder().encode(summary),
            let json = String(data: data, encoding: .utf8)
        else { return billingPrefix + "{}" }
        return billingPrefix + json
    }

    static func decode(_ delta: String) -> RouterBillingSummary? {
        guard delta.hasPrefix(billingPrefix) else { return nil }
        let json = String(delta.dropFirst(billingPrefix.count))
        guard let data = json.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(RouterBillingSummary.self, from: data)
    }
}

/// In-band signaling for per-token log-probabilities on legacy string-delta
/// streams (e.g. `/v1/completions` and `completeChat`). Uses the shared `\u{FFFE}`
/// sentinel prefix so consumers that do not decode logprobs automatically skip it.
enum StreamingLogprobsHint: Sendable {
    private static let prefix = "\u{FFFE}logprobs:"

    static func encode(_ items: [LocalStreamTokenLogprob]) -> String {
        guard let data = try? JSONEncoder().encode(items),
            let json = String(data: data, encoding: .utf8)
        else { return prefix + "[]" }
        return prefix + json
    }

    static func decode(_ delta: String) -> [LocalStreamTokenLogprob]? {
        guard delta.hasPrefix(prefix) else { return nil }
        let json = String(delta.dropFirst(prefix.count))
        guard let data = json.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode([LocalStreamTokenLogprob].self, from: data)
    }
}

/// In-band signaling for an explicit reasoning-budget enforcement report on
/// legacy string-delta streams (`streamWithTools`). Uses `\u{FFFE}` sentinel.
enum StreamingReasoningBudgetHint: Sendable {
    private static let prefix = "\u{FFFE}reasoning_budget:"

    static func encode(_ report: ReasoningBudgetReport) -> String {
        guard let data = try? JSONEncoder().encode(report),
            let json = String(data: data, encoding: .utf8)
        else { return prefix + "{}" }
        return prefix + json
    }

    static func decode(_ delta: String) -> ReasoningBudgetReport? {
        guard delta.hasPrefix(prefix) else { return nil }
        let json = String(delta.dropFirst(prefix.count))
        guard let data = json.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(ReasoningBudgetReport.self, from: data)
    }
}

/// In-band signaling for rich completion metadata (cache tier, timings,
/// reasoning tokens, receipt) on legacy string-delta streams (`streamWithTools`).
enum StreamingCompletionMetadataHint: Sendable {
    private static let prefix = "\u{FFFE}completion_metadata:"

    static func encode(_ metadata: LocalCompletionMetadata) -> String {
        guard let data = try? JSONEncoder().encode(metadata),
            let json = String(data: data, encoding: .utf8)
        else { return prefix + "{}" }
        return prefix + json
    }

    static func decode(_ delta: String) -> LocalCompletionMetadata? {
        guard delta.hasPrefix(prefix) else { return nil }
        let json = String(delta.dropFirst(prefix.count))
        guard let data = json.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(LocalCompletionMetadata.self, from: data)
    }
}

protocol ModelService: Sendable {
    /// Stable identifier for the service (e.g., "foundation").
    var id: String { get }

    /// Whether the underlying engine is available on this system.
    func isAvailable() -> Bool

    /// Whether this service should handle the given requested model identifier.
    /// For example, the Foundation service returns true for nil/empty/"default".
    func handles(requestedModel: String?) -> Bool

    /// Generate a single-shot response for the provided message history.
    func generateOneShot(
        messages: [ChatMessage],
        parameters: GenerationParameters,
        requestedModel: String?
    ) async throws -> String

    func streamDeltas(
        messages: [ChatMessage],
        parameters: GenerationParameters,
        requestedModel: String?,
        stopSequences: [String]
    ) async throws -> AsyncThrowingStream<String, Error>

    /// Seconds `CoreModelService` may wait for the *first* streamed token
    /// from this service before declaring a primary core-model call hung and
    /// moving to the chat-model fallback. `nil` (the default) disables the
    /// deadline. Only a service whose first token is not preceded by a
    /// local load / process startup, and whose `streamDeltas` yields plain
    /// text with no inline hint sentinels, should opt in: on MLX the wait can
    /// legitimately be a weights load, on Claude Code a CLI startup, and the
    /// remote stream carries billing / reasoning sentinels that `generateOneShot`
    /// filters. Apple Foundation is always resident and streams plain text.
    var firstTokenDeadline: TimeInterval? { get }

    /// Whether `streamDeltas` enforces `parameters.responseSchema` the way
    /// `generateOneShot` does. When false, a schema-bound call that wants
    /// live tokens falls back to the one-shot path (Apple Foundation only
    /// applies its `GenerationSchema` in the one-shot entry point; Claude
    /// Code rejects a schema on either).
    var streamsResponseSchema: Bool { get }
}

extension ModelService {
    var firstTokenDeadline: TimeInterval? { nil }
    var streamsResponseSchema: Bool { true }
}

/// Optional capability for services that can natively handle OpenAI-style tools (message-based only).
protocol ToolCapableService: ModelService {
    func respondWithTools(
        messages: [ChatMessage],
        parameters: GenerationParameters,
        stopSequences: [String],
        tools: [Tool],
        toolChoice: ToolChoiceOption?,
        requestedModel: String?
    ) async throws -> String

    func streamWithTools(
        messages: [ChatMessage],
        parameters: GenerationParameters,
        stopSequences: [String],
        tools: [Tool],
        toolChoice: ToolChoiceOption?,
        requestedModel: String?
    ) async throws -> AsyncThrowingStream<String, Error>
}

/// A service with an ordered typed Responses generation stream. Compatibility
/// providers may continue implementing the legacy boundary during migration.
protocol ResponsesGenerationService: ModelService {
    func streamResponses(
        messages: [ChatMessage],
        parameters: GenerationParameters,
        stopSequences: [String],
        tools: [Tool],
        toolChoice: ToolChoiceOption?,
        requestedModel: String?
    ) async throws -> AsyncThrowingStream<ResponsesGenerationEvent, Error>
}

/// Simple router that selects a service based on the request and environment.
enum ModelRoute {
    case service(service: ModelService, effectiveModel: String)
    case none
}

struct ModelServiceRouter {
    /// Decide which service should handle this request.
    /// - Parameters:
    ///   - requestedModel: Model string requested by client. "default" or empty means system default.
    ///   - services: Candidate services to consider (default includes FoundationModels service when present).
    ///   - remoteServices: Optional array of remote provider services to also consider.
    static func resolve(
        requestedModel: String?,
        services: [ModelService],
        remoteServices: [ModelService] = []
    ) -> ModelRoute {
        let trimmed = requestedModel?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let isDefault = trimmed.isEmpty || trimmed.caseInsensitiveCompare("default") == .orderedSame

        // First, check remote provider services (they use prefixed model names like "openai/gpt-4")
        // These take priority for explicit model requests with provider prefixes
        if !isDefault {
            for svc in remoteServices {
                guard svc.isAvailable() else { continue }
                if svc.handles(requestedModel: trimmed) {
                    return .service(service: svc, effectiveModel: trimmed)
                }
            }
        }

        // Then check local services
        for svc in services {
            guard svc.isAvailable() else { continue }
            // Route default to a service that handles it
            if isDefault && svc.handles(requestedModel: requestedModel) {
                return .service(service: svc, effectiveModel: "foundation")
            }
            // Allow explicit "foundation" (or other service-specific id) to select the service
            if svc.handles(requestedModel: trimmed), !isDefault {
                return .service(service: svc, effectiveModel: trimmed)
            }
        }

        return .none
    }
}
