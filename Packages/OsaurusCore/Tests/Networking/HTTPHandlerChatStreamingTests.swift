//
//  HTTPHandlerChatStreamingTests.swift
//  osaurusTests
//

import Foundation
import NIOCore
import NIOHTTP1
import NIOPosix
import Testing

@testable import OsaurusCore

fileprivate extension URLRequest {
    mutating func disablePersistenceForTests() {
        setValue("false", forHTTPHeaderField: "X-Persist")
    }
}

struct HTTPHandlerChatStreamingTests {

    @Test func activityLoggingPreservesReportedCountsWithoutChangingWireSchema() async throws {
        let model = "provenance-http-sse-\(UUID().uuidString)"
        let engine = MockChatEngine(deltas: [StreamingInputTokenHint.encode(12), "hello",
            StreamingStatsHint.encode(tokenCount: 2, tokensPerSecond: 3, inputTokenCount: 12)],
            completeText: "hello", model: model)
        let server = try await startChatStreamingTestServer(with: engine)
        defer { Task { await server.shutdown() } }
        var request = URLRequest(url: URL(string: "http://\(server.host):\(server.port)/chat/completions")!)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.authenticate()
        request.disablePersistenceForTests()
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "model": model, "messages": [["role": "user", "content": "fixture request"]],
            "stream": true, "stream_options": ["include_usage": true],
        ])
        let (data, response) = try await URLSession.shared.data(for: request)
        #expect((response as? HTTPURLResponse)?.statusCode == 200)
        #expect(!String(decoding: data, as: UTF8.self).contains("inputTokenSource"))
        #expect(!String(decoding: data, as: UTF8.self).contains("outputTokenSource"))
        for _ in 0..<200 {
            if let row = await MainActor.run(body: { InsightsService.shared.logs.first { $0.model == model } }) {
                #expect(row.inputTokens == 12)
                #expect(row.outputTokens == 2)
                #expect(row.inputTokenSource == .reported)
                #expect(row.outputTokenSource == .reported)
                return
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        Issue.record("No HTTP activity row for the completed fixture request")
    }

    @MainActor
    @Test(arguments: [true, false], [
        (reason: "stop", inputTokens: 7),
        (reason: "stop", inputTokens: nil),
        (reason: "length", inputTokens: 7),
    ] as [(reason: String, inputTokens: Int?)])
    func agentRunRelaysFinalRuntimeUsageOnlyWhenRequested(
        includeUsage: Bool, terminal: (reason: String, inputTokens: Int?)
    ) async throws {
        let stopReason = terminal.reason
        try await SandboxTestLock.runWithStoragePaths {
            let agent = Agent(name: "Runtime usage fixture", defaultModel: "fake",
                              toolsEnabled: false, memoryEnabled: false)
            AgentManager.shared.add(agent)
            defer { AgentStore.delete(id: agent.id); AgentManager.shared.refresh() }
            let engine = MockChatEngine(deltas: [
                StreamingInputTokenHint.encode(257),
                "red",
                StreamingStatsHint.encode(tokenCount: 20, tokensPerSecond: 10),
                StreamingStatsHint.encode(tokenCount: 40, tokensPerSecond: 20,
                                          stopReason: stopReason, inputTokenCount: terminal.inputTokens),
            ], completeText: "", model: "fake")
            let server = try await startChatStreamingTestServer(with: engine, trustLoopback: true)
            defer { Task { await server.shutdown() } }
            var request = URLRequest(url: URL(string:
                "http://\(server.host):\(server.port)/agents/\(agent.id.uuidString)/run")!)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.authenticate()
            request.disablePersistenceForTests()
            request.httpBody = try JSONSerialization.data(withJSONObject: [
                "model": "fake", "messages": [["role": "user", "content": "Describe the image"]],
                "stream": true, "stream_options": ["include_usage": includeUsage],
            ])
            let (data, response) = try await URLSession.shared.data(for: request)
            #expect((response as? HTTPURLResponse)?.statusCode == 200)
            #expect(!String(decoding: data, as: UTF8.self).contains("\u{FFFE}"))
            let payloads = String(decoding: data, as: UTF8.self).components(separatedBy: .newlines)
                .filter { $0.hasPrefix("data: ") }.map { String($0.dropFirst(6)) }
            #expect(payloads.last == "[DONE]")
            let chunks = payloads.compactMap {
                (try? JSONSerialization.jsonObject(with: Data($0.utf8))) as? [String: Any]
            }
            let usage = chunks.compactMap { $0["usage"] as? [String: Any] }
            #expect(usage.count == (includeUsage && stopReason == "stop" ? 1 : 0))
            if stopReason == "length" {
                #expect(chunks.contains { $0["error"] != nil })
                #expect(!String(decoding: data, as: UTF8.self).contains("\"finish_reason\":\"stop\""))
            } else if includeUsage {
                #expect(usage.first?["completion_tokens"] as? Int == 40)
                #expect(usage.first?["prompt_tokens"] as? Int == (terminal.inputTokens ?? 257))
                #expect(usage.first?["tokens_per_second"] as? Double == 20)
            }
        }
    }

    /// A locked agent refuses a different `model` and runs its own when the
    /// request names it or omits it.
    @MainActor
    @Test(arguments: [("other-model", false), ("fake", true), ("", true)])
    func agentRun_lockedAgentRefusesADifferentModel(requested: String, runs: Bool) async throws {
        try await SandboxTestLock.runWithStoragePaths {
            let agent = Agent(name: "Locked model fixture", defaultModel: "fake", modelLocked: true,
                              toolsEnabled: false, memoryEnabled: false)
            AgentManager.shared.add(agent)
            defer { AgentStore.delete(id: agent.id); AgentManager.shared.refresh() }
            let engine = MockChatEngine(deltas: ["red"], completeText: "", model: "fake")
            let server = try await startChatStreamingTestServer(with: engine, trustLoopback: true)
            defer { Task { await server.shutdown() } }
            var request = URLRequest(url: URL(string:
                "http://\(server.host):\(server.port)/agents/\(agent.id.uuidString)/run")!)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.authenticate()
            request.disablePersistenceForTests()
            var body: [String: Any] = ["messages": [["role": "user", "content": "hi"]], "stream": true]
            if !requested.isEmpty { body["model"] = requested }
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
            let (data, _) = try await URLSession.shared.data(for: request)
            let text = String(decoding: data, as: UTF8.self)
            #expect(text.contains("locked to model 'fake'") == !runs, "\(text)")
            #expect(text.contains("red") == runs, "\(text)")
        }
    }

    @Test(arguments: [1, 2])
    func localToolCompletionSSEKeepsCallsChannelsAndRuntimeUsage(_ callCount: Int) async throws {
        let capture = LocalToolCompletionContractTests.Capture()
        let engine = ChatEngine(
            services: [LocalToolCompletionContractTests.Service(capture: capture, callCount: callCount)],
            installedModelsProvider: { [] }
        )
        let server = try await startChatStreamingTestServer(with: engine)
        defer { Task { await server.shutdown() } }
        var request = URLRequest(url: URL(string: "http://\(server.host):\(server.port)/chat/completions")!)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        request.authenticate()
        request.disablePersistenceForTests()
        request.httpBody = Data(#"""
            {"model":"tool-contract-fixture","stream":true,"stream_options":{"include_usage":true},
             "messages":[{"role":"user","content":"Read both zones."}],
             "tools":[{"type":"function","function":{"name":"lookup_zone","parameters":{
               "type":"object","properties":{"zone":{"type":"string"}},"required":["zone"]}}}]}
            """#.utf8)
        let (data, response) = try await URLSession.shared.data(for: request)
        #expect((response as? HTTPURLResponse)?.statusCode == 200)
        let body = String(decoding: data, as: UTF8.self)
        let payloads = body.components(separatedBy: .newlines).filter { $0.hasPrefix("data: ") }
            .map { String($0.dropFirst(6)) }
        #expect(payloads.filter { $0 == "[DONE]" }.count == 1)
        let frames = try payloads.filter { $0 != "[DONE]" }.map {
            try #require(JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any])
        }
        let usages = frames.compactMap { $0["usage"] as? [String: Any] }
        #expect(usages.count == 1)
        #expect(usages.first?["prompt_tokens"] as? Int == 257)
        #expect(usages.first?["completion_tokens"] as? Int == 59)
        #expect(usages.first?["tokens_per_second"] as? Double == 17.5)
        let choices = frames.flatMap { $0["choices"] as? [[String: Any]] ?? [] }
        #expect(choices.filter { $0["finish_reason"] as? String == "tool_calls" }.count == 1)
        let deltas = choices.compactMap { $0["delta"] as? [String: Any] }
        #expect(deltas.compactMap { $0["content"] as? String }.joined() == "Checking both zones.")
        #expect(deltas.compactMap { $0["reasoning_content"] as? String }.joined() == "Need both readings.")
        let calls = deltas.flatMap { $0["tool_calls"] as? [[String: Any]] ?? [] }
        #expect(Set(calls.compactMap { $0["index"] as? Int }) == Set(0 ..< callCount))
        for index in 0 ..< callCount {
            let fragments = calls.filter { $0["index"] as? Int == index }
                .compactMap { $0["function"] as? [String: Any] }
            #expect(fragments.compactMap { $0["name"] as? String }.joined() == "lookup_zone")
            let arguments = fragments.compactMap { $0["arguments"] as? String }.joined()
            let object = try #require(JSONSerialization.jsonObject(with: Data(arguments.utf8)) as? [String: String])
            #expect(object == ["zone": index == 0 ? "east" : "west"])
        }
        #expect(!body.contains("\u{FFFE}"))
        #expect(!body.contains("<tool_call>"))
    }

    @Test func requestTaskRegistryCancelsTaskInsertedAfterChannelCancellation() async throws {
        actor Probe {
            private(set) var cancelled = false

            func markCancelled() {
                cancelled = true
            }
        }

        let registry = HTTPHandler.HTTPRequestTaskRegistry()
        let probe = Probe()
        let task = Task<Void, Never> {
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 5_000_000)
            }
            await probe.markCancelled()
        }
        defer { task.cancel() }

        registry.cancelAll()
        registry.insert(id: UUID(), task: task)

        try await Task.sleep(nanoseconds: 50_000_000)
        #expect(await probe.cancelled)
    }

    @Test func chatCompletions_agentHeaderDoesNotInjectAgentContext() async throws {
        actor Capture {
            var request: ChatCompletionRequest?
            func record(_ request: ChatCompletionRequest) { self.request = request }
        }

        struct CaptureEngine: ChatEngineProtocol {
            let capture: Capture

            func streamChat(request _: ChatCompletionRequest) async throws -> AsyncThrowingStream<String, Error> {
                fatalError("not used")
            }

            func streamResponses(request: ResponsesInferenceRequest) async throws -> AsyncThrowingStream<ResponsesGenerationEvent, Error> {
                httpFixtureResponseEvents(try await completeChat(request: request.chatCompletionsCompatibilityRequest()))
            }

            func completeChat(request: ChatCompletionRequest) async throws -> ChatCompletionResponse {
                await capture.record(request)
                let choice = ChatChoice(
                    index: 0,
                    message: ChatMessage(role: "assistant", content: "ok"),
                    finish_reason: "stop"
                )
                return ChatCompletionResponse(
                    id: "chatcmpl-test",
                    created: 0,
                    model: request.model,
                    choices: [choice],
                    usage: Usage(prompt_tokens: 0, completion_tokens: 0, total_tokens: 0),
                    system_fingerprint: nil
                )
            }
        }

        try await SandboxTestLock.runWithStoragePaths {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(
                "osaurus-http-strict-context-\(UUID().uuidString)",
                isDirectory: true
            )
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let previousRoot = OsaurusPaths.overrideRoot
            OsaurusPaths.overrideRoot = root
            AgentManager.shared.refresh()
            defer {
                OsaurusPaths.overrideRoot = previousRoot
                AgentManager.shared.refresh()
                try? FileManager.default.removeItem(at: root)
            }

            let agent = Agent(
                name: "HTTPStrictContext-\(UUID().uuidString.prefix(6))",
                systemPrompt: "DO-NOT-INJECT-HTTP-CONTEXT",
                agentAddress: "http-strict-\(UUID().uuidString)",
                autonomousExec: AutonomousExecConfig(enabled: false),
                manualToolNames: ["capabilities_discover"]
            )
            AgentManager.shared.add(agent)

            let capture = Capture()
            let server = try await startChatStreamingTestServer(with: CaptureEngine(capture: capture))
            defer { Task { await server.shutdown() } }

            let clientTool = Tool(
                type: "function",
                function: ToolFunction(
                    name: "client_only_tool",
                    description: "Client supplied tool",
                    parameters: .object(["type": .string("object")])
                )
            )
            var request = URLRequest(
                url: URL(string: "http://\(server.host):\(server.port)/chat/completions")!
            )
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue(agent.id.uuidString, forHTTPHeaderField: "X-Osaurus-Agent-Id")
            request.authenticate()
            request.disablePersistenceForTests()
            let reqBody = ChatCompletionRequest(
                model: "fake",
                messages: [ChatMessage(role: "user", content: "plain API request")],
                temperature: 0.5,
                max_tokens: 16,
                stream: false,
                top_p: nil,
                frequency_penalty: nil,
                presence_penalty: nil,
                stop: nil,
                n: nil,
                tools: [clientTool],
                tool_choice: nil,
                session_id: nil
            )
            request.httpBody = try JSONEncoder().encode(reqBody)

            let (_, resp) = try await URLSession.shared.data(for: request)
            #expect((resp as? HTTPURLResponse)?.statusCode == 200)

            let captured = await capture.request
            #expect(captured?.messages.count == 1)
            #expect(captured?.messages.first?.role == "user")
            #expect(captured?.messages.first?.content == "plain API request")
            #expect(captured?.messages.contains { $0.role == "system" } == false)
            #expect(captured?.messages.first?.content?.contains("[Memory]") == false)
            #expect(captured?.messages.first?.content?.contains("DO-NOT-INJECT-HTTP-CONTEXT") == false)
            #expect(captured?.tools?.map(\.function.name) == ["client_only_tool"])
            #expect(captured?.tool_choice == nil)
            _ = await AgentManager.shared.delete(id: agent.id)
        }
    }

    @Test func nonStreamingChatCompletions_preservesTokensPerSecondInUsage() async throws {
        struct StatsEngine: ChatEngineProtocol {
            func streamChat(request _: ChatCompletionRequest) async throws -> AsyncThrowingStream<
                String, Error
            > {
                fatalError("not used")
            }

            func streamResponses(request: ResponsesInferenceRequest) async throws -> AsyncThrowingStream<ResponsesGenerationEvent, Error> {
                httpFixtureResponseEvents(try await completeChat(request: request.chatCompletionsCompatibilityRequest()))
            }

            func completeChat(request: ChatCompletionRequest) async throws -> ChatCompletionResponse {
                ChatCompletionResponse(
                    id: "chatcmpl-test",
                    created: 0,
                    model: request.model,
                    choices: [
                        ChatChoice(
                            index: 0,
                            message: ChatMessage(role: "assistant", content: "ok"),
                            finish_reason: "stop"
                        )
                    ],
                    usage: Usage(
                        prompt_tokens: 3,
                        completion_tokens: 4,
                        total_tokens: 7,
                        tokens_per_second: 88.25
                    ),
                    system_fingerprint: nil
                )
            }
        }

        let server = try await startChatStreamingTestServer(with: StatsEngine())
        defer { Task { await server.shutdown() } }

        var request = URLRequest(
            url: URL(string: "http://\(server.host):\(server.port)/chat/completions")!
        )
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.authenticate()
        request.disablePersistenceForTests()
        request.httpBody = #"""
            {"model":"fake","stream":false,"messages":[{"role":"user","content":"hi"}]}
            """#.data(using: .utf8)

        let (data, resp) = try await URLSession.shared.data(for: request)
        let body = String(decoding: data, as: UTF8.self)
        #expect((resp as? HTTPURLResponse)?.statusCode == 200)
        #expect(body.contains("\"tokens_per_second\":88.25"))
    }

    @Test func sse_path_writes_role_content_finish_done() async throws {
        let server = try await startChatStreamingTestServer(
            with: MockChatEngine(deltas: ["a", "b", "c"], completeText: "", model: "fake")
        )
        defer { Task { await server.shutdown() } }

        var request = URLRequest(
            url: URL(string: "http://\(server.host):\(server.port)/chat/completions")!
        )
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        request.authenticate()
        request.disablePersistenceForTests()
        let reqBody = ChatCompletionRequest(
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
        request.httpBody = try JSONEncoder().encode(reqBody)

        let (data, resp) = try await URLSession.shared.data(for: request)
        let status = (resp as? HTTPURLResponse)?.statusCode ?? -1
        let body = String(decoding: data, as: UTF8.self)
        #expect(status == 200)
        #expect(body.contains("\"role\":\"assistant\""))
        #expect(body.contains("data: [DONE]"))
        #expect(body.contains("a"))
        #expect(body.contains("b"))
        #expect(body.contains("c"))
    }

    @Test func ndjson_path_writes_content_and_done_when_streaming() async throws {
        let server = try await startChatStreamingTestServer(
            with: MockChatEngine(deltas: ["x", "y"], completeText: "", model: "fake")
        )
        defer { Task { await server.shutdown() } }

        var request = URLRequest(url: URL(string: "http://\(server.host):\(server.port)/chat")!)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.authenticate()
        request.disablePersistenceForTests()
        let reqBody = ChatCompletionRequest(
            model: "fake",
            messages: [ChatMessage(role: "user", content: "hi")],
            temperature: 0.2,
            max_tokens: 8,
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
        request.httpBody = try JSONEncoder().encode(reqBody)

        let (data, resp) = try await URLSession.shared.data(for: request)
        let status = (resp as? HTTPURLResponse)?.statusCode ?? -1
        let body = String(decoding: data, as: UTF8.self)
        #expect(status == 200)
        #expect(body.contains("\"content\":\"x\""))
        #expect(body.contains("\"content\":\"y\""))
        #expect(body.contains("\"done\":true") || body.contains("\"done\": true"))
    }

    @Test func ollama_chat_non_streaming_returns_single_message_object() async throws {
        let server = try await startChatStreamingTestServer(
            with: MockChatEngine(deltas: ["hello"], completeText: "hello", model: "fake")
        )
        defer { Task { await server.shutdown() } }

        var request = URLRequest(url: URL(string: "http://\(server.host):\(server.port)/api/chat")!)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.authenticate()
        request.disablePersistenceForTests()
        let reqBody = ChatCompletionRequest(
            model: "fake",
            messages: [ChatMessage(role: "user", content: "hi")],
            temperature: 0.2,
            max_tokens: 8,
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
        request.httpBody = try JSONEncoder().encode(reqBody)

        let (data, resp) = try await URLSession.shared.data(for: request)
        let http = resp as? HTTPURLResponse
        let body = String(decoding: data, as: UTF8.self)
        #expect(http?.statusCode == 200)
        #expect(http?.value(forHTTPHeaderField: "Content-Type")?.contains("application/json") == true)
        #expect(body.contains("\"message\""))
        #expect(body.contains("\"content\":\"hello\""))
        #expect(body.contains("\"done\":true") || body.contains("\"done\": true"))
        #expect(body.split(separator: "\n").count <= 1)
    }

    @Test func ollama_generate_streaming_writes_response_chunks_and_done() async throws {
        let server = try await startChatStreamingTestServer(
            with: MockChatEngine(deltas: ["x", "y"], completeText: "", model: "fake")
        )
        defer { Task { await server.shutdown() } }

        var request = URLRequest(url: URL(string: "http://\(server.host):\(server.port)/api/generate")!)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.authenticate()
        request.disablePersistenceForTests()
        request.httpBody = """
            {"model":"fake","prompt":"hi","stream":true,"options":{"num_predict":8}}
            """.data(using: .utf8)

        let (data, resp) = try await URLSession.shared.data(for: request)
        let status = (resp as? HTTPURLResponse)?.statusCode ?? -1
        let body = String(decoding: data, as: UTF8.self)
        #expect(status == 200)
        #expect(body.contains("\"response\":\"x\""))
        #expect(body.contains("\"response\":\"y\""))
        #expect(body.contains("\"done\":true") || body.contains("\"done\": true"))
        #expect(!body.contains("\"message\""))
    }

    @Test func ollama_generate_non_streaming_returns_single_response_object() async throws {
        let server = try await startChatStreamingTestServer(
            with: MockChatEngine(deltas: ["hello"], completeText: "hello", model: "fake")
        )
        defer { Task { await server.shutdown() } }

        var request = URLRequest(url: URL(string: "http://\(server.host):\(server.port)/api/generate")!)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.authenticate()
        request.disablePersistenceForTests()
        request.httpBody = """
            {"model":"fake","prompt":"hi","stream":false,"options":{"num_predict":8}}
            """.data(using: .utf8)

        let (data, resp) = try await URLSession.shared.data(for: request)
        let http = resp as? HTTPURLResponse
        let body = String(decoding: data, as: UTF8.self)
        #expect(http?.statusCode == 200)
        #expect(http?.value(forHTTPHeaderField: "Content-Type")?.contains("application/json") == true)
        #expect(body.contains("\"response\":\"hello\""))
        #expect(body.contains("\"done\":true") || body.contains("\"done\": true"))
        #expect(body.split(separator: "\n").count <= 1)
    }

    @Test func ollama_chat_preserves_reasoning_in_thinking_without_plaintext_leakage() async throws {
        let server = try await startChatStreamingTestServer(
            with: MockChatEngine(
                deltas: [StreamingReasoningHint.encode("private reasoning"), "visible"],
                completeText: "",
                model: "fake"
            )
        )
        defer { Task { await server.shutdown() } }

        var request = URLRequest(url: URL(string: "http://\(server.host):\(server.port)/api/chat")!)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.authenticate()
        request.disablePersistenceForTests()
        let reqBody = ChatCompletionRequest(
            model: "fake",
            messages: [ChatMessage(role: "user", content: "hi")],
            temperature: 0.2,
            max_tokens: 8,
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
        request.httpBody = try JSONEncoder().encode(reqBody)

        let (data, resp) = try await URLSession.shared.data(for: request)
        let status = (resp as? HTTPURLResponse)?.statusCode ?? -1
        let body = String(decoding: data, as: UTF8.self)
        #expect(status == 200)
        #expect(body.contains("visible"))
        let frames = body.components(separatedBy: .newlines).compactMap {
            (try? JSONSerialization.jsonObject(with: Data($0.utf8))) as? [String: Any]
        }
        let messages = frames.compactMap { $0["message"] as? [String: Any] }
        #expect(messages.compactMap { $0["thinking"] as? String }.joined() == "private reasoning")
        #expect(messages.compactMap { $0["content"] as? String }.joined() == "visible")
        #expect(!body.contains("\u{FFFE}"))
    }

    @Test func ndjson_api_chat_emits_ollama_tool_calls() async throws {
        struct ToolCallEngine: ChatEngineProtocol {
            func streamChat(request: ChatCompletionRequest) async throws -> AsyncThrowingStream<String, Error> {
                AsyncThrowingStream { continuation in
                    continuation.finish(
                        throwing: ServiceToolInvocation(
                            toolName: "get_weather",
                            jsonArguments: "{\"city\":\"SF\",\"count\":\"7\"}"
                        )
                    )
                }
            }
            func completeChat(request: ChatCompletionRequest) async throws -> ChatCompletionResponse {
                fatalError("not used")
            }
        }

        let server = try await startChatStreamingTestServer(with: ToolCallEngine())
        defer { Task { await server.shutdown() } }

        var request = URLRequest(url: URL(string: "http://\(server.host):\(server.port)/api/chat")!)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.authenticate()
        request.disablePersistenceForTests()
        let reqBody = ChatCompletionRequest(
            model: "fake",
            messages: [ChatMessage(role: "user", content: "weather?")],
            temperature: 0.2,
            max_tokens: 8,
            stream: true,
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
        request.httpBody = try JSONEncoder().encode(reqBody)

        let (data, resp) = try await URLSession.shared.data(for: request)
        let status = (resp as? HTTPURLResponse)?.statusCode ?? -1
        let body = String(decoding: data, as: UTF8.self)
        #expect(status == 200)
        #expect(!body.contains("internal_error"))
        #expect(!body.contains("ServiceToolInvocation"))
        #expect(body.contains("\"tool_calls\""))
        #expect(body.contains("\"name\":\"get_weather\""))
        #expect(body.contains("\"city\":\"SF\""))
        #expect(body.contains("\"done\":true") || body.contains("\"done\": true"))
    }

    @Test func sse_path_emits_tool_calls_deltas() async throws {
        // Engine that immediately requests a tool call via throwing stream
        struct MockToolCallEngine: ChatEngineProtocol {
            func streamChat(request: ChatCompletionRequest) async throws -> AsyncThrowingStream<
                String, Error
            > {
                AsyncThrowingStream { continuation in
                    continuation.finish(
                        throwing: ServiceToolInvocation(
                            toolName: "get_weather",
                            jsonArguments: "{\"city\":\"SF\",\"count\":\"7\"}"
                        )
                    )
                }
            }
            func completeChat(request: ChatCompletionRequest) async throws -> ChatCompletionResponse {
                fatalError("not used")
            }
        }

        let server = try await startChatStreamingTestServer(with: MockToolCallEngine())
        defer { Task { await server.shutdown() } }

        var request = URLRequest(
            url: URL(string: "http://\(server.host):\(server.port)/chat/completions")!
        )
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        request.authenticate()
        request.disablePersistenceForTests()
        let reqBody = ChatCompletionRequest(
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
        request.httpBody = try JSONEncoder().encode(reqBody)

        let (data, resp) = try await URLSession.shared.data(for: request)
        let status = (resp as? HTTPURLResponse)?.statusCode ?? -1
        let body = String(decoding: data, as: UTF8.self)
        #expect(status == 200)
        #expect(body.contains("\"tool_calls\""))
        #expect(body.contains("\"function\":{\"name\":\"get_weather\""))
        let chunks = try body.components(separatedBy: .newlines)
            .filter { $0.hasPrefix("data: ") && $0 != "data: [DONE]" }
            .map { try #require(JSONSerialization.jsonObject(with: Data($0.dropFirst(6).utf8)) as? [String: Any]) }
        let calls = chunks.flatMap { $0["choices"] as? [[String: Any]] ?? [] }
            .compactMap { $0["delta"] as? [String: Any] }
            .flatMap { $0["tool_calls"] as? [[String: Any]] ?? [] }
        #expect(calls.allSatisfy { $0["index"] as? Int == 0 })
        let arguments = calls.compactMap { ($0["function"] as? [String: Any])?["arguments"] as? String }.joined()
        #expect(arguments == #"{"city":"SF","count":"7"}"#)
        let decoded = try #require(JSONSerialization.jsonObject(with: Data(arguments.utf8)) as? [String: Any])
        #expect(decoded["count"] as? String == "7")
        #expect(decoded["count"] as? Int == nil)
        #expect(body.contains("\"finish_reason\":\"tool_calls\""))
    }
    @Test func sse_path_emits_reasoning_content_field() async throws {
        // Engine that yields a reasoning sentinel followed by a content
        // chunk. The HTTP SSE handler must decode the sentinel BEFORE
        // the generic `StreamingToolHint.isSentinel` filter, otherwise
        // the reasoning silently disappears.
        struct ReasoningEngine: ChatEngineProtocol {
            func streamChat(request: ChatCompletionRequest) async throws -> AsyncThrowingStream<
                String, Error
            > {
                AsyncThrowingStream { continuation in
                    continuation.yield(StreamingReasoningHint.encode("thinking..."))
                    continuation.yield("hello")
                    continuation.finish()
                }
            }
            func completeChat(request: ChatCompletionRequest) async throws -> ChatCompletionResponse {
                fatalError("not used")
            }
        }

        let server = try await startChatStreamingTestServer(with: ReasoningEngine())
        defer { Task { await server.shutdown() } }

        var request = URLRequest(
            url: URL(string: "http://\(server.host):\(server.port)/chat/completions")!
        )
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        request.authenticate()
        request.disablePersistenceForTests()
        let reqBody = ChatCompletionRequest(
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
        request.httpBody = try JSONEncoder().encode(reqBody)

        let (data, resp) = try await URLSession.shared.data(for: request)
        let status = (resp as? HTTPURLResponse)?.statusCode ?? -1
        let body = String(decoding: data, as: UTF8.self)
        #expect(status == 200)
        // Reasoning text appears on the OpenAI extended `reasoning_content`
        // field, not on the regular `content` field.
        #expect(body.contains("\"reasoning_content\":\"thinking...\""))
        // The follow-up content chunk still rides on `content`.
        #expect(body.contains("\"content\":\"hello\""))
        // The sentinel itself never makes it onto the wire.
        #expect(!body.contains("\u{FFFE}"))
    }

    @Test(arguments: [true, false])
    func sse_path_uses_engine_stats_for_usage_chunk(_ reportsInput: Bool) async throws {
        struct StatsEngine: ChatEngineProtocol {
            let reportsInput: Bool
            func streamChat(request: ChatCompletionRequest) async throws -> AsyncThrowingStream<
                String, Error
            > {
                AsyncThrowingStream { continuation in
                    if reportsInput { continuation.yield(StreamingInputTokenHint.encode(257)) }
                    continuation.yield("hello")
                    continuation.yield(
                        StreamingStatsHint.encode(
                            tokenCount: 77,
                            tokensPerSecond: 12.5,
                            stopReason: "length"
                        )
                    )
                    continuation.finish()
                }
            }
            func completeChat(request: ChatCompletionRequest) async throws -> ChatCompletionResponse {
                fatalError("not used")
            }
        }

        let server = try await startChatStreamingTestServer(with: StatsEngine(reportsInput: reportsInput))
        defer { Task { await server.shutdown() } }

        var request = URLRequest(
            url: URL(string: "http://\(server.host):\(server.port)/chat/completions")!
        )
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        request.authenticate()
        request.disablePersistenceForTests()
        request.httpBody = #"""
            {"model":"fake","stream":true,"stream_options":{"include_usage":true},"messages":[{"role":"user","content":"hi"}]}
            """#.data(using: .utf8)

        let (data, resp) = try await URLSession.shared.data(for: request)
        let status = (resp as? HTTPURLResponse)?.statusCode ?? -1
        let body = String(decoding: data, as: UTF8.self)
        #expect(status == 200)
        #expect(body.contains("\"content\":\"hello\""))
        let chunks = try body.components(separatedBy: .newlines)
            .filter { $0.hasPrefix("data: ") && $0 != "data: [DONE]" }
            .map { try #require(JSONSerialization.jsonObject(with: Data($0.dropFirst(6).utf8)) as? [String: Any]) }
        let usage = chunks.compactMap { $0["usage"] as? [String: Any] }
        let metrics = try #require(chunks.compactMap { $0["generation_metrics"] as? [String: Any] }.first)
        #expect(metrics["completion_tokens"] as? Int == 77)
        #expect(metrics["tokens_per_second"] as? Double == 12.5)
        #expect(usage.count == (reportsInput ? 1 : 0))
        if reportsInput {
            #expect(usage.first?["prompt_tokens"] as? Int == 257)
            #expect(usage.first?["completion_tokens"] as? Int == 77)
            #expect(usage.first?["total_tokens"] as? Int == 334)
            #expect(usage.first?["tokens_per_second"] as? Double == 12.5)
        } else {
            #expect(metrics["prompt_tokens"] == nil && metrics["total_tokens"] == nil)
        }
        #expect(body.contains("\"finish_reason\":\"length\""))
        #expect(!body.contains("\u{FFFE}"))
    }

    @Test func sse_path_emits_prefill_progress_diagnostic_chunks() async throws {
        struct PrefillEngine: ChatEngineProtocol {
            func streamChat(request: ChatCompletionRequest) async throws -> AsyncThrowingStream<
                String, Error
            > {
                AsyncThrowingStream { continuation in
                    continuation.yield(
                        StreamingPrefillProgressHint.encode(
                            PrefillProgressState(
                                stage: .prefill,
                                completedUnitCount: 128,
                                totalUnitCount: 512,
                                detail: "model.prepare"
                            )
                        )
                    )
                    continuation.yield("answer")
                    continuation.finish()
                }
            }
            func completeChat(request: ChatCompletionRequest) async throws -> ChatCompletionResponse {
                fatalError("not used")
            }
        }

        let server = try await startChatStreamingTestServer(with: PrefillEngine())
        defer { Task { await server.shutdown() } }

        var request = URLRequest(
            url: URL(string: "http://\(server.host):\(server.port)/chat/completions")!
        )
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        request.authenticate()
        request.disablePersistenceForTests()
        request.httpBody = #"""
            {"model":"fake","stream":true,"messages":[{"role":"user","content":"hi"}]}
            """#.data(using: .utf8)

        let (data, resp) = try await URLSession.shared.data(for: request)
        let status = (resp as? HTTPURLResponse)?.statusCode ?? -1
        let body = String(decoding: data, as: UTF8.self)
        #expect(status == 200)
        #expect(body.contains("\"osaurus_prefill\""))
        #expect(body.contains("\"stage\":\"prefill\""))
        #expect(body.contains("\"completedUnitCount\":128"))
        #expect(body.contains("\"totalUnitCount\":512"))
        #expect(body.contains("\"content\":\"answer\""))
        #expect(!body.contains("\u{FFFE}"))
    }

    @Test func sse_path_emits_multi_tool_batch_deltas() async throws {
        // Engine that throws ServiceToolInvocations carrying two
        // invocations. The HTTP SSE handler must emit one `tool_calls`
        // delta per invocation followed by a single shared
        // `finish_reason: "tool_calls"`.
        struct MultiToolEngine: ChatEngineProtocol {
            func streamChat(request: ChatCompletionRequest) async throws -> AsyncThrowingStream<
                String, Error
            > {
                AsyncThrowingStream { continuation in
                    continuation.finish(
                        throwing: ServiceToolInvocations(
                            invocations: [
                                ServiceToolInvocation(
                                    toolName: "get_weather",
                                    jsonArguments: "{\"city\":\"SF\"}"
                                ),
                                ServiceToolInvocation(
                                    toolName: "get_time",
                                    jsonArguments: "{\"tz\":\"PT\"}"
                                ),
                            ]
                        )
                    )
                }
            }
            func completeChat(request: ChatCompletionRequest) async throws -> ChatCompletionResponse {
                fatalError("not used")
            }
        }

        let server = try await startChatStreamingTestServer(with: MultiToolEngine())
        defer { Task { await server.shutdown() } }

        var request = URLRequest(
            url: URL(string: "http://\(server.host):\(server.port)/chat/completions")!
        )
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        request.authenticate()
        request.disablePersistenceForTests()
        let reqBody = ChatCompletionRequest(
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
            tools: [
                Tool(
                    type: "function",
                    function: ToolFunction(
                        name: "get_weather",
                        description: nil,
                        parameters: .object(["city": .string("")])
                    )
                ),
                Tool(
                    type: "function",
                    function: ToolFunction(
                        name: "get_time",
                        description: nil,
                        parameters: .object(["tz": .string("")])
                    )
                ),
            ],
            tool_choice: .auto,
            session_id: nil
        )
        request.httpBody = try JSONEncoder().encode(reqBody)

        let (data, resp) = try await URLSession.shared.data(for: request)
        let status = (resp as? HTTPURLResponse)?.statusCode ?? -1
        let body = String(decoding: data, as: UTF8.self)
        #expect(status == 200)
        // Both function names must surface, on different `tool_calls.index` slots.
        #expect(body.contains("\"function\":{\"name\":\"get_weather\""))
        #expect(body.contains("\"function\":{\"name\":\"get_time\""))
        #expect(body.contains("\"index\":0"))
        #expect(body.contains("\"index\":1"))
        // A single shared finish_reason closes the response.
        #expect(body.contains("\"finish_reason\":\"tool_calls\""))
        let finishCount = body.components(separatedBy: "\"finish_reason\":\"tool_calls\"").count - 1
        #expect(finishCount == 1)
    }

    @Test func agent_run_executes_tool_without_streaming_internal_sentinels() async throws {
        actor AgentToolLoopEngine: ChatEngineProtocol {
            private var calls = 0
            private(set) var sawToolMessage = false

            func streamChat(request: ChatCompletionRequest) async throws -> AsyncThrowingStream<String, Error> {
                calls += 1
                if calls == 1 {
                    return AsyncThrowingStream { continuation in
                        continuation.finish(
                            throwing: ServiceToolInvocation(
                                toolName: "complete",
                                jsonArguments: #"{"summary":"agent-run sentinel test"}"#
                            )
                        )
                    }
                }

                sawToolMessage = request.messages.contains { $0.role == "tool" && ($0.content?.isEmpty == false) }
                return AsyncThrowingStream { continuation in
                    continuation.yield("TOOLLOOP-FINAL")
                    continuation.finish()
                }
            }

            func completeChat(request: ChatCompletionRequest) async throws -> ChatCompletionResponse {
                fatalError("not used")
            }
        }

        // Isolate the throwaway custom agent to a temp storage root so it
        // never lands in the live `~/.osaurus/agents` store and is torn down
        // with the directory (mirrors the strict-context test above).
        try await SandboxTestLock.runWithStoragePaths {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(
                "osaurus-http-agent-run-sentinel-\(UUID().uuidString)",
                isDirectory: true
            )
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let previousRoot = OsaurusPaths.overrideRoot
            OsaurusPaths.overrideRoot = root
            AgentManager.shared.refresh()
            defer {
                OsaurusPaths.overrideRoot = previousRoot
                AgentManager.shared.refresh()
                try? FileManager.default.removeItem(at: root)
            }

            let engine = AgentToolLoopEngine()
            // Loopback-trusted: remote plaintext `/agents/{id}/run` is now
            // refused with 426 (Secure Channel hard-require); this test is
            // about tool-loop sentinel scrubbing, not transport security.
            let server = try await startChatStreamingTestServer(with: engine, trustLoopback: true)
            defer { Task { await server.shutdown() } }

            // The built-in Default agent UUID is locked to in-app surfaces
            // (`Agent.rejectBuiltInForExternalSurface`), so `/agents/<defaultId>/run`
            // returns a `built_in_agent_not_exposable` envelope. Use a custom
            // agent so the tool-loop sentinel scrubbing path is what we're
            // actually exercising.
            let scopedAgent = Agent(
                name: "HTTPAgentRunSentinel-\(UUID().uuidString.prefix(6))",
                systemPrompt: "Test identity",
                agentAddress: "http-agent-run-\(UUID().uuidString)",
                autonomousExec: AutonomousExecConfig(enabled: false)
            )
            AgentManager.shared.add(scopedAgent)

            var request = URLRequest(
                url: URL(
                    string:
                        "http://\(server.host):\(server.port)/agents/\(scopedAgent.id.uuidString)/run"
                )!
            )
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
            request.authenticate()
            request.disablePersistenceForTests()
            let reqBody = ChatCompletionRequest(
                model: "fake",
                messages: [ChatMessage(role: "user", content: "call complete then answer")],
                temperature: 0,
                max_tokens: 64,
                stream: true,
                top_p: 1,
                frequency_penalty: nil,
                presence_penalty: nil,
                stop: nil,
                n: nil,
                tools: [
                    Tool(
                        type: "function",
                        function: ToolFunction(
                            name: "complete",
                            description: "Mark the agent task complete.",
                            parameters: .object(["summary": .string("")])
                        )
                    )
                ],
                tool_choice: .function(
                    ToolChoiceOption.FunctionName(
                        type: "function",
                        function: ToolChoiceOption.Name(name: "complete")
                    )
                ),
                session_id: nil
            )
            request.httpBody = try JSONEncoder().encode(reqBody)

            let (data, resp) = try await URLSession.shared.data(for: request)
            let status = (resp as? HTTPURLResponse)?.statusCode ?? -1
            let body = String(decoding: data, as: UTF8.self)
            #expect(status == 200)
            #expect(body.contains("TOOLLOOP-FINAL"))
            #expect(await engine.sawToolMessage)
            #expect(body.contains("\"osaurus_agent_tool\""))
            #expect(body.contains("\"choices\":[]"))
            #expect(body.contains("\"phase\":\"started\""))
            #expect(body.contains("\"phase\":\"completed\""))
            #expect(body.contains("\"name\":\"complete\""))
            #expect(!body.contains("X-Osaurus-Debug-Agent-Tools"))
            #expect(!body.contains("\u{FFFE}tool:"))
            #expect(!body.contains("\u{FFFE}args:"))
            #expect(!body.contains("\u{FFFE}done:"))
            // A loopback caller owns this Mac, so its tool events carry the
            // call's arguments (the owner detail the paired phone renders).
            // They must never leak into the reply itself: any line carrying
            // them is an `osaurus_agent_tool` event, not content.
            let argumentLines = body.split(separator: "\n").filter { $0.contains("agent-run sentinel test") }
            #expect(argumentLines.allSatisfy { $0.contains("\"osaurus_agent_tool\"") })
        }
    }

    @Test func agentRun_gemmaQATPostToolFinalizationKeepsToolsVisibleForCacheStability() async throws {
        actor GemmaQATToolChoiceEngine: ChatEngineProtocol {
            private var calls = 0
            private(set) var requests: [ChatCompletionRequest] = []

            func streamChat(request: ChatCompletionRequest) async throws -> AsyncThrowingStream<
                String, Error
            > {
                calls += 1
                requests.append(request)
                if calls == 1 {
                    return AsyncThrowingStream { continuation in
                        continuation.finish(
                            throwing: ServiceToolInvocation(
                                toolName: "osaurus_inspect",
                                jsonArguments: "{\"action\": \"status\"}"
                            )
                        )
                    }
                }

                return AsyncThrowingStream { continuation in
                    continuation.yield("The current model id is osaurusai--gemma-4-12b-it-qat-jang_4m.")
                    continuation.finish()
                }
            }

            func completeChat(request: ChatCompletionRequest) async throws -> ChatCompletionResponse {
                fatalError("not used")
            }
        }

        try await SandboxTestLock.runWithStoragePaths {
            ConfigurationDomainBootstrap.registerBuiltIns()
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(
                "osaurus-http-gemma-qat-post-tool-\(UUID().uuidString)",
                isDirectory: true
            )
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let previousRoot = OsaurusPaths.overrideRoot
            OsaurusPaths.overrideRoot = root
            AgentManager.shared.refresh()
            defer {
                OsaurusPaths.overrideRoot = previousRoot
                AgentManager.shared.refresh()
                try? FileManager.default.removeItem(at: root)
            }

            let engine = GemmaQATToolChoiceEngine()
            let server = try await startChatStreamingTestServer(with: engine, trustLoopback: true)
            defer { Task { await server.shutdown() } }

            var request = URLRequest(
                url: URL(string: "http://\(server.host):\(server.port)/agents/default/run")!
            )
            request.httpMethod = "POST"
            request.presentOsaurusAppToken()
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
            request.disablePersistenceForTests()
            let reqBody = ChatCompletionRequest(
                model: "osaurusai--gemma-4-12b-it-qat-jang_4m",
                messages: [ChatMessage(role: "user", content: "Use osaurus_inspect, then answer.")],
                temperature: 0,
                max_tokens: 64,
                stream: true,
                top_p: 1,
                frequency_penalty: nil,
                presence_penalty: nil,
                stop: nil,
                n: nil,
                tools: nil,
                tool_choice: .auto,
                session_id: nil
            )
            request.httpBody = try JSONEncoder().encode(reqBody)

            let (data, resp) = try await URLSession.shared.data(for: request)
            let status = (resp as? HTTPURLResponse)?.statusCode ?? -1
            let body = String(decoding: data, as: UTF8.self)
            #expect(status == 200)
            #expect(body.contains("The current model id is osaurusai--gemma-4-12b-it-qat-jang_4m."))

            let requests = await engine.requests
            #expect(requests.count == 2)
            if case .some(.auto) = requests[0].tool_choice {
                // Expected first iteration still allows the model to call tools.
            } else {
                Issue.record("Expected first Gemma QAT agent request to use tool_choice auto.")
            }
            // The post-tool finalization step must keep the SAME tool_choice
            // (and therefore the rendered `<tools>` block) so the prompt stays a
            // strict extension of the calling step. Downgrading to `.none` used
            // to strip the tools block, shrinking the prompt below the prefix and
            // forcing a full KV re-prefill; the prose corruption that motivated
            // that workaround is fixed upstream.
            if case .some(.auto) = requests[1].tool_choice {
                // Expected: tools stay visible on the finalization step.
            } else {
                Issue.record("Expected Gemma QAT post-tool request to keep tool_choice auto for KV prefix stability.")
            }
            #expect(requests[1].messages.last?.role == "tool")
            #expect(requests[1].tools?.isEmpty == false)
        }
    }

    @Test func agentRun_streamsStartedAndCompletedForNonInterceptToolBatch() async throws {
        actor StatusToolEngine: ChatEngineProtocol {
            private var calls = 0

            func streamChat(request: ChatCompletionRequest) async throws -> AsyncThrowingStream<
                String, Error
            > {
                calls += 1
                if calls == 1 {
                    return AsyncThrowingStream { continuation in
                        continuation.finish(
                            throwing: ServiceToolInvocation(
                                toolName: "osaurus_inspect",
                                jsonArguments: "{\"action\": \"status\"}"
                            )
                        )
                    }
                }

                return AsyncThrowingStream { continuation in
                    continuation.yield("status tool finished")
                    continuation.finish()
                }
            }

            func completeChat(request: ChatCompletionRequest) async throws -> ChatCompletionResponse {
                fatalError("not used")
            }
        }

        try await SandboxTestLock.runWithStoragePaths {
            ConfigurationDomainBootstrap.registerBuiltIns()
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(
                "osaurus-http-agent-run-non-intercept-trace-\(UUID().uuidString)",
                isDirectory: true
            )
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let previousRoot = OsaurusPaths.overrideRoot
            OsaurusPaths.overrideRoot = root
            AgentManager.shared.refresh()
            defer {
                OsaurusPaths.overrideRoot = previousRoot
                AgentManager.shared.refresh()
                try? FileManager.default.removeItem(at: root)
            }

            let server = try await startChatStreamingTestServer(with: StatusToolEngine(), trustLoopback: true)
            defer { Task { await server.shutdown() } }

            var request = URLRequest(
                url: URL(string: "http://\(server.host):\(server.port)/agents/default/run")!
            )
            request.httpMethod = "POST"
            request.presentOsaurusAppToken()
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
            request.disablePersistenceForTests()
            request.httpBody = #"""
                {"model":"fake","stream":true,"tool_choice":"auto","messages":[{"role":"user","content":"use osaurus_inspect"}]}
                """#.data(using: .utf8)

            let (data, resp) = try await URLSession.shared.data(for: request)
            let body = String(decoding: data, as: UTF8.self)
            #expect((resp as? HTTPURLResponse)?.statusCode == 200)
            #expect(body.contains("\"osaurus_agent_tool\""))
            #expect(body.contains("\"phase\":\"started\""))
            #expect(body.contains("\"phase\":\"completed\""))
            #expect(body.contains("\"name\":\"osaurus_inspect\""))
            #expect(body.contains("status tool finished"))
        }
    }

    // MARK: - Built-in agent loopback exposure (App Intents surface)

    /// `/agents/{id}/run` must use the same composer-resolved tool surface it
    /// renders into the agent prompt. The strict OpenAI `/chat/completions`
    /// path intentionally stays bare/stateless, but an agent run needs
    /// per-agent gates: the Default agent gets its fixed configure baseline,
    /// while custom agents must not see Default-agent-only `osaurus_*` tools.
    @Test func agentRun_usesComposerResolvedToolSurface() async throws {
        actor CaptureEngine: ChatEngineProtocol {
            private(set) var requests: [ChatCompletionRequest] = []

            func streamChat(request: ChatCompletionRequest) async throws -> AsyncThrowingStream<
                String, Error
            > {
                requests.append(request)
                return AsyncThrowingStream { continuation in
                    continuation.yield("OK")
                    continuation.finish()
                }
            }

            func completeChat(request: ChatCompletionRequest) async throws -> ChatCompletionResponse {
                fatalError("not used")
            }
        }

        try await SandboxTestLock.runWithStoragePaths {
            ConfigurationDomainBootstrap.registerBuiltIns()
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(
                "osaurus-http-agent-run-tools-\(UUID().uuidString)",
                isDirectory: true
            )
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let previousRoot = OsaurusPaths.overrideRoot
            OsaurusPaths.overrideRoot = root
            AgentManager.shared.refresh()
            defer {
                OsaurusPaths.overrideRoot = previousRoot
                AgentManager.shared.refresh()
                try? FileManager.default.removeItem(at: root)
            }

            let custom = Agent(
                name: "HTTPAgentRunTools-\(UUID().uuidString.prefix(6))",
                systemPrompt: "Test identity",
                agentAddress: "http-agent-run-tools-\(UUID().uuidString)",
                autonomousExec: AutonomousExecConfig(enabled: false)
            )
            AgentManager.shared.add(custom)

            let engine = CaptureEngine()
            let server = try await startChatStreamingTestServer(with: engine, trustLoopback: true)
            defer { Task { await server.shutdown() } }

            func postRun(agentId: UUID, authenticate: Bool) async throws -> String {
                var request = URLRequest(
                    url: URL(
                        string: "http://\(server.host):\(server.port)/agents/\(agentId.uuidString)/run"
                    )!
                )
                request.httpMethod = "POST"
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
                if authenticate { request.authenticate() } else { request.presentOsaurusAppToken() }
                request.disablePersistenceForTests()
                request.httpBody = #"""
                    {"model":"fake","stream":true,"messages":[{"role":"user","content":"hi"}]}
                    """#.data(using: .utf8)
                let (data, resp) = try await URLSession.shared.data(for: request)
                #expect((resp as? HTTPURLResponse)?.statusCode == 200)
                return String(decoding: data, as: UTF8.self)
            }

            let defaultBody = try await postRun(agentId: Agent.defaultId, authenticate: false)
            let customBody = try await postRun(agentId: custom.id, authenticate: true)
            #expect(!defaultBody.contains("\"osaurus_agent_tool\""))
            #expect(!customBody.contains("\"osaurus_agent_tool\""))

            let requests = await engine.requests
            try #require(requests.count == 2)
            let defaultNames = Set(requests[0].tools?.map(\.function.name) ?? [])
            // The built-in worker wrappers keep `run_workflow` with nothing installed.
            #expect(defaultNames == ToolRegistry.orchestratorAllowedToolNames)

            let customSystemMessage = requests[1].messages.first { $0.role == "system" }
            #expect(customSystemMessage?.content?.contains("Test identity") == true)

            let customNames = Set(requests[1].tools?.map(\.function.name) ?? [])
            for configure in ToolRegistry.configureToolNames {
                #expect(
                    !customNames.contains(configure),
                    "configure tool \(configure) leaked into custom-agent run schema"
                )
            }
            _ = await AgentManager.shared.delete(id: custom.id)
        }
    }

    /// Osaurus's own App Intents (the app token, same machine) may reach the
    /// built-in Default agent via `/agents/{id}/run` so the "Ask Osaurus"
    /// surface can drive it. The request must pass the built-in guard rather than
    /// returning a `built_in_agent_not_exposable` envelope.
    @Test func builtInAgentRun_overLoopback_bypassesGuard() async throws {
        struct EchoEngine: ChatEngineProtocol {
            func streamChat(request: ChatCompletionRequest) async throws -> AsyncThrowingStream<
                String, Error
            > {
                AsyncThrowingStream { continuation in
                    continuation.yield("OK-BUILTIN")
                    continuation.finish()
                }
            }
            func completeChat(request: ChatCompletionRequest) async throws -> ChatCompletionResponse {
                fatalError("not used")
            }
        }

        let server = try await startChatStreamingTestServer(with: EchoEngine(), trustLoopback: true)
        defer { Task { await server.shutdown() } }

        var request = URLRequest(
            url: URL(
                string:
                    "http://\(server.host):\(server.port)/agents/\(Agent.defaultId.uuidString)/run"
            )!
        )
        request.httpMethod = "POST"
        request.presentOsaurusAppToken()
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        request.disablePersistenceForTests()
        request.httpBody = #"""
            {"model":"fake","stream":true,"messages":[{"role":"user","content":"hi"}]}
            """#.data(using: .utf8)

        let (data, resp) = try await URLSession.shared.data(for: request)
        let status = (resp as? HTTPURLResponse)?.statusCode ?? -1
        let body = String(decoding: data, as: UTF8.self)
        // Headers are flushed as 200 once the guard is cleared and streaming
        // begins, so a passing guard yields 200 (never the 403 envelope).
        #expect(status == 200)
        #expect(!body.contains("built_in_agent_not_exposable"))
    }

    @Test func builtInAgentRun_defaultAlias_overLoopback_bypassesGuard() async throws {
        struct EchoEngine: ChatEngineProtocol {
            func streamChat(request: ChatCompletionRequest) async throws -> AsyncThrowingStream<
                String, Error
            > {
                AsyncThrowingStream { continuation in
                    continuation.yield("OK-BUILTIN-DEFAULT-ALIAS")
                    continuation.finish()
                }
            }
            func completeChat(request: ChatCompletionRequest) async throws -> ChatCompletionResponse {
                fatalError("not used")
            }
        }

        let server = try await startChatStreamingTestServer(with: EchoEngine(), trustLoopback: true)
        defer { Task { await server.shutdown() } }

        var request = URLRequest(
            url: URL(string: "http://\(server.host):\(server.port)/agents/default/run")!
        )
        request.httpMethod = "POST"
        request.presentOsaurusAppToken()
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        request.disablePersistenceForTests()
        request.httpBody = #"""
            {"model":"fake","stream":true,"messages":[{"role":"user","content":"hi"}]}
            """#.data(using: .utf8)

        let (data, resp) = try await URLSession.shared.data(for: request)
        let status = (resp as? HTTPURLResponse)?.statusCode ?? -1
        let body = String(decoding: data, as: UTF8.self)
        #expect(status == 200)
        #expect(body.contains("OK-BUILTIN-DEFAULT-ALIAS"))
        #expect(!body.contains("invalid_agent_id"))
        #expect(!body.contains("built_in_agent_not_exposable"))
    }

    /// Non-loopback (remote) callers remain blocked from the built-in agent
    /// even with a valid API key. With the Secure Channel hard-require in
    /// place, remote plaintext is stopped even earlier: at the 426 gate,
    /// before the built-in guard runs. (The guard itself is exercised for
    /// encrypted remote callers in `SecureChannelE2ETests`.)
    @Test func builtInAgentRun_remote_isRejected() async throws {
        struct UnusedEngine: ChatEngineProtocol {
            func streamChat(request: ChatCompletionRequest) async throws -> AsyncThrowingStream<
                String, Error
            > { fatalError("not used") }
            func completeChat(request: ChatCompletionRequest) async throws -> ChatCompletionResponse {
                fatalError("not used")
            }
        }

        // trustLoopback: false makes `isLoopbackConnection` return false, so the
        // 127.0.0.1 test client is treated as a remote caller.
        let server = try await startChatStreamingTestServer(with: UnusedEngine(), trustLoopback: false)
        defer { Task { await server.shutdown() } }

        var request = URLRequest(
            url: URL(
                string:
                    "http://\(server.host):\(server.port)/agents/\(Agent.defaultId.uuidString)/run"
            )!
        )
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        request.authenticate()
        request.disablePersistenceForTests()
        request.httpBody = #"""
            {"model":"fake","stream":true,"messages":[{"role":"user","content":"hi"}]}
            """#.data(using: .utf8)

        let (data, resp) = try await URLSession.shared.data(for: request)
        let status = (resp as? HTTPURLResponse)?.statusCode ?? -1
        let body = String(decoding: data, as: UTF8.self)
        #expect(status == 426)
        #expect(body.contains("secure_channel_required"))
    }

    // MARK: - Anthropic streaming (`/messages?stream=true`)

    @Test func anthropic_sse_emits_thinking_delta_for_reasoning_sentinel() async throws {
        struct ReasoningEngine: ChatEngineProtocol {
            func streamChat(request: ChatCompletionRequest) async throws -> AsyncThrowingStream<
                String, Error
            > {
                AsyncThrowingStream { continuation in
                    continuation.yield(StreamingInputTokenHint.encode(7))
                    continuation.yield(StreamingReasoningHint.encode("hi"))
                    continuation.yield("answer")
                    continuation.yield(StreamingStatsHint.encode(tokenCount: 20, tokensPerSecond: 5))
                    continuation.finish()
                }
            }
            func completeChat(request: ChatCompletionRequest) async throws -> ChatCompletionResponse {
                fatalError("not used")
            }
        }
        let server = try await startChatStreamingTestServer(with: ReasoningEngine())
        defer { Task { await server.shutdown() } }

        var request = URLRequest(url: URL(string: "http://\(server.host):\(server.port)/messages")!)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        request.authenticate()
        request.disablePersistenceForTests()
        let bodyJSON = #"""
            {"model":"fake","max_tokens":16,"stream":true,"messages":[{"role":"user","content":"hi"}]}
            """#
        request.httpBody = bodyJSON.data(using: .utf8)

        let (data, resp) = try await URLSession.shared.data(for: request)
        let status = (resp as? HTTPURLResponse)?.statusCode ?? -1
        let body = String(decoding: data, as: UTF8.self)
        #expect(status == 200)
        #expect(body.contains("\"type\":\"thinking_delta\""))
        #expect(body.contains("\"thinking\":\"hi\""))
        #expect(body.contains("\"type\":\"text_delta\""))
        #expect(body.contains("\"text\":\"answer\""))
        #expect(!body.contains("\u{FFFE}"))
    }

    @Test func anthropic_sse_uses_engine_stats_for_output_tokens() async throws {
        struct StatsEngine: ChatEngineProtocol {
            func streamChat(request: ChatCompletionRequest) async throws -> AsyncThrowingStream<
                String, Error
            > {
                AsyncThrowingStream { continuation in
                    continuation.yield(StreamingInputTokenHint.encode(7))
                    continuation.yield("answer")
                    continuation.yield(StreamingStatsHint.encode(tokenCount: 77, tokensPerSecond: 12.5))
                    continuation.finish()
                }
            }
            func completeChat(request: ChatCompletionRequest) async throws -> ChatCompletionResponse {
                fatalError("not used")
            }
        }
        let server = try await startChatStreamingTestServer(with: StatsEngine())
        defer { Task { await server.shutdown() } }

        var request = URLRequest(url: URL(string: "http://\(server.host):\(server.port)/messages")!)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        request.authenticate()
        request.disablePersistenceForTests()
        request.httpBody = #"""
            {"model":"fake","max_tokens":16,"stream":true,"messages":[{"role":"user","content":"hi"}]}
            """#.data(using: .utf8)

        let (data, resp) = try await URLSession.shared.data(for: request)
        let status = (resp as? HTTPURLResponse)?.statusCode ?? -1
        let body = String(decoding: data, as: UTF8.self)
        #expect(status == 200)
        #expect(body.contains("\"type\":\"message_delta\""))
        #expect(body.contains("\"output_tokens\":77"))
        #expect(!body.contains("\u{FFFE}"))
    }

    @Test func anthropic_sse_emits_multi_tool_batch() async throws {
        struct MultiToolEngine: ChatEngineProtocol {
            func streamChat(request: ChatCompletionRequest) async throws -> AsyncThrowingStream<
                String, Error
            > {
                AsyncThrowingStream { continuation in
                    continuation.yield(StreamingInputTokenHint.encode(7))
                    continuation.yield(StreamingStatsHint.encode(tokenCount: 20, tokensPerSecond: 5))
                    continuation.finish(
                        throwing: ServiceToolInvocations(
                            invocations: [
                                ServiceToolInvocation(
                                    toolName: "get_weather",
                                    jsonArguments: "{\"city\":\"SF\"}"
                                ),
                                ServiceToolInvocation(
                                    toolName: "get_time",
                                    jsonArguments: "{\"tz\":\"PT\"}"
                                ),
                            ]
                        )
                    )
                }
            }
            func completeChat(request: ChatCompletionRequest) async throws -> ChatCompletionResponse {
                fatalError("not used")
            }
        }
        let server = try await startChatStreamingTestServer(with: MultiToolEngine())
        defer { Task { await server.shutdown() } }

        var request = URLRequest(url: URL(string: "http://\(server.host):\(server.port)/messages")!)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        request.authenticate()
        request.disablePersistenceForTests()
        let bodyJSON = #"""
            {"model":"fake","max_tokens":16,"stream":true,"messages":[{"role":"user","content":"hi"}]}
            """#
        request.httpBody = bodyJSON.data(using: .utf8)

        let (data, resp) = try await URLSession.shared.data(for: request)
        let status = (resp as? HTTPURLResponse)?.statusCode ?? -1
        let body = String(decoding: data, as: UTF8.self)
        #expect(status == 200)
        // Both tool_use blocks are emitted, with one shared tool_use stop.
        #expect(body.contains("\"name\":\"get_weather\""))
        #expect(body.contains("\"name\":\"get_time\""))
        let stopCount = body.components(separatedBy: "\"stop_reason\":\"tool_use\"").count - 1
        #expect(stopCount == 1)
    }

    // MARK: - OpenResponses context + streaming (`/responses`)

    @Test func openresponses_previous_response_id_prepends_stored_context() async throws {
        final class ContextEchoEngine: ChatEngineProtocol, @unchecked Sendable {
            private let lock = NSLock()
            private var callCount = 0
            private let codeword = "PR1173-PREVCTX-UNIT"

            func streamChat(request: ChatCompletionRequest) async throws -> AsyncThrowingStream<
                String, Error
            > {
                fatalError("not used")
            }

            func streamResponses(request: ResponsesInferenceRequest) async throws -> AsyncThrowingStream<ResponsesGenerationEvent, Error> {
                httpFixtureResponseEvents(try await completeChat(request: request.chatCompletionsCompatibilityRequest()))
            }

            func completeChat(request: ChatCompletionRequest) async throws -> ChatCompletionResponse {
                let output: String = lock.withLock {
                    defer { callCount += 1 }
                    if callCount == 0 {
                        return "ACK"
                    }
                    let joined = request.messages.compactMap(\.content).joined(separator: "\n")
                    return joined.contains(codeword) ? codeword : "NO_CONTEXT"
                }
                let choice = ChatChoice(
                    index: 0,
                    message: ChatMessage(role: "assistant", content: output),
                    finish_reason: "stop"
                )
                return ChatCompletionResponse(
                    id: "chatcmpl-test",
                    created: 1,
                    model: "fake",
                    choices: [choice],
                    usage: Usage(prompt_tokens: 1, completion_tokens: 1, total_tokens: 2),
                    system_fingerprint: nil
                )
            }
        }

        let server = try await startChatStreamingTestServer(with: ContextEchoEngine())
        defer { Task { await server.shutdown() } }

        func post(_ json: String) async throws -> OpenResponsesResponse {
            var request = URLRequest(url: URL(string: "http://\(server.host):\(server.port)/responses")!)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.authenticate()
            request.disablePersistenceForTests()
            request.httpBody = json.data(using: .utf8)
            let (data, resp) = try await URLSession.shared.data(for: request)
            #expect((resp as? HTTPURLResponse)?.statusCode == 200)
            return try JSONDecoder().decode(OpenResponsesResponse.self, from: data)
        }

        let first = try await post(
            #"""
            {"model":"fake","input":"Remember PR1173-PREVCTX-UNIT. Reply ACK.","stream":false}
            """#
        )
        #expect(first.output_text == "ACK")

        let second = try await post(
            """
            {"model":"fake","previous_response_id":"\(first.id)","input":"What was the codeword?","stream":false}
            """
        )
        #expect(second.output_text == "PR1173-PREVCTX-UNIT")
    }

    // MARK: - OpenResponses streaming (`/responses?stream=true`)

    @Test func openresponses_sse_emits_reasoning_summary_text_events() async throws {
        struct ReasoningThenTextEngine: ChatEngineProtocol {
            func streamChat(request: ChatCompletionRequest) async throws -> AsyncThrowingStream<
                String, Error
            > {
                AsyncThrowingStream { continuation in
                    continuation.yield(StreamingReasoningHint.encode("considering..."))
                    continuation.yield("answer")
                    continuation.finish()
                }
            }
            func completeChat(request: ChatCompletionRequest) async throws -> ChatCompletionResponse {
                fatalError("not used")
            }
        }
        let server = try await startChatStreamingTestServer(with: ReasoningThenTextEngine())
        defer { Task { await server.shutdown() } }

        var request = URLRequest(url: URL(string: "http://\(server.host):\(server.port)/responses")!)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        request.authenticate()
        request.disablePersistenceForTests()
        let bodyJSON = #"""
            {"model":"fake","stream":true,"input":"hi"}
            """#
        request.httpBody = bodyJSON.data(using: .utf8)

        let (data, resp) = try await URLSession.shared.data(for: request)
        let status = (resp as? HTTPURLResponse)?.statusCode ?? -1
        let body = String(decoding: data, as: UTF8.self)
        #expect(status == 200)
        // Reasoning summary delta + done events fire, and the message
        // item still gets its text delta.
        #expect(body.contains("\"type\":\"response.reasoning_summary_text.delta\""))
        #expect(body.contains("\"delta\":\"considering...\""))
        #expect(body.contains("\"type\":\"response.reasoning_summary_text.done\""))
        #expect(body.contains("\"type\":\"response.output_text.delta\""))
        #expect(body.contains("\"delta\":\"answer\""))
    }

    @Test func openresponses_sse_uses_engine_stats_for_output_tokens() async throws {
        struct StatsEngine: ChatEngineProtocol {
            func streamChat(request: ChatCompletionRequest) async throws -> AsyncThrowingStream<
                String, Error
            > {
                AsyncThrowingStream { continuation in
                    continuation.yield(StreamingInputTokenHint.encode(7))
                    continuation.yield("answer")
                    continuation.yield(StreamingStatsHint.encode(tokenCount: 77, tokensPerSecond: 12.5))
                    continuation.finish()
                }
            }
            func completeChat(request: ChatCompletionRequest) async throws -> ChatCompletionResponse {
                fatalError("not used")
            }
        }
        let server = try await startChatStreamingTestServer(with: StatsEngine())
        defer { Task { await server.shutdown() } }

        var request = URLRequest(url: URL(string: "http://\(server.host):\(server.port)/responses")!)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        request.authenticate()
        request.disablePersistenceForTests()
        request.httpBody = #"""
            {"model":"fake","stream":true,"input":"hi"}
            """#.data(using: .utf8)

        let (data, resp) = try await URLSession.shared.data(for: request)
        let status = (resp as? HTTPURLResponse)?.statusCode ?? -1
        let body = String(decoding: data, as: UTF8.self)
        #expect(status == 200)
        #expect(body.contains("\"type\":\"response.completed\""))
        #expect(body.contains("\"output_tokens\":77"))
        #expect(!body.contains("\u{FFFE}"))
    }

    @Test func openresponses_sse_does_not_open_message_item_when_only_reasoning() async throws {
        struct OnlyReasoningEngine: ChatEngineProtocol {
            func streamChat(request: ChatCompletionRequest) async throws -> AsyncThrowingStream<
                String, Error
            > {
                AsyncThrowingStream { continuation in
                    continuation.yield(StreamingReasoningHint.encode("thinking only"))
                    continuation.finish()
                }
            }
            func completeChat(request: ChatCompletionRequest) async throws -> ChatCompletionResponse {
                fatalError("not used")
            }
        }
        let server = try await startChatStreamingTestServer(with: OnlyReasoningEngine())
        defer { Task { await server.shutdown() } }

        var request = URLRequest(url: URL(string: "http://\(server.host):\(server.port)/responses")!)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        request.authenticate()
        request.disablePersistenceForTests()
        let bodyJSON = #"""
            {"model":"fake","stream":true,"input":"hi"}
            """#
        request.httpBody = bodyJSON.data(using: .utf8)

        let (data, resp) = try await URLSession.shared.data(for: request)
        let status = (resp as? HTTPURLResponse)?.statusCode ?? -1
        let body = String(decoding: data, as: UTF8.self)
        #expect(status == 200)
        // Reasoning item opens and closes; no message item is added.
        #expect(body.contains("\"type\":\"response.reasoning_summary_text.delta\""))
        #expect(!body.contains("\"type\":\"response.output_text.delta\""))
        #expect(!body.contains("\"item\":{\"type\":\"message\""))
        #expect(body.contains("\"type\":\"response.completed\""))
    }

    @Test func openresponses_sse_emits_multi_tool_batch() async throws {
        struct MultiToolEngine: ChatEngineProtocol {
            func streamChat(request: ChatCompletionRequest) async throws -> AsyncThrowingStream<
                String, Error
            > {
                AsyncThrowingStream { continuation in
                    continuation.finish(
                        throwing: ServiceToolInvocations(
                            invocations: [
                                ServiceToolInvocation(
                                    toolName: "get_weather",
                                    jsonArguments: "{\"city\":\"SF\"}"
                                ),
                                ServiceToolInvocation(
                                    toolName: "get_time",
                                    jsonArguments: "{\"tz\":\"PT\"}"
                                ),
                            ]
                        )
                    )
                }
            }
            func completeChat(request: ChatCompletionRequest) async throws -> ChatCompletionResponse {
                fatalError("not used")
            }
        }
        let server = try await startChatStreamingTestServer(with: MultiToolEngine())
        defer { Task { await server.shutdown() } }

        var request = URLRequest(url: URL(string: "http://\(server.host):\(server.port)/responses")!)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        request.authenticate()
        request.disablePersistenceForTests()
        let bodyJSON = #"""
            {"model":"fake","stream":true,"input":"hi"}
            """#
        request.httpBody = bodyJSON.data(using: .utf8)

        let (data, resp) = try await URLSession.shared.data(for: request)
        let status = (resp as? HTTPURLResponse)?.statusCode ?? -1
        let body = String(decoding: data, as: UTF8.self)
        #expect(status == 200)
        // Two function_call items must surface; one final response.completed.
        #expect(body.contains("\"name\":\"get_weather\""))
        #expect(body.contains("\"name\":\"get_time\""))
        let completedCount = body.components(separatedBy: "\"type\":\"response.completed\"").count - 1
        #expect(completedCount == 1)
    }

    @Test func shutdown_during_active_stream_does_not_crash() async throws {
        struct SlowStreamEngine: ChatEngineProtocol {
            func streamChat(request: ChatCompletionRequest) async throws -> AsyncThrowingStream<
                String, Error
            > {
                AsyncThrowingStream { continuation in
                    Task {
                        for i in 0 ..< 20 {
                            try? await Task.sleep(nanoseconds: 50_000_000)
                            continuation.yield("chunk-\(i)")
                        }
                        continuation.finish()
                    }
                }
            }
            func completeChat(request: ChatCompletionRequest) async throws -> ChatCompletionResponse {
                fatalError("not used")
            }
        }

        let server = try await startChatStreamingTestServer(with: SlowStreamEngine())

        var request = URLRequest(
            url: URL(string: "http://\(server.host):\(server.port)/chat/completions")!
        )
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        request.authenticate()
        request.disablePersistenceForTests()
        let reqBody = ChatCompletionRequest(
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
        request.httpBody = try JSONEncoder().encode(reqBody)

        let streamTask = Task {
            try? await URLSession.shared.data(for: request)
        }

        try await Task.sleep(nanoseconds: 100_000_000)

        await server.shutdown()

        streamTask.cancel()
    }
}

// MARK: - Test server bootstrap

struct ChatStreamingTestServer {
    let group: MultiThreadedEventLoopGroup
    let channel: Channel
    let lease: HTTPServerTestLease
    let host: String
    let port: Int

    func shutdown() async {
        _ = try? await channel.close()
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            group.shutdownGracefully { _ in cont.resume() }
        }
        await lease.release()
    }
}

@discardableResult
func startChatStreamingTestServer(
    with engine: ChatEngineProtocol,
    trustLoopback: Bool = false
) async throws -> ChatStreamingTestServer {
    let lease = await HTTPServerTestLock.shared.acquire()
    let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
    do {
        let bootstrap = ServerBootstrap(group: group)
            .serverChannelOption(ChannelOptions.backlog, value: 256)
            .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .childChannelInitializer { channel in
                channel.pipeline.configureHTTPServerPipeline().flatMap {
                    channel.pipeline.addHandler(
                        HTTPHandler(
                            configuration: .default,
                            apiKeyValidator: TestAuth.validator,
                            eventLoop: channel.eventLoop,
                            chatEngine: engine,
                            trustLoopback: trustLoopback
                        )
                    )
                }
            }
            .childChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .childChannelOption(ChannelOptions.socketOption(.tcp_nodelay), value: 1)
            .childChannelOption(ChannelOptions.maxMessagesPerRead, value: 16)
            .childChannelOption(ChannelOptions.recvAllocator, value: AdaptiveRecvByteBufferAllocator())

        let ch = try await bootstrap.bind(host: "127.0.0.1", port: 0).get()
        let addr = ch.localAddress
        let port = addr?.port ?? 0
        return ChatStreamingTestServer(group: group, channel: ch, lease: lease, host: "127.0.0.1", port: port)
    } catch {
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            group.shutdownGracefully { _ in cont.resume() }
        }
        await lease.release()
        throw error
    }
}


/// Explicit compatibility only for complete-only test doubles. Production HTTP
/// inference calls the typed engine entry and never uses this helper.
private func httpFixtureResponseEvents(_ response: ChatCompletionResponse) -> AsyncThrowingStream<ResponsesGenerationEvent, Error> {
    AsyncThrowingStream { continuation in
        let message = response.choices.first?.message
        if let reasoning = message?.reasoning_content { continuation.yield(.reasoningDelta(reasoning)) }
        if let text = message?.content { continuation.yield(.outputTextDelta(text)) }
        let calls = (message?.tool_calls ?? []).map {
            ResponsesFunctionCall(id: "fc_" + $0.id, callID: $0.id, name: $0.function.name,
                arguments: $0.function.arguments, geminiThoughtSignature: $0.geminiThoughtSignature)
        }
        continuation.yield(.responseCompleted(.init(responseID: response.id, status: .completed,
            functionCalls: calls, tokenCount: response.usage.completion_tokens,
            tokensPerSecond: response.usage.tokens_per_second, unclosedReasoning: false,
            stopReason: response.choices.first?.finish_reason, promptTokensPerSecond: nil, mtp: nil,
            inputTokenCount: response.usage.prompt_tokens)))
        continuation.finish()
    }
}
