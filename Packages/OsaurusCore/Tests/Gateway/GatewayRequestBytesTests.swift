//
//  GatewayRequestBytesTests.swift
//
//  Drives one gateway case to its iteration cap with a scripted engine and
//  compares every request it sent: the system prompt (which holds the
//  capability index) and the tool schema (which holds the hot set) must be
//  the same bytes each time. No model runs.
//

import Foundation
import Testing

@testable import OsaurusCore

@Suite(.serialized, .timeLimit(.minutes(1)))
@MainActor
struct GatewayRequestBytesTests {
    /// Calls `capability` with a different description each time, then answers.
    private actor Engine: ResponsesEngineProtocol {
        let toolSteps: Int
        private(set) var requests: [ResponsesInferenceRequest] = []

        init(toolSteps: Int) { self.toolSteps = toolSteps }

        func streamResponses(request: ResponsesInferenceRequest) async throws
            -> AsyncThrowingStream<ResponsesGenerationEvent, Error>
        {
            let step = requests.count
            requests.append(request)
            let names = ["bytes_stub_weather", "bytes_stub_atlas", "bytes_stub_hot"]
            let calls =
                step < toolSteps
                ? [
                    ResponsesFunctionCall(
                        id: "fc_\(step)", callID: "call_\(step)", name: CapabilityGatewayTool.toolName,
                        arguments: #"{"action":"describe","name":"\#(names[step % names.count])"}"#)
                ] : []
            return AsyncThrowingStream { c in
                if calls.isEmpty { c.yield(.outputTextDelta("answer")) }
                c.yield(
                    .responseCompleted(
                        .init(
                            responseID: "resp_\(step)", status: .completed, functionCalls: calls,
                            tokenCount: 1, tokensPerSecond: 1, unclosedReasoning: false,
                            stopReason: calls.isEmpty ? "stop" : "tool_calls", promptTokensPerSecond: nil, mtp: nil)))
                c.yield(.drained)
                c.finish()
            }
        }
    }

    private static let stubs = ["bytes_stub_weather", "bytes_stub_atlas", "bytes_stub_hot"].map {
        EvalStubTools.Spec(
            name: $0, description: "Stub \($0).",
            parameters: .object(["type": .string("object"), "properties": .object([:])]), kind: .mcp)
    }

    private func requests(toolSteps: Int, maxIterations: Int) async throws -> [ResponsesInferenceRequest] {
        ConfigurationDomainBootstrap.registerBuiltIns()
        let before = DefaultAgentConfigurationStore.load()
        var config = before
        config.orchestratorMode = .agent
        config.capabilityHotSet = ["bytes_stub_hot"]
        DefaultAgentConfigurationStore.save(config)
        let installed = EvalStubTools.install(Self.stubs)
        CapabilityIndexStore.idleRebuild()
        defer {
            EvalStubTools.uninstall(installed)
            CapabilityIndexStore._resetForTests()
            DefaultAgentConfigurationStore.save(before)
        }
        let engine = Engine(toolSteps: toolSteps)
        let transcript = await OrchestratorCapabilityExposure.$current.withValue(.gateway) {
            await CapabilityClaimsEvaluator.runConversation(
                query: "Where is Oslo?", agentId: Agent.defaultId, maxIterations: maxIterations,
                model: "fixture-model", engine: engine)
        }
        #expect(transcript.error == nil)
        return await engine.requests
    }

    private func encoded<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(value)
    }

    @Test
    func systemPromptIndexAndHotSetAreTheSameBytesOnEveryRequest() async throws {
        try await SandboxTestLock.runWithStoragePaths {
            await SubagentStoreTestLock.shared.acquire()
            defer { SubagentStoreTestLock.shared.release() }
            let sent = try await requests(toolSteps: 4, maxIterations: 4)
            try #require(sent.count == 5)
            let system = try sent.map { try encoded(#require($0.input.first)) }
            #expect(Set(system).count == 1)
            #expect(sent[0].input.first?.content?.contains("- bytes_stub_weather (mcp): Stub bytes_stub_weather.") == true)

            let withTools = sent.dropLast()
            let tools = try withTools.map { try encoded($0.tools ?? []) }
            #expect(Set(tools).count == 1)
            #expect(sent[0].tools?.contains { $0.function.name == "bytes_stub_hot" } == true)
            // The wrap-up request after the cap is sent without the schema.
            #expect(sent.last?.tools?.isEmpty ?? true)
        }
    }
}
