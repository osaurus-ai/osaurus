//
//  AgentToolLoopTests.swift
//
//  Unit tests for the canonical `AgentToolLoop` driver using scripted
//  hooks (a fake model step + fake tool executor). These pin the loop
//  policies the three surfaces share: iteration budgets and the warning
//  notice, dedupe replay, next-step bias staging, rejection policy,
//  surface-directed end, cancellation, and transient-retry accounting.
//

import Foundation
import Testing

@testable import OsaurusCore

// MARK: - Scripted harness

/// Builds `AgentLoopHooks` from a script of model steps and a canned
/// tool-result table, recording every hook crossing for assertions.
@MainActor
private final class ScriptedLoopSurface {
    var steps: [AgentLoopModelStep]
    /// Result envelope per tool name; defaults to a generic success.
    var toolResults: [String: AgentLoopToolExecution] = [:]
    var cancelled = false
    /// When true, `buildMessages` reports an advisory context estimate.
    var overBudget = false
    /// When non-nil, hooks expose `pendingTodoCount` returning this value
    /// (the chat surface's session-todo plumb).
    var pendingTodos: Int?
    var todoProgress: AgentTodoProgressSnapshot?
    var forceMissingTodoProgressSnapshot = false

    // Recorded crossings
    var builtNotices: [[String]] = []
    var executedCalls: [(name: String, args: String, callId: String)] = []
    var dedupedCalls: [(name: String, callId: String, held: String)] = []
    var willProcessCallIds: [String] = []
    var batchOutcomes: [[AgentLoopToolOutcome]] = []
    var emittedFinalTexts: [String] = []
    var emittedToolRejectionTexts: [String] = []
    var incompleteContinuationPreparations = 0
    var cancelOnIncompleteContinuation = false
    var trackedTaskContinuationPreparations = 0
    var cancelOnTrackedTaskContinuation = false
    var todoProgressSnapshotCalls = 0
    var cancelOnTodoProgressSnapshotCall: Int?

    init(steps: [AgentLoopModelStep]) {
        self.steps = steps
    }

    func makeHooks(
        includeFallbackText: Bool = true,
        includeTrackedTaskContinuation: Bool = false
    ) -> AgentLoopHooks {
        var hooks = AgentLoopHooks(
            isCancelled: { self.cancelled },
            buildMessages: { notices in
                self.builtNotices.append(notices)
                return AgentLoopIterationInput(
                    messages: [ChatMessage(role: "user", content: "task")],
                    overBudget: self.overBudget
                )
            },
            modelStep: { _, _ in
                guard !self.steps.isEmpty else { return .finalResponse }
                return self.steps.removeFirst()
            },
            prepareIncompleteReasoningContinuation: {
                self.incompleteContinuationPreparations += 1
                if self.cancelOnIncompleteContinuation {
                    self.cancelled = true
                }
            },
            prepareTrackedTaskContinuation: includeTrackedTaskContinuation
                ? {
                    self.trackedTaskContinuationPreparations += 1
                    if self.cancelOnTrackedTaskContinuation {
                        self.cancelled = true
                    }
                }
                : nil,
            willProcessCall: { _, callId in
                self.willProcessCallIds.append(callId)
            },
            onDedupedResult: { inv, callId, held in
                self.dedupedCalls.append((inv.toolName, callId, held))
            },
            executeTool: { inv, callId in
                self.executedCalls.append((inv.toolName, inv.jsonArguments, callId))
                return self.toolResults[inv.toolName]
                    ?? AgentLoopToolExecution(result: ToolEnvelope.success(tool: inv.toolName, text: "ok"))
            },
            onBatchComplete: { outcomes in
                self.batchOutcomes.append(outcomes)
                self.recordTodoProgress(from: outcomes)
            },
            pendingTodoCount: pendingTodos == nil ? nil : { self.pendingTodos ?? 0 },
            todoProgressSnapshot: includeTrackedTaskContinuation
                ? {
                    self.todoProgressSnapshotCalls += 1
                    if self.cancelOnTodoProgressSnapshotCall
                        == self.todoProgressSnapshotCalls
                    {
                        self.cancelled = true
                    }
                    return self.forceMissingTodoProgressSnapshot ? nil : self.todoProgress
                }
                : nil
        )
        if includeFallbackText {
            hooks.emitFallbackText = { text in
                self.emittedFinalTexts.append(text)
            }
        }
        hooks.emitToolRejectionText = { text in
            self.emittedToolRejectionTexts.append(text)
        }
        return hooks
    }

    private func recordTodoProgress(from outcomes: [AgentLoopToolOutcome]) {
        for outcome in outcomes where outcome.invocation.toolName == "todo" {
            guard !outcome.wasError, ToolEnvelope.isSuccess(outcome.result),
                let data = outcome.invocation.jsonArguments.data(using: .utf8),
                let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                let markdown = dict["markdown"] as? String
            else { continue }
            let todo = AgentTodo.parse(markdown)
            let snapshot = AgentTodoProgressSnapshot(
                done: todo.doneCount,
                total: todo.totalCount
            )
            todoProgress = snapshot
            pendingTodos = snapshot.pending
        }
    }
}

private func inv(_ name: String, _ args: String = "{}", callId: String? = nil) -> ServiceToolInvocation {
    ServiceToolInvocation(toolName: name, jsonArguments: args, toolCallId: callId)
}

private func loopTestTool(_ name: String) -> Tool {
    Tool(
        type: "function",
        function: ToolFunction(
            name: name,
            description: "Loop test tool \(name)",
            parameters: .object([
                "type": .string("object"),
                "properties": .object([:]),
            ])
        )
    )
}

private func chatPolicy(maxIterations: Int = 15) -> AgentLoopPolicy {
    AgentLoopPolicy(
        maxIterations: maxIterations,
        stopOnToolRejection: true,
        dedupeNoticeEnabled: true
    )
}

/// Chat's real policy: incomplete work ends in a truthful status step.
private func chatWrapUpPolicy(maxIterations: Int = 15) -> AgentLoopPolicy {
    AgentLoopPolicy(
        maxIterations: maxIterations,
        stopOnToolRejection: true,
        dedupeNoticeEnabled: true,
        wrapsUpIncompleteWork: true
    )
}

private func headlessPolicy(maxIterations: Int = 30) -> AgentLoopPolicy {
    AgentLoopPolicy(
        maxIterations: maxIterations,
        stopOnToolRejection: false,
        dedupeNoticeEnabled: false
    )
}

private func taskTrackingChatPolicy(
    maxIterations: Int = 15,
    threshold: Int = 3
) -> AgentLoopPolicy {
    AgentLoopPolicy(
        maxIterations: maxIterations,
        stopOnToolRejection: true,
        dedupeNoticeEnabled: true,
        todoRequiredBeforeToolCallCount: threshold
    )
}

// MARK: - Tests

@MainActor
struct AgentToolLoopTests {
    @Test func chatTodoPreconditionIsDisabledForEveryModelFamily() {
        for modelType in [
            "gemma4_moe", "qwen3_5", "qwen3_5_moe", "glm4_moe",
            "laguna_s21", "lfm2", "deepseek_v4", nil,
        ] {
            #expect(
                AgentToolLoop.chatTodoPreconditionThreshold(
                    hasTodoTool: true,
                    isLocalModel: true,
                    modelType: modelType
                ) == 0
            )
        }

        #expect(
                AgentToolLoop.chatTodoPreconditionThreshold(
                    hasTodoTool: true,
                    isLocalModel: false,
                    modelType: "gemma4_moe"
                ) == 0
        )
        #expect(
            AgentToolLoop.chatTodoPreconditionThreshold(
                hasTodoTool: false,
                isLocalModel: true,
                modelType: "qwen3_5_moe"
            ) == 0
        )
    }

    @Test func ordinaryActionsNeverRequireModelAuthoredTodo() async throws {
        let surface = ScriptedLoopSurface(steps: [
            .toolCalls([inv("web_search", #"{"query":"one"}"#)]),
            .toolCalls([inv("web_search", #"{"query":"two"}"#)]),
            .toolCalls([inv("web_search", #"{"query":"three"}"#)]),
            .finalResponse,
        ])
        var executedBatches: [[String]] = []
        var hooks = surface.makeHooks(includeTrackedTaskContinuation: true)
        hooks.executeBatch = { calls in
            executedBatches.append(calls.map { $0.invocation.toolName })
            return calls.map { call in
                if call.invocation.toolName == "web_search" {
                    // Correctable tool failures still describe attempted
                    // multi-step work and therefore count toward the gate.
                    return AgentLoopToolExecution(
                        result: ToolEnvelope.failure(
                            kind: .executionError,
                            message: "provider unavailable",
                            tool: call.invocation.toolName,
                            retryable: true
                        )
                    )
                }
                return AgentLoopToolExecution(
                    result: ToolEnvelope.success(tool: call.invocation.toolName, text: "ok")
                )
            }
        }

        let result = try await AgentToolLoop.run(
            policy: taskTrackingChatPolicy(),
            state: AgentTaskState(),
            hooks: hooks
        )

        #expect(result == AgentToolLoop.RunResult(exit: .finalResponse, iterations: 4))
        #expect(executedBatches == [
            ["web_search"], ["web_search"], ["web_search"],
        ])
        #expect(surface.batchOutcomes.count == 3)
        #expect(!surface.batchOutcomes.flatMap { $0 }.contains(where: {
            AgentToolLoop.isTaskTrackingRequiredResult($0.result)
        }))
    }

    @Test func parseableTodoInThirdBatchUnlocksSiblingAction() async throws {
        let surface = ScriptedLoopSurface(steps: [
            .toolCalls([inv("tool_one")]),
            .toolCalls([inv("tool_two")]),
            .toolCalls([
                inv("todo", #"{"markdown":"- [x] finish the task"}"#),
                inv("tool_three"),
            ]),
            .finalResponse,
        ])
        var executedBatches: [[String]] = []
        var hooks = surface.makeHooks(includeTrackedTaskContinuation: true)
        hooks.executeBatch = { calls in
            executedBatches.append(calls.map { $0.invocation.toolName })
            return calls.map {
                AgentLoopToolExecution(
                    result: ToolEnvelope.success(tool: $0.invocation.toolName, text: "ok")
                )
            }
        }

        let result = try await AgentToolLoop.run(
            policy: taskTrackingChatPolicy(),
            state: AgentTaskState(),
            hooks: hooks
        )

        #expect(result == AgentToolLoop.RunResult(exit: .finalResponse, iterations: 4))
        #expect(executedBatches == [
            ["tool_one"], ["tool_two"], ["todo", "tool_three"],
        ])
        #expect(!surface.batchOutcomes.flatMap { $0 }.contains(where: {
            AgentToolLoop.isTaskTrackingRequiredResult($0.result)
        }))
    }

    @Test func explicitCompleteRemainsAuthoritativeWithStaleTodo() async throws {
        let surface = ScriptedLoopSurface(steps: [
            .toolCalls([inv("todo", #"{"markdown":"- [ ] inspect\n- [ ] report"}"#)]),
            .toolCalls([inv("file_read", #"{"path":"report.txt"}"#)]),
            .toolCalls([
                inv(
                    "complete",
                    #"{"summary":"Read the available report, but the second required source is unavailable."}"#
                )
            ]),
        ])
        var executedBatches: [[String]] = []
        var hooks = surface.makeHooks(includeTrackedTaskContinuation: true)
        hooks.executeBatch = { calls in
            executedBatches.append(calls.map { $0.invocation.toolName })
            return calls.map { call in
                AgentLoopToolExecution(
                    result: ToolEnvelope.success(tool: call.invocation.toolName, text: "ok"),
                    endRun: call.invocation.toolName == "complete"
                )
            }
        }

        let result = try await AgentToolLoop.run(
            policy: chatPolicy(),
            state: AgentTaskState(),
            hooks: hooks
        )

        #expect(result == AgentToolLoop.RunResult(exit: .endedBySurface, iterations: 3))
        #expect(executedBatches == [["todo"], ["file_read"], ["complete"]])
        #expect(!surface.batchOutcomes.flatMap { $0 }.contains(where: {
            AgentToolLoop.isTodoProgressUpdateRequiredResult($0.result)
        }))
        #expect(surface.todoProgress == AgentTodoProgressSnapshot(done: 0, total: 2))
    }

    @Test func precedingTodoInSameBatchCanRefreshBeforeBlockedComplete() async throws {
        let surface = ScriptedLoopSurface(steps: [
            .toolCalls([inv("todo", #"{"markdown":"- [ ] inspect\n- [ ] report"}"#)]),
            .toolCalls([inv("file_read", #"{"path":"report.txt"}"#)]),
            .toolCalls([
                inv("todo", #"{"markdown":"- [x] inspect\n- [ ] report"}"#),
                inv(
                    "complete",
                    #"{"summary":"Read and verified the available report; the final report remains blocked on the missing source."}"#
                ),
            ]),
        ])
        var executedBatches: [[String]] = []
        var hooks = surface.makeHooks(includeTrackedTaskContinuation: true)
        hooks.executeBatch = { calls in
            executedBatches.append(calls.map { $0.invocation.toolName })
            return calls.map { call in
                AgentLoopToolExecution(
                    result: ToolEnvelope.success(tool: call.invocation.toolName, text: "ok"),
                    endRun: call.invocation.toolName == "complete"
                )
            }
        }

        let result = try await AgentToolLoop.run(
            policy: chatPolicy(),
            state: AgentTaskState(),
            hooks: hooks
        )

        #expect(result == AgentToolLoop.RunResult(exit: .endedBySurface, iterations: 3))
        #expect(executedBatches == [["todo"], ["file_read"], ["todo", "complete"]])
        #expect(!surface.batchOutcomes.flatMap { $0 }.contains(where: {
            AgentToolLoop.isTodoProgressUpdateRequiredResult($0.result)
        }))
        #expect(surface.todoProgress == AgentTodoProgressSnapshot(done: 1, total: 2))
    }

    @Test func repeatedSemanticTodoRemainsModelOwnedState() async throws {
        let surface = ScriptedLoopSurface(steps: [
            .toolCalls([inv("todo", #"{"markdown":"- [ ] inspect\n- [ ] answer"}"#)]),
            // Presentation changes do not turn an unchanged 0/2 checklist
            // into progress.
            .toolCalls([inv("todo", #"{"markdown":"Plan\n* [ ] inspect\n* [ ] answer"}"#)]),
            .toolCalls([inv("todo", #"{"markdown":"- [x] inspect\n- [ ] answer"}"#)]),
            .toolCalls([inv("todo", #"{"markdown":"- [x] inspect\n- [x] answer"}"#)]),
            .finalResponse,
        ])

        let result = try await AgentToolLoop.run(
            policy: chatPolicy(),
            state: AgentTaskState(),
            hooks: surface.makeHooks(includeTrackedTaskContinuation: true)
        )

        #expect(result == AgentToolLoop.RunResult(exit: .finalResponse, iterations: 5))
        #expect(surface.executedCalls.map(\.name) == ["todo", "todo", "todo", "todo"])
        #expect(!surface.batchOutcomes.flatMap { $0 }.contains(where: {
            AgentToolLoop.isTodoNoProgressResult($0.result)
        }))
        #expect(surface.todoProgress == AgentTodoProgressSnapshot(done: 2, total: 2))
    }

    @Test func batchExecutorAlsoAllowsRepeatedSemanticTodo() async throws {
        let surface = ScriptedLoopSurface(steps: [
            .toolCalls([inv("todo", #"{"markdown":"- [ ] inspect\n- [ ] answer"}"#)]),
            .toolCalls([inv("todo", #"{"markdown":"- [ ] inspect\n- [ ] answer"}"#)]),
            .toolCalls([inv("todo", #"{"markdown":"- [x] inspect\n- [x] answer"}"#)]),
            .finalResponse,
        ])
        var executedBatches: [[String]] = []
        var hooks = surface.makeHooks(includeTrackedTaskContinuation: true)
        hooks.executeBatch = { calls in
            executedBatches.append(calls.map { $0.invocation.toolName })
            return calls.map {
                AgentLoopToolExecution(
                    result: ToolEnvelope.success(tool: $0.invocation.toolName, text: "ok")
                )
            }
        }

        let result = try await AgentToolLoop.run(
            policy: chatPolicy(),
            state: AgentTaskState(),
            hooks: hooks
        )

        #expect(result == AgentToolLoop.RunResult(exit: .finalResponse, iterations: 4))
        #expect(executedBatches == [["todo"], ["todo"], ["todo"]])
        #expect(!surface.batchOutcomes.flatMap { $0 }.contains(where: {
            AgentToolLoop.isTodoNoProgressResult($0.result)
        }))
        #expect(surface.todoProgress == AgentTodoProgressSnapshot(done: 2, total: 2))
    }

    @Test func unchangedTodoAfterUnproductiveWorkAllowsHonestBlockedComplete() async throws {
        let surface = ScriptedLoopSurface(steps: [
            .toolCalls([inv("todo", #"{"markdown":"- [ ] fetch source\n- [ ] report"}"#)]),
            .toolCalls([inv("web_fetch", #"{"url":"https://blocked.example"}"#)]),
            .toolCalls([inv("todo", #"{"markdown":"- [ ] fetch source\n- [ ] report"}"#)]),
            .toolCalls([
                inv(
                    "complete",
                    #"{"summary":"The source fetch failed and no claims could be verified, so both tracked items remain honestly blocked."}"#
                )
            ]),
        ])
        surface.toolResults["web_fetch"] = AgentLoopToolExecution(
            result: ToolEnvelope.success(
                tool: "web_fetch",
                text: "The provider returned no extractable source content."
            )
        )
        surface.toolResults["complete"] = AgentLoopToolExecution(
            result: ToolEnvelope.success(tool: "complete", text: "closed blocked"),
            endRun: true
        )

        let result = try await AgentToolLoop.run(
            policy: chatPolicy(),
            state: AgentTaskState(),
            hooks: surface.makeHooks(includeTrackedTaskContinuation: true)
        )

        #expect(result == AgentToolLoop.RunResult(exit: .endedBySurface, iterations: 4))
        #expect(surface.executedCalls.map(\.name) == ["todo", "web_fetch", "todo", "complete"])
        #expect(!surface.batchOutcomes.flatMap { $0 }.contains(where: {
            AgentToolLoop.isTodoNoProgressResult($0.result)
        }))
        #expect(!surface.batchOutcomes.flatMap { $0 }.contains(where: {
            AgentToolLoop.isTodoProgressUpdateRequiredResult($0.result)
        }))
        #expect(surface.todoProgress == AgentTodoProgressSnapshot(done: 0, total: 2))
    }

    @Test func staleSessionTodoNeverCreatesAnActionGate() async throws {
        let surface = ScriptedLoopSurface(steps: [
            .toolCalls([inv("tool_one")]),
            .toolCalls([inv("tool_two")]),
            .toolCalls([inv("tool_three")]),
            .finalResponse,
        ])
        // Simulate a completed Todo left by an older user turn. Only a Todo
        // successfully emitted during this logical run may unlock actions.
        surface.pendingTodos = 0
        surface.todoProgress = AgentTodoProgressSnapshot(done: 2, total: 2)
        var executedBatches: [[String]] = []
        var hooks = surface.makeHooks(includeTrackedTaskContinuation: true)
        hooks.executeBatch = { calls in
            executedBatches.append(calls.map { $0.invocation.toolName })
            return calls.map {
                AgentLoopToolExecution(
                    result: ToolEnvelope.success(tool: $0.invocation.toolName, text: "ok")
                )
            }
        }

        let result = try await AgentToolLoop.run(
            policy: taskTrackingChatPolicy(),
            state: AgentTaskState(),
            hooks: hooks
        )

        #expect(result == AgentToolLoop.RunResult(exit: .finalResponse, iterations: 4))
        #expect(executedBatches == [["tool_one"], ["tool_two"], ["tool_three"]])
        #expect(!surface.batchOutcomes.flatMap { $0 }.contains(where: {
            AgentToolLoop.isTaskTrackingRequiredResult($0.result)
        }))
    }

    @Test func headlessPolicyDoesNotImposeChatTodoPrecondition() async throws {
        let surface = ScriptedLoopSurface(steps: [
            .toolCalls([inv("tool_one")]),
            .toolCalls([inv("tool_two")]),
            .toolCalls([inv("tool_three")]),
            .finalResponse,
        ])

        let result = try await AgentToolLoop.run(
            policy: headlessPolicy(),
            state: AgentTaskState(),
            hooks: surface.makeHooks()
        )

        #expect(result == AgentToolLoop.RunResult(exit: .finalResponse, iterations: 4))
        #expect(surface.executedCalls.map(\.name) == ["tool_one", "tool_two", "tool_three"])
        #expect(!surface.batchOutcomes.flatMap { $0 }.contains(where: {
            AgentToolLoop.isTaskTrackingRequiredResult($0.result)
        }))
    }

    @Test func finalResponseOnFirstStepEndsRun() async throws {
        let surface = ScriptedLoopSurface(steps: [.finalResponse])
        let result = try await AgentToolLoop.run(
            policy: chatPolicy(),
            state: AgentTaskState(),
            hooks: surface.makeHooks()
        )
        #expect(result == AgentToolLoop.RunResult(exit: .finalResponse, iterations: 1))
        #expect(surface.executedCalls.isEmpty)
        #expect(surface.builtNotices == [[]])
    }

    @Test func reasoningOnlyLengthIsNotClassifiedAsFinalResponse() {
        let step = AgentLoopModelStep.classifyTerminal(
            contentIsBlank: true,
            thinkingIsBlank: false,
            stopReason: "length",
            requiresVisibleFinalResponse: true
        )
        guard case .lengthExhausted = step else {
            Issue.record("reasoning-only stop=length must be lengthExhausted")
            return
        }
    }

    @Test func reasoningOnlyNaturalStopRequiresVisibleAnswer() {
        let step = AgentLoopModelStep.classifyTerminal(
            contentIsBlank: true,
            thinkingIsBlank: false,
            stopReason: "stop",
            requiresVisibleFinalResponse: true
        )
        guard case .incompleteReasoning = step else {
            Issue.record("reasoning-only natural stop must not masquerade as a final answer")
            return
        }
    }

    @Test func intentionalReasoningOnlyDirectChatRemainsFinal() {
        let step = AgentLoopModelStep.classifyTerminal(
            contentIsBlank: true,
            thinkingIsBlank: false,
            stopReason: "stop",
            requiresVisibleFinalResponse: false
        )
        guard case .finalResponse = step else {
            Issue.record("a no-tool reasoning-only direct chat must remain a valid final response")
            return
        }
    }

    @Test func intentionalUnclosedReasoningOnlyDirectChatRemainsFinal() {
        let step = AgentLoopModelStep.classifyTerminal(
            contentIsBlank: true,
            thinkingIsBlank: false,
            stopReason: "stop",
            unclosedReasoning: true,
            requiresVisibleFinalResponse: false
        )
        guard case .finalResponse = step else {
            Issue.record("a no-tool reasoning-only direct chat preserves its current product contract")
            return
        }
    }

    @Test func visibleResponsePolicyDoesNotConfuseAvailableSchemasWithToolWork() {
        #expect(
            !AgentLoopVisibleResponsePolicy.requiresVisibleFinalResponse(
                hasStructuredToolWork: false,
                isRemoteAgentTarget: false
            )
        )
        #expect(
            AgentLoopVisibleResponsePolicy.requiresVisibleFinalResponse(
                hasStructuredToolWork: true,
                isRemoteAgentTarget: false
            )
        )
        #expect(
            AgentLoopVisibleResponsePolicy.requiresVisibleFinalResponse(
                hasStructuredToolWork: false,
                isRemoteAgentTarget: true
            )
        )
    }

    @Test func unclosedReasoningWithContentEndsWithoutTransparentReplay() {
        let step = AgentLoopModelStep.classifyTerminal(
            contentIsBlank: false,
            thinkingIsBlank: false,
            stopReason: "stop",
            unclosedReasoning: true,
            requiresVisibleFinalResponse: true
        )
        guard case .incompleteVisibleResponse = step else {
            Issue.record("visible partial content must not be concatenated with a transparent replay")
            return
        }
    }

    // MARK: - Exit diagnostics (campaign: agent-loop premature stops)

    /// Capture the diagnostics side channel for one scripted run.
    private func runCapturingDiagnostics(
        steps: [AgentLoopModelStep]
    ) async throws -> (AgentToolLoop.RunResult, AgentToolLoop.ExitDiagnostics?) {
        let surface = ScriptedLoopSurface(steps: steps)
        var hooks = surface.makeHooks()
        var captured: AgentToolLoop.ExitDiagnostics?
        hooks.recordExitDiagnostics = { captured = $0 }
        let result = try await AgentToolLoop.run(
            policy: chatPolicy(),
            state: AgentTaskState(),
            hooks: hooks
        )
        return (result, captured)
    }

    /// The reason this telemetry exists: a run that ANSWERED and a run that
    /// GAVE UP after exhausting announce-only recovery return byte-identical
    /// `RunResult`s. Behaviour is unchanged — the two runs really do end the
    /// same way — but they are no longer indistinguishable to an operator.
    @Test func exitDiagnosticsSeparateAnAnswerFromAnExhaustedRecovery() async throws {
        let (ordinary, ordinaryDiagnostics) = try await runCapturingDiagnostics(
            steps: [.finalResponse]
        )
        // Budget is `maxAnnouncedToolCallRetries` (2); the third announce-only
        // turn exhausts recovery and the preamble is kept as the answer.
        let (surrendered, surrenderedDiagnostics) = try await runCapturingDiagnostics(
            steps: [.announcedToolCall, .announcedToolCall, .announcedToolCall]
        )

        // Both end as `.finalResponse` on iteration 1 — the ambiguity this
        // telemetry addresses. If this assertion ever fails, BEHAVIOUR
        // changed and that is a separate review question.
        #expect(ordinary.exit == .finalResponse)
        #expect(surrendered.exit == .finalResponse)
        #expect(ordinary == surrendered)

        // The diagnostics separate them.
        #expect(ordinaryDiagnostics?.origin == .ordinaryModelFinal)
        #expect(ordinaryDiagnostics?.counters.total == 0)
        #expect(surrenderedDiagnostics?.origin == .announcedToolCallRecoveryExhausted)
        #expect((surrenderedDiagnostics?.counters.announcedToolCall ?? 0) > 0)
    }

    /// Counters are RUN TOTALS, not the current streak. A successful tool
    /// step resets the driver's `consecutive*` counters, so reading those at
    /// exit would report zero for an alternating stall/tool pattern — the
    /// exact shape that burns wall-clock while making no net progress.
    @Test func exitDiagnosticsCountRecoveriesAcrossAResettingToolStep() async throws {
        let (_, diagnostics) = try await runCapturingDiagnostics(
            steps: [
                .announcedToolCall,
                .toolCalls([inv("file_read")]),
                .announcedToolCall,
                .finalResponse,
            ]
        )
        #expect(diagnostics?.origin == .ordinaryModelFinal)
        #expect(diagnostics?.counters.announcedToolCall == 2)
    }

    // MARK: - Announce-only turns (osaurus#2439)

    /// The failure the user reported as "the file_write calls are not
    /// executing". The model wrote "Let me write the first batch:" and
    /// stopped; the loop read that as a finished answer and ended the turn,
    /// so nothing ran and the next turn the model concluded its own tools
    /// were broken. Text that only announces a call is recoverable.
    @Test func announceOnlyTextIsRecoverableNotFinal() {
        let announcements = [
            "Let me write the first batch:",
            "Reading the core wiki pages and writing them:",
            "Good — the wiki is cloned. Let me start:",
            "The file-write tool is still down. Let me take a different approach:",
            "Let me check the result",
            "I'll write the remaining documents now",
        ]
        for text in announcements {
            let step = AgentLoopModelStep.classifyTerminal(
                contentIsBlank: false,
                thinkingIsBlank: true,
                stopReason: "stop",
                requiresVisibleFinalResponse: false,
                toolsWereOffered: true,
                content: text
            )
            guard case .announcedToolCall = step else {
                Issue.record("announce-only text must not end the run: \(text)")
                return
            }
        }
    }

    /// Ornith 9B, folder attached, file_write available (2026-09-06, session
    /// 58544EC9, run 063659): these three endings closed R1/R2/R3 as final
    /// answers with zero announce notices because the closing-sentence rule
    /// only knew try/fetch/check/read/search/run/open/look/pull/grab. Each is
    /// a promise of work, so each must be recovered.
    @Test func closingSentenceAnnouncementsFromTheFolderRunAreRecoverable() {
        let endings = [
            "I have solid sources now. Let me get one more with scientific detail on the mechanism and cocoa powder specifics.",
            "I have enough sources. Let me write the research report to the host files folder.",
            "No, I haven't written the file yet. Let me do that now.",
            "I have four solid sources. Let me get one more specifically on the cocoa/chocolate clinical study to complete the picture.",
            // 128 characters, above the old 120-character bound (run 121436 R1).
            "I'll search for more accessible sources with the scientific data, including the 71% inhibition figure and peer-reviewed studies.",
            // Three retries streamed into one bubble with no separator (run 130916 R2).
            "I have gathered comprehensive information from six sources. Let me now append the additional content from the apollo247.com source to my document.I'll append the extracted text from the apollo247.com source to my document.I'll append the extracted text from the apollo247.com source to my document.",
        ]
        for text in endings {
            #expect(AgentLoopModelStep.isAnnounceOnly(text), "must be recovered: \(text)")
            let step = AgentLoopModelStep.classifyTerminal(
                contentIsBlank: false,
                thinkingIsBlank: true,
                stopReason: "stop",
                requiresVisibleFinalResponse: false,
                toolsWereOffered: true,
                content: text
            )
            guard case .announcedToolCall = step else {
                Issue.record("announce-only closing sentence must not end the run: \(text)")
                return
            }
        }
        // Sign-offs and requests to the user that open the same way stay final.
        let signOffs = [
            "The report is at hostfiles/report.md. Let me know if you want the sources expanded.",
            "Done. I'll be here if you need more.",
            "The file is written and verified. I will wait for your review before continuing.",
            "That page is blocked everywhere I tried. I'll need a different source from you to go further.",
            // Decimal points and abbreviations are not sentence boundaries: no uppercase after them.
            "The inhibition was 63.5% in the 2009 trial (Hotz et al. 2009). Let me know if you want the table.",
        ]
        for text in signOffs {
            #expect(!AgentLoopModelStep.isAnnounceOnly(text), "must stay final: \(text)")
        }
    }

    /// The two continuations that still ended untruthfully on 2026-09-06
    /// (folder attached, file already written):
    /// (a) run 065533 R2 — "I'll continue by fetching the next source to
    ///     extract more detailed information…" announced twice, then the
    ///     narration accepted as the final answer;
    /// (b) run 075032 R2 — the same blocked URL until the second replay,
    ///     then "The requested action was not completed." as the answer.
    /// Under chat's policy both must end in ONE tool-free status step whose
    /// notice names the completed/undone/blocked split; headless surfaces
    /// keep their previous exits.
    @Test func exhaustedAnnouncementsEndInATruthfulStatusStepNotAPromise() async throws {
        let promise = "I'll continue by fetching the next source to extract more detailed information about chocolate and iron absorption."
        let surface = ScriptedLoopSurface(steps: [
            .announcedToolCall, .announcedToolCall, .announcedToolCall, .finalResponse,
        ])
        let result = try await AgentToolLoop.run(
            policy: chatWrapUpPolicy(), state: AgentTaskState(), hooks: surface.makeHooks())
        #expect(result.exit == .finalResponse)
        // Two nudges were delivered, the third announcement is not retried,
        // and no fourth model step runs inside the loop.
        #expect(surface.builtNotices.count == 3)
        let notice = try #require(result.wrapUpNotice)
        #expect(notice.contains("described the next action 3 times without making a tool call"))
        #expect(notice.contains("what remains undone"))
        #expect(notice.contains("Do not promise to do it next"))
        // Run 123927 R1: the status step listed the completed sources truthfully
        // and then closed with "Writing it now." — a promise no tool can keep
        // in a tool-free response.
        #expect(notice.contains("This response ends the turn: do not promise any further action (fetching, writing, verifying)"))
        _ = promise

        // Headless: the narration is still accepted as final, no wrap-up.
        let headless = ScriptedLoopSurface(steps: [
            .announcedToolCall, .announcedToolCall, .announcedToolCall, .finalResponse,
        ])
        let headlessResult = try await AgentToolLoop.run(
            policy: chatPolicy(), state: AgentTaskState(), hooks: headless.makeHooks())
        #expect(headlessResult.exit == .finalResponse)
        #expect(headlessResult.wrapUpNotice == nil)
    }

    @Test func repeatedRetrievalFailureEndsInATruthfulStatusStepNotAnErrorSentence() async throws {
        let args = #"{"url":"https://www.academia.edu/145246435/Iron_bioavailability_of_cocoa_powder"}"#
        let failure = ToolEnvelope.failure(
            kind: .executionError,
            message: "No page content was retrieved from any attempted source.",
            tool: "search_and_extract",
            retryable: false
        )
        let surface = ScriptedLoopSurface(steps: [
            .toolCalls([inv("search_and_extract", args)]),
            .toolCalls([inv("search_and_extract", args)]),
            .toolCalls([inv("search_and_extract", args)]),
            .finalResponse,
        ])
        var hooks = surface.makeHooks()
        var rejectionTexts: [String] = []
        hooks.emitToolRejectionText = { rejectionTexts.append($0) }
        hooks.executeBatch = { calls in
            calls.map { _ in AgentLoopToolExecution(result: failure, isError: true) }
        }
        let result = try await AgentToolLoop.run(
            policy: chatWrapUpPolicy(), state: AgentTaskState(), hooks: hooks)
        #expect(result.exit == .finalResponse)
        #expect(rejectionTexts.isEmpty, "no 'The requested action was not completed.' sentence")
        let notice = try #require(result.wrapUpNotice)
        #expect(notice.contains("has failed 3 times"))
        #expect(notice.contains("cached replay of the earlier failure, not a new network request"))
        #expect(notice.contains("keep every successful result"))
        #expect(notice.contains("This response ends the turn: do not promise any further action (fetching, writing, verifying)"))
        // The replayed envelopes in the transcript say they are cached, so
        // "I retried" cannot be an honest reading of them.
        let replays = surface.batchOutcomes.flatMap { $0 }.filter { $0.wasDeduped }
        #expect(replays.count == 2)
        for replay in replays {
            #expect(replay.result.contains("\"cached_replay\":true"))
            #expect(replay.result.contains("Cached replay of the identical earlier attempt (no new network request was made)."))
        }
        // The successful and failed rows were all recorded before the wrap-up.
        #expect(surface.batchOutcomes.count == 3)
    }

    /// Cross-family control for the widened announcement rules: ordinary
    /// answers, quotations, code, abbreviations, decimals and non-English
    /// text must stay final, whatever family produced them. A false positive
    /// here costs every model an extra generation.
    @Test func ordinaryAnswersAcrossStylesStayFinal() {
        let answers = [
            // Plain answers that happen to open with first-person verbs.
            "I'll be honest: the evidence is mixed, and the effect size is small.",
            "I will summarize what the three sources agree on: cocoa polyphenols bind non-heme iron in the gut.",
            "Let me know if you want the table as CSV.",
            // Quotations and reported speech.
            "The author writes: \"Let me try to explain the mechanism.\" That sentence is the paper's framing, not a plan.",
            "As Hotz et al. put it, \"we will fetch further samples in a follow-up study\".",
            // Code and technical text (fenced, inline, identifiers, versions).
            "Use `git fetch origin` and then `git rebase origin/main`.",
            "```swift\nlet me = Person()\nprint(me.fetch())\n```",
            "The fix landed in v1.6.28. Upgrade with `brew upgrade vmlx`.",
            // Abbreviations, decimals, initials, ellipses.
            "Absorption fell 63.5% (Hotz et al. 2009). Prof. J. R. Hunt reported similar figures i.e. a 50–70% drop.",
            "Results: 12.5 mg/100 g vs. 3.1 mg/100 g. Sources: USDA ARS, NIH ODS.",
            "The mechanism is well established… the polyphenols chelate Fe3+ in the lumen.",
            // Non-English answers.
            "Sí: el cacao inhibe la absorción de hierro no hemo. Déjame saber si quieres las fuentes.",
            "Ja, Kakao hemmt die Aufnahme von Nicht-Häm-Eisen. Ich werde die Quellen unten auflisten:\n- USDA\n- NIH",
            "はい、ココアは非ヘム鉄の吸収を阻害します。詳細は上記の通りです。",
            "Oui, le cacao inhibe l'absorption du fer non héminique. Voici les sources : USDA, NIH.",
            // Structural tails.
            "Summary:\n- Yes, moderately.\n- Separate cocoa from iron-rich meals by an hour.\n- Vitamin C offsets it.",
            "| Food | Iron mg | Inhibition |\n|---|---|---|\n| Cocoa | 13.9 | high |",
        ]
        for text in answers {
            #expect(!AgentLoopModelStep.isAnnounceOnly(text), "must stay final: \(text)")
            let step = AgentLoopModelStep.classifyTerminal(
                contentIsBlank: false,
                thinkingIsBlank: true,
                stopReason: "stop",
                requiresVisibleFinalResponse: false,
                toolsWereOffered: true,
                content: text
            )
            guard case .finalResponse = step else {
                Issue.record("a real answer must stay final: \(text)")
                return
            }
        }
    }

    /// The guard that matters most: a real answer must never be re-run. A
    /// false positive here costs the user a duplicated response.
    @Test func genuineAnswersStayFinal() {
        let answers = [
            "I loaded 10 wiki pages into the collection. Search for `Execute-MSI` to find them.",
            "Here is what I found:\n\n- Home.md\n- README.md\n- Toolkit-Usage.md",
            "The repo is cloned at `~/psapp/wiki`.",
            "Done. Both files were written.",
            "```\nlet me start:\n```",
        ]
        for text in answers {
            let step = AgentLoopModelStep.classifyTerminal(
                contentIsBlank: false,
                thinkingIsBlank: true,
                stopReason: "stop",
                requiresVisibleFinalResponse: false,
                toolsWereOffered: true,
                content: text
            )
            guard case .finalResponse = step else {
                Issue.record("a real answer must stay final: \(text)")
                return
            }
        }
    }

    /// With no tools in the schema there is no call to be missing, so the
    /// same text is simply the answer.
    @Test func announceOnlyTextIsFinalWhenNoToolsWereOffered() {
        let step = AgentLoopModelStep.classifyTerminal(
            contentIsBlank: false,
            thinkingIsBlank: true,
            stopReason: "stop",
            requiresVisibleFinalResponse: false,
            toolsWereOffered: false,
            content: "Let me write the first batch:"
        )
        guard case .finalResponse = step else {
            Issue.record("tools-off turns have no missing call to recover")
            return
        }
    }

    /// Surfaces that do not pass `content` keep their previous behaviour
    /// exactly — the recovery is opt-in per call site.
    @Test func omittedContentPreservesFinalResponseClassification() {
        let step = AgentLoopModelStep.classifyTerminal(
            contentIsBlank: false,
            thinkingIsBlank: true,
            stopReason: "stop",
            requiresVisibleFinalResponse: false,
            toolsWereOffered: true
        )
        guard case .finalResponse = step else {
            Issue.record("classification must be unchanged when content is not supplied")
            return
        }
    }

    /// `stop=length` and reasoning-only outcomes are decided before the
    /// announcement check and keep their own typed recoveries.
    @Test func announceCheckDoesNotShadowEarlierTerminalReasons() {
        let truncated = AgentLoopModelStep.classifyTerminal(
            contentIsBlank: false,
            thinkingIsBlank: true,
            stopReason: "length",
            requiresVisibleFinalResponse: false,
            toolsWereOffered: true,
            content: "Let me write the first batch:"
        )
        guard case .lengthExhausted = truncated else {
            Issue.record("an output-cap stop stays authoritative")
            return
        }
    }

    // MARK: - Continuation requests (osaurus#2439)

    /// "keeps stopping and asking to be let to continue". The model ends a
    /// turn it was asked to finish by requesting permission to carry on. The
    /// classifier flags the shape; the driver decides, using the pending-todo
    /// count, whether it is a stall or a real question.
    @Test func permissionToContinueIsFlagged() {
        let stalls = [
            "I'm actively working on pages 2-11 of the documentation scrape. "
                + "Let me keep this going — would you like me to continue or make any adjustments?",
            "Shall I continue?",
            "That's 22 of 30 done. Want me to keep going?",
            "I can do the rest the same way. Should I proceed?",
        ]
        for text in stalls {
            let step = AgentLoopModelStep.classifyTerminal(
                contentIsBlank: false,
                thinkingIsBlank: true,
                stopReason: "stop",
                requiresVisibleFinalResponse: false,
                toolsWereOffered: true,
                content: text
            )
            guard case .continuationRequest = step else {
                Issue.record("permission-to-continue must be flagged: \(text)")
                return
            }
        }
    }

    /// A substantive question is the model doing the right thing and must
    /// still reach the user. This is the boundary the whole fix rests on.
    @Test func substantiveQuestionsAreNotTreatedAsStalls() {
        let questions = [
            "Which version of the toolkit do you mean — v3 or v4.1?",
            "The wiki and the docs site disagree on the default log path. Which should I trust?",
            "Do you want the nested function pages too, or just the top-level categories?",
            "I found 62 documents. Should I delete them all, or only the v3 ones?",
        ]
        for text in questions {
            let step = AgentLoopModelStep.classifyTerminal(
                contentIsBlank: false,
                thinkingIsBlank: true,
                stopReason: "stop",
                requiresVisibleFinalResponse: false,
                toolsWereOffered: true,
                content: text
            )
            guard case .finalResponse = step else {
                Issue.record("a real question must end the turn: \(text)")
                return
            }
        }
    }

    /// Only the CLOSING line counts — a mid-answer aside about continuing
    /// does not make a finished answer a stall.
    @Test func continuationPhraseMidAnswerDoesNotFlag() {
        let step = AgentLoopModelStep.classifyTerminal(
            contentIsBlank: false,
            thinkingIsBlank: true,
            stopReason: "stop",
            requiresVisibleFinalResponse: false,
            toolsWereOffered: true,
            content: "You asked whether I should continue, so I did.\nAll 30 pages are loaded."
        )
        guard case .finalResponse = step else {
            Issue.record("a completed answer must not be re-run")
            return
        }
    }

    /// The nudge has to grant the authorization explicitly and point at
    /// `clarify` for questions that really do need the user.
    @Test func continuationNoticeAuthorizesAndRedirectsRealQuestions() {
        let notice = AgentToolLoop.continuationRequestNotice(pending: 9)
        #expect(notice.contains("Yes — continue"))
        #expect(notice.contains("9 items remain"))
        #expect(notice.contains("`clarify`"))
        #expect(AgentToolLoop.continuationRequestNotice(pending: 1).contains("1 item remains"))
    }

    /// Repetition can be requested data: quotes, code and fixture rows are
    /// not grounds to override the runtime's terminal reason or retry a turn.
    @Test func repeatedVisibleDataKeepsTheAuthoritativeTerminalReason() async throws {
        let line = "The north gate remains open.\n"
        let payloads = [
            String(repeating: line, count: 20),
            String(repeating: "> " + line, count: 20),
            "~~~text\n" + String(repeating: line, count: 20) + "~~~",
            "```text\n" + String(repeating: line, count: 20) + "```",
            "| Status |\n| --- |\n" + String(repeating: "| unchanged |\n", count: 20),
        ]
        for content in payloads {
            let completed = AgentLoopModelStep.classifyTerminal(
                contentIsBlank: false,
                thinkingIsBlank: false,
                stopReason: "stop",
                requiresVisibleFinalResponse: true,
                toolsWereOffered: true,
                content: content
            )
            guard case .finalResponse = completed else {
                Issue.record("requested repeated data must respect natural stop")
                continue
            }
            for policy in [chatPolicy(), headlessPolicy()] {
                let surface = ScriptedLoopSurface(steps: [completed, .emptyResponse])
                let result = try await AgentToolLoop.run(
                    policy: policy, state: AgentTaskState(), hooks: surface.makeHooks()
                )
                #expect(result.exit == .finalResponse)
                #expect(result.iterations == 1)
                #expect(surface.steps.count == 1, "no extra generation for repeated data")
                #expect(surface.builtNotices == [[]], "no injected repetition instruction")
                #expect(surface.emittedFinalTexts.isEmpty, "no fake task-size fallback")
                #expect(surface.executedCalls.isEmpty)
            }

            let capped = AgentLoopModelStep.classifyTerminal(
                contentIsBlank: false,
                thinkingIsBlank: false,
                stopReason: "length",
                requiresVisibleFinalResponse: true,
                toolsWereOffered: true,
                content: content
            )
            guard case .lengthExhausted = capped else {
                Issue.record("an explicit output limit must remain authoritative")
                continue
            }
            let surface = ScriptedLoopSurface(steps: [capped, .finalResponse])
            let result = try await AgentToolLoop.run(
                policy: chatPolicy(), state: AgentTaskState(), hooks: surface.makeHooks()
            )
            #expect(result.exit == .lengthExhausted)
            #expect(surface.steps.count == 1, "a capped turn must not silently retry")
            #expect(surface.builtNotices == [[]])
            #expect(surface.emittedFinalTexts == [AgentToolLoop.lengthExhaustedFallback])
        }
    }

    @Test func recoveryIdempotencyOrdinalDistinguishesLogicalReplayOnly() {
        let messages = [ChatMessage(role: "user", content: "Do the task.")]
        let first = AgentToolLoop.recoveryAwareIdempotencySuffix(
            messages: messages,
            incompleteReasoningRetryOrdinal: 0
        )
        let transportRetry = AgentToolLoop.recoveryAwareIdempotencySuffix(
            messages: messages,
            incompleteReasoningRetryOrdinal: 0
        )
        let reasoningRetry = AgentToolLoop.recoveryAwareIdempotencySuffix(
            messages: messages,
            incompleteReasoningRetryOrdinal: 1
        )

        #expect(first == transportRetry)
        #expect(first != reasoningRetry)
        #expect(first.hasPrefix("r0-"))
        #expect(reasoningRetry.hasPrefix("r1-"))
    }

    @Test func visibleIncompleteResponseEndsWithoutRetryOrGenericFallback() async throws {
        let surface = ScriptedLoopSurface(steps: [
            .incompleteVisibleResponse,
            .finalResponse,
        ])
        let result = try await AgentToolLoop.run(
            policy: chatPolicy(),
            state: AgentTaskState(),
            hooks: surface.makeHooks()
        )

        #expect(
            result
                == AgentToolLoop.RunResult(
                    exit: .incompleteReasoningExhausted,
                    iterations: 1
                )
        )
        #expect(surface.steps.count == 1, "visible content makes transparent replay unsafe")
        #expect(surface.incompleteContinuationPreparations == 0)
        #expect(surface.emittedFinalTexts.isEmpty)
    }

    @Test func reasoningOnlyTurnGetsOneBoundedContinuation() async throws {
        let surface = ScriptedLoopSurface(steps: [.incompleteReasoning, .finalResponse])
        let result = try await AgentToolLoop.run(
            policy: chatPolicy(),
            state: AgentTaskState(),
            hooks: surface.makeHooks()
        )

        #expect(result == AgentToolLoop.RunResult(exit: .finalResponse, iterations: 1))
        #expect(surface.builtNotices == [[], []])
        #expect(surface.incompleteContinuationPreparations == 1)
        #expect(surface.emittedFinalTexts.isEmpty)
    }

    @Test func repeatedReasoningOnlyTurnEndsHonestlyWithoutLooping() async throws {
        let surface = ScriptedLoopSurface(steps: [
            .incompleteReasoning,
            .incompleteReasoning,
            .finalResponse,
        ])
        let result = try await AgentToolLoop.run(
            policy: chatPolicy(),
            state: AgentTaskState(),
            hooks: surface.makeHooks()
        )

        #expect(
            result
                == AgentToolLoop.RunResult(
                    exit: .incompleteReasoningExhausted,
                    iterations: 1
                )
        )
        #expect(surface.steps.count == 1, "the third generation must not start")
        #expect(surface.incompleteContinuationPreparations == 1)
        #expect(surface.emittedFinalTexts.isEmpty)
    }

    @Test func continuationBudgetIsRunWideAcrossInterleavedToolWork() async throws {
        let surface = ScriptedLoopSurface(steps: [
            .incompleteReasoning,
            .toolCalls([inv("file_read", #"{"path":"notes.md"}"#)]),
            .incompleteReasoning,
            .finalResponse,
        ])
        let result = try await AgentToolLoop.run(
            policy: chatPolicy(),
            state: AgentTaskState(),
            hooks: surface.makeHooks()
        )

        #expect(
            result
                == AgentToolLoop.RunResult(
                    exit: .incompleteReasoningExhausted,
                    iterations: 2
                )
        )
        #expect(surface.incompleteContinuationPreparations == 1)
        #expect(surface.executedCalls.map(\.name) == ["file_read"])
        #expect(surface.steps.count == 1, "a second reasoning-only step must end the run")
        #expect(surface.emittedFinalTexts.isEmpty)
    }

    @Test func cancellationWinsAfterIncompleteContinuationBoundary() async throws {
        let surface = ScriptedLoopSurface(steps: [.incompleteReasoning, .finalResponse])
        surface.cancelOnIncompleteContinuation = true

        let result = try await AgentToolLoop.run(
            policy: chatPolicy(),
            state: AgentTaskState(),
            hooks: surface.makeHooks()
        )

        #expect(result == AgentToolLoop.RunResult(exit: .cancelled, iterations: 0))
        #expect(surface.incompleteContinuationPreparations == 1)
        #expect(surface.steps.count == 1, "cancellation must prevent the continuation generation")
        #expect(surface.emittedFinalTexts.isEmpty)
    }

    @Test func cancellationDuringModelStepSkipsIncompleteContinuation() async throws {
        let surface = ScriptedLoopSurface(steps: [])
        var hooks = surface.makeHooks()
        hooks.modelStep = { _, _ in
            surface.cancelled = true
            return .incompleteReasoning
        }

        let result = try await AgentToolLoop.run(
            policy: chatPolicy(),
            state: AgentTaskState(),
            hooks: hooks
        )

        #expect(result == AgentToolLoop.RunResult(exit: .cancelled, iterations: 0))
        #expect(surface.incompleteContinuationPreparations == 0)
        #expect(surface.emittedFinalTexts.isEmpty)
    }

    @Test func visibleLengthResponseIsIncompleteButPreservedForFallback() {
        let step = AgentLoopModelStep.classifyTerminal(
            contentIsBlank: false,
            thinkingIsBlank: false,
            stopReason: "length",
            requiresVisibleFinalResponse: true
        )
        guard case .lengthExhausted = step else {
            Issue.record("authoritative stop=length must remain incomplete")
            return
        }

        let rendered = AgentLoopModelStep.contentWithLengthFallback(
            "Visible partial answer.\n\n\n",
            fallback: AgentToolLoop.lengthExhaustedFallback
        )
        #expect(rendered.hasPrefix("Visible partial answer.\n\n"))
        #expect(rendered.hasSuffix(AgentToolLoop.lengthExhaustedFallback))
        #expect(!rendered.contains("\n\n\n"))
    }

    @Test func whitespaceOnlyLengthResponseCollapsesToFallback() {
        let rendered = AgentLoopModelStep.contentWithLengthFallback(
            String(repeating: "\n", count: 1_776),
            fallback: AgentToolLoop.lengthExhaustedFallback
        )
        #expect(rendered == AgentToolLoop.lengthExhaustedFallback)
    }

    @Test func lengthExhaustionSurfacesIncompleteStateWithoutRetry() async throws {
        let surface = ScriptedLoopSurface(steps: [.lengthExhausted, .finalResponse])
        let result = try await AgentToolLoop.run(
            policy: chatPolicy(),
            state: AgentTaskState(),
            hooks: surface.makeHooks()
        )

        #expect(result == AgentToolLoop.RunResult(exit: .lengthExhausted, iterations: 1))
        #expect(surface.emittedFinalTexts == [AgentToolLoop.lengthExhaustedFallback])
        #expect(surface.steps.count == 1, "length exhaustion must not silently launch a second generation")
        #expect(surface.executedCalls.isEmpty)
    }

    @Test func lengthExhaustionResamplesOnceWhenHookAcceptsReasoningOnlyCutoff() async throws {
        let surface = ScriptedLoopSurface(steps: [.lengthExhausted, .finalResponse])
        var resampleAttempts = 0
        var hooks = surface.makeHooks()
        hooks.prepareLengthCutoffResample = {
            resampleAttempts += 1
            return true
        }
        let result = try await AgentToolLoop.run(
            policy: chatPolicy(),
            state: AgentTaskState(),
            hooks: hooks
        )
        #expect(result == AgentToolLoop.RunResult(exit: .finalResponse, iterations: 1))
        #expect(resampleAttempts == 1)
        #expect(surface.emittedFinalTexts.isEmpty)

        // Second cutoff in the same run exhausts the one-retry budget.
        let twice = ScriptedLoopSurface(steps: [.lengthExhausted, .lengthExhausted, .finalResponse])
        var twiceAttempts = 0
        var twiceHooks = twice.makeHooks()
        twiceHooks.prepareLengthCutoffResample = {
            twiceAttempts += 1
            return true
        }
        let twiceResult = try await AgentToolLoop.run(
            policy: chatPolicy(),
            state: AgentTaskState(),
            hooks: twiceHooks
        )
        #expect(twiceResult == AgentToolLoop.RunResult(exit: .lengthExhausted, iterations: 1))
        #expect(twiceAttempts == 1)
        #expect(twice.emittedFinalTexts == [AgentToolLoop.lengthExhaustedFallback])

        // Declining the hook (e.g. truncated visible text) stops immediately without replay.
        let declined = ScriptedLoopSurface(steps: [.lengthExhausted, .finalResponse])
        var declinedHooks = declined.makeHooks()
        declinedHooks.prepareLengthCutoffResample = { false }
        let declinedResult = try await AgentToolLoop.run(
            policy: chatPolicy(),
            state: AgentTaskState(),
            hooks: declinedHooks
        )
        #expect(declinedResult == AgentToolLoop.RunResult(exit: .lengthExhausted, iterations: 1))
        #expect(declined.emittedFinalTexts == [AgentToolLoop.lengthExhaustedFallback])
    }

    @Test func truncatedToolCallGetsOneUnchargedChunkingRetry() async throws {
        let surface = ScriptedLoopSurface(steps: [
            .truncatedToolCall(toolName: "file_write", argumentCharacters: 9_100),
            .toolCalls([inv("file_write", #"{"path":"index.html","content":"part"}"#)]),
            .finalResponse,
        ])
        let result = try await AgentToolLoop.run(
            policy: chatPolicy(maxIterations: 2),
            state: AgentTaskState(),
            hooks: surface.makeHooks()
        )

        #expect(result == AgentToolLoop.RunResult(exit: .finalResponse, iterations: 2))
        #expect(surface.executedCalls.map(\.name) == ["file_write"])
        #expect(surface.builtNotices[1].joined().contains("reached the model output limit"))
        #expect(surface.builtNotices[1].joined().contains("mode: \"append\""))
    }

    @Test func repeatedTruncatedToolCallStopsWithoutAnotherDecodeLoop() async throws {
        let surface = ScriptedLoopSurface(steps: [
            .truncatedToolCall(toolName: "file_write", argumentCharacters: 9_100),
            .truncatedToolCall(toolName: "file_write", argumentCharacters: 9_200),
            .finalResponse,
        ])
        let result = try await AgentToolLoop.run(
            policy: chatPolicy(),
            state: AgentTaskState(),
            hooks: surface.makeHooks()
        )

        #expect(
            result
                == AgentToolLoop.RunResult(exit: .truncatedToolCallExhausted, iterations: 1)
        )
        #expect(surface.emittedFinalTexts == [AgentToolLoop.truncatedToolCallFallback])
        #expect(surface.steps.count == 1)
    }

    @Test func toolCallsExecuteThenFinish() async throws {
        let surface = ScriptedLoopSurface(steps: [
            .toolCalls([inv("file_search", #"{"query":"x"}"#), inv("shell_run", #"{"cmd":"ls"}"#)]),
            .finalResponse,
        ])
        let state = AgentTaskState()
        let result = try await AgentToolLoop.run(
            policy: chatPolicy(),
            state: state,
            hooks: surface.makeHooks()
        )
        #expect(result.exit == .finalResponse)
        #expect(result.iterations == 2)
        #expect(surface.executedCalls.map(\.name) == ["file_search", "shell_run"])
        // Both tools were recorded into the state machine.
        #expect(state.lastResultEnvelope != nil)
        // One completed batch with both outcomes, in model order.
        #expect(surface.batchOutcomes.count == 1)
        #expect(surface.batchOutcomes[0].map { $0.invocation.toolName } == ["file_search", "shell_run"])
        #expect(surface.batchOutcomes[0].allSatisfy { !$0.wasDeduped && !$0.wasError })
    }

    @Test func stalePreEditRewriteIsRejectedBeforeToolExecution() async throws {
        let before = "const cells = board;"
        let after = "const cells = board.children;"
        let state = AgentTaskState()
        state.record(
            name: "file_edit",
            argsJSON: #"{"path":"index.html"}"#,
            result: ToolEnvelope.success(
                tool: "file_edit",
                result: [
                    "before_content_sha256": WorkspaceWriteSafety.contentSHA256(before),
                    "content_sha256": WorkspaceWriteSafety.contentSHA256(after),
                ]
            )
        )
        let surface = ScriptedLoopSurface(steps: [
            .toolCalls([
                inv("file_write", #"{"path":"index.html","content":"const cells = board;"}"#)
            ]),
            .finalResponse,
        ])

        let result = try await AgentToolLoop.run(
            policy: chatPolicy(),
            state: state,
            hooks: surface.makeHooks()
        )

        #expect(result == AgentToolLoop.RunResult(exit: .toolRejected, iterations: 1))
        #expect(surface.executedCalls.isEmpty)
        let guarded = try #require(surface.batchOutcomes.first?.first)
        #expect(guarded.wasError)
        #expect(guarded.result.contains("stale_pre_edit_rewrite"))
    }

    @Test func permissionLeaseIsSharedWithinRunAndClearedAtTerminal() async throws {
        let surface = ScriptedLoopSurface(steps: [
            .toolCalls([inv("shell_run", #"{"command":"true"}"#)]),
            .toolCalls([inv("shell_run", #"{"command":"true"}"#)]),
            .finalResponse,
        ])
        var observedApproval: [Bool] = []
        var hooks = surface.makeHooks()
        hooks.executeBatch = { calls in
            let scope = ChatExecutionContext.toolPermissionRunScope
            observedApproval.append(scope?.allows("shell_run") == true)
            scope?.allow("shell_run")
            return calls.map {
                AgentLoopToolExecution(
                    result: ToolEnvelope.success(tool: $0.invocation.toolName, text: "ok")
                )
            }
        }

        let result = try await AgentToolLoop.run(
            policy: chatPolicy(),
            state: AgentTaskState(),
            hooks: hooks
        )

        #expect(result.exit == .finalResponse)
        #expect(observedApproval == [false, true])
        #expect(ChatExecutionContext.toolPermissionRunScope == nil)
    }

    @Test func fifthRephrasedWebSearchReturnsTransitionWithoutExecutingProvider() async throws {
        let surface = ScriptedLoopSurface(steps: [
            .toolCalls([inv("web_search", #"{"query":"source 1"}"#)]),
            .toolCalls([inv("web_search", #"{"query":"source 2"}"#)]),
            .toolCalls([inv("web_search", #"{"query":"source 3"}"#)]),
            .toolCalls([inv("web_search", #"{"query":"source 4"}"#)]),
            .toolCalls([inv("web_search", #"{"query":"source 5"}"#)]),
            .finalResponse,
        ])
        surface.toolResults["web_search"] = AgentLoopToolExecution(
            result: ToolEnvelope.success(tool: "web_search", text: "ranked snippets")
        )

        let result = try await AgentToolLoop.run(
            policy: chatPolicy(maxIterations: 6),
            state: AgentTaskState(),
            hooks: surface.makeHooks()
        )

        #expect(result.exit == .finalResponse)
        #expect(surface.executedCalls.count == 4)
        let guarded = try #require(surface.batchOutcomes.last?.first)
        #expect(guarded.result.contains("transition_required"))
        #expect(!guarded.wasDeduped)
        #expect(!guarded.wasError)
    }

    @Test func capabilitiesLoadKeepsToolSchemaFrozenAndCallableSameTurn() async throws {
        // KV-prefix stability: the surface advertises the SAME <tools> set on
        // every iteration, even after `capabilities_load`. The loaded tool is
        // callable by name the same turn (registry dispatch is name-based) and
        // its schema rides in the tool result — the rendered prefix never
        // changes mid-run, so the paged-KV cache survives.
        let frozenTools = [loopTestTool("capabilities_load")]
        var schemaNamesSeen: [[String]] = []

        let surface = ScriptedLoopSurface(steps: [
            .toolCalls([inv("capabilities_load", #"{"ids":["tool/miyo_search"]}"#)]),
            .toolCalls([inv("miyo_search", #"{"query":"water"}"#)]),
            .finalResponse,
        ])
        var hooks = surface.makeHooks()
        hooks.buildMessages = { notices in
            surface.builtNotices.append(notices)
            schemaNamesSeen.append(frozenTools.map { $0.function.name })
            return AgentLoopIterationInput(messages: [ChatMessage(role: "user", content: "task")])
        }
        hooks.executeTool = { inv, callId in
            surface.executedCalls.append((inv.toolName, inv.jsonArguments, callId))
            return AgentLoopToolExecution(result: ToolEnvelope.success(tool: inv.toolName, text: "ran"))
        }

        let result = try await AgentToolLoop.run(
            policy: chatPolicy(maxIterations: 4),
            state: AgentTaskState(),
            hooks: hooks
        )

        #expect(result.exit == .finalResponse)
        // Loaded, then called the SAME turn without the prefix changing.
        #expect(surface.executedCalls.map(\.name) == ["capabilities_load", "miyo_search"])
        #expect(schemaNamesSeen.count >= 2)
        #expect(schemaNamesSeen.allSatisfy { $0 == ["capabilities_load"] })
    }

    @Test func preservesModelSuppliedCallIds() async throws {
        let surface = ScriptedLoopSurface(steps: [
            .toolCalls([inv("a_tool", "{}", callId: "call_preserved123")]),
            .finalResponse,
        ])
        _ = try await AgentToolLoop.run(
            policy: chatPolicy(),
            state: AgentTaskState(),
            hooks: surface.makeHooks()
        )
        #expect(surface.executedCalls.first?.callId == "call_preserved123")
        // Generated ids follow the OpenAI shape.
        let minted = AgentToolLoop.callId(for: inv("b_tool"))
        #expect(minted.hasPrefix("call_"))
        #expect(minted.count == "call_".count + 24)
    }

    /// Some providers and small local models stamp every call in a message
    /// with the same id. The id keys the live feed, Stop registration, the
    /// chat row, and spawn wave membership, so siblings must never share one.
    @Test func duplicateModelSuppliedCallIdsAreUniquifiedPerBatch() async throws {
        let surface = ScriptedLoopSurface(steps: [
            .toolCalls([
                inv("a_tool", "{\"n\":1}", callId: "call_dup"),
                inv("b_tool", "{\"n\":2}", callId: "call_dup"),
                inv("c_tool", "{\"n\":3}", callId: "  "),
                inv("d_tool", "{\"n\":4}", callId: "call_unique"),
            ]),
            .finalResponse,
        ])
        _ = try await AgentToolLoop.run(
            policy: chatPolicy(),
            state: AgentTaskState(),
            hooks: surface.makeHooks()
        )
        let ids = surface.executedCalls.map(\.callId)
        #expect(ids.count == 4)
        #expect(Set(ids).count == 4, "every call in the batch executes under its own id")
        #expect(ids[0] == "call_dup", "the first occurrence keeps the model's id")
        #expect(ids[1] != "call_dup")
        #expect(ids[1].hasPrefix("call_"))
        #expect(ids[2].hasPrefix("call_"), "blank ids are minted")
        #expect(ids[3] == "call_unique")
        // The recorded assistant tool_calls use the same ids as execution.
        #expect(surface.willProcessCallIds == ids)

        // The pure helper leaves an already-unique batch untouched.
        let unique = [inv("x", "{}", callId: "call_1"), inv("y", "{}", callId: "call_2")]
        #expect(AgentToolLoop.uniquelyIdentifiedInvocations(unique).map(\.toolCallId) == ["call_1", "call_2"])
    }

    @Test func iterationCapReachedWhenToolsNeverStop() async throws {
        let max = 5
        let surface = ScriptedLoopSurface(
            steps: (0 ..< max).map { i in .toolCalls([inv("tool_\(i)")]) }
        )
        let result = try await AgentToolLoop.run(
            policy: chatPolicy(maxIterations: max),
            state: AgentTaskState(),
            hooks: surface.makeHooks()
        )
        #expect(result == AgentToolLoop.RunResult(exit: .iterationCapReached, iterations: max))
        #expect(surface.executedCalls.count == max)
    }

    @Test func budgetWarningStagedAtThreshold() async throws {
        // maxIterations 5, threshold 3: after iteration 2 remaining == 3,
        // so iterations 3, 4, 5 must each see the warning notice.
        let max = 5
        let surface = ScriptedLoopSurface(
            steps: (0 ..< max).map { i in .toolCalls([inv("tool_\(i)")]) }
        )
        _ = try await AgentToolLoop.run(
            policy: chatPolicy(maxIterations: max),
            state: AgentTaskState(),
            hooks: surface.makeHooks()
        )
        #expect(surface.builtNotices.count == max)
        #expect(surface.builtNotices[0].isEmpty)
        #expect(surface.builtNotices[1].isEmpty)
        for i in 2 ..< max {
            let remaining = max - i
            #expect(
                surface.builtNotices[i] == [
                    AgentToolLoop.budgetWarningNotice(remaining: remaining, maxIterations: max)
                ]
            )
        }
    }

    @Test func dedupeReplaysHeldResultWithoutReexecuting() async throws {
        // A successful file_read becomes a fresh read; the identical
        // re-issue on the next iteration must replay the held envelope.
        let args = #"{"path":"notes.txt"}"#
        let envelope = ToolEnvelope.success(
            tool: "file_read",
            result: ["kind": "file", "path": "notes.txt", "content": "hello"]
        )
        let surface = ScriptedLoopSurface(steps: [
            .toolCalls([inv("file_read", args)]),
            .toolCalls([inv("file_read", args)]),
            .finalResponse,
        ])
        surface.toolResults["file_read"] = AgentLoopToolExecution(result: envelope)

        let result = try await AgentToolLoop.run(
            policy: chatPolicy(),
            state: AgentTaskState(),
            hooks: surface.makeHooks()
        )
        #expect(result.exit == .finalResponse)
        #expect(surface.executedCalls.count == 1)
        #expect(surface.dedupedCalls.count == 1)
        #expect(surface.dedupedCalls.first?.held == envelope)
        // willProcessCall fires for BOTH (the surface materialises its
        // tool-call row before the dedupe check).
        #expect(surface.willProcessCallIds.count == 2)
        // The dedupe notice reaches the next model step (chat policy).
        #expect(surface.builtNotices[2] == [AgentToolLoop.dedupeNotice])
        // The deduped outcome is flagged in its batch.
        #expect(surface.batchOutcomes[1].first?.wasDeduped == true)
    }

    /// Issue #2098: a `file_read` whose rendered output was cut by the
    /// character cap carries `next_start_line`/`next_end_line`; the loop
    /// must stage a continuation notice for the NEXT model step naming the
    /// exact path and resume range, so the model reads the rest instead of
    /// reviewing the visible prefix as the whole file.
    @Test func partialFileReadStagesContinuationNoticeForNextStep() async throws {
        let surface = ScriptedLoopSurface(steps: [
            .toolCalls([inv("file_read", #"{"path":"BeatStrip.ino"}"#)]),
            .finalResponse,
        ])
        surface.toolResults["file_read"] = AgentLoopToolExecution(
            result: ToolEnvelope.success(
                tool: "file_read",
                result: [
                    "kind": "file",
                    "text": "Lines 1-426 of 499:\n...",
                    "path": "BeatStrip.ino",
                    "truncated": true,
                    "next_start_line": 427,
                    "next_end_line": 499,
                ]
            )
        )

        let result = try await AgentToolLoop.run(
            policy: chatPolicy(),
            state: AgentTaskState(),
            hooks: surface.makeHooks()
        )
        #expect(result.exit == .finalResponse)
        #expect(surface.builtNotices.count == 2)
        let notice = try #require(surface.builtNotices[1].first)
        #expect(notice.hasPrefix("[System Notice] "))
        #expect(notice.contains("BeatStrip.ino"))
        #expect(notice.contains(#""start_line": 427"#))
        #expect(notice.contains(#""end_line": 499"#))
    }

    /// A COMPLETE file read must not stage any continuation notice — the
    /// steer is reserved for reads observed truncated by the output cap.
    @Test func completeFileReadStagesNoContinuationNotice() async throws {
        let surface = ScriptedLoopSurface(steps: [
            .toolCalls([inv("file_read", #"{"path":"small.txt"}"#)]),
            .finalResponse,
        ])
        surface.toolResults["file_read"] = AgentLoopToolExecution(
            result: ToolEnvelope.success(
                tool: "file_read",
                result: [
                    "kind": "file",
                    "text": "     1|hello\n",
                    "path": "small.txt",
                    "truncated": false,
                ]
            )
        )

        let result = try await AgentToolLoop.run(
            policy: chatPolicy(),
            state: AgentTaskState(),
            hooks: surface.makeHooks()
        )
        #expect(result.exit == .finalResponse)
        #expect(surface.builtNotices == [[], []])
    }

    @Test func dedupeNoticeSuppressedForHeadlessPolicy() async throws {
        let args = #"{"path":"notes.txt"}"#
        let envelope = ToolEnvelope.success(
            tool: "file_read",
            result: ["kind": "file", "path": "notes.txt", "content": "hello"]
        )
        let surface = ScriptedLoopSurface(steps: [
            .toolCalls([inv("file_read", args)]),
            .toolCalls([inv("file_read", args)]),
            .finalResponse,
        ])
        surface.toolResults["file_read"] = AgentLoopToolExecution(result: envelope)

        _ = try await AgentToolLoop.run(
            policy: headlessPolicy(),
            state: AgentTaskState(),
            hooks: surface.makeHooks()
        )
        #expect(surface.dedupedCalls.count == 1)
        #expect(surface.builtNotices[2].isEmpty)
    }

    @Test func rejectionStopsRunUnderChatPolicy() async throws {
        let surface = ScriptedLoopSurface(steps: [
            .toolCalls([inv("bad_tool"), inv("never_runs")])
        ])
        surface.toolResults["bad_tool"] = AgentLoopToolExecution(
            result: ToolEnvelope.failure(kind: .userDenied, message: "no", tool: "bad_tool"),
            isError: true
        )
        let state = AgentTaskState()
        let result = try await AgentToolLoop.run(
            policy: chatPolicy(),
            state: state,
            hooks: surface.makeHooks()
        )
        #expect(result == AgentToolLoop.RunResult(exit: .toolRejected, iterations: 1))
        // The rest of the batch is skipped, and the rejection WAS recorded
        // into the state machine (mirrors the historical chat path).
        #expect(surface.executedCalls.map(\.name) == ["bad_tool"])
        #expect(state.lastResultClass == .error)
        #expect(surface.emittedToolRejectionTexts == ["no"])
        // Per-batch history consumers need the processed rejection even
        // when the remainder of the model's batch does not execute.
        #expect(surface.batchOutcomes.count == 1)
        #expect(surface.batchOutcomes.first?.map(\.invocation.toolName) == ["bad_tool"])
    }

    @Test func rejectionContinuesUnderHeadlessPolicy() async throws {
        let surface = ScriptedLoopSurface(steps: [
            .toolCalls([inv("bad_tool"), inv("good_tool")]),
            .finalResponse,
        ])
        surface.toolResults["bad_tool"] = AgentLoopToolExecution(
            result: ToolEnvelope.failure(kind: .executionError, message: "boom", tool: "bad_tool"),
            isError: true
        )
        let result = try await AgentToolLoop.run(
            policy: headlessPolicy(),
            state: AgentTaskState(),
            hooks: surface.makeHooks()
        )
        #expect(result.exit == .finalResponse)
        #expect(surface.executedCalls.map(\.name) == ["bad_tool", "good_tool"])
        #expect(surface.batchOutcomes.count == 1)
        #expect(surface.batchOutcomes[0].map(\.wasError) == [true, false])
    }

    @Test func retryableExecutionFailureContinuesUnderChatPolicy() async throws {
        let surface = ScriptedLoopSurface(steps: [
            .toolCalls([inv("shell_run")]),
            .finalResponse,
        ])
        surface.toolResults["shell_run"] = AgentLoopToolExecution(
            result: ToolEnvelope.failure(
                kind: .executionError,
                message: "command failed; correct and retry",
                tool: "shell_run",
                retryable: true
            )
        )
        let result = try await AgentToolLoop.run(
            policy: chatPolicy(),
            state: AgentTaskState(),
            hooks: surface.makeHooks()
        )
        #expect(result.exit == .finalResponse)
        #expect(surface.builtNotices.count == 2)
    }

    /// Ornith 9B research run (2026-09-06, reasoning on): the second identical
    /// `search_and_extract` of a 404 page was replayed from the hold and the
    /// deduped error ended the WHOLE turn ("The requested action was not
    /// completed.") before the staged escalation notice could reach the
    /// model. A replayed retrieval failure has no side effect to protect, so
    /// the notice lands once; the same call replayed AGAIN ends the run.
    @Test func repeatedAsIsExtractionFailureContinuesOnceWithTheEscalationNotice() async throws {
        let args = #"{"url":"https://example.org/blocked"}"#
        let surface = ScriptedLoopSurface(steps: [
            .toolCalls([inv("search_and_extract", args)]),
            .toolCalls([inv("search_and_extract", args)]),
            .toolCalls([inv("search_and_extract", args)]),
            .finalResponse,
        ])
        surface.toolResults["search_and_extract"] = AgentLoopToolExecution(
            result: ToolEnvelope.failure(
                kind: .executionError,
                message: "No page content was retrieved from any attempted source.",
                tool: "search_and_extract",
                retryable: false
            ),
            isError: true
        )
        let result = try await AgentToolLoop.run(
            policy: chatPolicy(),
            state: AgentTaskState(),
            hooks: surface.makeHooks()
        )
        // Executed once; the second call is a replay that does NOT end the
        // run, so a third model step happens and carries the escalation.
        #expect(surface.executedCalls.count == 1)
        #expect(surface.dedupedCalls.count == 2)
        #expect(surface.builtNotices.count == 3)
        #expect(surface.builtNotices[2].contains { $0.contains("has now failed 2 times") })
        // The third identical call (second replay) ends the run as before.
        #expect(result.exit == .toolRejected)

        // Batch executor surface (what chat installs): same contract.
        let batched = ScriptedLoopSurface(steps: [
            .toolCalls([inv("search_and_extract", args)]),
            .toolCalls([inv("search_and_extract", args)]),
            .toolCalls([inv("search_and_extract", args)]),
            .finalResponse,
        ])
        var batchedHooks = batched.makeHooks()
        batchedHooks.executeBatch = { calls in
            calls.map { _ in
                AgentLoopToolExecution(
                    result: ToolEnvelope.failure(
                        kind: .executionError,
                        message: "No page content was retrieved from any attempted source.",
                        tool: "search_and_extract",
                        retryable: false
                    ),
                    isError: true
                )
            }
        }
        let batchedResult = try await AgentToolLoop.run(
            policy: chatPolicy(),
            state: AgentTaskState(),
            hooks: batchedHooks
        )
        #expect(batched.builtNotices.count == 3)
        #expect(batched.builtNotices[2].contains { $0.contains("has now failed 2 times") })
        #expect(batchedResult.exit == .toolRejected)
    }

    @Test func identicalRepeatedFailureIsTerminal() {
        let result = ToolEnvelope.failure(
            kind: .invalidArgs,
            message: "missing path",
            tool: "file_read",
            retryable: true
        )
        let outcome = AgentLoopToolOutcome(
            invocation: inv("file_read"),
            callId: "repeat",
            result: result,
            wasDeduped: true,
            wasError: true
        )
        #expect(AgentToolLoop.shouldStopAfterToolOutcome(outcome))
    }

    /// Qwen 3.8 27B as Planner batched `reminders_fetch` + `calendar_events`;
    /// the first failed its gate (a correctable failure), the second was
    /// skipped, and the skip's `rejected` kind ended the run, so the parent
    /// was told "an earlier tool call in this batch was rejected" instead
    /// of the cause. The earlier failure decides; the model gets its step.
    @Test func batchSkipAfterCorrectableFailureDoesNotEndTheRun() async throws {
        let surface = ScriptedLoopSurface(steps: [
            .toolCalls([inv("reminders_fetch"), inv("calendar_events")]),
            .finalResponse,
        ])
        var hooks = surface.makeHooks()
        hooks.executeBatch = { calls in
            [
                AgentLoopToolExecution(
                    result: ToolEnvelope.failure(
                        kind: .executionError, message: "Reminders access is off.", tool: calls[0].invocation.toolName),
                    isError: true),
                AgentLoopToolExecution(
                    result: ToolEnvelope.skippedAfterBatchRejection(tool: calls[1].invocation.toolName),
                    isError: false),
            ]
        }
        let result = try await AgentToolLoop.run(policy: chatPolicy(), state: AgentTaskState(), hooks: hooks)
        #expect(result.exit == .finalResponse)
        #expect(
            !AgentToolLoop.shouldStopAfterToolOutcome(
                AgentLoopToolOutcome(
                    invocation: inv("calendar_events"), callId: "skip",
                    result: ToolEnvelope.skippedAfterBatchRejection(tool: "calendar_events"),
                    wasDeduped: false, wasError: false)))
    }

    /// A denial still ends the run; the skips after it don't change that.
    @Test func batchDenialStillEndsTheRunWithTheDenialAsCause() async throws {
        let surface = ScriptedLoopSurface(steps: [
            .toolCalls([inv("reminders_fetch"), inv("calendar_events")]),
            .finalResponse,
        ])
        var hooks = surface.makeHooks()
        var recorded: [String] = []
        hooks.recordTerminalToolRejection = { recorded.append($0) }
        hooks.executeBatch = { calls in
            [
                AgentLoopToolExecution(
                    result: ToolEnvelope.failure(
                        kind: .userDenied, message: "Denied by the user.", tool: calls[0].invocation.toolName),
                    isError: true),
                AgentLoopToolExecution(
                    result: ToolEnvelope.skippedAfterBatchRejection(tool: calls[1].invocation.toolName),
                    isError: false),
            ]
        }
        let result = try await AgentToolLoop.run(policy: chatPolicy(), state: AgentTaskState(), hooks: hooks)
        #expect(result.exit == .toolRejected)
        #expect(recorded.count == 1 && ToolEnvelope.failureMessage(recorded[0]) == "Denied by the user.")
    }

    /// A delegated child gets a policy refusal back as a tool result and
    /// keeps going; a person's denial still ends it.
    @Test func delegatedChildContinuesAfterAPolicyRejectionButNotADenial() async throws {
        func outcome(_ kind: ToolEnvelope.Kind) -> AgentLoopToolOutcome {
            AgentLoopToolOutcome(
                invocation: inv("file_write"), callId: kind.rawValue,
                result: ToolEnvelope.failure(kind: kind, message: "No.", tool: "file_write"),
                wasDeduped: false, wasError: true)
        }
        #expect(AgentToolLoop.shouldStopAfterToolOutcome(outcome(.rejected)))
        #expect(!AgentToolLoop.shouldStopAfterToolOutcome(outcome(.rejected), continuesAfterPolicyRejection: true))
        #expect(AgentToolLoop.shouldStopAfterToolOutcome(outcome(.userDenied), continuesAfterPolicyRejection: true))

        let refusal = AgentLoopToolExecution(
            result: ToolEnvelope.failure(
                kind: .rejected, message: "Writing outside the working folder is not allowed.", tool: "file_write"),
            isError: true)
        func surface() -> ScriptedLoopSurface {
            let surface = ScriptedLoopSurface(steps: [.toolCalls([inv("file_write")]), .finalResponse])
            surface.toolResults["file_write"] = refusal
            return surface
        }
        var hooks = surface().makeHooks()
        var recorded: [String] = []
        hooks.recordTerminalToolRejection = { recorded.append($0) }
        var delegated = chatPolicy()
        delegated.continuesAfterPolicyRejection = true
        let continued = try await AgentToolLoop.run(policy: delegated, state: AgentTaskState(), hooks: hooks)
        #expect(continued.exit == .finalResponse)
        #expect(recorded.isEmpty)

        let stopped = try await AgentToolLoop.run(
            policy: chatPolicy(), state: AgentTaskState(), hooks: surface().makeHooks())
        #expect(stopped.exit == .toolRejected, "an attended chat still stops")
    }

    /// Reading a failed workflow test run succeeds; the run's own `error`
    /// and `retryable` fields must not end the Architect's turn.
    @Test func successDescribingAFailedRunDoesNotEndTheTurn() {
        let result = ToolEnvelope.success(
            tool: "workflow_runs",
            result: [
                "error": ["node_id": "parse_repo", "reason": "Enter a valid GitHub repository URL."],
                "failure": ["kind": "code", "retryable": false, "fix_in": "workflow"],
                "status": "failed",
            ])
        let outcome = AgentLoopToolOutcome(
            invocation: inv("workflow_runs"),
            callId: "read-failed-run",
            result: result,
            wasDeduped: false,
            wasError: ToolEnvelope.isError(result)
        )
        #expect(!outcome.wasError)
        #expect(!AgentToolLoop.shouldStopAfterToolOutcome(outcome))
    }

    @Test func terminalComputerUseEnvelopeStopsChatWithoutParentFollowUp() async throws {
        let surface = ScriptedLoopSurface(steps: [
            .toolCalls([inv("computer_use")]),
            .toolCalls([inv("computer_use")]),
        ])
        surface.toolResults["computer_use"] = AgentLoopToolExecution(
            result: ToolEnvelope.failure(
                kind: .executionError,
                message: "The model could not produce a valid action.",
                tool: "computer_use",
                retryable: false
            ),
            isError: false
        )

        let result = try await AgentToolLoop.run(
            policy: chatPolicy(),
            state: AgentTaskState(),
            hooks: surface.makeHooks()
        )

        #expect(result == AgentToolLoop.RunResult(exit: .toolRejected, iterations: 1))
        #expect(surface.executedCalls.map(\.name) == ["computer_use"])
    }

    @Test func terminalComputerUseEnvelopeStopsChatBeforeHallucinatedAnswer() async throws {
        let surface = ScriptedLoopSurface(steps: [
            .toolCalls([inv("computer_use")]),
            .finalResponse,
        ])
        surface.toolResults["computer_use"] = AgentLoopToolExecution(
            result: ToolEnvelope.failure(
                kind: .executionError,
                message: "The query failed.",
                tool: "computer_use",
                retryable: false
            ),
            isError: false
        )

        let result = try await AgentToolLoop.run(
            policy: chatPolicy(),
            state: AgentTaskState(),
            hooks: surface.makeHooks()
        )

        #expect(result == AgentToolLoop.RunResult(exit: .toolRejected, iterations: 1))
        #expect(surface.builtNotices.count == 1, "No second model iteration may fabricate a value")
    }

    @Test func unavailableComputerUseFailureReturnsToParentForDirectAnswer() async throws {
        let surface = ScriptedLoopSurface(steps: [
            .toolCalls([inv("computer_use")]),
            .finalResponse,
        ])
        surface.toolResults["computer_use"] = AgentLoopToolExecution(
            result: ToolEnvelope.failure(
                kind: .unavailable,
                message:
                    "No Computer Use model is available.",
                tool: "computer_use",
                retryable: false
            ),
            isError: false
        )

        let result = try await AgentToolLoop.run(
            policy: chatPolicy(),
            state: AgentTaskState(),
            hooks: surface.makeHooks()
        )

        // `unavailable` is emitted before any desktop action runs, so the
        // parent must get the failure back and answer the user directly
        // instead of the run dying with no reply.
        #expect(result.exit == .finalResponse)
        #expect(surface.executedCalls.map(\.name) == ["computer_use"])
    }

    @Test func batchExecutorMarksReturnedTerminalDesktopFailureAsRejection() async throws {
        let surface = ScriptedLoopSurface(steps: [
            .toolCalls([inv("computer_use")]),
            .finalResponse,
        ])
        var hooks = surface.makeHooks()
        hooks.executeBatch = { calls in
            calls.map { call in
                AgentLoopToolExecution(
                    result: ToolEnvelope.failure(
                        kind: .executionError,
                        message: "The query failed.",
                        tool: call.invocation.toolName,
                        retryable: false
                    ),
                    // Mirrors ToolRegistry-returned envelopes in ChatView:
                    // the tool body returned JSON instead of throwing.
                    isError: false
                )
            }
        }

        let result = try await AgentToolLoop.run(
            policy: chatPolicy(),
            state: AgentTaskState(),
            hooks: hooks
        )

        #expect(result == AgentToolLoop.RunResult(exit: .toolRejected, iterations: 1))
        #expect(surface.batchOutcomes.count == 1)
        #expect(surface.batchOutcomes[0].map(\.wasError) == [true])
        #expect(surface.builtNotices.count == 1, "The real Chat batch path must not run the parent again")
    }

    @Test func correctableDesktopSubagentFailuresStillReachParentForPivot() async throws {
        for kind in [ToolEnvelope.Kind.invalidArgs, .notFound] {
            let surface = ScriptedLoopSurface(steps: [
                .toolCalls([inv("computer_use")]),
                .finalResponse,
            ])
            surface.toolResults["computer_use"] = AgentLoopToolExecution(
                result: ToolEnvelope.failure(
                    kind: kind,
                    message: "correct this call",
                    tool: "computer_use",
                    retryable: false
                ),
                isError: false
            )

            let result = try await AgentToolLoop.run(
                policy: chatPolicy(),
                state: AgentTaskState(),
                hooks: surface.makeHooks()
            )

            #expect(result.exit == .finalResponse, "kind=\(kind.rawValue)")
            #expect(surface.builtNotices.count == 2, "kind=\(kind.rawValue)")
        }
    }

    @Test func malformedComputerUseRepeatAfterSuccessFinishesFromRealSummary() async throws {
        let malformed = #"{"_error":"invalid_tool_arguments","_tool":"computer_use","_field":"goal","_message":"missing required argument: goal","_expected":"required parameter"}"#
        let surface = ScriptedLoopSurface(steps: [
            .toolCalls([inv("computer_use", #"{"goal":"Open TextEdit"}"#)]),
            .toolCalls([inv("computer_use", malformed)]),
            .toolCalls([inv("never_runs")]),
        ])
        surface.toolResults["computer_use"] = AgentLoopToolExecution(
            result: ToolEnvelope.success(
                tool: "computer_use",
                result: [
                    "kind": "computer_use",
                    "status": "succeeded",
                    "steps": 1,
                    "summary": "Opened TextEdit.",
                ]
            )
        )

        let result = try await AgentToolLoop.run(
            policy: chatPolicy(),
            state: AgentTaskState(),
            hooks: surface.makeHooks()
        )

        #expect(result == AgentToolLoop.RunResult(exit: .finalResponse, iterations: 2))
        #expect(surface.executedCalls.map(\.name) == ["computer_use"])
        #expect(surface.willProcessCallIds.count == 1)
        #expect(surface.emittedFinalTexts == ["Opened TextEdit."])
        #expect(surface.steps.count == 1)
    }

    @Test func malformedDesktopCallWithoutMatchingSuccessStillExecutes() async throws {
        let malformed = #"{"_error":"invalid_tool_arguments","_tool":"computer_use","_field":"goal","_message":"missing required argument: goal"}"#
        let surface = ScriptedLoopSurface(steps: [
            .toolCalls([inv("file_read", #"{"path":"notes.txt"}"#)]),
            .toolCalls([inv("computer_use", malformed)]),
        ])
        surface.toolResults["computer_use"] = AgentLoopToolExecution(
            result: ToolEnvelope.failure(
                kind: .invalidArgs,
                message: "missing required argument: goal",
                tool: "computer_use"
            )
        )

        _ = try await AgentToolLoop.run(
            policy: chatPolicy(),
            state: AgentTaskState(),
            hooks: surface.makeHooks()
        )

        #expect(surface.executedCalls.map(\.name) == ["file_read", "computer_use"])
        #expect(surface.emittedFinalTexts.isEmpty)
    }

    @Test func malformedDesktopRepeatRecoveryRejectsNearMisses() {
        let state = AgentTaskState()
        state.record(
            name: "computer_use",
            argsJSON: #"{"goal":"Open TextEdit"}"#,
            result: ToolEnvelope.success(
                tool: "computer_use",
                result: ["summary": "Opened TextEdit."]
            )
        )

        let wrongField = inv(
            "computer_use",
            #"{"_error":"invalid_tool_arguments","_tool":"computer_use","_field":"content"}"#
        )
        let wrongToolEnvelope = inv(
            "computer_use",
            #"{"_error":"invalid_tool_arguments","_tool":"browser_use","_field":"goal"}"#
        )
        let unrelatedTool = inv(
            "file_read",
            #"{"_error":"invalid_tool_arguments","_tool":"file_read","_field":"path"}"#
        )

        #expect(
            AgentToolLoop.completedDesktopSummaryBeforeMalformedRepeat(
                invocation: wrongField,
                state: state
            ) == nil
        )
        #expect(
            AgentToolLoop.completedDesktopSummaryBeforeMalformedRepeat(
                invocation: wrongToolEnvelope,
                state: state
            ) == nil
        )
        #expect(
            AgentToolLoop.completedDesktopSummaryBeforeMalformedRepeat(
                invocation: unrelatedTool,
                state: state
            ) == nil
        )

        let emptySummaryState = AgentTaskState()
        emptySummaryState.record(
            name: "computer_use",
            argsJSON: #"{"goal":"Open TextEdit"}"#,
            result: ToolEnvelope.success(tool: "computer_use", result: ["summary": "  "])
        )
        let exactMalformed = inv(
            "computer_use",
            #"{"_error":"invalid_tool_arguments","_tool":"computer_use","_field":"goal"}"#
        )
        #expect(
            AgentToolLoop.completedDesktopSummaryBeforeMalformedRepeat(
                invocation: exactMalformed,
                state: emptySummaryState
            ) == nil
        )
    }

    @Test func malformedComputerUseRepeatStillExecutesOnHeadlessSurface() async throws {
        let malformed = #"{"_error":"invalid_tool_arguments","_tool":"computer_use","_field":"goal"}"#
        let surface = ScriptedLoopSurface(steps: [
            .toolCalls([inv("computer_use", #"{"goal":"Open TextEdit"}"#)]),
            .toolCalls([inv("computer_use", malformed)]),
            .finalResponse,
        ])
        surface.toolResults["computer_use"] = AgentLoopToolExecution(
            result: ToolEnvelope.success(
                tool: "computer_use",
                result: ["summary": "Opened TextEdit."]
            )
        )

        let result = try await AgentToolLoop.run(
            policy: headlessPolicy(),
            state: AgentTaskState(),
            hooks: surface.makeHooks(includeFallbackText: false)
        )

        #expect(result == AgentToolLoop.RunResult(exit: .finalResponse, iterations: 3))
        #expect(surface.executedCalls.map(\.name) == ["computer_use", "computer_use"])
        #expect(surface.emittedFinalTexts.isEmpty)
    }

    @Test func removedDesktopToolNamesAreNotTerminalDesktopFailures() {
        for name in ["applescript", "mac_query"] {
            let envelope = ToolEnvelope.failure(
                kind: .executionError, message: "failed", tool: name, retryable: false)
            #expect(!AgentToolLoop.isTerminalDesktopSubagentFailure(toolName: name, result: envelope), "\(name)")
        }
    }

    @Test func unrelatedNonretryableExecutionFailureKeepsExistingPivotBehavior() async throws {
        let surface = ScriptedLoopSurface(steps: [
            .toolCalls([inv("file_read")]),
            .finalResponse,
        ])
        surface.toolResults["file_read"] = AgentLoopToolExecution(
            result: ToolEnvelope.failure(
                kind: .executionError,
                message: "read failed",
                tool: "file_read",
                retryable: false
            ),
            isError: false
        )

        let result = try await AgentToolLoop.run(
            policy: chatPolicy(),
            state: AgentTaskState(),
            hooks: surface.makeHooks()
        )

        #expect(result.exit == .finalResponse)
        #expect(surface.builtNotices.count == 2)
    }

    @Test func surfaceInterceptEndsRunWithoutRecording() async throws {
        let surface = ScriptedLoopSurface(steps: [
            .toolCalls([inv("complete", #"{"summary":"done the work"}"#), inv("never_runs")])
        ])
        surface.toolResults["complete"] = AgentLoopToolExecution(
            result: ToolEnvelope.success(tool: "complete", text: "done the work"),
            endRun: true
        )
        let state = AgentTaskState()
        let result = try await AgentToolLoop.run(
            policy: chatPolicy(),
            state: state,
            hooks: surface.makeHooks()
        )
        #expect(result == AgentToolLoop.RunResult(exit: .endedBySurface, iterations: 1))
        #expect(surface.executedCalls.map(\.name) == ["complete"])
        // Intercepts end the run BEFORE the call is recorded.
        #expect(state.lastResultEnvelope == nil)
    }

    @Test func serialInterceptCommitsEarlierOutcomesWithoutExecutingLaterCalls() async throws {
        let surface = ScriptedLoopSurface(steps: [.toolCalls([
            inv("first", callId: "call_first"),
            inv("complete", #"{"summary":"done"}"#, callId: "call_complete"),
            inv("never_runs", callId: "call_never"),
        ])])
        surface.toolResults["complete"] = AgentLoopToolExecution(
            result: ToolEnvelope.success(tool: "complete", text: "done"), endRun: true
        )
        let result = try await AgentToolLoop.run(
            policy: chatPolicy(), state: AgentTaskState(), hooks: surface.makeHooks()
        )
        #expect(result.exit == .endedBySurface)
        #expect(surface.executedCalls.map(\.name) == ["first", "complete"])
        #expect(surface.batchOutcomes.count == 1)
        #expect(surface.batchOutcomes.first?.map(\.callId) == ["call_first"])
    }

    @Test func processedCallCancellationDoesNotExecuteLaterBatchWrites() async throws {
        for limit in [0, 1, 2] {
            let surface = ScriptedLoopSurface(steps: [
                .toolCalls([inv("write_one"), inv("write_two"), inv("write_three")])
            ])
            var hooks = surface.makeHooks()
            let serial = hooks.executeTool
            hooks.executeBatch = { calls in
                var results: [AgentLoopToolExecution] = []
                for call in calls { results.append(await serial(call.invocation, call.callId)) }
                return results
            }
            hooks.isCancelled = { surface.executedCalls.count >= limit }
            AgentLoopEvaluator.applyProcessedCallCancellation(to: &hooks, after: limit)
            let result = try await AgentToolLoop.run(
                policy: chatPolicy(),
                state: AgentTaskState(),
                hooks: hooks
            )
            #expect(result.exit == .cancelled)
            #expect(surface.executedCalls.map(\.name) == Array(["write_one", "write_two"].prefix(limit)))
            #expect(surface.emittedToolRejectionTexts.isEmpty)
        }
    }

    @Test func ordinaryEvalKeepsParallelDispatch() async throws {
        let surface = ScriptedLoopSurface(steps: [
            .toolCalls([inv("one"), inv("two")]), .finalResponse,
        ])
        var hooks = surface.makeHooks()
        var batches = 0
        hooks.executeBatch = { calls in
            batches += 1
            return calls.map {
                AgentLoopToolExecution(result: ToolEnvelope.success(tool: $0.invocation.toolName, text: "ok"))
            }
        }
        AgentLoopEvaluator.applyProcessedCallCancellation(to: &hooks, after: nil)
        let result = try await AgentToolLoop.run(policy: chatPolicy(), state: AgentTaskState(), hooks: hooks)
        #expect(result.exit == .finalResponse)
        #expect(batches == 1)
        #expect(surface.executedCalls.isEmpty)
    }

    @Test func nativeRejectedWriteStopsWithoutCreatingFileOrRunningSibling() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let surface = ScriptedLoopSurface(steps: [
            .toolCalls([inv("file_write", #"{"path":"report.key","content":"hello"}"#), inv("never_runs")])
        ])
        var hooks = surface.makeHooks()
        hooks.executeTool = { call, _ in
            let result: String
            do {
                result = try await FileWriteTool(rootPath: root).execute(argumentsJSON: call.jsonArguments)
            } catch {
                Issue.record("Native fixture unexpectedly threw: \(error)")
                return AgentLoopToolExecution(result: ToolEnvelope.fromError(error, tool: call.toolName), isError: true)
            }
            #expect(result.contains("\"kind\":\"rejected\""))
            #expect(call.toolName == "file_write")
            return AgentLoopToolExecution(result: result, isError: ToolEnvelope.isError(result))
        }
        let result = try await AgentToolLoop.run(policy: chatPolicy(), state: AgentTaskState(), hooks: hooks)
        #expect(result.exit == .toolRejected)
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("report.key").path))
    }

    @Test func iterationPreparationFollowsRecordedBatchAndPrecedesNextSnapshot() async throws {
        let surface = ScriptedLoopSurface(steps: [
            .toolCalls([inv("first"), inv("second")]), .finalResponse,
        ])
        var hooks = surface.makeHooks()
        var crossings: [(builds: Int, batches: Int, results: Int)] = []
        let build = hooks.buildMessages
        hooks.buildMessages = { notices in
            crossings.append((surface.builtNotices.count, surface.batchOutcomes.count,
                              surface.batchOutcomes.last?.count ?? 0))
            return try await build(notices)
        }
        let result = try await AgentToolLoop.run(
            policy: chatPolicy(), state: AgentTaskState(), hooks: hooks)
        #expect(result.exit == .finalResponse)
        try #require(crossings.count == 2)
        #expect(crossings[0].builds == 0 && crossings[0].batches == 0)
        #expect(crossings[1].builds == 1 && crossings[1].batches == 1)
        #expect(crossings[1].results == 2)
    }

    @Test func cancelledIterationPreparationNeverBuildsOrStartsAnotherRequest() async throws {
        let surface = ScriptedLoopSurface(steps: [.finalResponse])
        var hooks = surface.makeHooks()
        hooks.buildMessages = { _ in
            surface.cancelled = true
            return AgentLoopIterationInput(messages: [])
        }
        let result = try await AgentToolLoop.run(
            policy: chatPolicy(), state: AgentTaskState(), hooks: hooks)
        #expect(result.exit == .cancelled)
        #expect(surface.builtNotices.isEmpty)
        #expect(surface.steps.count == 1)
    }

    @Test func failedIterationPreparationPreservesResultsAndDoesNotStartNextRequest() async throws {
        enum Failure: Error { case summary }
        let surface = ScriptedLoopSurface(steps: [.toolCalls([inv("read")]), .finalResponse])
        var hooks = surface.makeHooks()
        let build = hooks.buildMessages
        hooks.buildMessages = { notices in
            if !surface.batchOutcomes.isEmpty { throw Failure.summary }
            return try await build(notices)
        }
        await #expect(throws: Failure.self) {
            try await AgentToolLoop.run(policy: chatPolicy(), state: AgentTaskState(), hooks: hooks)
        }
        #expect(surface.builtNotices.count == 1)
        #expect(surface.batchOutcomes.count == 1)
        #expect(surface.steps.count == 1)
    }

    @Test func cancellationStopsBetweenToolCalls() async throws {
        let surface = ScriptedLoopSurface(steps: [
            .toolCalls([inv("first_tool"), inv("second_tool")])
        ])
        surface.toolResults["first_tool"] = AgentLoopToolExecution(
            result: ToolEnvelope.success(tool: "first_tool", text: "ok")
        )
        let hooks = surface.makeHooks()
        var mutatedHooks = hooks
        mutatedHooks.executeTool = { inv, callId in
            let execution = await hooks.executeTool(inv, callId)
            surface.cancelled = true  // user hits Stop mid-execution
            return execution
        }
        let result = try await AgentToolLoop.run(
            policy: chatPolicy(),
            state: AgentTaskState(),
            hooks: mutatedHooks
        )
        #expect(result == AgentToolLoop.RunResult(exit: .cancelled, iterations: 1))
        #expect(surface.executedCalls.map(\.name) == ["first_tool"])
        #expect(surface.emittedToolRejectionTexts.isEmpty)
        #expect(surface.batchOutcomes.count == 1)
        #expect(surface.batchOutcomes.first?.map(\.invocation.toolName) == ["first_tool"])
    }

    @Test func cancellationWinsOverAConcurrentDenialWithoutSyntheticText() async throws {
        let surface = ScriptedLoopSurface(steps: [
            .toolCalls([inv("approval_tool")])
        ])
        let baseHooks = surface.makeHooks()
        var hooks = baseHooks
        hooks.executeTool = { invocation, callId in
            _ = await baseHooks.executeTool(invocation, callId)
            surface.cancelled = true
            return AgentLoopToolExecution(
                result: ToolEnvelope.failure(
                    kind: .userDenied,
                    message: "cancelled approval",
                    tool: invocation.toolName
                ),
                isError: true
            )
        }

        let result = try await AgentToolLoop.run(
            policy: chatPolicy(),
            state: AgentTaskState(),
            hooks: hooks
        )

        #expect(result == AgentToolLoop.RunResult(exit: .cancelled, iterations: 1))
        #expect(surface.emittedToolRejectionTexts.isEmpty)
    }

    @Test func cancellationBeforeFirstIteration() async throws {
        let surface = ScriptedLoopSurface(steps: [.finalResponse])
        surface.cancelled = true
        let result = try await AgentToolLoop.run(
            policy: chatPolicy(),
            state: AgentTaskState(),
            hooks: surface.makeHooks()
        )
        #expect(result == AgentToolLoop.RunResult(exit: .cancelled, iterations: 0))
        #expect(surface.builtNotices.isEmpty)
    }

    @Test func transientRetryDoesNotChargeBudget() async throws {
        // 3 iterations of budget; retries interleaved. The run must still
        // complete because retries are not charged.
        let surface = ScriptedLoopSurface(steps: [
            .retryWithoutCharge,
            .toolCalls([inv("tool_a")]),
            .retryWithoutCharge,
            .toolCalls([inv("tool_b")]),
            .finalResponse,
        ])
        let result = try await AgentToolLoop.run(
            policy: chatPolicy(maxIterations: 3),
            state: AgentTaskState(),
            hooks: surface.makeHooks()
        )
        #expect(result.exit == .finalResponse)
        #expect(result.iterations == 3)
        #expect(surface.executedCalls.map(\.name) == ["tool_a", "tool_b"])
        // buildMessages ran 5 times (every attempt), but only 3 charged.
        #expect(surface.builtNotices.count == 5)
    }

    @Test func nextStepBiasStagedAfterWandering() async throws {
        // Two consecutive listings without a read trip the reactive
        // listing nudge; the third model step must receive it.
        let listing = ToolEnvelope.listing(
            tool: "file_search",
            path: ".",
            entries: [["name": "a.txt", "path": "a.txt", "type": "file"]],
            truncated: false
        )
        let surface = ScriptedLoopSurface(steps: [
            .toolCalls([inv("file_search", #"{"path":"."}"#)]),
            .toolCalls([inv("file_search", #"{"path":"sub"}"#)]),
            .finalResponse,
        ])
        surface.toolResults["file_search"] = AgentLoopToolExecution(result: listing)

        _ = try await AgentToolLoop.run(
            policy: chatPolicy(),
            state: AgentTaskState(),
            hooks: surface.makeHooks()
        )
        #expect(surface.builtNotices[0].isEmpty)
        #expect(surface.builtNotices[1].isEmpty)
        #expect(surface.builtNotices[2].count == 1)
        #expect(surface.builtNotices[2][0].hasPrefix("[System Notice] "))
        #expect(surface.builtNotices[2][0].contains("result.entries"))
    }

    @Test func batchExecutorSlotsDedupesAndPreservesOrder() async throws {
        // Slotting mode (HTTP semantics): the dedupe pass fills held slots
        // first, the batch executor runs the rest, and outcomes come back
        // in original model order with deduped entries interleaved.
        let readArgs = #"{"path":"a.txt"}"#
        let readEnvelope = ToolEnvelope.success(
            tool: "file_read",
            result: ["kind": "file", "path": "a.txt", "content": "hi"]
        )
        let state = AgentTaskState()
        state.record(name: "file_read", argsJSON: readArgs, result: readEnvelope)

        let surface = ScriptedLoopSurface(steps: [
            .toolCalls([
                inv("tool_one"),
                inv("file_read", readArgs),  // held → deduped slot
                inv("tool_two"),
            ]),
            .finalResponse,
        ])
        var batchCalls: [[String]] = []
        var hooks = surface.makeHooks()
        hooks.executeBatch = { calls in
            batchCalls.append(calls.map { $0.invocation.toolName })
            // Return results in input order, as the contract requires.
            return calls.map {
                AgentLoopToolExecution(
                    result: ToolEnvelope.success(tool: $0.invocation.toolName, text: "ran")
                )
            }
        }

        let result = try await AgentToolLoop.run(
            policy: headlessPolicy(),
            state: state,
            hooks: hooks
        )
        #expect(result.exit == .finalResponse)
        // Only the non-held calls reached the batch executor.
        #expect(batchCalls == [["tool_one", "tool_two"]])
        // The serial executeTool hook was bypassed.
        #expect(surface.executedCalls.isEmpty)
        // Outcomes preserve model order with the dedupe interleaved.
        #expect(surface.batchOutcomes.count == 1)
        #expect(
            surface.batchOutcomes[0].map { $0.invocation.toolName } == [
                "tool_one", "file_read", "tool_two",
            ]
        )
        #expect(surface.batchOutcomes[0].map(\.wasDeduped) == [false, true, false])
        // willProcessCall fired for every slot, dedupe included.
        #expect(surface.willProcessCallIds.count == 3)
        // Held replay surfaced through the dedupe hook.
        #expect(surface.dedupedCalls.map(\.name) == ["file_read"])
    }

    @Test func batchExecutorEndRunInterceptsInModelOrder() async throws {
        // A surface intercept (chat `complete`) riding through the batch
        // path must end the run without recording the intercepted call;
        // earlier outcomes in the batch stay recorded.
        let surface = ScriptedLoopSurface(steps: [
            .toolCalls([inv("file_read", #"{"path":"a"}"#), inv("complete", #"{"summary":"done"}"#)])
        ])
        let state = AgentTaskState()
        var hooks = surface.makeHooks()
        hooks.executeBatch = { calls in
            calls.map { call in
                AgentLoopToolExecution(
                    result: ToolEnvelope.success(tool: call.invocation.toolName, text: "ok"),
                    endRun: call.invocation.toolName == "complete"
                )
            }
        }
        let result = try await AgentToolLoop.run(
            policy: chatPolicy(),
            state: state,
            hooks: hooks
        )
        #expect(result == AgentToolLoop.RunResult(exit: .endedBySurface, iterations: 1))
        // The earlier call WAS recorded; the intercept was not (the last
        // recorded envelope belongs to file_read).
        #expect(state.lastResultEnvelope?.contains("file_read") == true)
        // Batch-complete still fires on the intercept exit so per-batch
        // surfaces (HTTP) keep the executed rows; the intercept slot is
        // excluded (it wrote its own history).
        #expect(surface.batchOutcomes.count == 1)
        #expect(surface.batchOutcomes[0].map { $0.invocation.toolName } == ["file_read"])
    }

    @Test func batchExecutorRejectionStopsRunUnderChatPolicy() async throws {
        let surface = ScriptedLoopSurface(steps: [
            .toolCalls([inv("good_tool"), inv("denied_tool")])
        ])
        var hooks = surface.makeHooks()
        hooks.executeBatch = { calls in
            calls.map { call in
                if call.invocation.toolName == "denied_tool" {
                    return AgentLoopToolExecution(
                        result: ToolEnvelope.failure(kind: .userDenied, message: "no", tool: "denied_tool"),
                        isError: true
                    )
                }
                return AgentLoopToolExecution(
                    result: ToolEnvelope.success(tool: call.invocation.toolName, text: "ok")
                )
            }
        }
        let result = try await AgentToolLoop.run(
            policy: chatPolicy(),
            state: AgentTaskState(),
            hooks: hooks
        )
        #expect(result == AgentToolLoop.RunResult(exit: .toolRejected, iterations: 1))
        // Batch-complete still fires so per-batch surfaces (HTTP) keep the
        // executed rows even on the rejection exit.
        #expect(surface.batchOutcomes.count == 1)
        #expect(surface.batchOutcomes[0].map(\.wasError) == [false, true])
        #expect(surface.emittedToolRejectionTexts == ["no"])
    }

    @Test func batchExecutorDedupesDuplicateReadSiblingsWithinOneBatch() async throws {
        // Two identical reads in ONE model step: serial mode executes the
        // first and replays the second from the freshly recorded state.
        // Batch mode must match — the duplicate sibling is deferred past
        // the parallel wave and replayed in the in-order pass.
        let args = #"{"path":"a.txt"}"#
        let envelope = ToolEnvelope.success(
            tool: "file_read",
            result: ["kind": "file", "path": "a.txt", "content": "hi"]
        )
        let surface = ScriptedLoopSurface(steps: [
            .toolCalls([inv("file_read", args), inv("other_tool"), inv("file_read", args)]),
            .finalResponse,
        ])
        var batchCalls: [[String]] = []
        var hooks = surface.makeHooks()
        hooks.executeBatch = { calls in
            batchCalls.append(calls.map { $0.invocation.toolName })
            return calls.map { call in
                AgentLoopToolExecution(
                    result: call.invocation.toolName == "file_read"
                        ? envelope
                        : ToolEnvelope.success(tool: call.invocation.toolName, text: "ok")
                )
            }
        }
        let result = try await AgentToolLoop.run(
            policy: chatPolicy(),
            state: AgentTaskState(),
            hooks: hooks
        )
        #expect(result.exit == .finalResponse)
        // Only ONE file_read reached the executor; the duplicate replayed.
        #expect(batchCalls == [["file_read", "other_tool"]])
        #expect(surface.dedupedCalls.map(\.name) == ["file_read"])
        #expect(surface.dedupedCalls.first?.held == envelope)
        // Outcomes preserve model order with the replay in its slot.
        #expect(
            surface.batchOutcomes[0].map { $0.invocation.toolName } == [
                "file_read", "other_tool", "file_read",
            ]
        )
        #expect(surface.batchOutcomes[0].map(\.wasDeduped) == [false, false, true])
    }

    @Test func batchExecutorBoundsIdenticalTransientExtractionRetries() async throws {
        let args = #"{"url":"https://example.com/slow"}"#
        let transient = SearchAndExtractTool.extractionEnvelope(
            payload: [
                "mode": "direct_url",
                "provider": "direct_url",
                "results": [
                    [
                        "url": "https://example.com/slow",
                        "extracted": false,
                        "extract_status": "timeout",
                    ],
                ],
            ]
        )
        let surface = ScriptedLoopSurface(steps: [
            .toolCalls([
                inv("search_and_extract", args),
                inv("search_and_extract", args),
                inv("search_and_extract", args),
            ]),
            .finalResponse,
        ])
        var executed = 0
        var hooks = surface.makeHooks()
        hooks.executeBatch = { calls in
            executed += calls.count
            return calls.map { _ in AgentLoopToolExecution(result: transient) }
        }

        let result = try await AgentToolLoop.run(
            policy: headlessPolicy(),
            state: AgentTaskState(),
            hooks: hooks
        )

        #expect(result.exit == .finalResponse)
        #expect(executed == 2, "initial fetch plus one retry; third call must replay")
        #expect(surface.batchOutcomes[0].map(\.wasDeduped) == [false, false, true])
        #expect(surface.batchOutcomes[0][2].result.contains(#""retry_exhausted":true"#))
    }

    @Test func batchExecutorDuplicateSiblingReplaysHeldNotFoundError() async throws {
        // Serial parity with held-error replay: a `not_found` from
        // `file_read` is DETERMINISTIC (nothing wrote between the two
        // calls), so the identical sibling replays the held error instead
        // of re-executing — the duplicate cannot succeed where the first
        // call just failed.
        let args = #"{"path":"missing.txt"}"#
        let failure = ToolEnvelope.failure(kind: .notFound, message: "gone", tool: "file_read")
        let surface = ScriptedLoopSurface(steps: [
            .toolCalls([inv("file_read", args), inv("file_read", args)]),
            .finalResponse,
        ])
        var batchCalls: [[String]] = []
        var hooks = surface.makeHooks()
        hooks.executeBatch = { calls in
            batchCalls.append(calls.map { $0.invocation.toolName })
            return calls.map { _ in AgentLoopToolExecution(result: failure, isError: false) }
        }
        let result = try await AgentToolLoop.run(
            policy: headlessPolicy(),
            state: AgentTaskState(),
            hooks: hooks
        )
        #expect(result.exit == .finalResponse)
        // Wave 1 ran the first; the deferred duplicate resolved against the
        // live state in the in-order pass and replayed the held error.
        #expect(batchCalls == [["file_read"]])
        #expect(surface.dedupedCalls.map(\.name) == ["file_read"])
        #expect(surface.dedupedCalls.first?.held == failure)
        #expect(surface.batchOutcomes[0].map(\.wasDeduped) == [false, true])
    }

    @Test func batchExecutorNonReadDuplicatesAllExecute() async throws {
        // Identical write/exec calls re-execute by design (they may
        // legitimately differ); only read-like tools dedupe in-batch.
        let args = #"{"cmd":"date"}"#
        let surface = ScriptedLoopSurface(steps: [
            .toolCalls([inv("shell_run", args), inv("shell_run", args)]),
            .finalResponse,
        ])
        var batchCalls: [[String]] = []
        var hooks = surface.makeHooks()
        hooks.executeBatch = { calls in
            batchCalls.append(calls.map { $0.invocation.toolName })
            return calls.map {
                AgentLoopToolExecution(result: ToolEnvelope.success(tool: $0.invocation.toolName, text: "ok"))
            }
        }
        let result = try await AgentToolLoop.run(
            policy: headlessPolicy(),
            state: AgentTaskState(),
            hooks: hooks
        )
        #expect(result.exit == .finalResponse)
        #expect(batchCalls == [["shell_run", "shell_run"]])
        #expect(surface.dedupedCalls.isEmpty)
    }

    @Test func batchExecutorSuppressesExactDuplicateAppendSibling() async throws {
        let args = #"{"path":"notes.txt","content":"SECOND\n","mode":"append"}"#
        let surface = ScriptedLoopSurface(steps: [
            .toolCalls([inv("file_write", args), inv("file_write", args)]),
            .finalResponse,
        ])
        var batchCalls: [[String]] = []
        var hooks = surface.makeHooks()
        hooks.executeBatch = { calls in
            batchCalls.append(calls.map { $0.invocation.toolName })
            return calls.map {
                AgentLoopToolExecution(
                    result: ToolEnvelope.success(
                        tool: $0.invocation.toolName,
                        result: [
                            "action": "update",
                            "applied": true,
                            "path": "notes.txt",
                            "mode": "append",
                        ] as [String: Any]
                    )
                )
            }
        }

        let result = try await AgentToolLoop.run(
            policy: headlessPolicy(),
            state: AgentTaskState(),
            hooks: hooks
        )

        #expect(result.exit == .finalResponse)
        #expect(batchCalls == [["file_write"]])
        #expect(surface.dedupedCalls.map(\.name) == ["file_write"])
        #expect(surface.batchOutcomes[0].map(\.wasDeduped) == [false, true])
    }

    @Test func batchExecutorShortReturnTreatsMissingSlotsAsNeverExecuted() async throws {
        // The executor may return FEWER results than calls (chat stops
        // executing the rest of a batch after an intercept). Missing slots
        // must be excluded from outcomes/recording, not crash the zip.
        let surface = ScriptedLoopSurface(steps: [
            .toolCalls([inv("complete", #"{"summary":"done"}"#), inv("never_ran")])
        ])
        let state = AgentTaskState()
        var hooks = surface.makeHooks()
        hooks.executeBatch = { _ in
            // Only the first call executed (it intercepted).
            [
                AgentLoopToolExecution(
                    result: ToolEnvelope.success(tool: "complete", text: "done"),
                    endRun: true
                )
            ]
        }
        let result = try await AgentToolLoop.run(
            policy: chatPolicy(),
            state: state,
            hooks: hooks
        )
        #expect(result == AgentToolLoop.RunResult(exit: .endedBySurface, iterations: 1))
        // Nothing recorded: the intercept is never recorded, and the
        // missing slot never executed.
        #expect(state.lastResultEnvelope == nil)
        // Batch-complete fired with no completed outcomes.
        #expect(surface.batchOutcomes.count == 1)
        #expect(surface.batchOutcomes[0].isEmpty)
    }

    @Test func batchExecutorRecordsBeforeHonoringCancellation() async throws {
        // Cancellation lands mid-batch: the executed outcomes are already
        // in surface history, so they must be recorded into the state
        // machine before the run exits `.cancelled`.
        let surface = ScriptedLoopSurface(steps: [
            .toolCalls([inv("tool_a")])
        ])
        let state = AgentTaskState()
        var hooks = surface.makeHooks()
        hooks.executeBatch = { calls in
            surface.cancelled = true  // user hits Stop mid-execution
            return calls.map {
                AgentLoopToolExecution(result: ToolEnvelope.success(tool: $0.invocation.toolName, text: "ok"))
            }
        }
        let result = try await AgentToolLoop.run(
            policy: chatPolicy(),
            state: state,
            hooks: hooks
        )
        #expect(result == AgentToolLoop.RunResult(exit: .cancelled, iterations: 1))
        #expect(state.lastResultEnvelope != nil)
        // Batch-complete fired so per-batch surfaces keep the row.
        #expect(surface.batchOutcomes.count == 1)
    }

    @Test func serialModeRecordsBeforeHonoringCancellation() async throws {
        let surface = ScriptedLoopSurface(steps: [
            .toolCalls([inv("tool_a"), inv("tool_b")])
        ])
        let state = AgentTaskState()
        let hooks = surface.makeHooks()
        var mutatedHooks = hooks
        mutatedHooks.executeTool = { inv, callId in
            let execution = await hooks.executeTool(inv, callId)
            surface.cancelled = true
            return execution
        }
        let result = try await AgentToolLoop.run(
            policy: chatPolicy(),
            state: state,
            hooks: mutatedHooks
        )
        #expect(result == AgentToolLoop.RunResult(exit: .cancelled, iterations: 1))
        // The executed call WAS recorded before the cancelled exit.
        #expect(state.lastResultEnvelope != nil)
        #expect(surface.executedCalls.map(\.name) == ["tool_a"])
    }

    @Test func modelStepErrorsPropagateToCaller() async {
        struct FakeProviderError: Error {}
        let surface = ScriptedLoopSurface(steps: [])
        var hooks = surface.makeHooks()
        hooks.modelStep = { _, _ in throw FakeProviderError() }
        await #expect(throws: FakeProviderError.self) {
            _ = try await AgentToolLoop.run(
                policy: chatPolicy(),
                state: AgentTaskState(),
                hooks: hooks
            )
        }
    }
}

// MARK: - Default parallel batch executor

/// Records completion order across concurrent tasks.
private actor CompletionRecorder {
    private(set) var order: [String] = []
    private struct Waiter {
        var id: UUID
        var names: Set<String>
        var continuation: CheckedContinuation<Bool, Never>
    }
    private var waiters: [Waiter] = []

    func record(_ name: String) {
        order.append(name)
        resumeSatisfiedWaiters()
    }

    func waitForCompletions(_ names: Set<String>, timeoutNanoseconds: UInt64) async -> Bool {
        let completed = Set(order)
        if names.isSubset(of: completed) { return true }
        let id = UUID()
        return await withCheckedContinuation { continuation in
            waiters.append(Waiter(id: id, names: names, continuation: continuation))
            Task {
                try? await Task.sleep(nanoseconds: timeoutNanoseconds)
                await self.resumeWaiter(id: id, value: false)
            }
        }
    }

    private func resumeSatisfiedWaiters() {
        let completed = Set(order)
        var pending: [Waiter] = []
        for waiter in waiters {
            if waiter.names.isSubset(of: completed) {
                waiter.continuation.resume(returning: true)
            } else {
                pending.append(waiter)
            }
        }
        waiters = pending
    }

    private func resumeWaiter(id: UUID, value: Bool) {
        guard let index = waiters.firstIndex(where: { $0.id == id }) else { return }
        let waiter = waiters.remove(at: index)
        waiter.continuation.resume(returning: value)
    }
}

/// Lets tests measure overlap without relying on task-start jitter.
private actor BatchStartBarrier {
    private let expectedCount: Int
    private var started: Set<String> = []
    private var waiters: [CheckedContinuation<Void, Never>] = []

    init(expectedCount: Int) {
        self.expectedCount = expectedCount
    }

    func waitForAllStarted(_ name: String) async {
        started.insert(name)
        if started.count >= expectedCount {
            releaseWaiters()
            return
        }
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
            if started.count >= expectedCount {
                releaseWaiters()
            }
        }
    }

    private func releaseWaiters() {
        let pending = waiters
        waiters.removeAll()
        for waiter in pending {
            waiter.resume()
        }
    }
}

/// Releases batch calls in a deterministic completion order once all tasks are parked.
private actor BatchCompletionController {
    private let expectedNames: Set<String>
    private var started: Set<String> = []
    private var released: Set<String> = []
    private var completed: [String] = []
    private var startWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiters: [String: [CheckedContinuation<Void, Never>]] = [:]
    private var completionWaiters: [(Int, CheckedContinuation<Void, Never>)] = []

    init(expectedNames: Set<String>) {
        self.expectedNames = expectedNames
    }

    var completionOrder: [String] { completed }

    func markStarted(_ name: String) {
        started.insert(name)
        if expectedNames.isSubset(of: started) {
            releaseStartWaiters()
        }
    }

    func waitForAllStarted() async {
        if expectedNames.isSubset(of: started) {
            return
        }
        await withCheckedContinuation { continuation in
            startWaiters.append(continuation)
            if expectedNames.isSubset(of: started) {
                releaseStartWaiters()
            }
        }
    }

    func waitForRelease(_ name: String) async {
        if released.contains(name) {
            return
        }
        await withCheckedContinuation { continuation in
            releaseWaiters[name, default: []].append(continuation)
            if released.contains(name) {
                releaseWaiters.removeValue(forKey: name)?.forEach { $0.resume() }
            }
        }
    }

    func release(_ name: String) {
        released.insert(name)
        releaseWaiters.removeValue(forKey: name)?.forEach { $0.resume() }
    }

    func markCompleted(_ name: String) {
        completed.append(name)
        releaseCompletionWaiters()
    }

    func waitForCompletedCount(_ count: Int) async {
        if completed.count >= count {
            return
        }
        await withCheckedContinuation { continuation in
            completionWaiters.append((count, continuation))
            releaseCompletionWaiters()
        }
    }

    private func releaseStartWaiters() {
        let pending = startWaiters
        startWaiters.removeAll()
        for waiter in pending {
            waiter.resume()
        }
    }

    private func releaseCompletionWaiters() {
        let ready = completionWaiters.filter { completed.count >= $0.0 }
        completionWaiters.removeAll { completed.count >= $0.0 }
        for waiter in ready {
            waiter.1.resume()
        }
    }
}

struct AgentToolLoopParallelBatchTests {

    @Test func resultsComeBackInInputOrderUnderRandomCompletion() async {
        // slow finishes LAST but is FIRST in the input; the executor must
        // re-sort by input index, not completion order.
        let calls: [(invocation: ServiceToolInvocation, callId: String)] = [
            (ServiceToolInvocation(toolName: "slow", jsonArguments: "{}", toolCallId: nil), "call_slow"),
            (ServiceToolInvocation(toolName: "fast", jsonArguments: "{}", toolCallId: nil), "call_fast"),
            (ServiceToolInvocation(toolName: "medium", jsonArguments: "{}", toolCallId: nil), "call_med"),
        ]
        let controller = BatchCompletionController(expectedNames: Set(calls.map { $0.invocation.toolName }))
        let batchTask = Task {
            await AgentToolLoop.runBatchInParallel(calls) { invocation, _ in
                await controller.markStarted(invocation.toolName)
                await controller.waitForRelease(invocation.toolName)
                await controller.markCompleted(invocation.toolName)
                return "ran:\(invocation.toolName)"
            }
        }

        await controller.waitForAllStarted()
        await controller.release("fast")
        await controller.waitForCompletedCount(1)
        await controller.release("medium")
        await controller.waitForCompletedCount(2)
        await controller.release("slow")
        let executions = await batchTask.value

        #expect(executions.map(\.result) == ["ran:slow", "ran:fast", "ran:medium"])
        #expect(executions.allSatisfy { !$0.isError })
        // The calls actually overlapped: fast completed before slow.
        #expect(await controller.completionOrder == ["fast", "medium", "slow"])
    }

    @Test func throwingCallBecomesErrorEnvelopeWithoutAbortingBatch() async {
        struct BatchToolError: Error {}
        let calls: [(invocation: ServiceToolInvocation, callId: String)] = [
            (ServiceToolInvocation(toolName: "good_a", jsonArguments: "{}", toolCallId: nil), "c1"),
            (ServiceToolInvocation(toolName: "explodes", jsonArguments: "{}", toolCallId: nil), "c2"),
            (ServiceToolInvocation(toolName: "good_b", jsonArguments: "{}", toolCallId: nil), "c3"),
        ]
        let executions = await AgentToolLoop.runBatchInParallel(calls) { invocation, _ in
            if invocation.toolName == "explodes" { throw BatchToolError() }
            return "ok:\(invocation.toolName)"
        }

        #expect(executions.count == 3)
        #expect(executions.map(\.isError) == [false, true, false])
        #expect(executions[0].result == "ok:good_a")
        #expect(executions[2].result == "ok:good_b")
        #expect(ToolEnvelope.isError(executions[1].result))
    }

    @Test func singleCallExecutesSeriallyInline() async {
        let calls: [(invocation: ServiceToolInvocation, callId: String)] = [
            (ServiceToolInvocation(toolName: "only", jsonArguments: "{}", toolCallId: nil), "call_only")
        ]
        let executions = await AgentToolLoop.runBatchInParallel(calls) { invocation, callId in
            "ran:\(invocation.toolName):\(callId)"
        }
        #expect(executions.count == 1)
        #expect(executions[0].result == "ran:only:call_only")
        #expect(!executions[0].isError)
    }

    @Test func emptyBatchReturnsEmpty() async {
        let executions = await AgentToolLoop.runBatchInParallel([]) { _, _ in "unreachable" }
        #expect(executions.isEmpty)
    }

    @Test func samePathMutationsSerializeInModelOrder() async {
        // Two writes to the SAME path must not overlap (lost-update guard):
        // the first is slow, the second fast — serialized execution means
        // the slow one still completes first. The distinct-path write keeps
        // running in parallel (it completes before the slow same-path one).
        let recorder = CompletionRecorder()
        let calls: [(invocation: ServiceToolInvocation, callId: String)] = [
            (
                ServiceToolInvocation(
                    toolName: "file_write",
                    jsonArguments: #"{"path":"src/app.py","content":"slow"}"#,
                    toolCallId: nil
                ), "c1"
            ),
            (
                ServiceToolInvocation(
                    toolName: "file_edit",
                    jsonArguments: #"{"path":"./src/app.py","old_string":"a","new_string":"b"}"#,
                    toolCallId: nil
                ), "c2"
            ),
            (
                ServiceToolInvocation(
                    toolName: "file_write",
                    jsonArguments: #"{"path":"other.py","content":"x"}"#,
                    toolCallId: nil
                ), "c3"
            ),
        ]
        let executions = await AgentToolLoop.runBatchInParallel(calls) { invocation, callId in
            if callId == "c1" {
                try? await Task.sleep(nanoseconds: 100 * 1_000_000)
            }
            await recorder.record(callId)
            return "ran:\(callId)"
        }

        #expect(executions.map(\.result) == ["ran:c1", "ran:c2", "ran:c3"])
        let completion = await recorder.order
        // Same-path serialization: c2 only ran after c1 finished, even
        // though c1 was slow. The unrelated path (c3) overlapped freely.
        #expect(completion.firstIndex(of: "c1")! < completion.firstIndex(of: "c2")!)
        #expect(completion.first == "c3")
    }

    @Test func workflowDraftCallsRunInModelOrder() async {
        // A reply that lays out the draft, writes a step, and tests: the
        // patch is slow, yet the step and the test still wait for it. A
        // lookup beside them overlaps freely.
        let recorder = CompletionRecorder()
        func call(_ tool: String, _ arguments: String, _ id: String) -> (
            invocation: ServiceToolInvocation, callId: String
        ) {
            (ServiceToolInvocation(toolName: tool, jsonArguments: arguments, toolCallId: nil), id)
        }
        let calls = [
            call("workflow_draft", #"{"action":"patch","ops":[]}"#, "patch"),
            call("workflow_draft", #"{"action":"node","id":"a"}"#, "node"),
            call("workflow_test", #"{"input":{}}"#, "test"),
            call("workflow_discover", #"{"action":"apps"}"#, "lookup"),
        ]
        let executions = await AgentToolLoop.runBatchInParallel(calls) { _, callId in
            if callId == "patch" { try? await Task.sleep(nanoseconds: 100 * 1_000_000) }
            await recorder.record(callId)
            return "ran:\(callId)"
        }
        #expect(executions.map(\.result) == ["ran:patch", "ran:node", "ran:test", "ran:lookup"])
        let completion = await recorder.order
        #expect(completion == ["lookup", "patch", "node", "test"])
        #expect(
            AgentToolLoop.serializationKey(for: calls[0].invocation)
                == AgentToolLoop.serializationKey(for: calls[2].invocation))
        #expect(AgentToolLoop.serializationKey(for: calls[3].invocation) == nil)
    }

    @Test func agentDatabaseCallsRunInModelOrder() async {
        // A reply that saves a view and queries it in the same step: the
        // define is slow, yet the query still waits for it. A lookup
        // beside them overlaps freely.
        let recorder = CompletionRecorder()
        func call(_ tool: String, _ arguments: String, _ id: String) -> (
            invocation: ServiceToolInvocation, callId: String
        ) {
            (ServiceToolInvocation(toolName: tool, jsonArguments: arguments, toolCallId: nil), id)
        }
        let calls = [
            call("db_define_view", #"{"name":"v","sql":"SELECT 1"}"#, "define"),
            call("db_query", #"{"sql":"SELECT * FROM v"}"#, "query"),
            call("web_search", #"{"query":"x"}"#, "lookup"),
        ]
        let executions = await AgentToolLoop.runBatchInParallel(calls) { _, callId in
            if callId == "define" { try? await Task.sleep(nanoseconds: 100 * 1_000_000) }
            await recorder.record(callId)
            return "ran:\(callId)"
        }
        #expect(executions.map(\.result) == ["ran:define", "ran:query", "ran:lookup"])
        #expect(await recorder.order == ["lookup", "define", "query"])
        for name in SystemPromptComposer.agentDBToolNames {
            let invocation = ServiceToolInvocation(toolName: name, jsonArguments: "{}", toolCallId: nil)
            #expect(AgentToolLoop.serializationKey(for: invocation) == "agent-db", "\(name)")
        }
    }

    @Test func pathSerializationKeyNormalizesEquivalentPaths() {
        let write = ServiceToolInvocation(
            toolName: "file_write",
            jsonArguments: #"{"path":"src/app.py"}"#,
            toolCallId: nil
        )
        let edit = ServiceToolInvocation(
            toolName: "file_edit",
            jsonArguments: #"{"path":"./src/app.py"}"#,
            toolCallId: nil
        )
        let read = ServiceToolInvocation(
            toolName: "file_read",
            jsonArguments: #"{"path":"src/app.py"}"#,
            toolCallId: nil
        )
        #expect(AgentToolLoop.pathSerializationKey(for: write) != nil)
        #expect(
            AgentToolLoop.pathSerializationKey(for: write)
                == AgentToolLoop.pathSerializationKey(for: edit)
        )
        // Reads never serialize.
        #expect(AgentToolLoop.pathSerializationKey(for: read) == nil)
    }

    @Test func cancelledTaskSkipsUnstartedBatchCalls() async {
        // Cooperative cancellation: children check `Task.isCancelled`
        // before dispatching, so a Stop / disconnect that cancels the
        // surrounding task yields paired "cancelled" envelopes instead of
        // firing the tools.
        actor RunCounter {
            private(set) var count = 0
            func bump() { count += 1 }
        }
        let counter = RunCounter()
        let calls: [(invocation: ServiceToolInvocation, callId: String)] = [
            (ServiceToolInvocation(toolName: "a", jsonArguments: "{}", toolCallId: nil), "c1"),
            (ServiceToolInvocation(toolName: "b", jsonArguments: "{}", toolCallId: nil), "c2"),
        ]
        let task = Task { () -> [AgentLoopToolExecution] in
            // Wait until the cancel below has landed, then run the batch
            // inside the (now-cancelled) task.
            while !Task.isCancelled { await Task.yield() }
            return await AgentToolLoop.runBatchInParallel(calls) { _, _ in
                await counter.bump()
                return "ran"
            }
        }
        task.cancel()
        let executions = await task.value

        #expect(executions.count == 2)
        #expect(executions.allSatisfy { ToolEnvelope.isError($0.result) })
        #expect(executions.allSatisfy { $0.result.contains("cancelled before") })
        let ran = await counter.count
        #expect(ran == 0)
    }

    @Test func batchBindsSharedBatchIdForUndoGrouping() async {
        // Multi-call batches bind one `ChatExecutionContext.currentBatchId`
        // for the whole wave so its tool calls can be correlated.
        actor BatchIds {
            private(set) var ids: [UUID?] = []
            func record(_ id: UUID?) { ids.append(id) }
        }
        let batchIds = BatchIds()
        let calls: [(invocation: ServiceToolInvocation, callId: String)] = [
            (ServiceToolInvocation(toolName: "a", jsonArguments: "{}", toolCallId: nil), "c1"),
            (ServiceToolInvocation(toolName: "b", jsonArguments: "{}", toolCallId: nil), "c2"),
        ]
        _ = await AgentToolLoop.runBatchInParallel(calls) { _, _ in
            await batchIds.record(ChatExecutionContext.currentBatchId)
            return "ok"
        }
        let ids = await batchIds.ids
        #expect(ids.count == 2)
        #expect(ids[0] != nil)
        #expect(ids[0] == ids[1])
    }
}

// MARK: - overBudget exit + budget parity

@MainActor
struct AgentLoopOverBudgetTests {

    @Test("second chat turn reaches runtime when protected history exceeds an estimated window")
    func secondTurnEstimateDoesNotRefuse() async throws {
        // Same shared builder/driver as ChatView, without model or network I/O.
        // A small fallback/provider window permits question 1, then the first
        // answer pushes question 2 over the heuristic history allowance.
        let manager = AgentLoopBudget.makeBudgetManager(
            contextWindow: 4_096, systemPromptChars: 800,
            toolTokens: 0, maxResponseTokens: nil)
        let first = [
            ChatMessage(role: "system", content: String(repeating: "s", count: 800)),
            ChatMessage(role: "user", content: "Hello"),
        ]
        let second = first + [
            ChatMessage(role: "assistant", content: String(repeating: "answer ", count: 1_500)),
            ChatMessage(role: "user", content: "Explain that further"),
        ]
        for (index, messages) in [first, second].enumerated() {
            let surface = ScriptedLoopSurface(steps: [.finalResponse])
            var hooks = surface.makeHooks()
            hooks.buildMessages = { notices in
                let input = AgentLoopBudget.composeIterationMessages(
                    messages, notices: notices, manager: manager,
                    watermark: CompactionWatermark())
                #expect(input.overBudget == (index == 1))
                #expect(input.messages.count == messages.count)
                return input
            }
            let result = try await AgentToolLoop.run(
                policy: chatPolicy(), state: AgentTaskState(), hooks: hooks)
            #expect(result.exit == .finalResponse)
            #expect(surface.steps.isEmpty, "turn \(index + 1) must reach the runtime")
        }
    }

    @Test func overBudgetEstimateStillRunsModelAndTools() async throws {
        let surface = ScriptedLoopSurface(steps: [
            .toolCalls([inv("runs")]), .finalResponse,
        ])
        surface.overBudget = true
        let result = try await AgentToolLoop.run(
            policy: chatPolicy(), state: AgentTaskState(), hooks: surface.makeHooks())
        #expect(result.exit == .finalResponse)
        #expect(result.iterations == 2)
        #expect(surface.executedCalls.count == 1)
        #expect(surface.steps.isEmpty)
    }

    @Test func runtimeContextErrorPropagatesDespiteEstimate() async throws {
        enum RuntimeError: Error { case contextLimit }
        let surface = ScriptedLoopSurface(steps: [])
        surface.overBudget = true
        var hooks = surface.makeHooks()
        hooks.modelStep = { _, _ in throw RuntimeError.contextLimit }
        do {
            _ = try await AgentToolLoop.run(
                policy: chatPolicy(), state: AgentTaskState(), hooks: hooks)
            Issue.record("runtime context error must propagate")
        } catch RuntimeError.contextLimit {
            // Real backend errors remain authoritative.
        }
    }

    @Test func composeIterationMessagesReportsHardOverflow() {
        // A transcript whose protected first message + tail alone exceed
        // the history budget must come back flagged `overBudget`.
        let manager = ContextBudgetManager(contextLength: 100)
        let huge = String(repeating: "x", count: 20_000)
        let messages = [
            ChatMessage(role: "system", content: "sys"),
            ChatMessage(role: "user", content: huge),
            ChatMessage(role: "assistant", content: huge),
            ChatMessage(role: "user", content: huge),
        ]
        let input = AgentLoopBudget.composeIterationMessages(
            messages,
            notices: [],
            manager: manager
        )
        #expect(input.overBudget)
        #expect(input.messages.first?.role == "system")
    }

    @Test func makeBudgetManagerCapsResponseReservationLikeAssess() {
        // The runtime trim budget and the UI hard gate must reserve the
        // SAME response amount: `max_tokens` capped at a quarter of the
        // effective budget (small-window models would otherwise be
        // permanently gated).
        let window = 4_096
        let effective = ContextBudgetManager(contextLength: window).effectiveBudget
        let expectedReservation = AgentLoopBudget.cappedResponseReservation(
            100_000,
            effectiveBudget: effective
        )
        #expect(expectedReservation == effective / 4)

        // A manager built with an oversized max_tokens must end up with
        // the same history budget as one reserving the capped amount
        // directly — i.e. the cap was applied, not the raw 100K.
        let capped = AgentLoopBudget.makeBudgetManager(
            contextWindow: window,
            systemPromptChars: 0,
            toolTokens: 0,
            maxResponseTokens: 100_000
        )
        var reference = ContextBudgetManager(contextLength: window)
        reference.reserveByCharCount(.systemPrompt, characters: 0)
        reference.reserve(.tools, tokens: 0)
        reference.reserve(.response, tokens: expectedReservation)
        #expect(capped.historyBudget == reference.historyBudget)
        // And it is strictly larger than what the old uncapped
        // reservation would have left (zero for a 4K window).
        #expect(capped.historyBudget > 0)
    }
}

// MARK: - Todo staleness notice

@MainActor
struct AgentLoopTodoStalenessTests {

    /// With pending todo items and no `todo` call, the driver stages the
    /// staleness nudge after `todoStalenessThreshold` iterations — it
    /// rides the notice channel of the FOLLOWING iteration's build.
    @Test func stalenessNoticeFiresAfterThresholdIterations() async throws {
        let surface = ScriptedLoopSurface(
            steps: (0 ..< 6).map { i in .toolCalls([inv("tool_\(i)")]) } + [.finalResponse]
        )
        surface.pendingTodos = 2
        _ = try await AgentToolLoop.run(
            policy: chatPolicy(),  // threshold defaults to 4
            state: AgentTaskState(),
            hooks: surface.makeHooks()
        )
        // Iterations 1-4 carry no todo call → the notice is staged after
        // iteration 4 and shows up in iteration 5's build. Firing re-arms
        // the window, so iterations 6-7 stay quiet.
        let expected = AgentToolLoop.todoStalenessNotice(pending: 2)
        #expect(surface.builtNotices[4].contains(expected))
        for (index, notices) in surface.builtNotices.enumerated() where index != 4 {
            #expect(!notices.contains(expected), "unexpected staleness notice at build \(index)")
        }
    }

    /// A `todo` call resets the staleness window.
    @Test func todoCallResetsStalenessWindow() async throws {
        let surface = ScriptedLoopSurface(steps: [
            .toolCalls([inv("tool_a")]),
            .toolCalls([inv("tool_b")]),
            .toolCalls([inv("todo", #"{"markdown":"- [x] a\n- [ ] b"}"#)]),
            .toolCalls([inv("tool_c")]),
            .toolCalls([inv("tool_d")]),
            .finalResponse,
        ])
        surface.pendingTodos = 1
        _ = try await AgentToolLoop.run(
            policy: chatPolicy(),
            state: AgentTaskState(),
            hooks: surface.makeHooks()
        )
        let needle = "[System Notice] Your todo list"
        for notices in surface.builtNotices {
            #expect(!notices.contains(where: { $0.hasPrefix(needle) }))
        }
    }

    /// No pending items (or no hook at all) → never nags.
    @Test func noNoticeWithoutPendingItems() async throws {
        let surface = ScriptedLoopSurface(
            steps: (0 ..< 6).map { i in .toolCalls([inv("tool_\(i)")]) } + [.finalResponse]
        )
        surface.pendingTodos = 0
        _ = try await AgentToolLoop.run(
            policy: chatPolicy(),
            state: AgentTaskState(),
            hooks: surface.makeHooks()
        )
        let needle = "[System Notice] Your todo list"
        for notices in surface.builtNotices {
            #expect(!notices.contains(where: { $0.hasPrefix(needle) }))
        }
    }
}

// MARK: - Current-run todo terminal completion


@MainActor
struct AgentLoopAdvisoryTodoCompletionTests {
    @Test func staleSessionTodoCompleteClosesAsOrdinaryCompletion() async throws {
        let sessionId = UUID().uuidString
        let surface = ScriptedLoopSurface(steps: [
            .toolCalls([
                inv(
                    "complete",
                    #"{"summary":"STALE_TODO_FOLLOWUP_OK - verified as the requested exact follow-up."}"#
                )
            ]),
        ])

        let result = try await ChatExecutionContext.$currentSessionId.withValue(sessionId) {
            // Persist an unchecked checklist from the prior user turn.
            _ = try await TodoTool().execute(
                argumentsJSON: #"{"markdown":"- [x] report result\n- [ ] optional review"}"#
            )

            var hooks = surface.makeHooks()
            hooks.executeTool = { invocation, callId in
                surface.executedCalls.append(
                    (invocation.toolName, invocation.jsonArguments, callId)
                )
                let result =
                    (try? await CompleteTool().execute(
                        argumentsJSON: invocation.jsonArguments
                    ))
                    ?? ToolEnvelope.failure(
                        kind: .executionError,
                        message: "unexpected complete tool throw",
                        tool: invocation.toolName
                    )
                return AgentLoopToolExecution(result: result)
            }
            return try await AgentToolLoop.run(
                policy: chatPolicy(),
                state: AgentTaskState(),
                hooks: hooks
            )
        }
        await AgentTodoStore.shared.clear(for: sessionId)

        // This unit surface does not install ChatView's successful-complete
        // intercept, so the driver receives the success result and performs
        // one ordinary final-response step. Production Chat and the evaluator
        // intercept the same success envelope and end immediately.
        #expect(result == AgentToolLoop.RunResult(exit: .finalResponse, iterations: 2))
        #expect(surface.executedCalls.map(\.name) == ["complete"])
        let completeResult = try #require(surface.batchOutcomes.first?.first?.result)
        #expect(ToolEnvelope.isSuccess(completeResult))
        #expect(completeResult.contains("\"outcome\":\"completed\""))
        #expect(surface.steps.isEmpty)
    }

    @Test func pendingTodoDoesNotOverrideOrdinaryFinal() async throws {
        let surface = ScriptedLoopSurface(steps: [
            .toolCalls([inv("todo", #"{"markdown":"- [ ] inspect\n- [ ] answer"}"#)]),
            .finalResponse,
            .toolCalls([inv("share_artifact", #"{"filename":"unrequested.md"}"#)]),
        ])

        let result = try await AgentToolLoop.run(
            policy: taskTrackingChatPolicy(),
            state: AgentTaskState(),
            hooks: surface.makeHooks(includeTrackedTaskContinuation: true)
        )

        #expect(result == AgentToolLoop.RunResult(exit: .finalResponse, iterations: 2))
        #expect(surface.executedCalls.map(\.name) == ["todo"])
        #expect(surface.trackedTaskContinuationPreparations == 0)
        #expect(surface.todoProgress == AgentTodoProgressSnapshot(done: 0, total: 2))
        #expect(surface.steps.count == 1)
    }

    @Test func reminderSuccessStopsBeforeTodoRewriteAndRepeatedSummaries() async throws {
        let surface = ScriptedLoopSurface(steps: [
            .toolCalls([inv("todo", #"{"markdown":"- [ ] Create reminder"}"#)]),
            .toolCalls([
                inv(
                    "create_reminder",
                    #"{"title":"Send email to Jace","dueDate":"2026-07-27T08:10:00-07:00"}"#
                ),
            ]),
            .finalResponse,
            .toolCalls([inv("todo", #"{"markdown":"- [x] Create reminder\n- [ ] Verify"}"#)]),
            .toolCalls([inv("share_artifact", #"{"filename":"reminder-confirmation.md"}"#)]),
            .finalResponse,
        ])

        let result = try await AgentToolLoop.run(
            policy: taskTrackingChatPolicy(),
            state: AgentTaskState(),
            hooks: surface.makeHooks(includeTrackedTaskContinuation: true)
        )

        #expect(result == AgentToolLoop.RunResult(exit: .finalResponse, iterations: 3))
        #expect(surface.executedCalls.map(\.name) == ["todo", "create_reminder"])
        #expect(surface.trackedTaskContinuationPreparations == 0)
        #expect(surface.steps.count == 3)
    }

    @Test func repeatedTodoCallsAreNotTurnedIntoRetryableErrors() async throws {
        let surface = ScriptedLoopSurface(steps: [
            .toolCalls([inv("todo", #"{"markdown":"- [ ] inspect"}"#)]),
            .toolCalls([inv("todo", #"{"markdown":"- [ ] inspect"}"#)]),
            .finalResponse,
        ])

        let result = try await AgentToolLoop.run(
            policy: taskTrackingChatPolicy(),
            state: AgentTaskState(),
            hooks: surface.makeHooks(includeTrackedTaskContinuation: true)
        )

        #expect(result == AgentToolLoop.RunResult(exit: .finalResponse, iterations: 3))
        #expect(surface.executedCalls.map(\.name) == ["todo", "todo"])
        #expect(!surface.batchOutcomes.flatMap { $0 }.contains(where: {
            AgentToolLoop.isTodoNoProgressResult($0.result)
        }))
    }
}

// MARK: - Watermark identity

struct CompactionWatermarkIdentityTests {

    @Test func sameLengthEditInvalidatesDecisions() {
        // Identity is a CONTENT hash, not a length: a regeneration that
        // happens to produce equal-size text must reset stale decisions
        // instead of replaying them against rewritten content.
        let watermark = CompactionWatermark()
        let original = ChatMessage(role: "user", content: "aaaa")
        watermark.recordDrop(at: 0, original: original)
        #expect(watermark.droppedCount == 1)

        let sameLengthEdit = [ChatMessage(role: "user", content: "bbbb")]
        watermark.validate(against: sameLengthEdit)
        #expect(watermark.droppedCount == 0)
    }

    @Test func identicalContentKeepsDecisions() {
        let watermark = CompactionWatermark()
        let original = ChatMessage(role: "user", content: "stable")
        watermark.recordDrop(at: 0, original: original)

        watermark.validate(against: [ChatMessage(role: "user", content: "stable")])
        #expect(watermark.droppedCount == 1)
    }

    /// Ornith research run (2026-09-06): the Web Researcher's schema had no
    /// file tool, so "Let me write the markdown file…" could never become a
    /// call, and the bare nudge told the model to emit that call anyway. The
    /// nudge names the tools that exist and says what to do when the needed
    /// one is absent. Fails before the change (the notice never named a tool).
    @MainActor @Test func announceOnlyNoticeClassifiesExposedLoadableAndWorkspaceBlockedTools() async throws {
        let surface = ScriptedLoopSurface(steps: [.announcedToolCall, .finalResponse])
        var hooks = surface.makeHooks()
        hooks.announcedToolCallRecovery = {
            AgentToolLoop.AnnouncedToolCallRecovery(
                exposed: ["web_search", "search_and_extract", "share_artifact"],
                loadable: ["get_current_time"],
                loaderName: "capabilities",
                workspaceBlocked: ["file_write", "file_read"]
            )
        }
        _ = try await AgentToolLoop.run(policy: chatPolicy(), state: AgentTaskState(), hooks: hooks)
        let notice = surface.builtNotices.flatMap { $0 }.first { $0.contains("described a tool call but did not actually emit one") }
        let text = try #require(notice)
        #expect(text.contains("call right now in this chat are: search_and_extract, share_artifact, web_search."))
        #expect(text.contains("not loaded yet; call capabilities with ids [\"tool/<name>\"] first, then emit the call: get_current_time."))
        #expect(text.contains("file_read, file_write need a workspace attached to THIS chat and there is none"))
        #expect(text.contains("attach a folder with Add folder in the chat input's + menu"))
        #expect(text.contains("(share_artifact can carry it)."))
        #expect(!text.contains("get_current_time need a workspace"))

        // Without a classification the notice is the bare nudge (no fabricated list).
        let bare = ScriptedLoopSurface(steps: [.announcedToolCall, .finalResponse])
        _ = try await AgentToolLoop.run(policy: chatPolicy(), state: AgentTaskState(), hooks: bare.makeHooks())
        let bareNotice = try #require(bare.builtNotices.flatMap { $0 }.first { $0.contains("described a tool call") })
        #expect(!bareNotice.contains("call right now in this chat"))
        #expect(!bareNotice.contains("need a workspace attached"))
        #expect(AgentToolLoop.announcedToolCallNotice(recovery: .init()) == AgentToolLoop.announcedToolCallNotice)

        // Nothing blocked, nothing loadable: only the exposed list and the generic tail.
        let onlyExposed = AgentToolLoop.announcedToolCallNotice(
            recovery: .init(exposed: ["web_search"]))
        #expect(onlyExposed.contains("call right now in this chat are: web_search."))
        #expect(!onlyExposed.contains("not loaded yet"))
        #expect(!onlyExposed.contains("need a workspace attached"))
        #expect(onlyExposed.contains("say plainly that you cannot do it in this chat"))
    }

}
