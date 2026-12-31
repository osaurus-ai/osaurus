//
//  CoreModelServiceThinkingOffTests.swift
//  OsaurusCoreTests
//
//  Regression tests for GitHub issue #3976:
//  Memory distillation (and other `CoreModelService.generate` utility calls)
//  invoked local reasoning models such as Qwen3.5 without disabling thinking,
//  causing 60s × 3 timeouts, dead-lettered sessions, and an open circuit breaker.
//

import Foundation
import Testing

@testable import OsaurusCore

@Suite("CoreModelService utility thinking-off (#3976)", .serialized)
struct CoreModelServiceThinkingOffTests {

    private actor RecordingService: ModelService {
        nonisolated let id: String
        private let failure: Error?
        private let response: String
        private(set) var recordedParameters: GenerationParameters?

        init(id: String, response: String = "OK", failure: Error? = nil) {
            self.id = id
            self.response = response
            self.failure = failure
        }

        nonisolated func isAvailable() -> Bool { true }
        nonisolated func handles(requestedModel: String?) -> Bool {
            requestedModel == id
        }

        func generateOneShot(
            messages: [ChatMessage],
            parameters: GenerationParameters,
            requestedModel: String?
        ) async throws -> String {
            recordedParameters = parameters
            if let failure { throw failure }
            return response
        }

        func streamDeltas(
            messages: [ChatMessage],
            parameters: GenerationParameters,
            requestedModel: String?,
            stopSequences: [String]
        ) async throws -> AsyncThrowingStream<String, Error> {
            recordedParameters = parameters
            if let failure { throw failure }
            let text = response
            return AsyncThrowingStream { continuation in
                continuation.yield(text)
                continuation.finish()
            }
        }
    }

    private static func remoteWirePayload(
        host: String,
        port: Int,
        model: String,
        parameters: GenerationParameters
    ) async throws -> [String: Any] {
        let service = RemoteProviderService(
            provider: RemoteProvider(
                name: "test-provider",
                host: host,
                providerProtocol: .http,
                port: port,
                basePath: "/v1",
                authType: .none,
                providerType: .openaiLegacy
            ),
            models: [model],
            resolvedHeaders: [:]
        )
        let request = await service.buildChatRequest(
            messages: [ChatMessage(role: "user", content: "distill")],
            parameters: parameters,
            model: model,
            stream: false,
            tools: nil,
            toolChoice: nil
        )
        let data = try JSONEncoder().encode(request)
        return try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    @Test("memory distillation disables thinking for local Qwen3.5 and emits enable_thinking=false")
    func memoryDistillationDisablesThinkingForLocalQwen35() async throws {
        let model = "mlx-community/Qwen3.5-9B-6bit"
        let probe = RecordingService(id: model, response: #"{"episode":{"summary":"ok"}}"#)
        let service = CoreModelService(localServices: [probe])

        _ = try await service.generate(
            prompt: "Distill this session into the JSON digest.",
            systemPrompt: "Respond ONLY with a valid JSON object.",
            intent: .background,
            modelOverride: model,
            purpose: "memory_distillation"
        )

        let params = try #require(await probe.recordedParameters)
        #expect(params.modelOptions["disableThinking"] == .bool(true))

        let context = MLXBatchAdapter.additionalContext(for: params, modelName: model)
        #expect(context["enable_thinking"] as? Bool == false)
    }

    @Test(
        "default CoreModelService utility callers disable thinking for Qwen3.5",
        arguments: ["memory_distillation", "transcription_cleanup", "agent_description"]
    )
    func utilityCallersDisableThinkingForQwen35(purpose: String) async throws {
        let model = "mlx-community/Qwen3.5-9B-6bit"
        let probe = RecordingService(id: model)
        let service = CoreModelService(localServices: [probe])

        _ = try await service.generate(
            prompt: "utility prompt",
            timeout: 10,
            intent: .background,
            modelOverride: model,
            purpose: purpose
        )

        let params = try #require(await probe.recordedParameters)
        #expect(params.modelOptions["disableThinking"] == .bool(true))
    }

    @Test("effort-ladder models use their declared off rail for memory distillation")
    func effortLadderUsesDeclaredOffRail() async throws {
        let model = "thinkingmachines/Inkling-2-Mini-proof"
        var kwargs: [String: [String: DeclaredReasoningEffort.ReasoningModeValue]] = [
            "none": ["reasoning_effort": .string("none")]
        ]
        for level in ["low", "high"] {
            kwargs[level] = ["reasoning_effort": .string(level)]
        }
        let declaration = DeclaredReasoningEffort.Declaration(
            control: .modeKwargs(["low", "high"], defaultLevel: "high", kwargs: kwargs),
            preserveThinking: nil
        )
        let probe = RecordingService(id: model)
        let service = CoreModelService(localServices: [probe])

        try await DeclaredReasoningEffort.$taskDeclarationOverride.withValue({ id in
            id == model ? declaration : nil
        }) {
            _ = try await service.generate(
                prompt: "Distill this session.",
                intent: .background,
                modelOverride: model,
                purpose: "memory_distillation"
            )
            let params = try #require(await probe.recordedParameters)
            #expect(params.modelOptions["reasoningEffort"] == .string("none"))

            let context = MLXBatchAdapter.additionalContext(for: params, modelName: model)
            #expect(context["reasoning_effort"] as? String == "none")
        }
    }

    @Test("remote Ollama and self-hosted Qwen3.5 forward thinking-off while strict cloud hosts omit it")
    func remoteProvidersHandleThinkingOffSafely() async throws {
        let model = "ollama/qwen3.5:9b"
        let probe = RecordingService(id: model)
        let service = CoreModelService(localServices: [probe])

        _ = try await service.generate(
            prompt: "Distill this session.",
            intent: .background,
            modelOverride: model,
            purpose: "memory_distillation"
        )

        let params = try #require(await probe.recordedParameters)
        #expect(params.modelOptions["disableThinking"] == .bool(true))

        let ollamaPayload = try await Self.remoteWirePayload(
            host: "localhost", port: 11434, model: "qwen3.5:9b", parameters: params
        )
        #expect(ollamaPayload["reasoning_effort"] as? String == "none")
        #expect(ollamaPayload["chat_template_kwargs"] == nil)

        let vllmPayload = try await Self.remoteWirePayload(
            host: "localhost", port: 8000, model: "qwen3.5-9b", parameters: params
        )
        #expect((vllmPayload["chat_template_kwargs"] as? [String: Bool]) == ["enable_thinking": false])

        for strictHost in ["api.openai.com", "api.groq.com"] {
            let strictPayload = try await Self.remoteWirePayload(
                host: strictHost, port: 443, model: "qwen3.5-9b", parameters: params
            )
            #expect(strictPayload["chat_template_kwargs"] == nil)
            #expect(strictPayload["reasoning_effort"] == nil)
        }
    }

    @Test(
        "foundation and non-thinking models leave modelOptions empty",
        arguments: [
            "foundation",
            "meta-llama/Llama-3.1-8B-Instruct",
            "mlx-community/Qwen2.5-Coder-7B-Instruct-4bit",
        ]
    )
    func nonThinkingAndFoundationModelsLeaveModelOptionsEmpty(model: String) async throws {
        let probe = RecordingService(id: model)
        let service = CoreModelService(localServices: [probe])

        _ = try await service.generate(
            prompt: "Distill this session.",
            intent: .background,
            modelOverride: model,
            purpose: "memory_distillation"
        )

        let params = try #require(await probe.recordedParameters)
        #expect(params.modelOptions.isEmpty)
    }

    @Test("fallback from foundation to local Qwen3.5 disables thinking on the fallback model")
    func fallbackToReasoningModelDisablesThinking() async throws {
        let primaryModel = "foundation"
        let fallbackModel = "mlx-community/Qwen3.5-9B-6bit"
        let primary = RecordingService(
            id: primaryModel,
            failure: FoundationModelServiceError.generation(.unsupportedLanguageOrLocale, detail: "test")
        )
        let fallback = RecordingService(id: fallbackModel, response: "Fallback Title")
        let service = CoreModelService(localServices: [primary, fallback])

        let result = try await service.generate(
            prompt: "Name this chat.",
            timeout: 10,
            fallbackModel: fallbackModel,
            intent: .background,
            modelOverride: primaryModel,
            purpose: "chat_title"
        )

        #expect(result == "Fallback Title")
        let primaryParams = try #require(await primary.recordedParameters)
        #expect(primaryParams.modelOptions.isEmpty)
        let fallbackParams = try #require(await fallback.recordedParameters)
        #expect(fallbackParams.modelOptions["disableThinking"] == .bool(true))
    }

    @Test("explicit caller reasoning options are preserved")
    func explicitCallerModelOptionsArePreserved() async throws {
        let model = "mlx-community/Qwen3.5-9B-6bit"

        let probeKeepThinking = RecordingService(id: model)
        let service1 = CoreModelService(localServices: [probeKeepThinking])
        _ = try await service1.generate(
            prompt: "Think carefully.",
            intent: .interactive,
            modelOverride: model,
            modelOptions: ["disableThinking": .bool(false)],
            purpose: "explicit_thinking_on"
        )
        let params1 = try #require(await probeKeepThinking.recordedParameters)
        #expect(params1.modelOptions["disableThinking"] == .bool(false))

        let probeExplicitEffort = RecordingService(id: model)
        let service2 = CoreModelService(localServices: [probeExplicitEffort])
        _ = try await service2.generate(
            prompt: "Think with high effort.",
            intent: .interactive,
            modelOverride: model,
            modelOptions: ["reasoningEffort": .string("high")],
            purpose: "explicit_effort"
        )
        let params2 = try #require(await probeExplicitEffort.recordedParameters)
        #expect(params2.modelOptions["reasoningEffort"] == .string("high"))
        #expect(params2.modelOptions["disableThinking"] == nil)
    }
}
