//
//  AgentSubagentRunner.swift
//  osaurus
//
//  Shared bounded runner for the text subagent KINDs: a context-isolated
//  `AgentToolLoop` on a chosen model that returns a compact digest only (the
//  orchestrator never sees the transcript). Serves `spawn` (optionally with a
//  curated child toolset — see `AgentSubagentToolset`). The host
//  (`SubagentSession`) owns the recursion guard, feed, permission, and
//  residency handoff; this owns only the loop + digest.
//
//  The model step STREAMS (`ChatEngine.streamResponses`) instead of buffering a
//  completion, which buys three things at once:
//    - live token progress for the subagent feed (`onProgress`),
//    - chunk-granular cancellation (user interrupt / deadline / parent task
//      cancel take effect mid-generation, not at iteration boundaries), and
//    - authoritative usage capture from typed response completion with an estimator fallback for remote providers.
//
//  A watchdog task races the stream so the silent phases (prefill, remote
//  first-token waits) are also interruptible; cancelling the consumer tears
//  the producer down through `AsyncThrowingStream.onTermination`, which
//  propagates into `ModelRuntime`'s generation cancel (and vmlx's
//  `finishSlot` GPU drain), so a cancelled run never leaves work on the GPU.
//

import Foundation

/// Why a subagent run stopped before finishing. Threaded out of the runner so
/// the kind can map each cause to honest user-facing copy instead of blaming
/// every cancellation on the time budget.
enum SubagentCancelCause: String, Sendable {
    /// The user pressed the subagent row's stop button (`InterruptToken`).
    case userInterrupt = "user_interrupt"
    /// The run hit its own `maxElapsedSeconds` wall-clock budget.
    case deadline
    /// The surrounding task (parent chat turn / HTTP request) was cancelled.
    case parentTask = "parent_task"
    /// The model/provider reported cancellation while the local caller was
    /// still active. Do not attribute this to the user, parent or deadline.
    case upstream
}

/// Aggregated model usage across every iteration of one subagent run.
struct AgentSubagentUsage: Sendable {
    /// Prompt tokens of the LAST model step (the largest composed prompt —
    /// what the run actually cost to re-prefill on its final iteration).
    var promptTokens: Int = 0
    /// Completion tokens summed across steps. Authoritative (completion event)
    /// when the runtime reports them, estimator fallback otherwise.
    var completionTokens: Int = 0
    /// The largest single step's completion tokens: what a per-step
    /// response ceiling has to leave room for.
    var maxStepCompletionTokens: Int = 0
    /// Decode speed of the last step that reported one (tok/s).
    var tokensPerSecond: Double?
    /// Input tokens the runtime reported, summed across steps: what the run
    /// was billed. Nil when any step reported none.
    var reportedInputTokens: Int? = 0
    /// The part of `reportedInputTokens` read from the provider's prompt
    /// cache. Nil when no step reported one.
    var cachedInputTokens: Int?
    /// Completion tokens of each step, in order.
    var stepCompletionTokens: [Int] = []
}

struct AgentSubagentRunResult: Sendable {
    var digest: String?
    var exit: AgentToolLoop.Exit
    var iterations: Int
    /// Set when `exit == .cancelled` (nil otherwise) so the kind can map an
    /// honest message per cause.
    var cancelCause: SubagentCancelCause?
    var usage: AgentSubagentUsage = AgentSubagentUsage()
}

/// Optional child toolset for a subagent run. When `nil`, the run is text-only
/// (every tool call is refused). When present, the child sees `specs` and the
/// runner dispatches allowed calls through an owned operation (the kind
/// enforces its own allowlist + error conversion inside the operation).
struct AgentSubagentToolset: Sendable {
    var specs: [Tool]
    var beginExecution: @Sendable (_ invocation: ServiceToolInvocation) -> OwnedSubagentOperation<String>

    init(
        specs: [Tool],
        beginExecution:
            @escaping @Sendable (ServiceToolInvocation) -> OwnedSubagentOperation<String>
    ) {
        self.specs = specs
        self.beginExecution = beginExecution
    }

    /// Compatibility initializer for private/injected dispatchers. The
    /// resulting task is still explicitly owned: cancellation requests abort
    /// and the runner drains it before the turn can finish.
    init(
        specs: [Tool],
        execute: @escaping @Sendable (ServiceToolInvocation) async -> String
    ) {
        self.init(
            specs: specs,
            beginExecution: { invocation in
                OwnedSubagentOperation {
                    await execute(invocation)
                }
            }
        )
    }

    func execute(_ invocation: ServiceToolInvocation) async -> String {
        let operation = beginExecution(invocation)
        do {
            return try await operation.value()
        } catch {
            return ToolEnvelope.fromError(error, tool: invocation.toolName)
        }
    }
}

/// Opt-in behaviors for one subagent run. All off by default.
struct AgentSubagentRunOptions: Sendable {
    /// Rewrites the history each model step sees (the stored transcript is
    /// untouched), e.g. to drop stale page views from older tool results.
    var historyShaper: (@Sendable ([ChatMessage]) -> [ChatMessage])?
    /// Treat visible text that only announces a tool call ("Let me click
    /// the button:") as the loop's recoverable `.announcedToolCall` instead
    /// of the final answer. Small models often stop right after announcing.
    var recoverAnnouncedToolCalls = false
    /// When the iteration cap is reached, append this notice and run one
    /// tool-free step so the run ends with a written account of where it
    /// got to. Its text becomes the result's digest.
    var wrapUpOnIterationCap: String?

    init(
        historyShaper: (@Sendable ([ChatMessage]) -> [ChatMessage])? = nil,
        recoverAnnouncedToolCalls: Bool = false,
        wrapUpOnIterationCap: String? = nil
    ) {
        self.historyShaper = historyShaper
        self.recoverAnnouncedToolCalls = recoverAnnouncedToolCalls
        self.wrapUpOnIterationCap = wrapUpOnIterationCap
    }
}

enum AgentSubagentRunner {
    /// Throttled live-progress callback: cumulative completion tokens for the
    /// current step and the last reported decode speed (nil until the runtime
    /// reports one).
    typealias Progress = @Sendable (_ completionTokens: Int, _ tokensPerSecond: Double?) -> Void
    /// One real model-channel delta in producer order. Reasoning is emitted
    /// only when the runtime supplied `reasoning_content`; visible content is
    /// never folded into or out of that channel.
    enum ChannelDelta: Sendable, Equatable {
        case reasoning(String)
        case content(String)
    }
    typealias ChannelObserver = @Sendable (ChannelDelta) -> Void
    /// Compatibility boundary for older private/injected producers.
    /// Production callers use the typed Responses engine below.
    typealias StreamProvider =
        @Sendable (ChatCompletionRequest) async throws -> AsyncThrowingStream<String, Error>
    typealias ResponsesStreamProvider =
        @Sendable (ResponsesInferenceRequest) async throws -> AsyncThrowingStream<ResponsesGenerationEvent, Error>

    /// Internal cancel signal carrying its cause. Thrown out of the stream
    /// consumption (or its watchdog) and converted to a `.cancelled` exit at
    /// the runner boundary — never escapes `run`.
    private struct RunCancelled: Error {
        let cause: SubagentCancelCause
    }

    /// What one streamed model step produced.
    private struct StepOutcome {
        var text = ""
        var reasoning = ""
        var toolCalls: [ServiceToolInvocation] = []
        /// Authoritative completion-token count from response completion, or
        /// a character-based estimate when the provider never reported one.
        var completionTokens = 0
        var tokensPerSecond: Double?
        /// Tokens the runtime actually prefilled for this step (rendered template, tool schemas, history), from the
        /// input-token or completion event. `nil` when the provider reported neither.
        var promptTokens: Int?
        var cachedInputTokens: Int?
        var providerOutputItems: [JSONValue] = []
        var anthropicThinkingBlocks: [JSONValue] = []
        var reasoningItemID: String?
        var reasoningEncrypted: String?
        var stopReason: String?
        var unclosedReasoning = false
    }

    /// Run a bounded subagent loop. The caller (kind) owns model resolution,
    /// permission, the residency handoff, and result mapping; this owns the
    /// loop, message bookkeeping, digest capture, and cancellation.
    static func run(
        modelName: String,
        seedMessages: [ChatMessage],
        maxTokens: Int?,
        admissionPositionLimit: Int? = nil,
        maxIterations: Int,
        deadline: Date,
        sessionId: String,
        temperature: Float? = nil,
        agentMaxTokens: Int? = nil,
        generationSettings: AgentGenerationSettings? = nil,
        enableThinking: Bool? = nil,
        reasoningEffort: String? = nil,
        speculativeDecoding: Bool? = nil,
        keepCacheInRAM: Bool? = nil,
        expertOffload: TrexExpertOffloadOverride? = nil,
        isAgentRequest: Bool = true,
        stopOnToolRejection: Bool = false,
        treatEmptyChoicesAsFinal: Bool = false,
        isInterrupted: @escaping @Sendable () -> Bool = { false },
        toolset: AgentSubagentToolset? = nil,
        endsRun: (@Sendable (ServiceToolInvocation, String) -> Bool)? = nil,
        options: AgentSubagentRunOptions = AgentSubagentRunOptions(),
        onProgress: Progress? = nil,
        onChannelDelta: ChannelObserver? = nil,
        streamProvider: StreamProvider? = nil,
        responsesStreamProvider: ResponsesStreamProvider? = nil
    ) async throws -> AgentSubagentRunResult {
        var messages = seedMessages
        var finalDigest: String?
        var offerTools = true
        var usage = AgentSubagentUsage()
        var iterationsSeen = 0
        var recordedCancelCause: SubagentCancelCause?
        // The target can tighten the launcher's output ceiling, never lift it.
        // Unlike the real ChatSession branch, this in-memory seam has no
        // DelegatedRunContract; preserve the same tighten-only semantics.
        let effectiveMaxTokens = maxTokens.map { min(agentMaxTokens ?? $0, $0) } ?? agentMaxTokens

        let contextWindow = await AgentLoopBudget.resolveContextWindow(
            modelId: modelName,
            agentContextLengthCap: generationSettings?.contextLengthCap)
        // Whether the child's model can view images. Gates both what
        // `file_read` stages (image vs OCR) and how the tool message is
        // encoded, so the two never disagree.
        let childAcceptsImages = await MainActor.run {
            ComputerUseTool.modelAcceptsImages(modelName)
        }
        let toolTokens: Int
        if let set = toolset {
            toolTokens = await MainActor.run { ToolRegistry.shared.totalEstimatedTokens(for: set.specs) }
        } else {
            toolTokens = 0
        }
        // History is trimmed to the priced ceiling, so tool results that grow
        // the transcript never carry a request past it.
        let budgetManager = AgentLoopBudget.makeBudgetManager(
            contextWindow: min(contextWindow, admissionPositionLimit ?? contextWindow),
            systemPromptChars: messages.first?.content?.count ?? 0,
            toolTokens: toolTokens,
            maxResponseTokens: effectiveMaxTokens
        )
        let watermark = CompactionWatermark()
        let engine = ChatEngine(
            source: .chatUI, activitySource: .agent, privacyReviewMode: Self.privacyReviewMode)
        // The wall-clock budget stands still while a person decides on an
        // approval card one of the child's tools raised, OR while waiting on
        // local GPU admission / residency handoff / media lanes (`queueWait`).
        let started = Date()
        let budget = deadline.timeIntervalSince(started)
        let clock = DeadlineClock()
        let approvalWait = clock.observer(chainingTo: ChatExecutionContext.approvalWaitObserver)
        let queueWait = clock.observer(chainingTo: ChatExecutionContext.queueWait?.notify)

        /// One probe for all three cancel sources, in specificity order: the
        /// subagent's own stop button first, then its wall-clock budget, then
        /// the surrounding task.
        @Sendable func cancelCause() -> SubagentCancelCause? {
            if isInterrupted() { return .userInterrupt }
            if clock.hasElapsed(budget, since: started) { return .deadline }
            if Task.isCancelled { return .parentTask }
            return nil
        }

        let hooks = AgentLoopHooks(
            isCancelled: {
                if let cause = cancelCause() {
                    recordedCancelCause = cause
                    return true
                }
                return false
            },
            buildMessages: { notices in
                for notice in notices {
                    messages.append(ChatMessage(role: "user", content: notice))
                }
                return AgentLoopBudget.composeIterationMessages(
                    ToolResultMediaBridge.collapsingOlderImages(options.historyShaper?(messages) ?? messages),
                    notices: [],
                    manager: budgetManager,
                    watermark: watermark
                )
            },
            modelStep: { effective, _ in
                iterationsSeen += 1
                var request = ResponsesInferenceRequest(
                    model: modelName,
                    input: effective,
                    generation: ResponsesGenerationOptions(
                        temperature: temperature,
                        maxOutputTokens: effectiveMaxTokens,
                        enableThinking: enableThinking,
                        reasoningEffort: reasoningEffort
                    ),
                    tools: offerTools ? toolset?.specs : nil,
                    sessionID: sessionId
                )
                // Target-agent defaults outrank the launcher's inherited
                // reasoning choices as a unit so a parent's `enableThinking`
                // cannot cross-contaminate a target agent's `reasoningEffort`
                // (or vice versa). Omitted target fields retain inheritance.
                if generationSettings?.hasReasoningOverride == true {
                    request.generation.enableThinking = nil
                    request.generation.reasoningEffort = nil
                }
                generationSettings?.apply(to: &request.generation)
                request.context.agentReasoningDefaults = AgentReasoningDefaults(settings: generationSettings)
                request.context.speculativeDecoding = generationSettings?.speculativeDecoding ?? speculativeDecoding
                request.context.keepCacheInRAM = generationSettings?.keepCacheInRAM ?? keepCacheInRAM
                request.context.expertOffload = generationSettings?.expertOffloadOverride ?? expertOffload
                request.context.admissionPositionLimit = admissionPositionLimit ?? contextWindow
                request.context.samplingParametersAreImplicit = true
                request.context.isAgentRequest = isAgentRequest
                // A child is user-visible work, but its cold load must not
                // evict an unrelated resident owned by HTTP/plugin traffic.
                // The runtime's background intent is atomic: same-model cache
                // hits and empty/flexible slots proceed, conflicting strict or
                // over-budget loads fail honestly before eviction.
                request.context.backgroundModelLoad = true
                request.context.preserveExistingResidencyOwner = true

                let stepStarted = Date()
                let stream: AsyncThrowingStream<ResponsesGenerationEvent, Error>
                if let responsesStreamProvider {
                    stream = try await responsesStreamProvider(request)
                } else if let streamProvider {
                    stream = ResponsesGenerationStream.compatibility(
                        try await streamProvider(request.chatCompletionsCompatibilityRequest())
                    )
                } else {
                    stream = try await engine.streamResponses(request: request)
                }
                let outcome = try await Self.consumeStream(
                    stream,
                    cancelCause: cancelCause,
                    onProgress: onProgress,
                    onChannelDelta: onChannelDelta
                )
                // A Stop can land after the producer's final delta but before
                // this model-step hook classifies the accumulated text. Never
                // promote that partial/terminal buffer to a successful digest.
                try Self.rejectTerminalCancellation(cancelCause)

                // Usage: prompt of the last step (largest composed prompt),
                // completions summed. Estimator fallback for providers that
                // never emit the stats sentinel.
                // Prefer the runtime's own count; the message estimator omits the rendered template and the
                // separately attached tool schemas (a 4-tool delegation reported 92 against 1,455 prefilled).
                usage.promptTokens =
                    outcome.promptTokens ?? ContextBudgetManager.estimateTokens(for: effective)
                var stepCompletion = outcome.completionTokens
                if stepCompletion == 0 {
                    stepCompletion =
                        TokenEstimator.estimate(outcome.text)
                        + TokenEstimator.estimate(outcome.reasoning)
                }
                usage.completionTokens += stepCompletion
                usage.maxStepCompletionTokens = max(usage.maxStepCompletionTokens, stepCompletion)
                usage.stepCompletionTokens.append(stepCompletion)
                if let reported = outcome.promptTokens, let total = usage.reportedInputTokens {
                    usage.reportedInputTokens = total + reported
                } else {
                    usage.reportedInputTokens = nil
                }
                if let cached = outcome.cachedInputTokens {
                    usage.cachedInputTokens = (usage.cachedInputTokens ?? 0) + cached
                }
                usage.tokensPerSecond =
                    resolvedTokensPerSecond(
                        reported: outcome.tokensPerSecond,
                        completionTokens: stepCompletion,
                        elapsed: Date().timeIntervalSince(stepStarted)
                    ) ?? usage.tokensPerSecond

                if outcome.stopReason == "length" { return .lengthExhausted }

                if !outcome.toolCalls.isEmpty {
                    // Frame the assistant tool_calls message exactly as the
                    // non-streamed path did, so the child transcript stays
                    // OpenAI-shaped for the next iteration.
                    let calls = outcome.toolCalls.map { inv -> ToolCall in
                        let raw = UUID().uuidString.replacingOccurrences(of: "-", with: "")
                        return ToolCall(
                            id: inv.toolCallId ?? "call_" + String(raw.prefix(24)),
                            type: "function",
                            function: ToolCallFunction(
                                name: inv.toolName,
                                arguments: inv.jsonArguments
                            ),
                            geminiThoughtSignature: inv.geminiThoughtSignature
                        )
                    }
                    messages.append(
                        ChatMessage(
                            role: "assistant",
                            content: outcome.text.isEmpty ? nil : outcome.text,
                            tool_calls: calls,
                            tool_call_id: nil,
                            reasoning_content: outcome.reasoning.isEmpty
                                ? nil
                                : outcome.reasoning,
                            reasoning_item_id: outcome.reasoningItemID,
                            reasoning_encrypted: outcome.reasoningEncrypted,
                            responses_output_items: outcome.providerOutputItems.isEmpty
                                ? nil : outcome.providerOutputItems,
                            anthropic_thinking_blocks: outcome.anthropicThinkingBlocks.isEmpty ? nil : outcome.anthropicThinkingBlocks
                        )
                    )
                    return .toolCalls(
                        zip(outcome.toolCalls, calls).map { inv, call in
                            ServiceToolInvocation(
                                toolName: inv.toolName,
                                jsonArguments: inv.jsonArguments,
                                toolCallId: call.id,
                                geminiThoughtSignature: inv.geminiThoughtSignature
                            )
                        }
                    )
                }

                if outcome.unclosedReasoning {
                    return outcome.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        ? .incompleteReasoning : .incompleteVisibleResponse
                }
                let text = outcome.text.trimmingCharacters(in: .whitespacesAndNewlines)
                if text.isEmpty {
                    return treatEmptyChoicesAsFinal ? .finalResponse : .emptyResponse
                }
                finalDigest = outcome.text
                if options.recoverAnnouncedToolCalls, offerTools, toolset != nil {
                    // On retry exhaustion the loop ends with `.finalResponse`
                    // and this text stays the digest.
                    let step = AgentLoopModelStep.classifyTerminal(
                        contentIsBlank: false,
                        thinkingIsBlank: outcome.reasoning.isEmpty,
                        stopReason: outcome.stopReason,
                        requiresVisibleFinalResponse: false,
                        toolsWereOffered: true,
                        content: text
                    )
                    switch step {
                    case .announcedToolCall, .continuationRequest: return step
                    default: break
                    }
                }
                return .finalResponse
            },
            onDedupedResult: { _, callId, held in
                // Only fires when a child tool call short-circuits (tool kinds);
                // text-only spawn never reaches here.
                messages.append(
                    ChatMessage(role: "tool", content: held, tool_calls: nil, tool_call_id: callId)
                )
            },
            executeTool: { invocation, callId in
                guard let toolset else {
                    // Text-only: every tool call is refused.
                    let envelope = ToolEnvelope.failure(
                        kind: .rejected,
                        message:
                            "Tool '\(invocation.toolName)' is not available inside this spawned run — "
                            + "it has no tools. Answer from the information you already have, and say "
                            + "plainly when the task needs a tool you don't have.",
                        tool: invocation.toolName,
                        retryable: false
                    )
                    messages.append(
                        ChatMessage(
                            role: "tool",
                            content: envelope,
                            tool_calls: nil,
                            tool_call_id: callId
                        )
                    )
                    return AgentLoopToolExecution(result: envelope, isError: true)
                }
                // Ephemeral child session id. The surrounding run inherits the
                // launcher `currentAgentId`; a configured target toolset may
                // temporarily bind its target id inside the individual
                // operation so registry policy follows the child's persona.
                let operation = ChatExecutionContext.$currentSessionId.withValue(sessionId) {
                    ChatExecutionContext.$currentModelName.withValue(modelName) {
                        ChatExecutionContext.$toolResultImagesEnabled.withValue(childAcceptsImages) {
                            ChatExecutionContext.$approvalWait.withValue(.init(notify: approvalWait)) {
                                ChatExecutionContext.$queueWait.withValue(.init(notify: queueWait)) {
                                    toolset.beginExecution(invocation)
                                }
                            }
                        }
                    }
                }
                let result: String
                do {
                    result = try await operation.value(
                        cancellationRequested: { cancelCause() != nil }
                    )
                } catch is CancellationError {
                    // `OwnedSubagentOperation.value` has already requested
                    // abort and drained the child operation. The loop hook is
                    // non-throwing, so record the sticky cause and return one
                    // honest tool envelope; the loop's next cancellation
                    // boundary produces the canonical `.cancelled` exit.
                    let cause = cancelCause() ?? .parentTask
                    recordedCancelCause = cause
                    result = ToolEnvelope.failure(
                        kind: .executionError,
                        message: "Spawned tool operation was cancelled (\(cause.rawValue)).",
                        tool: invocation.toolName,
                        retryable: false
                    )
                } catch {
                    result = ToolEnvelope.fromError(error, tool: invocation.toolName)
                }
                // Image tool results (file_read on a picture) reach a
                // vision-capable child as multimodal tool messages; the
                // live window is trimmed in `buildMessages`.
                messages.append(
                    ToolResultMediaBridge.toolMessage(
                        content: result,
                        toolCallId: callId,
                        attachments: ToolResultMediaBridge.attachments(
                            toolName: invocation.toolName,
                            result: result
                        ),
                        supportsImages: childAcceptsImages
                    )
                )
                return AgentLoopToolExecution(
                    result: result,
                    isError: ToolEnvelope.isError(result),
                    endRun: endsRun?(invocation, result) ?? false
                )
            }
        )

        // Per-run harness state, with dynamic-tool classification for the
        // same-name run advisory — subagents run MCP/plugin tools too. A
        // value snapshot because the registry is MainActor-bound and this
        // runner drives the loop nonisolated.
        let taskState = AgentTaskState()
        let dynamicToolNames = await MainActor.run {
            ToolRegistry.shared.dynamicToolNameSnapshot()
        }
        taskState.dynamicToolClassifier = { dynamicToolNames.contains($0) }

        do {
            let runResult = try await ChatExecutionContext.$queueWait.withValue(.init(notify: queueWait)) {
                try await AgentToolLoop.run(
                    policy: AgentLoopPolicy(
                        maxIterations: maxIterations,
                        stopOnToolRejection: stopOnToolRejection,
                        dedupeNoticeEnabled: false
                    ),
                    state: taskState,
                    hooks: hooks
                )
            }
            if runResult.exit == .iterationCapReached, let notice = options.wrapUpOnIterationCap,
                cancelCause() == nil
            {
                offerTools = false
                finalDigest = nil
                messages.append(ChatMessage(role: "user", content: notice))
                let input = try await hooks.buildMessages([])
                switch try await hooks.modelStep(input.messages, runResult.iterations + 1) {
                case .finalResponse: break
                default: finalDigest = nil
                }
                if let cause = cancelCause() {
                    return AgentSubagentRunResult(
                        digest: nil,
                        exit: .cancelled,
                        iterations: runResult.iterations,
                        cancelCause: cause,
                        usage: usage
                    )
                }
            }
            return AgentSubagentRunResult(
                digest: finalDigest,
                exit: runResult.exit,
                iterations: runResult.iterations,
                cancelCause: runResult.exit == .cancelled ? (recordedCancelCause ?? cancelCause()) : nil,
                usage: usage
            )
        } catch let cancelled as RunCancelled {
            // Mid-generation cancellation (chunk checkpoint or watchdog):
            // convert to the same `.cancelled` exit the boundary checks
            // produce, with the recorded cause.
            return AgentSubagentRunResult(
                digest: nil,
                exit: .cancelled,
                iterations: iterationsSeen,
                cancelCause: cancelled.cause,
                usage: usage
            )
        }
    }

    /// A workflow's `agent` step redacts every detection without asking, as its other model steps do
    /// (`InferenceNodeExecutor`, `AgenticNodeExecutor`): nobody watches a run, so a review either opened in whichever
    /// Mac chat window registered last or, with none open, blocked the step. A chat's own helpers keep their review.
    static var privacyReviewMode: PrivacyReviewMode {
        ChatExecutionContext.currentWorkflowRunId != nil ? .autoScrub : .interactive
    }

    /// Prefer a provider/runtime decode rate when it is genuinely populated.
    /// Remote providers that report token counts but omit throughput currently
    /// encode `0` in the terminal stats hint; treat that sentinel value as
    /// unavailable and fall back to measured end-to-end model-step throughput.
    /// This is deliberately conservative (the elapsed interval includes TTFT)
    /// but remains real telemetry rather than a synthetic sampler default.
    static func resolvedTokensPerSecond(
        reported: Double?,
        completionTokens: Int,
        elapsed: TimeInterval
    ) -> Double? {
        if let reported, reported.isFinite, reported > 0 {
            return reported
        }
        guard completionTokens > 0, elapsed.isFinite, elapsed > 0 else {
            return nil
        }
        return Double(completionTokens) / elapsed
    }

    // MARK: - Stream consumption

    /// Consume one model step's stream with chunk-granular cancellation and a
    /// watchdog covering the silent phases (prefill, remote first-token
    /// waits). Only a completed ordered call batch is executable; cache drain
    /// remains owned by the typed engine. A tripped cancel throws `RunCancelled`.
    private static func consumeStream(
        _ stream: AsyncThrowingStream<ResponsesGenerationEvent, Error>,
        cancelCause: @escaping @Sendable () -> SubagentCancelCause?,
        onProgress: Progress?,
        onChannelDelta: ChannelObserver?
    ) async throws -> StepOutcome {
        try await withThrowingTaskGroup(of: StepOutcome?.self) { group in
            group.addTask {
                var outcome = StepOutcome()
                // Cheap running counters so per-chunk progress stays O(1):
                // estimate = chars/4 until the authoritative completion event
                // arrives (local runtimes emit it; remote providers may not).
                var visibleChars = 0
                var sawStats = false
                var lastProgressEmit = Date.distantPast
                responseLoop: for try await event in stream {
                    if let cause = cancelCause() { throw RunCancelled(cause: cause) }
                    switch event {
                    case .inputTokenCount(let count):
                        outcome.promptTokens = count
                        continue
                    case .responseCompleted(let completion):
                        if case .cancelled = completion.status {
                            throw RunCancelled(cause: cancelCause() ?? .upstream)
                        }
                        if let count = completion.tokenCount {
                            sawStats = true
                            outcome.completionTokens = count
                        }
                        outcome.tokensPerSecond = completion.tokensPerSecond
                        outcome.promptTokens = completion.inputTokenCount ?? outcome.promptTokens
                        outcome.cachedInputTokens = completion.cachedInputTokenCount
                        outcome.stopReason = completion.stopReason
                        outcome.unclosedReasoning = completion.unclosedReasoning
                        outcome.toolCalls = completion.dispatchableFunctionCalls.map {
                            ServiceToolInvocation(
                                toolName: $0.name,
                                jsonArguments: $0.arguments,
                                toolCallId: $0.callID,
                                geminiThoughtSignature: $0.geminiThoughtSignature
                            )
                        }
                        onProgress?(outcome.completionTokens, outcome.tokensPerSecond)
                        if !outcome.toolCalls.isEmpty { break responseLoop }
                        continue
                    case .anthropicThinkingBlock(let block):
                        outcome.anthropicThinkingBlocks.append(block)
                        continue
                    case .providerOutputItem(let item):
                        outcome.providerOutputItems.append(item)
                        continue
                    case .reasoningItem(let item):
                        outcome.reasoningItemID = item.id
                        outcome.reasoningEncrypted = item.encryptedContent
                        continue
                    case .reasoningDelta(let text):
                        outcome.reasoning += text
                        visibleChars += text.count
                        onChannelDelta?(.reasoning(text))
                    case .outputTextDelta(let text):
                        outcome.text += text
                        visibleChars += text.count
                        if !text.isEmpty { onChannelDelta?(.content(text)) }
                    case .drainFailed(let message):
                        throw NSError(
                            domain: "OsaurusResponseDrain",
                            code: 1,
                            userInfo: [NSLocalizedDescriptionKey: message]
                        )
                    default:
                        continue
                    }
                    if !sawStats {
                        outcome.completionTokens = visibleChars / TokenEstimator.charsPerToken
                    }
                    if let onProgress, Date().timeIntervalSince(lastProgressEmit) >= 0.25 {
                        lastProgressEmit = Date()
                        onProgress(outcome.completionTokens, outcome.tokensPerSecond)
                    }
                }
                // The producer can FINISH (rather than throw) when its own
                // task is cancelled. Re-probe after every clean stream end:
                // buffered text/tool fragments are not proof the model
                // reached a valid terminal boundary, so Stop always wins.
                try Self.rejectTerminalCancellation(cancelCause)
                return outcome
            }
            group.addTask {
                // Watchdog: fires the cancel even when no deltas arrive
                // (prefill, remote waits). Never returns normally.
                while true {
                    if let cause = cancelCause() { throw RunCancelled(cause: cause) }
                    try await Task.sleep(nanoseconds: 200_000_000)
                }
            }
            do {
                // First finisher wins: the consumer is the only child that can
                // return a value; a watchdog trip (or consumer throw) lands
                // here as the thrown error.
                guard let first = try await group.next(), let outcome = first else {
                    throw RunCancelled(cause: cancelCause() ?? .parentTask)
                }
                group.cancelAll()
                return outcome
            } catch {
                group.cancelAll()
                throw error
            }
        }
    }

    /// The shared post-stream cancellation boundary. Internal for a
    /// deterministic regression test: a stream that buffered visible text
    /// before Stop must still exit as cancelled, never as a final answer.
    static func rejectTerminalCancellation(
        _ cancelCause: @escaping @Sendable () -> SubagentCancelCause?
    ) throws {
        if let cause = cancelCause() {
            throw RunCancelled(cause: cause)
        }
    }
}
