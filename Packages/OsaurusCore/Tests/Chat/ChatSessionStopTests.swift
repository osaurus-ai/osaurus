import AppKit
import Foundation
import Testing

@testable import OsaurusCore

@Suite(.serialized)
@MainActor
struct ChatSessionStopTests {
    private static let asyncTimeout: Duration = .seconds(10)

    @Test func escapeStopsTheStreamAndAllowsTheNextSendInTheSameWindow() async throws {
        try await ChatHistoryTestStorage.run {
            enableDefaultAgentTools(warmModelsOnLoad: false)
            let state = ChatWindowState(windowId: UUID(), agentId: Agent.defaultId)
            let panel = ChatPanel(contentRect: .zero, styleMask: [.titled, .closable], backing: .buffered, defer: false)
            panel.isReleasedWhenClosed = false
            defer {
                state.cleanup()
                panel.close()
            }
            let escape = try #require(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: panel.windowNumber,
                context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53))
            let session = state.session
            session.toolsDisabledForTestingOverride = true
            session.forceChatEngineRouteForTests = true
            session.selectedModel = "input-metadata-ui-test"
            let engine = InputMetadataChatEngine()
            session.chatEngineFactory = { _ in engine }
            session.send("First")
            try await waitUntil(timeout: Self.asyncTimeout) { session.turns.last?.inputTokenCount == 2072 }
            let task = try #require(session.currentSendTaskForTesting)
            #expect(ChatView.routeEscape(escape, in: panel, state: state) == nil)
            await task.value
            await engine.finishAnswer()
            #expect(!session.isSendActiveForComposer)
            #expect(session.turns.last?.terminalStopReason == "cancelled")
            #expect(await engine.requestText.count == 1)
            #expect(state.session === session)
            session.send("Second")
            try await waitUntil(timeout: Self.asyncTimeout) { session.turns.last?.inputTokenCount == 2072 }
            let followup = try #require(session.currentSendTaskForTesting)
            await engine.finishAnswer()
            await followup.value
            #expect(session.turns.last?.terminalStopReason == "stop")
            #expect(await engine.requestText.count == 2)
        }
    }

    @Test
    func preparedInputMetadataNeverBecomesTextOrStartsOutputTiming() async throws {
        try await ChatHistoryTestStorage.run {
            enableDefaultAgentTools(warmModelsOnLoad: false)
            let session = ChatSession()
            session.toolsDisabledForTestingOverride = true
            session.forceChatEngineRouteForTests = true
            session.selectedModel = "input-metadata-ui-test"
            let engine = InputMetadataChatEngine()
            session.chatEngineFactory = { _ in engine }

            for index in 0 ..< 2 {
                session.send(index == 0 ? "Describe the image." : "Explain that answer.")
                try await waitUntil(timeout: Self.asyncTimeout) {
                    session.turns.last?.role == .assistant && session.turns.last?.inputTokenCount == 2072
                }
                let pending = try #require(session.turns.last)
                #expect(pending.contentIsEmpty)
                #expect(pending.thinkingIsBlank)
                #expect(pending.timeToFirstToken == nil)
                #expect(pending.generationTokenCount == nil)
                await engine.finishAnswer()
                try await waitUntil(timeout: Self.asyncTimeout) { !session.isSendActiveForComposer }
                let finished = try #require(session.turns.last)
                #expect(finished.content == "The image contains a red square.")
                #expect(finished.inputTokenCount == 2072, "terminal stats without input usage must preserve prepared usage")
                #expect(finished.generationTokenCount == 9)
                #expect(finished.terminalStopReason == "stop")
            }
            let history = await engine.requestText
            #expect(history.count == 2)
            #expect(history.last?.contains("The image contains a red square.") == true)
            #expect(history.allSatisfy { !$0.contains("\u{FFFE}") && !$0.contains("input_tokens:") })
        }
    }

    @Test(arguments: [false, true])
    func stopAfterPreparedInputDoesNotRetainMetadataAsAnAnswer(nativeTyped: Bool) async throws {
        try await ChatHistoryTestStorage.run {
            enableDefaultAgentTools(warmModelsOnLoad: false)
            let session = ChatSession()
            session.toolsDisabledForTestingOverride = true
            session.forceChatEngineRouteForTests = true
            session.selectedModel = "input-metadata-ui-test"
            let engine = InputMetadataChatEngine(nativeTyped: nativeTyped)
            session.chatEngineFactory = { _ in engine }
            session.send("Describe the image.")
            try await waitUntil(timeout: Self.asyncTimeout) { session.turns.last?.inputTokenCount == 2072 }
            let sendTask = try #require(session.currentSendTaskForTesting)
            session.stop()
            // Stop unlocks the composer synchronously; await the task that
            // could still overwrite its cancelled row with a terminal error.
            await sendTask.value
            await engine.finishAnswer()
            let assistantContents = session.turns.filter { $0.role == .assistant }.map(\.content)
            #expect(assistantContents.allSatisfy { $0.isEmpty }, "Actual assistant contents after Stop: \(assistantContents)")
            #expect(session.lastStreamError == nil)
            #expect(session.turns.last?.terminalStopReason == "cancelled")
            #expect(!session.isSendActiveForComposer)
            #expect(session.turns.allSatisfy { !$0.content.contains("\u{FFFE}") })

            // A real subsequent request must still complete in this session;
            // the old task has fully unwound before it gets ownership.
            session.send("Explain that answer.")
            try await waitUntil(timeout: Self.asyncTimeout) { session.turns.last?.inputTokenCount == 2072 }
            let followupTask = try #require(session.currentSendTaskForTesting)
            await engine.finishAnswer()
            await followupTask.value
            #expect(session.turns.last?.content == "The image contains a red square.")
            #expect(session.turns.last?.terminalStopReason == "stop")
            #expect(await engine.requestText.count == 2)
            #expect(session.lastStreamError == nil)
        }
    }

    @Test(arguments: [false, true])
    func stopRetainsReceivedOutputButRejectsLateAnswer(nativeTyped: Bool) async throws {
        try await ChatHistoryTestStorage.run {
            enableDefaultAgentTools(warmModelsOnLoad: false)
            let session = ChatSession()
            session.toolsDisabledForTestingOverride = true
            session.forceChatEngineRouteForTests = true
            session.selectedModel = "input-metadata-ui-test"
            let engine = InputMetadataChatEngine(nativeTyped: nativeTyped)
            session.chatEngineFactory = { _ in engine }
            session.send("Describe the image.")
            try await waitUntil(timeout: Self.asyncTimeout) { session.turns.last?.inputTokenCount == 2072 }
            await engine.emitPartialAnswer("Received before Stop.")
            try await waitUntil(timeout: Self.asyncTimeout) { session.turns.last?.lastOutputAt != nil }
            let sendTask = try #require(session.currentSendTaskForTesting)
            session.stop()
            await sendTask.value
            await engine.finishAnswer()
            let answer = try #require(session.turns.last(where: { $0.role == .assistant }))
            #expect(answer.content == "Received before Stop.", "Actual assistant content after Stop: \(answer.content)")
            #expect(answer.terminalStopReason == "cancelled")
            #expect(session.lastStreamError == nil)
        }
    }

    @Test
    func activeTypedStreamMissingCompletionStillSurfacesActualProtocolError() async throws {
        try await ChatHistoryTestStorage.run {
            enableDefaultAgentTools(warmModelsOnLoad: false)
            let session = ChatSession()
            session.toolsDisabledForTestingOverride = true
            session.forceChatEngineRouteForTests = true
            session.selectedModel = "input-metadata-ui-test"
            let engine = InputMetadataChatEngine(nativeTyped: true)
            session.chatEngineFactory = { _ in engine }
            session.send("Describe the image.")
            try await waitUntil(timeout: Self.asyncTimeout) { session.turns.last?.inputTokenCount == 2072 }
            let sendTask = try #require(session.currentSendTaskForTesting)
            await engine.finishWithoutCompletion()
            await sendTask.value
            let error = ResponsesGenerationResult.CollectionError.missingCompletion
            #expect(session.lastStreamError == error.localizedDescription)
            #expect(session.turns.last?.content == ChatErrorMessages.assistantMessage(for: error))
        }
    }

    private func enableDefaultAgentTools(warmModelsOnLoad: Bool) {
        var chatConfig = ChatConfigurationStore.load()
        chatConfig.warmModelsOnLoad = warmModelsOnLoad
        chatConfig.autoGenerateChatTitles = false
        ChatConfigurationStore.save(chatConfig)

        DefaultAgentConfigurationStore.save(
            DefaultAgentConfiguration(
                autonomousExec: nil,
                toolSelectionMode: .manual,
                manualToolNames: ["todo"]
            )
        )
        DefaultAgentConfigurationStore.resetCacheForTests()
        AgentManager.shared.refresh()
    }

    /// The Orchestrator holds only the routing tools, so agent-loop tests run
    /// on a custom agent with `todo` ticked.
    private func makeTodoAgent(warmModelsOnLoad: Bool) -> Agent {
        enableDefaultAgentTools(warmModelsOnLoad: warmModelsOnLoad)
        let agent = Agent(
            name: "Stop loop agent \(UUID().uuidString.prefix(6))",
            autonomousExec: AutonomousExecConfig(enabled: false),
            toolSelectionMode: .manual,
            manualToolNames: ["todo"]
        )
        AgentStore.save(agent)
        AgentManager.shared.refresh()
        return agent
    }

    /// Lazy loading: a model selection records the choice only. The next
    /// Send dispatches synchronously (no pre-send handshake, the user turn is
    /// appended inside `send()`), reaches the engine exactly once as a
    /// regular request, and no warm-up request exists — for legacy
    /// warm-up settings true and false alike.
    @Test(arguments: [true, false])
    func send_afterSelectionDispatchesSynchronouslyWithoutWarmup(legacyWarmSetting: Bool) async throws {
        try await ChatHistoryTestStorage.run {
            var chatConfig = ChatConfigurationStore.load()
            chatConfig.warmModelsOnLoad = legacyWarmSetting
            ChatConfigurationStore.save(chatConfig)

            let session = ChatSession()
            let engine = PreSendHandshakeRecordingEngine()
            session.chatEngineFactory = { _ in engine }
            session.warmupController.handleModelSelectionChange(session: session, to: "lazy-test-model")
            try await Task.sleep(for: .milliseconds(250))
            #expect(!session.warmupController.needsPreSendHandshake)
            #expect(await engine.regularRequestCount == 0, "selection must not load or prefill")
            #expect(await engine.warmupRequestCount == 0)

            session.send("first turn")
            #expect(session.turns.first?.content == "first turn", "user turn appended inside send()")
            try await waitUntilAsync(timeout: Self.asyncTimeout) {
                await engine.regularRequestCount == 1
            }
            try await waitUntil(timeout: Self.asyncTimeout) {
                session.isSendActiveForComposer == false
            }
            #expect(await engine.regularRequestCount == 1)
            #expect(await engine.warmupRequestCount == 0)
        }
    }

    @Test
    func stop_trimsTrailingEmptyAssistantPlaceholder() async throws {
        try await ChatHistoryTestStorage.run {
            let session = ChatSession()
            session.turns = [
                ChatTurn(role: .user, content: "Hello"),
                ChatTurn(role: .assistant, content: ""),
            ]

            session.stop()

            #expect(session.turns.count == 1)
            #expect(session.turns.last?.role == .user)
        }
    }

    @Test
    func trackedTodoContinuationKeepsPrematureResponseVisibleButOutOfModelHistory() {
        let user = ChatTurn(role: .user, content: "research these repositories")
        let progress = ChatTurn(
            role: .assistant,
            content: "Got the Osaurus models. Now let me check the other two orgs."
        )
        ChatSession.excludeAbandonedTrackedTaskResponse(progress)
        let emptyContinuationBuffer = ChatTurn(role: .assistant, content: "")
        let turns = [user, progress, emptyContinuationBuffer]

        var messages = [ChatMessage(role: "user", content: user.content)]
        for (index, turn) in turns.enumerated() where turn.role == .assistant {
            if let message = ChatSession.modelVisibleAssistantMessage(
                turn,
                isLastTurn: index == turns.count - 1
            ) {
                messages.append(message)
            }
        }

        #expect(progress.content == "Got the Osaurus models. Now let me check the other two orgs.")
        #expect(progress.modelContextExcluded)
        #expect(messages.map(\.role) == ["user"])
        #expect(messages.map(\.content) == ["research these repositories"])
        #expect(ChatSession.modelVisibleAssistantMessage(progress, isLastTurn: false) == nil)
    }

    @Test
    func incompleteReasoningRetryKeepsAbandonedTurnVisibleButOutOfToolHistory() throws {
        let session = ChatSession()
        let abandoned = ChatTurn(role: .assistant, content: "")
        abandoned.appendThinking("unfinished private reasoning")
        abandoned.modelContextExcluded = true

        let retry = ChatTurn(role: .assistant, content: "")
        retry.toolCalls = [
            ToolCall(
                id: "retry-call",
                type: "function",
                function: ToolCallFunction(
                    name: "search_and_extract",
                    arguments: #"{"url":"https://example.com"}"#
                )
            )
        ]

        #expect(
            ChatSession.modelVisibleAssistantMessage(abandoned, isLastTurn: false) == nil
        )
        #expect(session.warmupTurnToMessage(abandoned, isLastTurn: false) == nil)
        let retryMessage = try #require(
            ChatSession.modelVisibleAssistantMessage(retry, isLastTurn: false)
        )
        let warmupRetryMessage = try #require(
            session.warmupTurnToMessage(retry, isLastTurn: false)
        )
        #expect(retryMessage.tool_calls?.first?.id == "retry-call")
        #expect(retryMessage.reasoning_content == nil)
        #expect(warmupRetryMessage.role == retryMessage.role)
        #expect(warmupRetryMessage.content == retryMessage.content)
        #expect(warmupRetryMessage.tool_calls?.first?.id == retryMessage.tool_calls?.first?.id)
        #expect(warmupRetryMessage.reasoning_content == retryMessage.reasoning_content)

        let encoded = try JSONEncoder().encode(ChatTurnData(from: abandoned))
        let decoded = try JSONDecoder().decode(ChatTurnData.self, from: encoded)
        let restored = ChatTurn(from: decoded)
        #expect(restored.modelContextExcluded)
        #expect(
            ChatSession.modelVisibleAssistantMessage(restored, isLastTurn: false) == nil
        )
    }


    /// A run stopped during its cold load observes cancellation only when the
    /// abandoned load finally throws — seconds later. If a retry was sent in
    /// the meantime it has reset `stopRequested`, and the stale task used to
    /// take the "cancelled before any delta → restore draft" branch against
    /// the RETRY's transcript: its user turn and assistant placeholder were
    /// rolled back while its stream kept generating into a detached turn, so
    /// the engine answered and nothing was persisted (Flash-Next cold-load
    /// Stop + retry within ~10 s, 2026-09-06/07). The stale task must leave
    /// the newer run's turns alone.
    @Test
    func stop_duringColdLoad_thenRetry_lateCancellationKeepsRetryTurns() async throws {
        try await ChatHistoryTestStorage.run {
            let session = ChatSession()
            let engine = LateCancellingThenAnsweringEngine()
            session.chatEngineFactory = { _ in engine }

            session.send("Count to 400")
            try await waitUntilAsync(timeout: Self.asyncTimeout) { await engine.firstRequestStarted }
            session.stop()
            #expect(session.isStreaming == false)

            // Retry while the first task is still winding down (its "load"
            // has not thrown yet).
            session.send("What is 5 times 6?")
            #expect(session.turns.last(where: { $0.role == .user })?.content == "What is 5 times 6?")

            // Let the first task's late CancellationError land, then the
            // retry's stream finish.
            await engine.releaseFirst()
            try await waitUntilAsync(timeout: Self.asyncTimeout) { await engine.secondRequestFinished }
            try await waitUntil(timeout: Self.asyncTimeout) { session.isSendActiveForComposer == false }

            let users = session.turns.filter { $0.role == .user }.map(\.content)
            #expect(users == ["Count to 400", "What is 5 times 6?"], "the retry's user turn must survive the stale task's cancellation")
            let answer = session.turns.last
            #expect(answer?.role == .assistant)
            #expect(answer?.content == "30", "the retry's answer must land in the transcript, not in a detached turn")
            #expect(answer?.terminalStopReason != "cancelled")
            #expect(session.input.isEmpty, "the stale task must not restore the stopped draft into the composer of a newer run")
        }
    }

    @Test
    func stop_ignoresLateResultsWhenEngineSetupIgnoresCancellation() async throws {
        try await ChatHistoryTestStorage.run {
            let session = ChatSession()
            session.chatEngineFactory = { _ in IgnoringCancellationChatEngine() }

            session.send("Hello")
            try await Task.sleep(for: .milliseconds(20))
            session.stop()

            #expect(session.isStreaming == false)

            try await Task.sleep(for: .milliseconds(250))

            // A user Stop before any delta keeps a cancelled marker so the
            // transcript records that a run happened (task-#50 contract; the
            // pre-2392 behavior trimmed it, leaving a silent gap).
            #expect(session.turns.count == 2)
            #expect(session.turns.first?.role == .user)
            #expect(session.turns.first?.content == "Hello")
            #expect(session.turns.last?.role == .assistant)
            #expect(session.turns.last?.terminalStopReason == "cancelled")
        }
    }

    @Test
    func stop_cancelsEngineSetupBeforeStreamIsReturned() async throws {
        try await ChatHistoryTestStorage.run {
            let session = ChatSession()
            let engine = CancellationObservingChatEngine()
            session.chatEngineFactory = { _ in engine }

            session.send("Hello")
            try await waitUntilAsync(timeout: Self.asyncTimeout) {
                await engine.started
            }

            session.stop()

            try await waitUntilAsync(timeout: Self.asyncTimeout) {
                await engine.cancelled
            }
            #expect(session.isStreaming == false)
            // User Stop → the empty turn survives as the cancelled marker.
            #expect(session.turns.count == 2)
            #expect(session.turns.first?.role == .user)
            #expect(session.turns.last?.terminalStopReason == "cancelled")
        }
    }

    @Test
    func explicitModelUnloadPreparationUsesStopLifecycle() async throws {
        try await ChatHistoryTestStorage.run {
            let session = ChatSession()
            let engine = CancellationObservingChatEngine()
            session.chatEngineFactory = { _ in engine }

            session.send("Keep this partial turn")
            try await waitUntilAsync(timeout: Self.asyncTimeout) {
                await engine.started
            }

            session.prepareForExplicitModelUnload()

            try await waitUntilAsync(timeout: Self.asyncTimeout) {
                await engine.cancelled
            }
            #expect(session.isSendActiveForComposer == false)
            #expect(session.turns.count == 1)
            #expect(session.turns.first?.role == .user)
            #expect(session.turns.first?.content == "Keep this partial turn")
        }
    }

    @Test
    func send_ignoresReentrantSendBeforeStreamingFlagFlips() async throws {
        try await ChatHistoryTestStorage.run {
            let session = ChatSession()
            session.chatEngineFactory = { _ in IgnoringCancellationChatEngine() }

            session.send("first")
            session.send("second")

            let userTurns = session.turns.filter { $0.role == .user }
            #expect(userTurns.map(\.content) == ["first"])

            session.stop()
        }
    }

    @Test
    func send_finishesReasoningOnlyLocalStream() async throws {
        try await ChatHistoryTestStorage.run {
            let session = ChatSession()
            let engine = ReasoningOnlyChatEngine()
            session.chatEngineFactory = { _ in engine }

            session.send("Hello")

            try await waitUntil(timeout: Self.asyncTimeout) {
                session.turns.contains { $0.role == .assistant && !$0.thinkingIsBlank }
            }
            try await waitUntil(timeout: Self.asyncTimeout) {
                session.isStreaming == false
            }

            let assistant = try #require(session.turns.last(where: { $0.role == .assistant }))
            #expect(assistant.contentIsBlank)
            #expect(assistant.thinking.contains("The user is straightforward greeting"))
            #expect(assistant.generationTokenCount == 0)
            #expect(await engine.streamRequestCount == 1)
        }
    }

    @Test
    func send_marksPostToolEmptyExhaustionFailedAndCancelsWarmup() async throws {
        try await ChatHistoryTestStorage.run {
            let agent = makeTodoAgent(warmModelsOnLoad: true)
            defer { AgentStore.delete(id: agent.id); AgentManager.shared.refresh() }

            let session = ChatSession()
            session.agentId = agent.id
            session.toolsDisabledForTestingOverride = false
            session.selectedModel = "chat-session-tool-loop-test-model"
            session.forceChatEngineRouteForTests = true
            let engine = PostToolEmptyExhaustionChatEngine()
            session.chatEngineFactory = { _ in engine }

            session.send("Research the three repositories and finish every checklist item.")

            try await waitUntilAsync(timeout: Self.asyncTimeout) {
                await engine.isWaitingOnFirstEmptyResponse
            }

            // Queue a real warm-up while the model step is suspended. The
            // `.emptyResponseExhausted` lifecycle must cancel it during cleanup;
            // otherwise it fires after the failed tool run and can own the solo
            // generation lease behind the user's next send.
            let warmupProbe = IncomingWarmupRecordingEngine()
            session.warmupController.scheduleWarmup(
                session: IncomingWarmupSession(engine: warmupProbe),
                debounce: .milliseconds(250)
            )
            await engine.releaseEmptyResponses()

            try await waitUntil(timeout: Self.asyncTimeout) {
                session.isStreaming == false
            }
            try await Task.sleep(for: .milliseconds(400))

            #expect(await engine.regularRequestCount == 4)
            #expect(await engine.exposedToolNames.allSatisfy { $0.contains("todo") })
            #expect(session.lastStreamError == AgentToolLoop.emptyToolTaskFallback)
            let closing = session.turns.last(where: { $0.role == .assistant })
            #expect(closing?.runOutcome?.kind == .emptyResponse)
            #expect(closing?.content == ChatRunOutcome(kind: .emptyResponse).title)
            // This is the ChatSession completion/indexing marker. Failed runs
            // must never publish one for auto-speak or downstream completion
            // consumers, and the queued completed-transcript warm-up must not run.
            #expect(session.lastCompletedAssistantTurnId == nil)
            #expect(await warmupProbe.requestCount == 0)
            #expect(session.isSendActiveForComposer == false)
        }
    }

    @Test
    func send_retriesReasoningOnlyAgentStepOnceInFreshExcludedTurn() async throws {
        try await ChatHistoryTestStorage.run {
            let agent = makeTodoAgent(warmModelsOnLoad: false)
            defer { AgentStore.delete(id: agent.id); AgentManager.shared.refresh() }

            let session = ChatSession()
            session.agentId = agent.id
            session.toolsDisabledForTestingOverride = false
            session.selectedModel = "chat-session-reasoning-retry-test-model"
            session.forceChatEngineRouteForTests = true
            let engine = ReasoningRetryChatEngine()
            session.chatEngineFactory = { _ in engine }

            session.send("Research the repositories with the available tools, then answer.")

            // `send` starts through an async pre-send handshake. Waiting only
            // for `isStreaming == false` can succeed before that handshake has
            // begun, producing a zero-length snapshot array and hiding the
            // behavior under an index crash.
            try await waitUntilAsync(timeout: Self.asyncTimeout) {
                await engine.requestSnapshots.isEmpty == false
            }
            try await waitUntil(timeout: Self.asyncTimeout) {
                session.isStreaming == false && session.isSendActiveForComposer == false
            }

            let snapshots = await engine.requestSnapshots
            let completedSnapshots = try #require(snapshots.count == 3 ? snapshots : nil)
            #expect(completedSnapshots.allSatisfy { $0.toolNames.contains("todo") })
            // Request 1 performs real structured tool work. Request 2 then
            // stops with an unclosed reasoning-only turn, and request 3 is the
            // one bounded replay. That replay receives the exact pre-attempt
            // model-visible history; the abandoned reasoning turn remains
            // UI-visible but is not fed back to the model.
            #expect(completedSnapshots[1].encodedMessages == completedSnapshots[2].encodedMessages)
            #expect(completedSnapshots[1].idempotencyKey != completedSnapshots[2].idempotencyKey)
            #expect(completedSnapshots[1].idempotencyKey?.contains(":r0-") == true)
            #expect(completedSnapshots[2].idempotencyKey?.contains(":r1-") == true)

            let assistantTurns = session.turns.filter { $0.role == .assistant }
            #expect(assistantTurns.count == 3)
            let abandoned = try #require(
                assistantTurns.first(where: { $0.modelContextExcluded })
            )
            let completed = try #require(assistantTurns.last)
            #expect(abandoned.id != completed.id)
            #expect(abandoned.contentIsBlank)
            #expect(abandoned.thinking == "I need to inspect the repositories before answering.")
            #expect(abandoned.modelContextExcluded)
            #expect(completed.content == "The repository review is complete.")
            #expect(completed.thinkingIsBlank)
            #expect(completed.modelContextExcluded == false)
            #expect(session.lastStreamError == nil)
            #expect(session.lastCompletedAssistantTurnId == completed.id)
            #expect(session.isSendActiveForComposer == false)
        }
    }
}

private actor InputMetadataChatEngine: ChatEngineProtocol {
    private var continuation: AsyncThrowingStream<String, Error>.Continuation?
    private var typedContinuation: AsyncThrowingStream<ResponsesGenerationEvent, Error>.Continuation?
    private let nativeTyped: Bool
    private(set) var requestText: [String] = []

    init(nativeTyped: Bool = false) { self.nativeTyped = nativeTyped }

    func streamResponses(request: ResponsesInferenceRequest) async throws -> AsyncThrowingStream<ResponsesGenerationEvent, Error> {
        guard nativeTyped else {
            return ResponsesGenerationStream.compatibility(try await streamChat(request: request.chatCompletionsCompatibilityRequest()))
        }
        requestText.append(request.input.compactMap(\.content).joined(separator: "\n"))
        let (stream, continuation) = AsyncThrowingStream<ResponsesGenerationEvent, Error>.makeStream()
        typedContinuation = continuation
        continuation.yield(.inputTokenCount(2072))
        return stream
    }

    func streamChat(request: ChatCompletionRequest) async throws -> AsyncThrowingStream<String, Error> {
        requestText.append(request.messages.compactMap(\.content).joined(separator: "\n"))
        let (stream, continuation) = AsyncThrowingStream<String, Error>.makeStream()
        self.continuation = continuation
        continuation.yield("\u{FFFE}future_metric:42")
        continuation.yield("\u{FFFE}input_tokens:-1")
        continuation.yield(StreamingInputTokenHint.encode(2072))
        return stream
    }

    func finishAnswer() {
        continuation?.yield("The image contains a red square.")
        continuation?.yield(StreamingStatsHint.encode(tokenCount: 9, tokensPerSecond: 18, stopReason: "stop"))
        continuation?.finish()
        continuation = nil
        typedContinuation?.yield(.outputTextDelta("The image contains a red square."))
        typedContinuation?.yield(.responseCompleted(.init(responseID: "resp_input_metadata", status: .completed,
            functionCalls: [], tokenCount: 9, tokensPerSecond: 18, unclosedReasoning: false,
            stopReason: "stop", promptTokensPerSecond: nil, mtp: nil)))
        typedContinuation?.finish()
        typedContinuation = nil
    }

    func emitPartialAnswer(_ text: String) {
        continuation?.yield(text)
        typedContinuation?.yield(.outputTextDelta(text))
    }

    func finishWithoutCompletion() {
        typedContinuation?.finish()
        typedContinuation = nil
    }

    func completeChat(request _: ChatCompletionRequest) async throws -> ChatCompletionResponse {
        throw NSError(domain: "InputMetadataChatEngine", code: 1)
    }
}


/// First request: blocks like a cold load that ignores cooperative
/// cancellation until it is released, then throws CancellationError (the
/// abandoned load's late failure). Second request: answers "30".
private actor LateCancellingThenAnsweringEngine: ChatEngineProtocol {
    private(set) var firstRequestStarted = false
    private(set) var secondRequestFinished = false
    private var requests = 0
    private var release: CheckedContinuation<Void, Never>?

    func releaseFirst() {
        release?.resume()
        release = nil
    }

    func streamChat(request _: ChatCompletionRequest) async throws -> AsyncThrowingStream<String, Error> {
        requests += 1
        if requests == 1 {
            firstRequestStarted = true
            await withCheckedContinuation { release = $0 }
            throw CancellationError()
        }
        return AsyncThrowingStream { continuation in
            continuation.yield("30")
            continuation.finish()
            Task { await self.markSecondFinished() }
        }
    }

    private func markSecondFinished() { secondRequestFinished = true }

    func completeChat(request _: ChatCompletionRequest) async throws -> ChatCompletionResponse {
        throw NSError(domain: "ChatSessionStopTests", code: 7)
    }
}

private actor IgnoringCancellationChatEngine: ChatEngineProtocol {
    func streamChat(request _: ChatCompletionRequest) async throws -> AsyncThrowingStream<String, Error> {
        try? await Task.sleep(for: .milliseconds(150))
        return AsyncThrowingStream { continuation in
            continuation.yield("late result")
            continuation.finish()
        }
    }

    func completeChat(request _: ChatCompletionRequest) async throws -> ChatCompletionResponse {
        throw NSError(domain: "ChatSessionStopTests", code: 1)
    }
}

private actor CancellationObservingChatEngine: ChatEngineProtocol {
    private(set) var started = false
    private(set) var cancelled = false

    func streamChat(request _: ChatCompletionRequest) async throws -> AsyncThrowingStream<String, Error> {
        started = true
        do {
            try await Task.sleep(for: .seconds(30))
        } catch is CancellationError {
            cancelled = true
            throw CancellationError()
        }
        return AsyncThrowingStream { continuation in
            continuation.yield("unexpected")
            continuation.finish()
        }
    }

    func completeChat(request _: ChatCompletionRequest) async throws -> ChatCompletionResponse {
        throw NSError(domain: "ChatSessionStopTests", code: 4)
    }
}

private actor ReasoningOnlyChatEngine: ChatEngineProtocol {
    private(set) var streamRequestCount = 0

    func streamChat(request _: ChatCompletionRequest) async throws -> AsyncThrowingStream<String, Error> {
        streamRequestCount += 1
        return AsyncThrowingStream { continuation in
            continuation.yield(StreamingReasoningHint.encode("The user is straightforward greeting"))
            continuation.yield(StreamingStatsHint.encode(tokenCount: 0, tokensPerSecond: 0, unclosedReasoning: true))
            continuation.finish()
        }
    }

    func completeChat(request _: ChatCompletionRequest) async throws -> ChatCompletionResponse {
        throw NSError(domain: "ChatSessionStopTests", code: 2)
    }
}

private actor PostToolEmptyExhaustionChatEngine: ChatEngineProtocol {
    private(set) var regularRequestCount = 0
    private(set) var exposedToolNames: [[String]] = []
    private(set) var isWaitingOnFirstEmptyResponse = false
    private var emptyResponseContinuation: CheckedContinuation<Void, Never>?

    func streamChat(request: ChatCompletionRequest) async throws -> AsyncThrowingStream<String, Error> {
        if request.warmupPrefill == true {
            return AsyncThrowingStream { $0.finish() }
        }

        regularRequestCount += 1
        exposedToolNames.append(request.tools?.map(\.function.name) ?? [])

        if regularRequestCount == 1 {
            return AsyncThrowingStream { continuation in
                continuation.finish(
                    throwing: ServiceToolInvocation(
                        toolName: "todo",
                        jsonArguments:
                            #"{"markdown":"- [ ] Inspect OsaurusAI\n- [ ] Inspect JANGQ-AI"}"#,
                        toolCallId: "call_todo"
                    )
                )
            }
        }

        if regularRequestCount == 2 {
            isWaitingOnFirstEmptyResponse = true
            await withCheckedContinuation { emptyResponseContinuation = $0 }
            isWaitingOnFirstEmptyResponse = false
        }
        return AsyncThrowingStream { $0.finish() }
    }

    func releaseEmptyResponses() {
        emptyResponseContinuation?.resume()
        emptyResponseContinuation = nil
    }

    func completeChat(request _: ChatCompletionRequest) async throws -> ChatCompletionResponse {
        throw NSError(domain: "ChatSessionStopTests", code: 8)
    }
}

private struct ChatRequestSnapshot: Sendable, Equatable {
    let encodedMessages: Data
    let toolNames: [String]
    let idempotencyKey: String?
}

private actor ReasoningRetryChatEngine: ChatEngineProtocol {
    private(set) var requestSnapshots: [ChatRequestSnapshot] = []

    func streamChat(request: ChatCompletionRequest) async throws -> AsyncThrowingStream<String, Error> {
        let messageEncoder = JSONEncoder()
        messageEncoder.outputFormatting = [.sortedKeys]
        requestSnapshots.append(
            ChatRequestSnapshot(
                encodedMessages: (try? messageEncoder.encode(request.messages)) ?? Data(),
                toolNames: request.tools?.map(\.function.name) ?? [],
                idempotencyKey: request.idempotencyKey
            )
        )
        let requestNumber = requestSnapshots.count
        if requestNumber == 1 {
            return AsyncThrowingStream { continuation in
                continuation.finish(
                    throwing: ServiceToolInvocation(
                        toolName: "todo",
                        jsonArguments:
                            #"{"markdown":"- [x] Inspect the available repository metadata"}"#,
                        toolCallId: "call_completed_todo"
                    )
                )
            }
        }
        return AsyncThrowingStream { continuation in
            if requestNumber == 2 {
                continuation.yield(
                    StreamingReasoningHint.encode(
                        "I need to inspect the repositories before answering."
                    )
                )
                continuation.yield(
                    StreamingStatsHint.encode(
                        tokenCount: 12,
                        tokensPerSecond: 10,
                        unclosedReasoning: true,
                        stopReason: "stop"
                    )
                )
            } else {
                continuation.yield("The repository review is complete.")
                continuation.yield(
                    StreamingStatsHint.encode(
                        tokenCount: 6,
                        tokensPerSecond: 10,
                        stopReason: "stop"
                    )
                )
            }
            continuation.finish()
        }
    }

    func completeChat(request _: ChatCompletionRequest) async throws -> ChatCompletionResponse {
        throw NSError(domain: "ChatSessionStopTests", code: 9)
    }
}


private actor PreSendHandshakeRecordingEngine: ChatEngineProtocol {
    private(set) var regularRequestCount = 0
    private(set) var warmupRequestCount = 0

    func streamChat(request: ChatCompletionRequest) async throws -> AsyncThrowingStream<String, Error> {
        if request.warmupPrefill == true {
            warmupRequestCount += 1
        } else {
            regularRequestCount += 1
        }
        return AsyncThrowingStream { continuation in
            continuation.yield("unexpected stale dispatch")
            continuation.finish()
        }
    }

    func completeChat(request _: ChatCompletionRequest) async throws -> ChatCompletionResponse {
        throw NSError(domain: "ChatSessionStopTests", code: 5)
    }
}

@MainActor
private final class IncomingWarmupSession: ChatWarmupSessionContext {
    let selectedModel: String? = "incoming-warmup-model"
    let selectedModelIsLocal = true
    let isRemoteAgentTarget = false
    let isStreaming = false
    private let engine: any ChatEngineProtocol

    init(engine: any ChatEngineProtocol) {
        self.engine = engine
    }

    func isImageGenerationModel(_: String?) -> Bool { false }
}


private actor IncomingWarmupRecordingEngine: ChatEngineProtocol {
    private(set) var requestCount = 0

    func streamChat(request _: ChatCompletionRequest) async throws -> AsyncThrowingStream<String, Error> {
        requestCount += 1
        return AsyncThrowingStream { $0.finish() }
    }

    func completeChat(request _: ChatCompletionRequest) async throws -> ChatCompletionResponse {
        throw NSError(domain: "ChatSessionStopTests", code: 6)
    }
}

private func waitUntil(
    timeout: Duration,
    _ predicate: @MainActor @escaping () -> Bool
) async throws {
    let deadline = ContinuousClock.now + timeout
    while ContinuousClock.now < deadline {
        if await predicate() { return }
        try await Task.sleep(for: .milliseconds(20))
    }
    throw NSError(domain: "ChatSessionStopTests", code: 3)
}

@MainActor
private func waitUntilAsync(
    timeout: Duration,
    _ predicate: @MainActor @escaping () async -> Bool
) async throws {
    let deadline = ContinuousClock.now + timeout
    while ContinuousClock.now < deadline {
        if await predicate() { return }
        try await Task.sleep(for: .milliseconds(20))
    }
    throw NSError(domain: "ChatSessionStopTests", code: 5)
}
