import Foundation
import Testing

@testable import OsaurusCore

@Suite("Agent evaluation typed Responses", .serialized, .timeLimit(.minutes(1)))
@MainActor
struct ResponsesAgentEvaluationStepTests {
    private actor Engine: ResponsesEngineProtocol {
        let scripts: [[ResponsesGenerationEvent]]
        let close: Bool
        let error: NSError?
        private(set) var requests: [ResponsesInferenceRequest] = []
        init(_ events: [ResponsesGenerationEvent], close: Bool = false, error: NSError? = nil) {
            self.scripts = [events]; self.close = close; self.error = error
        }
        init(scripts: [[ResponsesGenerationEvent]], close: Bool = false) {
            self.scripts = scripts; self.close = close; self.error = nil
        }
        func streamResponses(request: ResponsesInferenceRequest) async throws
            -> AsyncThrowingStream<ResponsesGenerationEvent, Error>
        {
            let index = requests.count
            requests.append(request)
            let events = scripts[min(index, scripts.count - 1)], close = self.close, error = self.error
            return AsyncThrowingStream { continuation in
                events.forEach { continuation.yield($0) }
                if let error { continuation.finish(throwing: error) }
                else if close { continuation.finish() }
            }
        }
    }
    private let item: JSONValue = .object([
        "type": .string("message"), "id": .string("msg_eval"), "phase": .string("commentary"),
        "future_field": .object(["kept": .bool(true)]),
    ])
    private func call(_ id: String) -> ResponsesFunctionCall {
        ResponsesFunctionCall(id: "fc_" + id, callID: id, name: "fixture", arguments: "{\"id\":\"\(id)\"}", geminiThoughtSignature: "sig_" + id)
    }
    private func row(
        calls: [ResponsesFunctionCall] = [], status: ResponsesGenerationCompletion.Status = .completed,
        stop: String = "stop", unclosed: Bool = false, measured: Bool = true,
        prefill: Double? = 900.123456789, visibleText: Bool = true, reasoning: Bool = true
    ) -> [ResponsesGenerationEvent] {
        var events: [ResponsesGenerationEvent] = []
        if visibleText { events.append(.outputTextDelta("Original answer.")) }
        if reasoning { events.append(.reasoningDelta("Original reasoning.")) }
        events.append(contentsOf: [
            .providerOutputItem(item), .reasoningItem(.init(id: "rs_eval", encryptedContent: "opaque")),
        ])
        if measured { events.insert(.inputTokenCount(90), at: 0) }
        events.append(.responseCompleted(.init(
            responseID: "resp_eval", status: status, functionCalls: calls,
            tokenCount: measured ? 17 : nil, tokensPerSecond: measured ? 41.987654321 : nil,
            unclosedReasoning: unclosed, stopReason: stop,
            promptTokensPerSecond: measured ? prefill : nil, mtp: nil
        )))
        return events
    }
    private func collect(_ events: [ResponsesGenerationEvent]) async throws -> ResponsesGenerationResult {
        try await ResponsesEvaluationStep.collect(engine: Engine(events), request: ResponsesInferenceRequest(model: "fixture", input: []))
    }

    @Test func onlyAProvidersOwnErrorsAreWorthSendingAStepAgain() {
        #expect(
            AgentLoopEvaluator.providerRetryDelay(
                RemoteProviderServiceError.rateLimited(retryAfter: 2, statusCode: 429)) == 2)
        #expect(
            AgentLoopEvaluator.providerRetryDelay(
                RemoteProviderServiceError.rateLimited(retryAfter: 600, statusCode: 503)) == 60,
            "a long hint is capped")
        #expect(
            AgentLoopEvaluator.providerRetryDelay(
                RemoteProviderServiceError.rateLimited(retryAfter: nil, statusCode: 429)) == 5)
        #expect(AgentLoopEvaluator.providerRetryDelay(URLError(.networkConnectionLost)) == 5)
        #expect(AgentLoopEvaluator.providerRetryDelay(URLError(.badURL)) == nil)
        #expect(
            AgentLoopEvaluator.providerRetryDelay(
                RemoteProviderServiceError.requestFailed("HTTP 502: The model is currently unavailable.")) == 30)
        #expect(
            AgentLoopEvaluator.providerRetryDelay(
                RemoteProviderServiceError.requestFailed("HTTP 400: `tools` is not valid.")) == nil,
            "a request the provider refuses is refused again")
        #expect(AgentLoopEvaluator.providerRetryDelay(RemoteProviderServiceError.outputTruncated(finishReason: "length")) == nil)
        #expect(AgentLoopEvaluator.providerRetryDelay(CancellationError()) == nil)
        let throttled = RemoteProviderServiceError.rateLimited(retryAfter: 2, statusCode: 429)
        #expect(
            (0 ... 6).map { AgentLoopEvaluator.providerRetryDelay(throttled, attempt: $0) } == [2, 4, 8, 16, 32, 60, 60],
            "a provider that is still busy is given longer each time")
    }

    @Test func wholeBatchAndNativeReasoningAreRetainedAtLogicalCompletion() async throws {
        let response = try await collect(row(calls: [call("first"), call("second")]))
        let classification = try ResponsesEvaluationStep.classify(response, toolsWereOffered: true)
        guard case .toolCalls(let calls) = classification else {
            Issue.record("Whole completed batch must be dispatchable"); return
        }
        #expect(calls.map(\.toolCallId) == ["first", "second"])
        #expect(calls.map(\.geminiThoughtSignature) == ["sig_first", "sig_second"])
        let assistant = try response.completedAssistantInput()
        #expect(assistant.responses_output_items == [item])
        #expect(assistant.reasoning_content == "Original reasoning.")
        #expect(assistant.reasoning_item_id == "rs_eval" && assistant.reasoning_encrypted == "opaque")
        #expect(assistant.tool_calls?.map(\.id) == ["first", "second"])
        #expect(response.inputTokenCount == 90 && response.completion.tokenCount == 17)
        #expect(response.completion.tokensPerSecond == 41.987654321)
        #expect(response.completion.promptTokensPerSecond == 900.123456789)
    }

    @Test func incompleteUnclosedAndDuplicateIDsCannotDispatch() async throws {
        let length = try await collect(row(calls: [call("first")], status: .incomplete, stop: "length"))
        if case .lengthExhausted = try ResponsesEvaluationStep.classify(length, toolsWereOffered: true) {} else {
            Issue.record("Length must remain incomplete")
        }
        let unclosed = try await collect(row(calls: [call("first")], unclosed: true))
        if case .incompleteReasoning = try ResponsesEvaluationStep.classify(unclosed, toolsWereOffered: true) {} else {
            Issue.record("Unclosed reasoning must not dispatch")
        }
        for events in [
            row(status: .cancelled), row(status: .incomplete, stop: "other"),
            row(calls: [call("duplicate"), call("duplicate")]), row(calls: [call("")]),
        ] {
            let response = try await collect(events)
            #expect(throws: ResponsesEvaluationStep.Failure.self) {
                _ = try ResponsesEvaluationStep.classify(response, toolsWereOffered: true)
            }
        }
    }

    @Test func sparseUsageAndNaturallyCompletedWrapupStayDistinct() async throws {
        let response = try await collect(row(measured: false))
        #expect(response.inputTokenCount == nil && response.completion.tokenCount == nil)
        #expect(response.completion.tokensPerSecond == nil && response.completion.promptTokensPerSecond == nil)
        try ResponsesEvaluationStep.requireNaturalFinal(response)
        for events in [row(status: .incomplete, stop: "length"), row(status: .cancelled), row(calls: [call("tool")]), row(unclosed: true)] {
            let partial = try await collect(events)
            #expect(throws: ResponsesEvaluationStep.Failure.self) {
                try ResponsesEvaluationStep.requireNaturalFinal(partial)
            }
        }
    }

    @Test func cacheShapeFixtureIsExplicitAndDoesNotReplayContradictoryOpaqueItems() async throws {
        let response = try await collect(row(calls: [call("original_model_call")]))
        let fixture = CacheProofEvaluator.scriptedDiagnosticAssistant(response, calls: [ToolCall(
            id: "call_eval_probe_1", type: "function", function: ToolCallFunction(name: "eval_probe", arguments: "{\"step\":1}")
        )])
        #expect(fixture.tool_calls?.first?.id == "call_eval_probe_1")
        #expect(fixture.reasoning_content == "Original reasoning.")
        #expect(fixture.responses_output_items == nil)
        #expect(fixture.reasoning_item_id == nil && fixture.reasoning_encrypted == nil)
        #expect(response.completion.functionCalls.first?.callID == "original_model_call")
        #expect(response.providerOutputItems == [item])
    }

    @Test func missingCompletionAndFailedStreamEndRemainErrors() async throws {
        let empty = Engine([], close: true)
        do {
            _ = try await ResponsesEvaluationStep.collect(engine: empty, request: ResponsesInferenceRequest(model: "fixture", input: []))
            Issue.record("EOF without a terminal event must throw")
        } catch {}
        let cleanup = Engine(row(), error: NSError(domain: "fixture-cleanup", code: 7))
        do {
            _ = try await ResponsesEvaluationStep.collect(engine: cleanup, request: ResponsesInferenceRequest(model: "fixture", input: []), endAt: .streamEnd)
            Issue.record("Stream-end observation must surface cleanup failure")
        } catch {
            #expect((error as NSError).domain == "fixture-cleanup")
        }
    }

    @Test(arguments: [false, true])
    func actualAgentLoopAndCapabilityDriversUseBundleDefaultsAndSparseUsage(_ streaming: Bool) async throws {
        let agentEngine = Engine(row(measured: false))
        let transcript = await AgentLoopEvaluator.runConversation(
            task: "Fixture response with no tool execution", workspace: URL(fileURLWithPath: "/tmp"),
            agentId: UUID(), maxIterations: 1, model: "fixture-model", contextWindowOverride: 16384,
            streaming: streaming, useHostFolder: false, engine: agentEngine
        )
        #expect(transcript.error == nil && transcript.finalText == "Original answer.")
        #expect(transcript.completionTokens == nil && transcript.decodeTokensPerSecond == nil)
        let request = try #require(await agentEngine.requests.first)
        #expect(request.generation.temperature == nil && request.generation.maxOutputTokens == nil)
        #expect(request.generation.topP == nil && request.generation.topK == nil)
        #expect(request.context.samplingParametersAreImplicit)

        let claimsEngine = Engine(row(measured: false))
        let claims = await CapabilityClaimsEvaluator.runConversation(
            query: "Fixture response with no tool execution", agentId: UUID(), maxIterations: 1,
            model: "fixture-model", engine: claimsEngine
        )
        #expect(claims.error == nil && claims.finalText == "Original answer.")
        #expect(claims.completionTokens == nil && claims.decodeTokensPerSecond == nil)
        let claimsRequest = try #require(await claimsEngine.requests.first)
        #expect(claimsRequest.generation.maxOutputTokens == nil && claimsRequest.generation.temperature == nil)
    }

    @Test func cacheDriverPreservesNativeHistoryAndExplicitDiagnosticBudget() async throws {
        let engine = Engine(row(), close: true)
        let result = await CacheProofEvaluator.runConversation(
            queries: ["first", "second"], model: "fixture-model", maxTokens: 128, engine: engine
        )
        let requests = await engine.requests
        #expect(requests.count == 2)
        #expect(requests[0].generation.maxOutputTokens == 128)
        #expect(requests[0].generation.temperature == nil && requests[0].generation.topP == nil)
        let assistant = try #require(requests[1].input.first { $0.role == "assistant" })
        #expect(assistant.responses_output_items == [item])
        #expect(assistant.reasoning_content == "Original reasoning.")
        #expect(assistant.reasoning_item_id == "rs_eval" && assistant.reasoning_encrypted == "opaque")
        // No real MLX model is loaded. A missing-runtime skip is expected and
        // cannot turn these request/history assertions into cache-hit proof.
        #expect(result.visibleTurns.count == 2)
        #expect(result.turnMetrics?.count == 2)
        #expect(result.turnMetrics?.last?.modelResponseID == "resp_eval")
        #expect(result.turnMetrics?.last?.scriptedToolDiagnostic == false)
        #expect(result.turnMetrics?.last?.producerDrainStatus == "not_observed")
    }

    @Test func partialTerminalRowsDoNotReplayOrBecomeSuccessfulDriverAnswers() async {
        let engine = Engine(row(status: .cancelled))
        let result = await AgentLoopEvaluator.runConversation(
            task: "fixture", workspace: URL(fileURLWithPath: "/tmp"), agentId: UUID(),
            maxIterations: 1, model: "fixture-model", contextWindowOverride: 16384,
            useHostFolder: false, engine: engine
        )
        #expect(result.error != nil && result.exit == "errored")
        #expect(await engine.requests.count == 1)
        let claimsEngine = Engine(row(status: .incomplete, stop: "length"))
        let claims = await CapabilityClaimsEvaluator.runConversation(
            query: "fixture", agentId: UUID(), maxIterations: 1, model: "fixture-model", engine: claimsEngine
        )
        #expect(claims.error != nil)
        #expect(await claimsEngine.requests.count == 1)
    }

    @Test func reasoningOnlyStepGetsOneExactReplayLikeChat() async throws {
        let engine = Engine(scripts: [row(unclosed: true), row()])
        let result = await AgentLoopEvaluator.runConversation(
            task: "fixture", workspace: URL(fileURLWithPath: "/tmp"), agentId: UUID(),
            maxIterations: 1, model: "fixture-model", contextWindowOverride: 16384,
            useHostFolder: false, engine: engine
        )
        let requests = await engine.requests
        #expect(requests.count == 2)
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        #expect(
            try encoder.encode(requests[1].input) == encoder.encode(requests[0].input),
            "the retry replays the pre-attempt history verbatim")
        #expect(result.exit == "finalResponse" && result.finalText == "Original answer.")

        let exhausted = Engine(scripts: [row(unclosed: true)])
        let second = await AgentLoopEvaluator.runConversation(
            task: "fixture", workspace: URL(fileURLWithPath: "/tmp"), agentId: UUID(),
            maxIterations: 1, model: "fixture-model", contextWindowOverride: 16384,
            useHostFolder: false, engine: exhausted
        )
        #expect(await exhausted.requests.count == 2)
        #expect(second.exit == "incompleteReasoningExhausted")
    }

    /// A scripted follow-up is the person's next message in the same chat:
    /// it joins after the turn before it ends, with that turn's reply
    /// ahead of it in the history.
    @Test func followUpsRunAsLaterTurnsOfTheSameChat() async throws {
        let engine = Engine(scripts: [row(), row()])
        let result = await AgentLoopEvaluator.runConversation(
            task: "first message", workspace: URL(fileURLWithPath: "/tmp"), agentId: UUID(),
            maxIterations: 2, model: "fixture-model", contextWindowOverride: 16384,
            useHostFolder: false, followUps: ["second message"], engine: engine
        )
        let requests = await engine.requests
        #expect(requests.count == 2)
        let turns = requests[1].input.filter { $0.role != "system" }.map { "\($0.role): \($0.content ?? "")" }
        #expect(turns == ["user: first message", "assistant: Original answer.", "user: second message"])
        #expect(result.exit == "finalResponse" && result.finalText == "Original answer.")
        #expect(result.earlierReplies == ["Original answer."])
        #expect(result.iterations == 2)

        // A turn that does not end in a reply ends the run: the follow-up is never sent.
        let failing = Engine(row(status: .cancelled))
        let stopped = await AgentLoopEvaluator.runConversation(
            task: "first message", workspace: URL(fileURLWithPath: "/tmp"), agentId: UUID(),
            maxIterations: 2, model: "fixture-model", contextWindowOverride: 16384,
            useHostFolder: false, followUps: ["second message"], engine: failing
        )
        #expect(await failing.requests.count == 1)
        #expect(stopped.exit == "errored" && stopped.earlierReplies == nil)
    }

    @Test func lengthCutoffResampleReplaysOnlyReasoningOnlyCapsOnce() async throws {
        func run(_ scripts: [[ResponsesGenerationEvent]]) async -> (AgentLoopTranscript, [ResponsesInferenceRequest]) {
            let engine = Engine(scripts: scripts)
            let result = await AgentLoopEvaluator.runConversation(
                task: "fixture", workspace: URL(fileURLWithPath: "/tmp"), agentId: UUID(),
                maxIterations: 1, model: "fixture-model", contextWindowOverride: 16384,
                useHostFolder: false, engine: engine
            )
            return (result, await engine.requests)
        }
        let reasoningOnlyCap = row(stop: "length", visibleText: false)

        let (recovered, requests) = await run([reasoningOnlyCap, row()])
        #expect(requests.count == 2)
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        #expect(try encoder.encode(requests[1].input) == encoder.encode(requests[0].input))
        #expect(recovered.exit == "finalResponse" && recovered.finalText == "Original answer.")

        let (twice, twiceRequests) = await run([reasoningOnlyCap])
        #expect(twiceRequests.count == 2, "one resample per run")
        #expect(twice.exit == "lengthExhausted")

        let (visible, visibleRequests) = await run([row(stop: "length"), row()])
        #expect(visibleRequests.count == 1, "a cap after visible text is never replayed")
        #expect(visible.exit == "lengthExhausted")

        let (empty, emptyRequests) = await run([row(stop: "length", visibleText: false, reasoning: false), row()])
        #expect(emptyRequests.count == 1, "an empty length cutoff without reasoning is never replayed")
        #expect(empty.exit == "lengthExhausted")
    }

    @Test func laterCachedPrefillCannotFillMissingColdStepMeasurement() async throws {
        let engine = Engine(scripts: [row(calls: [call("fixture_call")], prefill: nil), row()])
        let result = await AgentLoopEvaluator.runConversation(
            task: "fixture", workspace: URL(fileURLWithPath: "/tmp"), agentId: UUID(),
            maxIterations: 2, model: "fixture-model", contextWindowOverride: 16384,
            useHostFolder: false, engine: engine
        )
        #expect(await engine.requests.count == 2)
        #expect(result.prefillTokensPerSecond == nil)
        let second = try #require((await engine.requests).last)
        let assistant = try #require(second.input.first { $0.role == "assistant" })
        #expect(assistant.responses_output_items == [item])
        #expect(assistant.tool_calls?.map(\.id) == ["fixture_call"])
        #expect(assistant.reasoning_content == "Original reasoning.")
    }


    /// A capped run scores what chat shows: one tool-free request carrying
    /// the step-limit notice, and the honest status text when it is blank.
    @Test func cappedRunWrapUpCarriesTheChatNoticeAndBlankFallback() async throws {
        func run(_ wrapUp: [ResponsesGenerationEvent]) async -> (AgentLoopTranscript, [ResponsesInferenceRequest]) {
            let engine = Engine(scripts: [row(calls: [call("fixture_call")]), wrapUp])
            let result = await AgentLoopEvaluator.runConversation(
                task: "fixture", workspace: URL(fileURLWithPath: "/tmp"), agentId: UUID(),
                maxIterations: 1, model: "fixture-model", contextWindowOverride: 16384,
                useHostFolder: false, engine: engine
            )
            return (result, await engine.requests)
        }
        let (capped, requests) = await run(row())
        #expect(requests.count == 2)
        let wrapUp = try #require(requests.last)
        #expect(wrapUp.tools == nil)
        #expect(wrapUp.input.last?.content?.contains(AgentToolLoop.iterationCapWrapUpNotice) == true)
        #expect(capped.exit == "iterationCapReached" && capped.finalText == "Original answer.")

        let (blank, _) = await run(row(visibleText: false))
        #expect(blank.exit == "iterationCapReached")
        #expect(blank.finalText == AgentToolLoop.iterationCapEmptyWrapUpText)
    }

    @Test func cappedAndFailedCacheRowsKeepEvidenceAndCannotSkipHideTheError() async {
        for script in [row(status: .incomplete, stop: "length"), [.outputTextDelta("partial without terminal")]] {
            let engine = Engine(script, close: true)
            let result = await CacheProofEvaluator.runConversation(
                queries: ["first", "must not run"], model: "fixture-model", maxTokens: 128, engine: engine
            )
            #expect(await engine.requests.count == 1)
            #expect(result.error != nil && result.skipReason == nil)
            #expect(result.visibleTurns.count == 1 && result.turnMetrics?.count == 1)
        }
    }

    @Test func diskSessionPreparationRunsOnlyAtRequestedBoundaries() async throws {
        let engine = Engine(row(), close: true)
        var preparedAfterRequestCounts: [Int] = []
        let result = await CacheProofEvaluator.runConversation(
            queries: ["one", "two", "three", "four"], model: "fixture-model",
            startNewSessionBeforeTurns: [2, 4], engine: engine,
            prepareNewSession: { model in
                #expect(model == "fixture-model")
                preparedAfterRequestCounts.append(await engine.requests.count)
            }
        )
        let requests = await engine.requests
        #expect(preparedAfterRequestCounts == [1, 3])
        #expect(requests.count == 4 && result.visibleTurns.count == 4)
        #expect(requests[1].input.count == 1 && requests[3].input.count == 1)
        #expect(requests[2].input.contains { $0.role == "assistant" })
        #expect(requests[0].sessionID != requests[1].sessionID)
        #expect(requests[1].sessionID == requests[2].sessionID)
        #expect(requests[2].sessionID != requests[3].sessionID)
    }

    @Test func failedDiskSessionPreparationRetainsPriorTurnAndStopsBeforeAnotherRequest() async {
        let engine = Engine(row(), close: true)
        let result = await CacheProofEvaluator.runConversation(
            queries: ["first", "must not run"], model: "fixture-model",
            startNewSessionBeforeTurns: [2], engine: engine,
            prepareNewSession: { _ in
                throw NSError(domain: "fixture", code: 1, userInfo: [
                    NSLocalizedDescriptionKey: "fixture model drain failed"
                ])
            }
        )
        #expect(await engine.requests.count == 1)
        #expect(result.visibleTurns == ["Original answer."])
        #expect(result.turnMetrics?.count == 1)
        #expect(result.error?.contains("fixture model drain failed") == true)
        #expect(result.skipReason == nil)
    }

    @Test func ordinaryFreshSessionDoesNotRequireModelUnload() async {
        let engine = Engine(row(), close: true)
        let result = await CacheProofEvaluator.runConversation(
            queries: ["one", "two"], model: "fixture-model",
            startNewSessionBeforeTurns: [2], engine: engine
        )
        #expect(await engine.requests.count == 2)
        #expect(result.error == nil)
        #expect(result.visibleTurns.count == 2)
    }

}
