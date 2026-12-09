//
//  RemoteReasoningPolicy.swift
//  osaurus
//
//  Single source of truth for how a remote OpenAI-compatible provider exchanges
//  reasoning: how it arrives in the stream (inbound), how it must be echoed back
//  in multi-turn history (outbound), and the request-side reasoning controls.
//

import Foundation

/// Per-request resolved reasoning policy for a remote provider.
///
/// Named `Policy` rather than `Profile` to avoid confusion with the
/// model-id-matching `*ReasoningProfile` types (e.g. `DSV4ReasoningProfile`)
/// that it consults internally.
///
/// Provider-specific quirks live here as cohesive cases instead of being
/// scattered across `RemoteProviderService` as loose `static` switches; the
/// service's existing helpers delegate to this type so call sites and pinned
/// tests keep working unchanged.
struct RemoteReasoningPolicy {
    /// How reasoning arrives in the streamed response.
    enum Inbound {
        /// Provider streams reasoning on a dedicated `delta.reasoning_content`
        /// field (DeepSeek, Qwen, Together, vLLM).
        case separateField
        /// Provider inlines reasoning as `<think>...</think>` inside `content`
        /// (MiniMax M-series). Requires the `InlineThinkSplitter` on the content
        /// rail so the tags don't leak into the visible message.
        case inlineThink
    }

    /// How prior-turn reasoning must be re-sent in multi-turn history.
    enum Outbound {
        /// Drop `reasoning_content` before sending (default — avoids
        /// unknown-field rejections on strict schemas).
        case strip
        /// Keep `reasoning_content` on the wire (DeepSeek needs it to preserve
        /// the prompt-template `<think>` block and its KV cache — issue #959).
        case echoField
        /// Fold `reasoning_content` back into `content` as a `<think>` block
        /// (MiniMax's documented native history format).
        case embedAsThink
    }

    let inbound: Inbound
    let outbound: Outbound
    let providerType: RemoteProviderType
    let host: String
    let model: String
    let port: Int?

    // MARK: - Resolution

    static func resolve(
        providerType: RemoteProviderType,
        host: String,
        model: String,
        port: Int? = nil
    ) -> RemoteReasoningPolicy {
        let (inbound, outbound) = behavior(providerType: providerType, host: host, model: model)
        return RemoteReasoningPolicy(
            inbound: inbound,
            outbound: outbound,
            providerType: providerType,
            host: host,
            model: model,
            port: port
        )
    }

    /// Ollama's default port, used by the Ollama preset.
    static let ollamaDefaultPort = 11434

    /// Ollama, local (default port) or hosted (`ollama.com`). A server
    /// proxied to another port and host is indistinguishable from any
    /// other self-hosted server and keeps the generic controls.
    var isOllama: Bool {
        port == Self.ollamaDefaultPort
            || Self.parsedPort(fromHost: host) == Self.ollamaDefaultPort
            || host.range(of: "ollama", options: .caseInsensitive) != nil
    }

    static func parsedPort(fromHost rawHost: String) -> Int? {
        var trimmed = rawHost.trimmingCharacters(in: .whitespacesAndNewlines)
        if let slash = trimmed.firstIndex(of: "/") {
            trimmed = String(trimmed[..<slash])
        }
        guard let colon = trimmed.lastIndex(of: ":"),
            let p = Int(trimmed[trimmed.index(after: colon)...])
        else { return nil }
        return p
    }

    static func isOllamaProvider(_ provider: RemoteProvider) -> Bool {
        let resolvedPort = provider.baseURL?.port ?? provider.port ?? parsedPort(fromHost: provider.host)
        if resolvedPort == ollamaDefaultPort { return true }
        if provider.host.range(of: "ollama", options: .caseInsensitive) != nil { return true }
        if provider.name.range(of: "ollama", options: .caseInsensitive) != nil { return true }
        return false
    }

    /// Whether a prefixed or spawn-UUID remote model ID targets an open-world
    /// OpenAI-compatible or Ollama backend whose `/v1/models` list does not publish
    /// closed-set reasoning capabilities (e.g. Ollama, vLLM, llama.cpp, LM Studio,
    /// SGLang, OpenRouter, custom self-hosted proxies).
    static func isOpenWorldRemoteModel(modelID: String, providers: [RemoteProvider]) -> Bool {
        let matchedProvider: RemoteProvider?
        let fallbackPrefix: String?
        if let spawn = SpawnRemoteModelIdentity.parse(modelID) {
            matchedProvider = providers.first(where: { $0.id == spawn.providerId })
            fallbackPrefix = nil
        } else if let slash = modelID.firstIndex(of: "/") {
            let prefix = String(modelID[..<slash]).lowercased()
            matchedProvider = providers.first(where: {
                RemoteProviderManager.pickerPrefix(for: $0.name) == prefix
                    || OllamaModelCatalog.providerSlug($0.name) == prefix
                    || $0.name.lowercased() == prefix
            })
            fallbackPrefix = prefix
        } else {
            return false
        }
        guard let provider = matchedProvider else {
            guard let prefix = fallbackPrefix else { return true }
            // Unmatched prefix (e.g. synthetic `"ollama/..."` in tests or ad-hoc route):
            // treat non-closed prefixes such as `"ollama"` as open-world.
            return !["openai", "anthropic", "gemini", "google", "xai", "grok", "codex"].contains(prefix)
        }
        switch provider.providerType {
        // The Osaurus Router publishes each model's reasoning contract in `/models`.
        case .anthropic, .gemini, .openAICodex, .osaurusRouter:
            return false
        case .openaiLegacy, .openResponses, .azureOpenAI, .osaurus:
            if isOllamaProvider(provider) { return true }
            let lowered = provider.host.lowercased()
            let closedHosts = [
                "api.openai.com", "chatgpt.com", "api.anthropic.com",
                "generativelanguage.googleapis.com", "api.x.ai", "api.mistral.ai",
            ]
            return !closedHosts.contains(where: { lowered.contains($0) })
        }
    }

    /// Hosted OpenAI-compatible schemas that reject non-OpenAI extension sampler
    /// keys (`top_k`, `min_p`, `repetition_penalty`, `chat_template_kwargs`) with
    /// HTTP 400/422.
    static func supportsExtendedOpenAISamplers(
        providerType: RemoteProviderType,
        host: String
    ) -> Bool {
        switch providerType {
        case .azureOpenAI, .openAICodex, .anthropic, .gemini:
            return false
        case .osaurus, .osaurusRouter:
            return true
        case .openaiLegacy, .openResponses:
            let lowered = host.lowercased()
            let strictSamplerHosts = [
                "openai.com", "chatgpt.com", "mistral.ai", "groq.com",
                "x.ai", "deepseek.com", "perplexity.ai", "cerebras.ai", "cohere",
            ]
            return !strictSamplerHosts.contains(where: { lowered.contains($0) })
        }
    }

    private static func behavior(
        providerType: RemoteProviderType,
        host: String,
        model: String
    ) -> (Inbound, Outbound) {
        switch providerType {
        case .openaiLegacy, .azureOpenAI:
            // MiniMax M-series inlines reasoning as <think> in `content` and
            // leaves `reasoning_content` empty; match by host or model id so the
            // hosted API (api.minimax.io) and aggregators (AtlasCloud's
            // `minimaxai/*`) both resolve correctly.
            if matches(needle: "minimax", host: host, model: model) {
                return (.inlineThink, .embedAsThink)
            }
            // DeepSeek-family streams `reasoning_content` and needs it echoed.
            if matches(needle: "deepseek", host: host, model: model) {
                return (.separateField, .echoField)
            }
            return (.separateField, .strip)
        case .anthropic, .openResponses, .openAICodex, .gemini, .osaurus, .osaurusRouter:
            return (.separateField, .strip)
        }
    }

    private static func matches(needle: String, host: String, model: String) -> Bool {
        host.range(of: needle, options: .caseInsensitive) != nil
            || model.range(of: needle, options: .caseInsensitive) != nil
    }

    // MARK: - Outbound history transform

    /// Apply the outbound reasoning transform to assistant history messages.
    func transformOutbound(_ messages: [ChatMessage]) -> [ChatMessage] {
        switch outbound {
        case .echoField:
            return messages
        case .strip:
            return Self.strippingReasoning(messages)
        case .embedAsThink:
            return Self.embeddingReasoningAsThink(messages)
        }
    }

    /// Returns a copy of `messages` with `reasoning_content` cleared. Unchanged
    /// messages are returned as-is to avoid needless allocations.
    static func strippingReasoning(_ messages: [ChatMessage]) -> [ChatMessage] {
        messages.map { msg in
            guard msg.reasoning_content != nil else { return msg }
            return ChatMessage(
                role: msg.role,
                content: msg.content,
                tool_calls: msg.tool_calls,
                tool_call_id: msg.tool_call_id,
                reasoning_content: nil,
                reasoning_item_id: msg.reasoning_item_id,
                reasoning_encrypted: msg.reasoning_encrypted,
                responses_output_items: msg.responses_output_items
            )
        }
    }

    /// Returns a copy of `messages` with any `reasoning_content` folded into the
    /// message `content` as a leading `<think>...</think>` block and the
    /// `reasoning_content` field cleared. MiniMax's native OpenAI-compatible
    /// format expects the prior turn's think block preserved inside `content`.
    static func embeddingReasoningAsThink(_ messages: [ChatMessage]) -> [ChatMessage] {
        messages.map { msg in
            guard let reasoning = msg.reasoning_content else { return msg }
            let base = msg.content ?? ""
            let folded =
                reasoning.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? (base.isEmpty ? nil : base)
                : "<think>\n\(reasoning)\n</think>\n\(base)"
            return ChatMessage(
                role: msg.role,
                content: folded,
                tool_calls: msg.tool_calls,
                tool_call_id: msg.tool_call_id,
                reasoning_content: nil,
                reasoning_item_id: msg.reasoning_item_id,
                reasoning_encrypted: msg.reasoning_encrypted,
                responses_output_items: msg.responses_output_items
            )
        }
    }

    // MARK: - Request-side reasoning controls

    /// Whether a `reasoning: { effort }` object may be sent alongside
    /// `reasoning_effort` on the chat-completions request.
    var allowsReasoningObject: Bool {
        switch providerType {
        case .openaiLegacy:
            let lowered = host.lowercased()
            // Mistral's chat-completions schema accepts only the root-level
            // `reasoning_effort` string; a sibling `reasoning: { effort }`
            // object is rejected with HTTP 422 (`extra_forbidden`). OpenAI
            // proper likewise only reads `reasoning_effort` here.
            return !lowered.contains("openai.com") && !lowered.contains("mistral")
        case .azureOpenAI, .anthropic, .openResponses, .openAICodex, .gemini, .osaurus, .osaurusRouter:
            return false
        }
    }

    /// Hosted OpenAI-compatible APIs with strict request schemas (unknown
    /// fields are rejected) or their own reasoning switch. They never receive
    /// `chat_template_kwargs`.
    static let strictSchemaHosts = [
        "openai.com", "mistral.ai", "groq.com", "x.ai", "perplexity.ai", "googleapis.com",
        "anthropic.com", "cohere", "cerebras.ai", "venice.ai", "deepseek.com",
        // These hosted APIs expose their own reasoning controls. Do not add
        // self-hosted template options; mandatory-reasoning models also need
        // capability-aware handling before an off control can be selected.
        "fireworks.ai", "openrouter.ai",
    ]

    /// Whether the caller asked for reasoning off: `disableThinking`, or a
    /// direct-rail effort (`none`, `off`, `instruct`, ...).
    static func requestsReasoningOff(_ options: [String: ModelOptionValue]) -> Bool {
        if options["disableThinking"]?.boolValue == true { return true }
        guard let effort = options["reasoningEffort"]?.stringValue?
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        else { return false }
        return ["instruct", "chat", "none", "no_think", "nothink", "off", "disabled", "false"]
            .contains(effort)
    }

    /// Tri-state thinking toggle intent: `true` = disable thinking (`enable_thinking: false`),
    /// `false` = enable thinking (`enable_thinking: true`), `nil` = inherit model default.
    static func requestsThinkingDisableState(_ options: [String: ModelOptionValue]) -> Bool? {
        if let disabled = options["disableThinking"]?.boolValue {
            return disabled
        }
        guard let effort = options["reasoningEffort"]?.stringValue?
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        else { return nil }
        if ["instruct", "chat", "none", "no_think", "nothink", "off", "disabled", "false"]
            .contains(effort)
        {
            return true
        }
        return nil
    }

    /// Wire form of "reasoning off" for this provider. DeepSeek V4 reads a
    /// `thinking` object; self-hosted servers (vLLM, SGLang, llama.cpp,
    /// LM Studio) read `chat_template_kwargs.enable_thinking`, and silently
    /// ignore a DeepSeek-style flag (#3036). Ollama's `/v1` drops
    /// `chat_template_kwargs` and reads only `reasoning_effort: "none"`
    /// (#3435). Strict hosted schemas get nothing: they would reject the
    /// unknown field.
    func reasoningOffControls(
        disableThinking: Bool
    ) -> (thinking: ThinkingConfig?, templateKwargs: [String: Bool]?, effort: String?) {
        guard disableThinking else { return (nil, nil, nil) }
        return reasoningToggleControls(disableThinking: true, hasExplicitEffort: false)
    }

    /// Bidirectional wire controls for an explicit Thinking switch (`On` or `Off`).
    /// `disableThinking == nil` (`Inherit`) always emits `(nil, nil, nil)` so the
    /// upstream model's native default is preserved.
    func reasoningToggleControls(
        disableThinking: Bool?,
        hasExplicitEffort: Bool = false
    ) -> (thinking: ThinkingConfig?, templateKwargs: [String: Bool]?, effort: String?) {
        guard let disableThinking else { return (nil, nil, nil) }
        switch providerType {
        case .openaiLegacy:
            let lowered = host.lowercased()
            if lowered.contains("deepseek") {
                if disableThinking {
                    return (
                        DSV4ReasoningProfile.matches(modelId: model) ? ThinkingConfig(type: "disabled") : nil,
                        nil,
                        nil
                    )
                } else {
                    return (
                        DSV4ReasoningProfile.matches(modelId: model) ? ThinkingConfig(type: "enabled") : nil,
                        nil,
                        nil
                    )
                }
            }
            if Self.strictSchemaHosts.contains(where: { lowered.contains($0) }) { return (nil, nil, nil) }
            if isOllama {
                if disableThinking {
                    return (nil, nil, "none")
                } else {
                    // Ollama `/v1/chat/completions` maps non-"none" `reasoning_effort`
                    // into `ThinkValue{Value: true}` on boolean-thinking models
                    // (`qwen3.5`, `qwen4`, `deepseek-r1`, `gemma4`) and `"high"` on
                    // effort models when no explicit effort was supplied (#3657).
                    return (nil, nil, hasExplicitEffort ? nil : "high")
                }
            }
            return disableThinking ? (nil, ["enable_thinking": false], nil) : (nil, nil, nil)
        case .azureOpenAI, .anthropic, .openResponses, .openAICodex, .gemini, .osaurus, .osaurusRouter:
            return (nil, nil, nil)
        }
    }

    /// Translate a local reasoning-effort value into the on-the-wire
    /// `reasoning_effort` + `thinking` fields the target provider understands.
    func controls(effort: String?) -> (effort: String?, thinking: ThinkingConfig?) {
        // The router validates its published effort ids (Off included) and maps
        // them onto the upstream itself.
        if providerType == .osaurusRouter {
            let trimmed = effort?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return (trimmed?.isEmpty == false ? trimmed : nil, nil)
        }
        let translated = Self.dsv4Effort(host: host, model: model, effort: effort)
        let accepted = Self.acceptedEffort(
            providerType: providerType,
            host: host,
            effort: translated.effort
        )
        return (accepted, translated.thinking)
    }

    /// Filter a reasoning-effort value to what the provider accepts on the
    /// chat-completions request. DeepSeek only accepts a fixed alias set.
    static func acceptedEffort(
        providerType: RemoteProviderType,
        host: String,
        effort: String?
    ) -> String? {
        guard
            let effort = effort?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
            !effort.isEmpty
        else {
            return nil
        }

        switch providerType {
        case .openaiLegacy, .azureOpenAI:
            if host.lowercased().contains("deepseek") {
                let acceptedDeepSeekEfforts: Set<String> = ["low", "medium", "high", "max", "xhigh"]
                return acceptedDeepSeekEfforts.contains(effort) ? effort : nil
            }
            return effort
        case .anthropic, .openResponses, .openAICodex, .gemini, .osaurus, .osaurusRouter:
            return effort
        }
    }

    /// Downgrade `tool_choice` values the provider rejects while thinking
    /// mode is active.
    ///
    /// DeepSeek V4 (`deepseek-v4-pro`/`-flash`) enables thinking by default
    /// and returns HTTP 400 `"Thinking mode does not support this
    /// tool_choice"` for `tool_choice: "required"` and named-function
    /// choices; only `"auto"`/`"none"` are accepted. Forced choices work
    /// only in non-thinking mode, i.e. when `thinking: {"type":"disabled"}`
    /// is on the wire. This is a wire-compatibility translation of the same
    /// kind as the Anthropic `.required -> .any` mapping, not an
    /// output-shaping guard: the caller's intent ("call a tool now") is
    /// preserved as closely as the provider's thinking-mode contract allows.
    func sanitizedToolChoice(
        _ choice: ToolChoiceOption?,
        thinking: ThinkingConfig?,
        manualAnthropicThinking: Bool = false
    ) -> ToolChoiceOption? {
        guard let choice else { return nil }
        // Newer Claude generations reject forced tool use outright, on every
        // host that serves them (#3051); manual `enabled` thinking rejects it
        // on every Claude model.
        if Self.rejectsForcedToolChoice(model: model) || manualAnthropicThinking {
            switch choice {
            case .required, .function:
                return .auto
            case .auto, .none:
                return choice
            }
        }
        switch providerType {
        case .openaiLegacy, .azureOpenAI:
            break
        case .anthropic, .openResponses, .openAICodex, .gemini, .osaurus, .osaurusRouter:
            return choice
        }
        guard Self.matches(needle: "deepseek", host: host, model: model) else {
            return choice
        }
        // Thinking explicitly disabled (Instruct mode): forced choices are legal.
        guard thinking?.type != "disabled" else { return choice }

        switch choice {
        case .required, .function:
            return .auto
        case .auto, .none:
            return choice
        }
    }

    /// Claude models that return HTTP 400 "tool_choice: type \"tool\" and
    /// \"any\" are not supported for this model." Matched on the bare model id
    /// so OpenRouter (`anthropic/claude-sonnet-5.5`) and native
    /// (`claude-sonnet-5-5`) ids both hit. OpenRouter still advertises
    /// `tool_choice` for these models, so the limit cannot be discovered.
    static func rejectsForcedToolChoice(model: String) -> Bool {
        let bare =
            (model.lowercased().split(separator: "/").last.map(String.init) ?? model.lowercased())
            .replacingOccurrences(of: ".", with: "-")
        let prefixes = ["claude-opus-5-5", "claude-sonnet-5-5", "claude-fable-5", "claude-mythos-5"]
        return prefixes.contains(where: { bare.hasPrefix($0) })
    }

    /// Translate the local DSV4 `reasoningEffort` value into the wire fields.
    ///
    /// `DSV4ReasoningProfile` exposes `instruct` / `high` / `max`, but DeepSeek's
    /// public chat API only accepts `high`/`max` (plus `low`/`medium`/`xhigh`
    /// aliases) and toggles reasoning via a separate `thinking` object. Direct/off
    /// aliases (`instruct`, `no_think`, `none`, ...) are internal local-runtime
    /// controls, not portable wire values — stripped for every remote model; DSV4
    /// on a DeepSeek host additionally gets the `thinking.disabled` object.
    static func dsv4Effort(
        host: String,
        model: String,
        effort: String?
    ) -> (effort: String?, thinking: ThinkingConfig?) {
        guard
            let normalized = effort?
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased(), !normalized.isEmpty
        else {
            return (nil, nil)
        }
        // Mistral's public API genuinely accepts `reasoning_effort: "none"` as a
        // wire value (unlike DSV4's `instruct`/`no_think`/etc., which are local-
        // only runtime aliases every other remote schema rejects) — exempt it
        // before the generic direct-rail stripping below.
        guard !host.lowercased().contains("mistral") else {
            return (normalized, nil)
        }

        // The official OpenAI API likewise documents `none` as a real
        // reasoning effort for GPT-5.6 and some GPT-6 models (`none` … `max`);
        // stripping it here would silently re-enable the model's default
        // reasoning. Only `none` is exempted, and only for models whose
        // documented table has it on the official host — older OpenAI models
        // and the other direct-rail aliases stay local-only.
        if normalized == "none",
            host.lowercased().contains("openai.com"),
            ModelPickerItem.officialOpenAIAcceptsNoneEffort(modelId: model)
        {
            return (normalized, nil)
        }

        let isDirectRailEffort: Bool
        switch normalized {
        case "instruct", "chat", "none", "no_think", "nothink", "off", "disabled", "false":
            isDirectRailEffort = true
        default:
            isDirectRailEffort = false
        }
        guard isDirectRailEffort else { return (normalized, nil) }
        let thinking =
            host.lowercased().contains("deepseek")
                && DSV4ReasoningProfile.matches(modelId: model)
            ? ThinkingConfig(type: "disabled") : nil
        return (nil, thinking)
    }
}
