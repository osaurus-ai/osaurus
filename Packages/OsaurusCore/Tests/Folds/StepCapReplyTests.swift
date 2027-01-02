//
//  StepCapReplyTests.swift
//
//  The final request at the step cap. In agent mode (home conversation) and
//  router mode a model that still wants a tool makes the call as a call: it
//  isn't run, and the user reads text, never the call.
//

import Foundation
import Testing

@testable import OsaurusCore

@Suite(.serialized, .timeLimit(.minutes(1)))
@MainActor
struct StepCapReplyTests {
    /// Calls `calculate` on every request (or answers `finalAnswer` on the
    /// wrap-up request when set), saying `text` beside each call.
    private actor Engine: ResponsesEngineProtocol {
        let text: String
        let finalAnswer: String?
        let maxToolSteps: Int?
        private(set) var requests: [ResponsesInferenceRequest] = []

        init(text: String, finalAnswer: String? = nil, maxToolSteps: Int? = nil) {
            self.text = text
            self.finalAnswer = finalAnswer
            self.maxToolSteps = maxToolSteps
        }

        func streamResponses(request: ResponsesInferenceRequest) async throws
            -> AsyncThrowingStream<ResponsesGenerationEvent, Error>
        {
            let step = requests.count
            requests.append(request)
            let offered = request.tools?.isEmpty == false
            let wantsCall = offered && (maxToolSteps.map { step < $0 } ?? true)
            let calls =
                wantsCall
                ? [
                    ResponsesFunctionCall(
                        id: "fc_\(step)", callID: "call_\(step)", name: "calculate",
                        arguments: #"{"expression":"\#(step)+1"}"#)
                ] : []
            return AsyncThrowingStream { [text, finalAnswer] c in
                if !wantsCall {
                    c.yield(.outputTextDelta(finalAnswer ?? "answer"))
                } else if !text.isEmpty {
                    c.yield(.outputTextDelta(text))
                }
                c.yield(
                    .responseCompleted(
                        .init(
                            responseID: "resp_\(step)", status: .completed, functionCalls: calls, tokenCount: 1,
                            tokensPerSecond: 1, unclosedReasoning: false, stopReason: calls.isEmpty ? "stop" : "tool_calls",
                            promptTokensPerSecond: nil, mtp: nil)))
                c.yield(.drained)
                c.finish()
            }
        }
    }

    private func run(_ engine: Engine, mode: OrchestratorMode, home: Bool) async throws -> CapabilityClaimsTranscript {
        try await SandboxTestLock.runWithStoragePaths {
            await SubagentStoreTestLock.shared.acquire()
            defer { SubagentStoreTestLock.shared.release() }
            ConfigurationDomainBootstrap.registerBuiltIns()
            let before = DefaultAgentConfigurationStore.load()
            var config = before
            config.orchestratorMode = mode
            DefaultAgentConfigurationStore.save(config)
            defer { DefaultAgentConfigurationStore.save(before) }
            let conversation = home
                ? OrchestratorEvalConversation(
                    home: OrchestratorEvalHome(
                        conversation: HomeConversation(budget: FoldFixture.budget(8000)),
                        pass: FoldPass(writer: ScriptedFoldWriter(), episodes: nil), recall: FixedRecall(scores: [:])))
                : nil
            return await CapabilityClaimsEvaluator.runConversation(
                query: "Add these.", agentId: Agent.defaultId, maxIterations: 2, model: "fixture-model",
                conversation: conversation, engine: engine)
        }
    }

    @Test
    func aCallMadeAtTheCapIsNeitherRunNorShown() async throws {
        let engine = Engine(text: "")
        let transcript = try await run(engine, mode: .agent, home: true)
        let sent = await engine.requests
        try #require(sent.count == 3)
        let last = try #require(sent.last)
        #expect(last.tools?.map(\.function.name) == sent[0].tools?.map(\.function.name))
        #expect(last.toolChoice == .auto)
        #expect(last.input.last?.content?.contains(AgentToolLoop.iterationCapWrapUpNotice) == true)
        #expect(transcript.error == nil)
        #expect(transcript.toolCalls.count == 2)
        #expect(transcript.finalText == AgentToolLoop.iterationCapEmptyWrapUpText)
    }

    @Test
    func textBesideACallAtTheCapIsShown() async throws {
        let transcript = try await run(Engine(text: "One sum is still open."), mode: .agent, home: true)
        #expect(transcript.finalText == "One sum is still open.")
        #expect(transcript.toolCalls.count == 2)
    }

    @Test
    func routerModeDropsACallMadeAtTheCapAndShowsStandardMessage() async throws {
        let engine = Engine(text: "")
        let transcript = try await run(engine, mode: .router, home: false)
        let sent = await engine.requests
        try #require(sent.count == 3)
        let last = try #require(sent.last)
        #expect(last.tools?.map(\.function.name) == sent[0].tools?.map(\.function.name))
        #expect(last.toolChoice == .auto)
        #expect(last.input.last?.content?.contains(AgentToolLoop.iterationCapWrapUpNotice) == true)
        #expect(transcript.error == nil)
        #expect(transcript.toolCalls.count == 2)
        #expect(transcript.finalText == AgentToolLoop.iterationCapEmptyWrapUpText)
        #expect(!transcript.finalText.contains("<tool_call>"))
    }

    @Test
    func routerModeKeepsTextBesideACallAtTheCap() async throws {
        let transcript = try await run(Engine(text: "One sum is still open."), mode: .router, home: false)
        #expect(transcript.error == nil)
        #expect(transcript.finalText == "One sum is still open.")
        #expect(transcript.toolCalls.count == 2)
    }

    @Test
    func routerModeKeepsPlainTextAnswerAtTheCap() async throws {
        let engine = Engine(text: "", finalAnswer: "Final router answer.", maxToolSteps: 2)
        let transcript = try await run(engine, mode: .router, home: false)
        let sent = await engine.requests
        try #require(sent.count == 3)
        let last = try #require(sent.last)
        #expect(last.tools?.map(\.function.name) == sent[0].tools?.map(\.function.name))
        #expect(last.toolChoice == .auto)
        #expect(last.input.last?.content?.contains(AgentToolLoop.iterationCapWrapUpNotice) == true)
        #expect(transcript.error == nil)
        #expect(transcript.toolCalls.count == 2)
        #expect(transcript.finalText == "Final router answer.")
    }
}
