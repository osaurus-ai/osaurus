//
//  SubagentRunOptionsTests.swift
//  OsaurusCore
//
//  The opt-in `AgentSubagentRunOptions` (history shaping, announced-call
//  recovery, wrap-up at the step cap) against a scripted model stream, plus
//  the defaults that keep `spawn` unchanged.
//

import Foundation
import Testing

@testable import OsaurusCore

@Suite("Subagent run options", .timeLimit(.minutes(1)))
struct SubagentRunOptionsTests {
    private actor ScriptedModel {
        enum Step {
            case text(String)
            case call(String, String)
        }

        private var steps: [Step]
        private(set) var requests: [ResponsesInferenceRequest] = []
        private(set) var executions: [String] = []

        init(_ steps: [Step]) { self.steps = steps }

        func stream(_ request: ResponsesInferenceRequest) -> AsyncThrowingStream<ResponsesGenerationEvent, Error> {
            requests.append(request)
            let n = requests.count
            let step = steps.isEmpty ? .text("Finished.") : steps.removeFirst()
            let (stream, producer) = AsyncThrowingStream<ResponsesGenerationEvent, Error>.makeStream()
            var calls: [ResponsesFunctionCall] = []
            switch step {
            case .text(let text):
                producer.yield(.outputTextDelta(text))
            case .call(let name, let arguments):
                let call = ResponsesFunctionCall(id: "fc_\(n)", callID: "call_\(n)", name: name, arguments: arguments)
                producer.yield(.functionCallAdded(call))
                calls = [call]
            }
            producer.yield(
                .responseCompleted(
                    .init(
                        responseID: "resp_\(n)",
                        status: .completed,
                        functionCalls: calls,
                        tokenCount: 4,
                        tokensPerSecond: 20,
                        unclosedReasoning: false,
                        stopReason: calls.isEmpty ? "stop" : "tool_calls",
                        promptTokensPerSecond: 100,
                        mtp: nil,
                        inputTokenCount: 50
                    )
                )
            )
            producer.yield(.drained)
            producer.finish()
            return stream
        }

        func execute(_ call: ServiceToolInvocation) -> String {
            executions.append(call.toolName)
            return Self.result(for: executions.count)
        }

        static func result(for n: Int) -> String {
            "[ok] click [\(n)] button \"Next\" -> page changed\n[page] Step \(n) | https://example.com/\(n) | screen 1 of 1\n## Page \(n)\n[/page]"
        }
    }

    private static let toolSpec = Tool(
        type: "function",
        function: ToolFunction(name: "browser_click", description: nil, parameters: nil)
    )

    private func run(
        _ model: ScriptedModel,
        maxIterations: Int = 6,
        options: AgentSubagentRunOptions = AgentSubagentRunOptions(),
        endsRun: (@Sendable (ServiceToolInvocation, String) -> Bool)? = nil
    ) async throws -> AgentSubagentRunResult {
        try await AgentSubagentRunner.run(
            modelName: "run-options-fixture",
            seedMessages: [
                ChatMessage(role: "system", content: "You browse."),
                ChatMessage(role: "user", content: "Click through the pages."),
            ],
            maxTokens: 64,
            admissionPositionLimit: 16_384,
            maxIterations: maxIterations,
            deadline: Date().addingTimeInterval(20),
            sessionId: "run-options-\(UUID().uuidString)",
            toolset: AgentSubagentToolset(specs: [Self.toolSpec], execute: { await model.execute($0) }),
            endsRun: endsRun,
            options: options,
            responsesStreamProvider: { request in await model.stream(request) }
        )
    }

    // MARK: - Defaults

    @Test func byDefaultAnAnnouncementIsTheFinalAnswer() async throws {
        let model = ScriptedModel([.text("Let me click the next button:")])
        let result = try await run(model)
        #expect(result.exit == .finalResponse)
        #expect(result.digest == "Let me click the next button:")
        #expect(await model.requests.count == 1)
    }

    @Test func byDefaultTheStepCapReturnsNoDigest() async throws {
        let model = ScriptedModel(Array(repeating: .call("browser_click", "{}"), count: 5))
        let result = try await run(model, maxIterations: 2)
        #expect(result.exit == .iterationCapReached)
        #expect(result.digest == nil)
        #expect(await model.requests.count == 2)
    }

    @Test func byDefaultEveryToolResultStaysInTheHistory() async throws {
        let model = ScriptedModel([.call("browser_click", "{}"), .call("browser_click", "{}"), .text("Done.")])
        _ = try await run(model)
        let last = try #require(await model.requests.last)
        let tools = last.input.filter { $0.role == "tool" }.compactMap(\.content)
        #expect(tools == [ScriptedModel.result(for: 1), ScriptedModel.result(for: 2)])
    }

    // MARK: - recoverAnnouncedToolCalls

    @Test func anAnnouncedCallGetsAnotherTurn() async throws {
        let model = ScriptedModel([
            .text("Let me click the next button:"),
            .call("browser_click", "{}"),
            .text("I clicked through. The last page is Page 1."),
        ])
        let result = try await run(model, options: AgentSubagentRunOptions(recoverAnnouncedToolCalls: true))
        #expect(result.exit == .finalResponse)
        #expect(result.digest == "I clicked through. The last page is Page 1.")
        #expect(await model.executions == ["browser_click"])
        #expect(result.iterations <= 3, "the recovered announcement is not charged as a step")
    }

    @Test func anAnswerIsStillAnAnswer() async throws {
        let model = ScriptedModel([.text("The price is $12.")])
        let result = try await run(model, options: AgentSubagentRunOptions(recoverAnnouncedToolCalls: true))
        #expect(result.exit == .finalResponse)
        #expect(result.digest == "The price is $12.")
        #expect(await model.requests.count == 1)
    }

    // MARK: - historyShaper

    @Test func theBrowserShaperKeepsOnlyTheLatestPageViewWhole() async throws {
        let model = ScriptedModel([.call("browser_click", "{}"), .call("browser_click", "{}"), .text("Done.")])
        _ = try await run(model, options: BrowserUseKind.runOptions)
        let last = try #require(await model.requests.last)
        let tools = last.input.filter { $0.role == "tool" }.compactMap(\.content)
        #expect(tools.count == 2)
        #expect(
            tools[0]
                == "[ok] click [1] button \"Next\" -> page changed\n"
                + "(earlier page Step 1: text only, its controls are gone)\n## Page 1",
            "older page views keep their text only"
        )
        #expect(tools[1] == ScriptedModel.result(for: 2), "the latest page view is intact")
    }

    @Test func shapingLeavesResultsWithoutAPageViewAlone() {
        let messages = [
            ChatMessage(role: "user", content: "[page] not a tool result [/page]"),
            ChatMessage(role: "tool", content: "click [3] failed: disabled", tool_calls: nil, tool_call_id: "a"),
            ChatMessage(role: "tool", content: ScriptedModel.result(for: 1), tool_calls: nil, tool_call_id: "b"),
        ]
        let shaped = BrowserUseKind.shapeHistory(messages)
        #expect(shaped.map(\.content) == messages.map(\.content))
    }

    // MARK: - wrapUpOnIterationCap

    @Test func theStepCapEndsWithAWrittenAccount() async throws {
        let model = ScriptedModel([
            .call("browser_click", "{}"), .call("browser_click", "{}"),
            .text("I reached Page 2 of the checkout; payment is still left."),
        ])
        let result = try await run(
            model,
            maxIterations: 2,
            options: AgentSubagentRunOptions(wrapUpOnIterationCap: "Out of steps. Report.")
        )
        #expect(result.exit == .iterationCapReached)
        #expect(result.digest == "I reached Page 2 of the checkout; payment is still left.")
        let requests = await model.requests
        #expect(requests.count == 3)
        let wrapUp = try #require(requests.last)
        #expect(wrapUp.tools == nil, "the wrap-up step offers no tools")
        #expect(wrapUp.input.last?.content == "Out of steps. Report.")
        #expect(requests.dropLast().allSatisfy { $0.tools?.isEmpty == false })
    }

    @Test func aWrapUpThatStillCallsAToolLeavesNoDigest() async throws {
        let model = ScriptedModel(Array(repeating: .call("browser_click", "{}"), count: 4))
        let result = try await run(
            model,
            maxIterations: 1,
            options: AgentSubagentRunOptions(wrapUpOnIterationCap: "Out of steps.")
        )
        #expect(result.exit == .iterationCapReached)
        #expect(result.digest == nil)
        #expect(await model.executions.count == 1, "the wrap-up step never runs a tool")
    }

    // MARK: - endsRun (browser_done)

    @Test func aFinishToolEndsTheRun() async throws {
        let model = ScriptedModel([.call("browser_click", "{}"), .call("browser_done", #"{"summary":"ok"}"#)])
        let result = try await run(
            model,
            endsRun: { invocation, _ in invocation.toolName == "browser_done" }
        )
        #expect(result.exit == .endedBySurface)
        #expect(await model.requests.count == 2)
    }
}
