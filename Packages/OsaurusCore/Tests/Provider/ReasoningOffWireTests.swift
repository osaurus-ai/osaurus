//
//  ReasoningOffWireTests.swift
//  osaurusTests
//
//  #3036: compaction to a self-hosted vLLM Qwen3.8 came back empty because
//  "reasoning off" never reached the wire in a form that server reads. vLLM /
//  SGLang / llama.cpp take `chat_template_kwargs.enable_thinking`; DeepSeek V4
//  takes a `thinking` object; strict hosted schemas must receive neither.
//

import Foundation
import Testing

@testable import OsaurusCore

@Suite("Reasoning off reaches the wire (#3036)")
struct ReasoningOffWireTests {
    private static func service(host: String, port: Int = 8000) -> RemoteProviderService {
        RemoteProviderService(
            provider: RemoteProvider(
                name: "p", host: host, providerProtocol: .http, port: port, basePath: "/v1",
                authType: .none, providerType: .openaiLegacy),
            models: ["m"], resolvedHeaders: [:])
    }

    private static func wire(
        host: String, port: Int = 8000, model: String = "Qwen3.8-Flash-Next",
        options: [String: ModelOptionValue]
    ) async throws -> [String: Any] {
        let request = await service(host: host, port: port).buildChatRequest(
            messages: [ChatMessage(role: "user", content: "summarize")],
            parameters: GenerationParameters(temperature: 0.2, maxTokens: 1024, modelOptions: options),
            model: model, stream: false, tools: nil, toolChoice: nil)
        let data = try JSONEncoder().encode(request)
        return try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    @Test(arguments: ["dc01", "192.168.1.20", "localhost", "vllm.internal.example"])
    func selfHostedGetsTemplateKwargs(host: String) async throws {
        let payload = try await Self.wire(host: host, options: ["disableThinking": .bool(true)])
        #expect((payload["chat_template_kwargs"] as? [String: Bool]) == ["enable_thinking": false])
        #expect(payload["thinking"] == nil)
    }

    @Test(arguments: ["none", "off", "instruct", "no_think"])
    func directRailEffortAlsoTurnsReasoningOff(effort: String) async throws {
        let payload = try await Self.wire(host: "dc01", options: ["reasoningEffort": .string(effort)])
        #expect((payload["chat_template_kwargs"] as? [String: Bool]) == ["enable_thinking": false])
        #expect(payload["reasoning_effort"] == nil, "direct-rail aliases stay off the wire")
    }

    @Test func noReasoningOffRequestSendsNothing() async throws {
        for options: [String: ModelOptionValue] in [
            [:], ["disableThinking": .bool(false)], ["reasoningEffort": .string("high")],
        ] {
            let payload = try await Self.wire(host: "dc01", options: options)
            #expect(payload["chat_template_kwargs"] == nil)
        }
    }

    @Test(arguments: ["api.openai.com", "api.mistral.ai", "api.groq.com", "api.x.ai", "api.venice.ai"])
    func strictHostedSchemasNeverSeeTheField(host: String) async throws {
        let payload = try await Self.wire(host: host, options: ["disableThinking": .bool(true)])
        #expect(payload["chat_template_kwargs"] == nil)
    }

    @Test func deepSeekV4UsesItsThinkingObject() async throws {
        let payload = try await Self.wire(
            host: "api.deepseek.com", model: "deepseek-v4-flash",
            options: ["disableThinking": .bool(true)])
        #expect((payload["thinking"] as? [String: String]) == ["type": "disabled"])
        #expect(payload["chat_template_kwargs"] == nil)
    }

    @Test func finishReasonParsing() {
        let openAI = Data(#"{"choices":[{"message":{"content":""},"finish_reason":"length"}]}"#.utf8)
        #expect(RemoteProviderService.oneShotFinishReason(openAI) == "length")
        let stop = Data(#"{"choices":[{"message":{"content":"ok"},"finish_reason":"stop"}]}"#.utf8)
        #expect(RemoteProviderService.oneShotFinishReason(stop) == "stop")
        #expect(RemoteProviderService.oneShotFinishReason(Data("{}".utf8)) == nil)
    }

    // MARK: - Ollama (#3435)

    @Test(arguments: [("localhost", 11434), ("192.168.1.20", 11434), ("ollama.com", 443)])
    func ollamaGetsReasoningEffortNone(host: String, port: Int) async throws {
        let payload = try await Self.wire(host: host, port: port, options: ["disableThinking": .bool(true)])
        #expect(payload["reasoning_effort"] as? String == "none")
        #expect((payload["reasoning"] as? [String: String]) == ["effort": "none"])
        #expect(payload["chat_template_kwargs"] == nil, "Ollama's /v1 drops chat_template_kwargs")
        #expect(payload["thinking"] == nil)
    }

    @Test(arguments: ["none", "off", "instruct"])
    func ollamaDirectRailEffortSendsNone(effort: String) async throws {
        let payload = try await Self.wire(
            host: "localhost", port: 11434, options: ["reasoningEffort": .string(effort)])
        #expect(payload["reasoning_effort"] as? String == "none")
    }

    @Test func ollamaWithThinkingOnKeepsTheModelDefault() async throws {
        let unset = try await Self.wire(host: "localhost", port: 11434, options: [:])
        #expect(unset["reasoning_effort"] == nil)
        let high = try await Self.wire(
            host: "localhost", port: 11434, options: ["reasoningEffort": .string("high")])
        #expect(high["reasoning_effort"] as? String == "high")
    }

    @Test func otherSelfHostedPortsKeepTemplateKwargs() async throws {
        let payload = try await Self.wire(host: "localhost", port: 1234, options: ["disableThinking": .bool(true)])
        #expect((payload["chat_template_kwargs"] as? [String: Bool]) == ["enable_thinking": false])
        #expect(payload["reasoning_effort"] == nil)
    }

    // MARK: - Provider-reported completion (#3435)

    @Test func outputTokenParsing() {
        let openAI = Data(#"{"choices":[],"usage":{"prompt_tokens":40,"completion_tokens":96}}"#.utf8)
        #expect(RemoteProviderService.oneShotOutputTokens(openAI) == 96)
        let anthropic = Data(#"{"stop_reason":"max_tokens","usage":{"input_tokens":40,"output_tokens":12}}"#.utf8)
        #expect(RemoteProviderService.oneShotOutputTokens(anthropic) == 12)
        let gemini = Data(#"{"usageMetadata":{"candidatesTokenCount":5,"thoughtsTokenCount":91}}"#.utf8)
        #expect(RemoteProviderService.oneShotOutputTokens(gemini) == 96)
        #expect(RemoteProviderService.oneShotOutputTokens(Data("{}".utf8)) == nil)
    }

    @Test func streamedOneShotRecordsStatsOnTheProbe() async throws {
        let (stream, continuation) = AsyncThrowingStream<String, Error>.makeStream()
        continuation.yield("")
        continuation.yield(StreamingStatsHint.encode(tokenCount: 96, tokensPerSecond: 0, stopReason: "length"))
        continuation.finish()
        let probe = WireTransportProbe()
        let text = try await WireTransportProbe.$current.withValue(probe) {
            try await RemoteProviderService.collectVisibleText(from: stream)
        }
        #expect(text.isEmpty)
        #expect(probe.completion == .init(finishReason: "length", outputTokens: 96))
    }

    @Test func probeIgnoresAnEmptyCompletion() {
        let probe = WireTransportProbe()
        probe.recordCompletion(finishReason: nil, outputTokens: nil)
        #expect(probe.completion == nil)
    }

    @Test func insightsFinishReasonMapping() {
        #expect(CoreModelService.loggedFinishReason(nil) == .stop)
        #expect(CoreModelService.loggedFinishReason("stop") == .stop)
        #expect(CoreModelService.loggedFinishReason("length") == .length)
        #expect(CoreModelService.loggedFinishReason("max_tokens") == .length)
        #expect(CoreModelService.loggedFinishReason("MAX_TOKENS") == .length)
        #expect(CoreModelService.loggedFinishReason("incomplete") == .length)
        #expect(CoreModelService.loggedFinishReason("tool_calls") == .toolCalls)
        #expect(CoreModelService.loggedFinishReason("tool_use") == .toolCalls)
        #expect(CoreModelService.loggedFinishReason("end_turn") == .stop)
    }
}

@Suite("Compaction request contract (#3036)", .serialized)
struct CompactionRequestContractTests {
    @Test func remoteSummaryRequestsReasoningOffAndCompleteOutput() {
        let params = ContextCompactionService.summaryParameters(
            sessionId: UUID(), requestSource: .chatUI, remote: true)
        #expect(params.modelOptions["disableThinking"]?.boolValue == true)
        #expect(params.temperature == Float(0.2))
        #expect(params.requireCompleteOutput)
        #expect(RemoteReasoningPolicy.requestsReasoningOff(params.modelOptions))
    }

    @Test func localSummaryWithoutThinkingSwitchKeepsModelOptionsUntouched() {
        let params = ContextCompactionService.summaryParameters(
            sessionId: UUID(), requestSource: .chatUI, remote: false)
        #expect(params.modelOptions.isEmpty)
        #expect(params.temperature == nil)
        #expect(params.requireCompleteOutput)
    }

    @Test func localSummaryUsesOnlyTheSupportedThinkingSwitch() {
        let capability = LocalReasoningCapability.analyze(template: """
            {% if enable_thinking is false %}{{ '<think></think>' }}
            {% else %}{{ '<think>' }}{% endif %}
            """)
        #expect(capability.isToggleableThinking)
        let params = ContextCompactionService.summaryParameters(
            sessionId: UUID(), requestSource: .chatUI, remote: false,
            localThinkingCapability: capability)
        #expect(params.modelOptions == ["disableThinking": .bool(true)])
        #expect(params.requireCompleteOutput)
    }

    @Test func thinkingWithoutATemplateSwitchIsNotOverridden() {
        let capability = LocalReasoningCapability.analyze(template: "{{ '<think>' }}")
        #expect(!capability.isToggleableThinking)
        let params = ContextCompactionService.summaryParameters(
            sessionId: nil, requestSource: .chatUI, remote: false,
            localThinkingCapability: capability)
        #expect(params.modelOptions.isEmpty)
    }

    @Test func truncationIsALoudCompactionError() {
        let localError = ContextCompactionError.truncatedSummary(model: "OsaurusAI/Qwen4-35B-A3B-JANGHT2.3")
        #expect(localError.errorDescription?.contains("output limit") == true)
        #expect(localError.errorDescription?.contains("server") == false)

        let remoteError = ContextCompactionError.truncatedSummary(
            model: "Qwen3.8-Flash-Next", remote: true)
        #expect(remoteError.errorDescription?.contains("output limit") == true)
        #expect(remoteError.errorDescription?.contains("server") == true)
    }

    @Test func qwen4ModeKwargsTurnsOffReasoningEvenWithoutEnableThinkingTemplateAndSizes128kBudget() throws {
        let jangConfig = """
            {
              "architecture": "qwen4_moe",
              "reasoning": {
                "supported": true,
                "default": "on",
                "supported_reasoning_efforts": ["low", "high", "xhigh"],
                "default_reasoning_effort": "high",
                "supports_disabling": true,
                "off_effort": "off",
                "reasoning_effort_transport": "chat_template_kwarg",
                "reasoning_effort_template_key": "reasoning_effort"
              }
            }
            """
        let declaration = try #require(
            DeclaredReasoningEffort.parseJangDeclaration(data: Data(jangConfig.utf8)))
        let modelId = "OsaurusAI/Qwen4-35B-A3B-JANGHT2.3"
        try DeclaredReasoningEffort.$taskDeclarationOverride.withValue({ id in
            id == modelId ? declaration : nil
        }) {
            // Even when the template has no `enable_thinking` kwarg (e.g. edited or effort-only template),
            // `.modeKwargs` with `kwargs["none"]` still turns reasoning off cleanly via `reasoning_effort = "off"`.
            let params = ContextCompactionService.summaryParameters(
                sessionId: UUID(),
                requestSource: .chatUI,
                remote: false,
                localThinkingCapability: .none,
                localReasoningControl: declaration.control,
                modelId: modelId,
                contextWindow: 131_072
            )
            #expect(params.modelOptions == ["disableThinking": .bool(true)])
            #expect(params.temperature == nil)
            #expect(params.maxTokens == 8192)
            #expect(params.requireCompleteOutput)

            try DeclaredReasoningEffort.validateModeRequest(
                modelId: modelId, options: params.modelOptions)
            let context = MLXBatchAdapter.additionalContext(
                for: params, modelName: modelId)
            #expect(context["reasoning_effort"] as? String == "off")
            #expect(context["enable_thinking"] == nil)

            // Verify local compaction honors Qwen4's bundle `instruct` sampling recipe
            // (`temperature=0.7, top_p=0.8, top_k=20, presence_penalty=1.5`) instead of
            // mixing a hardcoded `0.2` temperature with `presence_penalty=1.5`.
            let samplingJangConfig = """
                {
                  "chat": {
                    "sampling_defaults": { "temperature": 1.0, "top_p": 0.95, "top_k": 20, "presence_penalty": 0.0 },
                    "sampling_modes": {
                      "thinking": { "temperature": 1.0, "top_p": 0.95, "top_k": 20, "presence_penalty": 0.0 },
                      "instruct": { "temperature": 0.7, "top_p": 0.8, "top_k": 20, "presence_penalty": 1.5 }
                    },
                    "default_sampling_mode": "thinking"
                  }
                }
                """
            let bundleDefaults = LocalGenerationDefaults.parseJangConfig(data: Data(samplingJangConfig.utf8))
            let thinkingEnabled = MLXBatchAdapter.thinkingEnabledForSampling(
                generation: params,
                modelName: modelId,
                modelDefaults: bundleDefaults
            )
            #expect(thinkingEnabled == false)
            let effective = MLXBatchAdapter.effectiveGenerationSettings(
                modelName: modelId,
                generation: params,
                runtimeDefaults: .init(),
                maxBatchSize: 1,
                modelDefaults: bundleDefaults,
                thinkingEnabled: thinkingEnabled
            )
            #expect(effective.temperature == Float(0.7))
            #expect(effective.topP == Float(0.8))
            #expect(effective.topK == 20)
            #expect(effective.presencePenalty == Float(1.5))
        }
    }

    @Test func compactionHonorsServerOutputLimitWithinWindowBounds() {
        // User configures 32K output limit in Server Settings on a 128K window (#3756).
        let server32k = ContextCompactionService.summaryParameters(
            sessionId: nil, requestSource: .chatUI, remote: false,
            contextWindow: 131_072, runtimeMaxTokens: 32_768)
        #expect(server32k.maxTokens == 32_768)

        // Tighter effective window (e.g. 64K Safe Auto KV cap) bounds output to window / 4.
        let bounded64k = ContextCompactionService.summaryParameters(
            sessionId: nil, requestSource: .chatUI, remote: false,
            contextWindow: 65_536, runtimeMaxTokens: 32_768)
        #expect(bounded64k.maxTokens == 16_384)

        // Huge server setting is safely capped at 32K.
        let cappedMax = ContextCompactionService.summaryParameters(
            sessionId: nil, requestSource: .chatUI, remote: false,
            contextWindow: 1_048_576, runtimeMaxTokens: 131_072)
        #expect(cappedMax.maxTokens == 32_768)

        // Small server setting never shrinks compaction below its own default floor.
        let smallServer = ContextCompactionService.summaryParameters(
            sessionId: nil, requestSource: .chatUI, remote: false,
            contextWindow: 131_072, runtimeMaxTokens: 512)
        #expect(smallServer.maxTokens == 8192)
    }

    @Test @MainActor func declaredReasoningEffortResolveForDispatchWorksFromMainActor() async {
        let control: DeclaredReasoningEffort.Control = .modeKwargs(
            ["low", "high", "xhigh"],
            defaultLevel: "high",
            kwargs: [
                "none": ["reasoning_effort": .string("off")],
                "low": ["reasoning_effort": .string("low")],
                "high": ["reasoning_effort": .string("high")],
                "xhigh": ["reasoning_effort": .string("xhigh")],
            ]
        )
        let uniqueModelId = "osaurus-test/qwen4-resolve-for-dispatch-\(UUID().uuidString)"
        let resolved = await DeclaredReasoningEffort.$taskDeclarationOverride.withValue({ id in
            id == uniqueModelId
                ? DeclaredReasoningEffort.Declaration(control: control, preserveThinking: nil)
                : nil
        }) {
            await DeclaredReasoningEffort.resolveForDispatch(modelId: uniqueModelId)
        }
        #expect(resolved == control)
    }

    @Test func nonDisableableReasoningModelsDropToLowestEffortWithExpandedBudget() throws {
        // 1. `.modeKwargs` with `supports_disabling: false` must NOT send `disableThinking: true`
        //    (which `validateModeRequest` rejects); it selects the lowest declared effort instead.
        let control: DeclaredReasoningEffort.Control = .modeKwargs(
            ["low", "medium", "xhigh"],
            defaultLevel: "xhigh",
            kwargs: [
                "low": ["reasoning_effort": .string("low")],
                "medium": ["reasoning_effort": .string("medium")],
                "xhigh": ["reasoning_effort": .string("xhigh")],
            ]
        )
        let localReasoningId = "local/reasoning-only"
        try DeclaredReasoningEffort.$taskDeclarationOverride.withValue({ id in
            id == localReasoningId
                ? DeclaredReasoningEffort.Declaration(control: control, preserveThinking: nil)
                : nil
        }) {
            let modeParams = ContextCompactionService.summaryParameters(
                sessionId: nil, requestSource: .chatUI, remote: false,
                localThinkingCapability: .none,
                localReasoningControl: control,
                modelId: localReasoningId,
                contextWindow: 131_072)
            #expect(modeParams.modelOptions == ["reasoningEffort": .string("low")])
            #expect(modeParams.maxTokens == 16384)
            try DeclaredReasoningEffort.validateModeRequest(
                modelId: localReasoningId, options: modeParams.modelOptions)
        }

        // 2. `.levels` without an `enable_thinking` toggle drops to the lowest declared level.
        let levelParams = ContextCompactionService.summaryParameters(
            sessionId: nil, requestSource: .chatUI, remote: false,
            localThinkingCapability: .none,
            localReasoningControl: .levels(["low", "medium", "xhigh"], defaultLevel: "xhigh"),
            contextWindow: 131_072)
        #expect(levelParams.modelOptions == ["reasoningEffort": .string("low")])
        #expect(levelParams.maxTokens == 16384)

        // 3. Muse Glimmer lowers to `low` with expanded reasoning headroom.
        let museParams = ContextCompactionService.summaryParameters(
            sessionId: nil, requestSource: .chatUI, remote: false,
            localThinkingCapability: .none,
            localReasoningControl: nil,
            modelId: "OsaurusAI/Muse-Glimmer-JANG_4M",
            contextWindow: 131_072)
        #expect(museParams.modelOptions == ["reasoningEffort": .string("low")])
        #expect(museParams.maxTokens == 16384)
    }

    @Test func nonJinjaLocalOffSwitchFamiliesAndContextWindowClamping() {
        // DSV4/Hy3/Ling without a Jinja template still request thinking off even when control is `.noEffortControl`.
        let dsv4Params = ContextCompactionService.summaryParameters(
            sessionId: nil, requestSource: .chatUI, remote: false,
            localThinkingCapability: .none,
            localReasoningControl: .noEffortControl,
            modelId: "OsaurusAI/DeepSeek-V4-Flash-JANG_4M",
            contextWindow: 131_072)
        #expect(dsv4Params.modelOptions == ["disableThinking": .bool(true)])
        #expect(dsv4Params.maxTokens == 8192)

        // Small context windows clamp output budget safely (floor 1024, ceiling window/4).
        #expect(
            ContextCompactionService.summaryParameters(
                sessionId: nil, requestSource: .chatUI, remote: false, contextWindow: 4_096
            ).maxTokens == 1024)
        #expect(
            ContextCompactionService.summaryParameters(
                sessionId: nil, requestSource: .chatUI, remote: false, contextWindow: 8_192
            ).maxTokens == 2048)
        #expect(
            ContextCompactionService.summaryParameters(
                sessionId: nil, requestSource: .chatUI, remote: false, contextWindow: 16_384
            ).maxTokens == 4096)
        #expect(
            ContextCompactionService.summaryParameters(
                sessionId: nil, requestSource: .chatUI, remote: false, contextWindow: 32_768
            ).maxTokens == 8192)
    }

    @Test func qwen4LocalBundleRendersCompactionPromptWithReasoningEffortOff() async throws {
        let bundleURL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".osaurus/models/OsaurusAI/Qwen4-35B-A3B-JANGHT3.0")
        guard
            FileManager.default.fileExists(atPath: bundleURL.appendingPathComponent("tokenizer.json").path),
            FileManager.default.fileExists(atPath: bundleURL.appendingPathComponent("chat_template.jinja").path)
        else { return }

        let jangData = try Data(contentsOf: bundleURL.appendingPathComponent("jang_config.json"))
        let declaration = try #require(DeclaredReasoningEffort.parseJangDeclaration(data: jangData))
        let bundleModelId = "OsaurusAI/Qwen4-35B-A3B-JANGHT3.0"
        let context: [String: any Sendable] = DeclaredReasoningEffort.$taskDeclarationOverride.withValue({ id in
            id == bundleModelId ? declaration : nil
        }) {
            let params = ContextCompactionService.summaryParameters(
                sessionId: nil, requestSource: .chatUI, remote: false,
                localThinkingCapability: LocalReasoningCapability.detect(at: bundleURL),
                localReasoningControl: declaration.control,
                modelId: bundleModelId,
                contextWindow: 131_072)
            return MLXBatchAdapter.additionalContext(for: params, modelName: bundleModelId)
        }
        #expect(context["reasoning_effort"] as? String == "off")

        let tokenizer = try await SwiftTransformersTokenizerLoader().load(from: bundleURL)
        // Verify both plain string content and VLM structured text-part content (`Qwen3VLMessageGenerator`).
        let plainTokens = try tokenizer.applyChatTemplate(
            messages: [
                ["role": "system", "content": "Summarize."],
                ["role": "user", "content": "Hello world."],
            ],
            tools: nil,
            additionalContext: context
        )
        let plainRendered = tokenizer.decode(tokenIds: plainTokens, skipSpecialTokens: false)
        #expect(plainRendered.contains("Reasoning effort is set to off."))
        #expect(plainRendered.hasSuffix("<|im_start|>assistant\n<think></think>"))

        let vlTokens = try tokenizer.applyChatTemplate(
            messages: [
                ["role": "system", "content": [["type": "text", "text": "Summarize."]]],
                ["role": "user", "content": [["type": "text", "text": "Hello world."]]],
            ],
            tools: nil,
            additionalContext: context
        )
        let vlRendered = tokenizer.decode(tokenIds: vlTokens, skipSpecialTokens: false)
        #expect(vlRendered.contains("Reasoning effort is set to off."))
        #expect(vlRendered.hasSuffix("<|im_start|>assistant\n<think></think>"))
    }
}
