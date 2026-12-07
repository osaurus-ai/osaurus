//
//  Issue3657AndAPISurfaceTests.swift
//  osaurusTests
//
//  Regression suite for GitHub issue #3657 (remote Ollama & custom `/v1`
//  thinking toggle validation + bidirectional wire controls), separate-channel
//  `delta.reasoning` / `delta.thinking` streaming, inbound/outbound API
//  parameter enforcement across Chat Completions / Responses / Anthropic /
//  Ollama, and runtime prefill-tuning & calculator hardening.
//

import Foundation
import Testing
import os

@testable import OsaurusCore

@Suite("Issue #3657, API Parameter Enforcement & Hardening", .serialized)
struct Issue3657AndAPISurfaceTests {
    private static let onePixelPNG =
        "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jhAAAAABJRU5ErkJggg=="

    // MARK: - Issue #3657: Ollama & Open-World Remote Thinking Validation + Wire

    @Test func qwenThinkingProfileMatchesQwen3Qwen4AndQwqExcludingCoder() {
        for id in [
            "ollama/qwen3.5:4b",
            "ollama/qwen4:35b-a3b-nvfp4",
            "ollama/qwq:32b",
            "Qwen4-35B-A3B-Instruct",
        ] {
            #expect(QwenThinkingProfile.matches(modelId: id), "expected QwenThinkingProfile for \(id)")
            let options = ModelProfileRegistry.options(for: id)
            #expect(options.contains { $0.id == "disableThinking" })
        }
        #expect(!QwenThinkingProfile.matches(modelId: "ollama/qwen3-coder:30b"))
        #expect(!QwenThinkingProfile.matches(modelId: "qwen4-coder-32b"))
    }

    @Test func remoteOllamaModelsValidateBothThinkingOffAndThinkingOn() throws {
        for modelId in ["ollama/qwen3.5:4b", "ollama/qwen4:35b-a3b-nvfp4"] {
            let choices = AgentGenerationReasoningChoices.resolved(
                modelID: modelId,
                localCapability: .none,
                efforts: ModelProfileRegistry.reasoningCapabilities(for: modelId),
                options: ModelProfileRegistry.options(for: modelId),
                isLocal: false,
                ollamaCapabilities: nil,
                isOpenWorldRemote: true
            )
            #expect(choices.supportsThinking)
            #expect(choices.showsThinkingControl)
            try choices.validate(settings: AgentGenerationSettings(enableThinking: false))
            try choices.validate(settings: AgentGenerationSettings(enableThinking: true))
            try choices.validate(settings: AgentGenerationSettings(enableThinking: nil))
        }
    }

    @Test func ollamaShowCapabilitiesEnforceThinkingSupportAuthoritatively() throws {
        // Non-thinking Ollama model (`capabilities: ["completion", "tools"]`) rejects Thinking toggle.
        let nonThinking = AgentGenerationReasoningChoices.resolved(
            modelID: "ollama/llama3.2:3b",
            localCapability: .none,
            efforts: ModelProfileRegistry.reasoningCapabilities(for: "ollama/llama3.2:3b"),
            options: ModelProfileRegistry.options(for: "ollama/llama3.2:3b"),
            isLocal: false,
            ollamaCapabilities: ["completion", "tools"],
            isOpenWorldRemote: true
        )
        #expect(!nonThinking.supportsThinking)
        #expect(throws: ChatTurnOverrides.ValidationError.self) {
            try nonThinking.validate(settings: AgentGenerationSettings(enableThinking: false))
        }
        #expect(throws: ChatTurnOverrides.ValidationError.self) {
            try nonThinking.validate(settings: AgentGenerationSettings(enableThinking: true))
        }

        // Uncatalogued custom Ollama model whose `/api/show` advertises `"thinking"` accepts toggle + effort.
        let discoveredThinking = AgentGenerationReasoningChoices.resolved(
            modelID: "ollama/custom-finetune-reasoner:8b",
            localCapability: .none,
            efforts: nil,
            options: [],
            isLocal: false,
            ollamaCapabilities: ["completion", "tools", "thinking"],
            isOpenWorldRemote: true
        )
        #expect(discoveredThinking.supportsThinking)
        try discoveredThinking.validate(settings: AgentGenerationSettings(enableThinking: false))
        try discoveredThinking.validate(settings: AgentGenerationSettings(enableThinking: true))
        try discoveredThinking.validate(settings: AgentGenerationSettings(reasoningEffort: "high"))

        // Effort-only remote model (advertises discrete effort levels without `disableThinking`)
        // keeps its effort ladder and rejects boolean off toggle.
        let effortOnlyLevels = ModelReasoningCapabilities(
            levels: [.init(id: "low"), .init(id: "medium"), .init(id: "high")],
            defaultLevelId: "medium"
        )
        let gptOss = AgentGenerationReasoningChoices.resolved(
            modelID: "ollama/gpt-oss:20b",
            localCapability: .none,
            efforts: effortOnlyLevels,
            options: [],
            isLocal: false,
            ollamaCapabilities: ["completion", "tools", "thinking"],
            isOpenWorldRemote: true
        )
        #expect(!gptOss.supportsThinking)
        try gptOss.validate(settings: AgentGenerationSettings(reasoningEffort: "medium"))
        #expect(throws: ChatTurnOverrides.ValidationError.self) {
            try gptOss.validate(settings: AgentGenerationSettings(enableThinking: false))
        }

        // Local MLX model without a toggleable template continues to reject Thinking toggle strictly.
        let localNoToggle = AgentGenerationReasoningChoices.resolved(
            modelID: "local-non-thinking-bundle",
            localCapability: .none,
            efforts: nil,
            options: [],
            isLocal: true
        )
        #expect(!localNoToggle.supportsThinking)
        #expect(throws: ChatTurnOverrides.ValidationError.self) {
            try localNoToggle.validate(settings: AgentGenerationSettings(enableThinking: false))
        }
    }

    @Test func customHostWithInlinePort11434ResolvesAsOllamaAndEmitsBidirectionalWire() async throws {
        // Exact custom-provider shape from #3657: host = "127.0.0.1:11434", port = nil, basePath = "/v1".
        let provider = RemoteProvider(
            name: "Ollama (Local)",
            host: "127.0.0.1:11434",
            providerProtocol: .http,
            port: nil,
            basePath: "/v1",
            authType: .none,
            providerType: .openaiLegacy
        )
        #expect(RemoteReasoningPolicy.isOllamaProvider(provider))
        #expect(OllamaModelCatalog.ollamaRootURL(for: provider)?.absoluteString == "http://127.0.0.1:11434")

        let service = RemoteProviderService(
            provider: provider,
            models: ["qwen3.5:4b", "qwen4:35b-a3b-nvfp4"],
            resolvedHeaders: [:]
        )

        // 1. enable_thinking: false -> disableThinking: true -> reasoning_effort: "none"
        let offReq = await service.buildChatRequest(
            messages: [ChatMessage(role: "user", content: "ping")],
            parameters: GenerationParameters(
                temperature: nil, maxTokens: 128, modelOptions: ["disableThinking": .bool(true)]),
            model: "qwen3.5:4b",
            stream: true,
            tools: nil,
            toolChoice: nil
        )
        let offPayload = try #require(
            JSONSerialization.jsonObject(with: JSONEncoder().encode(offReq)) as? [String: Any])
        #expect(offPayload["reasoning_effort"] as? String == "none")
        #expect(offPayload["chat_template_kwargs"] == nil)

        // 2. enable_thinking: true -> disableThinking: false -> reasoning_effort: "high"
        let onReq = await service.buildChatRequest(
            messages: [ChatMessage(role: "user", content: "ping")],
            parameters: GenerationParameters(
                temperature: nil, maxTokens: 128, modelOptions: ["disableThinking": .bool(false)]),
            model: "qwen4:35b-a3b-nvfp4",
            stream: true,
            tools: nil,
            toolChoice: nil
        )
        let onPayload = try #require(
            JSONSerialization.jsonObject(with: JSONEncoder().encode(onReq)) as? [String: Any])
        #expect(onPayload["reasoning_effort"] as? String == "high")
        #expect(onPayload["chat_template_kwargs"] == nil)

        // 3. Inherit (nil / empty options) -> zero synthetic reasoning or sampler defaults.
        let inheritReq = await service.buildChatRequest(
            messages: [ChatMessage(role: "user", content: "ping")],
            parameters: GenerationParameters(temperature: nil, maxTokens: 128, modelOptions: [:]),
            model: "qwen4:35b-a3b-nvfp4",
            stream: true,
            tools: nil,
            toolChoice: nil
        )
        let inheritPayload = try #require(
            JSONSerialization.jsonObject(with: JSONEncoder().encode(inheritReq)) as? [String: Any])
        #expect(inheritPayload["reasoning_effort"] == nil)
        #expect(inheritPayload["reasoning"] == nil)
        #expect(inheritPayload["thinking"] == nil)
        #expect(inheritPayload["chat_template_kwargs"] == nil)
        #expect(inheritPayload["temperature"] == nil)
        #expect(inheritPayload["top_p"] == nil)
        #expect(inheritPayload["top_k"] == nil)
        #expect(inheritPayload["repetition_penalty"] == nil)
    }

    @Test func ollamaModelCatalogProbesApiShowAndResolvesPickerAndSpawnIdentities() async throws {
        let provider = RemoteProvider(
            name: "Ollama (Local)",
            host: "ollama-catalog.test:11434",
            providerProtocol: .http,
            port: nil,
            basePath: "/v1",
            authType: .none,
            providerType: .openaiLegacy
        )
        defer { OllamaModelCatalog.remove(providerId: provider.id) }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [OllamaShowMockURLProtocol.self]
        let session = URLSession(configuration: config)

        await OllamaModelCatalog.fetchAndStoreCapabilities(
            for: provider,
            models: ["qwen4:35b-a3b-nvfp4", "llama3.2:3b"],
            session: session
        )

        let pickerId = "\(RemoteProviderManager.pickerPrefix(for: provider.name))/qwen4:35b-a3b-nvfp4"
        let spawnId = try #require(
            SpawnRemoteModelIdentity.make(providerId: provider.id, modelId: "qwen4:35b-a3b-nvfp4"))
        let llamaSpawnId = try #require(
            SpawnRemoteModelIdentity.make(providerId: provider.id, modelId: "llama3.2:3b"))

        #expect(
            OllamaModelCatalog.capabilities(forPrefixedModelId: pickerId, providers: [provider])
                == ["completion", "tools", "thinking"]
        )
        #expect(
            OllamaModelCatalog.capabilities(forPrefixedModelId: spawnId, providers: [provider])
                == ["completion", "tools", "thinking"]
        )
        #expect(
            OllamaModelCatalog.capabilities(forPrefixedModelId: llamaSpawnId, providers: [provider])
                == ["completion", "tools"]
        )
        #expect(RemoteReasoningPolicy.isOpenWorldRemoteModel(modelID: pickerId, providers: [provider]))
        #expect(RemoteReasoningPolicy.isOpenWorldRemoteModel(modelID: spawnId, providers: [provider]))
    }

    // MARK: - Streaming Reasoning (`delta.reasoning` / `delta.thinking` & Co-located `tool_calls`)

    @Test func deltaContentAndChatMessageDecodeAltReasoningFieldsSafely() throws {
        let ollamaChunk = Data(
            #"{"id":"c1","object":"chat.completion.chunk","created":1,"model":"qwen4","choices":[{"index":0,"delta":{"role":"assistant","content":"","reasoning":"step by step"},"finish_reason":null}]}"#
                .utf8)
        let parsedChunk = try JSONDecoder().decode(ChatCompletionChunk.self, from: ollamaChunk)
        #expect(parsedChunk.choices.first?.delta?.reasoning_content == "step by step")

        let thinkingChunk = Data(
            #"{"id":"c2","object":"chat.completion.chunk","created":1,"model":"qwen4","choices":[{"index":0,"delta":{"thinking":"alt thinking"},"finish_reason":null}]}"#
                .utf8)
        let parsedThinking = try JSONDecoder().decode(ChatCompletionChunk.self, from: thinkingChunk)
        #expect(parsedThinking.choices.first?.delta?.reasoning_content == "alt thinking")

        // Non-string `reasoning` object in an unrecognized extension never throws typeMismatch.
        let objectReasoningChunk = Data(
            #"{"id":"c3","object":"chat.completion.chunk","created":1,"model":"x","choices":[{"index":0,"delta":{"content":"hi","reasoning":{"summary":"auto"}},"finish_reason":null}]}"#
                .utf8)
        let parsedObj = try JSONDecoder().decode(ChatCompletionChunk.self, from: objectReasoningChunk)
        #expect(parsedObj.choices.first?.delta?.content == "hi")
        #expect(parsedObj.choices.first?.delta?.reasoning_content == nil)

        // One-shot `ChatMessage` decodes `"reasoning"` without polluting re-encoded OpenAI wire keys.
        let msgData = Data(#"{"role":"assistant","content":"42","reasoning":"6 * 7 = 42"}"#.utf8)
        let msg = try JSONDecoder().decode(ChatMessage.self, from: msgData)
        #expect(msg.reasoning_content == "6 * 7 = 42")
        let encodedMsg = try #require(
            JSONSerialization.jsonObject(with: JSONEncoder().encode(msg)) as? [String: Any])
        #expect(encodedMsg["reasoning_content"] as? String == "6 * 7 = 42")
        #expect(encodedMsg["reasoning"] == nil)
        #expect(encodedMsg["thinking"] == nil)
    }

    @Test func streamParserPreservesReasoningInSameChunkAsToolCalls() throws {
        var state = RemoteProviderService.StreamingState(stopSequences: [], trackContent: false)
        var yielded: [String] = []
        let combinedChunk = Data(
            #"{"id":"c1","object":"chat.completion.chunk","created":1,"model":"qwen4","choices":[{"index":0,"delta":{"reasoning":"Need weather tool.","tool_calls":[{"index":0,"id":"call_1","type":"function","function":{"name":"get_weather","arguments":"{\"city\":\"SF\"}"}}]},"finish_reason":"tool_calls"}]}"#
                .utf8)
        _ = try OpenAICompatibleStreamParser.handleEvent(
            jsonData: combinedChunk,
            options: .strict,
            state: &state,
            yield: { yielded.append($0) }
        )
        let reasoningDeltas = yielded.compactMap { StreamingReasoningHint.decode($0) }
        #expect(reasoningDeltas == ["Need weather tool."])
        #expect(state.accumulatedToolCalls[0]?.name == "get_weather")
    }

    // MARK: - Outbound Sampler Gating, GPT-5.1+ `effort: "none"`, o-series `stop`, Anthropic & Responses

    @Test func strictCloudHostsStripNonStandardSamplersWhileSelfHostedPreservesThem() async throws {
        let params = GenerationParameters(
            temperature: 0.6,
            maxTokens: 256,
            topPOverride: 0.9,
            topKOverride: 40,
            minPOverride: 0.05,
            repetitionPenalty: 1.1,
            seed: 77,
            templateKwargs: ["custom_flag": .bool(true)]
        )

        // Official OpenAI Chat Completions: strips top_k, min_p, repetition_penalty, chat_template_kwargs; keeps seed.
        let openAIChatService = RemoteProviderService(
            provider: RemoteProvider(
                name: "OpenAI", host: "api.openai.com", providerProtocol: .https, port: nil,
                basePath: "/v1", authType: .none, providerType: .openaiLegacy),
            models: ["gpt-4.1"], resolvedHeaders: [:])
        let openAIChatReq = await openAIChatService.buildChatRequest(
            messages: [ChatMessage(role: "user", content: "hi")], parameters: params,
            model: "gpt-4.1", stream: false, tools: nil, toolChoice: nil)
        let openAIChatBody = try #require(
            JSONSerialization.jsonObject(with: JSONEncoder().encode(openAIChatReq)) as? [String: Any])
        #expect(openAIChatBody["top_k"] == nil)
        #expect(openAIChatBody["min_p"] == nil)
        #expect(openAIChatBody["repetition_penalty"] == nil)
        #expect(openAIChatBody["chat_template_kwargs"] == nil)
        #expect(openAIChatBody["seed"] as? Int == 77)
        await openAIChatService.invalidateSession()

        // Official OpenAI Responses API: also strips `seed` on `/v1/responses` wire.
        let openAIRespService = RemoteProviderService(
            provider: RemoteProvider(
                name: "OpenAIResp", host: "api.openai.com", providerProtocol: .https, port: nil,
                basePath: "/v1", authType: .none, providerType: .openResponses),
            models: ["gpt-4.1"], resolvedHeaders: [:])
        let openAIRespChat = await openAIRespService.buildChatRequest(
            messages: [ChatMessage(role: "user", content: "hi")], parameters: params,
            model: "gpt-4.1", stream: false, tools: nil, toolChoice: nil)
        let openAIURLReq = try await openAIRespService.buildURLRequest(for: openAIRespChat)
        let openAIRespBodyData = try #require(openAIURLReq.httpBody)
        let openAIRespBody = try #require(
            JSONSerialization.jsonObject(with: openAIRespBodyData) as? [String: Any])
        #expect(openAIRespBody["seed"] == nil)
        #expect(openAIRespBody["top_k"] == nil)
        #expect(openAIRespBody["min_p"] == nil)
        #expect(openAIRespBody["repetition_penalty"] == nil)
        #expect(openAIRespBody["chat_template_kwargs"] == nil)
        await openAIRespService.invalidateSession()

        // Self-hosted OpenAI-compatible server: keeps every explicit extension.
        let localService = RemoteProviderService(
            provider: RemoteProvider(
                name: "LocalVLLM", host: "localhost", providerProtocol: .http, port: 8000,
                basePath: "/v1", authType: .none, providerType: .openaiLegacy),
            models: ["qwen4"], resolvedHeaders: [:])
        let localChatReq = await localService.buildChatRequest(
            messages: [ChatMessage(role: "user", content: "hi")], parameters: params,
            model: "qwen4", stream: false, tools: nil, toolChoice: nil)
        let localBody = try #require(
            JSONSerialization.jsonObject(with: JSONEncoder().encode(localChatReq)) as? [String: Any])
        #expect(localBody["top_k"] as? Int == 40)
        #expect(localBody["min_p"] != nil)
        #expect(localBody["repetition_penalty"] != nil)
        #expect(localBody["seed"] as? Int == 77)
        #expect((localBody["chat_template_kwargs"] as? [String: Bool]) == ["custom_flag": true])
        await localService.invalidateSession()
    }

    @Test func gpt52EffortNoneRestoresSamplersAndOSeriesOmitsStop() async throws {
        let service = RemoteProviderService(
            provider: RemoteProvider(
                name: "OpenAI", host: "api.openai.com", providerProtocol: .https, port: nil,
                basePath: "/v1", authType: .none, providerType: .openaiLegacy),
            models: ["gpt-5.2", "o3"], resolvedHeaders: [:])
        defer { Task { await service.invalidateSession() } }

        let noneReq = await service.buildChatRequest(
            messages: [ChatMessage(role: "user", content: "hi")],
            parameters: GenerationParameters(
                temperature: 0.4, maxTokens: 256, topPOverride: 0.85,
                frequencyPenalty: 0.2, presencePenalty: 0.1,
                modelOptions: ["reasoningEffort": .string("none")]),
            model: "gpt-5.2", stream: false, tools: nil, toolChoice: nil)
        let noneBody = try #require(
            JSONSerialization.jsonObject(with: JSONEncoder().encode(noneReq)) as? [String: Any])
        #expect(noneBody["reasoning_effort"] as? String == "none")
        #expect(noneBody["temperature"] != nil)
        #expect(noneBody["top_p"] != nil)
        #expect(noneBody["frequency_penalty"] != nil)
        #expect(noneBody["presence_penalty"] != nil)

        let highReq = await service.buildChatRequest(
            messages: [ChatMessage(role: "user", content: "hi")],
            parameters: GenerationParameters(
                temperature: 0.4, maxTokens: 256, topPOverride: 0.85,
                modelOptions: ["reasoningEffort": .string("high")]),
            model: "gpt-5.2", stream: false, tools: nil, toolChoice: nil)
        let highBody = try #require(
            JSONSerialization.jsonObject(with: JSONEncoder().encode(highReq)) as? [String: Any])
        #expect(highBody["temperature"] == nil)
        #expect(highBody["top_p"] == nil)

        var o3Req = await service.buildChatRequest(
            messages: [ChatMessage(role: "user", content: "hi")],
            parameters: GenerationParameters(temperature: nil, maxTokens: 256),
            model: "o3", stream: false, tools: nil, toolChoice: nil)
        o3Req.stop = ["STOP"]
        let o3Body = try #require(
            JSONSerialization.jsonObject(with: JSONEncoder().encode(o3Req)) as? [String: Any])
        #expect(o3Body["stop"] == nil)
    }

    @Test func anthropicManualBudgetAndTopPExclusionAndPortableResponsesSummary() async throws {
        // Portable Responses fallback accepts `reasoning.summary: "auto"`.
        let portableOpts = ResponsesProviderOptions(
            tools: nil, toolChoice: nil,
            reasoning: .init(effort: "high", summary: "auto", context: nil),
            store: nil, include: nil, parallelToolCalls: nil, metadata: nil, text: nil)
        try RemoteResponsesCapabilityFallback.validatePortableOptions(portableOpts)

        // OpenResponsesUsage encodes `output_tokens_details.reasoning_tokens` only when provided.
        let usageWithReasoning = OpenResponsesUsage(
            inputTokens: 10, outputTokens: 25, tokensPerSecond: 80.0, reasoningTokens: 12)
        let usageDict = try #require(
            JSONSerialization.jsonObject(with: JSONEncoder().encode(usageWithReasoning)) as? [String: Any])
        #expect((usageDict["output_tokens_details"] as? [String: Int])?["reasoning_tokens"] == 12)

        let usagePlain = OpenResponsesUsage(inputTokens: 10, outputTokens: 25)
        let plainDict = try #require(
            JSONSerialization.jsonObject(with: JSONEncoder().encode(usagePlain)) as? [String: Any])
        #expect(plainDict["output_tokens_details"] == nil)

        // Manual-thinking Claude 4.5 honors explicit reasoningBudgetTokens and drops top_p when temperature is also set.
        let anthropicProvider = RemoteProvider(
            name: "Anthropic", host: "api.anthropic.com", providerProtocol: .https, port: nil,
            basePath: "/v1", authType: .none, providerType: .anthropic)
        let anthropicService = RemoteProviderService(
            provider: anthropicProvider, models: ["claude-sonnet-4-5"], resolvedHeaders: [:])
        defer {
            AnthropicModelCatalog.remove(providerId: anthropicProvider.id)
            Task { await anthropicService.invalidateSession() }
        }
        let manualCaps = AnthropicModelCapabilities(
            thinking: .init(
                supported: true,
                types: .init(
                    adaptive: .init(supported: false),
                    enabled: .init(supported: true),
                    disabled: .init(supported: true))),
            effort: nil)
        AnthropicModelCatalog.replace(
            providerId: anthropicProvider.id,
            models: [AnthropicModelInfo(
                id: "claude-sonnet-4-5", display_name: "Claude Sonnet 4.5",
                created_at: "2026-01-01T00:00:00Z", capabilities: manualCaps)])

        // Thinking off with both temperature + top_p -> omits top_p so Claude 4.5 does not 400.
        let offBothKnobs = await anthropicService.buildChatRequest(
            messages: [ChatMessage(role: "user", content: "hi")],
            parameters: GenerationParameters(temperature: 0.5, maxTokens: 4096, topPOverride: 0.9),
            model: "claude-sonnet-4-5", stream: false, tools: nil, toolChoice: nil
        ).toAnthropicRequest()
        #expect(offBothKnobs.temperature == 0.5)
        #expect(offBothKnobs.top_p == nil)

        // Explicit budget activates manual thinking even without an effort string.
        var budgetParams = GenerationParameters(temperature: nil, maxTokens: 8192)
        budgetParams.reasoningBudgetTokens = 3072
        let manualWithBudget = await anthropicService.buildChatRequest(
            messages: [ChatMessage(role: "user", content: "solve")],
            parameters: budgetParams,
            model: "claude-sonnet-4-5", stream: false, tools: nil, toolChoice: nil
        ).toAnthropicRequest()
        #expect(manualWithBudget.thinking == AnthropicThinkingConfig(type: "enabled", budget_tokens: 3072))
    }

    // MARK: - Inbound API Surfaces (`/v1/chat/completions`, `/v1/messages`, `/v1/responses`, `/api/chat`, `/api/generate`)

    @Test func inboundOpenAIAnthropicResponsesAndOllamaParametersDecodeCleanly() throws {
        // 1. OpenAI `/v1/chat/completions` nested `reasoning.effort` + `thinking` object.
        let openAIData = Data(
            #"{"model":"local","messages":[{"role":"user","content":"hi"}],"reasoning":{"effort":"medium"},"thinking":{"type":"enabled","budget_tokens":2048}}"#
                .utf8)
        let chatReq = try JSONDecoder().decode(ChatCompletionRequest.self, from: openAIData)
        #expect(chatReq.reasoning_effort == "medium")
        #expect(chatReq.enable_thinking == true)
        #expect(chatReq.thinking_token_budget == 2048)

        // 2. Saved agent `reasoningEffort` does not override request `chat_template_kwargs.enable_thinking = false`.
        let agentDefaults = AgentGenerationSettings(reasoningEffort: "high")
        var genOpts = ResponsesGenerationOptions()
        genOpts.templateKwargs = ["enable_thinking": .bool(false)]
        agentDefaults.applyDefaults(to: &genOpts)
        #expect(genOpts.reasoningEffort == nil)

        // 3. Anthropic `/v1/messages` `output_config.effort`, `output_config.format`, `thinking: {type: "adaptive"}`.
        let anthropicData = Data(
            #"{"model":"local","max_tokens":1024,"messages":[{"role":"user","content":"json"}],"thinking":{"type":"adaptive"},"output_config":{"effort":"high","format":{"type":"json_schema","schema":{"type":"object","properties":{"ok":{"type":"boolean"}}}}}}"#
                .utf8)
        let anthropicReq = try JSONDecoder().decode(AnthropicMessagesRequest.self, from: anthropicData)
        let convertedAnthropic = anthropicReq.toChatCompletionRequest()
        #expect(convertedAnthropic.enable_thinking == true)
        #expect(convertedAnthropic.reasoning_effort == "high")
        #expect(convertedAnthropic.response_format?.type == "json_schema")
        #expect(convertedAnthropic.response_format?.json_schema?.strict == true)

        // 4. OpenResponses `/v1/responses` `frequency_penalty` and `presence_penalty`.
        let responsesData = Data(
            #"{"model":"local","input":"hello","frequency_penalty":0.3,"presence_penalty":-0.2}"#.utf8)
        let responsesReq = try JSONDecoder().decode(OpenResponsesRequest.self, from: responsesData)
        let canonicalResp = try responsesReq.toResponsesInferenceRequest()
        #expect(canonicalResp.generation.frequencyPenalty == 0.3)
        #expect(canonicalResp.generation.presencePenalty == -0.2)
        let compatChat = responsesReq.toChatCompletionRequest()
        #expect(compatChat.frequency_penalty == 0.3)
        #expect(compatChat.presence_penalty == -0.2)

        // 5. Ollama `/api/chat` & `/api/generate` penalties, format, think, images, and `num_predict: -1`.
        let ollamaChatBody: [String: Any] = [
            "model": "qwen4",
            "think": false,
            "format": "json",
            "options": [
                "repeat_penalty": 1.15,
                "presence_penalty": 0.25,
                "frequency_penalty": 0.5,
                "num_predict": -1,
            ],
            "messages": [["role": "user", "content": "emit json"]],
        ]
        let decodedOllamaChat = try HTTPHandler.decodeOllamaChatRequest(
            JSONSerialization.data(withJSONObject: ollamaChatBody))
        #expect(decodedOllamaChat.enable_thinking == false)
        #expect(decodedOllamaChat.repetition_penalty == 1.15)
        #expect(decodedOllamaChat.presence_penalty == 0.25)
        #expect(decodedOllamaChat.frequency_penalty == 0.5)
        #expect(decodedOllamaChat.max_tokens == nil)
        #expect(decodedOllamaChat.response_format?.type == "json_object")

        let ollamaGenBody: [String: Any] = [
            "model": "qwen4",
            "prompt": "describe",
            "system": "concise",
            "think": "high",
            "images": [Self.onePixelPNG],
            "format": ["type": "object", "properties": ["label": ["type": "string"]]],
            "options": [
                "top_k": 32,
                "min_p": 0.05,
                "repeat_penalty": 1.1,
                "seed": 99,
                "num_predict": 256,
            ],
        ]
        let decodedOllamaGen = try HTTPHandler.decodeOllamaGenerateRequest(
            JSONSerialization.data(withJSONObject: ollamaGenBody))
        #expect(decodedOllamaGen.reasoning_effort == "high")
        #expect(decodedOllamaGen.top_k == 32)
        #expect(decodedOllamaGen.min_p == 0.05)
        #expect(decodedOllamaGen.repetition_penalty == 1.1)
        #expect(decodedOllamaGen.seed == 99)
        #expect(decodedOllamaGen.max_tokens == 256)
        #expect(decodedOllamaGen.response_format?.type == "json_schema")
        #expect(decodedOllamaGen.messages.count == 2)
        #expect(decodedOllamaGen.messages[1].imageUrls.count == 1)
    }

    // MARK: - Sentry & Migration Hardening (`ModelPrefillTuningStore` & `CalculatorEngine`)

    @Test func prefillTuningStoreInvalidatesCrossChipAndOutOfRangeRecords() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("prefill-chip-guard-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("prefill-tuning.json")

        try ModelPrefillTuningStore.$fileURLOverrideForTests.withValue(url) {
            try ModelPrefillTuningStore.save(
                record: .init(
                    prefillStepSize: 4096, chip: "Apple M5 Max",
                    measuredAt: "2026-12-01", benchTTFTMs: 120),
                for: "migrated-moe-model")
            try ModelPrefillTuningStore.save(
                record: .init(
                    prefillStepSize: 0, chip: "Apple M1",
                    measuredAt: "2026-12-01", benchTTFTMs: 120),
                for: "corrupt-zero-step")
            try ModelPrefillTuningStore.save(
                record: .init(
                    prefillStepSize: 65_536, chip: "Apple M1",
                    measuredAt: "2026-12-01", benchTTFTMs: 120),
                for: "corrupt-huge-step")
            try ModelPrefillTuningStore.save(
                record: .init(
                    prefillStepSize: 512, chip: "Apple M1",
                    measuredAt: "2026-12-01", benchTTFTMs: 340),
                for: "native-m1-model")

            ModelPrefillTuningStore.$currentChipOverrideForTests.withValue("Apple M1") {
                #expect(ModelPrefillTuningStore.tunedStepSize(for: "migrated-moe-model") == nil)
                #expect(ModelPrefillTuningStore.tunedStepSize(for: "corrupt-zero-step") == nil)
                #expect(ModelPrefillTuningStore.tunedStepSize(for: "corrupt-huge-step") == nil)
                #expect(ModelPrefillTuningStore.tunedStepSize(for: "native-m1-model") == 512)
            }
            ModelPrefillTuningStore.$currentChipOverrideForTests.withValue("Apple M5 Max") {
                #expect(ModelPrefillTuningStore.tunedStepSize(for: "migrated-moe-model") == 4096)
            }
        }
    }

    @Test func calculatorEngineRejectsZeroArgAggregatesWithoutTrapping() {
        let engine = CalculatorEngine()
        for expr in ["min()", "max()", "mean()", "avg()", "median()", "gcd()", "lcm()"] {
            #expect(throws: CalculatorError.self, "expected CalculatorError on \(expr)") {
                _ = try engine.evaluate(expr)
            }
        }
    }
}

private final class OllamaShowMockURLProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host == "ollama-catalog.test"
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        var bodyData = request.httpBody ?? Data()
        if bodyData.isEmpty, let stream = request.httpBodyStream {
            stream.open()
            defer { stream.close() }
            var buf = [UInt8](repeating: 0, count: 1024)
            while stream.hasBytesAvailable {
                let n = stream.read(&buf, maxLength: buf.count)
                if n <= 0 { break }
                bodyData.append(buf, count: n)
            }
        }
        let payload = (try? JSONSerialization.jsonObject(with: bodyData)) as? [String: Any]
        let model = (payload?["model"] as? String ?? "").lowercased()
        let caps: [String] =
            model.contains("qwen4")
            ? ["completion", "tools", "thinking"]
            : ["completion", "tools"]
        let responseBytes =
            (try? JSONSerialization.data(withJSONObject: ["capabilities": caps])) ?? Data("{}".utf8)
        let http = HTTPURLResponse(
            url: request.url!,
            statusCode: 200,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json"]
        )!
        client?.urlProtocol(self, didReceive: http, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: responseBytes)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
