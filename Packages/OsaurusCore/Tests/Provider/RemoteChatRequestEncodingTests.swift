//
//  RemoteChatRequestEncodingTests.swift
//  osaurusTests
//
//  Pins the on-the-wire key-name choice between `max_tokens` and
//  `max_completion_tokens` for the openaiLegacy outbound path. Issue
//  #556 reported a 422 from Mistral ("Extra inputs are not permitted,
//  `max_completion_tokens`") because OpenAI-compatible third-party
//  providers reject OpenAI's newer parameter name. The encoder now
//  emits the widely-accepted `max_tokens` by default and only switches
//  to `max_completion_tokens` for the OpenAI reasoning-model families
//  (o-series, gpt-5+) that require it.
//

import Foundation
import Testing

@testable import OsaurusCore

@Suite("RemoteChatRequest encoding")
struct RemoteChatRequestEncodingTests {

    @Test func wireProbeCapturesSelectedProtocolEndpointAtRequestConstruction() async throws {
        let rows: [(RemoteProviderType, String)] = [
            (.openResponses, "/v1/responses"),
            (.openaiLegacy, "/v1/chat/completions"),
            (.anthropic, "/v1/messages"),
            (.gemini, "/v1/models/fixture-model:streamGenerateContent"),
        ]
        for (type, path) in rows {
            let service = RemoteProviderService(
                provider: RemoteProvider(
                    name: "wire-fixture", host: "example.test", providerProtocol: .https,
                    port: nil, basePath: "/v1", authType: .none, providerType: type
                ),
                models: ["fixture-model"], resolvedHeaders: [:]
            )
            let probe = WireTransportProbe()
            let built = try await WireTransportProbe.$current.withValue(probe) {
                try await service.buildURLRequest(for: Self.makeRequest(
                    model: "fixture-model", maxTokens: nil, stream: true
                ))
            }
            #expect(built.url?.path == path)
            #expect(probe.requestEndpointURL?.path == path)
            #expect(probe.requestEndpointURL?.query == nil)
            #expect(probe.snapshot().request == built.httpBody)
        }
    }

    @Test func encode_nonReasoningModel_usesMaxTokens() throws {
        let request = Self.makeRequest(model: "mistral-large-latest", maxTokens: 1024)
        let payload = try Self.encodeAsDictionary(request)

        #expect(payload["max_tokens"] as? Int == 1024)
        #expect(payload["max_completion_tokens"] == nil)
    }

    @Test func encode_openAINonReasoningModel_usesMaxTokens() throws {
        let request = Self.makeRequest(model: "gpt-4o-mini", maxTokens: 512)
        let payload = try Self.encodeAsDictionary(request)

        #expect(payload["max_tokens"] as? Int == 512)
        #expect(payload["max_completion_tokens"] == nil)
    }

    @Test func encode_openAIReasoningModel_usesMaxCompletionTokens() throws {
        let request = Self.makeRequest(model: "o1-mini", maxTokens: 2048)
        let payload = try Self.encodeAsDictionary(request)

        #expect(payload["max_completion_tokens"] as? Int == 2048)
        #expect(payload["max_tokens"] == nil)
    }

    @Test func encode_gpt5ReasoningModel_usesMaxCompletionTokens() throws {
        let request = Self.makeRequest(model: "gpt-5-nano", maxTokens: 4096)
        let payload = try Self.encodeAsDictionary(request)

        #expect(payload["max_completion_tokens"] as? Int == 4096)
        #expect(payload["max_tokens"] == nil)
    }

    /// GPT-6 Astra has no dotted minor (`gpt-6-astra`) but is a reasoning
    /// model like the rest of the gpt-5+ line: it must take the
    /// `max_completion_tokens` key and the request must not carry the
    /// sampler knobs Astra rejects.
    @Test func encode_gpt6Astra_usesMaxCompletionTokens() throws {
        let request = Self.makeRequest(model: "gpt-6-astra", maxTokens: 4096)
        let payload = try Self.encodeAsDictionary(request)

        #expect(payload["max_completion_tokens"] as? Int == 4096)
        #expect(payload["max_tokens"] == nil)

        // Official API-key route accepts every documented Astra effort.
        for effort in ["low", "medium", "high", "xhigh", "max"] {
            let (accepted, thinking) = RemoteProviderService.remoteChatReasoningControls(
                providerType: .openResponses,
                host: "api.openai.com",
                model: "gpt-6-astra",
                effort: effort
            )
            #expect(accepted == effort, "official API must accept \(effort)")
            #expect(thinking == nil)
        }
        // `none` is a GPT-5.6-only wire value; Astra rejects it, so the
        // direct-rail alias stays stripped even on the official host.
        let (none, _) = RemoteProviderService.remoteChatReasoningControls(
            providerType: .openResponses,
            host: "api.openai.com",
            model: "gpt-6-astra",
            effort: "none"
        )
        #expect(none == nil)
    }

    @Test func encode_nilMaxTokens_omitsBothKeys() throws {
        let request = Self.makeRequest(model: "mistral-small-latest", maxTokens: nil)
        let payload = try Self.encodeAsDictionary(request)

        #expect(payload["max_tokens"] == nil)
        #expect(payload["max_completion_tokens"] == nil)
    }

    // MARK: - Router idempotency key (double-billing guard)

    /// The router idempotency token rides the request BODY (so it's covered by
    /// the `sha256(body)` signature). A re-POST with the same key lets the
    /// router dedupe the charge.
    @Test func encode_includesIdempotencyKey_whenSet() throws {
        var request = Self.makeRequest(model: "venice/minimax-m3", maxTokens: 256)
        request.idempotencyKey = "run-abc:2"
        let payload = try Self.encodeAsDictionary(request)

        #expect(payload["idempotency_key"] as? String == "run-abc:2")
    }

    /// Non-router paths never set the key, so it must be omitted (some
    /// OpenAI-compat upstreams 422 on unknown top-level fields).
    @Test func encode_omitsIdempotencyKey_whenNil() throws {
        let request = Self.makeRequest(model: "gpt-4o-mini", maxTokens: 256)
        let payload = try Self.encodeAsDictionary(request)

        #expect(payload["idempotency_key"] == nil)
    }

    // MARK: - stream_options.include_usage (remote completion-token telemetry)

    /// When set, `stream_options` encodes as the nested OpenAI object so the
    /// upstream emits a final `usage` chunk we surface as completion tokens.
    @Test func encode_includesStreamOptions_whenSet() throws {
        var request = Self.makeRequest(model: "grok-4", maxTokens: 256)
        request.streamOptions = StreamOptions(include_usage: true)
        let payload = try Self.encodeAsDictionary(request)

        let streamOptions = payload["stream_options"] as? [String: Any]
        #expect(streamOptions?["include_usage"] as? Bool == true)
    }

    /// Default (nil) omits the key entirely, so every provider/path that does
    /// not opt in keeps its exact current wire bytes.
    @Test func encode_omitsStreamOptions_whenNil() throws {
        let request = Self.makeRequest(model: "gpt-4o-mini", maxTokens: 256)
        let payload = try Self.encodeAsDictionary(request)

        #expect(payload["stream_options"] == nil)
    }

    // MARK: - Parameter fidelity: seed / response_format

    /// Caller-supplied `seed` and JSON mode must reach the OpenAI-compat wire
    /// instead of being silently dropped (parameter-fidelity contract).
    @Test func encode_includesSeedAndResponseFormat_whenSet() throws {
        var request = Self.makeRequest(model: "gpt-4o-mini", maxTokens: 256)
        request.seed = 42
        request.response_format = ResponseFormat(type: "json_object")
        let payload = try Self.encodeAsDictionary(request)

        #expect(payload["seed"] as? Int == 42)
        let responseFormat = payload["response_format"] as? [String: Any]
        #expect(responseFormat?["type"] as? String == "json_object")
    }

    /// Default (nil) omits both keys so existing wire bytes are unchanged for
    /// requests that never set them (strict upstreams 422 on unknown nulls).
    @Test func encode_omitsSeedAndResponseFormat_whenNil() throws {
        let request = Self.makeRequest(model: "gpt-4o-mini", maxTokens: 256)
        let payload = try Self.encodeAsDictionary(request)

        #expect(payload["seed"] == nil)
        #expect(payload["response_format"] == nil)
    }

    /// Gemini has no top-level OpenAI fields; seed and JSON mode map into
    /// `generationConfig.seed` / `generationConfig.responseMimeType`.
    @Test func geminiRequest_mapsSeedAndJSONModeIntoGenerationConfig() throws {
        var request = Self.makeRequest(model: "gemini-2.0-flash", maxTokens: 256)
        request.seed = 7
        request.response_format = ResponseFormat(type: "json_object")
        let payload = try Self.encodeAsDictionary(request.toGeminiRequest())

        let config = payload["generationConfig"] as? [String: Any]
        #expect(config?["seed"] as? Int == 7)
        #expect(config?["responseMimeType"] as? String == "application/json")
    }

    /// Without seed/JSON mode, Gemini's generationConfig keeps its exact
    /// current shape (no new keys appear).
    @Test func geminiRequest_omitsSeedAndMimeType_whenUnset() throws {
        let request = Self.makeRequest(model: "gemini-2.0-flash", maxTokens: 256)
        let payload = try Self.encodeAsDictionary(request.toGeminiRequest())

        let config = payload["generationConfig"] as? [String: Any]
        #expect(config?["seed"] == nil)
        #expect(config?["responseMimeType"] == nil)
    }

    /// The picker's effort reaches native Gemini as `thinkingLevel` on
    /// Gemini 3 and as a `thinkingBudget` on 2.5 (#3108).
    @Test func geminiRequest_mapsReasoningEffortIntoThinkingConfig() throws {
        let level = try Self.encodeAsDictionary(
            Self.makeRequest(model: "gemini-3.8-flash", maxTokens: nil, reasoningEffort: "high").toGeminiRequest()
        )
        let levelThinking = (level["generationConfig"] as? [String: Any])?["thinkingConfig"] as? [String: Any]
        #expect(levelThinking?["thinkingLevel"] as? String == "high")
        #expect(levelThinking?["thinkingBudget"] == nil)

        let budget = try Self.encodeAsDictionary(
            Self.makeRequest(model: "gemini-2.5-flash", maxTokens: nil, reasoningEffort: "low").toGeminiRequest()
        )
        let budgetThinking = (budget["generationConfig"] as? [String: Any])?["thinkingConfig"] as? [String: Any]
        #expect(budgetThinking?["thinkingBudget"] as? Int == 1024)
        #expect(budgetThinking?["thinkingLevel"] == nil)
    }

    /// An effort the model does not document (3 Pro has no `medium`) and
    /// models with no contract send no thinkingConfig at all.
    @Test func geminiRequest_omitsThinkingConfig_whenEffortUnsupported() throws {
        for (model, effort) in [("gemini-3-pro-preview", "medium"), ("gemini-2.0-flash", "high"), ("gemini-3.8-flash", nil)] {
            let payload = try Self.encodeAsDictionary(
                Self.makeRequest(model: model, maxTokens: 256, reasoningEffort: effort).toGeminiRequest()
            )
            let config = payload["generationConfig"] as? [String: Any]
            #expect(config?["thinkingConfig"] == nil, "\(model) \(effort ?? "nil")")
        }
    }

    /// Nano Banana 3 rejects sampler parameters (`temperature`, `topP`, `topK`, `seed`),
    /// `maxOutputTokens`, structured outputs, and custom `tools`/`toolConfig` with HTTP 400.
    /// It encodes only valid Gemini `v1beta` `imageConfig` fields (`aspectRatio`, `imageSize`,
    /// `background`, `task` — never `imageOutputOptions`) and `thinkingConfig.thinkingLevel`,
    /// and drops `TRANSPARENT` when `task == "SVG_LAYERING"`.
    @Test func geminiRequest_nanoBanana3_stripsUnsupportedFieldsAndEncodesImageConfig() throws {
        func makeNB3Request(modelOptions: [String: ModelOptionValue]) -> RemoteChatRequest {
            var request = RemoteChatRequest(
                model: "gemini-nano-banana-3",
                messages: [ChatMessage(role: "user", content: "Draw an icon")],
                temperature: 0.7,
                max_completion_tokens: 1024,
                stream: false,
                top_p: 0.9,
                frequency_penalty: nil,
                presence_penalty: nil,
                stop: nil,
                tools: [
                    Tool(
                        type: "function",
                        function: ToolFunction(name: "test_fn", description: "desc", parameters: nil)
                    )
                ],
                tool_choice: nil,
                reasoning_effort: "high",
                reasoning: nil,
                thinking: nil,
                modelOptions: modelOptions,
                veniceParameters: nil
            )
            request.seed = 42
            request.response_format = ResponseFormat(type: "json_object")
            return request
        }

        let request = makeNB3Request(modelOptions: [
            "aspectRatio": .string("16:9"),
            "imageSize": .string("8K"),
            "imageBackground": .string("transparent"),
            "imageTask": .string("generate"),
            "outputType": .string("imageOnly"),
        ])

        let payload = try Self.encodeAsDictionary(request.toGeminiRequest())
        #expect(payload["tools"] == nil)
        #expect(payload["toolConfig"] == nil)

        let config = try #require(payload["generationConfig"] as? [String: Any])
        #expect(config["temperature"] == nil)
        #expect(config["maxOutputTokens"] == nil)
        #expect(config["topP"] == nil)
        #expect(config["topK"] == nil)
        #expect(config["seed"] == nil)
        #expect(config["responseMimeType"] == nil)
        #expect(config["responseJsonSchema"] == nil)
        #expect(config["responseModalities"] as? [String] == ["IMAGE"])

        let thinking = try #require(config["thinkingConfig"] as? [String: Any])
        #expect(thinking["thinkingLevel"] as? String == "HIGH")

        let imageConfig = try #require(config["imageConfig"] as? [String: Any])
        #expect(imageConfig["aspectRatio"] as? String == "16:9")
        #expect(imageConfig["imageSize"] as? String == "8K")
        #expect(imageConfig["background"] as? String == "TRANSPARENT")
        #expect(imageConfig["task"] == nil)
        #expect(imageConfig["imageOutputOptions"] == nil)
        #expect(Set(imageConfig.keys).isSubset(of: ["aspectRatio", "imageSize", "background", "task"]))

        // Guard documented incompatibility: SVG_LAYERING cannot combine with TRANSPARENT.
        let svgRequest = makeNB3Request(modelOptions: [
            "aspectRatio": .string("16:9"),
            "imageSize": .string("8K"),
            "imageBackground": .string("transparent"),
            "imageTask": .string("svgLayering"),
            "outputType": .string("imageOnly"),
        ])
        let svgPayload = try Self.encodeAsDictionary(svgRequest.toGeminiRequest())
        let svgImageConfig = try #require(
            (svgPayload["generationConfig"] as? [String: Any])?["imageConfig"] as? [String: Any]
        )
        #expect(svgImageConfig["task"] as? String == "SVG_LAYERING")
        #expect(svgImageConfig["background"] == nil)
        #expect(svgImageConfig["imageOutputOptions"] == nil)
    }

    /// `SVG_LAYERING` returns `[image/svg+xml, image/png]` inline parts.
    /// `imageMarkdown` must persist `image/svg+xml` as a clickable file link rather than
    /// a broken `data:image/svg+xml` image URI that NSImage cannot decode.
    @Test func geminiImageMarkdown_persistsSVGAsFileLinkInsteadOfDataURI() {
        let svg = "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"16\" height=\"16\"><rect width=\"16\" height=\"16\"/></svg>"
        let inline = GeminiInlineData(mimeType: "image/svg+xml", data: Data(svg.utf8).base64EncodedString())
        let markdown = RemoteProviderService.imageMarkdown(inline, thoughtSignature: nil)
        #expect(!markdown.contains("data:image/svg+xml"))
        #expect(markdown.contains(".svg"))
    }

    /// Raster Gemini inline images must persist to local `file://` URLs so Chat never
    /// streams multi-megabyte raw base64 into `NSTextView`, and `extractInlineImages`
    /// must round-trip both `file://` and legacy `data:` markdown back into `inlineData`.
    @Test func geminiImageMarkdown_persistsRasterAsFileURLAndRoundTripsWithThoughtSignature() throws {
        let pngBytes = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x00, 0x00, 0x0D])
        let expectedB64 = pngBytes.base64EncodedString()
        let inline = GeminiInlineData(mimeType: "image/png", data: expectedB64)

        let markdown = RemoteProviderService.imageMarkdown(inline, thoughtSignature: "sig123456")
        #expect(!markdown.contains("data:image/png;base64,"))
        #expect(markdown.contains("![image|ts:sig123456](file://"))
        #expect(markdown.contains(".png)"))

        let extracted = RemoteProviderService.extractInlineImages(from: "Here it is:" + markdown)
        #expect(extracted.count == 2)
        if case .inlineData(let roundTripped) = extracted[1].content {
            #expect(roundTripped.mimeType == "image/png")
            #expect(roundTripped.data == expectedB64)
            #expect(extracted[1].thoughtSignature == "sig123456")
        } else {
            Issue.record("Expected inlineData part from file:// markdown")
        }

        // Legacy data: URI extraction remains supported for saved transcripts.
        let legacy = RemoteProviderService.extractInlineImages(
            from: "\n\n![image|ts:legacySig](data:image/png;base64,\(expectedB64))\n\n"
        )
        #expect(legacy.count == 1)
        if case .inlineData(let legacyInline) = legacy[0].content {
            #expect(legacyInline.mimeType == "image/png")
            #expect(legacyInline.data == expectedB64)
            #expect(legacy[0].thoughtSignature == "legacySig")
        } else {
            Issue.record("Expected inlineData part from legacy data: markdown")
        }
    }

    // MARK: - Dropped-media rejection (Anthropic/Gemini wire)

    /// Audio and video parts have no Anthropic/Gemini wire mapping and were
    /// previously dropped without a trace; the guard must reject them with a
    /// typed error instead.
    @Test func rejectDroppedMediaInputs_throwsForAudioAndVideo() {
        let audioMessage = ChatMessage(
            role: "user",
            content: "transcribe this",
            contentParts: [
                .text("transcribe this"),
                .audioInput(data: "AAAA", format: "wav"),
            ]
        )
        #expect(throws: RemoteProviderServiceError.self) {
            try RemoteProviderService.rejectDroppedMediaInputs(
                in: [audioMessage],
                wireName: "Anthropic"
            )
        }

        let videoMessage = ChatMessage(
            role: "user",
            content: nil,
            contentParts: [.videoUrl(url: "data:video/mp4;base64,AAAA")]
        )
        #expect(throws: RemoteProviderServiceError.self) {
            try RemoteProviderService.rejectDroppedMediaInputs(
                in: [videoMessage],
                wireName: "Gemini"
            )
        }
    }

    /// Text and image parts are fully supported on both wires and must pass.
    @Test func rejectDroppedMediaInputs_allowsTextAndImages() throws {
        let messages = [
            ChatMessage(role: "user", content: "hello"),
            ChatMessage(
                role: "user",
                content: "look at this",
                contentParts: [
                    .text("look at this"),
                    .imageUrl(url: "data:image/png;base64,AAAA", detail: nil),
                ]
            ),
        ]
        try RemoteProviderService.rejectDroppedMediaInputs(in: messages, wireName: "Anthropic")
        try RemoteProviderService.rejectDroppedMediaInputs(in: messages, wireName: "Gemini")
    }

    /// Only the genuinely OpenAI Chat-Completions `/chat/completions` upstreams
    /// (xAI/Grok + OpenAI-compatible third parties via `.openaiLegacy`, and
    /// Azure OpenAI) request usage. The router carries billed tokens in its own
    /// summary frame; Anthropic/Gemini/Responses/Codex use other shapes.
    @Test func requestsStreamUsageOptions_truthTable() {
        #expect(RemoteProviderService.requestsStreamUsageOptions(providerType: .openaiLegacy))
        #expect(RemoteProviderService.requestsStreamUsageOptions(providerType: .azureOpenAI))
        #expect(!RemoteProviderService.requestsStreamUsageOptions(providerType: .osaurus))
        #expect(!RemoteProviderService.requestsStreamUsageOptions(providerType: .osaurusRouter))
        #expect(!RemoteProviderService.requestsStreamUsageOptions(providerType: .anthropic))
        #expect(!RemoteProviderService.requestsStreamUsageOptions(providerType: .gemini))
        #expect(!RemoteProviderService.requestsStreamUsageOptions(providerType: .openResponses))
        #expect(!RemoteProviderService.requestsStreamUsageOptions(providerType: .openAICodex))
    }

    @Test func routerImplicitMaxTokens_forwardsChatDefaultToAvoidUpstream1024Cap() {
        let params = GenerationParameters(
            temperature: nil,
            maxTokens: 16_384,
            maxTokensExplicit: false
        )

        #expect(
            RemoteProviderService.remoteChatMaxTokens(
                providerType: .osaurusRouter,
                parameters: params
            ) == 16_384
        )
    }

    @Test func nonRouterImplicitMaxTokens_preservesProviderDefault() {
        let params = GenerationParameters(
            temperature: nil,
            maxTokens: 16_384,
            maxTokensExplicit: false
        )

        #expect(
            RemoteProviderService.remoteChatMaxTokens(
                providerType: .openaiLegacy,
                parameters: params
            ) == nil
        )
    }

    @Test func anthropicImplicitMaxTokens_forwardsResolvedChatBudget() {
        let params = GenerationParameters(
            temperature: nil,
            maxTokens: 16_384,
            maxTokensExplicit: false
        )

        #expect(
            RemoteProviderService.remoteChatMaxTokens(
                providerType: .anthropic,
                parameters: params
            ) == 16_384
        )
    }

    @Test func anthropicImplicitMaxTokens_usesTheModelsOwnLimitWhereTheWindowHasRoom() {
        let cap = { (modelMax: Int?, window: Int?, prompt: Int) in
            RemoteProviderService.anthropicImplicitMaxTokens(
                resolved: 16_384, modelMaxTokens: modelMax, contextWindow: window, estimatedPromptTokens: prompt)
        }
        #expect(cap(64_000, 200_000, 20_000) == 64_000)
        #expect(cap(64_000, 200_000, 120_000) == 50_000, "room left in 85% of the window")
        #expect(cap(64_000, 200_000, 190_000) == 16_384, "never below the chat-wide budget")
        #expect(cap(8_192, 200_000, 0) == 16_384, "a smaller published limit is not a raise")
        #expect(cap(nil, 200_000, 0) == 16_384)
        #expect(cap(64_000, nil, 0) == 16_384, "no window, no way to check the room")
    }

    /// Adaptive-thinking Claude generations return HTTP 400 "`temperature` is
    /// deprecated for this model." — the encoder must omit the sampler knobs
    /// for them (opus-5 included) while older dated snapshots keep them.
    @Test func anthropicRequest_omitsSamplerKnobsForAdaptiveThinkingModels() throws {
        for model in ["claude-opus-5", "claude-sonnet-5", "claude-fable-5-1", "anthropic/claude-opus-5"] {
            let anthropic = Self.makeRequest(model: model, maxTokens: 1024).toAnthropicRequest()
            #expect(anthropic.temperature == nil, "\(model) must not carry temperature")
            #expect(anthropic.top_p == nil, "\(model) must not carry top_p")
        }
        let legacy = Self.makeRequest(model: "claude-haiku-4-5", maxTokens: 1024).toAnthropicRequest()
        // Float(0.7) widened to Double — compare with tolerance.
        let legacyTemperature = try #require(legacy.temperature)
        #expect(abs(legacyTemperature - 0.7) < 0.0001)
    }

    @Test func anthropicStreamingToolsEnableEagerInputStreaming() throws {
        let streaming = Self.makeRequest(
            model: "claude-fable-5",
            maxTokens: 16_384,
            tools: [Self.weatherTool],
            stream: true
        ).toAnthropicRequest()
        let buffered = Self.makeRequest(
            model: "claude-fable-5",
            maxTokens: 16_384,
            tools: [Self.weatherTool],
            stream: false
        ).toAnthropicRequest()
        let streamingWire = try Self.encodeAsDictionary(streaming)
        let wireTools = try #require(streamingWire["tools"] as? [[String: Any]])

        #expect(streaming.max_tokens == 16_384)
        #expect(streaming.tools?.first?.eager_input_streaming == true)
        #expect(wireTools.first?["eager_input_streaming"] as? Bool == true)
        #expect(buffered.tools?.first?.eager_input_streaming == nil)
    }

    @Test func openResponsesRequest_defaultSingleUserMessage_usesTextShorthand() throws {
        let request = Self.makeRequest(model: "gpt-5.2", maxTokens: 1024)
        let responsesRequest = try request.toOpenResponsesRequest()
        let payload = try Self.encodeAsDictionary(responsesRequest)

        #expect(payload["input"] as? String == "hi")
    }

    /// A two-turn tool loop must re-send the captured reasoning item
    /// (id + encrypted_content) immediately BEFORE the assistant's
    /// function_call, so a reasoning model resumes its chain instead of
    /// re-deriving it.
    @Test func openResponsesRequest_reEmitsReasoningItemBeforeFunctionCall() throws {
        let request = RemoteChatRequest(
            model: "gpt-5.2",
            messages: [
                ChatMessage(role: "user", content: "what's the weather?"),
                ChatMessage(
                    role: "assistant",
                    content: nil,
                    tool_calls: [
                        ToolCall(
                            id: "call_1",
                            type: "function",
                            function: ToolCallFunction(name: "get_weather", arguments: "{}")
                        )
                    ],
                    tool_call_id: nil,
                    reasoning_content: nil,
                    reasoning_item_id: "rs_abc123",
                    reasoning_encrypted: "ENCRYPTED_BLOB"
                ),
                ChatMessage(role: "tool", content: "sunny", tool_calls: nil, tool_call_id: "call_1"),
            ],
            temperature: nil,
            max_completion_tokens: nil,
            stream: false,
            top_p: nil,
            frequency_penalty: nil,
            presence_penalty: nil,
            stop: nil,
            tools: nil,
            tool_choice: nil,
            reasoning_effort: nil,
            reasoning: nil,
            thinking: nil,
            modelOptions: [:],
            veniceParameters: nil
        )

        let responsesRequest = try request.toOpenResponsesRequest(alwaysUseInputItems: true)
        guard case .items(let items) = responsesRequest.input else {
            Issue.record("expected items input")
            return
        }

        // Find the reasoning item and the function call; reasoning must precede it.
        let reasoningIndex = items.firstIndex { item in
            if case .reasoning = item { return true }
            return false
        }
        let functionCallIndex = items.firstIndex { item in
            if case .functionCall = item { return true }
            return false
        }
        let reasoningIdx = try #require(reasoningIndex, "no reasoning input item emitted")
        let funcIdx = try #require(functionCallIndex, "no function_call input item emitted")
        #expect(reasoningIdx < funcIdx, "reasoning item must come before its function_call")

        // Verify the emitted reasoning item carries id + encrypted_content.
        if case .reasoning(let reasoning) = items[reasoningIdx] {
            #expect(reasoning.id == "rs_abc123")
            #expect(reasoning.encrypted_content == "ENCRYPTED_BLOB")
            #expect(reasoning.type == "reasoning")
        } else {
            Issue.record("item at reasoning index was not a reasoning item")
        }

        // The encoded payload contains the reasoning item with its blob.
        let payload = try Self.encodeAsDictionary(responsesRequest)
        let inputArray = try #require(payload["input"] as? [[String: Any]])
        let reasoningDict = inputArray.first { ($0["type"] as? String) == "reasoning" }
        let reasoningObj = try #require(reasoningDict)
        #expect(reasoningObj["id"] as? String == "rs_abc123")
        #expect(reasoningObj["encrypted_content"] as? String == "ENCRYPTED_BLOB")
    }

    /// A plain-answer turn (no tool call) must also re-send the captured
    /// reasoning item immediately BEFORE the assistant message, so a reasoning
    /// model resumes its chain on follow-ups that didn't end in a tool call.
    @Test func openResponsesRequest_reEmitsReasoningItemBeforeAssistantMessage() throws {
        let request = RemoteChatRequest(
            model: "gpt-5.2",
            messages: [
                ChatMessage(role: "user", content: "explain quicksort"),
                ChatMessage(
                    role: "assistant",
                    content: "Quicksort partitions around a pivot...",
                    tool_calls: nil,
                    tool_call_id: nil,
                    reasoning_content: nil,
                    reasoning_item_id: "rs_text1",
                    reasoning_encrypted: "TEXT_BLOB"
                ),
                ChatMessage(role: "user", content: "what's its worst case?"),
            ],
            temperature: nil,
            max_completion_tokens: nil,
            stream: false,
            top_p: nil,
            frequency_penalty: nil,
            presence_penalty: nil,
            stop: nil,
            tools: nil,
            tool_choice: nil,
            reasoning_effort: nil,
            reasoning: nil,
            thinking: nil,
            modelOptions: [:],
            veniceParameters: nil
        )

        let responsesRequest = try request.toOpenResponsesRequest(alwaysUseInputItems: true)
        guard case .items(let items) = responsesRequest.input else {
            Issue.record("expected items input")
            return
        }

        let reasoningIdx = try #require(
            items.firstIndex { if case .reasoning = $0 { return true } else { return false } },
            "no reasoning input item emitted"
        )
        let assistantMsgIdx = try #require(
            items.firstIndex { item in
                if case .message(let m) = item, m.role == "assistant" { return true }
                return false
            },
            "no assistant message input item emitted"
        )
        #expect(reasoningIdx < assistantMsgIdx, "reasoning item must precede the assistant message")
        if case .reasoning(let reasoning) = items[reasoningIdx] {
            #expect(reasoning.id == "rs_text1")
            #expect(reasoning.encrypted_content == "TEXT_BLOB")
        } else {
            Issue.record("item at reasoning index was not a reasoning item")
        }
    }

    /// When no reasoning item was captured (non-reasoning provider), the
    /// function_call history is emitted without a stray reasoning item.
    @Test func openResponsesRequest_omitsReasoningItem_whenNoneCaptured() throws {
        let request = RemoteChatRequest(
            model: "gpt-5.2",
            messages: [
                ChatMessage(role: "user", content: "hi"),
                ChatMessage(
                    role: "assistant",
                    content: nil,
                    tool_calls: [
                        ToolCall(
                            id: "call_1",
                            type: "function",
                            function: ToolCallFunction(name: "noop", arguments: "{}")
                        )
                    ],
                    tool_call_id: nil
                ),
                ChatMessage(role: "tool", content: "ok", tool_calls: nil, tool_call_id: "call_1"),
            ],
            temperature: nil,
            max_completion_tokens: nil,
            stream: false,
            top_p: nil,
            frequency_penalty: nil,
            presence_penalty: nil,
            stop: nil,
            tools: nil,
            tool_choice: nil,
            reasoning_effort: nil,
            reasoning: nil,
            thinking: nil,
            modelOptions: [:],
            veniceParameters: nil
        )

        let responsesRequest = try request.toOpenResponsesRequest(alwaysUseInputItems: true)
        guard case .items(let items) = responsesRequest.input else {
            Issue.record("expected items input")
            return
        }
        let hasReasoning = items.contains { item in
            if case .reasoning = item { return true }
            return false
        }
        #expect(!hasReasoning, "no reasoning item should be emitted when none was captured")
    }

    /// A reasoning request must ask for a human-readable summary
    /// (`reasoning.summary == "auto"`). Without it the Responses API returns
    /// only the opaque `encrypted_content` blob and the Think panel stays
    /// empty — the user sees no reasoning.
    @Test func openResponsesRequest_reasoningModelRequestsSummary() throws {
        let request = Self.makeRequest(
            model: "gpt-5.5",
            maxTokens: 1024,
            reasoningEffort: "high"
        )
        let responsesRequest = try request.toOpenResponsesRequest(alwaysUseInputItems: true)
        let payload = try Self.encodeAsDictionary(responsesRequest)
        let reasoning = try #require(payload["reasoning"] as? [String: Any])
        #expect(reasoning["effort"] as? String == "high")
        #expect(reasoning["summary"] as? String == "auto")
    }

    @Test func openResponsesRequest_forcedInputItems_usesList() throws {
        let request = Self.makeRequest(model: "gpt-5.2", maxTokens: 1024)
        let responsesRequest = try request.toCodexOpenResponsesRequest()
        let payload = try Self.encodeAsDictionary(responsesRequest)

        #expect(payload["input"] is [[String: Any]])
    }

    @Test func openResponsesRequest_encodesStatelessCacheAndJSONContracts() throws {
        var request = Self.makeRequest(
            model: "gpt-5.6-sol",
            maxTokens: 1024,
            reasoningEffort: "high"
        )
        request.promptCacheKey = "osaurus-session-123"
        request.response_format = ResponseFormat(type: "json_object")

        let payload = try Self.encodeAsDictionary(try request.toOpenResponsesRequest())
        #expect(payload["store"] as? Bool == false)
        #expect(payload["include"] as? [String] == ["reasoning.encrypted_content"])
        #expect(payload["prompt_cache_key"] as? String == "osaurus-session-123")
        let reasoning = try #require(payload["reasoning"] as? [String: Any])
        #expect(reasoning["context"] == nil)
        let text = try #require(payload["text"] as? [String: Any])
        let format = try #require(text["format"] as? [String: Any])
        #expect(format["type"] as? String == "json_object")
    }

    @Test func openResponsesRequest_preservesImageDetailAndRejectsDroppedMedia() throws {
        let imageRequest = Self.makeRequest(
            model: "gpt-5.6-sol",
            maxTokens: 1024,
            messages: [
                ChatMessage(
                    role: "user",
                    content: "inspect",
                    contentParts: [
                        .text("inspect"),
                        .imageUrl(url: "data:image/png;base64,AAAA", detail: "original"),
                    ]
                )
            ]
        )
        let imagePayload = try Self.encodeAsDictionary(
            try imageRequest.toOpenResponsesRequest(alwaysUseInputItems: true)
        )
        let input = try #require(imagePayload["input"] as? [[String: Any]])
        let content = try #require(input.first?["content"] as? [[String: Any]])
        let image = try #require(content.first { ($0["type"] as? String) == "input_image" })
        #expect(image["detail"] as? String == "original")

        let audioRequest = Self.makeRequest(
            model: "gpt-5.6-sol",
            maxTokens: 1024,
            messages: [
                ChatMessage(
                    role: "user",
                    content: "listen",
                    contentParts: [
                        .text("listen"),
                        .audioInput(data: "AAAA", format: "wav"),
                    ]
                )
            ]
        )
        #expect(throws: RemoteProviderServiceError.self) {
            try audioRequest.toOpenResponsesRequest()
        }
    }

    @Test func openResponsesRequest_replaysProviderNativeItemsVerbatim() throws {
        let nativeItem = JSONValue.object([
            "type": .string("message"),
            "id": .string("msg_123"),
            "status": .string("completed"),
            "role": .string("assistant"),
            "phase": .string("final_answer"),
            "content": .array([
                .object([
                    "type": .string("output_text"),
                    "text": .string("done"),
                ])
            ]),
        ])
        let request = Self.makeRequest(
            model: "gpt-5.6-sol",
            maxTokens: 1024,
            messages: [
                ChatMessage(role: "user", content: "work"),
                ChatMessage(
                    role: "assistant",
                    content: "done",
                    tool_calls: nil,
                    tool_call_id: nil,
                    responses_output_items: [nativeItem]
                ),
                ChatMessage(role: "user", content: "continue"),
            ]
        )

        let payload = try Self.encodeAsDictionary(
            try request.toOpenResponsesRequest(alwaysUseInputItems: true)
        )
        let input = try #require(payload["input"] as? [[String: Any]])
        let replayed = try #require(input.first { ($0["id"] as? String) == "msg_123" })
        #expect(replayed["phase"] as? String == "final_answer")
        #expect(replayed["status"] as? String == "completed")
    }

    @Test func openResponsesRequest_setsStrictOnlyForCompatibleSchemas() throws {
        let strictTool = Tool(
            type: "function",
            function: ToolFunction(
                name: "lookup",
                description: nil,
                parameters: .object([
                    "type": .string("object"),
                    "additionalProperties": .bool(false),
                    "required": .array([.string("query")]),
                    "properties": .object([
                        "query": .object(["type": .string("string")])
                    ]),
                ])
            )
        )
        let request = Self.makeRequest(
            model: "gpt-5.6-sol",
            maxTokens: 1024,
            tools: [strictTool, Self.weatherTool]
        )
        let payload = try Self.encodeAsDictionary(try request.toOpenResponsesRequest())
        let tools = try #require(payload["tools"] as? [[String: Any]])
        #expect(tools.first { ($0["name"] as? String) == "lookup" }?["strict"] as? Bool == true)
        #expect(
            tools.first { ($0["name"] as? String) == "get_weather" }?["strict"] as? Bool == false
        )
        #expect(payload["parallel_tool_calls"] as? Bool == true)
    }

    @Test func openResponsesStream_surfacesFailuresRefusalsItemsAndUsage() throws {
        var failureState = RemoteProviderService.StreamingState(
            stopSequences: [],
            trackContent: false
        )
        let failure = Data(
            #"{"type":"response.failed","response":{"error":{"code":"server_error","message":"backend unavailable"}}}"#.utf8
        )
        let failureOutcome = try RemoteProviderService.handleOpenResponsesEvent(
            failure,
            state: &failureState,
            yield: { _ in }
        )
        if case .finishWithError(let error) = failureOutcome {
            #expect(error.localizedDescription.contains("backend unavailable"))
        } else {
            Issue.record("response.failed must terminate with the provider error")
        }

        var refusalState = RemoteProviderService.StreamingState(
            stopSequences: [],
            trackContent: false
        )
        _ = try RemoteProviderService.handleOpenResponsesEvent(
            Data(#"{"type":"response.refusal.delta","delta":"unsafe "}"#.utf8),
            state: &refusalState,
            yield: { _ in }
        )
        let refusalOutcome = try RemoteProviderService.handleOpenResponsesEvent(
            Data(#"{"type":"response.refusal.done","refusal":"unsafe request"}"#.utf8),
            state: &refusalState,
            yield: { _ in }
        )
        if case .finishWithError(let error) = refusalOutcome {
            #expect(error.localizedDescription.contains("unsafe request"))
        } else {
            Issue.record("response.refusal.done must not become an empty success")
        }

        var completedState = RemoteProviderService.StreamingState(
            stopSequences: [],
            trackContent: false
        )
        var yielded: [String] = []
        let completed = Data(
            #"""
            {"type":"response.completed","response":{
              "usage":{"input_tokens":120,"output_tokens":7,"total_tokens":127,
                "input_tokens_details":{"cached_tokens":80}},
              "output":[{"type":"message","id":"msg_done","status":"completed",
                "role":"assistant","phase":"final_answer",
                "content":[{"type":"output_text","text":"done"}]}]
            }}
            """#.utf8
        )
        let completedOutcome = try RemoteProviderService.handleOpenResponsesEvent(
            completed,
            state: &completedState,
            yield: { yielded.append($0) }
        )
        if case .finishNormal = completedOutcome {
            // expected
        } else {
            Issue.record("response.completed must finish normally")
        }
        #expect(completedState.providerUsage?.prompt_tokens == 120)
        #expect(completedState.providerUsage?.completion_tokens == 7)
        #expect(completedState.providerCachedInputTokens == 80)
        let rawItem = try #require(
            yielded.compactMap(StreamingResponsesOutputItemHint.decode).first
        )
        if case .object(let object) = rawItem {
            #expect(object["phase"] == .string("final_answer"))
        } else {
            Issue.record("completed output item was not preserved as JSON")
        }

        let nonStreamingRefusal = Data(
            #"""
            {"id":"resp_1","object":"response","created_at":1,"status":"completed",
             "model":"gpt-5.6-sol","output":[{"type":"message","id":"msg_1",
             "status":"completed","role":"assistant","content":[
             {"type":"refusal","refusal":"policy blocked"}]}]}
            """#.utf8
        )
        #expect(throws: RemoteProviderServiceError.self) {
            try RemoteProviderService.parseResponse(
                nonStreamingRefusal,
                providerType: .openResponses
            )
        }
    }

    @Test func openResponsesRequest_decodesOpenAIStyleMessageItemWithoutType() throws {
        let data = Data(
            #"""
            {
              "model": "foundation",
              "input": [
                {
                  "role": "user",
                  "content": "Hello!"
                }
              ],
              "stream": false
            }
            """#.utf8
        )

        let responsesRequest = try JSONDecoder().decode(OpenResponsesRequest.self, from: data)
        let chatRequest = responsesRequest.toChatCompletionRequest()
        let payload = try Self.encodeAsDictionary(responsesRequest)
        let input = try #require(payload["input"] as? [[String: Any]])
        let item = try #require(input.first)

        #expect(chatRequest.messages.map(\.role) == ["user"])
        #expect(chatRequest.messages.first?.content == "Hello!")
        #expect(item["type"] as? String == "message")
    }

    @Test func openResponsesRequest_rejectsExplicitNullMessageType() throws {
        let data = Data(
            #"""
            {
              "model": "foundation",
              "input": [
                {
                  "type": null,
                  "role": "user",
                  "content": "Hello!"
                }
              ],
              "stream": false
            }
            """#.utf8
        )

        #expect(throws: DecodingError.self) {
            try JSONDecoder().decode(OpenResponsesRequest.self, from: data)
        }
    }

    @Test func openResponsesRequest_preservesUnknownExplicitItemType() throws {
        let data = Data(
            #"""
            {
              "model": "foundation",
              "input": [
                {
                  "type": "not_message",
                  "role": "user",
                  "content": "Hello!"
                }
              ],
              "stream": false
            }
            """#.utf8
        )

        let request = try JSONDecoder().decode(OpenResponsesRequest.self, from: data)
        guard case .items(let items) = request.input,
            let first = items.first,
            case .raw(let raw) = first,
            case .object(let object) = raw
        else {
            Issue.record("unknown Responses item was not preserved as raw JSON")
            return
        }
        #expect(object["type"] == .string("not_message"))
        #expect(object["content"] == .string("Hello!"))
    }

    /// Issue #2704: the minimal function tool a Responses client sends must
    /// decode and convert to a chat-completions function tool with its
    /// `strict` flag intact.
    @Test func openResponsesRequest_decodesMinimalFunctionTool() throws {
        let data = Data(
            #"""
            {
              "model": "litellm/gpt-5.6-luna",
              "input": "Reply only with OK",
              "stream": false,
              "tools": [
                {
                  "type": "function",
                  "name": "echo",
                  "description": "Echo a value",
                  "strict": false,
                  "parameters": {
                    "type": "object",
                    "additionalProperties": false,
                    "properties": { "value": { "type": "string" } },
                    "required": ["value"]
                  }
                }
              ],
              "tool_choice": "auto"
            }
            """#.utf8
        )

        let request = try JSONDecoder().decode(OpenResponsesRequest.self, from: data)
        let chat = request.toChatCompletionRequest()
        let tool = try #require(chat.tools?.first)

        #expect(request.tools?.count == 1)
        #expect(request.tools?.first?.isFunction == true)
        #expect(request.tools?.first?.raw == nil)
        #expect(tool.function.name == "echo")
        #expect(tool.function.description == "Echo a value")
        #expect(tool.function.strict == false)
        #expect(chat.tool_choice == .auto)
    }

    /// Issue #2704: Codex sends hosted and custom tools alongside function
    /// tools. Those must not fail the whole request; they are preserved raw
    /// on the Responses request and dropped from the chat-completions form.
    @Test func openResponsesRequest_toleratesNonFunctionTools() throws {
        let data = Data(
            #"""
            {
              "model": "litellm/gpt-5.6-luna",
              "input": "hi",
              "tools": [
                { "type": "web_search" },
                { "type": "tool_search" },
                {
                  "type": "custom",
                  "name": "apply_patch",
                  "description": "Apply a patch",
                  "format": { "type": "grammar", "syntax": "lark", "definition": "start: \"x\"" }
                },
                {
                  "type": "function",
                  "name": "shell",
                  "parameters": { "type": "object", "properties": {} }
                }
              ]
            }
            """#.utf8
        )

        let request = try JSONDecoder().decode(OpenResponsesRequest.self, from: data)
        let tools = try #require(request.tools)
        #expect(tools.count == 4)
        #expect(tools.map(\.type) == ["web_search", "tool_search", "custom", "function"])
        #expect(tools[2].name == "apply_patch")
        guard case .object(let customRaw) = tools[2].raw else {
            Issue.record("custom tool was not preserved as raw JSON")
            return
        }
        #expect(customRaw["format"] != nil)

        // Raw tools re-encode verbatim so a Responses upstream sees them unchanged.
        let payload = try Self.encodeAsDictionary(request)
        let wireTools = try #require(payload["tools"] as? [[String: Any]])
        #expect(wireTools[0]["type"] as? String == "web_search")
        #expect((wireTools[2]["format"] as? [String: Any])?["syntax"] as? String == "lark")
        #expect(wireTools[3]["type"] as? String == "function")

        let chat = request.toChatCompletionRequest()
        #expect(chat.tools?.map(\.function.name) == ["shell"])
    }

    /// A forced tool_choice naming a tool that was dropped in conversion
    /// must not survive, or upstreams 400 on an unknown function name.
    @Test func openResponsesRequest_downgradesToolChoiceForDroppedTool() throws {
        let data = Data(
            #"""
            {
              "model": "gpt-5.2",
              "input": "hi",
              "tools": [
                { "type": "custom", "name": "apply_patch" },
                { "type": "function", "name": "shell", "parameters": { "type": "object" } }
              ],
              "tool_choice": { "type": "function", "name": "apply_patch" }
            }
            """#.utf8
        )

        let chat = try JSONDecoder().decode(OpenResponsesRequest.self, from: data).toChatCompletionRequest()
        #expect(chat.tools?.map(\.function.name) == ["shell"])
        #expect(chat.tool_choice == .auto)

        let kept = Data(
            #"""
            {
              "model": "gpt-5.2",
              "input": "hi",
              "tools": [{ "type": "function", "name": "shell", "parameters": { "type": "object" } }],
              "tool_choice": { "type": "function", "name": "shell" }
            }
            """#.utf8
        )
        let keptChat = try JSONDecoder().decode(OpenResponsesRequest.self, from: kept).toChatCompletionRequest()
        #expect(
            keptChat.tool_choice
                == .function(ToolChoiceOption.FunctionName(type: "function", function: ToolChoiceOption.Name(name: "shell")))
        )
    }

    @Test func openResponsesRequest_onlyNonFunctionTools_yieldsNoChatTools() throws {
        let data = Data(
            #"""
            {
              "model": "gpt-5.2",
              "input": "hi",
              "tools": [{ "type": "web_search" }]
            }
            """#.utf8
        )

        let request = try JSONDecoder().decode(OpenResponsesRequest.self, from: data)
        #expect(request.toChatCompletionRequest().tools == nil)
    }

    /// Codex CLI sends `reasoning: {"summary": "auto"}` with no `effort` when
    /// it has no metadata for a custom-provider model. `effort` is optional
    /// in the Responses API; requiring it rejected every Codex turn with
    /// "missing required key `effort` at reasoning".
    @Test func openResponsesRequest_acceptsReasoningWithoutEffort() throws {
        let data = Data(
            #"""
            {
              "model": "raptor-0.6-4b-jang_6m",
              "input": "hi",
              "reasoning": { "summary": "auto" },
              "stream": true
            }
            """#.utf8
        )

        let request = try JSONDecoder().decode(OpenResponsesRequest.self, from: data)
        #expect(request.reasoning?.effort == nil)
        #expect(request.reasoning?.summary == "auto")
        // No effort on the wire means no effort override downstream — the
        // model's own default applies, not a synthetic one.
        #expect(request.toChatCompletionRequest().reasoning_effort == nil)

        // An explicit effort still round-trips.
        let withEffort = Data(
            #"""
            { "model": "m", "input": "hi", "reasoning": { "effort": "low" } }
            """#.utf8
        )
        let explicit = try JSONDecoder().decode(OpenResponsesRequest.self, from: withEffort)
        #expect(explicit.toChatCompletionRequest().reasoning_effort == "low")
    }

    /// The exact request shape Codex CLI 0.155.1 (`codex exec`) sends a custom
    /// `wire_api = "responses"` provider, captured against a loopback echo
    /// server and trimmed (instructions/prompts shortened, two goal tools
    /// dropped). Every structural feature is kept: `instructions`, developer +
    /// user `message` items with `input_text` parts, `strict: false` function
    /// tools, a `namespace` tool with nested `tools`, a `web_search` tool,
    /// `reasoning` without `effort`, `store: false`, `include`,
    /// `prompt_cache_key`, and `client_metadata`. This is the request the
    /// Server → "Use with Codex CLI" card exists to serve.
    @Test func openResponsesRequest_decodesCodexCLICustomProviderTurn() throws {
        let data = Data(
            #"""
            {
              "model": "raptor-0.6-4b-jang_6m",
              "instructions": "You are a coding agent running in the Codex CLI, a terminal-based coding assista…",
              "input": [
                {
                  "type": "message",
                  "id": "msg_01a0c717-a8c9-7a50-b9b7-cd9fe5a2faf1",
                  "role": "developer",
                  "content": [
                    { "type": "input_text", "text": "<skills_instructions>\n## Skills\nA skill is a set of local instructions to follow that is s…" },
                    { "type": "input_text", "text": "<permissions instructions>\nFilesystem sandboxing defines which files can be read or writte…" }
                  ]
                },
                {
                  "type": "message",
                  "id": "msg_01a0c717-a8c9-7a50-b9b7-cdaed8ad1386",
                  "role": "user",
                  "content": [
                    { "type": "input_text", "text": "<environment_context>\n  <cwd>/tmp/osaurus-codex-proof/work</cwd>\n  <shell>zsh</shell>\n  <c…" }
                  ]
                },
                {
                  "type": "message",
                  "id": "msg_01a0c717-a8d6-7b51-8c77-9a2510199d49",
                  "role": "user",
                  "content": [
                    { "type": "input_text", "text": "Use the shell to read notes.txt in the current directory, then reply with only the secret …" }
                  ]
                }
              ],
              "tools": [
                {
                  "type": "function",
                  "name": "exec_command",
                  "description": "Runs a command in a PTY, returning outpu",
                  "strict": false,
                  "parameters": {
                    "type": "object",
                    "properties": { "cmd": { "type": "string" }, "max_output_tokens": { "type": "number" } },
                    "required": ["cmd"],
                    "additionalProperties": false
                  }
                },
                {
                  "type": "function",
                  "name": "view_image",
                  "description": "View a local image file from the filesys",
                  "strict": false,
                  "parameters": {
                    "type": "object",
                    "properties": { "path": { "type": "string", "description": "Local filesystem path to an image file." } },
                    "required": ["path"],
                    "additionalProperties": false
                  }
                },
                {
                  "type": "namespace",
                  "name": "multi_agent_v1",
                  "description": "Tools for spawning and managing sub-agen",
                  "tools": [
                    {
                      "type": "function",
                      "name": "close_agent",
                      "description": "Close an agent and any open descendants ",
                      "strict": false,
                      "parameters": {
                        "type": "object",
                        "properties": { "target": { "type": "string", "description": "Agent id to close (from spawn_" } },
                        "required": ["target"],
                        "additionalProperties": false
                      }
                    }
                  ]
                },
                { "type": "web_search", "external_web_access": false }
              ],
              "tool_choice": "auto",
              "parallel_tool_calls": true,
              "reasoning": { "summary": "auto" },
              "store": false,
              "stream": true,
              "include": ["reasoning.encrypted_content"],
              "prompt_cache_key": "01a0c717-a8a2-74a1-9434-3d7c54e37a0b",
              "client_metadata": {
                "root_turn_id": "01a0c717-a8b7-7c30-b1a2-0be24521a36e",
                "x-codex-turn-metadata": "{\"request_kind\":\"turn\"}"
              }
            }
            """#.utf8
        )

        let request = try JSONDecoder().decode(OpenResponsesRequest.self, from: data)
        #expect(request.model == "raptor-0.6-4b-jang_6m")
        #expect(request.stream == true)
        #expect(request.reasoning?.effort == nil)
        #expect(request.reasoning?.summary == "auto")

        let chat = request.toChatCompletionRequest()
        #expect(chat.reasoning_effort == nil)
        // Only the two top-level function tools become chat tools; the
        // namespace and web_search tools are passed over, not rejected.
        let toolNames = chat.tools?.map(\.function.name) ?? []
        #expect(toolNames == ["exec_command", "view_image"])
        #expect(chat.tools?.allSatisfy { $0.function.strict == false } == true)
        // `instructions` leads as the system message, followed by the three
        // input messages in order.
        #expect(chat.messages.first?.role == "system")
        #expect(chat.messages.count == 4)
        #expect(chat.messages.last?.role == "user")
        #expect(chat.messages.last?.content?.contains("notes.txt") == true)
    }

    /// Codex CLI's history replay, captured from Codex 0.155.1 via a logging
    /// proxy across a tool-calling turn and a `codex exec resume` follow-up:
    /// - the prior `function_call` is echoed with `id`/`call_id`/`name`/
    ///   `arguments` but no `status`;
    /// - the `function_call_output` carries an `id`;
    /// - the model's own answer comes back as an assistant `message` whose
    ///   content part is `output_text`, not `input_text`.
    /// Each of those is legal Responses input, and each one individually made
    /// the whole `input` array fail to decode ("wrong type at input —
    /// expected OpenResponsesInput"), so Codex could never get past its first
    /// tool call or resume a thread.
    @Test func openResponsesRequest_promptCacheKeyBecomesTheSessionId() throws {
        // Codex CLI's thread id rides in `prompt_cache_key`; the local runtime
        // keys the disk-cache chain and memory prefixes on `session_id`.
        let keyed = try JSONDecoder().decode(
            OpenResponsesRequest.self,
            from: Data(
                #"{"model":"m","input":"hi","prompt_cache_key":"01a0c717-a8a2-74a1-9434-3d7c54e37a0b"}"#.utf8))
        #expect(keyed.toChatCompletionRequest().session_id == "01a0c717-a8a2-74a1-9434-3d7c54e37a0b")
        let blank = try JSONDecoder().decode(
            OpenResponsesRequest.self, from: Data(#"{"model":"m","input":"hi","prompt_cache_key":"  "}"#.utf8))
        #expect(blank.toChatCompletionRequest().session_id == nil)
        let absent = try JSONDecoder().decode(
            OpenResponsesRequest.self, from: Data(#"{"model":"m","input":"hi"}"#.utf8))
        #expect(absent.toChatCompletionRequest().session_id == nil)
    }

    @Test func openResponsesRequest_decodesCodexCLIToolFollowUpTurn() throws {
        let data = Data(
            #"""
            {
              "model": "raptor-0.6-4b-jang_6m",
              "instructions": "You are a coding agent…",
              "input": [
                { "type": "message", "id": "msg_1", "role": "user", "content": [{ "type": "input_text", "text": "Read notes.txt" }] },
                { "type": "function_call", "id": "item_22D2E438C5DA49A9B85E88FC", "name": "exec_command", "arguments": "{\"cmd\":\"cat notes.txt\"}", "call_id": "call_2BF20B37D3C744A29988B76E" },
                { "type": "function_call_output", "id": "fco_01a0c72a-b4d0-7c70-8c49-078c4389894c", "call_id": "call_2BF20B37D3C744A29988B76E", "output": "Chunk ID: 2afbed\nProcess exited with code 0\nOutput:\nThe secret word is PTERODACTYL.\n" },
                { "type": "message", "id": "item_2142E6240EDB4A8DA2796DFE", "role": "assistant", "content": [{ "type": "output_text", "text": "PTERODACTYL" }] },
                { "type": "message", "id": "msg_2", "role": "user", "content": [{ "type": "input_text", "text": "How many letters?" }] }
              ],
              "tools": [
                { "type": "function", "name": "exec_command", "strict": false, "parameters": { "type": "object", "properties": { "cmd": { "type": "string" } }, "required": ["cmd"] } }
              ],
              "tool_choice": "auto",
              "reasoning": { "summary": "auto" },
              "store": false,
              "stream": true
            }
            """#.utf8
        )

        let request = try JSONDecoder().decode(OpenResponsesRequest.self, from: data)
        guard case .items(let items) = request.input else {
            Issue.record("expected item input")
            return
        }
        #expect(items.count == 5)
        guard case .functionCall(let call) = items[1] else {
            Issue.record("expected function_call item")
            return
        }
        #expect(call.status == nil)
        #expect(call.call_id == "call_2BF20B37D3C744A29988B76E")
        #expect(call.name == "exec_command")
        guard case .message(let assistant) = items[3],
            case .parts(let parts) = assistant.content,
            case .outputText(let replayed) = parts.first
        else {
            Issue.record("expected assistant message with an output_text part")
            return
        }
        #expect(assistant.role == "assistant")
        #expect(replayed.text == "PTERODACTYL")

        let chat = request.toChatCompletionRequest()
        // system, user, assistant(tool_calls), tool, assistant(answer), user
        #expect(chat.messages.map(\.role) == ["system", "user", "assistant", "tool", "assistant", "user"])
        #expect(chat.messages[2].tool_calls?.first?.id == "call_2BF20B37D3C744A29988B76E")
        #expect(chat.messages[2].tool_calls?.first?.function.name == "exec_command")
        #expect(chat.messages[3].tool_call_id == "call_2BF20B37D3C744A29988B76E")
        #expect(chat.messages[3].content?.contains("PTERODACTYL") == true)
        #expect(chat.messages[4].content == "PTERODACTYL")
        #expect(chat.messages[5].content == "How many letters?")

        // Re-encoding keeps the replayed part as `output_text`, so a
        // Responses-native upstream sees the item exactly as Codex sent it.
        let reencoded = try JSONEncoder().encode(items[3])
        #expect(String(decoding: reencoded, as: UTF8.self).contains("\"output_text\""))
        #expect(!String(decoding: reencoded, as: UTF8.self).contains("\"input_text\""))
    }

    @Test func openResponsesRequest_rejectsFunctionToolWithoutName() throws {
        let data = Data(
            #"""
            {
              "model": "gpt-5.2",
              "input": "hi",
              "tools": [{ "type": "function", "parameters": { "type": "object" } }]
            }
            """#.utf8
        )

        #expect(throws: DecodingError.self) {
            try JSONDecoder().decode(OpenResponsesRequest.self, from: data)
        }
    }

    /// A caller's explicit `strict: false` wins over schema inference when
    /// the chat request is re-encoded for a Responses upstream. An explicit
    /// `strict: true` is still gated on the schema, and inference applies
    /// when the caller said nothing.
    @Test func openResponsesRequest_preservesCallerStrictOptOut() throws {
        let strictSchema: JSONValue = .object([
            "type": .string("object"),
            "additionalProperties": .bool(false),
            "properties": .object(["value": .object(["type": .string("string")])]),
            "required": .array([.string("value")]),
        ])
        let looseSchema: JSONValue = .object([
            "type": .string("object"),
            "properties": .object(["value": .object(["type": .string("string")])]),
        ])
        let optOut = ToolFunction(name: "a", description: nil, parameters: strictSchema, strict: false)
        let inferred = ToolFunction(name: "b", description: nil, parameters: strictSchema)
        let optInLoose = ToolFunction(name: "c", description: nil, parameters: looseSchema, strict: true)
        let optInStrict = ToolFunction(name: "d", description: nil, parameters: strictSchema, strict: true)

        let request = Self.makeRequest(
            model: "gpt-5.2",
            maxTokens: 1024,
            tools: [optOut, inferred, optInLoose, optInStrict].map { Tool(type: "function", function: $0) }
        )
        let responsesRequest = try request.toOpenResponsesRequest()

        #expect(responsesRequest.tools?.map(\.strict) == [false, true, false, true])
    }

    /// `strict` rides along when a strict wire target has its top-level
    /// schema keys stripped, otherwise the opt-out is lost on exactly the
    /// providers where it matters.
    @Test func strippingRestrictedTopLevelSchemaKeys_keepsStrict() throws {
        let schema: JSONValue = .object([
            "type": .string("object"),
            "anyOf": .array([]),
            "properties": .object([:]),
        ])
        let tool = Tool(
            type: "function",
            function: ToolFunction(name: "a", description: nil, parameters: schema, strict: false)
        )
        let stripped = RemoteProviderService.strippingRestrictedTopLevelSchemaKeys(tool)

        #expect(stripped.function.strict == false)
        if case .object(let object)? = stripped.function.parameters {
            #expect(object["anyOf"] == nil)
        } else {
            Issue.record("parameters were not preserved as an object")
        }
    }

    /// `strict` is internal only: never written to the chat-completions wire
    /// (so third-party schemas never see the key), and a non-boolean value
    /// from a chat client is ignored instead of failing the request.
    @Test func chatToolFunction_strictIsNotEncodedAndDecodesLeniently() throws {
        var flagged = Self.weatherTool.function
        flagged.strict = true
        let request = Self.makeRequest(
            model: "gpt-5.2",
            maxTokens: 1024,
            tools: [Tool(type: "function", function: flagged)]
        )
        let wireTools = try #require(try Self.encodeAsDictionary(request)["tools"] as? [[String: Any]])
        let wireFunction = try #require(wireTools.first?["function"] as? [String: Any])
        #expect(wireFunction["strict"] == nil)

        let lenient = Data(
            #"""
            {"type": "function", "function": {"name": "echo", "strict": "true", "parameters": {"type": "object"}}}
            """#.utf8
        )
        let decoded = try JSONDecoder().decode(Tool.self, from: lenient)
        #expect(decoded.function.name == "echo")
        #expect(decoded.function.strict == nil)

        let boolean = Data(
            #"""
            {"type": "function", "function": {"name": "echo", "strict": false, "parameters": {"type": "object"}}}
            """#.utf8
        )
        #expect(try JSONDecoder().decode(Tool.self, from: boolean).function.strict == false)
    }

    @Test func codexRequest_removesMaxOutputTokens() throws {
        let request = Self.makeRequest(model: "gpt-5.2", maxTokens: 1024)
        let payload = try Self.decodeAsDictionary(
            request.toCodexOpenResponsesRequest().toCodexOAuthPayloadData(
                sessionId: nil,
                usesResponsesLite: false
            )
        )

        #expect(payload["input"] is [[String: Any]])
        #expect(payload["max_output_tokens"] == nil)
        #expect(payload["store"] as? Bool == false)
    }

    @Test func codexResponsesLite_rewritesToolsInstructionsAndAffinity() throws {
        let request = Self.makeRequest(
            model: "gpt-5.6-luna",
            maxTokens: 1024,
            reasoningEffort: "high",
            tools: [Self.weatherTool],
            messages: [
                ChatMessage(role: "system", content: "Be concise."),
                ChatMessage(role: "user", content: "Weather in Paris?"),
            ]
        )
        let sessionId = "019f4860-9ca3-7000-81e9-08939c58b0fa"
        let data = try request.toCodexOpenResponsesRequest()
            .toCodexOAuthPayloadData(sessionId: sessionId, usesResponsesLite: true)
        let payload = try Self.decodeAsDictionary(data)

        #expect(payload["tools"] == nil)
        #expect(payload["instructions"] == nil)
        #expect(payload["tool_choice"] as? String == "auto")
        #expect(payload["parallel_tool_calls"] as? Bool == false)
        #expect(payload["prompt_cache_key"] as? String == sessionId)
        #expect(payload["store"] as? Bool == false)
        #expect(payload["include"] as? [String] == ["reasoning.encrypted_content"])

        let reasoning = try #require(payload["reasoning"] as? [String: Any])
        #expect(reasoning["effort"] as? String == "high")
        #expect(reasoning["summary"] as? String == "auto")
        #expect(reasoning["context"] as? String == "all_turns")

        let input = try #require(payload["input"] as? [[String: Any]])
        #expect(input.count == 3)
        #expect(input[0]["type"] as? String == "additional_tools")
        #expect(input[0]["role"] as? String == "developer")
        #expect((input[0]["id"] as? String)?.hasPrefix("at_") == true)
        let embeddedTools = try #require(input[0]["tools"] as? [[String: Any]])
        let functions = try #require(embeddedTools.first)
        #expect(functions["type"] as? String == "namespace")
        #expect(functions["name"] as? String == "functions")
        let nestedTools = try #require(functions["tools"] as? [[String: Any]])
        #expect(nestedTools.first?["type"] as? String == "function")
        #expect(nestedTools.first?["name"] as? String == "get_weather")
        #expect(input[1]["type"] as? String == "message")
        #expect(input[1]["role"] as? String == "developer")
        #expect((input[1]["id"] as? String)?.hasPrefix("msg_") == true)
        let developerContent = try #require(input[1]["content"] as? [[String: Any]])
        #expect(developerContent.first?["type"] as? String == "input_text")
        #expect(developerContent.first?["text"] as? String == "Be concise.")
        #expect(input[2]["role"] as? String == "user")
    }

    @Test func codexLegacyResponses_keepsTopLevelToolsAndInstructions() throws {
        let request = Self.makeRequest(
            model: "gpt-5.5",
            maxTokens: 1024,
            tools: [Self.weatherTool],
            messages: [
                ChatMessage(role: "system", content: "Be concise."),
                ChatMessage(role: "user", content: "Weather in Paris?"),
            ]
        )
        let payload = try Self.decodeAsDictionary(
            request.toCodexOpenResponsesRequest().toCodexOAuthPayloadData(
                sessionId: nil,
                usesResponsesLite: false
            )
        )

        #expect(payload["tools"] is [[String: Any]])
        #expect(payload["instructions"] as? String == "Be concise.")
        #expect(payload["parallel_tool_calls"] as? Bool == true)
        #expect(payload["prompt_cache_key"] == nil)
    }

    /// Codex catalog-advertised top-tier efforts must reach the wire through
    /// the Responses Lite rewrite unchanged — the option normalizer is the
    /// only gate, so `xhigh`/`max`/`ultra` pass through here verbatim.
    @Test func codexResponsesLite_passesCatalogTopTierEffortsThrough() throws {
        for effort in ["xhigh", "max", "ultra"] {
            let request = Self.makeRequest(
                model: "gpt-5.6-terra",
                maxTokens: 1024,
                reasoningEffort: effort
            )
            let data = try request.toCodexOpenResponsesRequest()
                .toCodexOAuthPayloadData(
                    sessionId: "019f4860-9ca3-7000-81e9-08939c58b0fa",
                    usesResponsesLite: true
                )
            let payload = try Self.decodeAsDictionary(data)
            let reasoning = try #require(payload["reasoning"] as? [String: Any])
            #expect(reasoning["effort"] as? String == effort)
        }
    }

    /// The official OpenAI API documents `none` … `max` for GPT-5.6; `none`
    /// must survive the reasoning-controls translation for `api.openai.com`
    /// (it is a real wire value there), while custom OpenAI-compatible hosts
    /// keep treating `none` as a local direct-rail alias and strip it.
    @Test func officialOpenAIAPIKey_sendsNoneThroughMaxEfforts() throws {
        for effort in ["none", "low", "medium", "high", "xhigh", "max"] {
            let (accepted, thinking) = RemoteProviderService.remoteChatReasoningControls(
                providerType: .openResponses,
                host: "api.openai.com",
                model: "gpt-5.6-sol",
                effort: effort
            )
            #expect(accepted == effort, "official API must accept \(effort)")
            #expect(thinking == nil)
        }

        // Wire body proof: `none` lands as `reasoning.effort` on /v1/responses.
        let request = Self.makeRequest(
            model: "gpt-5.6-sol",
            maxTokens: 1024,
            reasoningEffort: "none"
        )
        let payload = try Self.encodeAsDictionary(
            try request.toOpenResponsesRequest(alwaysUseInputItems: true)
        )
        let reasoning = try #require(payload["reasoning"] as? [String: Any])
        #expect(reasoning["effort"] as? String == "none")

        // Non-official host: `none` stays a local alias and is stripped.
        let (custom, _) = RemoteProviderService.remoteChatReasoningControls(
            providerType: .openResponses,
            host: "my-proxy.example.com",
            model: "gpt-5.6-sol",
            effort: "none"
        )
        #expect(custom == nil)
    }

    @Test func codexResponsesLiteUUID_isVersion7RFC4122() throws {
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        let random = try #require(UUID(uuidString: "00112233-4455-4677-8899-aabbccddeeff"))
        let generated = RemoteProviderService.makeUUIDv7(now: date, randomUUID: random)
        let components = generated.split(separator: "-")

        #expect(components.count == 5)
        #expect(components[2].first == "7")
        #expect(["8", "9", "a", "b"].contains(String(components[3].first ?? "x")))
        #expect(UUID(uuidString: generated) != nil)
    }

    @Test func codexResponsesLiteHeaders_matchCodexContract() {
        let sessionId = "019f4860-9ca3-7000-81e9-08939c58b0fa"
        let headers = RemoteProviderService.codexResponsesLiteHeaders(sessionId: sessionId)

        #expect(headers["session-id"] == sessionId)
        #expect(headers["x-session-affinity"] == sessionId)
        #expect(headers["version"] == OpenAICodexOAuthService.activeClientVersion)
        #expect(headers["x-openai-internal-codex-responses-lite"] == "true")
    }

    @Test func azureProvider_usesAPIKeyHeader() throws {
        let providerId = UUID()
        defer { RemoteProviderKeychain.deleteAPIKey(for: providerId) }

        var provider = RemoteProvider(
            id: providerId,
            name: "Azure OpenAI Foundry",
            host: "example-resource.cognitiveservices.azure.com",
            basePath: "/openai/v1",
            authType: .apiKey,
            providerType: .azureOpenAI
        )

        if KeychainQueryHelpers.disablesKeychainForProcess {
            #expect(!RemoteProviderKeychain.saveAPIKey("azure-secret", for: providerId))
            #expect(provider.resolvedHeaders()["api-key"] == nil)

            provider.customHeaders["api-key"] = "azure-secret"
            let headers = provider.resolvedHeaders()
            #expect(headers["api-key"] == "azure-secret")
            #expect(headers["Authorization"] == nil)
            return
        }

        #expect(RemoteProviderKeychain.saveAPIKey("azure-secret", for: providerId))

        let headers = provider.resolvedHeaders()
        #expect(headers["api-key"] == "azure-secret")
        #expect(headers["Authorization"] == nil)
    }

    @Test func azureProvider_defaultURLUsesOpenAIPath() throws {
        let provider = RemoteProvider(
            name: "Azure OpenAI Foundry",
            host: "example-resource.cognitiveservices.azure.com",
            basePath: "/openai/v1",
            authType: .apiKey,
            providerType: .azureOpenAI
        )

        #expect(
            provider.url(for: provider.providerType.chatEndpoint)?.absoluteString
                == "https://example-resource.cognitiveservices.azure.com/openai/v1/chat/completions"
        )
    }

    @Test func remoteProvider_mergesManualModelIdsWithDiscoveredModels() throws {
        let provider = RemoteProvider(
            name: "Custom",
            host: "api.example.com",
            providerType: .openaiLegacy,
            manualModelIds: [" gpt-5.4 ", "", "prod-chat", "GPT-5.4"]
        )

        #expect(provider.mergedModelIds(discovered: ["gpt-4.1", "prod-chat"]) == ["gpt-4.1", "prod-chat", "gpt-5.4"])
    }

    @Test func remoteProvider_decodingDefaultsManualModelIdsToEmptyArray() throws {
        let json = """
            {
              "id": "00000000-0000-0000-0000-000000000001",
              "name": "Custom",
              "host": "localhost",
              "providerProtocol": "http",
              "basePath": "/v1",
              "customHeaders": {},
              "authType": "none",
              "providerType": "openai",
              "enabled": true,
              "autoConnect": true,
              "timeout": 60,
              "secretHeaderKeys": []
            }
            """

        let provider = try JSONDecoder().decode(RemoteProvider.self, from: Data(json.utf8))

        #expect(provider.manualModelIds == [])
    }

    @Test func azureProvider_disablesOpenAICompatibleReasoningObject() throws {
        #expect(
            RemoteProviderService.allowsChatCompletionsReasoningObject(
                providerType: .azureOpenAI,
                host: "example-resource.cognitiveservices.azure.com"
            ) == false
        )
        #expect(
            RemoteProviderService.allowsChatCompletionsReasoningObject(
                providerType: .openaiLegacy,
                host: "api.openai.com"
            )
                == false
        )
        #expect(
            RemoteProviderService.allowsChatCompletionsReasoningObject(
                providerType: .openaiLegacy,
                host: "api.deepseek.com"
            )
                == true
        )
    }

    @Test func azureProvider_routesReasoningRequestsThroughResponses() throws {
        let request = Self.makeRequest(
            model: "gpt-5.5",
            maxTokens: 1024,
            reasoningEffort: "medium"
        )

        #expect(
            RemoteProviderService.effectiveRequestProviderType(
                configuredProviderType: .azureOpenAI,
                request: request
            ) == .openResponses
        )
    }

    @Test func azureProvider_routesToolRequestsThroughResponses() throws {
        let request = Self.makeRequest(
            model: "gpt-5.5",
            maxTokens: 1024,
            reasoningEffort: nil,
            tools: [Self.weatherTool]
        )

        #expect(
            RemoteProviderService.effectiveRequestProviderType(
                configuredProviderType: .azureOpenAI,
                request: request
            ) == .openResponses
        )
    }

    @Test func azureProvider_keepsPlainRequestsOnChatCompletions() throws {
        let request = Self.makeRequest(model: "gpt-4.1", maxTokens: 1024)

        #expect(
            RemoteProviderService.effectiveRequestProviderType(
                configuredProviderType: .azureOpenAI,
                request: request
            ) == .azureOpenAI
        )
    }

    @Test func azureProvider_usesOnlyManualDeploymentIdsForModels() throws {
        let provider = RemoteProvider(
            name: "Azure OpenAI Foundry",
            host: "example-resource.cognitiveservices.azure.com",
            providerType: .azureOpenAI,
            manualModelIds: [" prod-chat ", "", "gpt-5.5", "PROD-CHAT"]
        )

        #expect(provider.mergedModelIds(discovered: ["gpt-4.1", "gpt-5.5"]) == ["prod-chat", "gpt-5.5"])
    }

    @Test func deepSeekProvider_dropsLocalInstructReasoningEffort() throws {
        #expect(
            RemoteProviderService.chatCompletionsReasoningEffort(
                providerType: .openaiLegacy,
                host: "api.deepseek.com",
                effort: "instruct"
            ) == nil
        )
    }

    @Test func deepSeekProvider_preservesAcceptedReasoningEfforts() throws {
        for effort in ["low", "medium", "high", "max", "xhigh"] {
            #expect(
                RemoteProviderService.chatCompletionsReasoningEffort(
                    providerType: .openaiLegacy,
                    host: "api.deepseek.com",
                    effort: effort
                ) == effort
            )
        }
    }

    @Test func remoteChatReasoningControls_deepSeekNormalizesAndFiltersEfforts() throws {
        let accepted = RemoteProviderService.remoteChatReasoningControls(
            providerType: .openaiLegacy,
            host: "api.deepseek.com",
            model: "deepseek-v4-pro",
            effort: "  MAX  "
        )
        #expect(accepted.effort == "max")
        #expect(accepted.thinking == nil)

        let direct = RemoteProviderService.remoteChatReasoningControls(
            providerType: .openaiLegacy,
            host: "api.deepseek.com",
            model: "deepseek-v4-pro",
            effort: "instruct"
        )
        #expect(direct.effort == nil)
        #expect(direct.thinking == ThinkingConfig(type: "disabled"))

        let unknown = RemoteProviderService.remoteChatReasoningControls(
            providerType: .openaiLegacy,
            host: "api.deepseek.com",
            model: "deepseek-v4-pro",
            effort: "reasoning"
        )
        #expect(unknown.effort == nil)
        #expect(unknown.thinking == nil)
    }

    // MARK: - `reasoning_content` echo (issue #959)

    @Test func chatMessage_encode_includesReasoningContentWhenPresent() throws {
        let message = ChatMessage(
            role: "assistant",
            content: "hi",
            tool_calls: nil,
            tool_call_id: nil,
            reasoning_content: "let me think..."
        )

        let data = try JSONEncoder().encode(message)
        let obj = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])

        #expect(obj["reasoning_content"] as? String == "let me think...")
    }

    @Test func chatMessage_encode_omitsReasoningContentWhenNil() throws {
        let message = ChatMessage(role: "assistant", content: "hi", tool_calls: nil, tool_call_id: nil)

        let data = try JSONEncoder().encode(message)
        let obj = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])

        #expect(obj["reasoning_content"] == nil)
    }

    @Test func chatMessage_decode_roundTripsReasoningContent() throws {
        let json = """
            {"role":"assistant","content":"hi","reasoning_content":"thinking..."}
            """

        let message = try JSONDecoder().decode(ChatMessage.self, from: Data(json.utf8))

        #expect(message.reasoning_content == "thinking...")
        #expect(message.content == "hi")
    }

    @Test func routerWireCompatibleMessages_keepsUserMediaAndStringifiesAssistantContent() throws {
        let assistant = ChatMessage(
            role: "assistant",
            content: "I looked at the image.",
            contentParts: [
                .text("I looked at the image."),
                .imageUrl(url: "data:image/png;base64,AAAA", detail: nil),
            ]
        )
        let user = ChatMessage(
            role: "user",
            content: "describe this",
            contentParts: [
                .text("describe this"),
                .imageUrl(url: "data:image/png;base64,BBBB", detail: nil),
            ]
        )

        let normalized = RemoteProviderService.routerWireCompatibleMessages([assistant, user])
        let array = try Self.encodeAsArray(normalized)
        let assistantJSON = try #require(array.first)
        let userJSON = try #require(array.dropFirst().first)

        #expect(assistantJSON["content"] as? String == "I looked at the image.")
        #expect(userJSON["content"] is [[String: Any]])
    }

    /// Regression for the Router + Opus HTTP 400 "user message content must
    /// be a string": once a media user turn exists anywhere in the history,
    /// EVERY subsequent turn replays it, and non-vision Router upstream
    /// adapters reject the array-form content on each one. For a model
    /// without image input, user media must flatten to string content (with
    /// a visible removal notice) across the whole replayed history.
    @Test func routerWireCompatibleMessages_flattensUserImageForNonVisionModel() throws {
        let imageTurn = ChatMessage(
            role: "user",
            content: "describe this",
            contentParts: [
                .text("describe this"),
                .imageUrl(url: "data:image/png;base64,BBBB", detail: nil),
            ]
        )
        let history: [ChatMessage] = [
            ChatMessage(role: "system", content: "You are helpful."),
            imageTurn,
            ChatMessage(role: "assistant", content: "It's a chart.", tool_calls: nil, tool_call_id: nil),
            ChatMessage(role: "user", content: "Now summarize it."),
            ChatMessage(role: "assistant", content: "Summary done.", tool_calls: nil, tool_call_id: nil),
            ChatMessage(role: "user", content: "Third message in the sequence."),
        ]

        let normalized = RemoteProviderService.routerWireCompatibleMessages(
            history,
            modelSupportsImageInput: false
        )
        let array = try Self.encodeAsArray(normalized)

        // No message anywhere in the replayed history may carry array content.
        for json in array {
            #expect(!(json["content"] is [[String: Any]]), "array content leaked: \(json)")
        }
        let flattened = try #require(array.dropFirst().first)
        let content = try #require(flattened["content"] as? String)
        #expect(content.contains("describe this"))
        #expect(content.contains("removed"), "removal notice must be visible, not silent")
    }

    /// Vision-capable Router models keep the documented "user media stays
    /// multimodal" contract.
    @Test func routerWireCompatibleMessages_keepsUserImageForVisionModel() throws {
        let user = ChatMessage(
            role: "user",
            content: "describe this",
            contentParts: [
                .text("describe this"),
                .imageUrl(url: "data:image/png;base64,BBBB", detail: nil),
            ]
        )
        let normalized = RemoteProviderService.routerWireCompatibleMessages(
            [user],
            modelSupportsImageInput: true
        )
        let array = try Self.encodeAsArray(normalized)
        #expect(try #require(array.first)["content"] is [[String: Any]])
    }

    /// Issue #2559: a Router model can advertise vision while its live
    /// upstream still rejects array-form user content. Remembering that
    /// rejection must downgrade the whole replayed history on the next turn,
    /// otherwise the original image poisons every later text-only request.
    @Test func routerImageRejection_quarantinesCatalogVisionClaimForLaterTurns() async throws {
        let model = "openai/gpt-5.6-sol"
        let service = RemoteProviderService(
            provider: RemoteProvider(
                name: "Osaurus Router",
                host: "router.osaurus.ai",
                providerProtocol: .https,
                port: nil,
                basePath: "/v1",
                authType: .none,
                providerType: .osaurusRouter
            ),
            models: [model],
            resolvedHeaders: [:]
        )
        await service.updateOsaurusRouterVisionModels([model])

        let history = [
            ChatMessage(
                role: "user",
                content: "describe this",
                contentParts: [
                    .text("describe this"),
                    .imageUrl(url: "data:image/png;base64,BBBB", detail: nil),
                ]
            ),
            ChatMessage(role: "user", content: "There is no image attached now."),
        ]

        let before = await service.routerWireCompatibleMessagesForCurrentCapabilities(
            history,
            modelId: model
        )
        #expect(before.first?.contentParts != nil)

        await service.recordRouterImageInputRejection(for: model)

        let after = await service.routerWireCompatibleMessagesForCurrentCapabilities(
            history,
            modelId: model
        )
        #expect(after.first?.contentParts == nil)
        #expect(after.first?.content?.contains("removed") == true)
        #expect(after.last?.content == "There is no image attached now.")
    }

    /// A Router metadata quarantine must never leak into the ChatGPT OAuth
    /// path. Current Codex models support input_image; one rejection is a
    /// payload defect to diagnose, not permission to silently disable vision.
    @Test func codexImageRejection_doesNotQuarantineVisionModel() async throws {
        let model = "gpt-5.6-sol"
        let service = RemoteProviderService(
            provider: OpenAICodexOAuthService.makeProvider(),
            models: [model],
            resolvedHeaders: [:]
        )
        let history = [
            ChatMessage(
                role: "user",
                content: "describe this",
                contentParts: [
                    .text("describe this"),
                    .imageUrl(url: "data:image/png;base64,BBBB", detail: nil),
                ]
            ),
            ChatMessage(role: "user", content: "There is no image attached now."),
        ]

        let before = await service.codexMessagesForCurrentCapabilities(
            history,
            modelId: model
        )
        let beforePayload = try Self.makeRequest(
            model: model,
            maxTokens: nil,
            messages: before
        ).toCodexOpenResponsesRequest().toCodexOAuthPayloadData(
            sessionId: nil,
            usesResponsesLite: false
        )
        #expect(String(decoding: beforePayload, as: UTF8.self).contains("input_image"))

        await service.recordRouterImageInputRejection(for: model)

        let after = await service.codexMessagesForCurrentCapabilities(
            history,
            modelId: model
        )
        let afterPayload = try Self.makeRequest(
            model: model,
            maxTokens: nil,
            messages: after
        ).toCodexOpenResponsesRequest().toCodexOAuthPayloadData(
            sessionId: nil,
            usesResponsesLite: false
        )
        let wire = String(decoding: afterPayload, as: UTF8.self)
        #expect(wire.contains("input_image"))
        #expect(wire.contains("There is no image attached now."))
    }

    /// Audio/video have no mapping on any Router upstream: they are removed
    /// (with the notice) even for vision-capable models, while supported
    /// image parts stay multimodal.
    @Test func routerWireCompatibleMessages_stripsAudioEvenForVisionModel() throws {
        let user = ChatMessage(
            role: "user",
            content: "listen and look",
            contentParts: [
                .text("listen and look"),
                .imageUrl(url: "data:image/png;base64,BBBB", detail: nil),
                .audioInput(data: "AAAA", format: "wav"),
            ]
        )
        let normalized = RemoteProviderService.routerWireCompatibleMessages(
            [user],
            modelSupportsImageInput: true
        )
        let message = try #require(normalized.first)
        let parts = try #require(message.contentParts)
        #expect(message.audioInputs.isEmpty, "audio part must be removed")
        #expect(message.imageUrls == ["data:image/png;base64,BBBB"], "image part must survive")
        // The removal notice rides as a trailing text part.
        let texts = parts.compactMap { part -> String? in
            if case .text(let text) = part { return text }
            return nil
        }
        #expect(texts.contains { $0.contains("removed") })
    }

    /// The terse Router upstream rejection maps to actionable user copy.
    @Test func friendlyUpstreamRejection_mapsRouterStringContentError() {
        let friendly = RemoteProviderService.friendlyUpstreamRejection(
            "user message content must be a string"
        )
        #expect(friendly?.contains("attachment") == true)
        #expect(friendly?.contains("retry") == true)
        #expect(
            RemoteProviderService.friendlyUpstreamRejection("some other upstream error") == nil
        )
        #expect(
            RemoteProviderService.isUserMediaContentShapeRejection(
                Data(#"{"error":{"message":"USER MESSAGE CONTENT MUST BE A STRING"}}"#.utf8)
            )
        )

        // End-to-end through the error-envelope extractor, as the streaming
        // path surfaces it.
        let body = Data(
            #"{"error":{"code":"*","message":"user message content must be a string"}}"#.utf8
        )
        let extracted = RemoteProviderService.extractErrorMessage(from: body, statusCode: 400)
        #expect(extracted.contains("attachment"))
        #expect(!extracted.contains("must be a string"))
    }

    @Test func extractErrorMessage_surfacesOpenRouterUpstreamRaw() {
        let body = Data(
            #"{"error":{"message":"Provider returned error","code":400,"metadata":{"raw":"{\"message\":\"tool_choice: type \\\"tool\\\" and \\\"any\\\" are not supported for this model.\"}","provider_name":"Amazon Bedrock"}}}"#.utf8
        )
        let extracted = RemoteProviderService.extractErrorMessage(from: body, statusCode: 400)
        #expect(extracted.contains("Provider returned error"))
        #expect(extracted.contains("are not supported for this model"))
        #expect(extracted.contains("(code: 400)"))
    }

    @Test func extractErrorMessage_plainTextOpenRouterRaw() {
        let body = Data(
            #"{"error":{"message":"Provider returned error","metadata":{"raw":"upstream exploded"}}}"#.utf8
        )
        let extracted = RemoteProviderService.extractErrorMessage(from: body, statusCode: 502)
        #expect(extracted == "Provider returned error: upstream exploded")
    }

    @Test func routerWireCompatibleMessages_includesEmptyStringForAssistantToolHistory() throws {
        let assistant = ChatMessage(
            role: "assistant",
            content: nil,
            tool_calls: [
                ToolCall(
                    id: "call_1",
                    type: "function",
                    function: ToolCallFunction(name: "sandbox_exec", arguments: #"{"cmd":"pwd"}"#)
                )
            ],
            tool_call_id: nil
        )

        let normalized = RemoteProviderService.routerWireCompatibleMessages([assistant])
        let array = try Self.encodeAsArray(normalized)
        let assistantJSON = try #require(array.first)

        #expect(assistantJSON["content"] as? String == "")
        #expect(assistantJSON["tool_calls"] != nil)
    }

    @Test func routerWireCompatibleMessages_dropsTrailingPlainAssistantPrefill() throws {
        let messages = [
            ChatMessage(role: "system", content: "You are helpful."),
            ChatMessage(role: "user", content: "Build tetris."),
            ChatMessage(role: "assistant", content: "I'll build that now."),
        ]

        let normalized = RemoteProviderService.routerWireCompatibleMessages(messages)

        #expect(normalized.map(\.role) == ["system", "user"])
        #expect(normalized.last?.content == "Build tetris.")
    }

    @Test func routerWireCompatibleMessages_keepsTrailingAssistantToolCallTurn() throws {
        let assistant = ChatMessage(
            role: "assistant",
            content: nil,
            tool_calls: [
                ToolCall(
                    id: "call_1",
                    type: "function",
                    function: ToolCallFunction(name: "sandbox_write_file", arguments: #"{"path":"tetris.html"}"#)
                )
            ],
            tool_call_id: nil
        )

        let normalized = RemoteProviderService.routerWireCompatibleMessages([
            ChatMessage(role: "user", content: "Build tetris."),
            assistant,
        ])
        let array = try Self.encodeAsArray(normalized)
        let assistantJSON = try #require(array.last)

        #expect(normalized.map { $0.role } == ["user", "assistant"])
        #expect(assistantJSON["content"] as? String == "")
        #expect(assistantJSON["tool_calls"] != nil)
    }

    @Test func routerWireCompatibleMessages_collapsesDuplicateToolResultsByCallId() throws {
        let assistant = ChatMessage(
            role: "assistant",
            content: nil,
            tool_calls: [
                ToolCall(
                    id: "toolu_1",
                    type: "function",
                    function: ToolCallFunction(name: "read_file", arguments: #"{"path":"a"}"#)
                )
            ],
            tool_call_id: nil
        )
        let result = ChatMessage(role: "tool", content: "FILE CONTENTS", tool_calls: nil, tool_call_id: "toolu_1")
        let notice = ChatMessage(
            role: "tool",
            content: "[System Notice] history compacted",
            tool_calls: nil,
            tool_call_id: "toolu_1"
        )

        let normalized = RemoteProviderService.routerWireCompatibleMessages([assistant, result, notice])

        #expect(normalized.map(\.role) == ["assistant", "tool"])
        let toolMessage = try #require(normalized.last)
        #expect(toolMessage.tool_call_id == "toolu_1")
        #expect(toolMessage.content == "FILE CONTENTS\n\n[System Notice] history compacted")
    }

    @Test func routerWireCompatibleMessages_keepsDistinctParallelToolResults() throws {
        let assistant = ChatMessage(
            role: "assistant",
            content: nil,
            tool_calls: [
                ToolCall(
                    id: "toolu_1",
                    type: "function",
                    function: ToolCallFunction(name: "read_file", arguments: "{}")
                ),
                ToolCall(
                    id: "toolu_2",
                    type: "function",
                    function: ToolCallFunction(name: "list_dir", arguments: "{}")
                ),
            ],
            tool_call_id: nil
        )
        let first = ChatMessage(role: "tool", content: "A", tool_calls: nil, tool_call_id: "toolu_1")
        let second = ChatMessage(role: "tool", content: "B", tool_calls: nil, tool_call_id: "toolu_2")

        let normalized = RemoteProviderService.routerWireCompatibleMessages([assistant, first, second])

        #expect(normalized.map(\.role) == ["assistant", "tool", "tool"])
        #expect(normalized.dropFirst().compactMap(\.tool_call_id) == ["toolu_1", "toolu_2"])
        #expect(normalized.dropFirst().compactMap(\.content) == ["A", "B"])
    }

    /// Regression for the Osaurus Router HTTP 400 "each tool_use must have a
    /// single result": a transient `[System Notice]` riding the prior result's
    /// tool_call_id must not become a second tool entry on the wire.
    @Test func routerWireCompatibleMessages_singleToolEntryOnWireForNoticeRide() throws {
        let assistant = ChatMessage(
            role: "assistant",
            content: nil,
            tool_calls: [
                ToolCall(id: "toolu_1", type: "function", function: ToolCallFunction(name: "run", arguments: "{}"))
            ],
            tool_call_id: nil
        )
        let result = ChatMessage(role: "tool", content: "ok", tool_calls: nil, tool_call_id: "toolu_1")
        let notice = ChatMessage(
            role: "tool",
            content: "[System Notice] nudge",
            tool_calls: nil,
            tool_call_id: "toolu_1"
        )

        let normalized = RemoteProviderService.routerWireCompatibleMessages([assistant, result, notice])
        let array = try Self.encodeAsArray(normalized)

        let toolEntries = array.filter { ($0["tool_call_id"] as? String) == "toolu_1" }
        #expect(toolEntries.count == 1)
        #expect(toolEntries.first?["content"] as? String == "ok\n\n[System Notice] nudge")
    }

    @Test func toOpenResponsesRequest_translatesUserImagePartsToInputImageParts() throws {
        let pixel = Data([0x89, 0x50, 0x4E, 0x47])
        let request = Self.makeRequest(
            model: "gpt-5.5",
            maxTokens: 1024,
            messages: [
                ChatMessage(role: "user", text: "describe this image", imageData: [pixel])
            ]
        )

        let responses = try request.toOpenResponsesRequest()

        guard case .items(let items) = responses.input, items.count == 1,
            case .message(let message) = items[0],
            case .parts(let parts) = message.content
        else {
            Issue.record("expected a single user message with parts content")
            return
        }
        let images = parts.compactMap { part -> OpenResponsesInputImagePart? in
            if case .inputImage(let image) = part { return image }
            return nil
        }
        #expect(images.count == 1)
        #expect(images.first?.image_url == "data:image/png;base64,\(pixel.base64EncodedString())")
        let texts = parts.compactMap { part -> String? in
            if case .inputText(let text) = part { return text.text }
            return nil
        }
        #expect(texts == ["describe this image"])
    }

    @Test func toOpenResponsesRequest_keepsTextShorthandForTextOnlyUserMessage() throws {
        let request = Self.makeRequest(
            model: "gpt-5.5",
            maxTokens: 1024,
            messages: [ChatMessage(role: "user", content: "just text")]
        )

        let responses = try request.toOpenResponsesRequest()

        guard case .text(let text) = responses.input else {
            Issue.record("expected text shorthand input")
            return
        }
        #expect(text == "just text")
    }

    @Test func toAnthropicRequest_translatesUserImagePartsToImageBlocks() throws {
        let pixel = Data([0x89, 0x50, 0x4E, 0x47])
        let request = Self.makeRequest(
            model: "claude-3-5-sonnet-20241022",
            maxTokens: 1024,
            messages: [
                ChatMessage(role: "user", text: "describe this image", imageData: [pixel])
            ]
        )

        let anthropic = request.toAnthropicRequest()

        #expect(anthropic.messages.count == 1)
        guard case .blocks(let blocks) = anthropic.messages[0].content else {
            Issue.record("expected block content for a user message with an image part")
            return
        }
        let images = blocks.compactMap { block -> AnthropicImageBlock? in
            if case .image(let image) = block { return image }
            return nil
        }
        #expect(images.count == 1)
        #expect(images.first?.source.type == "base64")
        #expect(images.first?.source.media_type == "image/png")
        #expect(images.first?.source.data == pixel.base64EncodedString())

        let texts = blocks.compactMap { block -> String? in
            if case .text(let text) = block { return text.text }
            return nil
        }
        #expect(texts == ["describe this image"])
    }

    @Test func toAnthropicRequest_keepsImageOnlyUserMessage() throws {
        // An image with no accompanying text has a nil `content` string; the
        // encoder used to drop the entire message.
        let pixel = Data([0x89, 0x50, 0x4E, 0x47])
        let request = Self.makeRequest(
            model: "claude-3-5-sonnet-20241022",
            maxTokens: 1024,
            messages: [
                ChatMessage(role: "user", text: "", imageData: [pixel])
            ]
        )

        let anthropic = request.toAnthropicRequest()

        #expect(anthropic.messages.count == 1)
        guard case .blocks(let blocks) = anthropic.messages[0].content else {
            Issue.record("expected block content for an image-only user message")
            return
        }
        #expect(blocks.count == 1)
        guard case .image(let image) = blocks[0] else {
            Issue.record("expected an image block")
            return
        }
        #expect(image.source.data == pixel.base64EncodedString())
    }

    @Test func toAnthropicRequest_keepsPlainStringForTextOnlyUserMessage() throws {
        let request = Self.makeRequest(
            model: "claude-3-5-sonnet-20241022",
            maxTokens: 1024,
            messages: [
                ChatMessage(role: "user", content: "just text")
            ]
        )

        let anthropic = request.toAnthropicRequest()

        #expect(anthropic.messages.count == 1)
        guard case .text(let text) = anthropic.messages[0].content else {
            Issue.record("expected plain string content for a text-only user message")
            return
        }
        #expect(text == "just text")
    }

    @Test func toAnthropicRequest_emitsSingleToolResultPerToolUseId() throws {
        let request = Self.makeRequest(
            model: "claude-3-5-sonnet-20241022",
            maxTokens: 1024,
            messages: [
                ChatMessage(role: "user", content: "read the file"),
                ChatMessage(
                    role: "assistant",
                    content: nil,
                    tool_calls: [
                        ToolCall(
                            id: "toolu_1",
                            type: "function",
                            function: ToolCallFunction(name: "read_file", arguments: "{}")
                        )
                    ],
                    tool_call_id: nil
                ),
                ChatMessage(role: "tool", content: "RESULT", tool_calls: nil, tool_call_id: "toolu_1"),
                ChatMessage(role: "tool", content: "[System Notice] note", tool_calls: nil, tool_call_id: "toolu_1"),
            ]
        )

        let anthropic = request.toAnthropicRequest()
        let blocks = Self.toolResultBlocks(in: anthropic)

        #expect(blocks.count == 1)
        let block = try #require(blocks.first)
        #expect(block.tool_use_id == "toolu_1")
        let text = block.content?.plainText ?? ""
        #expect(text.contains("RESULT"))
        #expect(text.contains("[System Notice] note"))
    }

    @Test func toAnthropicRequest_keepsDistinctToolResults() throws {
        let request = Self.makeRequest(
            model: "claude-3-5-sonnet-20241022",
            maxTokens: 1024,
            messages: [
                ChatMessage(role: "user", content: "go"),
                ChatMessage(
                    role: "assistant",
                    content: nil,
                    tool_calls: [
                        ToolCall(
                            id: "toolu_1",
                            type: "function",
                            function: ToolCallFunction(name: "a", arguments: "{}")
                        ),
                        ToolCall(
                            id: "toolu_2",
                            type: "function",
                            function: ToolCallFunction(name: "b", arguments: "{}")
                        ),
                    ],
                    tool_call_id: nil
                ),
                ChatMessage(role: "tool", content: "A", tool_calls: nil, tool_call_id: "toolu_1"),
                ChatMessage(role: "tool", content: "B", tool_calls: nil, tool_call_id: "toolu_2"),
            ]
        )

        let anthropic = request.toAnthropicRequest()
        let blocks = Self.toolResultBlocks(in: anthropic)

        #expect(blocks.map(\.tool_use_id) == ["toolu_1", "toolu_2"])
    }

    // MARK: - tool_use / tool_result pairing (Anthropic 400 backstop)

    /// An assistant `tool_use` whose `tool_result` was trimmed away (a
    /// non-tool message follows it mid-conversation) must be dropped, not
    /// forwarded as the orphan that trips "tool_use ids were found without
    /// tool_result blocks immediately after". The assistant carries text, so
    /// the turn survives as text-only.
    @Test func toAnthropicRequest_dropsOrphanToolUseKeepingAssistantText() throws {
        let request = Self.makeRequest(
            model: "claude-3-5-sonnet-20241022",
            maxTokens: 1024,
            messages: [
                ChatMessage(role: "user", content: "do it"),
                ChatMessage(
                    role: "assistant",
                    content: "Let me check that file.",
                    tool_calls: [
                        ToolCall(
                            id: "toolu_orphan",
                            type: "function",
                            function: ToolCallFunction(name: "read_file", arguments: "{}")
                        )
                    ],
                    tool_call_id: nil
                ),
                // The tool result was trimmed; a later user turn follows.
                ChatMessage(role: "user", content: "any progress?"),
            ]
        )

        let anthropic = request.toAnthropicRequest()

        #expect(!Self.toolUseBlocks(in: anthropic).contains { $0.id == "toolu_orphan" })
        Self.assertAnthropicToolPairing(anthropic)
    }

    /// An assistant whose ONLY content was an orphaned `tool_use` (no text)
    /// is removed entirely once the dangling call is dropped.
    @Test func toAnthropicRequest_dropsAssistantWhenOnlyOrphanToolUseRemains() throws {
        let request = Self.makeRequest(
            model: "claude-3-5-sonnet-20241022",
            maxTokens: 1024,
            messages: [
                ChatMessage(role: "user", content: "go"),
                ChatMessage(
                    role: "assistant",
                    content: nil,
                    tool_calls: [
                        ToolCall(
                            id: "toolu_orphan",
                            type: "function",
                            function: ToolCallFunction(name: "read_file", arguments: "{}")
                        )
                    ],
                    tool_call_id: nil
                ),
                ChatMessage(role: "user", content: "still there?"),
            ]
        )

        let anthropic = request.toAnthropicRequest()

        #expect(Self.toolUseBlocks(in: anthropic).isEmpty)
        // Only the two user turns remain; no assistant message survives.
        #expect(!anthropic.messages.contains { $0.role == "assistant" })
        Self.assertAnthropicToolPairing(anthropic)
    }

    /// A `tool_result` with no preceding `tool_use` (its assistant turn was
    /// trimmed) is an orphan result and must be dropped.
    @Test func toAnthropicRequest_dropsOrphanToolResult() throws {
        let request = Self.makeRequest(
            model: "claude-3-5-sonnet-20241022",
            maxTokens: 1024,
            messages: [
                ChatMessage(role: "user", content: "go"),
                ChatMessage(role: "tool", content: "STALE RESULT", tool_calls: nil, tool_call_id: "toolu_ghost"),
                ChatMessage(role: "user", content: "continue"),
            ]
        )

        let anthropic = request.toAnthropicRequest()

        #expect(!Self.toolResultBlocks(in: anthropic).contains { $0.tool_use_id == "toolu_ghost" })
        Self.assertAnthropicToolPairing(anthropic)
    }

    /// A `tool` turn with `nil` content must still emit a (non-empty)
    /// `tool_result` rather than being silently skipped, which would orphan
    /// its `tool_use`. Empty content rides as a single space (a truthful
    /// empty result), never fabricated output.
    @Test func toAnthropicRequest_emitsToolResultForNilContent() throws {
        let request = Self.makeRequest(
            model: "claude-3-5-sonnet-20241022",
            maxTokens: 1024,
            messages: [
                ChatMessage(role: "user", content: "run it"),
                ChatMessage(
                    role: "assistant",
                    content: nil,
                    tool_calls: [
                        ToolCall(
                            id: "toolu_1",
                            type: "function",
                            function: ToolCallFunction(name: "run", arguments: "{}")
                        )
                    ],
                    tool_call_id: nil
                ),
                ChatMessage(role: "tool", content: nil, tool_calls: nil, tool_call_id: "toolu_1"),
            ]
        )

        let anthropic = request.toAnthropicRequest()
        let blocks = Self.toolResultBlocks(in: anthropic)

        #expect(blocks.count == 1)
        #expect(blocks.first?.tool_use_id == "toolu_1")
        #expect(!(blocks.first?.content?.plainText.isEmpty ?? true))
        Self.assertAnthropicToolPairing(anthropic)
    }

    /// A trailing assistant tool-call turn (results not yet appended) is NOT
    /// a trimmed-away middle orphan and must be preserved verbatim.
    @Test func toAnthropicRequest_keepsTrailingAssistantToolUse() throws {
        let request = Self.makeRequest(
            model: "claude-3-5-sonnet-20241022",
            maxTokens: 1024,
            messages: [
                ChatMessage(role: "user", content: "go"),
                ChatMessage(
                    role: "assistant",
                    content: nil,
                    tool_calls: [
                        ToolCall(
                            id: "toolu_last",
                            type: "function",
                            function: ToolCallFunction(name: "run", arguments: "{}")
                        )
                    ],
                    tool_call_id: nil
                ),
            ]
        )

        let anthropic = request.toAnthropicRequest()

        #expect(Self.toolUseBlocks(in: anthropic).contains { $0.id == "toolu_last" })
    }

    // MARK: - Signed thinking replay

    private static func signedThinking(_ text: String) -> JSONValue {
        .object(["type": .string("thinking"), "thinking": .string(text), "signature": .string("sig-\(text)")])
    }

    private static func thinkingTexts(in message: AnthropicMessage) -> [String] {
        guard case .blocks(let blocks) = message.content else { return [] }
        return blocks.compactMap { if case .thinking(let block) = $0 { return block.thinking }; return nil }
    }

    /// Earlier user messages are rewritten between turns (the Orchestrator's
    /// session state rides only the latest one), so a signed block from an
    /// earlier exchange no longer matches the content before it and Anthropic
    /// rejects it. Earlier exchanges keep their text and drop their thinking.
    @Test func toAnthropicRequest_dropsThinkingFromEarlierExchanges() throws {
        var earlier = ChatMessage(role: "assistant", content: "First answer.")
        earlier.anthropic_thinking_blocks = [Self.signedThinking("first")]
        let anthropic = Self.makeRequest(
            model: "claude-opus-5",
            maxTokens: 1024,
            messages: [
                ChatMessage(role: "user", content: "first question"),
                earlier,
                ChatMessage(role: "user", content: "follow-up"),
            ]
        ).toAnthropicRequest()

        #expect(anthropic.messages.map(\.role) == ["user", "assistant", "user"])
        #expect(Self.thinkingTexts(in: anthropic.messages[1]).isEmpty)
        guard case .blocks(let blocks) = anthropic.messages[1].content,
            case .text(let text) = blocks.first
        else {
            Issue.record("expected the earlier assistant text to survive")
            return
        }
        #expect(blocks.count == 1 && text.text == "First answer.")
    }

    /// Within the current tool-use loop Anthropic requires the signed block
    /// back, ahead of the `tool_use` it preceded.
    @Test func toAnthropicRequest_keepsThinkingInCurrentToolLoop() throws {
        var earlier = ChatMessage(role: "assistant", content: "First answer.")
        earlier.anthropic_thinking_blocks = [Self.signedThinking("first")]
        var current = ChatMessage(
            role: "assistant",
            content: nil,
            tool_calls: [
                ToolCall(id: "toolu_1", type: "function", function: ToolCallFunction(name: "read_file", arguments: "{}"))
            ],
            tool_call_id: nil
        )
        current.anthropic_thinking_blocks = [Self.signedThinking("current")]
        let anthropic = Self.makeRequest(
            model: "claude-opus-5",
            maxTokens: 1024,
            messages: [
                ChatMessage(role: "user", content: "first question"),
                earlier,
                ChatMessage(role: "user", content: "read the file"),
                current,
                ChatMessage(role: "tool", content: "RESULT", tool_calls: nil, tool_call_id: "toolu_1"),
            ]
        ).toAnthropicRequest()

        #expect(anthropic.messages.map(\.role) == ["user", "assistant", "user", "assistant", "user"])
        #expect(Self.thinkingTexts(in: anthropic.messages[1]).isEmpty)
        #expect(Self.thinkingTexts(in: anthropic.messages[3]) == ["current"])
        guard case .blocks(let blocks) = anthropic.messages[3].content,
            case .thinking(let thinking) = blocks.first,
            case .toolUse(let toolUse) = blocks.last
        else {
            Issue.record("expected thinking first and tool_use last")
            return
        }
        #expect(thinking.signature == "sig-current" && toolUse.id == "toolu_1")
        Self.assertAnthropicToolPairing(anthropic)
    }

    /// An earlier assistant turn that carried only signed thinking has nothing
    /// left to send and is omitted; the request still encodes.
    @Test func toAnthropicRequest_omitsEarlierThinkingOnlyAssistant() throws {
        var thinkingOnly = ChatMessage(role: "assistant", content: nil, tool_calls: nil, tool_call_id: nil)
        thinkingOnly.anthropic_thinking_blocks = [Self.signedThinking("only")]
        let anthropic = Self.makeRequest(
            model: "claude-opus-5",
            maxTokens: 1024,
            messages: [
                ChatMessage(role: "user", content: "first question"),
                thinkingOnly,
                ChatMessage(role: "user", content: "follow-up"),
            ]
        ).toAnthropicRequest()

        #expect(anthropic.messages.map(\.role) == ["user", "user"])
        _ = try JSONEncoder().encode(anthropic)
    }

    @Test func routerWireCompatibleMessages_dropsOrphanToolUse() throws {
        let normalized = RemoteProviderService.routerWireCompatibleMessages([
            ChatMessage(role: "user", content: "go"),
            ChatMessage(
                role: "assistant",
                content: "Looking into it.",
                tool_calls: [
                    ToolCall(
                        id: "toolu_orphan",
                        type: "function",
                        function: ToolCallFunction(name: "read_file", arguments: "{}")
                    )
                ],
                tool_call_id: nil
            ),
            ChatMessage(role: "user", content: "next"),
        ])

        let hasOrphanCall = normalized.contains {
            $0.tool_calls?.contains { $0.id == "toolu_orphan" } ?? false
        }
        #expect(!hasOrphanCall)
        Self.assertChatMessageToolPairing(normalized)
    }

    @Test func routerWireCompatibleMessages_dropsOrphanToolResult() throws {
        let normalized = RemoteProviderService.routerWireCompatibleMessages([
            ChatMessage(role: "user", content: "go"),
            ChatMessage(role: "tool", content: "STALE", tool_calls: nil, tool_call_id: "toolu_ghost"),
            ChatMessage(
                role: "assistant",
                content: nil,
                tool_calls: [
                    ToolCall(id: "toolu_1", type: "function", function: ToolCallFunction(name: "run", arguments: "{}"))
                ],
                tool_call_id: nil
            ),
            ChatMessage(role: "tool", content: "FRESH", tool_calls: nil, tool_call_id: "toolu_1"),
        ])

        #expect(!normalized.contains { $0.role == "tool" && $0.tool_call_id == "toolu_ghost" })
        // The valid pair survives untouched.
        #expect(normalized.contains { $0.role == "tool" && $0.tool_call_id == "toolu_1" })
        Self.assertChatMessageToolPairing(normalized)
    }

    // MARK: - Empty/whitespace content (Anthropic non-whitespace rule)

    /// Empty/whitespace tool output must ride as a NON-WHITESPACE marker.
    /// Anthropic rejects content blocks that aren't non-whitespace text ("text
    /// content blocks must contain non-whitespace text"), so a lone `" "` would
    /// still 400. We send "(no output)" — truthful, never fabricated.
    @Test func toAnthropicRequest_emptyOrWhitespaceToolResultUsesNonWhitespaceMarker() throws {
        for emptyish in ["", "   ", "\n\t "] {
            let request = Self.makeRequest(
                model: "claude-opus-4-8",
                maxTokens: 1024,
                messages: [
                    ChatMessage(role: "user", content: "run it"),
                    ChatMessage(
                        role: "assistant",
                        content: nil,
                        tool_calls: [
                            ToolCall(
                                id: "toolu_1",
                                type: "function",
                                function: ToolCallFunction(name: "run", arguments: "{}")
                            )
                        ],
                        tool_call_id: nil
                    ),
                    ChatMessage(role: "tool", content: emptyish, tool_calls: nil, tool_call_id: "toolu_1"),
                ]
            )

            let anthropic = request.toAnthropicRequest()
            let block = try #require(Self.toolResultBlocks(in: anthropic).first)
            let text = block.content?.plainText ?? ""
            #expect(
                !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                "empty tool result must become non-whitespace text (was \(text.debugDescription))"
            )
            Self.assertAnthropicToolPairing(anthropic)
            Self.assertNoEmptyAnthropicContent(anthropic)
        }
    }

    /// A whitespace-only assistant turn whose only `tool_use` is orphaned must
    /// not emit a whitespace text block (Anthropic 400) — the turn is dropped.
    @Test func toAnthropicRequest_dropsWhitespaceOnlyAssistantWithOrphanToolUse() throws {
        let request = Self.makeRequest(
            model: "claude-opus-4-8",
            maxTokens: 1024,
            messages: [
                ChatMessage(role: "user", content: "go"),
                ChatMessage(
                    role: "assistant",
                    content: "   ",
                    tool_calls: [
                        ToolCall(
                            id: "toolu_orphan",
                            type: "function",
                            function: ToolCallFunction(name: "run", arguments: "{}")
                        )
                    ],
                    tool_call_id: nil
                ),
                ChatMessage(role: "user", content: "still there?"),
            ]
        )

        let anthropic = request.toAnthropicRequest()

        #expect(Self.toolUseBlocks(in: anthropic).isEmpty)
        #expect(!anthropic.messages.contains { $0.role == "assistant" })
        Self.assertAnthropicToolPairing(anthropic)
        Self.assertNoEmptyAnthropicContent(anthropic)
    }

    // MARK: - OpenAI Responses pairing backstop (call_id)

    /// An assistant `function_call` whose output was trimmed away (a non-tool
    /// message follows mid-history) must be dropped, not emitted as the orphan
    /// that 400s "No tool output found for function call".
    @Test func toOpenResponsesRequest_dropsOrphanToolUse() throws {
        let request = Self.makeRequest(
            model: "gpt-5.2",
            maxTokens: 1024,
            messages: [
                ChatMessage(role: "user", content: "go"),
                ChatMessage(
                    role: "assistant",
                    content: "Looking.",
                    tool_calls: [
                        ToolCall(
                            id: "call_orphan",
                            type: "function",
                            function: ToolCallFunction(name: "read", arguments: "{}")
                        )
                    ],
                    tool_call_id: nil
                ),
                ChatMessage(role: "user", content: "next"),
            ]
        )

        let responses = try request.toOpenResponsesRequest(alwaysUseInputItems: true)

        #expect(!Self.functionCallIds(in: responses).contains("call_orphan"))
        Self.assertOpenResponsesToolPairing(responses)
    }

    /// A `function_call_output` with no preceding `function_call` (its assistant
    /// turn was trimmed) 400s "No tool call found for function call output" — it
    /// must be dropped.
    @Test func toOpenResponsesRequest_dropsOrphanToolResult() throws {
        let request = Self.makeRequest(
            model: "gpt-5.2",
            maxTokens: 1024,
            messages: [
                ChatMessage(role: "user", content: "go"),
                ChatMessage(role: "tool", content: "STALE", tool_calls: nil, tool_call_id: "call_ghost"),
                ChatMessage(role: "user", content: "continue"),
            ]
        )

        let responses = try request.toOpenResponsesRequest(alwaysUseInputItems: true)

        #expect(!Self.functionCallOutputIds(in: responses).contains("call_ghost"))
        Self.assertOpenResponsesToolPairing(responses)
    }

    /// A nil-content tool result must still emit a `function_call_output` with a
    /// non-empty `output` — skipping it (the old behavior) would re-orphan its
    /// `function_call`. Empty rides as a truthful "(no output)" marker.
    @Test func toOpenResponsesRequest_emitsFunctionCallOutputForNilContent() throws {
        let request = Self.makeRequest(
            model: "gpt-5.2",
            maxTokens: 1024,
            messages: [
                ChatMessage(role: "user", content: "run"),
                ChatMessage(
                    role: "assistant",
                    content: nil,
                    tool_calls: [
                        ToolCall(
                            id: "call_1",
                            type: "function",
                            function: ToolCallFunction(name: "run", arguments: "{}")
                        )
                    ],
                    tool_call_id: nil
                ),
                ChatMessage(role: "tool", content: nil, tool_calls: nil, tool_call_id: "call_1"),
                ChatMessage(role: "user", content: "done?"),
            ]
        )

        let responses = try request.toOpenResponsesRequest(alwaysUseInputItems: true)
        guard case .items(let items) = responses.input else {
            Issue.record("expected items input")
            return
        }
        let output = items.compactMap { item -> String? in
            if case .functionCallOutput(let o) = item, o.call_id == "call_1" { return o.output }
            return nil
        }.first
        let outputText = try #require(output, "no function_call_output emitted for nil-content tool")
        #expect(!outputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        Self.assertOpenResponsesToolPairing(responses)
    }

    // MARK: - OpenAI-compat wire pairing backstop

    /// The plain OpenAI-compat dispatch (`.openaiLegacy`/`.azureOpenAI`/
    /// `.osaurus`) must drop an orphaned `tool_use` so the upstream never sees
    /// "an assistant message with tool_calls must be followed by tool messages".
    @Test func openAICompatWireBody_dropsOrphanToolUse() throws {
        let messages = [
            ChatMessage(role: "user", content: "go"),
            ChatMessage(
                role: "assistant",
                content: "Looking.",
                tool_calls: [
                    ToolCall(
                        id: "call_orphan",
                        type: "function",
                        function: ToolCallFunction(name: "read", arguments: "{}")
                    )
                ],
                tool_call_id: nil
            ),
            ChatMessage(role: "user", content: "next"),
        ]

        let body = try Self.encodedWireBody(
            providerType: .openaiLegacy,
            host: "api.openai.com",
            model: "gpt-4.1",
            assistantReasoning: "x",
            messages: messages
        )

        #expect(!body.contains("call_orphan"))
        let payload = try Self.decodeAsDictionary(Data(body.utf8))
        let wireMessages = try #require(payload["messages"] as? [[String: Any]])
        Self.assertWireMessagesToolPairing(wireMessages)
    }

    // MARK: - Gemini thought_signature preservation

    /// Gemini 3 enforces a `thought_signature` on a surviving `functionCall`
    /// part of the current turn (omitting it 400s). The pairing backstop FILTERS
    /// calls (it keeps the original `ToolCall`), so a kept call's signature must
    /// ride through encode unchanged. This guards a future refactor that rebuilds
    /// `ToolCall`s and silently drops the signature.
    @Test func toGeminiRequest_preservesThoughtSignatureForSurvivingCall() throws {
        let messages = [
            ChatMessage(role: "user", content: "weather?"),
            ChatMessage(
                role: "assistant",
                content: nil,
                tool_calls: [
                    ToolCall(
                        id: "call_1",
                        type: "function",
                        function: ToolCallFunction(name: "get_weather", arguments: "{}"),
                        geminiThoughtSignature: "SIG_ABC123"
                    )
                ],
                tool_call_id: nil
            ),
            ChatMessage(role: "tool", content: "sunny", tool_calls: nil, tool_call_id: "call_1"),
            // An orphaned call afterwards forces the pairing pass to filter.
            ChatMessage(
                role: "assistant",
                content: "Checking again.",
                tool_calls: [
                    ToolCall(
                        id: "call_orphan",
                        type: "function",
                        function: ToolCallFunction(name: "noop", arguments: "{}")
                    )
                ],
                tool_call_id: nil
            ),
            ChatMessage(role: "user", content: "and tomorrow?"),
        ]
        let request = Self.makeRequest(model: "gemini-2.5-pro", maxTokens: 1024, messages: messages)
        let gemini = request.toGeminiRequest()

        #expect(Self.functionCallSignature(in: gemini, name: "get_weather") == "SIG_ABC123")
        #expect(Self.functionCallSignature(in: gemini, name: "noop") == nil)
        Self.assertGeminiToolPairing(gemini)
    }

    // MARK: - Full pipeline: trim → encode (no orphans, no empty/whitespace)

    /// The canonical failure mode: a full context window trims history, and the
    /// trimmed transcript is then encoded. Each provider path must come out with
    /// the tool-pairing invariant intact and no empty/whitespace content blocks.
    @Test func trimThenEncode_anthropic_noOrphansNoEmptyBlocks() throws {
        let trimmed = Self.tinyTrimmed(Self.makeToolLoopHistory(units: 14))
        let anthropic = Self.makeRequest(
            model: "claude-opus-4-8",
            maxTokens: 1024,
            messages: trimmed
        ).toAnthropicRequest()

        #expect(!Self.toolResultBlocks(in: anthropic).isEmpty, "trim should still leave tool units to encode")
        Self.assertAnthropicToolPairing(anthropic)
        Self.assertNoEmptyAnthropicContent(anthropic)
    }

    @Test func trimThenEncode_openResponses_noOrphans() throws {
        let trimmed = Self.tinyTrimmed(Self.makeToolLoopHistory(units: 14))
        let responses = try Self.makeRequest(
            model: "gpt-5.2",
            maxTokens: 1024,
            messages: trimmed
        ).toOpenResponsesRequest(alwaysUseInputItems: true)

        #expect(!Self.functionCallIds(in: responses).isEmpty, "trim should still leave function_calls to encode")
        Self.assertOpenResponsesToolPairing(responses)
    }

    @Test func trimThenEncode_gemini_noOrphans() throws {
        let trimmed = Self.tinyTrimmed(Self.makeToolLoopHistory(units: 14))
        let gemini = Self.makeRequest(
            model: "gemini-2.5-pro",
            maxTokens: 1024,
            messages: trimmed
        ).toGeminiRequest()

        Self.assertGeminiToolPairing(gemini)
    }

    @Test func trimThenEncode_openAICompat_noOrphans() throws {
        let trimmed = Self.tinyTrimmed(Self.makeToolLoopHistory(units: 14))
        let body = try Self.encodedWireBody(
            providerType: .openaiLegacy,
            host: "api.openai.com",
            model: "gpt-4.1",
            assistantReasoning: "x",
            messages: trimmed
        )
        let payload = try Self.decodeAsDictionary(Data(body.utf8))
        let wireMessages = try #require(payload["messages"] as? [[String: Any]])
        Self.assertWireMessagesToolPairing(wireMessages)
    }

    @Test func echoesReasoningContent_trueForDeepSeekHost() throws {
        #expect(
            RemoteProviderService.echoesReasoningContent(
                providerType: .openaiLegacy,
                host: "api.deepseek.com",
                model: "deepseek-chat"
            ) == true
        )
    }

    /// Local ds4 servers run on `localhost`, so the host alone can't tell
    /// us they're DeepSeek-family; we have to look at the model id too.
    @Test func echoesReasoningContent_trueForLocalHostWithDeepSeekModel() throws {
        let cases: [(host: String, model: String)] = [
            ("localhost:8888", "deepseek-v4-flash"),
            ("127.0.0.1:9000", "deepseek-r1"),
            ("ds4.local", "DeepSeek-V3"),
        ]
        for c in cases {
            #expect(
                RemoteProviderService.echoesReasoningContent(
                    providerType: .openaiLegacy,
                    host: c.host,
                    model: c.model
                ) == true,
                "expected reasoning_content echo for host=\(c.host) model=\(c.model)"
            )
        }
    }

    @Test func echoesReasoningContent_falseForOtherOpenAICompatHosts() throws {
        for host in ["api.x.ai", "api.venice.ai", "openrouter.ai", "api.openai.com", "api.together.xyz"] {
            #expect(
                RemoteProviderService.echoesReasoningContent(
                    providerType: .openaiLegacy,
                    host: host,
                    model: "gpt-4o-mini"
                ) == false
            )
        }
    }

    @Test func echoesReasoningContent_falseForNonOpenAICompatProviders() throws {
        for providerType: RemoteProviderType in [.anthropic, .openResponses, .openAICodex, .gemini, .osaurus] {
            #expect(
                RemoteProviderService.echoesReasoningContent(
                    providerType: providerType,
                    host: "api.deepseek.com",
                    model: "deepseek-chat"
                ) == false
            )
        }
    }

    @Test func strippingReasoningContent_clearsAssistantReasoningPreservingOtherFields() throws {
        let toolCall = ToolCall(
            id: "c1",
            type: "function",
            function: ToolCallFunction(name: "lookup", arguments: "{}")
        )
        let messages: [ChatMessage] = [
            ChatMessage(role: "user", content: "q"),
            ChatMessage(
                role: "assistant",
                content: "answer",
                tool_calls: [toolCall],
                tool_call_id: nil,
                reasoning_content: "private thought"
            ),
            ChatMessage(role: "tool", content: "result", tool_calls: nil, tool_call_id: "c1"),
        ]

        let stripped = RemoteProviderService.strippingReasoningContent(from: messages)

        #expect(stripped.count == 3)
        #expect(stripped[1].reasoning_content == nil)
        #expect(stripped[1].content == "answer")
        #expect(stripped[1].tool_calls?.first?.id == "c1")
        #expect(stripped[2].tool_call_id == "c1")
    }

    @Test func strippingReasoningContent_returnsMessagesUnchangedWhenNoneHaveReasoning() throws {
        let messages: [ChatMessage] = [
            ChatMessage(role: "user", content: "hi"),
            ChatMessage(role: "assistant", content: "hello", tool_calls: nil, tool_call_id: nil),
        ]

        let stripped = RemoteProviderService.strippingReasoningContent(from: messages)

        #expect(stripped.count == 2)
        #expect(stripped[0].reasoning_content == nil)
        #expect(stripped[1].reasoning_content == nil)
    }

    /// End-to-end: a follow-up turn against a local ds4 server must keep
    /// `reasoning_content` on the wire so ds4's prompt template renders the
    /// same `<think>…</think>` block that produced its cached KV state.
    @Test func wireBody_includesReasoningContent_forLocalDS4() throws {
        let body = try Self.encodedWireBody(
            providerType: .openaiLegacy,
            host: "localhost:8888",
            model: "deepseek-v4-flash",
            assistantReasoning: "The user wants weather; call get_weather."
        )

        #expect(body.contains("\"reasoning_content\""))
        #expect(body.contains("The user wants weather"))
    }

    /// Symmetric guard: non-DeepSeek host+model still strips
    /// `reasoning_content` to avoid unknown-field rejections on strict schemas.
    @Test func wireBody_omitsReasoningContent_forNonDeepSeekRemote() throws {
        let body = try Self.encodedWireBody(
            providerType: .openaiLegacy,
            host: "api.openai.com",
            model: "gpt-5",
            assistantReasoning: "internal trace"
        )

        #expect(!body.contains("\"reasoning_content\""))
        #expect(!body.contains("internal trace"))
    }

    @Test func wireBody_routerExplicitlyRejectsClampToBalance() throws {
        let routerBody = try Self.encodedWireBody(
            providerType: .osaurusRouter,
            host: "router.osaurus.ai",
            model: "venice/minimax-m3",
            assistantReasoning: "hidden trace"
        )
        let openAICompatBody = try Self.encodedWireBody(
            providerType: .openaiLegacy,
            host: "api.openai.com",
            model: "gpt-5",
            assistantReasoning: "hidden trace"
        )

        #expect(routerBody.contains("\"clamp_to_balance\":false"))
        #expect(!openAICompatBody.contains("\"clamp_to_balance\""))
    }

    // MARK: - prompt_cache_key (session-scoped OpenAI prompt-cache routing)

    @Test func supportsPromptCacheKey_allowlistsKeyedCacheTargets() throws {
        #expect(
            RemoteProviderService.supportsPromptCacheKey(
                providerType: .openaiLegacy,
                host: "api.openai.com"
            )
        )
        #expect(
            RemoteProviderService.supportsPromptCacheKey(
                providerType: .openaiLegacy,
                host: "eu.api.openai.com"
            )
        )
        #expect(
            RemoteProviderService.supportsPromptCacheKey(
                providerType: .openResponses,
                host: "api.openai.com"
            )
        )
        // Osaurus Router validates and forwards the key upstream (OpenAI,
        // xAI) so cached turns bill at the discounted rate — any host.
        #expect(
            RemoteProviderService.supportsPromptCacheKey(
                providerType: .osaurusRouter,
                host: "router.osaurus.ai"
            )
        )
        #expect(
            RemoteProviderService.supportsPromptCacheKey(
                providerType: .osaurusRouter,
                host: "staging-router.example.com"
            )
        )
        // Azure OpenAI Foundry shares OpenAI's request schema.
        #expect(
            RemoteProviderService.supportsPromptCacheKey(
                providerType: .azureOpenAI,
                host: "my-resource.openai.azure.com"
            )
        )
        // OpenRouter forwards the key to OpenAI-backed models.
        #expect(
            RemoteProviderService.supportsPromptCacheKey(
                providerType: .openaiLegacy,
                host: "openrouter.ai"
            )
        )
        #expect(
            RemoteProviderService.supportsPromptCacheKey(
                providerType: .openaiLegacy,
                host: "OpenRouter.ai"
            )
        )
        // Third-party OpenAI-compat schemas can be strict about unknown
        // fields — same rationale as router-only `idempotency_key`.
        for host in ["api.x.ai", "api.deepseek.com", "api.fireworks.ai", "api.venice.ai", "notopenrouter.ai"] {
            #expect(
                !RemoteProviderService.supportsPromptCacheKey(
                    providerType: .openaiLegacy,
                    host: host
                ),
                "\(host)"
            )
        }
        #expect(
            !RemoteProviderService.supportsPromptCacheKey(
                providerType: .anthropic,
                host: "api.anthropic.com"
            )
        )
        #expect(
            !RemoteProviderService.supportsPromptCacheKey(
                providerType: .gemini,
                host: "generativelanguage.googleapis.com"
            )
        )
        #expect(
            !RemoteProviderService.supportsPromptCacheKey(
                providerType: .osaurus,
                host: "127.0.0.1"
            )
        )
        #expect(
            !RemoteProviderService.supportsPromptCacheKey(
                providerType: .openAICodex,
                host: "chatgpt.com"
            )
        )
    }

    @Test func promptCacheKey_isSessionScopedAndRouterSafe() throws {
        let key = RemoteProviderService.promptCacheKey(forSession: "6F9619FF-8B86-D011-B42D-00C04FC964FF")
        #expect(key == "osaurus-session-6F9619FF-8B86-D011-B42D-00C04FC964FF")
        // Router accepts `[A-Za-z0-9._:-]{1,200}`; UUID session ids fit.
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789._:-")
        #expect(key.unicodeScalars.allSatisfy { allowed.contains($0) })
        #expect(key.count <= RemoteProviderService.promptCacheKeyMaxLength)
    }

    private static let promptCacheKeyAllowed = CharacterSet(
        charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789.:-")

    private static func expectWireSafePromptCacheKey(_ key: String, _ comment: Comment? = nil) {
        #expect(!key.isEmpty, comment)
        #expect(key.count <= 64, comment)
        #expect(key.unicodeScalars.allSatisfy { promptCacheKeyAllowed.contains($0) }, comment)
    }

    @Test func promptCacheKey_hashesHandoffSessionIdsToAStableValidKey() throws {
        // The Configurator handoff's id is 65 characters and carries `_`:
        // `osaurus-session-` + it is 81, which OpenAI 400s (max 64).
        let sessionId = "handoff-configurator_handoff-6F9619FF-8B86-D011-B42D-00C04FC964FF"
        let key = RemoteProviderService.promptCacheKey(forSession: sessionId)
        Self.expectWireSafePromptCacheKey(key)
        #expect(key.hasPrefix("osaurus-session-"))
        #expect(key.count == "osaurus-session-".count + 32)
        #expect(RemoteProviderService.promptCacheKey(forSession: sessionId) == key)
    }

    @Test func promptCacheKey_distinctLongSessionIdsGetDistinctKeys() throws {
        let a = RemoteProviderService.promptCacheKey(
            forSession: "spawn-6F9619FF-8B86-D011-B42D-00C04FC964FF-0A1B2C3D-4E5F-6071-8293-A4B5C6D7E8F9")
        let b = RemoteProviderService.promptCacheKey(
            forSession: "spawn-6F9619FF-8B86-D011-B42D-00C04FC964FF-0A1B2C3D-4E5F-6071-8293-A4B5C6D7E8FA")
        Self.expectWireSafePromptCacheKey(a)
        Self.expectWireSafePromptCacheKey(b)
        #expect(a != b)
    }

    @Test func promptCacheKey_keepsShortValidIdsAndHashesInvalidCharset() throws {
        // At the limit: 16-char prefix + 48-char id = 64, sent unchanged.
        let atLimit = String(repeating: "a", count: 48)
        #expect(RemoteProviderService.promptCacheKey(forSession: atLimit) == "osaurus-session-" + atLimit)
        // Short but outside the Router's charset.
        let underscored = RemoteProviderService.promptCacheKey(forSession: "eval_run")
        Self.expectWireSafePromptCacheKey(underscored)
        #expect(underscored != "osaurus-session-eval_run")
    }

    @Test func codexPayload_neverCarriesAnOverlongPromptCacheKey() throws {
        let request = Self.makeRequest(model: "gpt-5.2", maxTokens: 128)
        // Codex sends its UUIDv7 session id bare, as codex-rs does.
        let uuid = "019f4860-9ca3-7000-81e9-08939c58b0fa"
        let uuidPayload = try Self.decodeAsDictionary(
            request.toCodexOpenResponsesRequest().toCodexOAuthPayloadData(
                sessionId: uuid, usesResponsesLite: false))
        #expect(uuidPayload["prompt_cache_key"] as? String == uuid)

        for sessionId in [
            "handoff-configurator_handoff-6F9619FF-8B86-D011-B42D-00C04FC964FF",
            "spawn-6F9619FF-8B86-D011-B42D-00C04FC964FF-0A1B2C3D-4E5F-6071-8293-A4B5C6D7E8F9",
        ] {
            for lite in [false, true] {
                let payload = try Self.decodeAsDictionary(
                    request.toCodexOpenResponsesRequest().toCodexOAuthPayloadData(
                        sessionId: sessionId, usesResponsesLite: lite))
                let key = try #require(payload["prompt_cache_key"] as? String)
                Self.expectWireSafePromptCacheKey(key, Comment(rawValue: "\(sessionId) lite=\(lite)"))
                #expect(key == RemoteProviderService.promptCacheKey(forSession: sessionId))
            }
        }
    }

    @Test func wireBody_carriesPromptCacheKeyOnlyWhenSet() throws {
        var request = Self.makeRequest(model: "gpt-5.2", maxTokens: 128)
        let bare = try JSONEncoder.osaurusCanonical().encode(request)
        #expect(!String(decoding: bare, as: UTF8.self).contains("prompt_cache_key"))

        request.promptCacheKey = "osaurus-session-ABC"
        let payload = try Self.decodeAsDictionary(
            try JSONEncoder.osaurusCanonical().encode(request)
        )
        #expect(payload["prompt_cache_key"] as? String == "osaurus-session-ABC")
    }

    @Test func buildChatRequest_setsSessionScopedPromptCacheKeyPerTarget() async throws {
        func service(host: String, providerType: RemoteProviderType) -> RemoteProviderService {
            RemoteProviderService(
                provider: RemoteProvider(
                    name: "p",
                    host: host,
                    providerProtocol: .https,
                    port: nil,
                    basePath: "/v1",
                    authType: .none,
                    providerType: providerType
                ),
                models: ["gpt-5.2"],
                resolvedHeaders: [:]
            )
        }
        let params = GenerationParameters(
            temperature: 0.7,
            maxTokens: 256,
            sessionId: "SESSION-1"
        )

        let openAIReq = await service(host: "api.openai.com", providerType: .openaiLegacy)
            .buildChatRequest(
                messages: [ChatMessage(role: "user", content: "hi")],
                parameters: params,
                model: "gpt-5.2",
                stream: true,
                tools: nil,
                toolChoice: nil
            )
        #expect(openAIReq.promptCacheKey == "osaurus-session-SESSION-1")

        let compatReq = await service(host: "api.x.ai", providerType: .openaiLegacy)
            .buildChatRequest(
                messages: [ChatMessage(role: "user", content: "hi")],
                parameters: params,
                model: "grok-4",
                stream: true,
                tools: nil,
                toolChoice: nil
            )
        #expect(compatReq.promptCacheKey == nil)
        #expect(compatReq.openRouterSessionId == nil)

        // No session id → no key, even on the genuine OpenAI host.
        let noSessionReq = await service(host: "api.openai.com", providerType: .openaiLegacy)
            .buildChatRequest(
                messages: [ChatMessage(role: "user", content: "hi")],
                parameters: GenerationParameters(temperature: 0.7, maxTokens: 256),
                model: "gpt-5.2",
                stream: true,
                tools: nil,
                toolChoice: nil
            )
        #expect(noSessionReq.promptCacheKey == nil)

        // Router: key travels with every session turn, including agent-loop
        // tool rounds (same session id, tool-result tail), next to the
        // router-only idempotency fields.
        let routerReq = await service(host: "router.osaurus.ai", providerType: .osaurusRouter)
            .buildChatRequest(
                messages: [
                    ChatMessage(role: "user", content: "hi"),
                    ChatMessage(
                        role: "assistant",
                        content: "",
                        tool_calls: [
                            ToolCall(
                                id: "call_1",
                                type: "function",
                                function: ToolCallFunction(name: "f", arguments: "{}")
                            )
                        ],
                        tool_call_id: nil
                    ),
                    ChatMessage(role: "tool", content: "ok", tool_calls: nil, tool_call_id: "call_1"),
                ],
                parameters: params,
                model: "gpt-5.2",
                stream: true,
                tools: nil,
                toolChoice: nil
            )
        #expect(routerReq.promptCacheKey == "osaurus-session-SESSION-1")
        #expect(routerReq.openRouterSessionId == nil)
        let routerPayload = try Self.decodeAsDictionary(
            try JSONEncoder.osaurusCanonical().encode(routerReq)
        )
        #expect(routerPayload["prompt_cache_key"] as? String == "osaurus-session-SESSION-1")
        #expect(routerPayload["session_id"] == nil)

        // Azure: key only (no session_id).
        let azureReq = await service(host: "my-resource.openai.azure.com", providerType: .azureOpenAI)
            .buildChatRequest(
                messages: [ChatMessage(role: "user", content: "hi")],
                parameters: params,
                model: "gpt-5.2",
                stream: true,
                tools: nil,
                toolChoice: nil
            )
        #expect(azureReq.promptCacheKey == "osaurus-session-SESSION-1")
        #expect(azureReq.openRouterSessionId == nil)
        let azurePayload = try Self.decodeAsDictionary(
            try JSONEncoder.osaurusCanonical().encode(azureReq)
        )
        #expect(azurePayload["prompt_cache_key"] as? String == "osaurus-session-SESSION-1")
        #expect(azurePayload["session_id"] == nil)

        // OpenRouter: key + sticky-routing session_id, model still on the wire.
        let openRouterReq = await service(host: "openrouter.ai", providerType: .openaiLegacy)
            .buildChatRequest(
                messages: [ChatMessage(role: "user", content: "hi")],
                parameters: params,
                model: "openai/gpt-5.2",
                stream: true,
                tools: nil,
                toolChoice: nil
            )
        #expect(openRouterReq.promptCacheKey == "osaurus-session-SESSION-1")
        #expect(openRouterReq.openRouterSessionId == "SESSION-1")
        #expect(openRouterReq.remoteAgentSessionId == nil)
        let openRouterPayload = try Self.decodeAsDictionary(
            try JSONEncoder.osaurusCanonical().encode(openRouterReq)
        )
        #expect(openRouterPayload["prompt_cache_key"] as? String == "osaurus-session-SESSION-1")
        #expect(openRouterPayload["session_id"] as? String == "SESSION-1")
        #expect(openRouterPayload["model"] as? String == "openai/gpt-5.2")
        #expect(openRouterPayload["idempotency_key"] == nil)

        // OpenRouter without a session id: neither field.
        let openRouterNoSession = await service(host: "openrouter.ai", providerType: .openaiLegacy)
            .buildChatRequest(
                messages: [ChatMessage(role: "user", content: "hi")],
                parameters: GenerationParameters(temperature: 0.7, maxTokens: 256),
                model: "openai/gpt-5.2",
                stream: true,
                tools: nil,
                toolChoice: nil
            )
        #expect(openRouterNoSession.promptCacheKey == nil)
        #expect(openRouterNoSession.openRouterSessionId == nil)
        let bare = try JSONEncoder.osaurusCanonical().encode(openRouterNoSession)
        #expect(!String(decoding: bare, as: UTF8.self).contains("session_id"))

        // Other compat hosts: neither, even with a session.
        for host in ["api.deepseek.com", "api.fireworks.ai"] {
            let req = await service(host: host, providerType: .openaiLegacy)
                .buildChatRequest(
                    messages: [ChatMessage(role: "user", content: "hi")],
                    parameters: params,
                    model: "m",
                    stream: true,
                    tools: nil,
                    toolChoice: nil
                )
            #expect(req.promptCacheKey == nil, Comment(rawValue: host))
            #expect(req.openRouterSessionId == nil, Comment(rawValue: host))
            let payload = try Self.decodeAsDictionary(try JSONEncoder.osaurusCanonical().encode(req))
            #expect(payload["prompt_cache_key"] == nil, Comment(rawValue: host))
            #expect(payload["session_id"] == nil, Comment(rawValue: host))
        }
    }

    /// Surfaces that don't derive a key (subagent runner, plugin
    /// completions) still get a synthesized per-request `auto-` key on the
    /// Router path, so `connectWithRetry` re-POSTs can be deduped
    /// server-side instead of double-billing. Non-router upstreams must
    /// keep omitting the field (some 422 on unknown keys).
    @Test func buildChatRequest_synthesizesRouterIdempotencyKeyWhenNil() async throws {
        func service(host: String, providerType: RemoteProviderType) -> RemoteProviderService {
            RemoteProviderService(
                provider: RemoteProvider(
                    name: "p",
                    host: host,
                    providerProtocol: .https,
                    port: nil,
                    basePath: "/v1",
                    authType: .none,
                    providerType: providerType
                ),
                models: ["osaurus/minimax-m3"],
                resolvedHeaders: [:]
            )
        }
        let params = GenerationParameters(temperature: 0.7, maxTokens: 256)

        let routerReq = await service(host: "router.osaurus.ai", providerType: .osaurusRouter)
            .buildChatRequest(
                messages: [ChatMessage(role: "user", content: "hi")],
                parameters: params,
                model: "osaurus/minimax-m3",
                stream: true,
                tools: nil,
                toolChoice: nil
            )
        let synthesized = try #require(routerReq.idempotencyKey)
        #expect(synthesized.hasPrefix("auto-"))
        #expect(synthesized.count > "auto-".count)

        // A surface-supplied key is passed through untouched.
        let suppliedReq = await service(host: "router.osaurus.ai", providerType: .osaurusRouter)
            .buildChatRequest(
                messages: [ChatMessage(role: "user", content: "hi")],
                parameters: GenerationParameters(
                    temperature: 0.7,
                    maxTokens: 256,
                    idempotencyKey: "run-abc:2:deadbeef"
                ),
                model: "osaurus/minimax-m3",
                stream: true,
                tools: nil,
                toolChoice: nil
            )
        #expect(suppliedReq.idempotencyKey == "run-abc:2:deadbeef")

        // Non-router: still no key, even with none supplied.
        let compatReq = await service(host: "api.x.ai", providerType: .openaiLegacy)
            .buildChatRequest(
                messages: [ChatMessage(role: "user", content: "hi")],
                parameters: params,
                model: "grok-4",
                stream: true,
                tools: nil,
                toolChoice: nil
            )
        #expect(compatReq.idempotencyKey == nil)
    }

    @Test func wireBody_routerMatchesVeniceToolRequest_exceptRouterOnlyFields() throws {
        let priorCall = ToolCall(
            id: "call_write_1",
            type: "function",
            function: ToolCallFunction(
                name: "sandbox_write_file",
                arguments: #"{"path":"tetris.html","content":"<html></html>"}"#
            )
        )
        let messages = [
            ChatMessage(role: "user", content: "build me a game of tetris"),
            ChatMessage(
                role: "assistant",
                content: nil,
                tool_calls: [priorCall],
                tool_call_id: nil
            ),
            ChatMessage(
                role: "tool",
                content: #"{"ok":true,"path":"tetris.html"}"#,
                tool_calls: nil,
                tool_call_id: "call_write_1"
            ),
        ]

        let veniceBody = try Self.encodedWireBody(
            providerType: .openaiLegacy,
            host: "api.venice.ai",
            model: "minimax-m3",
            assistantReasoning: "hidden trace",
            tools: [Self.topLevelAnyOfTool],
            messages: messages,
            toolChoice: .auto
        )
        let routerBody = try Self.encodedWireBody(
            providerType: .osaurusRouter,
            host: "router.osaurus.ai",
            model: "venice/minimax-m3",
            assistantReasoning: "hidden trace",
            tools: [Self.topLevelAnyOfTool],
            messages: messages,
            toolChoice: .auto,
            idempotencyKey: "run-abc:1"
        )

        let venice = try Self.decodeAsDictionary(Data(veniceBody.utf8))
        let router = try Self.decodeAsDictionary(Data(routerBody.utf8))

        #expect(venice["tool_choice"] as? String == "auto")
        #expect(router["tool_choice"] as? String == "auto")
        #expect(venice["clamp_to_balance"] == nil)
        #expect(router["clamp_to_balance"] as? Bool == false)
        #expect(venice["idempotency_key"] == nil)
        #expect(router["idempotency_key"] as? String == "run-abc:1")

        let veniceMessages = try #require(venice["messages"] as? [[String: Any]])
        let routerMessages = try #require(router["messages"] as? [[String: Any]])
        #expect(veniceMessages[1]["content"] == nil)
        #expect(routerMessages[1]["content"] as? String == "")
        #expect(veniceMessages[1]["tool_calls"] != nil)
        #expect(routerMessages[1]["tool_calls"] != nil)

        let veniceTools = try #require(venice["tools"] as? [[String: Any]])
        let routerTools = try #require(router["tools"] as? [[String: Any]])
        let veniceFunction = try #require(veniceTools.first?["function"] as? [String: Any])
        let routerFunction = try #require(routerTools.first?["function"] as? [String: Any])
        #expect(veniceFunction["name"] as? String == "share_artifact")
        #expect(routerFunction["name"] as? String == "share_artifact")

        let veniceParams = try #require(veniceFunction["parameters"] as? [String: Any])
        let routerParams = try #require(routerFunction["parameters"] as? [String: Any])
        #expect(veniceParams["anyOf"] != nil)
        #expect(routerParams["anyOf"] == nil)
    }

    /// Mirrors the strip-or-echo branch in `buildURLRequest`, then encodes
    /// with the canonical encoder. Returns the wire body as a string.
    private static func encodedWireBody(
        providerType: RemoteProviderType,
        host: String,
        model: String,
        assistantReasoning: String,
        tools: [Tool]? = nil,
        messages: [ChatMessage]? = nil,
        toolChoice: ToolChoiceOption? = nil,
        idempotencyKey: String? = nil
    ) throws -> String {
        let wireTools: [Tool]?
        if let tools,
            RemoteProviderService.enforcesTopLevelParameterSchemaRestrictions(
                providerType: providerType,
                host: host
            )
        {
            wireTools = tools.map(RemoteProviderService.strippingRestrictedTopLevelSchemaKeys)
        } else {
            wireTools = tools
        }

        let request = RemoteChatRequest(
            model: model,
            messages: messages ?? [
                ChatMessage(role: "user", content: "hi"),
                ChatMessage(
                    role: "assistant",
                    content: "answer",
                    tool_calls: nil,
                    tool_call_id: nil,
                    reasoning_content: assistantReasoning
                ),
            ],
            temperature: nil,
            max_completion_tokens: nil,
            stream: false,
            top_p: nil,
            frequency_penalty: nil,
            presence_penalty: nil,
            stop: nil,
            tools: wireTools,
            tool_choice: toolChoice,
            reasoning_effort: nil,
            reasoning: nil,
            thinking: nil,
            modelOptions: [:],
            veniceParameters: nil
        )

        var outbound = request
        outbound.idempotencyKey = idempotencyKey
        if !RemoteProviderService.echoesReasoningContent(
            providerType: providerType,
            host: host,
            model: model
        ) {
            outbound.messages = RemoteProviderService.strippingReasoningContent(from: outbound.messages)
        }
        if providerType == .osaurusRouter {
            outbound.messages = RemoteProviderService.routerWireCompatibleMessages(outbound.messages)
            outbound.clamp_to_balance = false
        } else {
            // Mirror buildURLRequest: plain OpenAI-compat upstreams run the
            // dedupe + pairing backstop so a trimmed half-pair can't 400.
            outbound.messages = RemoteProviderService.enforcingToolUseResultPairing(
                RemoteProviderService.mergingDuplicateToolResults(outbound.messages),
                provider: String(describing: providerType)
            )
        }
        let data = try JSONEncoder.osaurusCanonical().encode(outbound)
        return String(decoding: data, as: UTF8.self)
    }

    // MARK: - DSV4 remote effort translation
    //
    // `DSV4ReasoningProfile` defaults `reasoningEffort` to `"instruct"`, but
    // DeepSeek's public chat API rejects that value: `reasoning_effort` must
    // be one of `high`/`max` (plus the deprecated `low`/`medium`/`xhigh`
    // aliases). Reasoning is toggled separately via `thinking.type`. These
    // tests pin the wire translation so the regression in the bug report
    // ("unknown variant `instruct`") cannot return silently.

    @Test func dsv4RemoteEffort_deepSeekHost_translatesInstructToThinkingDisabled() throws {
        // Trims/case-normalizes before matching so persisted values like
        // "  INSTRUCT  " still translate correctly.
        for raw in ["instruct", "  INSTRUCT  "] {
            let translated = RemoteProviderService.dsv4RemoteEffort(
                host: "api.deepseek.com",
                model: "deepseek-v4-pro",
                effort: raw
            )

            #expect(translated.effort == nil)
            #expect(translated.thinking == ThinkingConfig(type: "disabled"))
        }
    }

    @Test func dsv4RemoteEffort_deepSeekHost_forwardsAcceptedEffortsUntouched() throws {
        for effort in ["high", "max", "low", "medium", "xhigh"] {
            let translated = RemoteProviderService.dsv4RemoteEffort(
                host: "api.deepseek.com",
                model: "deepseek-v4-pro",
                effort: effort
            )

            #expect(translated.effort == effort)
            #expect(translated.thinking == nil)
        }
    }

    @Test func dsv4RemoteEffort_normalizesAcceptedEffortCasing() throws {
        let translated = RemoteProviderService.dsv4RemoteEffort(
            host: "api.deepseek.com",
            model: "deepseek-v4-pro",
            effort: "  HIGH  "
        )

        #expect(translated.effort == "high")
        #expect(translated.thinking == nil)
    }

    @Test func dsv4RemoteEffort_nonDeepSeekHost_stripsInstructWithoutThinkingField() throws {
        // OpenRouter and other OpenAI-compat hosts that may serve DSV4 IDs
        // will also reject `"instruct"`, but the DeepSeek-only `thinking`
        // field must NOT be injected — strict schemas 422 on unknown keys.
        let translated = RemoteProviderService.dsv4RemoteEffort(
            host: "openrouter.ai",
            model: "deepseek/deepseek-v4-pro",
            effort: "instruct"
        )

        #expect(translated.effort == nil)
        #expect(translated.thinking == nil)
    }

    @Test func dsv4RemoteEffort_stripsDirectRailAliasesForAllRemoteModels() throws {
        // Direct/off aliases are local runtime controls. Public remote schemas
        // reject them as `reasoning_effort` values, even when the model is not
        // a local DSV4 bundle. (`none` is a real OpenAI effort on GPT-5.1+,
        // so it is checked against a model that rejects it.)
        for (model, effort) in [
            ("gpt-5.5", "instruct"), ("o3", "none"), ("gpt-5.5", "no_think"),
            ("gpt-5.5", "off"), ("gpt-5.5", "disabled"), ("gpt-5.5", "false"),
        ] {
            let nonDSV4 = RemoteProviderService.dsv4RemoteEffort(
                host: "api.openai.com",
                model: model,
                effort: effort
            )
            #expect(nonDSV4.effort == nil)
            #expect(nonDSV4.thinking == nil)
        }

        // Nil effort: nothing to translate, nothing to inject.
        let nilEffort = RemoteProviderService.dsv4RemoteEffort(
            host: "api.deepseek.com",
            model: "deepseek-v4-pro",
            effort: nil
        )
        #expect(nilEffort.effort == nil)
        #expect(nilEffort.thinking == nil)
    }

    @Test func encode_thinkingDisabled_emitsThinkingObjectWithoutReasoningEffort() throws {
        let request = Self.makeRequest(
            model: "deepseek-v4-pro",
            maxTokens: 1024,
            reasoningEffort: nil,
            thinking: ThinkingConfig(type: "disabled")
        )

        let payload = try Self.encodeAsDictionary(request)
        let thinking = try #require(payload["thinking"] as? [String: Any])

        #expect(thinking["type"] as? String == "disabled")
        #expect(payload["reasoning_effort"] == nil)
    }

    @Test func encode_nilThinking_omitsKey() throws {
        let request = Self.makeRequest(
            model: "deepseek-v4-pro",
            maxTokens: 1024,
            reasoningEffort: "high",
            thinking: nil
        )

        let payload = try Self.encodeAsDictionary(request)

        #expect(payload["thinking"] == nil)
        #expect(payload["reasoning_effort"] as? String == "high")
    }

    // MARK: - DeepSeek thinking-mode tool_choice sanitization
    //
    // DeepSeek V4 enables thinking by default and rejects forced tool
    // choices with HTTP 400 "Thinking mode does not support this
    // tool_choice"; only `auto`/`none` are legal while thinking is active.
    // `buildChatRequest` must downgrade `.required`/`.function` to `.auto`
    // there, and leave them intact when thinking is explicitly disabled
    // (Instruct mode) or on non-DeepSeek hosts.

    private static func makeService(host: String, model: String) -> RemoteProviderService {
        RemoteProviderService(
            provider: RemoteProvider(
                name: "p",
                host: host,
                providerProtocol: .https,
                port: nil,
                basePath: "/v1",
                authType: .none,
                providerType: .openaiLegacy
            ),
            models: [model],
            resolvedHeaders: [:]
        )
    }

    private static let namedFileReadChoice = ToolChoiceOption.function(
        ToolChoiceOption.FunctionName(
            type: "function",
            function: ToolChoiceOption.Name(name: "get_weather")
        )
    )

    @Test func buildChatRequest_deepSeekThinking_downgradesForcedToolChoiceToAuto() async throws {
        let service = Self.makeService(host: "api.deepseek.com", model: "deepseek-v4-pro")
        for effort in ["high", "max"] {
            for forced in [ToolChoiceOption.required, Self.namedFileReadChoice] {
                let req = await service.buildChatRequest(
                    messages: [ChatMessage(role: "user", content: "read the file")],
                    parameters: GenerationParameters(
                        temperature: 0.7,
                        maxTokens: 256,
                        modelOptions: ["reasoningEffort": .string(effort)]
                    ),
                    model: "deepseek-v4-pro",
                    stream: true,
                    tools: [Self.weatherTool],
                    toolChoice: forced
                )
                #expect(req.tool_choice == .auto)
                #expect(req.reasoning_effort == effort)
                #expect(req.thinking == nil)
            }
        }

        // Wire body proof: tool_choice serializes as the string "auto".
        let req = await service.buildChatRequest(
            messages: [ChatMessage(role: "user", content: "read the file")],
            parameters: GenerationParameters(
                temperature: 0.7,
                maxTokens: 256,
                modelOptions: ["reasoningEffort": .string("high")]
            ),
            model: "deepseek-v4-pro",
            stream: true,
            tools: [Self.weatherTool],
            toolChoice: .required
        )
        let payload = try Self.encodeAsDictionary(req)
        #expect(payload["tool_choice"] as? String == "auto")
        #expect(payload["reasoning_effort"] as? String == "high")
    }

    @Test func buildChatRequest_deepSeekThinkingDefault_downgradesWithoutEffort() async {
        // No reasoningEffort at all: V4 still defaults to thinking mode, so
        // forced choices must be downgraded.
        let service = Self.makeService(host: "api.deepseek.com", model: "deepseek-v4-pro")
        let req = await service.buildChatRequest(
            messages: [ChatMessage(role: "user", content: "read the file")],
            parameters: GenerationParameters(temperature: 0.7, maxTokens: 256),
            model: "deepseek-v4-pro",
            stream: true,
            tools: [Self.weatherTool],
            toolChoice: .required
        )
        #expect(req.tool_choice == .auto)
    }

    @Test func buildChatRequest_deepSeekInstruct_preservesForcedToolChoice() async throws {
        let service = Self.makeService(host: "api.deepseek.com", model: "deepseek-v4-pro")
        let req = await service.buildChatRequest(
            messages: [ChatMessage(role: "user", content: "read the file")],
            parameters: GenerationParameters(
                temperature: 0.7,
                maxTokens: 256,
                modelOptions: ["reasoningEffort": .string("instruct")]
            ),
            model: "deepseek-v4-pro",
            stream: true,
            tools: [Self.weatherTool],
            toolChoice: .required
        )
        #expect(req.tool_choice == .required)
        #expect(req.thinking == ThinkingConfig(type: "disabled"))
        #expect(req.reasoning_effort == nil)

        let payload = try Self.encodeAsDictionary(req)
        #expect(payload["tool_choice"] as? String == "required")
        let thinking = try #require(payload["thinking"] as? [String: Any])
        #expect(thinking["type"] as? String == "disabled")
    }

    @Test func buildChatRequest_nonDeepSeekHost_keepsForcedToolChoice() async {
        let service = Self.makeService(host: "api.openai.com", model: "gpt-5.2")
        let req = await service.buildChatRequest(
            messages: [ChatMessage(role: "user", content: "read the file")],
            parameters: GenerationParameters(
                temperature: 0.7,
                maxTokens: 256,
                modelOptions: ["reasoningEffort": .string("high")]
            ),
            model: "gpt-5.2",
            stream: true,
            tools: [Self.weatherTool],
            toolChoice: .required
        )
        #expect(req.tool_choice == .required)
    }

    @Test func buildChatRequest_deepSeekModelOnAggregatorHost_downgradesForcedToolChoice() async {
        // OpenRouter-style hosts serve DeepSeek V4 ids; the upstream rejects
        // forced choices identically and thinking cannot be disabled there.
        let service = Self.makeService(host: "openrouter.ai", model: "deepseek/deepseek-v4-pro")
        let req = await service.buildChatRequest(
            messages: [ChatMessage(role: "user", content: "read the file")],
            parameters: GenerationParameters(temperature: 0.7, maxTokens: 256),
            model: "deepseek/deepseek-v4-pro",
            stream: true,
            tools: [Self.weatherTool],
            toolChoice: .required
        )
        #expect(req.tool_choice == .auto)
    }

    @Test func geminiRequest_stripsAdditionalPropertiesFromToolSchemas() throws {
        let request = Self.makeRequest(
            model: "gemini-2.5-pro",
            maxTokens: 1024,
            tools: [Self.strictNestedTool]
        )
        let payload = try Self.encodeAsDictionary(request.toGeminiRequest())
        let tools = try #require(payload["tools"] as? [[String: Any]])
        let functionDeclarations = try #require(tools.first?["functionDeclarations"] as? [[String: Any]])
        let parameters = try #require(functionDeclarations.first?["parameters"] as? [String: Any])

        #expect(parameters["additionalProperties"] == nil)
        let properties = try #require(parameters["properties"] as? [String: Any])
        let location = try #require(properties["location"] as? [String: Any])
        #expect(location["additionalProperties"] == nil)

        let locationProperties = try #require(location["properties"] as? [String: Any])
        let city = try #require(locationProperties["city"] as? [String: Any])
        #expect(city["type"] as? String == "string")

        let tags = try #require(properties["tags"] as? [String: Any])
        let items = try #require(tags["items"] as? [String: Any])
        #expect(items["additionalProperties"] == nil)

        let itemProperties = try #require(items["properties"] as? [String: Any])
        #expect(itemProperties["name"] != nil)
    }

    @Test func openAIRequest_preservesAdditionalPropertiesInToolSchemas() throws {
        let request = Self.makeRequest(
            model: "gpt-4.1",
            maxTokens: 1024,
            tools: [Self.strictNestedTool]
        )
        let payload = try Self.encodeAsDictionary(request)
        let tools = try #require(payload["tools"] as? [[String: Any]])
        let function = try #require(tools.first?["function"] as? [String: Any])
        let parameters = try #require(function["parameters"] as? [String: Any])

        #expect(parameters["additionalProperties"] as? Bool == false)
        let properties = try #require(parameters["properties"] as? [String: Any])
        let location = try #require(properties["location"] as? [String: Any])
        #expect(location["additionalProperties"] as? Bool == false)
    }

    // MARK: - Gemini schema sanitization regression tests
    //
    // Each case pins one of the MCP-driven incompatibilities Gemini's OpenAPI 3.0
    // validator rejects with HTTP 400 `INVALID_ARGUMENT`.

    @Test func geminiRequest_dropsRequiredEntriesNotDeclaredInProperties() throws {
        // Reproduces the exact 400 in the bug report:
        //   `function_declarations[i].parameters.required[j]: property is not defined`
        let tool = Self.makeTool(
            name: "broken_required",
            parameters: .object([
                "type": .string("object"),
                "properties": .object([
                    "foo": .object(["type": .string("string")])
                ]),
                "required": .array([.string("foo"), .string("bar")]),
            ])
        )
        let parameters = try Self.geminiParameters(for: tool)

        let required = try #require(parameters["required"] as? [String])
        #expect(required == ["foo"])
    }

    @Test func geminiRequest_omitsRequiredWhenAllEntriesUndefined() throws {
        let tool = Self.makeTool(
            name: "all_required_undefined",
            parameters: .object([
                "type": .string("object"),
                "properties": .object([
                    "foo": .object(["type": .string("string")])
                ]),
                "required": .array([.string("bar"), .string("baz")]),
            ])
        )
        let parameters = try Self.geminiParameters(for: tool)

        #expect(parameters["required"] == nil)
    }

    @Test func geminiRequest_stripsPropertiesAndRequiredOnNonObjectTypes() throws {
        // Notion-style MCP schemas attach `properties`/`required` to string
        // fields. Gemini rejects them: "only allowed for OBJECT type".
        let tool = Self.makeTool(
            name: "non_object_with_object_shape",
            parameters: .object([
                "type": .string("object"),
                "properties": .object([
                    "name": .object([
                        "type": .string("string"),
                        "properties": .object([
                            "nested": .object(["type": .string("string")])
                        ]),
                        "required": .array([.string("nested")]),
                    ])
                ]),
            ])
        )
        let parameters = try Self.geminiParameters(for: tool)

        let properties = try #require(parameters["properties"] as? [String: Any])
        let name = try #require(properties["name"] as? [String: Any])

        #expect(name["type"] as? String == "string")
        #expect(name["properties"] == nil)
        #expect(name["required"] == nil)
    }

    @Test func geminiRequest_infersObjectTypeWhenPropertiesPresentWithoutType() throws {
        // Schema fragment with `properties` but no `type` — implicit object
        // per JSON Schema, rejected by Gemini until inferred.
        let tool = Self.makeTool(
            name: "implicit_object",
            parameters: .object([
                "type": .string("object"),
                "properties": .object([
                    "data": .object([
                        "properties": .object([
                            "page_id": .object(["type": .string("string")])
                        ]),
                        "required": .array([.string("page_id"), .string("ghost")]),
                    ])
                ]),
            ])
        )
        let parameters = try Self.geminiParameters(for: tool)
        let properties = try #require(parameters["properties"] as? [String: Any])
        let data = try #require(properties["data"] as? [String: Any])

        #expect(data["type"] as? String == "object")
        let required = try #require(data["required"] as? [String])
        #expect(required == ["page_id"])
    }

    @Test func geminiRequest_stripsContentEncodingAndContentMediaType() throws {
        // chrome-devtools-mcp-style screenshot tool — Gemini rejects these.
        let tool = Self.makeTool(
            name: "take_screenshot",
            parameters: .object([
                "type": .string("object"),
                "properties": .object([
                    "image": .object([
                        "type": .string("string"),
                        "contentEncoding": .string("base64"),
                        "contentMediaType": .string("image/png"),
                    ])
                ]),
            ])
        )
        let parameters = try Self.geminiParameters(for: tool)
        let properties = try #require(parameters["properties"] as? [String: Any])
        let image = try #require(properties["image"] as? [String: Any])

        #expect(image["contentEncoding"] == nil)
        #expect(image["contentMediaType"] == nil)
        #expect(image["type"] as? String == "string")
    }

    @Test func geminiRequest_stripsRefAndDefsAndConst() throws {
        let tool = Self.makeTool(
            name: "ref_and_const",
            parameters: .object([
                "type": .string("object"),
                "$schema": .string("https://json-schema.org/draft/2020-12/schema"),
                "$id": .string("urn:example:schema"),
                "$defs": .object([
                    "Foo": .object(["type": .string("string")])
                ]),
                "definitions": .object([
                    "Bar": .object(["type": .string("number")])
                ]),
                "properties": .object([
                    "kind": .object([
                        "type": .string("string"),
                        "const": .string("widget"),
                    ]),
                    "ref_field": .object([
                        "$ref": .string("#/$defs/Foo")
                    ]),
                    "either": .object([
                        "oneOf": .array([
                            .object(["type": .string("string")]),
                            .object(["type": .string("number")]),
                        ])
                    ]),
                ]),
            ])
        )
        let parameters = try Self.geminiParameters(for: tool)

        #expect(parameters["$schema"] == nil)
        #expect(parameters["$id"] == nil)
        #expect(parameters["$defs"] == nil)
        #expect(parameters["definitions"] == nil)

        let properties = try #require(parameters["properties"] as? [String: Any])

        let kind = try #require(properties["kind"] as? [String: Any])
        #expect(kind["const"] == nil)
        #expect(kind["type"] as? String == "string")

        let refField = try #require(properties["ref_field"] as? [String: Any])
        #expect(refField["$ref"] == nil)

        let either = try #require(properties["either"] as? [String: Any])
        #expect(either["oneOf"] == nil)
    }

    @Test func geminiRequest_normalizesArrayNullableTypeUnion() throws {
        let tool = Self.makeTool(
            name: "nullable_union",
            parameters: .object([
                "type": .string("object"),
                "properties": .object([
                    "label": .object([
                        "type": .array([.string("string"), .string("null")])
                    ])
                ]),
            ])
        )
        let parameters = try Self.geminiParameters(for: tool)
        let properties = try #require(parameters["properties"] as? [String: Any])
        let label = try #require(properties["label"] as? [String: Any])

        #expect(label["type"] as? String == "string")
        #expect(label["nullable"] as? Bool == true)
    }

    @Test func geminiRequest_preservesAllowedKeywords() throws {
        let tool = Self.makeTool(
            name: "rich_schema",
            parameters: .object([
                "type": .string("object"),
                "description": .string("A rich schema"),
                "propertyOrdering": .array([.string("count"), .string("tags")]),
                "properties": .object([
                    "count": .object([
                        "type": .string("integer"),
                        "format": .string("int32"),
                        "minimum": .number(0),
                        "maximum": .number(100),
                        "nullable": .bool(true),
                    ]),
                    "tags": .object([
                        "type": .string("array"),
                        "minItems": .number(1),
                        "maxItems": .number(5),
                        "items": .object([
                            "type": .string("string"),
                            "enum": .array([.string("a"), .string("b")]),
                        ]),
                    ]),
                    "either": .object([
                        "anyOf": .array([
                            .object(["type": .string("string")]),
                            .object(["type": .string("number")]),
                        ])
                    ]),
                ]),
                "required": .array([.string("count")]),
            ])
        )
        let parameters = try Self.geminiParameters(for: tool)

        #expect(parameters["description"] as? String == "A rich schema")
        let ordering = try #require(parameters["propertyOrdering"] as? [String])
        #expect(ordering == ["count", "tags"])
        let required = try #require(parameters["required"] as? [String])
        #expect(required == ["count"])

        let properties = try #require(parameters["properties"] as? [String: Any])

        let count = try #require(properties["count"] as? [String: Any])
        #expect(count["type"] as? String == "integer")
        #expect(count["format"] as? String == "int32")
        #expect((count["minimum"] as? NSNumber)?.doubleValue == 0)
        #expect((count["maximum"] as? NSNumber)?.doubleValue == 100)
        #expect(count["nullable"] as? Bool == true)

        let tags = try #require(properties["tags"] as? [String: Any])
        #expect(tags["type"] as? String == "array")
        #expect((tags["minItems"] as? NSNumber)?.doubleValue == 1)
        #expect((tags["maxItems"] as? NSNumber)?.doubleValue == 5)
        let items = try #require(tags["items"] as? [String: Any])
        #expect(items["type"] as? String == "string")
        let enumValues = try #require(items["enum"] as? [String])
        #expect(enumValues == ["a", "b"])

        let either = try #require(properties["either"] as? [String: Any])
        let anyOf = try #require(either["anyOf"] as? [[String: Any]])
        #expect(anyOf.count == 2)
    }

    // MARK: - OpenAI top-level parameter schema sanitization

    /// OpenAI 400s on `oneOf`/`anyOf`/`allOf`/`enum`/`const`/`not` at the top
    /// level of a function's `parameters` (observed live with `share_artifact`,
    /// whose schema carries a top-level `anyOf` for path-OR-content). The
    /// sanitizer must strip exactly the top-level offenders and nothing nested.
    @Test func openAISanitizer_stripsTopLevelAnyOfOnly() throws {
        let sanitized = RemoteProviderService.strippingRestrictedTopLevelSchemaKeys(Self.topLevelAnyOfTool)
        guard case .object(let params)? = sanitized.function.parameters else {
            Issue.record("parameters lost")
            return
        }
        #expect(params["anyOf"] == nil)
        #expect(params["type"] == .string("object"))
        guard case .object(let properties)? = params["properties"],
            case .object(let mode)? = properties["mode"]
        else {
            Issue.record("properties lost")
            return
        }
        #expect(mode["anyOf"] != nil, "nested anyOf must survive")
    }

    @Test func routerWireBody_stripsTopLevelToolCombinatorsOnly() throws {
        let body = try Self.encodedWireBody(
            providerType: .osaurusRouter,
            host: "router.osaurus.ai",
            model: "claude-opus-4-8",
            assistantReasoning: "hidden trace",
            tools: [Self.topLevelAnyOfTool]
        )
        let payload = try Self.decodeAsDictionary(Data(body.utf8))
        let tools = try #require(payload["tools"] as? [[String: Any]])
        let function = try #require(tools.first?["function"] as? [String: Any])
        let params = try #require(function["parameters"] as? [String: Any])

        #expect(params["anyOf"] == nil, "router wire schema must drop top-level anyOf")
        #expect(params["type"] as? String == "object")
        let properties = try #require(params["properties"] as? [String: Any])
        let mode = try #require(properties["mode"] as? [String: Any])
        #expect(mode["anyOf"] != nil, "nested anyOf must survive for provider-side guidance")
    }

    @Test func nonStrictOpenAICompatWireBody_keepsTopLevelToolCombinators() throws {
        let body = try Self.encodedWireBody(
            providerType: .openaiLegacy,
            host: "api.x.ai",
            model: "grok-4",
            assistantReasoning: "hidden trace",
            tools: [Self.topLevelAnyOfTool]
        )
        let payload = try Self.decodeAsDictionary(Data(body.utf8))
        let tools = try #require(payload["tools"] as? [[String: Any]])
        let function = try #require(tools.first?["function"] as? [String: Any])
        let params = try #require(function["parameters"] as? [String: Any])

        #expect(params["anyOf"] != nil)
    }

    @Test func openAISanitizer_passThroughWhenClean() throws {
        let sanitized = RemoteProviderService.strippingRestrictedTopLevelSchemaKeys(Self.weatherTool)
        #expect(sanitized.function.parameters == Self.weatherTool.function.parameters)
    }

    @Test func openAISanitizer_gateMatchesOnlyEnforcingProviders() {
        #expect(
            RemoteProviderService.enforcesTopLevelParameterSchemaRestrictions(
                providerType: .openaiLegacy,
                host: "api.openai.com"
            )
        )
        #expect(
            RemoteProviderService.enforcesTopLevelParameterSchemaRestrictions(
                providerType: .azureOpenAI,
                host: "myorg.example.azure.com"
            )
        )
        #expect(
            RemoteProviderService.enforcesTopLevelParameterSchemaRestrictions(
                providerType: .osaurusRouter,
                host: "router.osaurus.ai"
            )
        )
        #expect(
            !RemoteProviderService.enforcesTopLevelParameterSchemaRestrictions(
                providerType: .openaiLegacy,
                host: "api.x.ai"
            )
        )
        // Anthropic 400s on top-level oneOf/allOf/anyOf in input_schema
        // (observed live: "input_schema does not support oneOf, allOf, or
        // anyOf at the top level").
        #expect(
            RemoteProviderService.enforcesTopLevelParameterSchemaRestrictions(
                providerType: .anthropic,
                host: "api.anthropic.com"
            )
        )
    }

    // MARK: - Fixtures

    private static func makeRequest(
        model: String,
        maxTokens: Int?,
        reasoningEffort: String? = nil,
        tools: [Tool]? = nil,
        thinking: ThinkingConfig? = nil,
        messages: [ChatMessage] = [ChatMessage(role: "user", content: "hi")],
        stream: Bool = false
    ) -> RemoteChatRequest {
        RemoteChatRequest(
            model: model,
            messages: messages,
            temperature: 0.7,
            max_completion_tokens: maxTokens,
            stream: stream,
            top_p: nil,
            frequency_penalty: nil,
            presence_penalty: nil,
            stop: nil,
            tools: tools,
            tool_choice: nil,
            reasoning_effort: reasoningEffort,
            reasoning: nil,
            thinking: thinking,
            modelOptions: [:],
            veniceParameters: nil
        )
    }

    /// Single-tool fixture for the Gemini sanitizer regression tests.
    private static func makeTool(name: String, parameters: JSONValue) -> Tool {
        Tool(
            type: "function",
            function: ToolFunction(
                name: name,
                description: "Test tool",
                parameters: parameters
            )
        )
    }

    /// Encode through `toGeminiRequest()` and return the wire-format `parameters`
    /// dict for the first function declaration.
    private static func geminiParameters(for tool: Tool) throws -> [String: Any] {
        let request = makeRequest(model: "gemini-2.5-pro", maxTokens: 1024, tools: [tool])
        let payload = try encodeAsDictionary(request.toGeminiRequest())
        let tools = try #require(payload["tools"] as? [[String: Any]])
        let functionDeclarations = try #require(tools.first?["functionDeclarations"] as? [[String: Any]])
        return try #require(functionDeclarations.first?["parameters"] as? [String: Any])
    }

    private static let weatherTool = Tool(
        type: "function",
        function: ToolFunction(
            name: "get_weather",
            description: "Get weather",
            parameters: .object([
                "type": .string("object"),
                "properties": .object([
                    "location": .object(["type": .string("string")])
                ]),
            ])
        )
    )

    private static let topLevelAnyOfTool = makeTool(
        name: "share_artifact",
        parameters: .object([
            "type": .string("object"),
            "properties": .object([
                "path": .object(["type": .string("string")]),
                "mode": .object([
                    "anyOf": .array([
                        .object(["type": .string("string")]),
                        .object(["type": .string("number")]),
                    ])
                ]),
            ]),
            "anyOf": .array([
                .object(["required": .array([.string("path")])])
            ]),
        ])
    )

    private static let strictNestedTool = Tool(
        type: "function",
        function: ToolFunction(
            name: "plan_site",
            description: "Plan a site",
            parameters: .object([
                "type": .string("object"),
                "additionalProperties": .bool(false),
                "required": .array([.string("location")]),
                "properties": .object([
                    "location": .object([
                        "type": .string("object"),
                        "additionalProperties": .bool(false),
                        "properties": .object([
                            "city": .object([
                                "type": .string("string"),
                                "description": .string("City name"),
                            ])
                        ]),
                    ]),
                    "tags": .object([
                        "type": .string("array"),
                        "items": .object([
                            "type": .string("object"),
                            "additionalProperties": .bool(false),
                            "properties": .object([
                                "name": .object([
                                    "type": .string("string")
                                ])
                            ]),
                        ]),
                    ]),
                ]),
            ])
        )
    )

    private static func encodeAsDictionary(_ request: RemoteChatRequest) throws -> [String: Any] {
        let data = try JSONEncoder().encode(request)
        guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw DecodeAsDictionaryError.notAnObject
        }
        return obj
    }

    private static func encodeAsDictionary(_ request: AnthropicMessagesRequest) throws -> [String: Any] {
        let data = try JSONEncoder().encode(request)
        guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw DecodeAsDictionaryError.notAnObject
        }
        return obj
    }

    private static func encodeAsDictionary(_ request: GeminiGenerateContentRequest) throws -> [String: Any] {
        let data = try JSONEncoder().encode(request)
        guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw DecodeAsDictionaryError.notAnObject
        }
        return obj
    }

    private static func encodeAsDictionary(_ request: OpenResponsesRequest) throws -> [String: Any] {
        let data = try JSONEncoder().encode(request)
        guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw DecodeAsDictionaryError.notAnObject
        }
        return obj
    }

    private static func encodeAsArray(_ messages: [ChatMessage]) throws -> [[String: Any]] {
        let data = try JSONEncoder().encode(messages)
        guard let obj = try JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            throw DecodeAsDictionaryError.notAnObject
        }
        return obj
    }

    /// Flatten every `tool_result` block across an Anthropic request, in order,
    /// for single-result-per-id assertions.
    private static func toolResultBlocks(
        in request: AnthropicMessagesRequest
    ) -> [AnthropicToolResultBlock] {
        request.messages.flatMap { message -> [AnthropicToolResultBlock] in
            guard case .blocks(let blocks) = message.content else { return [] }
            return blocks.compactMap { block in
                if case .toolResult(let result) = block { return result }
                return nil
            }
        }
    }

    /// Flatten every `tool_use` block across an Anthropic request, in order.
    private static func toolUseBlocks(
        in request: AnthropicMessagesRequest
    ) -> [AnthropicToolUseBlock] {
        request.messages.flatMap { message -> [AnthropicToolUseBlock] in
            guard case .blocks(let blocks) = message.content else { return [] }
            return blocks.compactMap { block in
                if case .toolUse(let use) = block { return use }
                return nil
            }
        }
    }

    /// Assert the Anthropic invariant the 400 enforces: every `tool_use` id is
    /// answered by a `tool_result` in the IMMEDIATELY following message, and
    /// every `tool_result` is produced by the immediately preceding message's
    /// `tool_use` (no orphan result).
    private static func assertAnthropicToolPairing(_ request: AnthropicMessagesRequest) {
        func useIds(_ message: AnthropicMessage?) -> Set<String> {
            guard let message, case .blocks(let blocks) = message.content else { return [] }
            return Set(
                blocks.compactMap { block in
                    if case .toolUse(let use) = block { return use.id }
                    return nil
                }
            )
        }
        func resultIds(_ message: AnthropicMessage?) -> Set<String> {
            guard let message, case .blocks(let blocks) = message.content else { return [] }
            return Set(
                blocks.compactMap { block in
                    if case .toolResult(let result) = block { return result.tool_use_id }
                    return nil
                }
            )
        }

        let messages = request.messages
        for (index, message) in messages.enumerated() {
            let uses = useIds(message)
            if !uses.isEmpty {
                let next = index + 1 < messages.count ? messages[index + 1] : nil
                #expect(uses.isSubset(of: resultIds(next)))
            }
            let results = resultIds(message)
            if !results.isEmpty {
                let prev = index > 0 ? messages[index - 1] : nil
                #expect(results.isSubset(of: useIds(prev)))
            }
        }
    }

    /// Forward-scan the OpenAI-style `ChatMessage` array (router output) for
    /// the same invariant: an assistant turn's requested ids are all answered
    /// by the contiguous following `tool` run, and no `tool` result appears
    /// without a requesting assistant turn.
    private static func assertChatMessageToolPairing(_ messages: [ChatMessage]) {
        var pendingCallIds = Set<String>()
        for message in messages {
            switch message.role.lowercased() {
            case "assistant":
                #expect(pendingCallIds.isEmpty)
                pendingCallIds = Set(message.tool_calls?.map(\.id) ?? [])
            case "tool":
                let id = message.tool_call_id ?? ""
                #expect(pendingCallIds.contains(id))
                pendingCallIds.remove(id)
            default:
                #expect(pendingCallIds.isEmpty)
            }
        }
        #expect(pendingCallIds.isEmpty)
    }

    /// A long, VALID tool-loop history (protected first task, `units`
    /// assistant(tool_call)+tool pairs, recent tail) that overflows a tiny
    /// budget — the shape that produced the reported `messages.78` 400.
    private static func makeToolLoopHistory(units: Int) -> [ChatMessage] {
        var msgs: [ChatMessage] = [ChatMessage(role: "user", content: "Original task: ship the feature.")]
        for i in 0 ..< units {
            let callId = "call_\(i)"
            msgs.append(
                ChatMessage(
                    role: "assistant",
                    content: nil,
                    tool_calls: [
                        ToolCall(
                            id: callId,
                            type: "function",
                            function: ToolCallFunction(name: "read_file", arguments: #"{"path":"f"}"#)
                        )
                    ],
                    tool_call_id: nil
                )
            )
            msgs.append(
                ChatMessage(
                    role: "tool",
                    content: String(repeating: "data ", count: 80),
                    tool_calls: nil,
                    tool_call_id: callId
                )
            )
        }
        msgs.append(ChatMessage(role: "user", content: "What's the status now?"))
        return msgs
    }

    /// Trim through the real `ContextBudgetManager` at a budget far below the
    /// history size, forcing the atomic-unit drop path.
    private static func tinyTrimmed(_ messages: [ChatMessage]) -> [ChatMessage] {
        ContextBudgetManager(contextLength: 600).trimMessages(messages, recentPairsToKeep: 2)
    }

    private static func functionCallIds(in request: OpenResponsesRequest) -> Set<String> {
        guard case .items(let items) = request.input else { return [] }
        return Set(
            items.compactMap { item in
                if case .functionCall(let call) = item { return call.call_id }
                return nil
            }
        )
    }

    private static func functionCallOutputIds(in request: OpenResponsesRequest) -> Set<String> {
        guard case .items(let items) = request.input else { return [] }
        return Set(
            items.compactMap { item in
                if case .functionCallOutput(let output) = item { return output.call_id }
                return nil
            }
        )
    }

    /// The part-level `thoughtSignature` carried by the named `functionCall`,
    /// or nil if that call isn't present.
    private static func functionCallSignature(
        in request: GeminiGenerateContentRequest,
        name: String
    ) -> String? {
        for content in request.contents {
            for part in content.parts {
                if case .functionCall(let call) = part.content, call.name == name {
                    return part.thoughtSignature
                }
            }
        }
        return nil
    }

    /// Responses pairs by `call_id`: every `function_call_output` must follow a
    /// `function_call`, and the call/output id sets must match (no orphans).
    private static func assertOpenResponsesToolPairing(_ request: OpenResponsesRequest) {
        guard case .items(let items) = request.input else { return }
        var seenCalls = Set<String>()
        var callIds = Set<String>()
        var outputIds = Set<String>()
        for item in items {
            switch item {
            case .functionCall(let call):
                callIds.insert(call.call_id)
                seenCalls.insert(call.call_id)
            case .functionCallOutput(let output):
                outputIds.insert(output.call_id)
                #expect(
                    seenCalls.contains(output.call_id),
                    "function_call_output \(output.call_id) has no preceding function_call"
                )
            default:
                break
            }
        }
        #expect(callIds == outputIds)
    }

    /// Forward-scan decoded wire `messages` (OpenAI-compat) for the same
    /// invariant `assertChatMessageToolPairing` checks, on raw JSON dicts.
    private static func assertWireMessagesToolPairing(_ messages: [[String: Any]]) {
        var pending = Set<String>()
        for message in messages {
            switch (message["role"] as? String)?.lowercased() ?? "" {
            case "assistant":
                #expect(pending.isEmpty)
                let calls = message["tool_calls"] as? [[String: Any]] ?? []
                pending = Set(calls.compactMap { $0["id"] as? String })
            case "tool":
                let id = message["tool_call_id"] as? String ?? ""
                #expect(pending.contains(id))
                pending.remove(id)
            default:
                #expect(pending.isEmpty)
            }
        }
        #expect(pending.isEmpty)
    }

    /// Gemini pairs `functionCall` (model) with the immediately-following
    /// `functionResponse` (user) batch. Assert that adjacency both ways, that
    /// the totals balance, and that no text part is empty/whitespace-only.
    private static func assertGeminiToolPairing(_ request: GeminiGenerateContentRequest) {
        func callCount(_ content: GeminiContent?) -> Int {
            (content?.parts ?? []).reduce(0) { count, part in
                if case .functionCall = part.content { return count + 1 }
                return count
            }
        }
        func responseCount(_ content: GeminiContent?) -> Int {
            (content?.parts ?? []).reduce(0) { count, part in
                if case .functionResponse = part.content { return count + 1 }
                return count
            }
        }

        let contents = request.contents
        var totalCalls = 0
        var totalResponses = 0
        for (index, content) in contents.enumerated() {
            for part in content.parts {
                if case .text(let text) = part.content {
                    #expect(!text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            let calls = callCount(content)
            totalCalls += calls
            if calls > 0 {
                let next = index + 1 < contents.count ? contents[index + 1] : nil
                #expect(responseCount(next) >= calls)
            }
            let responses = responseCount(content)
            totalResponses += responses
            if responses > 0 {
                let prev = index > 0 ? contents[index - 1] : nil
                #expect(callCount(prev) >= responses)
            }
        }
        #expect(totalCalls == totalResponses)
    }

    /// No Anthropic text block or `tool_result` may be empty or whitespace-only
    /// ("text content blocks must contain non-whitespace text").
    private static func assertNoEmptyAnthropicContent(_ request: AnthropicMessagesRequest) {
        func assertNonWhitespace(_ text: String) {
            #expect(!text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        for message in request.messages {
            switch message.content {
            case .text(let text):
                assertNonWhitespace(text)
            case .blocks(let blocks):
                for block in blocks {
                    switch block {
                    case .text(let textBlock):
                        assertNonWhitespace(textBlock.text)
                    case .toolResult(let result):
                        assertNonWhitespace(result.content?.plainText ?? "")
                    case .toolUse, .image, .thinking, .redactedThinking:
                        // Opaque/signed reasoning is not a text/tool-result
                        // payload. Its dedicated continuity tests own it.
                        break
                    }
                }
            }
        }
    }

    private static func decodeAsDictionary(_ data: Data) throws -> [String: Any] {
        guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw DecodeAsDictionaryError.notAnObject
        }
        return obj
    }

    private enum DecodeAsDictionaryError: Error { case notAnObject }
}
