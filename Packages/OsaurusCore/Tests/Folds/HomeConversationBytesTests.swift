//
//  HomeConversationBytesTests.swift
//
//  The KV cache contract, checked on what is actually sent. A long
//  conversation runs through the headless Orchestrator with a scripted
//  engine: tool calls, repeated calls, blank turns, and turns that hit the
//  cap. Between folds every request must be the previous one plus appended
//  bytes. No model runs.
//

import Foundation
import Testing

@testable import OsaurusCore

@Suite(.serialized, .timeLimit(.minutes(5)))
@MainActor
struct HomeConversationBytesTests {
    /// Plays a fixed list of steps per user turn, then answers.
    private actor Engine: ResponsesEngineProtocol {
        enum Step { case call(String), blank, answer }
        struct Sent: Sendable {
            let tools: Data
            let messages: [Data]
            let toolNames: [String]
            let generation: Int
        }

        private var plan: [Step] = []
        private var generation = 0
        private(set) var sent: [Sent] = []

        func start(_ steps: [Step], generation: Int) {
            plan = steps
            self.generation = generation
        }

        func streamResponses(request: ResponsesInferenceRequest) async throws
            -> AsyncThrowingStream<ResponsesGenerationEvent, Error>
        {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            sent.append(
                Sent(
                    tools: try encoder.encode(request.tools ?? []), messages: try request.input.map { try encoder.encode($0) },
                    toolNames: (request.tools ?? []).map(\.function.name), generation: generation))
            let number = sent.count
            var step = plan.isEmpty ? Step.answer : plan.removeFirst()
            if request.toolChoice == ToolChoiceOption.none { step = .answer }
            var calls: [ResponsesFunctionCall] = []
            var text = ""
            switch step {
            case .call(let expression):
                calls = [
                    ResponsesFunctionCall(
                        id: "fc_\(number)", callID: "call_\(number)", name: "calculate",
                        arguments: #"{"expression":"\#(expression)"}"#)
                ]
            case .blank: break
            case .answer: text = "Answer \(number). " + String(repeating: "word ", count: 120)
            }
            return AsyncThrowingStream { [calls, text] c in
                if !text.isEmpty { c.yield(.outputTextDelta(text)) }
                c.yield(
                    .responseCompleted(
                        .init(
                            responseID: "resp_\(number)", status: .completed, functionCalls: calls, tokenCount: 1,
                            tokensPerSecond: 1, unclosedReasoning: false, stopReason: calls.isEmpty ? "stop" : "tool_calls",
                            promptTokensPerSecond: nil, mtp: nil)))
                c.yield(.drained)
                c.finish()
            }
        }
    }

    @Test
    func everyRequestBetweenFoldsExtendsTheOneBefore() async throws {
        try await SandboxTestLock.runWithStoragePaths {
            await SubagentStoreTestLock.shared.acquire()
            defer { SubagentStoreTestLock.shared.release() }
            ConfigurationDomainBootstrap.registerBuiltIns()
            let before = DefaultAgentConfigurationStore.load()
            var config = before
            config.orchestratorMode = .agent
            DefaultAgentConfigurationStore.save(config)
            CapabilityIndexStore.idleRebuild()
            defer {
                CapabilityIndexStore._resetForTests()
                DefaultAgentConfigurationStore.save(before)
            }

            let engine = Engine()
            let home = OrchestratorEvalHome(
                conversation: HomeConversation(budget: FoldFixture.budget(5000)),
                pass: FoldPass(writer: ScriptedFoldWriter(), episodes: nil), recall: FixedRecall(scores: [1: 0.9, 2: 0.8]))
            let conversation = OrchestratorEvalConversation(home: home)
            let plans: [[Engine.Step]] = [
                [.answer],
                [.call("1+1"), .answer],
                [.call("2+2"), .call("2+2"), .call("2+2"), .call("2+2"), .answer],
                [.blank, .answer],
                [.call("1"), .call("2"), .call("3"), .call("4"), .call("5"), .call("6")],
            ]
            for turn in 0..<40 {
                if turn % 9 == 8 { await home.idle() }
                // A pressure pass happens inside the turn, before it is sent.
                let due = home.foldIsDue
                await engine.start(plans[turn % plans.count], generation: home.generation + (due ? 1 : 0))
                let transcript = await OrchestratorCapabilityExposure.$current.withValue(.gateway) {
                    await CapabilityClaimsEvaluator.runConversation(
                        query: "Question \(turn). " + String(repeating: "word ", count: 60), agentId: Agent.defaultId,
                        maxIterations: 4, model: "fixture-model", conversation: conversation, engine: engine)
                }
                #expect(transcript.error == nil)
            }

            let sent = await engine.sent
            #expect(home.passes.count >= 4)
            #expect(home.passes.contains { $0.trigger == "idle" } && home.passes.contains { $0.trigger == "pressure" })
            #expect(home.unpacks.contains { $0.attached != nil })
            #expect(Set(sent.map(\.tools)).count == 1, "the tool schema changed")
            #expect(sent[0].toolNames.contains(ReadFoldTool.toolName))
            #expect(Set(sent.map { $0.messages[0] }).count == 1, "the system prompt changed")
            var checked = 0
            for (index, (previous, next)) in zip(sent, sent.dropFirst()).enumerated() where previous.generation == next.generation {
                checked += 1
                #expect(next.messages.count >= previous.messages.count)
                let same = Array(next.messages.prefix(previous.messages.count)) == previous.messages
                #expect(same, "request \(index + 2) doesn't extend request \(index + 1)")
            }
            #expect(checked > 60)
            // Every notice kind was in play.
            let all = String(decoding: Data((sent.last?.messages ?? []).joined()), as: UTF8.self)
            let ever = sent.map { String(decoding: Data($0.messages.joined()), as: UTF8.self) }.joined()
            #expect(ever.contains(AgentToolLoop.budgetWarningNotice(remaining: 1, maxIterations: 4).prefix(30)))
            #expect(all.contains("[Folded topic F"))
        }
    }

    @Test
    func readFoldIsOfferedOnlyInAHomeConversation() async throws {
        try await SandboxTestLock.runWithStoragePaths {
            let before = DefaultAgentConfigurationStore.load()
            var config = before
            config.orchestratorMode = .agent
            DefaultAgentConfigurationStore.save(config)
            defer { DefaultAgentConfigurationStore.save(before) }
            func names() async -> (tools: [String], prompt: String) {
                let context = await SystemPromptComposer.composeChatContext(
                    agentId: Agent.defaultId, executionMode: .none, model: "fixture-model", query: "hi", messages: [])
                return (context.tools.map(\.function.name), context.prompt)
            }
            let without = await names()
            #expect(!without.tools.contains(ReadFoldTool.toolName))
            #expect(!without.prompt.contains(ReadFoldTool.toolName))
            let home = HomeConversation(budget: FoldFixture.budget(2000))
            let with = await ReadFoldTool.$conversation.withValue(home) { await names() }
            #expect(with.tools.contains(ReadFoldTool.toolName))
            #expect(with.prompt.contains(ReadFoldTool.toolName))
        }
    }
}
