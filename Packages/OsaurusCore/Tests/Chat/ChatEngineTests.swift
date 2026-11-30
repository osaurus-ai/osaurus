//
//  ChatEngineTests.swift
//  osaurusTests
//

import Foundation
import Testing

@testable import OsaurusCore

struct ChatEngineTests {

    private func settleInsights() async {
        await Task.yield()
        try? await Task.sleep(nanoseconds: 5_000_000)
        await Task.yield()
    }

    private func hasInsightsLog(turnId: UUID) async -> Bool {
        await MainActor.run {
            InsightsService.shared.hasLog(turnId: turnId)
        }
    }

    private func inferenceRequest(model: String, stream: Bool) -> ChatCompletionRequest {
        ChatCompletionRequest(
            model: model,
            messages: [ChatMessage(role: "user", content: "hi")],
            temperature: 0.5,
            max_tokens: 16,
            stream: stream,
            top_p: nil,
            frequency_penalty: nil,
            presence_penalty: nil,
            stop: nil,
            n: nil,
            tools: nil,
            tool_choice: nil,
            session_id: nil
        )
    }

    @Test func insightsLoggingPolicy_excludesOnlyChatPrefillWarmups() {
        #expect(
            ChatEngine.shouldLogInferenceToInsights(
                source: .chatUI,
                warmupPrefill: false
            )
        )
        #expect(
            !ChatEngine.shouldLogInferenceToInsights(
                source: .chatUI,
                warmupPrefill: true
            )
        )
        // HTTP API and inbound P2P rows are written by HTTPHandler with
        // request-level attribution; the engine must not double-log them.
        #expect(
            !ChatEngine.shouldLogInferenceToInsights(
                source: .httpAPI,
                warmupPrefill: false
            )
        )
        #expect(
            !ChatEngine.shouldLogInferenceToInsights(
                source: .p2p,
                warmupPrefill: false
            )
        )
        // Every other in-process caller is part of the device activity log.
        for source in [RequestSource.agent, .scheduled, .channel, .schedule, .watcher, .selfSchedule, .plugin] {
            #expect(
                ChatEngine.shouldLogInferenceToInsights(source: source, warmupPrefill: false),
                "\(source)"
            )
            #expect(!ChatEngine.shouldLogInferenceToInsights(source: source, warmupPrefill: true))
        }
    }

    @Test func streamChat_excludesWarmupPrefillButLogsRealBackgroundLoad() async throws {
        let model = "insights-stream-\(UUID().uuidString)"
        let service = FakeModelService(
            supportedModel: model,
            deltas: ["visible"]
        )
        let engine = ChatEngine(
            services: [service],
            installedModelsProvider: { [] },
            source: .chatUI
        )

        let warmupTurnId = UUID()
        var warmupRequest = inferenceRequest(model: model, stream: true)
        warmupRequest.turnId = warmupTurnId
        warmupRequest.warmupPrefill = true
        warmupRequest.backgroundModelLoad = true

        let warmupStream = try await engine.streamChat(request: warmupRequest)
        for try await _ in warmupStream {}
        await settleInsights()

        #expect(await hasInsightsLog(turnId: warmupTurnId) == false)

        let realTurnId = UUID()
        var realRequest = inferenceRequest(model: model, stream: true)
        realRequest.turnId = realTurnId
        realRequest.backgroundModelLoad = true

        let realStream = try await engine.streamChat(request: realRequest)
        for try await _ in realStream {}
        await settleInsights()

        #expect(await hasInsightsLog(turnId: realTurnId))
    }

    /// Delegated subagents / helper loops build their engine with
    /// `activitySource: .agent`. The Insights row must say Agent (the
    /// display attribution) and inherit the dispatching assistant turn so a
    /// reviewer can walk parent turn → helper step.
    @Test func activitySource_isLoggedAndSubagentRowsInheritParentTurn() async throws {
        let model = "insights-agent-\(UUID().uuidString)"
        let service = FakeModelService(supportedModel: model, deltas: ["ok"])
        let engine = ChatEngine(
            services: [service],
            installedModelsProvider: { [] },
            source: .chatUI,
            activitySource: .agent
        )
        let parentTurn = UUID()
        // No request.turnId — exactly what AgentSubagentRunner sends.
        let request = inferenceRequest(model: model, stream: true)
        let stream = try await ChatExecutionContext.$currentAssistantTurnId.withValue(parentTurn) {
            try await engine.streamChat(request: request)
        }
        for try await _ in stream {}
        await settleInsights()

        let row = try #require(await MainActor.run { InsightsService.shared.logs.first { $0.model == model } })
        #expect(row.source == .agent)
        #expect(row.turnId == parentTurn)
        #expect(await hasInsightsLog(turnId: parentTurn))
    }

    @Test func explicitTurnIdWinsOverInheritedParentTurn() async throws {
        let model = "insights-turn-\(UUID().uuidString)"
        let service = FakeModelService(supportedModel: model)
        let engine = ChatEngine(services: [service], installedModelsProvider: { [] }, source: .chatUI)
        let ownTurn = UUID()
        var request = inferenceRequest(model: model, stream: false)
        request.turnId = ownTurn
        _ = try await ChatExecutionContext.$currentAssistantTurnId.withValue(UUID()) {
            try await engine.completeChat(request: request)
        }
        await settleInsights()
        let row = try #require(await MainActor.run { InsightsService.shared.logs.first { $0.model == model } })
        #expect(row.turnId == ownTurn)
        #expect(row.source == .chatUI)
    }

    /// `spawn_agent` runs the helper as a `ChatSession(source: .delegation)`
    /// whose engine is built with plain `source: .chatUI` (residency intent).
    /// The row must still read Agent and point back at the dispatching turn.
    @Test func delegatedSessionRowsAreAgentWithParentTurnDetail() async throws {
        let model = "insights-delegation-\(UUID().uuidString)"
        let service = FakeModelService(supportedModel: model)
        let engine = ChatEngine(services: [service], installedModelsProvider: { [] }, source: .chatUI)
        let parentTurn = UUID()
        let helperTurn = UUID()
        var request = inferenceRequest(model: model, stream: false)
        request.turnId = helperTurn
        _ = try await ChatExecutionContext.$currentSessionSource.withValue(.delegation) {
            try await ChatExecutionContext.$currentAssistantTurnId.withValue(parentTurn) {
                try await engine.completeChat(request: request)
            }
        }
        await settleInsights()
        let row = try #require(await MainActor.run { InsightsService.shared.logs.first { $0.model == model } })
        #expect(row.source == .agent)
        #expect(row.turnId == helperTurn)
        #expect(row.egress?.details["parent_turn_id"] == parentTurn.uuidString)
        #expect(row.locality == .local)
    }

    @Test func completeChat_excludesWarmupPrefillFromInsights() async throws {
        let model = "insights-complete-\(UUID().uuidString)"
        let service = FakeModelService(supportedModel: model)
        let engine = ChatEngine(
            services: [service],
            installedModelsProvider: { [] },
            source: .chatUI
        )
        let turnId = UUID()
        var request = inferenceRequest(model: model, stream: false)
        request.turnId = turnId
        request.warmupPrefill = true

        _ = try await engine.completeChat(request: request)
        await settleInsights()

        #expect(await hasInsightsLog(turnId: turnId) == false)
    }

    @Test func toolCallResponse_excludesWarmupPrefillFromInsights() async {
        let turnId = UUID()
        _ = ChatEngine.makeToolCallResponse(
            invocations: [
                ServiceToolInvocation(
                    toolName: "warmup_probe",
                    jsonArguments: #"{"value":"ignored"}"#
                )
            ],
            responseId: "chatcmpl-warmup",
            created: 1,
            effectiveModel: "insights-tool-\(UUID().uuidString)",
            inputTokens: 10,
            startTime: Date(),
            inferenceSource: .chatUI,
            temperature: 0,
            maxTokens: 1,
            turnId: turnId,
            warmupPrefill: true
        )
        await settleInsights()

        #expect(await hasInsightsLog(turnId: turnId) == false)
    }

    @Test func chatCompletionRequest_decodesReasoningEffortAndEnableThinking() throws {
        let data = Data(
            """
            {
              "model": "JANGQ-AI/Hy3-preview-JANGTQ",
              "messages": [{"role":"user","content":"hi"}],
              "reasoning_effort": "high",
              "enable_thinking": true
            }
            """.utf8
        )

        let request = try JSONDecoder().decode(ChatCompletionRequest.self, from: data)
        #expect(request.reasoning_effort == "high")
        #expect(request.enable_thinking == true)
    }

    @Test func openResponsesRequest_threadsReasoningEffortIntoChatRequest() throws {
        let data = Data(
            """
            {
              "model": "JANGQ-AI/Hy3-preview-JANGTQ",
              "input": "hi",
              "reasoning": {"effort": "low"}
            }
            """.utf8
        )

        let request = try JSONDecoder().decode(OpenResponsesRequest.self, from: data)
        let chat = request.toChatCompletionRequest()

        #expect(chat.reasoning_effort == "low")
        #expect(chat.model == "JANGQ-AI/Hy3-preview-JANGTQ")
    }

    @Test func openResponsesRequest_preservesInputImageIntoChatRequest() throws {
        let image = "data:image/png;base64,AAAA"
        let data = Data(
            """
            {
              "model": "zaya1-vl-8b-mxfp4",
              "input": [
                {
                  "type": "message",
                  "role": "user",
                  "content": [
                    {"type": "input_text", "text": "Describe this image."},
                    {"type": "input_image", "image_url": "\(image)", "detail": "low"}
                  ]
                }
              ]
            }
            """.utf8
        )

        let request = try JSONDecoder().decode(OpenResponsesRequest.self, from: data)
        let chat = request.toChatCompletionRequest()

        #expect(chat.messages.count == 1)
        #expect(chat.messages[0].content == "Describe this image.")
        #expect(chat.messages[0].imageUrls == [image])
    }

    @Test func openResponsesRequest_preservesLiteralUTF8TextIntoChatRequest() throws {
        let data = Data(
            """
            {
              "model": "zaya1-8b-mxfp4",
              "input": [
                {
                  "type": "message",
                  "role": "user",
                  "content": "Write exactly this UTF-8 string and nothing else: café 東京 🚀"
                }
              ]
            }
            """.utf8
        )

        let request = try JSONDecoder().decode(OpenResponsesRequest.self, from: data)
        let chat = request.toChatCompletionRequest()

        #expect(chat.messages.count == 1)
        #expect(
            chat.messages[0].content
                == "Write exactly this UTF-8 string and nothing else: café 東京 🚀"
        )
    }

    @Test func openResponsesResponse_populatesTopLevelOutputText() throws {
        let chat = ChatCompletionResponse(
            id: "chatcmpl-test",
            created: 1,
            model: "fake",
            choices: [
                ChatChoice(
                    index: 0,
                    message: ChatMessage(role: "assistant", content: "responses-api-ok"),
                    finish_reason: "stop"
                )
            ],
            usage: Usage(prompt_tokens: 2, completion_tokens: 3, total_tokens: 5),
            system_fingerprint: nil
        )

        let response = chat.toOpenResponsesResponse(responseId: "resp-test")

        #expect(response.output_text == "responses-api-ok")
    }

    @Test func streamResponseBody_doesNotEscapeToolArgumentSlashes() throws {
        let body = try #require(
            ChatEngine.streamResponseBody(
                accumulated: "",
                toolInvocation: (
                    name: "file_read",
                    args: #"{"path":"/Users/eric/Desktop/testmandel/mandelbrot.py"}"#
                )
            )
        )

        #expect(body.contains(#"\/"#) == false)
        #expect(body.contains(#""path" : "/Users/eric/Desktop/testmandel/mandelbrot.py""#))
    }

    @Test func toolCallResponse_doesNotEscapeCanonicalArgumentSlashes() throws {
        let response = ChatEngine.makeToolCallResponse(
            invocations: [
                ServiceToolInvocation(
                    toolName: "file_read",
                    jsonArguments: #"{"path":"/Users/eric/Desktop/testmandel/mandelbrot.py"}"#
                )
            ],
            responseId: "chatcmpl-test",
            created: 1,
            effectiveModel: "fake",
            inputTokens: 10,
            startTime: Date(timeIntervalSince1970: 1),
            inferenceSource: .httpAPI,
            temperature: nil,
            maxTokens: 128
        )

        let args = try #require(response.choices.first?.message.tool_calls?.first?.function.arguments)
        #expect(args.contains(#"\/"#) == false)
        #expect(args == #"{"path":"/Users/eric/Desktop/testmandel/mandelbrot.py"}"#)
    }

    /// Schema-invalid arguments must be preserved verbatim in the assistant's
    /// recorded tool call — never replaced with an `_error` sentinel. The
    /// sentinel destroyed the model's real arguments (blocking tool-level
    /// recovery) and, recorded into history, taught models to re-emit the
    /// error object as arguments on later calls. Execution-time enforcement
    /// lives in `ToolRegistry.preflight`.
    @Test func toolCallResponse_preservesSchemaInvalidArguments() throws {
        let tool = Tool(
            type: "function",
            function: ToolFunction(
                name: "line_count",
                description: "Count newline-separated lines in a local text file.",
                parameters: .object([
                    "type": .string("object"),
                    "properties": .object([
                        "path": .object(["type": .string("string")])
                    ]),
                    "required": .array([.string("path")]),
                    "additionalProperties": .bool(false),
                ])
            )
        )

        let response = ChatEngine.makeToolCallResponse(
            invocations: [
                ServiceToolInvocation(
                    toolName: "line_count",
                    // `bogus` violates `additionalProperties: false` and has
                    // no coercion rescue (unlike e.g. `file` → `path`).
                    jsonArguments: #"{"path":"notes.txt","bogus":"kept"}"#
                )
            ],
            responseId: "chatcmpl-test",
            created: 1,
            effectiveModel: "fake",
            inputTokens: 10,
            startTime: Date(timeIntervalSince1970: 1),
            inferenceSource: .httpAPI,
            temperature: nil,
            maxTokens: 128,
            tools: [tool]
        )

        let args = try #require(response.choices.first?.message.tool_calls?.first?.function.arguments)
        let data = try #require(args.data(using: .utf8))
        let object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])

        #expect(object["_error"] == nil)
        #expect(object["path"] as? String == "notes.txt")
        #expect(object["bogus"] as? String == "kept")
    }

    @Test func singleToolRequiredChoiceDispatchesAsNamedFunction() throws {
        let tool = Tool(
            type: "function",
            function: ToolFunction(
                name: "line_count",
                description: "Count newline-separated lines.",
                parameters: .object([
                    "type": .string("object"),
                    "properties": .object([
                        "text": .object(["type": .string("string")])
                    ]),
                    "required": .array([.string("text")]),
                ])
            )
        )

        let resolved = ChatEngine.localToolChoiceForDispatch(.required, tools: [tool])

        guard case .function(let target) = resolved else {
            Issue.record("single required tool should dispatch as a named function selector")
            return
        }
        #expect(target.function.name == "line_count")
    }

    @Test func multiToolRequiredChoiceStaysRequired() throws {
        let first = Tool(
            type: "function",
            function: ToolFunction(name: "line_count", description: nil, parameters: nil)
        )
        let second = Tool(
            type: "function",
            function: ToolFunction(name: "file_read", description: nil, parameters: nil)
        )

        let resolved = ChatEngine.localToolChoiceForDispatch(.required, tools: [first, second])

        guard case .required = resolved else {
            Issue.record("multi-tool required choice must remain required")
            return
        }
    }

    @Test func streamChat_yields_deltas_success() async throws {
        let svc = FakeModelService(deltas: ["a", "b", "c"])
        let engine = ChatEngine(services: [svc], installedModelsProvider: { [] })
        let req = ChatCompletionRequest(
            model: "fake",
            messages: [ChatMessage(role: "user", content: "hi")],
            temperature: 0.5,
            max_tokens: 16,
            stream: true,
            top_p: nil,
            frequency_penalty: nil,
            presence_penalty: nil,
            stop: nil,
            n: nil,
            tools: nil,
            tool_choice: nil,
            session_id: nil
        )
        let stream = try await engine.streamChat(request: req)
        var out = ""
        for try await d in stream { out += d }
        #expect(out == "abc")
    }

    @Test("consumer teardown preserves a completed runtime drain")
    func completedStreamTeardownDoesNotCancelProducer() {
        #expect(
            !ChatEngine.shouldCancelProducerOnConsumerCancellation(
                terminalStatsObserved: true
            )
        )
    }

    @Test("pre-terminal consumer teardown still cancels inference")
    func preTerminalStreamTeardownCancelsProducer() {
        #expect(
            ChatEngine.shouldCancelProducerOnConsumerCancellation(
                terminalStatsObserved: false
            )
        )
    }

    @Test func streamChat_preserves_reasoning_sentinel_for_endpoint_routing() async throws {
        let reasoning = StreamingReasoningHint.encode("private chain")
        let svc = FakeModelService(deltas: [reasoning, "visible"])
        let engine = ChatEngine(services: [svc], installedModelsProvider: { [] })
        let req = ChatCompletionRequest(
            model: "fake",
            messages: [ChatMessage(role: "user", content: "hi")],
            temperature: 0.5,
            max_tokens: 16,
            stream: true,
            top_p: nil,
            frequency_penalty: nil,
            presence_penalty: nil,
            stop: nil,
            n: nil,
            tools: nil,
            tool_choice: nil,
            session_id: nil
        )

        let stream = try await engine.streamChat(request: req)
        var deltas: [String] = []
        for try await delta in stream { deltas.append(delta) }

        #expect(deltas == [reasoning, "visible"])
        #expect(StreamingReasoningHint.decode(deltas[0]) == "private chain")
    }

    @Test func completeChat_returns_choice_success() async throws {
        let svc = FakeModelService()
        let engine = ChatEngine(services: [svc], installedModelsProvider: { [] })
        let req = ChatCompletionRequest(
            model: "fake",
            messages: [ChatMessage(role: "user", content: "hi")],
            temperature: 0.5,
            max_tokens: 32,
            stream: false,
            top_p: nil,
            frequency_penalty: nil,
            presence_penalty: nil,
            stop: nil,
            n: nil,
            tools: nil,
            tool_choice: nil,
            session_id: nil
        )
        let resp = try await engine.completeChat(request: req)
        #expect(resp.id.hasPrefix("chatcmpl-"))
        #expect(resp.model == "fake")
        #expect(resp.choices.count == 1)
        #expect(resp.choices.first?.finish_reason == "stop")
        #expect(resp.choices.first?.message.content == "hello")
    }

    @Test func completeChat_preservesReasoningContentForPlainNonStreamingCompletion() async throws {
        let svc = FakeModelService(
            deltas: [
                StreamingReasoningHint.encode("first thought. "),
                StreamingReasoningHint.encode("second thought."),
                "visible answer",
            ]
        )
        let engine = ChatEngine(services: [svc], installedModelsProvider: { [] })
        let req = ChatCompletionRequest(
            model: "fake",
            messages: [ChatMessage(role: "user", content: "hi")],
            temperature: nil,
            max_tokens: 32,
            stream: false,
            top_p: nil,
            frequency_penalty: nil,
            presence_penalty: nil,
            stop: nil,
            n: nil,
            tools: nil,
            tool_choice: nil,
            session_id: nil
        )

        let resp = try await engine.completeChat(request: req)

        #expect(resp.choices.first?.message.content == "visible answer")
        #expect(resp.choices.first?.message.reasoning_content == "first thought. second thought.")
    }

    @Test func completeChat_usesStreamingStatsForPlainNonStreamingCompletion() async throws {
        let svc = FakeModelService(
            deltas: [
                StreamingInputTokenHint.encode(257),
                "partial answer",
                StreamingStatsHint.encode(
                    tokenCount: 180,
                    tokensPerSecond: 52.5,
                    stopReason: "length",
                    inputTokenCount: 263
                ),
            ]
        )
        let engine = ChatEngine(services: [svc], installedModelsProvider: { [] })
        let req = ChatCompletionRequest(
            model: "fake",
            messages: [ChatMessage(role: "user", content: "hi")],
            temperature: 0.5,
            max_tokens: 32,
            stream: false,
            top_p: nil,
            frequency_penalty: nil,
            presence_penalty: nil,
            stop: nil,
            n: nil,
            tools: nil,
            tool_choice: nil,
            session_id: nil
        )

        let resp = try await engine.completeChat(request: req)

        #expect(resp.choices.first?.message.content == "partial answer")
        #expect(resp.choices.first?.finish_reason == "length")
        #expect(resp.usage.prompt_tokens == 263)
        #expect(resp.usage.completion_tokens == 180)
        #expect(resp.usage.total_tokens == resp.usage.prompt_tokens + 180)
        #expect(resp.usage.tokens_per_second == 52.5)
    }

    @Test func completeChat_omittedMaxTokensPreservesModelDefaultContract() async throws {
        actor Capture {
            var params: GenerationParameters?
            func set(_ params: GenerationParameters) { self.params = params }
        }
        struct CaptureService: ModelService {
            let capture: Capture
            var id: String { "fake" }
            func isAvailable() -> Bool { true }
            func handles(requestedModel: String?) -> Bool { requestedModel == "fake" }
            func generateOneShot(
                messages: [ChatMessage],
                parameters: GenerationParameters,
                requestedModel: String?
            ) async throws -> String {
                await capture.set(parameters)
                return "ok"
            }
            func streamDeltas(
                messages: [ChatMessage],
                parameters: GenerationParameters,
                requestedModel: String?,
                stopSequences: [String]
            ) async throws -> AsyncThrowingStream<String, Error> {
                await capture.set(parameters)
                return AsyncThrowingStream { continuation in
                    continuation.yield("ok")
                    continuation.finish()
                }
            }
        }

        let capture = Capture()
        let engine = ChatEngine(services: [CaptureService(capture: capture)], installedModelsProvider: { [] })
        let req = ChatCompletionRequest(
            model: "fake",
            messages: [ChatMessage(role: "user", content: "hi")],
            temperature: nil,
            max_tokens: nil,
            stream: false,
            top_p: nil,
            frequency_penalty: nil,
            presence_penalty: nil,
            stop: nil,
            n: nil,
            tools: nil,
            tool_choice: nil,
            session_id: nil
        )

        _ = try await engine.completeChat(request: req)
        let params = await capture.params
        #expect(params?.maxTokens == 16_384)
        #expect(params?.maxTokensExplicit == false)
        #expect(params?.implicitOutputFillsContext == true)
        #expect(params?.admissionOutputTokensAreImplicit == false)

        var childJSON = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(req)) as? [String: Any])
        childJSON["max_tokens"] = 8192
        var child = try JSONDecoder().decode(
            ChatCompletionRequest.self, from: JSONSerialization.data(withJSONObject: childJSON))
        child.admissionPositionLimit = 8192
        child.admissionOutputTokensAreImplicit = true
        _ = try await engine.completeChat(request: child)
        let childParams = try #require(await capture.params)
        #expect(childParams.maxTokens == 8192)
        #expect(childParams.maxTokensExplicit) // Keep the contract ceiling during default resolution.
        #expect(!childParams.implicitOutputFillsContext)
        #expect(childParams.admissionOutputTokensAreImplicit)
        #expect(try AdmissionPositionLimit.resolveOutputTokens(
            promptTokens: 1788, outputTokens: childParams.maxTokens, limit: 8192,
            isExplicit: childParams.maxTokensExplicit && !childParams.admissionOutputTokensAreImplicit
        ) == 6404)

        // Internal provenance cannot be supplied by an API caller or leak to a provider.
        let encoded = try JSONEncoder().encode(child)
        let decoded = try JSONDecoder().decode(ChatCompletionRequest.self, from: encoded)
        #expect(!decoded.admissionOutputTokensAreImplicit)
        child.admissionOutputTokensAreImplicit = false
        _ = try await engine.completeChat(request: child)
        let explicit = try #require(await capture.params)
        #expect(throws: AdmissionPositionLimit.self) {
            try AdmissionPositionLimit.resolveOutputTokens(
                promptTokens: 1788, outputTokens: explicit.maxTokens, limit: 8192,
                isExplicit: explicit.maxTokensExplicit && !explicit.admissionOutputTokensAreImplicit)
        }
    }

    @Test func completeChat_routesLocalModelWithoutFetchingRemoteServices() async throws {
        actor RemoteProbe {
            private(set) var called = false

            func services() -> [ModelService] {
                called = true
                return []
            }
        }

        let probe = RemoteProbe()
        let svc = FakeModelService()
        let engine = ChatEngine(
            services: [svc],
            installedModelsProvider: { [] },
            remoteServicesProvider: { await probe.services() }
        )
        let req = ChatCompletionRequest(
            model: "fake",
            messages: [ChatMessage(role: "user", content: "hi")],
            temperature: 0.5,
            max_tokens: 32,
            stream: false,
            top_p: nil,
            frequency_penalty: nil,
            presence_penalty: nil,
            stop: nil,
            n: nil,
            tools: nil,
            tool_choice: nil,
            session_id: nil
        )

        let resp = try await engine.completeChat(request: req)

        #expect(resp.choices.first?.message.content == "hello")
        #expect(await probe.called == false)
    }

    @Test func completeChat_threadsOpenAIReasoningFieldsIntoModelOptions() async throws {
        actor Capture {
            var params: GenerationParameters?
            func set(_ params: GenerationParameters) { self.params = params }
        }
        struct CaptureService: ModelService {
            let capture: Capture
            var id: String { "hy3" }
            func isAvailable() -> Bool { true }
            func handles(requestedModel: String?) -> Bool { requestedModel == "hy3" }
            func generateOneShot(
                messages: [ChatMessage],
                parameters: GenerationParameters,
                requestedModel: String?
            ) async throws -> String {
                await capture.set(parameters)
                return "ok"
            }
            func streamDeltas(
                messages: [ChatMessage],
                parameters: GenerationParameters,
                requestedModel: String?,
                stopSequences: [String]
            ) async throws -> AsyncThrowingStream<String, Error> {
                await capture.set(parameters)
                return AsyncThrowingStream { continuation in
                    continuation.yield("ok")
                    continuation.finish()
                }
            }
        }

        let capture = Capture()
        let engine = ChatEngine(services: [CaptureService(capture: capture)], installedModelsProvider: { [] })
        var req = ChatCompletionRequest(
            model: "hy3",
            messages: [ChatMessage(role: "user", content: "hi")],
            temperature: 0.5,
            max_tokens: 32,
            stream: false,
            top_p: nil,
            frequency_penalty: nil,
            presence_penalty: nil,
            stop: nil,
            n: nil,
            tools: nil,
            tool_choice: nil,
            session_id: nil
        )
        req.enable_thinking = true
        req.reasoning_effort = "high"

        _ = try await engine.completeChat(request: req)
        let params = await capture.params
        #expect(params?.modelOptions["reasoningEffort"]?.stringValue == "high")
        #expect(
            params?.modelOptions["disableThinking"] == nil,
            "Hy3 uses reasoningEffort; the generic disableThinking bool must not survive and create a second, contradictory cache-scope signal"
        )
    }

    @Test func completeChat_keepsBareAPIRequestsFreeOfHiddenThinkingDefaults() async throws {
        actor Capture {
            var params: GenerationParameters?
            func set(_ params: GenerationParameters) { self.params = params }
        }
        struct CaptureService: ModelService {
            let capture: Capture
            var id: String { "qwen" }
            func isAvailable() -> Bool { true }
            func handles(requestedModel: String?) -> Bool {
                requestedModel == "qwen3.6-27b-mxfp4-mtp"
                    || requestedModel == "gemma-4-26b-a4b-it-jang_4m-crack"
            }
            func generateOneShot(
                messages: [ChatMessage],
                parameters: GenerationParameters,
                requestedModel: String?
            ) async throws -> String {
                await capture.set(parameters)
                return "ok"
            }
            func streamDeltas(
                messages: [ChatMessage],
                parameters: GenerationParameters,
                requestedModel: String?,
                stopSequences: [String]
            ) async throws -> AsyncThrowingStream<String, Error> {
                await capture.set(parameters)
                return AsyncThrowingStream { continuation in
                    continuation.yield("ok")
                    continuation.finish()
                }
            }
        }

        let capture = Capture()
        let engine = ChatEngine(services: [CaptureService(capture: capture)], installedModelsProvider: { [] })
        let req = ChatCompletionRequest(
            model: "qwen3.6-27b-mxfp4-mtp",
            messages: [ChatMessage(role: "user", content: "hi")],
            temperature: nil,
            max_tokens: 32,
            stream: false,
            top_p: nil,
            frequency_penalty: nil,
            presence_penalty: nil,
            stop: nil,
            n: nil,
            tools: nil,
            tool_choice: nil,
            session_id: nil
        )

        _ = try await engine.completeChat(request: req)
        let params = await capture.params
        #expect(
            params?.modelOptions["disableThinking"] == nil,
            "Bare HTTP/API Qwen requests must not receive hidden thinking overrides; omitted enable_thinking should leave the model/template default intact."
        )

        var explicitThinking = req
        explicitThinking.enable_thinking = true
        _ = try await engine.completeChat(request: explicitThinking)
        let explicitParams = await capture.params
        #expect(
            explicitParams?.modelOptions["disableThinking"]?.boolValue == false,
            "Explicit API enable_thinking=true must override the profile default; the default is not a hidden thinking clamp."
        )

        let gemmaReq = ChatCompletionRequest(
            model: "gemma-4-26b-a4b-it-jang_4m-crack",
            messages: [ChatMessage(role: "user", content: "hi")],
            temperature: nil,
            max_tokens: 32,
            stream: false,
            top_p: nil,
            frequency_penalty: nil,
            presence_penalty: nil,
            stop: nil,
            n: nil,
            tools: nil,
            tool_choice: nil,
            session_id: nil
        )

        _ = try await engine.completeChat(request: gemmaReq)
        let gemmaParams = await capture.params
        #expect(
            gemmaParams?.modelOptions["disableThinking"] == nil,
            "Bare HTTP/API Gemma-4 requests must not default thinking off as a hidden repair; omitted enable_thinking should leave the model/template default intact."
        )

        var gemmaExplicitThinking = gemmaReq
        gemmaExplicitThinking.enable_thinking = true
        _ = try await engine.completeChat(request: gemmaExplicitThinking)
        let gemmaExplicitParams = await capture.params
        #expect(
            gemmaExplicitParams?.modelOptions["disableThinking"]?.boolValue == false,
            "Explicit API enable_thinking=true must still opt Gemma-4 into thinking."
        )
    }

    @Test func completeChat_usesMaxCompletionTokensAlias() async throws {
        actor Capture {
            var params: GenerationParameters?
            func set(_ params: GenerationParameters) { self.params = params }
        }
        struct CaptureService: ModelService {
            let capture: Capture
            var id: String { "fake" }
            func isAvailable() -> Bool { true }
            func handles(requestedModel: String?) -> Bool { requestedModel == "fake" }
            func generateOneShot(
                messages: [ChatMessage],
                parameters: GenerationParameters,
                requestedModel: String?
            ) async throws -> String {
                await capture.set(parameters)
                return "ok"
            }
            func streamDeltas(
                messages: [ChatMessage],
                parameters: GenerationParameters,
                requestedModel: String?,
                stopSequences: [String]
            ) async throws -> AsyncThrowingStream<String, Error> {
                await capture.set(parameters)
                return AsyncThrowingStream { continuation in
                    continuation.yield("ok")
                    continuation.finish()
                }
            }
        }

        let capture = Capture()
        let engine = ChatEngine(services: [CaptureService(capture: capture)], installedModelsProvider: { [] })
        var req = ChatCompletionRequest(
            model: "fake",
            messages: [ChatMessage(role: "user", content: "hi")],
            temperature: nil,
            max_tokens: nil,
            stream: false,
            top_p: nil,
            frequency_penalty: nil,
            presence_penalty: nil,
            stop: nil,
            n: nil,
            tools: nil,
            tool_choice: nil,
            session_id: nil
        )
        req.max_completion_tokens = 24

        _ = try await engine.completeChat(request: req)
        let params = await capture.params
        #expect(params?.maxTokens == 24)
        #expect(params?.maxTokensExplicit == true)
    }

    @Test func chatCompletionRequest_withModelPreservesMaxCompletionTokensAlias() {
        var req = ChatCompletionRequest(
            model: "fake",
            messages: [ChatMessage(role: "user", content: "hi")],
            temperature: nil,
            max_tokens: nil,
            stream: false,
            top_p: nil,
            frequency_penalty: nil,
            presence_penalty: nil,
            stop: nil,
            n: nil,
            tools: nil,
            tool_choice: nil,
            session_id: nil
        )
        req.max_completion_tokens = 48

        let routed = req.withModel("provider/fake")

        #expect(routed.max_completion_tokens == 48)
        #expect(routed.resolvedMaxTokens == 48)
    }

    @Test func completeChat_mapsHy3LegacyThinkingBoolToReasoningEffort() async throws {
        actor Capture {
            var params: GenerationParameters?
            func set(_ params: GenerationParameters) { self.params = params }
        }
        struct CaptureService: ModelService {
            let capture: Capture
            var id: String { "hy3" }
            func isAvailable() -> Bool { true }
            func handles(requestedModel: String?) -> Bool { requestedModel == "hy3" }
            func generateOneShot(
                messages: [ChatMessage],
                parameters: GenerationParameters,
                requestedModel: String?
            ) async throws -> String {
                await capture.set(parameters)
                return "ok"
            }
            func streamDeltas(
                messages: [ChatMessage],
                parameters: GenerationParameters,
                requestedModel: String?,
                stopSequences: [String]
            ) async throws -> AsyncThrowingStream<String, Error> {
                await capture.set(parameters)
                return AsyncThrowingStream { continuation in
                    continuation.yield("ok")
                    continuation.finish()
                }
            }
        }

        let capture = Capture()
        let engine = ChatEngine(services: [CaptureService(capture: capture)], installedModelsProvider: { [] })
        var req = ChatCompletionRequest(
            model: "hy3",
            messages: [ChatMessage(role: "user", content: "hi")],
            temperature: 0.5,
            max_tokens: 32,
            stream: false,
            top_p: nil,
            frequency_penalty: nil,
            presence_penalty: nil,
            stop: nil,
            n: nil,
            tools: nil,
            tool_choice: nil,
            session_id: nil
        )
        req.enable_thinking = false

        _ = try await engine.completeChat(request: req)
        let params = await capture.params
        #expect(params?.modelOptions["reasoningEffort"]?.stringValue == "no_think")
        #expect(params?.modelOptions["disableThinking"] == nil)
    }

    @Test func streamChat_threadsGenericReasoningFieldsAndStopsIntoModelService() async throws {
        actor Capture {
            var params: GenerationParameters?
            var stopSequences: [String]?
            func set(_ params: GenerationParameters, stopSequences: [String]) {
                self.params = params
                self.stopSequences = stopSequences
            }
        }
        struct CaptureService: ModelService {
            let capture: Capture
            var id: String { "fake" }
            func isAvailable() -> Bool { true }
            func handles(requestedModel: String?) -> Bool { requestedModel == "fake" }
            func generateOneShot(
                messages: [ChatMessage],
                parameters: GenerationParameters,
                requestedModel: String?
            ) async throws -> String {
                await capture.set(parameters, stopSequences: [])
                return "ok"
            }
            func streamDeltas(
                messages: [ChatMessage],
                parameters: GenerationParameters,
                requestedModel: String?,
                stopSequences: [String]
            ) async throws -> AsyncThrowingStream<String, Error> {
                await capture.set(parameters, stopSequences: stopSequences)
                return AsyncThrowingStream { continuation in
                    continuation.yield("ok")
                    continuation.finish()
                }
            }
        }

        let capture = Capture()
        let engine = ChatEngine(services: [CaptureService(capture: capture)], installedModelsProvider: { [] })
        var req = ChatCompletionRequest(
            model: "fake",
            messages: [ChatMessage(role: "user", content: "hi")],
            temperature: 0.2,
            max_tokens: 32,
            stream: true,
            top_p: nil,
            frequency_penalty: nil,
            presence_penalty: nil,
            stop: ["</final>"],
            n: nil,
            tools: nil,
            tool_choice: nil,
            session_id: nil
        )
        req.enable_thinking = false
        req.reasoning_effort = "high"
        req.modelOptions = ["customFlag": .string("kept")]

        let stream = try await engine.streamChat(request: req)
        var text = ""
        for try await delta in stream { text += delta }

        let params = await capture.params
        let stopSequences = await capture.stopSequences
        #expect(text == "ok")
        #expect(stopSequences == ["</final>"])
        #expect(params?.modelOptions["disableThinking"]?.boolValue == true)
        #expect(params?.modelOptions["reasoningEffort"]?.stringValue == "high")
        #expect(params?.modelOptions["customFlag"]?.stringValue == "kept")
    }

    @Test func completeChat_threadsStopSequencesIntoPlainModelServicePath() async throws {
        actor Capture {
            var generated = false
            var stopSequences: [String]?
            func markGenerated() { generated = true }
            func setStops(_ stopSequences: [String]) { self.stopSequences = stopSequences }
        }
        struct CaptureService: ModelService {
            let capture: Capture
            var id: String { "fake" }
            func isAvailable() -> Bool { true }
            func handles(requestedModel: String?) -> Bool { requestedModel == "fake" }
            func generateOneShot(
                messages: [ChatMessage],
                parameters: GenerationParameters,
                requestedModel: String?
            ) async throws -> String {
                await capture.markGenerated()
                return "should-not-use-single-shot"
            }
            func streamDeltas(
                messages: [ChatMessage],
                parameters: GenerationParameters,
                requestedModel: String?,
                stopSequences: [String]
            ) async throws -> AsyncThrowingStream<String, Error> {
                await capture.setStops(stopSequences)
                return AsyncThrowingStream { continuation in
                    continuation.yield("alpha beta ")
                    continuation.finish()
                }
            }
        }

        let capture = Capture()
        let engine = ChatEngine(services: [CaptureService(capture: capture)], installedModelsProvider: { [] })
        let req = ChatCompletionRequest(
            model: "fake",
            messages: [ChatMessage(role: "user", content: "hi")],
            temperature: nil,
            max_tokens: 32,
            stream: false,
            top_p: nil,
            frequency_penalty: nil,
            presence_penalty: nil,
            stop: ["gamma"],
            n: nil,
            tools: nil,
            tool_choice: nil,
            session_id: nil
        )

        let resp = try await engine.completeChat(request: req)

        #expect(resp.choices.first?.message.content == "alpha beta ")
        #expect(await capture.generated == false)
        #expect(await capture.stopSequences == ["gamma"])
    }

    @Test func completeChat_returns_tool_calls_when_tool_invoked() async throws {
        // Tool-capable fake that throws ServiceToolInvocation when tools are present
        struct FakeToolService: ToolCapableService {
            var id: String { "fake" }
            func isAvailable() -> Bool { true }
            func handles(requestedModel: String?) -> Bool { (requestedModel ?? "") == "fake" }
            func streamDeltas(
                messages: [ChatMessage],
                parameters: GenerationParameters,
                requestedModel: String?,
                stopSequences: [String]
            ) async throws -> AsyncThrowingStream<String, Error> { AsyncThrowingStream { $0.finish() } }
            func generateOneShot(
                messages: [ChatMessage],
                parameters: GenerationParameters,
                requestedModel: String?
            ) async throws -> String { "" }
            func respondWithTools(
                messages: [ChatMessage],
                parameters: GenerationParameters,
                stopSequences: [String],
                tools: [Tool],
                toolChoice: ToolChoiceOption?,
                requestedModel: String?
            ) async throws -> String {
                throw ServiceToolInvocation(toolName: "get_weather", jsonArguments: "{\"city\":\"SF\",\"count\":\"7\"}")
            }
            func streamWithTools(
                messages: [ChatMessage],
                parameters: GenerationParameters,
                stopSequences: [String],
                tools: [Tool],
                toolChoice: ToolChoiceOption?,
                requestedModel: String?
            ) async throws -> AsyncThrowingStream<String, Error> {
                AsyncThrowingStream { continuation in
                    continuation.finish(
                        throwing: ServiceToolInvocation(
                            toolName: "get_weather",
                            jsonArguments: "{\"city\":\"SF\",\"count\":\"7\"}"
                        )
                    )
                }
            }
        }

        let engine = ChatEngine(services: [FakeToolService()], installedModelsProvider: { [] })
        let req = ChatCompletionRequest(
            model: "fake",
            messages: [ChatMessage(role: "user", content: "hi")],
            temperature: 0.5,
            max_tokens: 16,
            stream: false,
            top_p: nil,
            frequency_penalty: nil,
            presence_penalty: nil,
            stop: nil,
            n: nil,
            tools: [
                Tool(
                    type: "function",
                    function: ToolFunction(
                        name: "get_weather",
                        description: nil,
                        parameters: .object([
                            "type": .string("object"),
                            "properties": .object([
                                "city": .object(["type": .string("string")]),
                                "count": .object(["type": .string("integer")]),
                            ]),
                            "required": .array([.string("city"), .string("count")]),
                        ])
                    )
                )
            ],
            tool_choice: .auto,
            session_id: nil
        )
        let resp = try await engine.completeChat(request: req)
        #expect(resp.choices.first?.finish_reason == "tool_calls")
        let toolCalls = resp.choices.first?.message.tool_calls
        #expect(toolCalls?.first?.function.name == "get_weather")
        let arguments = try #require(toolCalls?.first?.function.arguments)
        let decoded = try #require(
            JSONSerialization.jsonObject(with: Data(arguments.utf8)) as? [String: Any]
        )
        #expect(decoded["city"] as? String == "SF")
        #expect(decoded["count"] as? Int == 7)
        let id = toolCalls?.first?.id ?? ""
        #expect(id.hasPrefix("call_"))
    }

    @Test func completeChat_preserves_tool_stream_length_finish_reason() async throws {
        struct FakeLengthToolService: ToolCapableService {
            var id: String { "fake" }
            func isAvailable() -> Bool { true }
            func handles(requestedModel: String?) -> Bool { (requestedModel ?? "") == "fake" }
            func streamDeltas(
                messages: [ChatMessage],
                parameters: GenerationParameters,
                requestedModel: String?,
                stopSequences: [String]
            ) async throws -> AsyncThrowingStream<String, Error> { AsyncThrowingStream { $0.finish() } }
            func generateOneShot(
                messages: [ChatMessage],
                parameters: GenerationParameters,
                requestedModel: String?
            ) async throws -> String { "" }
            func respondWithTools(
                messages: [ChatMessage],
                parameters: GenerationParameters,
                stopSequences: [String],
                tools: [Tool],
                toolChoice: ToolChoiceOption?,
                requestedModel: String?
            ) async throws -> String { "truncated" }
            func streamWithTools(
                messages: [ChatMessage],
                parameters: GenerationParameters,
                stopSequences: [String],
                tools: [Tool],
                toolChoice: ToolChoiceOption?,
                requestedModel: String?
            ) async throws -> AsyncThrowingStream<String, Error> {
                AsyncThrowingStream { continuation in
                    continuation.yield("truncated")
                    continuation.yield(
                        StreamingStatsHint.encode(
                            tokenCount: 8,
                            tokensPerSecond: 12.5,
                            stopReason: "length"
                        )
                    )
                    continuation.finish()
                }
            }
        }

        let engine = ChatEngine(services: [FakeLengthToolService()], installedModelsProvider: { [] })
        let req = ChatCompletionRequest(
            model: "fake",
            messages: [ChatMessage(role: "user", content: "hi")],
            temperature: 0,
            max_tokens: 8,
            stream: false,
            top_p: nil,
            frequency_penalty: nil,
            presence_penalty: nil,
            stop: nil,
            n: nil,
            tools: [
                Tool(
                    type: "function",
                    function: ToolFunction(name: "lookup", description: nil, parameters: .object([:]))
                )
            ],
            tool_choice: .auto,
            session_id: nil
        )
        let resp = try await engine.completeChat(request: req)
        #expect(resp.choices.first?.message.content == "truncated")
        #expect(resp.choices.first?.finish_reason == "length")
        #expect(resp.usage.tokens_per_second == 12.5)
    }

    @Test func completeChat_preservesReasoningContentForToolCapableNonStreamingCompletion() async throws {
        struct FakeReasoningToolService: ToolCapableService {
            var id: String { "fake" }
            func isAvailable() -> Bool { true }
            func handles(requestedModel: String?) -> Bool { (requestedModel ?? "") == "fake" }
            func streamDeltas(
                messages: [ChatMessage],
                parameters: GenerationParameters,
                requestedModel: String?,
                stopSequences: [String]
            ) async throws -> AsyncThrowingStream<String, Error> { AsyncThrowingStream { $0.finish() } }
            func generateOneShot(
                messages: [ChatMessage],
                parameters: GenerationParameters,
                requestedModel: String?
            ) async throws -> String { "" }
            func respondWithTools(
                messages: [ChatMessage],
                parameters: GenerationParameters,
                stopSequences: [String],
                tools: [Tool],
                toolChoice: ToolChoiceOption?,
                requestedModel: String?
            ) async throws -> String { "unused" }
            func streamWithTools(
                messages: [ChatMessage],
                parameters: GenerationParameters,
                stopSequences: [String],
                tools: [Tool],
                toolChoice: ToolChoiceOption?,
                requestedModel: String?
            ) async throws -> AsyncThrowingStream<String, Error> {
                AsyncThrowingStream { continuation in
                    continuation.yield(StreamingReasoningHint.encode("tool reasoning"))
                    continuation.yield("tool-visible answer")
                    continuation.finish()
                }
            }
        }

        let engine = ChatEngine(services: [FakeReasoningToolService()], installedModelsProvider: { [] })
        let req = ChatCompletionRequest(
            model: "fake",
            messages: [ChatMessage(role: "user", content: "hi")],
            temperature: nil,
            max_tokens: 32,
            stream: false,
            top_p: nil,
            frequency_penalty: nil,
            presence_penalty: nil,
            stop: nil,
            n: nil,
            tools: [
                Tool(
                    type: "function",
                    function: ToolFunction(name: "lookup", description: nil, parameters: .object([:]))
                )
            ],
            tool_choice: .auto,
            session_id: nil
        )

        let resp = try await engine.completeChat(request: req)

        #expect(resp.choices.first?.message.content == "tool-visible answer")
        #expect(resp.choices.first?.message.reasoning_content == "tool reasoning")
    }

    @Test func streamChat_throws_when_no_route() async throws {
        let engine = ChatEngine(services: [], installedModelsProvider: { [] })
        let req = ChatCompletionRequest(
            model: "unknown",
            messages: [ChatMessage(role: "user", content: "hi")],
            temperature: nil,
            max_tokens: nil,
            stream: true,
            top_p: nil,
            frequency_penalty: nil,
            presence_penalty: nil,
            stop: nil,
            n: nil,
            tools: nil,
            tool_choice: nil,
            session_id: nil
        )
        var threw = false
        do { _ = try await engine.streamChat(request: req) } catch { threw = true }
        #expect(threw)
    }

    @Test func completeChat_throws_when_no_route() async throws {
        let engine = ChatEngine(services: [], installedModelsProvider: { [] })
        let req = ChatCompletionRequest(
            model: "unknown",
            messages: [ChatMessage(role: "user", content: "hi")],
            temperature: nil,
            max_tokens: nil,
            stream: false,
            top_p: nil,
            frequency_penalty: nil,
            presence_penalty: nil,
            stop: nil,
            n: nil,
            tools: nil,
            tool_choice: nil,
            session_id: nil
        )
        var threw = false
        do { _ = try await engine.completeChat(request: req) } catch { threw = true }
        #expect(threw)
    }

    @Test func streamChat_throws_when_service_not_throwing_streaming() async throws {
        let svc = FakeModelService()
        let engine = ChatEngine(services: [svc], installedModelsProvider: { [] })
        let req = ChatCompletionRequest(
            model: "plain",
            messages: [ChatMessage(role: "user", content: "hi")],
            temperature: nil,
            max_tokens: nil,
            stream: true,
            top_p: nil,
            frequency_penalty: nil,
            presence_penalty: nil,
            stop: nil,
            n: nil,
            tools: nil,
            tool_choice: nil,
            session_id: nil
        )
        var threw = false
        do { _ = try await engine.streamChat(request: req) } catch { threw = true }
        #expect(threw)
    }
}
