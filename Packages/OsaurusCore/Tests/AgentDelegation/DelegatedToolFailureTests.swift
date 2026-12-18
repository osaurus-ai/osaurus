import Foundation
import Testing
@testable import OsaurusCore

/// Actual loop terminal boundary, ChatSession state, background observer and
/// dispatcher mapping. Scripted tool output only; no model or GPU execution.
@Suite(.serialized)
@MainActor
struct DelegatedToolFailureTests {
    private func object(_ error: SubagentError) throws -> [String: Any] {
        try #require(JSONSerialization.jsonObject(with: Data(error.envelope(tool: "spawn_agent").utf8))
            as? [String: Any])
    }

    @Test(arguments: [false, true])
    func stoppedNestedToolStaysNonretryableThroughBackgroundFailure(batch: Bool) async throws {
        try await ChatHistoryTestStorage.run {
            let context = ExecutionContext(agentId: Agent.defaultId)
            let session = context.chatSession
            session.chatEngineFactory = { _ in MockChatEngine() }
            let taskID = UUID(), runID = UUID()
            session.sessionId = taskID
            session.delegatedToolFailure.begin(runID: runID)
            let state = BackgroundTaskState(id: taskID, taskTitle: "nested-stop-regression",
                agentId: Agent.defaultId, chatSession: session, executionContext: context,
                status: .running, currentStep: "Running")
            let manager = BackgroundTaskManager.shared
            manager.registerTaskForTesting(state)
            manager.observeChatTask(state, session: session)
            defer { manager.finalizeTask(taskID) }
            session.isStreaming = true
            let denied = ToolEnvelope.failure(kind: .userDenied,
                message: "Run stopped by the user while waiting for another subagent to finish.",
                tool: "image", retryable: false)
            let invocation = ServiceToolInvocation(toolName: "image", jsonArguments: "{}", toolCallId: "image-stop")
            var hooks = AgentLoopHooks(
                buildMessages: { _ in AgentLoopIterationInput(messages: [], overBudget: false) },
                modelStep: { _, _ in .toolCalls([invocation]) },
                executeTool: { _, _ in AgentLoopToolExecution(result: denied, isError: true) })
            hooks.recordTerminalToolRejection = { envelope in
                session.delegatedToolFailure.record(envelope, runID: runID)
            }
            if batch {
                hooks.executeBatch = { calls in
                    calls.map { _ in AgentLoopToolExecution(result: denied, isError: true) }
                }
            }
            let result = try await AgentToolLoop.run(
                policy: AgentLoopPolicy(maxIterations: 2, stopOnToolRejection: true, dedupeNoticeEnabled: false),
                state: AgentTaskState(), hooks: hooks)
            #expect(result.exit == .toolRejected)
            let captured = try #require(session.delegatedToolFailure.current)
            #expect(captured.runID == runID && captured.kind == .userDenied && captured.retryable == false)
            // Match ChatSession's terminal publication ordering and preserve the
            // existing lifecycle error. The dispatcher must retain its cause.
            session.lastStreamError = "Tool call failed."
            session.delegatedToolFailure.finish(runID: runID)
            session.isStreaming = false
            let completion = await manager.awaitCompletion(taskID, timeoutSeconds: 2)
            guard case .failed(let message) = completion else {
                Issue.record("Expected real background failure, got \(completion)")
                return
            }
            let mapped = try object(AgentDelegationDispatcher.failureForChild(message: message,
                targetAgentName: "image worker", terminalFailure: session.delegatedToolFailure.current))
            #expect(mapped["kind"] as? String == "user_denied")
            #expect(mapped["retryable"] as? Bool == false)
        }
    }

    @Test func genuineRuntimeFailuresRemainRetryable() throws {
        var state = DelegatedToolFailureState()
        let run = UUID()
        state.begin(runID: run)
        state.record(ToolEnvelope.failure(kind: .executionError, message: "temporary engine failure",
            tool: "image", retryable: true), runID: run)
        let mapped = try object(AgentDelegationDispatcher.failureForChild(message: "Tool call failed.",
            targetAgentName: "worker", terminalFailure: state.current))
        #expect(mapped["kind"] as? String == "execution_error")
        #expect(mapped["retryable"] as? Bool == true)
    }

    /// #3518: a child refused on an external surface used to reach the
    /// parent as the generic "Tool call failed."; the parent must see why.
    @Test func surfaceRefusalReachesParentWithItsMessage() throws {
        var state = DelegatedToolFailureState()
        let run = UUID()
        state.begin(runID: run)
        let refusal = ChatExecutionContext.$isExternalSurface.withValue(true) {
            ToolRegistry.externalSurfaceDenialEnvelope(tool: "calendar_events")
        }
        state.record(refusal, runID: run)
        let mapped = try object(AgentDelegationDispatcher.failureForChild(message: "Tool call failed.",
            targetAgentName: "Planner", terminalFailure: state.current))
        #expect(mapped["retryable"] as? Bool == false)
        let message = try #require(mapped["message"] as? String)
        #expect(message.hasPrefix("Delegated agent 'Planner' failed: "))
        #expect(message.contains("'calendar_events'"))
        #expect(message.contains("Trust Allowlisted Senders"))
        #expect(!message.contains("Tool call failed."))
    }

    @Test func newRunClearsOldRejectionAndIgnoresLateOldDelivery() throws {
        var state = DelegatedToolFailureState()
        let old = UUID(), next = UUID()
        let denied = ToolEnvelope.failure(kind: .userDenied, message: "stopped", tool: "image", retryable: false)
        state.begin(runID: old)
        state.record(denied, runID: old)
        #expect(state.current?.kind == .userDenied)
        state.begin(runID: next)
        state.record(denied, runID: old)
        state.finish(runID: old)
        #expect(state.runID == next && state.current == nil)
        let mapped = try object(AgentDelegationDispatcher.failureForChild(message: "new engine failure",
            targetAgentName: "worker", terminalFailure: state.current))
        #expect(mapped["kind"] as? String == "execution_error")
        #expect(mapped["retryable"] as? Bool == true)
    }

    @Test func finishedRunRejectsLateMetadataAndSuccessCannotBecomeDenial() {
        var state = DelegatedToolFailureState()
        let run = UUID()
        state.begin(runID: run)
        state.record(ToolEnvelope.success(tool: "image", text: "done"), runID: run)
        #expect(state.current == nil)
        state.finish(runID: run)
        state.record(ToolEnvelope.failure(kind: .userDenied, message: "late", tool: "image", retryable: false), runID: run)
        #expect(state.current == nil)
    }
    @Test func explicitNonUserNonretryableFailureIsNotUpgraded() throws {
        var state = DelegatedToolFailureState()
        let run = UUID()
        state.begin(runID: run)
        state.record(ToolEnvelope.failure(kind: .executionError, message: "nonretryable operation failure",
            tool: "image", retryable: false), runID: run)
        let mapped = try object(AgentDelegationDispatcher.failureForChild(message: "Tool call failed.",
            targetAgentName: "worker", terminalFailure: state.current))
        #expect(mapped["kind"] as? String == "execution_error")
        #expect(mapped["retryable"] as? Bool == false)
    }

    @Test func completionSnapshotSurvivesTaskFinalizationBeforeArtifactAdoption() async throws {
        try await ChatHistoryTestStorage.run {
            let context = ExecutionContext(agentId: Agent.defaultId)
            let session = context.chatSession
            session.chatEngineFactory = { _ in MockChatEngine() }
            let taskID = UUID(), runID = UUID()
            session.sessionId = taskID
            session.delegatedToolFailure.begin(runID: runID)
            let state = BackgroundTaskState(id: taskID, taskTitle: "completion-snapshot",
                agentId: Agent.defaultId, chatSession: session, executionContext: context,
                status: .running, currentStep: "Running")
            let manager = BackgroundTaskManager.shared
            manager.registerTaskForTesting(state)
            manager.observeChatTask(state, session: session)
            defer { manager.finalizeTask(taskID) }
            session.isStreaming = true
            session.delegatedToolFailure.record(ToolEnvelope.failure(kind: .userDenied,
                message: "stopped", tool: "image", retryable: false), runID: runID)
            session.lastStreamError = "Tool call failed."
            session.delegatedToolFailure.finish(runID: runID)
            session.isStreaming = false
            let completion = await manager.awaitCompletionWithToolFailure(taskID, timeoutSeconds: 2)
            manager.finalizeTask(taskID)
            #expect(manager.taskState(for: taskID) == nil)
            // No live lookup survives this point. Model artifact adoption may
            // suspend, but this value-only snapshot retains the exact cause.
            await Task.yield()
            guard case .failed(let message) = completion.result else {
                Issue.record("Expected failed background completion")
                return
            }
            #expect(completion.terminalToolFailure?.runID == runID)
            let mapped = try object(AgentDelegationDispatcher.failureForChild(message: message,
                targetAgentName: "worker", terminalFailure: completion.terminalToolFailure))
            #expect(mapped["kind"] as? String == "user_denied")
            #expect(mapped["retryable"] as? Bool == false)
        }
    }

    @Test func pendingCompletionCopiesCauseBeforeImmediateFinalization() async throws {
        try await ChatHistoryTestStorage.run {
            let context = ExecutionContext(agentId: Agent.defaultId)
            let session = context.chatSession
            session.chatEngineFactory = { _ in MockChatEngine() }
            let taskID = UUID(), runID = UUID()
            session.sessionId = taskID
            session.delegatedToolFailure.begin(runID: runID)
            let state = BackgroundTaskState(id: taskID, taskTitle: "pending-completion-snapshot",
                agentId: Agent.defaultId, chatSession: session, executionContext: context,
                status: .running, currentStep: "Running")
            let manager = BackgroundTaskManager.shared
            manager.registerTaskForTesting(state)
            manager.observeChatTask(state, session: session)
            session.isStreaming = true
            let waiter = Task { @MainActor in
                await manager.awaitCompletionWithToolFailure(taskID, timeoutSeconds: 2)
            }
            do {
                let deadline = ContinuousClock.now.advanced(by: .seconds(2))
                while !manager.hasCompletionWaiterForTesting(taskID), ContinuousClock.now < deadline {
                    try await Task.sleep(for: .milliseconds(1))
                }
                // Observe actual registration, not an assumed Task.yield order.
                try #require(manager.hasCompletionWaiterForTesting(taskID))
                session.delegatedToolFailure.record(ToolEnvelope.failure(kind: .userDenied,
                    message: "stopped at child", tool: "image", retryable: false), runID: runID)
                session.lastStreamError = "Tool call failed."
                session.delegatedToolFailure.finish(runID: runID)
                session.isStreaming = false
                // No actor suspension: remove all task-owned live references
                // before the registered continuation can resume on MainActor.
                manager.finalizeTask(taskID)
                #expect(manager.taskState(for: taskID) == nil)
                let completion = await waiter.value
                guard case .failed(let message) = completion.result else {
                    Issue.record("Expected failed registered completion")
                    return
                }
                #expect(completion.terminalToolFailure?.runID == runID)
                #expect(completion.terminalToolFailure?.message == "stopped at child")
                let mapped = try object(AgentDelegationDispatcher.failureForChild(message: message,
                    targetAgentName: "worker", terminalFailure: completion.terminalToolFailure))
                #expect(mapped["kind"] as? String == "user_denied")
                #expect(mapped["retryable"] as? Bool == false)
            } catch {
                // Finalization resumes a registered waiter; join before the
                // shared test storage scope exits, including timeout/cancel.
                manager.finalizeTask(taskID)
                _ = await waiter.value
                throw error
            }
        }
    }

    // MARK: - Classified cause of a failed child turn

    private static let authFailure = NodeRunFailure(
        kind: "provider_auth", retryable: false, errorType: "RemoteProviderServiceError.requestFailed",
        fixIn: .setup, hint: "Check the provider's key.")

    @Test func causeIsKeptPerRunAndTheGenericKindNeverReplacesATypedOne() {
        var state = DelegatedToolFailureState()
        let old = UUID(), next = UUID()
        state.begin(runID: old)
        state.recordCause(Self.authFailure, runID: old)
        #expect(state.currentCause == Self.authFailure)
        let generic = NodeRunFailure(kind: "error", retryable: true, errorType: "Plain", fixIn: .retry)
        state.recordCause(generic, runID: old)
        #expect(state.currentCause == Self.authFailure, "a generic cause does not replace a typed one")
        state.begin(runID: next)
        #expect(state.currentCause == nil)
        state.recordCause(Self.authFailure, runID: old)
        #expect(state.currentCause == nil, "a late cause from the previous run is ignored")
        state.recordCause(generic, runID: next)
        #expect(state.currentCause == generic, "a generic cause still names the thrown type")
        state.recordCause(Self.authFailure, runID: next)
        #expect(state.currentCause == Self.authFailure)
        state.finish(runID: next)
        state.recordCause(generic, runID: next)
        #expect(state.currentCause == Self.authFailure, "a finished run takes no new cause")
    }

    @Test func genericChildErrorReachesTheStepWithItsType() throws {
        let generic = NodeRunFailure(kind: "error", retryable: true, errorType: "URLError", fixIn: .retry)
        let error = AgentDelegationDispatcher.failureForChild(message: "boom",
            targetAgentName: "Planner", terminalFailure: nil, terminalCause: generic)
        #expect(error.cause?.kind == "child_error")
        let envelope = ChatExecutionContext.$currentWorkflowRunId.withValue(UUID()) {
            SubagentSession.envelope(for: error, tool: "agent")
        }
        let step = try #require(
            AgentNodeExecutor.stepError(from: envelope, fallback: "x", keepRetryable: true) as? ClassifiedNodeFailure)
        #expect(step.failure.kind == "child_error")
        #expect(step.failure.errorType == "URLError")
        #expect(step.failure.reason == "child_failed")
    }

    @Test func childCauseDecidesRetryableButATerminalToolFailureWins() throws {
        let caused = try object(AgentDelegationDispatcher.failureForChild(message: "HTTP 401: bad key",
            targetAgentName: "worker", terminalFailure: nil, terminalCause: Self.authFailure))
        #expect(caused["retryable"] as? Bool == false)
        #expect(caused[SubagentFailureReason.envelopeKey] as? String == "child_failed")

        var state = DelegatedToolFailureState()
        let run = UUID()
        state.begin(runID: run)
        state.record(ToolEnvelope.failure(kind: .executionError, message: "temporary engine failure",
            tool: "image", retryable: true), runID: run)
        let error = AgentDelegationDispatcher.failureForChild(message: "Tool call failed.",
            targetAgentName: "worker", terminalFailure: state.current, terminalCause: Self.authFailure)
        #expect(error.cause?.kind == "child_tool_failed")
        #expect(error.cause?.tool == "image")
        #expect(error.cause?.errorType == "ToolEnvelope.execution_error")
        #expect(error.cause?.retryable == true)
        #expect(try object(error)["retryable"] as? Bool == true)
        let envelope = ChatExecutionContext.$currentWorkflowRunId.withValue(UUID()) {
            SubagentSession.envelope(for: error, tool: "agent")
        }
        let step = try #require(
            AgentNodeExecutor.stepError(from: envelope, fallback: "x", keepRetryable: true) as? ClassifiedNodeFailure)
        #expect(step.failure.kind == "child_tool_failed")
        #expect(step.failure.tool == "image", "the tool crosses the envelope so telemetry can name it")

        let unknown = AgentDelegationDispatcher.failureForChild(message: "boom",
            targetAgentName: "worker", terminalFailure: nil, terminalCause: nil)
        #expect(unknown.retryable)
    }

    @Test func childCauseReachesTheWorkflowStep() throws {
        let error = AgentDelegationDispatcher.failureForChild(message: "HTTP 401: bad key",
            targetAgentName: "Planner", terminalFailure: nil, terminalCause: Self.authFailure)
        let outside = SubagentSession.envelope(for: error, tool: "agent")
        #expect(!outside.contains("cause_kind"), "only a workflow step reads the cause keys")
        let envelope = ChatExecutionContext.$currentWorkflowRunId.withValue(UUID()) {
            SubagentSession.envelope(for: error, tool: "agent")
        }
        let step = try #require(
            AgentNodeExecutor.stepError(from: envelope, fallback: "x", keepRetryable: true) as? ClassifiedNodeFailure)
        #expect(step.failure.kind == "provider_auth")
        #expect(step.failure.errorType == "RemoteProviderServiceError.requestFailed")
        #expect(step.failure.fixIn == .setup)
        #expect(!step.failure.retryable)
        #expect(step.failure.reason == "child_failed")
        #expect(step.message.contains("Delegated agent 'Planner' failed"))
    }

    @Test func unfinishedLoopExitBecomesAStepFailure() {
        let failure = ChatRunOutcome(kind: .outputLimit).nodeFailure
        #expect(failure.kind == "output_limit")
        #expect(failure.errorType == "ChatRunOutcome.output_limit")
        #expect(failure.fixIn == .settings)
        #expect(failure.retryable)
        #expect(!ChatRunOutcome(kind: .contextTooLong).nodeFailure.retryable)
    }

    @Test func completionCarriesTheChildsClassifiedCause() async throws {
        try await ChatHistoryTestStorage.run {
            let context = ExecutionContext(agentId: Agent.defaultId)
            let session = context.chatSession
            session.chatEngineFactory = { _ in MockChatEngine() }
            let taskID = UUID(), runID = UUID()
            session.sessionId = taskID
            session.delegatedToolFailure.begin(runID: runID)
            let state = BackgroundTaskState(id: taskID, taskTitle: "classified-cause",
                agentId: Agent.defaultId, chatSession: session, executionContext: context,
                status: .running, currentStep: "Running")
            let manager = BackgroundTaskManager.shared
            manager.registerTaskForTesting(state)
            manager.observeChatTask(state, session: session)
            defer { manager.finalizeTask(taskID) }
            session.isStreaming = true
            session.delegatedToolFailure.recordCause(Self.authFailure, runID: runID)
            session.lastStreamError = "HTTP 401: bad key"
            session.delegatedToolFailure.finish(runID: runID)
            session.isStreaming = false
            let completion = await manager.awaitCompletionWithToolFailure(taskID, timeoutSeconds: 2)
            guard case .failed = completion.result else {
                Issue.record("Expected failed background completion")
                return
            }
            #expect(completion.terminalToolFailure == nil)
            #expect(completion.terminalCause == Self.authFailure)
        }
    }

    // MARK: - Waiting on a person

    @Test func completionWatchdogDoesNotCountTimeTheTaskWaitsOnAPerson() async throws {
        try await ChatHistoryTestStorage.run {
            let context = ExecutionContext(agentId: Agent.defaultId)
            let session = context.chatSession
            session.chatEngineFactory = { _ in MockChatEngine() }
            let taskID = UUID()
            session.sessionId = taskID
            let state = BackgroundTaskState(id: taskID, taskTitle: "paused-watchdog",
                agentId: Agent.defaultId, chatSession: session, executionContext: context,
                status: .waitingForInput, currentStep: "Waiting for approval")
            let manager = BackgroundTaskManager.shared
            manager.registerTaskForTesting(state)
            defer { manager.finalizeTask(taskID) }
            let pauses = DeadlineClock()
            pauses.pause()
            let started = ContinuousClock.now
            let waiter = Task { @MainActor in
                await manager.awaitCompletionWithToolFailure(taskID, timeoutSeconds: 1, pausedBy: pauses)
            }
            try await Task.sleep(for: .milliseconds(2_500))
            #expect(manager.hasCompletionWaiterForTesting(taskID), "a 1 s watchdog stands still during the wait")
            pauses.resume()
            let completion = await waiter.value
            guard case .failed(let message) = completion.result else {
                Issue.record("Expected the watchdog to fire once the wait ended")
                return
            }
            #expect(message == "Background task timed out")
            #expect(ContinuousClock.now - started >= .milliseconds(3_000))
        }
    }

    @Test func completionWatchdogStillFiresOnActiveTime() async throws {
        try await ChatHistoryTestStorage.run {
            let context = ExecutionContext(agentId: Agent.defaultId)
            let taskID = UUID()
            context.chatSession.sessionId = taskID
            let state = BackgroundTaskState(id: taskID, taskTitle: "active-watchdog",
                agentId: Agent.defaultId, chatSession: context.chatSession, executionContext: context,
                status: .running, currentStep: "Running")
            let manager = BackgroundTaskManager.shared
            manager.registerTaskForTesting(state)
            defer { manager.finalizeTask(taskID) }
            let started = ContinuousClock.now
            let completion = await manager.awaitCompletionWithToolFailure(
                taskID, timeoutSeconds: 1, pausedBy: DeadlineClock())
            guard case .failed(let message) = completion.result else {
                Issue.record("Expected the watchdog to fire")
                return
            }
            #expect(message == "Background task timed out")
            #expect(ContinuousClock.now - started < .seconds(3))
        }
    }

}
