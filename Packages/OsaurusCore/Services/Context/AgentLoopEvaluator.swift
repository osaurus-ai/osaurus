//
//  AgentLoopEvaluator.swift
//  osaurus
//
//  Public facade that drives the canonical `AgentToolLoop` for the
//  OsaurusEvals `agent_loop` domain. Unlike `CapabilityClaimsEvaluator`
//  (which probes capability *claims* with `executionMode: .none`), this
//  evaluator seeds a real host-folder workspace, composes with
//  `executionMode: .hostFolder(...)`, and drives the SAME loop driver the
//  chat/HTTP/plugin surfaces use — `AgentTaskState` dedupe, next-step
//  bias, iteration budget notices, and budget-managed compaction included
//  — so eval cases exercise the production harness end to end.
//

import Foundation
import MLXLMCommon

// MARK: - Public transcript

/// Decode-friendly record of one agent-loop eval run.
public struct AgentLoopTranscript: Sendable, Codable {
    /// Structured observation extracted from one `run_workflow` delegation
    /// (success or failure). Several delegations issued in one model step
    /// form one wave; evals group `ToolInvocation`s by `step` to score the
    /// fan-out, and read these rows to prove which agent ran, which model
    /// answered, and what it returned — without retaining arbitrarily large
    /// tool output.
    public struct SpawnCallObservation: Sendable, Codable, Equatable {
        /// `workflow` argument as the model wrote it (an agent name, or
        /// `Name@Workspace` for a teammate's shared agent).
        public let target: String?
        /// `input.continue` when the call resumed an earlier session.
        public let continuedSessionId: String?
        public let ok: Bool
        public let model: String?
        public let summary: String?
        public let sessionId: String?
        public let needsInput: Bool?
        /// Failure envelope kind (`execution_error`, `unavailable`, …), or the
        /// run status of a result that did not complete, when `ok` is false.
        public let failureKind: String?
        /// The `agent` the step's output names.
        public let resolvedAgentName: String?

        public init(
            target: String?,
            continuedSessionId: String? = nil,
            ok: Bool,
            model: String? = nil,
            summary: String? = nil,
            sessionId: String? = nil,
            needsInput: Bool? = nil,
            failureKind: String? = nil,
            resolvedAgentName: String? = nil
        ) {
            self.target = target
            self.continuedSessionId = continuedSessionId
            self.ok = ok
            self.model = model
            self.summary = summary
            self.sessionId = sessionId
            self.needsInput = needsInput
            self.failureKind = failureKind
            self.resolvedAgentName = resolvedAgentName
        }

        /// True when `expected` names this row's agent by the `workflow`
        /// argument or the output's agent name (case-insensitive).
        public func addresses(_ expected: String) -> Bool {
            let want = expected.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return [target, resolvedAgentName]
                .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
                .contains(want)
        }
    }

    /// One processed tool call, in model order across all iterations.
    public struct ToolInvocation: Sendable, Codable {
        public let name: String
        public let arguments: String
        /// First 300 chars of the result envelope — forensics, not scoring.
        public let resultPreview: String
        /// True when the loop's dedupe replayed a held result instead of
        /// re-executing (the duplicate-call-avoidance signal).
        public let wasDeduped: Bool
        /// True when the result was an error envelope — drives the opt-in
        /// `noToolErrors` scoring assertion without parsing previews.
        public let wasError: Bool
        /// 1-based model step that issued this call. Calls sharing a step
        /// were emitted in one model message — one delegation wave.
        public let step: Int
        /// Parsed for every `run_workflow` result (success or failure).
        public let spawnCall: SpawnCallObservation?
        /// Complete child digest, extracted before the forensic preview is truncated.
        public let spawnSummary: String?
        /// Length of the full result the model read, for context-cost reports.
        public let resultCharacters: Int?

        public init(
            name: String,
            arguments: String,
            resultPreview: String,
            wasDeduped: Bool,
            wasError: Bool = false,
            step: Int = 0,
            spawnCall: SpawnCallObservation? = nil,
            spawnSummary: String? = nil,
            resultCharacters: Int? = nil
        ) {
            self.name = name
            self.arguments = arguments
            self.resultPreview = resultPreview
            self.wasDeduped = wasDeduped
            self.wasError = wasError
            self.step = step
            self.spawnCall = spawnCall
            self.spawnSummary = spawnSummary
            self.resultCharacters = resultCharacters
        }
    }

    /// Bounded, per-model-step forensic state. This intentionally records
    /// channel sizes and short previews rather than an unbounded raw stream,
    /// while retaining enough evidence to distinguish visible inline output,
    /// reasoning exhaustion, and an unfinished tool envelope.
    public struct StepDiagnostic: Sendable, Codable, Equatable {
        public let step: Int
        public let stopReason: String?
        public let contentCharacterCount: Int
        public let reasoningCharacterCount: Int
        public let contentPreview: String?
        public let reasoningPreview: String?
        public let sawToolCallProgress: Bool
        public let pendingToolName: String?
        public let toolArgumentCharacters: Int
        /// Runtime-reported generated tokens for this step when available.
        public let completionTokens: Int?
        /// Runtime-reported decode throughput for this step. This is never
        /// estimated from wall time or character counts: nil means the runtime
        /// did not publish authoritative completion info before the step ended.
        public let decodeTokensPerSecond: Double?
        /// Non-optional provenance for `decodeTokensPerSecond`. Tool-call steps
        /// commonly dispatch as soon as the parsed call commits, before vMLX
        /// emits `.info`; those steps are recorded as explicitly unavailable
        /// instead of fabricating `0 tok/s` or silently leaving no attribution.
        public let decodeThroughputAttribution: String
        /// Explicit request value. nil means dispatch policy/bundle defaults
        /// resolved the effective rail downstream.
        public let requestedEnableThinking: Bool?
        /// Honest request-resolution state without inventing a downstream
        /// bundle default when the evaluator did not explicitly override it.
        public let thinkingState: String?
        /// Native-MTP evidence for this step, from the runtime's completion
        /// stats. All nil = native MTP did not produce this step's tokens
        /// (not requested, or gate-excluded) — the same meaning as vmlx's
        /// `nativeMTPStats == nil`. Never inferred from settings.
        public let mtpDepth: Int?
        public let mtpActiveDepth: Int?
        public let mtpVerifyCalls: Int?
        public let mtpAcceptedDraftTokens: Int?
        public let mtpBonusTokens: Int?
        public let mtpRejectedTokens: Int?
        public let mtpARFallbackTokens: Int?
        public let mtpAdaptiveDownshifts: Int?
        public let mtpAdaptiveFallbackReason: String?

        public init(
            step: Int,
            stopReason: String?,
            contentCharacterCount: Int,
            reasoningCharacterCount: Int,
            contentPreview: String?,
            reasoningPreview: String?,
            sawToolCallProgress: Bool,
            pendingToolName: String?,
            toolArgumentCharacters: Int,
            completionTokens: Int? = nil,
            decodeTokensPerSecond: Double? = nil,
            decodeThroughputAttribution: String? = nil,
            requestedEnableThinking: Bool?,
            mtpDepth: Int? = nil,
            mtpActiveDepth: Int? = nil,
            mtpVerifyCalls: Int? = nil,
            mtpAcceptedDraftTokens: Int? = nil,
            mtpBonusTokens: Int? = nil,
            mtpRejectedTokens: Int? = nil,
            mtpARFallbackTokens: Int? = nil,
            mtpAdaptiveDownshifts: Int? = nil,
            mtpAdaptiveFallbackReason: String? = nil
        ) {
            self.step = step
            self.stopReason = stopReason
            self.contentCharacterCount = contentCharacterCount
            self.reasoningCharacterCount = reasoningCharacterCount
            self.contentPreview = contentPreview
            self.reasoningPreview = reasoningPreview
            self.sawToolCallProgress = sawToolCallProgress
            self.pendingToolName = pendingToolName
            self.toolArgumentCharacters = toolArgumentCharacters
            self.completionTokens = completionTokens
            self.decodeTokensPerSecond = decodeTokensPerSecond
            self.decodeThroughputAttribution = decodeThroughputAttribution
                ?? (decodeTokensPerSecond != nil
                    ? "measured_vmlx_info"
                    : "unavailable_no_vmlx_info")
            self.requestedEnableThinking = requestedEnableThinking
            self.thinkingState = requestedEnableThinking.map {
                $0 ? "explicitEnabled" : "explicitDisabled"
            } ?? "runtimeDefault"
            self.mtpDepth = mtpDepth
            self.mtpActiveDepth = mtpActiveDepth
            self.mtpVerifyCalls = mtpVerifyCalls
            self.mtpAcceptedDraftTokens = mtpAcceptedDraftTokens
            self.mtpBonusTokens = mtpBonusTokens
            self.mtpRejectedTokens = mtpRejectedTokens
            self.mtpARFallbackTokens = mtpARFallbackTokens
            self.mtpAdaptiveDownshifts = mtpAdaptiveDownshifts
            self.mtpAdaptiveFallbackReason = mtpAdaptiveFallbackReason
        }

        private enum CodingKeys: String, CodingKey {
            case step
            case stopReason
            case contentCharacterCount
            case reasoningCharacterCount
            case contentPreview
            case reasoningPreview
            case sawToolCallProgress
            case pendingToolName
            case toolArgumentCharacters
            case completionTokens
            case decodeTokensPerSecond
            case decodeThroughputAttribution
            case requestedEnableThinking
            case thinkingState
            case mtpDepth
            case mtpActiveDepth
            case mtpVerifyCalls
            case mtpAcceptedDraftTokens
            case mtpBonusTokens
            case mtpRejectedTokens
            case mtpARFallbackTokens
            case mtpAdaptiveDownshifts
            case mtpAdaptiveFallbackReason
        }

        public init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            step = try container.decode(Int.self, forKey: .step)
            stopReason = try container.decodeIfPresent(String.self, forKey: .stopReason)
            contentCharacterCount = try container.decode(Int.self, forKey: .contentCharacterCount)
            reasoningCharacterCount = try container.decode(
                Int.self,
                forKey: .reasoningCharacterCount
            )
            contentPreview = try container.decodeIfPresent(String.self, forKey: .contentPreview)
            reasoningPreview = try container.decodeIfPresent(String.self, forKey: .reasoningPreview)
            sawToolCallProgress = try container.decode(Bool.self, forKey: .sawToolCallProgress)
            pendingToolName = try container.decodeIfPresent(String.self, forKey: .pendingToolName)
            toolArgumentCharacters = try container.decode(Int.self, forKey: .toolArgumentCharacters)
            completionTokens = try container.decodeIfPresent(Int.self, forKey: .completionTokens)
            decodeTokensPerSecond = try container.decodeIfPresent(
                Double.self,
                forKey: .decodeTokensPerSecond
            )
            decodeThroughputAttribution = try container.decodeIfPresent(
                String.self,
                forKey: .decodeThroughputAttribution
            ) ?? (decodeTokensPerSecond != nil
                ? "measured_vmlx_info"
                : "unavailable_legacy_transcript")
            requestedEnableThinking = try container.decodeIfPresent(
                Bool.self,
                forKey: .requestedEnableThinking
            )
            thinkingState = try container.decodeIfPresent(String.self, forKey: .thinkingState)
                ?? requestedEnableThinking.map {
                    $0 ? "explicitEnabled" : "explicitDisabled"
                } ?? "runtimeDefault"
            mtpDepth = try container.decodeIfPresent(Int.self, forKey: .mtpDepth)
            mtpActiveDepth = try container.decodeIfPresent(Int.self, forKey: .mtpActiveDepth)
            mtpVerifyCalls = try container.decodeIfPresent(Int.self, forKey: .mtpVerifyCalls)
            mtpAcceptedDraftTokens = try container.decodeIfPresent(
                Int.self, forKey: .mtpAcceptedDraftTokens)
            mtpBonusTokens = try container.decodeIfPresent(Int.self, forKey: .mtpBonusTokens)
            mtpRejectedTokens = try container.decodeIfPresent(Int.self, forKey: .mtpRejectedTokens)
            mtpARFallbackTokens = try container.decodeIfPresent(
                Int.self, forKey: .mtpARFallbackTokens)
            mtpAdaptiveDownshifts = try container.decodeIfPresent(
                Int.self, forKey: .mtpAdaptiveDownshifts)
            mtpAdaptiveFallbackReason = try container.decodeIfPresent(
                String.self, forKey: .mtpAdaptiveFallbackReason)
        }
    }

    /// The tool a launcher delegates to another agent with.
    public static let delegationToolName = RunWorkflowTool.toolName

    /// The agent step's output in a completed `run_workflow` result.
    private static func delegationOutput(_ envelope: String) -> [String: Any]? {
        guard ToolEnvelope.isSuccess(envelope),
            let result = ToolEnvelope.resultPayload(envelope) as? [String: Any],
            result["status"] as? String == WorkflowCallResult.Status.completed.rawValue
        else { return nil }
        return result["output"] as? [String: Any]
    }

    /// Extract an exact successful single-child digest for behavioral scoring.
    public static func spawnSummary(from envelope: String, tool: String) -> String? {
        guard tool == RunWorkflowTool.toolName else { return nil }
        return delegationOutput(envelope)?["text"] as? String
    }

    /// Parse one `run_workflow` delegation (arguments + result envelope)
    /// into a structured row. Failures keep their envelope kind and message
    /// so evals can inspect a settled-but-failed sibling instead of losing
    /// it behind the outer error.
    public static func spawnCallObservation(
        tool: String,
        arguments: String,
        result: String
    ) -> SpawnCallObservation? {
        guard tool == RunWorkflowTool.toolName else { return nil }
        let args =
            (arguments.data(using: .utf8)).flatMap {
                try? JSONSerialization.jsonObject(with: $0) as? [String: Any]
            } ?? [:]
        let input = args["input"] as? [String: Any]
        let target = (args["workflow"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let continued = (input?[AgentWrapperCatalog.continueInput] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let envelope =
            (result.data(using: .utf8)).flatMap {
                try? JSONSerialization.jsonObject(with: $0) as? [String: Any]
            } ?? [:]
        if ToolEnvelope.isSuccess(result) {
            let output = delegationOutput(result)
            return SpawnCallObservation(
                target: target?.isEmpty == false ? target : nil,
                continuedSessionId: continued?.isEmpty == false ? continued : nil,
                ok: output != nil,
                model: output?["model"] as? String,
                summary: output?["text"] as? String,
                sessionId: output?["session_id"] as? String,
                needsInput: output?["needs_input"] as? Bool,
                failureKind: output == nil
                    ? (ToolEnvelope.resultPayload(result) as? [String: Any])?["status"] as? String : nil,
                resolvedAgentName: output?["agent"] as? String
            )
        }
        return SpawnCallObservation(
            target: target?.isEmpty == false ? target : nil,
            continuedSessionId: continued?.isEmpty == false ? continued : nil,
            ok: false,
            summary: envelope["message"] as? String,
            failureKind: envelope["kind"] as? String
        )
    }

    public let toolCalls: [ToolInvocation]
    /// The model's final assistant text (what rubric grading reads).
    public let finalText: String
    /// Iterations charged against the loop budget.
    public let iterations: Int
    /// `AgentToolLoop.Exit` as a string: `finalResponse`,
    /// `iterationCapReached`, `toolRejected`, `cancelled`,
    /// `clarifyRequested` (clarify intercept), `endedBySurface`.
    public let exit: String
    /// `AgentToolLoop.ExitOrigin` as a string — WHICH branch produced
    /// `exit`. `finalResponse` is returned from six distinct sites, three of
    /// which are give-up paths after a bounded recovery was exhausted, so
    /// `exit` alone cannot tell an answer from a surrender. Diagnostic only.
    public let exitOrigin: String
    /// Bounded-recovery attempts spent over the whole run (empty-turn,
    /// announce-only, continuation-request, repetition-loop,
    /// incomplete-reasoning). All are uncharged against the iteration
    /// budget, so they otherwise leave no trace.
    public let recoveryRetryTotal: Int
    /// First-turn system prompt (post-compose) for forensics.
    public let systemPrompt: String
    /// Names of the tool schemas sent to the model on the first
    /// iteration — forensics for "did the model even see this tool".
    public let toolSchemaNames: [String]
    /// Wall-clock milliseconds spent INSIDE the agent loop (model steps +
    /// tool execution), excluding workspace setup and any judge calls —
    /// the latency the runner should report.
    public let loopDurationMs: Double
    /// Driver-staged transient notices observed across all iterations
    /// (budget warnings, dedupe notices, next-step nudges) in stage order.
    /// Lets cases assert a nudge actually FIRED, not just that the model
    /// behaved.
    public let notices: [String]
    /// One bounded diagnostic per model step, including failed/truncated
    /// generations that never committed a tool invocation.
    public let stepDiagnostics: [StepDiagnostic]
    /// True when the sticky watermark recorded at least one summarize/drop
    /// decision — i.e. history compaction actually occurred during the run
    /// (the compaction-stress assertion).
    public let compacted: Bool
    /// Non-nil when the loop aborted (engine threw, model unroutable).
    public let error: String?
    /// Token-weighted mean decode speed (tokens/sec) across every
    /// streaming model step, from the runtime's authoritative
    /// `StreamingStatsHint`. `nil` for non-streaming or remote runs that
    /// never surfaced a stats hint. The headline "how fast does this
    /// model generate on this Mac" number the optimization loop tracks.
    public let decodeTokensPerSecond: Double?
    /// First measured prompt-processing (prefill) speed (tokens/sec), from
    /// the stats hint's `prefill=` flag. Not strictly the first model step:
    /// an early step that ends in a tool call throws before emitting its
    /// end-of-step stats, so the first reading often lands on a later step.
    /// Drives TTFT on long contexts; KV-prefix reuse shows up as a higher
    /// value once the prefix is warm.
    public let prefillTokensPerSecond: Double?
    /// Time-to-first-token for the first model step, in milliseconds —
    /// wall clock from request dispatch to the first streamed delta.
    /// `nil` for non-streaming runs.
    public let ttftMs: Double?
    /// Wall-clock milliseconds from loop dispatch until the model's first
    /// tool action. nil for text-only runs.
    public let firstActionMs: Double?
    /// Total generated tokens across all model steps (sum of per-step
    /// stats-hint counts). Pairs with `loopDurationMs` for a run-level
    /// throughput sanity check.
    public let completionTokens: Int?
    /// Estimated INPUT (prompt + tool-schema) tokens summed across every
    /// model step — the context-cost signal the optimization loop drives
    /// down. Estimated deterministically at compose time (the exact
    /// messages + frozen tool schema each step), so it is provider-
    /// independent and reproducible: it does not depend on a runtime stats
    /// hint and so is populated for remote frontier runs too. `nil` when no
    /// model step ran.
    public let promptTokensTotal: Int?
    /// Largest single-step input estimate — the context-window high-water
    /// mark for the run (what has to fit the budget at the worst moment).
    public let peakContextTokens: Int?
    /// Number of model steps (loop iterations that called the model).
    public let modelSteps: Int?
    /// Per-contributor context-cost attribution (system-prompt sections,
    /// per-tool schema cost, memory, first/peak/cumulative step inputs,
    /// end-of-run history composition). Built from the SAME composed
    /// context the loop sent, so it reconciles with `promptTokensTotal` /
    /// `peakContextTokens` above. nil on aborted runs that never composed.
    public let contextAttribution: ContextAttribution?
    /// Input tokens the provider billed, summed across model steps; unlike
    /// `promptTokensTotal` this is reported, not estimated. nil when any
    /// step's response carried no usage.
    public let providerInputTokens: Int?
    /// The part of `providerInputTokens` the provider read from its prompt
    /// cache. nil when no step reported one.
    public let providerCachedInputTokens: Int?
    /// The final text of each turn before the last, in order, when the run
    /// had scripted follow-up messages. nil for a one-turn run.
    public let earlierReplies: [String]?
    /// Model requests sent again because the provider throttled or dropped
    /// them (`OSAURUS_EVAL_PROVIDER_RETRIES`). nil when there were none.
    public let providerRetries: Int?

    public init(
        toolCalls: [ToolInvocation],
        finalText: String,
        iterations: Int,
        exit: String,
        exitOrigin: String = "unrecorded",
        recoveryRetryTotal: Int = 0,
        systemPrompt: String,
        toolSchemaNames: [String],
        loopDurationMs: Double = 0,
        notices: [String] = [],
        stepDiagnostics: [StepDiagnostic] = [],
        compacted: Bool = false,
        error: String?,
        decodeTokensPerSecond: Double? = nil,
        prefillTokensPerSecond: Double? = nil,
        ttftMs: Double? = nil,
        firstActionMs: Double? = nil,
        completionTokens: Int? = nil,
        promptTokensTotal: Int? = nil,
        peakContextTokens: Int? = nil,
        modelSteps: Int? = nil,
        contextAttribution: ContextAttribution? = nil,
        providerInputTokens: Int? = nil,
        providerCachedInputTokens: Int? = nil,
        earlierReplies: [String]? = nil,
        providerRetries: Int? = nil
    ) {
        self.earlierReplies = earlierReplies
        self.providerRetries = providerRetries
        self.providerInputTokens = providerInputTokens
        self.providerCachedInputTokens = providerCachedInputTokens
        self.toolCalls = toolCalls
        self.finalText = finalText
        self.iterations = iterations
        self.exit = exit
        self.exitOrigin = exitOrigin
        self.recoveryRetryTotal = recoveryRetryTotal
        self.systemPrompt = systemPrompt
        self.toolSchemaNames = toolSchemaNames
        self.loopDurationMs = loopDurationMs
        self.notices = notices
        self.stepDiagnostics = stepDiagnostics
        self.compacted = compacted
        self.error = error
        self.decodeTokensPerSecond = decodeTokensPerSecond
        self.prefillTokensPerSecond = prefillTokensPerSecond
        self.ttftMs = ttftMs
        self.firstActionMs = firstActionMs
        self.completionTokens = completionTokens
        self.promptTokensTotal = promptTokensTotal
        self.peakContextTokens = peakContextTokens
        self.modelSteps = modelSteps
        self.contextAttribution = contextAttribution
    }
}

extension AgentLoopEvaluator {
    /// Seconds to wait before sending a model request again, for an error
    /// that is the provider's (a throttle, an outage, a dropped connection)
    /// and nil for any other. The wait doubles with each attempt already
    /// made, up to a minute: a provider that says "retry in 2 s" while it is
    /// still busy says it again.
    static func providerRetryDelay(_ error: Error, attempt: Int = 0) -> TimeInterval? {
        guard let base = providerRetryBaseDelay(error) else { return nil }
        return min(base * pow(2, Double(max(0, min(attempt, 6)))), 60)
    }

    private static func providerRetryBaseDelay(_ error: Error) -> TimeInterval? {
        switch error as? RemoteProviderServiceError {
        case .rateLimited(let retryAfter, _)?:
            return min(max(retryAfter ?? 5, 2), 60)
        case .requestFailed(let message)?, .requestFailedWithDiagnostics(let message, _)?, .streamingError(let message)?:
            // A gateway that has no model to hand the request to, or lost it
            // part way: `HTTP 502: The model is currently unavailable`.
            if ["HTTP 500", "HTTP 502", "HTTP 504"].contains(where: message.hasPrefix) { return 30 }
            if message.contains("error decoding response body") { return 5 }
            return nil
        default:
            break
        }
        let code: URLError.Code?
        if let urlError = error as? URLError {
            code = urlError.code
        } else {
            let ns = error as NSError
            code = ns.domain == NSURLErrorDomain ? URLError.Code(rawValue: ns.code) : nil
        }
        guard let code else { return nil }
        switch code {
        case .timedOut, .networkConnectionLost, .cannotConnectToHost, .notConnectedToInternet, .dnsLookupFailed,
            .secureConnectionFailed:
            return 5
        default:
            return nil
        }
    }
}

// MARK: - Sandbox mode

/// How an `agent_loop` eval composes when the case runs against the
/// live Linux-VM sandbox. `nil` (the default) keeps the host-folder path.
public enum AgentLoopSandboxMode: Sendable, Equatable {
    /// Pure sandbox: the five public workspace tools route to the VM; no
    /// host folder is registered or bridged.
    case pure
}

/// Count-only progress for long local agent-loop model steps. The live DSV4
/// release lane proved that a reasoning-heavy step can actively decode for
/// minutes while the case-level CLI line remains unchanged. Keep the stream
/// observable without logging reasoning text, tool arguments, or user content.
struct AgentLoopStepProgressTracker: Sendable {
    enum Channel: String, Sendable {
        case content
        case reasoning
        case toolEnvelope = "tool_envelope"
    }

    let step: Int
    let startedAt: Date
    let reportInterval: TimeInterval
    private(set) var deltaCount = 0
    private(set) var contentCharacters = 0
    private(set) var reasoningCharacters = 0
    private(set) var toolEnvelopeCharacters = 0
    private var lastReportAt: Date?

    init(step: Int, startedAt: Date, reportInterval: TimeInterval = 30) {
        self.step = step
        self.startedAt = startedAt
        self.reportInterval = reportInterval
    }

    static func startMessage(step: Int) -> String {
        "[evals][agent-loop] step=\(step) phase=model_start"
    }

    /// Accounting and prefill progress precede generation. Only text,
    /// reasoning, or generated tool-envelope bytes establish first output.
    static func isGeneratedOutput(_ delta: String) -> Bool {
        guard StreamingToolHint.isSentinel(delta) else { return !delta.isEmpty }
        let payload = StreamingReasoningHint.decode(delta)
            ?? StreamingToolHint.decode(delta)
            ?? StreamingToolHint.decodeArgs(delta)
            ?? StreamingToolCallProgressHint.decode(delta)
        return payload.map { !$0.isEmpty } ?? false
    }

    mutating func observe(
        channel: Channel,
        characterCount: Int,
        at now: Date
    ) -> String? {
        deltaCount += 1
        switch channel {
        case .content:
            contentCharacters += max(0, characterCount)
        case .reasoning:
            reasoningCharacters += max(0, characterCount)
        case .toolEnvelope:
            toolEnvelopeCharacters += max(0, characterCount)
        }

        let shouldReport = lastReportAt.map {
            now.timeIntervalSince($0) >= reportInterval
        } ?? true
        guard shouldReport else { return nil }
        lastReportAt = now
        let elapsed = max(0, now.timeIntervalSince(startedAt))
        return String(
            format:
                "[evals][agent-loop] step=%d phase=decode elapsed=%.1fs channel=%@ deltas=%d contentChars=%d reasoningChars=%d toolChars=%d",
            locale: Locale(identifier: "en_US_POSIX"),
            step,
            elapsed,
            channel.rawValue,
            deltaCount,
            contentCharacters,
            reasoningCharacters,
            toolEnvelopeCharacters
        )
    }

    static func terminalMessage(
        step: Int,
        stopReason: String?,
        contentCharacters: Int,
        reasoningCharacters: Int,
        toolEnvelopeCharacters: Int,
        decodeTokensPerSecond: Double?,
        throughputAttribution: String
    ) -> String {
        let throughput = decodeTokensPerSecond.map {
            String(
                format: "%.4f_tok_s(%@)",
                locale: Locale(identifier: "en_US_POSIX"),
                $0,
                throughputAttribution
            )
        } ?? "unavailable(\(throughputAttribution))"
        return "[evals][agent-loop] step=\(step) phase=terminal "
            + "stop=\(stopReason ?? "unknown") contentChars=\(contentCharacters) "
            + "reasoningChars=\(reasoningCharacters) toolChars=\(toolEnvelopeCharacters) "
            + "decodeThroughput=\(throughput)"
    }
}

// MARK: - Evaluator

/// Entry point for the `agent_loop` behaviour evals. Main-actor-bound
/// because prompt composition, the tool registry, and folder tool
/// registration are.
@MainActor
public enum AgentLoopEvaluator {
    /// A headless run has no chat window, but remains eligible for the
    /// ordinary local-parent handoff/restore ownership contract.
    static let inferenceSource: RequestSource = .evaluation

    /// A processed-call cancellation fixture specifies an exact interruption
    /// boundary, which cannot be observed after parallel dispatch has already
    /// executed all siblings. Exercise the production serial loop for this
    /// fixture only. Ordinary evals retain the production parallel executor;
    /// real batch cancellation is covered separately by task-cancellation tests.
    static func applyProcessedCallCancellation(
        to hooks: inout AgentLoopHooks,
        after count: Int?
    ) {
        if count != nil { hooks.executeBatch = nil }
    }

    private static func emitStepProgress(_ message: String) {
        RuntimeDiagnostics.write(Data("\(message)\n".utf8))
    }

    /// Run the canonical agent loop against a seeded `workspace` folder
    /// and return the transcript. Folder tools (`file_read`,
    /// `file_write`, `file_search`, `shell_run`, …) are registered for
    /// the workspace for the duration of the run and unregistered after.
    ///
    /// - Parameters:
    ///   - task: the user message seeding the run.
    ///   - workspace: host folder the agent operates on (fixture-seeded
    ///     temp directory in eval runs).
    ///   - maxIterations: loop budget (model steps).
    ///   - model: model id; defaults to the runner's `ModelOverride`.
    ///   - contextWindowOverride: when set, the budget manager is built
    ///     against this window instead of the model's real one — the
    ///     compaction-stress lever ("long tool outputs on a small window").
    ///   - streaming: when true (default) emit per-channel live progress.
    ///     Both modes consume canonical typed Responses events and completed
    ///     whole call batches; neither routes through Chat Completions.
    ///   - enableThinking: explicit chat-toggle choice copied to every model
    ///     step. nil preserves the production unspecified-agent policy.
    ///   - maxTokens: explicit per-step response cap. nil follows the same
    ///     per-agent/bundle runtime defaults as production Chat.
    ///   - sandbox: non-nil switches the run into live-sandbox mode —
    ///     the container is booted (kept alive across cases; boot is
    ///     expensive, per-agent provisioning is cheap), the agent's
    ///     builtin sandbox tools are registered for the run, and the
    ///     prompt composes with `executionMode: .sandbox(...)`. Requires
    ///     `agentId` to reference a PERSISTED agent whose
    ///     `autonomousExec.enabled == true` (the runner's eval agent) —
    ///     tool registration reads the agent record. Builtin sandbox
    ///     tools are unregistered on exit; the container is NOT stopped.
    ///   - useHostFolder: false composes a plain chat turn with
    ///     `executionMode: .none`. This lets capability-manifest evals prove
    ///     the same deferred plugin surface as Chat without adding unrelated
    ///     folder tools. Ignored when `sandbox` is non-nil.
    ///   - cancelAfterToolCalls: interruption lever for cancellation evals.
    ///     When set, the loop's `isCancelled` hook flips true once this many
    ///     tool calls have been processed, so the run ends with the
    ///     production `.cancelled` exit at the next cancellation checkpoint
    ///     — the same path a user's stop button drives. nil (default)
    ///     never cancels.
    ///   - sessionId: the chat id tools see; nil makes a fresh one. Callers
    ///     pass one to seed per-chat state (an Architect draft) before the run.
    ///   - clarifyReplies: scripted user replies. Each successful `clarify`
    ///     takes the next one as the user's following message instead of
    ///     ending the run; once they run out, `clarify` ends it as usual.
    ///   - followUps: the person's next messages. Each joins the same chat
    ///     after the turn before it ends with a final response, and starts a
    ///     new turn; a turn that ends any other way ends the run.
    public static func run(
        task: String,
        workspace: URL,
        agentId: UUID? = nil,
        maxIterations: Int = 10,
        model: String? = nil,
        contextWindowOverride: Int? = nil,
        streaming: Bool = true,
        maxTokens: Int? = nil,
        enableThinking: Bool? = nil,
        stopOnToolRejection: Bool = false,
        sandbox: AgentLoopSandboxMode? = nil,
        useHostFolder: Bool = true,
        cancelAfterToolCalls: Int? = nil,
        sessionId: String? = nil,
        clarifyReplies: [String] = [],
        followUps: [String] = [],
        heard: String? = nil
    ) async -> AgentLoopTranscript {
        await ChatExecutionContext.$inferenceSourceOverride.withValue(inferenceSource) {
            await runConversation(
                task: task,
                workspace: workspace,
                agentId: agentId,
                maxIterations: maxIterations,
                model: model,
                contextWindowOverride: contextWindowOverride,
                streaming: streaming,
                maxTokens: maxTokens,
                enableThinking: enableThinking,
                stopOnToolRejection: stopOnToolRejection,
                sandbox: sandbox,
                useHostFolder: useHostFolder,
                cancelAfterToolCalls: cancelAfterToolCalls,
                sessionId: sessionId,
                clarifyReplies: clarifyReplies,
                followUps: followUps,
                heard: heard,
                engine: ChatEngine(source: inferenceSource)
            )
        }
    }

    static func runConversation(
        task: String,
        workspace: URL,
        agentId: UUID? = nil,
        maxIterations: Int = 10,
        model: String? = nil,
        contextWindowOverride: Int? = nil,
        streaming: Bool = true,
        maxTokens: Int? = nil,
        enableThinking: Bool? = nil,
        stopOnToolRejection: Bool = false,
        sandbox: AgentLoopSandboxMode? = nil,
        useHostFolder: Bool = true,
        cancelAfterToolCalls: Int? = nil,
        sessionId: String? = nil,
        clarifyReplies: [String] = [],
        followUps: [String] = [],
        heard: String? = nil,
        engine: any ResponsesEngineProtocol
    ) async -> AgentLoopTranscript {
        // The Default agent's schema is hard-restricted to the 8-tool
        // configure baseline (folder write tools enter only via
        // `capabilities_load`), which is not the surface these agentic
        // folder evals exercise. When the active agent is the Default
        // agent, run under an ephemeral non-default agent id so the
        // composed schema matches a regular chat agent working in a
        // folder (folder tools in, configure tools stripped).
        let activeId = AgentManager.shared.activeAgent.id
        let resolvedAgentId = agentId ?? (activeId == Agent.defaultId ? UUID() : activeId)
        let resolvedModel =
            model
            ?? ChatConfigurationStore.load().coreModelIdentifier
            ?? "foundation"
        // AgentLoop evals exercise the in-app Chat contract. Publish the same
        // inference provenance as ChatSession so ModelRuntime attributes the
        // resident parent to this invoking surface; otherwise the default
        // `.httpAPI` engine marks it as unrelated protected work and a real
        // different-local delegation handoff is rejected before execution.
        let sessionSource: SessionSource = .chat

        // Workspace context + folder tools, mirroring the chat path's
        // host-folder mode. Pure sandbox mode composes with NO host folder
        // context — the model's whole file/exec surface is `sandbox_*`.
        // Folder tools are registered process-wide (idempotent) and resolve
        // the eval workspace from the TaskLocal folder root bound around
        // every dispatch below, so a concurrent user folder chat is never
        // redirected at the eval temp directory (and vice versa).
        let wantsHostFolder = sandbox == nil && useHostFolder
        var folderContext: FolderContext?
        if wantsHostFolder {
            folderContext = await FolderContextService.shared.buildContext(from: workspace)
            FolderToolManager.shared.ensureFolderToolsRegistered()
        }
        // The eval's folder root, bound per dispatch (nil in pure sandbox
        // mode). `ToolRegistry.execute`'s combined-mode chokepoint reads the
        // same TaskLocal, so read-only scope / secret policy / sandbox read
        // bridge resolve exactly as production would.
        let evalFolderRoot: URL? = wantsHostFolder ? workspace : nil

        // Live-sandbox mode: boot/provision through the SAME registrar
        // the chat surface uses (container start is coalesced + kept
        // alive across cases; per-agent provisioning is idempotent),
        // then verify the real builtin sandbox tools actually landed —
        // a boot/provision failure must surface as an errored case, not
        // as a confusing "model never called sandbox_exec" failure.
        // Teardown unregisters the per-agent builtin tools; the
        // container intentionally stays up (boot can take minutes).
        if sandbox != nil {
            await SandboxToolRegistrar.shared.registerTools(for: resolvedAgentId)
            if let reason = SandboxToolRegistrar.shared.unavailabilityReason(for: resolvedAgentId) {
                ToolRegistry.shared.unregisterAllBuiltinSandboxTools()
                return AgentLoopTranscript(
                    toolCalls: [],
                    finalText: "",
                    iterations: 0,
                    exit: "errored",
                    systemPrompt: "",
                    toolSchemaNames: [],
                    error: "sandbox unavailable (\(reason.kind.rawValue)): \(reason.message)"
                )
            }
        }
        defer {
            if sandbox != nil {
                ToolRegistry.shared.unregisterAllBuiltinSandboxTools()
            }
        }

        // Execution mode the prompt/tool resolution composes under —
        // exactly the three production shapes ChatView can produce.
        let executionMode: ExecutionMode
        switch sandbox {
        case nil where wantsHostFolder:
            executionMode = .hostFolder(folderContext!)
        case nil:
            executionMode = .none
        case .pure:
            executionMode = .sandbox(hostRead: nil)
        }

        // Buffer hygiene: flush any specs a previous (possibly crashed)
        // run left in the process-wide load buffer so they can't leak
        // into this run's drain bookkeeping.
        _ = await CapabilityLoadBuffer.shared.drain()

        var history: [ChatMessage] = [ChatMessage(role: "user", content: task)]
        let composed = await SystemPromptComposer.composeChatContext(
            agentId: resolvedAgentId,
            executionMode: executionMode,
            model: resolvedModel,
            query: task,
            messages: history,
            additionalToolNames: []
        )
        let systemPrompt = composed.prompt
        let toolSpecs = composed.tools
        let toolScope = ToolExecutionScope(exposed: toolSpecs, codeOnlyWorkspace: composed.codeOnlyWorkspace)

        // Shared loop budget wiring (same as chat/HTTP/plugin) with a
        // run-scoped sticky watermark.
        let contextWindow: Int
        if let contextWindowOverride {
            contextWindow = contextWindowOverride
        } else {
            let agentCap = await MainActor.run {
                AgentLoopBudget.storedAgentContextLengthCap(for: resolvedAgentId)
            }
            contextWindow = await AgentLoopBudget.resolveContextWindow(
                modelId: resolvedModel, agentContextLengthCap: agentCap)
        }
        // Production Chat sends the effective per-agent override and otherwise
        // leaves max_tokens nil so the active bundle/runtime config remains the
        // source of truth. Evals must not inject a hidden 2K cap: a substantial
        // file_write call can be truncated mid-JSON and falsely look like a
        // harness failure that users with the same agent never see.
        let resolvedMaxTokens =
            maxTokens ?? AgentManager.shared.effectiveMaxTokens(for: resolvedAgentId)
        let budgetManager = AgentLoopBudget.makeBudgetManager(
            contextWindow: contextWindow,
            systemPromptChars: systemPrompt.count,
            toolTokens: composed.toolTokens,
            maxResponseTokens: resolvedMaxTokens
        )
        let watermark = CompactionWatermark()

        // Stable per-run session id: threaded as the request `session_id`
        // so the inference layer's paged-KV prefix cache can reuse the
        // prompt across iterations — the production loops all do, and KV
        // reuse is itself behaviour under test.
        let sessionId = sessionId ?? "agent-loop-eval-\(UUID().uuidString)"
        var pendingReplies = clarifyReplies
        var queuedReply: String?
        // The person's words for the turn the tools run in, as chat binds
        // them: what they typed (`heard`, without the attachments the task
        // carries; else the task), then each scripted reply once it joins.
        let turnText = EvalTurnText(heard ?? task)
        var pendingFollowUps = followUps
        var turnFinalTexts: [String] = []
        var transcriptCalls: [AgentLoopTranscript.ToolInvocation] = []
        var pendingBatch = ResponsesToolBatchHistory()
        var pendingTranscript: [String: AgentLoopTranscript.ToolInvocation] = [:]
        var currentAssistantContent = ""
        var processedCallCount = 0
        var noticesSeen: [String] = []
        var stepDiagnostics: [AgentLoopTranscript.StepDiagnostic] = []
        var finalText = ""
        // Per-run generation telemetry, accumulated across model steps
        // from typed response completion. Token-weighted so a
        // long decode step dominates the mean over a 2-token step. TTFT
        // and prefill speed are recorded from the FIRST step only (the
        // cold prefill); later steps reuse the KV prefix and aren't
        // comparable as a TTFT baseline.
        var decodeTpsWeightedSum = 0.0
        var decodeTpsTokenWeight = 0
        var completionTokensTotal = 0
        var completionUsageComplete = true
        // Provider-reported input usage, for what the run was billed.
        var providerInputTokensTotal = 0
        var providerInputUsageComplete = true
        var providerCachedInputTokensTotal: Int?
        var firstStepTtftMs: Double?
        var firstStepPrefillTps: Double?
        let loopStarted = Date()
        var firstActionMs: Double?
        var sawAnyModelStep = false
        // Deterministic context-cost accounting, accumulated per model step
        // from the exact composed prompt + frozen tool schema. Unlike the
        // runtime-only decode/completion counters above, this does not depend
        // on a streaming stats hint, so it is populated for remote frontier
        // runs too — the optimization loop's provider-independent "tokens per
        // task" signal.
        var promptTokensTotal = 0
        var peakContextTokens = 0
        var modelStepCount = 0
        var providerRetries = 0
        // First model step's input estimate — the cold-prefill cost the
        // attribution block reports separately from the cumulative total.
        var firstStepInputTokens: Int?
        // Set when a successful `complete` intercept ends the run; the
        // summary becomes the final answer (mirrors the chat surface,
        // where the summary renders as the completion banner).
        var completedViaTool = false
        // Set when a successful `clarify` intercept ends the run — mapped
        // to the distinct `clarifyRequested` exit so cases can assert on
        // "the model asked instead of guessing".
        var clarifiedViaTool = false

        /// Snapshot the run's accumulated state into a transcript — the
        /// single construction point for the success and error returns.
        func makeTranscript(
            iterations: Int,
            exit: String,
            loopMs: Double,
            error: String?,
            exitOrigin: String = "unrecorded",
            recoveryRetryTotal: Int = 0
        ) -> AgentLoopTranscript {
            AgentLoopTranscript(
                toolCalls: transcriptCalls,
                finalText: finalText,
                iterations: iterations,
                exit: exit,
                exitOrigin: exitOrigin,
                recoveryRetryTotal: recoveryRetryTotal,
                systemPrompt: systemPrompt,
                toolSchemaNames: toolScope.modelVisibleSpecs.map { $0.function.name },
                loopDurationMs: loopMs,
                notices: noticesSeen,
                stepDiagnostics: stepDiagnostics,
                compacted: watermark.hasCompacted,
                error: error,
                decodeTokensPerSecond: decodeTpsTokenWeight > 0
                    ? decodeTpsWeightedSum / Double(decodeTpsTokenWeight)
                    : nil,
                prefillTokensPerSecond: firstStepPrefillTps,
                ttftMs: firstStepTtftMs,
                firstActionMs: firstActionMs,
                completionTokens: sawAnyModelStep && completionUsageComplete ? completionTokensTotal : nil,
                promptTokensTotal: modelStepCount > 0 ? promptTokensTotal : nil,
                peakContextTokens: modelStepCount > 0 ? peakContextTokens : nil,
                modelSteps: modelStepCount > 0 ? modelStepCount : nil,
                contextAttribution: ContextAttribution.build(
                    manifest: composed.manifest,
                    tools: composed.tools,
                    memorySection: composed.memorySection,
                    staticPrefixHash: composed.cacheHint,
                    firstStepInputTokens: firstStepInputTokens,
                    peakStepInputTokens: modelStepCount > 0 ? peakContextTokens : nil,
                    cumulativeInputTokens: modelStepCount > 0 ? promptTokensTotal : nil,
                    modelSteps: modelStepCount > 0 ? modelStepCount : nil,
                    history: history
                ),
                providerInputTokens: sawAnyModelStep && providerInputUsageComplete
                    ? providerInputTokensTotal : nil,
                providerCachedInputTokens: providerCachedInputTokensTotal,
                earlierReplies: turnFinalTexts.isEmpty ? nil : turnFinalTexts,
                providerRetries: providerRetries > 0 ? providerRetries : nil
            )
        }

        func makeRequest(
            _ messages: [ChatMessage],
            includeTools: Bool = true
        ) -> ResponsesInferenceRequest {
            let specs = toolScope.modelVisibleSpecs
            var request = ResponsesInferenceRequest(model: resolvedModel, input: messages)
            request.generation.maxOutputTokens = resolvedMaxTokens
            request.generation.enableThinking = enableThinking
            request.tools = includeTools && !specs.isEmpty ? specs : nil
            request.toolChoice = includeTools && !specs.isEmpty ? .auto : nil
            request.sessionID = sessionId
            request.context.samplingParametersAreImplicit = true
            request.context.isAgentRequest = includeTools && !specs.isEmpty
            return request
        }

        // `OSAURUS_EVAL_PROVIDER_RETRIES` (0 unless set, at most 8) sends a
        // step again when the provider throttled or dropped it. Eight waits
        // add up to four minutes, which outlasts a per-minute rate limit.
        let providerRetryLimit =
            ProcessInfo.processInfo.environment["OSAURUS_EVAL_PROVIDER_RETRIES"].flatMap(Int.init).map { min(max($0, 0), 8) }
            ?? 0

        // `OSAURUS_EVAL_PREVIEW_CHARS` keeps more of each step's text in the
        // transcript, for reading what a model deliberated over.
        let previewLimit =
            ProcessInfo.processInfo.environment["OSAURUS_EVAL_PREVIEW_CHARS"].flatMap(Int.init).map { max($0, 0) }
            ?? 2_000
        func diagnosticPreview(_ value: String) -> String? {
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            return String(trimmed.prefix(previewLimit))
        }

        func recordStepDiagnostic(
            step: Int,
            stopReason: String?,
            content: String,
            reasoning: String,
            sawToolCallProgress: Bool,
            pendingToolName: String?,
            toolArgumentCharacters: Int,
            completionTokens: Int? = nil,
            decodeTokensPerSecond: Double? = nil,
            decodeThroughputAttribution: String? = nil,
            mtp: MTPStatsSummary? = nil
        ) {
            let attribution = decodeThroughputAttribution
                ?? (decodeTokensPerSecond != nil
                    ? "measured_vmlx_info"
                    : "unavailable_no_vmlx_info")
            stepDiagnostics.append(
                .init(
                    step: step,
                    stopReason: stopReason,
                    contentCharacterCount: content.count,
                    reasoningCharacterCount: reasoning.count,
                    contentPreview: diagnosticPreview(content),
                    reasoningPreview: diagnosticPreview(reasoning),
                    sawToolCallProgress: sawToolCallProgress,
                    pendingToolName: pendingToolName,
                    toolArgumentCharacters: toolArgumentCharacters,
                    completionTokens: completionTokens,
                    decodeTokensPerSecond: decodeTokensPerSecond,
                    decodeThroughputAttribution: attribution,
                    requestedEnableThinking: enableThinking,
                    mtpDepth: mtp?.depth,
                    mtpActiveDepth: mtp?.activeDepth,
                    mtpVerifyCalls: mtp?.verifyCalls,
                    mtpAcceptedDraftTokens: mtp?.acceptedDraftTokens,
                    mtpBonusTokens: mtp?.bonusTokens,
                    mtpRejectedTokens: mtp?.rejectedTokens,
                    mtpARFallbackTokens: mtp?.arFallbackTokens,
                    mtpAdaptiveDownshifts: mtp?.adaptiveDownshifts,
                    mtpAdaptiveFallbackReason: mtp?.adaptiveFallbackReason
                )
            )
            Self.emitStepProgress(
                AgentLoopStepProgressTracker.terminalMessage(
                    step: step,
                    stopReason: stopReason,
                    contentCharacters: content.count,
                    reasoningCharacters: reasoning.count,
                    toolEnvelopeCharacters: toolArgumentCharacters,
                    decodeTokensPerSecond: decodeTokensPerSecond,
                    throughputAttribution: attribution
                )
            )
        }

        func commitBatch(_ commit: ResponsesToolBatchHistory.Commit?) {
            guard let commit else { return }
            history.append(contentsOf: commit.messages)
            let calls = commit.assistant.tool_calls ?? []
            for (call, result) in zip(calls, commit.results) {
                transcriptCalls.append(pendingTranscript[call.id] ?? .init(
                    name: call.function.name, arguments: call.function.arguments,
                    resultPreview: String((result.content ?? "").prefix(300)),
                    wasDeduped: false, wasError: ToolEnvelope.isError(result.content ?? ""),
                    step: modelStepCount
                ))
            }
            pendingTranscript.removeAll(keepingCapacity: true)
        }

        /// Registry dispatch for one call (shared by the serial hook and
        /// the parallel batch executor). Auto-approves `.ask`-gated tools
        /// (e.g. `shell_run`): eval runs are headless against isolated
        /// temp workspaces, so the approval NSPanel would hang the run on
        /// a card nobody can click.
        @Sendable func dispatchOne(_ inv: ServiceToolInvocation) async -> String {
            do {
                return try await ChatExecutionContext.$toolExecutionScope.withValue(toolScope) {
                    try await ChatExecutionContext.$currentFolderRoot.withValue(evalFolderRoot) {
                        try await ChatExecutionContext.$currentSessionId.withValue(sessionId) {
                            try await ChatExecutionContext.$currentUserRequest.withValue(turnText.value) {
                                try await ChatExecutionContext.$autoApproveToolPrompts.withValue(true) {
                                    // Headless idle ceiling for `shell_run` when the model
                                    // passed no `timeout`: there is no [Terminate] button
                                    // here, so a hung command would wedge the eval run.
                                    try await ChatExecutionContext.$defaultShellIdleTimeout.withValue(300) {
                                        try await ToolRegistry.shared.execute(
                                            name: inv.toolName,
                                            argumentsJSON: inv.jsonArguments
                                        )
                                    }
                                }
                            }
                        }
                    }
                }
            } catch {
                return ToolEnvelope.fromError(error, tool: inv.toolName)
            }
        }

        /// History/transcript/intercept handling for one executed call —
        /// runs serially in model order, after dispatch.
        func postProcess(
            _ inv: ServiceToolInvocation,
            callId: String,
            result: String
        ) async -> AgentLoopToolExecution {
            let isError = ToolEnvelope.isError(result)
            if CapabilityLoadBuffer.shouldActivate(after: inv.toolName) {
                let loaded = await CapabilityLoadBuffer.shared.drain()
                toolScope.activate(loaded)
            }
            pendingBatch.record(callID: callId, result: result)
            processedCallCount += 1
            pendingTranscript[callId] = .init(
                    name: inv.toolName,
                    arguments: inv.jsonArguments,
                    resultPreview: String(result.prefix(300)),
                    wasDeduped: false,
                    wasError: isError,
                    step: modelStepCount,
                    spawnCall: AgentLoopTranscript.spawnCallObservation(
                        tool: inv.toolName, arguments: inv.jsonArguments, result: result),
                    spawnSummary: AgentLoopTranscript.spawnSummary(from: result, tool: inv.toolName),
                    resultCharacters: result.count
                )
            // Agent-loop intercepts, mirroring the chat surface: a
            // successful `complete` ends the run and a successful `clarify`
            // ends the run awaiting user input (headless: no answer ever
            // arrives). Error envelopes fall through so the model can retry.
            //
            // Under the agent-loop contract the user-facing ANSWER is the
            // model's visible prose; `complete`'s summary is only a closing
            // status. Prefer this turn's assistant prose as `finalText` so
            // rubric grading judges the real answer, falling back to the
            // summary when the turn carried no visible text (the older
            // bare-`complete` behavior the chat banner still renders).
            if inv.toolName == "complete", !isError {
                completedViaTool = true
                let answer = currentAssistantContent.trimmingCharacters(in: .whitespacesAndNewlines)
                if !answer.isEmpty {
                    finalText = answer
                } else if let summary = CompleteTool.parseSummary(from: inv.jsonArguments) {
                    finalText = summary
                }
                return AgentLoopToolExecution(result: result, endRun: true)
            }
            if inv.toolName == "clarify", !isError {
                if queuedReply == nil, !pendingReplies.isEmpty {
                    queuedReply = pendingReplies.removeFirst()
                    return AgentLoopToolExecution(result: result)
                }
                clarifiedViaTool = true
                return AgentLoopToolExecution(result: result, endRun: true)
            }
            return AgentLoopToolExecution(result: result, isError: isError)
        }

        // Diagnostics side channel (observational; the loop behaves the same
        // with or without it). Captured on the main actor like the rest of
        // this evaluator's mutable run state.
        var exitDiagnostics: AgentToolLoop.ExitDiagnostics?
        var lastStepWasReasoningOnlyCutoff = false

        var hooks = AgentLoopHooks(
            isCancelled: {
                // Cancellation evals: flip cancelled once the processed-call
                // budget is reached. Reads the same transcript array the
                // executors append to (all on the main actor, so no race).
                guard let cancelAfterToolCalls else { return false }
                return processedCallCount >= cancelAfterToolCalls
            },
            buildMessages: { notices in
                // Canonical notice contract: trim with the system prefix
                // kept byte-stable, then notices ride transiently. Notices
                // are also recorded for the transcript so cases can assert
                // a nudge/warning actually fired.
                noticesSeen.append(contentsOf: notices)
                // A scripted reply joins after the whole tool batch, so tool
                // results stay contiguous with their assistant turn.
                if let reply = queuedReply {
                    history.append(ChatMessage(role: "user", content: reply))
                    turnText.set(reply)
                    queuedReply = nil
                }
                var msgs: [ChatMessage] = [ChatMessage(role: "system", content: systemPrompt)]
                msgs.append(contentsOf: history)
                return AgentLoopBudget.composeIterationMessages(
                    msgs,
                    notices: notices,
                    manager: budgetManager,
                    watermark: watermark
                )
            },
            modelStep: { effective, _ in
                // Context-cost accounting: estimate the INPUT tokens for THIS
                // step (the exact messages the loop composed + the run's
                // frozen tool schema) before the model call. Deterministic and
                // provider-independent, so it is captured even when the run
                // surfaces no runtime stats hint (remote / non-streaming).
                let stepInputTokens =
                    ContextBudgetManager.estimateTokens(for: effective) + composed.toolTokens
                promptTokensTotal += stepInputTokens
                peakContextTokens = max(peakContextTokens, stepInputTokens)
                if firstStepInputTokens == nil { firstStepInputTokens = stepInputTokens }
                modelStepCount += 1
                Self.emitStepProgress(
                    AgentLoopStepProgressTracker.startMessage(step: modelStepCount)
                )
                let stepStarted = Date()
                let isFirstStep = !sawAnyModelStep
                sawAnyModelStep = true
                var progress = AgentLoopStepProgressTracker(step: modelStepCount, startedAt: stepStarted)
                var pendingToolName: String?
                var argumentCharacters = 0
                var sawToolProgress = false
                var collected: ResponsesGenerationResult?
                var attempt = 0
                while collected == nil {
                    do {
                        collected = try await ResponsesEvaluationStep.collect(
                            engine: engine, request: makeRequest(effective)
                        ) { event in
                            if isFirstStep, firstStepTtftMs == nil, event.isGeneratedOutput {
                                firstStepTtftMs = Date().timeIntervalSince(stepStarted) * 1000
                            }
                            guard streaming else { return }
                            let channel: AgentLoopStepProgressTracker.Channel
                            let count: Int
                            switch event {
                            case .outputTextDelta(let text): channel = .content; count = text.count
                            case .reasoningDelta(let text): channel = .reasoning; count = text.count
                            case .functionNamePreview(let name):
                                pendingToolName = name; sawToolProgress = true
                                channel = .toolEnvelope; count = name.count
                            case .functionArgumentsPreview(let fragment):
                                sawToolProgress = true; argumentCharacters += fragment.utf8.count
                                channel = .toolEnvelope; count = fragment.count
                            case .toolEnvelopeDelta(let fragment):
                                sawToolProgress = true
                                channel = .toolEnvelope; count = fragment.count
                            default: return
                            }
                            if let message = progress.observe(channel: channel, characterCount: count, at: Date()) {
                                Self.emitStepProgress(message)
                            }
                        }
                    } catch {
                        // A throttled or dropped request says nothing about the
                        // model: with `OSAURUS_EVAL_PROVIDER_RETRIES` the step is
                        // sent again, and the transcript counts the retries.
                        if attempt < providerRetryLimit, !Task.isCancelled, let wait = Self.providerRetryDelay(error, attempt: attempt)
                        {
                            attempt += 1
                            providerRetries += 1
                            pendingToolName = nil
                            argumentCharacters = 0
                            sawToolProgress = false
                            Self.emitStepProgress(
                                "step \(modelStepCount): provider error (\(error.localizedDescription)); retry \(attempt) in \(Int(wait)) s")
                            try await Task.sleep(for: .seconds(wait))
                            continue
                        }
                        completionUsageComplete = false
                        providerInputUsageComplete = false
                        throw error
                    }
                }
                guard let response = collected else { throw CancellationError() }
                let terminal = response.completion
                if let count = response.inputTokenCount {
                    providerInputTokensTotal += count
                } else { providerInputUsageComplete = false }
                if let cached = terminal.cachedInputTokenCount {
                    providerCachedInputTokensTotal = (providerCachedInputTokensTotal ?? 0) + cached
                }
                if let count = terminal.tokenCount {
                    completionTokensTotal += count
                } else { completionUsageComplete = false }
                if let count = terminal.tokenCount, count > 0,
                    let rate = terminal.tokensPerSecond, rate > 0
                {
                    decodeTpsWeightedSum += rate * Double(count)
                    decodeTpsTokenWeight += count
                }
                // Only the first step qualifies as the cold-prefill sample.
                // A later cached step must not be substituted if it was absent.
                if isFirstStep { firstStepPrefillTps = terminal.promptTokensPerSecond }
                let calls = terminal.functionCalls
                recordStepDiagnostic(
                    step: modelStepCount, stopReason: terminal.stopReason,
                    content: response.text, reasoning: response.reasoning,
                    sawToolCallProgress: sawToolProgress || !calls.isEmpty,
                    pendingToolName: calls.first?.name ?? pendingToolName,
                    toolArgumentCharacters: calls.isEmpty ? argumentCharacters : calls.reduce(0) { $0 + $1.arguments.utf8.count },
                    completionTokens: terminal.tokenCount,
                    decodeTokensPerSecond: terminal.tokensPerSecond,
                    decodeThroughputAttribution: terminal.tokensPerSecond == nil
                        ? "unavailable_unreported_typed_response" : "measured_typed_response",
                    mtp: terminal.mtp
                )
                finalText = response.text
                let step = try ResponsesEvaluationStep.classify(response, toolsWereOffered: !toolScope.modelVisibleSpecs.isEmpty)
                if case .lengthExhausted = step {
                    lastStepWasReasoningOnlyCutoff = calls.isEmpty
                        && response.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        && !response.reasoning.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                } else {
                    lastStepWasReasoningOnlyCutoff = false
                }
                if case .toolCalls = step {
                    try pendingBatch.begin(SecretArgumentScrubber.recordedAssistantMessage(try response.completedAssistantInput()))
                    pendingTranscript.removeAll(keepingCapacity: true)
                    currentAssistantContent = response.text
                    finalText = ""
                } else {
                    finalText = response.text
                }
                return step
            },
            onDedupedResult: { inv, callId, held in
                if firstActionMs == nil {
                    firstActionMs = Date().timeIntervalSince(loopStarted) * 1000
                }
                pendingBatch.record(callID: callId, result: held)
                processedCallCount += 1
                pendingTranscript[callId] = .init(
                        name: inv.toolName,
                        arguments: inv.jsonArguments,
                        resultPreview: String(held.prefix(300)),
                        wasDeduped: true,
                        step: modelStepCount,
                        spawnCall: AgentLoopTranscript.spawnCallObservation(
                            tool: inv.toolName, arguments: inv.jsonArguments, result: held),
                        spawnSummary: AgentLoopTranscript.spawnSummary(from: held, tool: inv.toolName)
                    )
            },
            executeTool: { inv, callId in
                if firstActionMs == nil {
                    firstActionMs = Date().timeIntervalSince(loopStarted) * 1000
                }
                let result = await dispatchOne(inv)
                return await postProcess(inv, callId: callId, result: result)
            },
            executeBatch: { calls in
                if firstActionMs == nil, !calls.isEmpty {
                    firstActionMs = Date().timeIntervalSince(loopStarted) * 1000
                }
                // Parallel batch executor (the production HTTP/chat shape).
                // Batches carrying a loop-ending intercept fall back to
                // serial model-order execution, stopping at the first
                // `endRun` — mirroring the chat surface, so siblings after
                // a `complete`/`clarify` never run.
                if AgentToolLoop.containsIntercept(calls) {
                    var executions: [AgentLoopToolExecution] = []
                    for call in calls {
                        let result = await dispatchOne(call.invocation)
                        let execution = await postProcess(
                            call.invocation,
                            callId: call.callId,
                            result: result
                        )
                        executions.append(execution)
                        if execution.endRun { break }
                    }
                    return executions
                }
                // PRODUCTION two-phase batch (`sessionId:agentId:`): phase 1
                // resolves permission gates serially in model order (denials
                // produce paired rejection/skip envelopes — exercised e2e
                // here), phase 2 executes the approved set in parallel with
                // same-path slots serialized. Auto-approve stays bound: eval
                // runs are headless, an approval panel would hang the run.
                let results = await ChatExecutionContext.$currentFolderRoot.withValue(evalFolderRoot) {
                    await ChatExecutionContext.$currentUserRequest.withValue(turnText.value) {
                        await ChatExecutionContext.$autoApproveToolPrompts.withValue(true) {
                            await ChatExecutionContext.$defaultShellIdleTimeout.withValue(300) {
                                await AgentToolLoop.runBatchInParallel(
                                    calls,
                                    sessionId: sessionId,
                                    agentId: resolvedAgentId
                                )
                            }
                        }
                    }
                }
                var executions: [AgentLoopToolExecution] = []
                executions.reserveCapacity(calls.count)
                for (call, raw) in zip(calls, results) {
                    executions.append(
                        await postProcess(call.invocation, callId: call.callId, result: raw.result)
                    )
                }
                return executions
            },
            onBatchComplete: { outcomes in
                commitBatch(pendingBatch.complete(outcomes))
            },
            // Production parity: chat wires the todo-staleness nudge
            // (unchecked items + N iterations without a `todo` call →
            // one-line notice). Without it the eval lane silently drops a
            // production behavior that exists precisely for multi-step
            // discipline — the thing todo-discipline cases measure.
            pendingTodoCount: {
                guard let todo = await AgentTodoStore.shared.todo(for: sessionId) else {
                    return 0
                }
                return todo.totalCount - todo.doneCount
            },
            emitFallbackText: { text in
                // Preserve real partial visible output for length exhaustion;
                // the fallback is presentation, not a replacement for the
                // model evidence persisted in failed-run transcripts.
                if text == AgentToolLoop.lengthExhaustedFallback {
                    finalText = AgentLoopModelStep.contentWithLengthFallback(
                        finalText,
                        fallback: text
                    )
                } else {
                    finalText = text
                }
            }
        )

        applyProcessedCallCancellation(to: &hooks, after: cancelAfterToolCalls)

        hooks.recordExitDiagnostics = { diagnostics in
            exitDiagnostics = diagnostics
        }
        // Chat parity: one natural retry of a reasoning-only step. A tool-free
        // step never reaches `history`, so the retry already replays the exact
        // pre-attempt messages; only the abandoned output is cleared.
        hooks.prepareIncompleteReasoningContinuation = {
            finalText = ""
        }
        hooks.prepareLengthCutoffResample = {
            guard lastStepWasReasoningOnlyCutoff else { return false }
            finalText = ""
            return true
        }

        do {
            // One loop run per turn, as chat runs one per message the person
            // sends: fresh task state, the same history.
            let hooks = hooks
            func runTurn() async throws -> AgentToolLoop.RunResult {
                try await ChatExecutionContext.$currentSessionSource.withValue(sessionSource) {
                    try await ChatExecutionContext.$currentAgentId.withValue(resolvedAgentId) {
                        try await ChatExecutionContext.$currentModelName.withValue(resolvedModel) {
                            try await ChatExecutionContext.$currentEnableThinking.withValue(enableThinking) {
                                try await AgentToolLoop.run(
                                    policy: AgentLoopPolicy(
                                        maxIterations: maxIterations,
                                        stopOnToolRejection: stopOnToolRejection,
                                        dedupeNoticeEnabled: true,
                                        maxDataMovementSteps: min(16, maxIterations)
                                    ),
                                    state: AgentTaskState(),
                                    hooks: hooks
                                )
                            }
                        }
                    }
                }
            }
            // Production parity (ChatView `streamToolFreeWrapUp`): ONE
            // tool-free request over the same trimmed history with the
            // surface's notice appended, streamed as the visible answer. The
            // exit label is unchanged — cases can still assert the cap — but
            // the transcript carries the text a chat user would see.
            func toolFreeWrapUp(notice: String, emptyText: String) async {
                var msgs: [ChatMessage] = [ChatMessage(role: "system", content: systemPrompt)]
                msgs.append(contentsOf: history)
                let trimmed = AgentLoopBudget.appendingTransientNotices(
                    [notice],
                    to: AgentLoopBudget.trimPreservingSystemPrefix(
                        msgs,
                        with: budgetManager,
                        watermark: watermark
                    )
                )
                // No tool schema on the wrap-up call (mirrors chat's
                // `tools: nil`), so the token estimate excludes toolTokens.
                let wrapUpInputTokens = ContextBudgetManager.estimateTokens(for: trimmed)
                promptTokensTotal += wrapUpInputTokens
                peakContextTokens = max(peakContextTokens, wrapUpInputTokens)
                modelStepCount += 1
                // STREAMING, like ChatView's post-cap call (`stream: true`,
                // `tools: nil`): the non-streaming local path is not what
                // production drives here, and a failure must be visible in
                // the transcript notices — not silently swallowed.
                do {
                    let response = try await ResponsesEvaluationStep.collect(
                        engine: engine, request: makeRequest(trimmed, includeTools: false)
                    )
                    if let count = response.inputTokenCount {
                        providerInputTokensTotal += count
                    } else { providerInputUsageComplete = false }
                    if let cached = response.completion.cachedInputTokenCount {
                        providerCachedInputTokensTotal = (providerCachedInputTokensTotal ?? 0) + cached
                    }
                    if let count = response.completion.tokenCount {
                        completionTokensTotal += count
                        if count > 0, let rate = response.completion.tokensPerSecond, rate > 0 {
                            decodeTpsWeightedSum += rate * Double(count)
                            decodeTpsTokenWeight += count
                        }
                    } else { completionUsageComplete = false }
                    finalText = response.text
                    if response.completion.status == .completed,
                        finalText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    {
                        finalText = emptyText
                    } else {
                        try ResponsesEvaluationStep.requireNaturalFinal(response)
                    }
                } catch {
                    completionUsageComplete = false
                    providerInputUsageComplete = false
                    noticesSeen.append("[post-cap wrap-up failed: \(error)]")
                }
            }
            // What ChatView shows after the loop returns: the step-limit
            // fallback (no wrap-up call while a to-do is unfinished), the
            // capped-run wrap-up, or the truthful-status step after a
            // promise or a replayed failure.
            func finishTurn(_ result: AgentToolLoop.RunResult) async {
                if case .iterationCapReached = result.exit {
                    if let pending = result.unfinishedTodoCount, pending > 0 {
                        finalText = AgentToolLoop.unfinishedTodoCapFallback(pending: pending)
                        noticesSeen.append("[post-cap: \(pending) unfinished to-do item(s), no wrap-up call]")
                    } else {
                        await toolFreeWrapUp(
                            notice: AgentToolLoop.iterationCapWrapUpNotice,
                            emptyText: AgentToolLoop.iterationCapEmptyWrapUpText
                        )
                    }
                }
                if let notice = result.wrapUpNotice {
                    await toolFreeWrapUp(notice: notice, emptyText: AgentToolLoop.incompleteWorkEmptyWrapUpText)
                }
            }
            var runResult = try await runTurn()
            await finishTurn(runResult)
            var earlierIterations = 0
            while case .finalResponse = runResult.exit, !pendingFollowUps.isEmpty {
                commitBatch(pendingBatch.finish(runExit: Self.describe(runResult.exit)))
                earlierIterations += runResult.iterations
                turnFinalTexts.append(finalText)
                let next = pendingFollowUps.removeFirst()
                history.append(ChatMessage(role: "assistant", content: finalText))
                history.append(ChatMessage(role: "user", content: next))
                turnText.set(next)
                finalText = ""
                runResult = try await runTurn()
                await finishTurn(runResult)
            }
            commitBatch(pendingBatch.finish(runExit: Self.describe(runResult.exit)))
            // A run ended by a successful `complete` intercept IS the
            // model's final response (the summary), not a surface
            // interruption — report it as the happy-path exit so cases
            // score tool-completion and text-completion identically.
            // A `clarify` intercept maps to its own exit so cases can
            // assert "asked instead of guessing" distinctly.
            let exitLabel: String
            if case .endedBySurface = runResult.exit, completedViaTool {
                exitLabel = "finalResponse"
            } else if case .endedBySurface = runResult.exit, clarifiedViaTool {
                exitLabel = "clarifyRequested"
            } else {
                exitLabel = Self.describe(runResult.exit)
            }
            // Buffer hygiene: drain anything still pending (e.g. a
            // capabilities_load on the final iteration) so an eval run
            // can never leak buffered specs process-wide.
            _ = await CapabilityLoadBuffer.shared.drain()
            return makeTranscript(
                iterations: earlierIterations + runResult.iterations,
                exit: exitLabel,
                loopMs: Date().timeIntervalSince(loopStarted) * 1000,
                error: nil,
                exitOrigin: exitDiagnostics?.origin.rawValue ?? "unrecorded",
                recoveryRetryTotal: exitDiagnostics?.counters.total ?? 0
            )
        } catch {
            commitBatch(pendingBatch.finish(runExit: "errored"))
            // Same hygiene on the abort path — a crashed model step must
            // not leak pending tool specs into the next run.
            _ = await CapabilityLoadBuffer.shared.drain()
            return makeTranscript(
                iterations: 0,
                exit: "errored",
                loopMs: Date().timeIntervalSince(loopStarted) * 1000,
                error: error.localizedDescription
            )
        }
    }

    private static func describe(_ exit: AgentToolLoop.Exit) -> String {
        switch exit {
        case .finalResponse: return "finalResponse"
        case .endedBySurface: return "endedBySurface"
        case .toolRejected: return "toolRejected"
        case .iterationCapReached: return "iterationCapReached"
        case .cancelled: return "cancelled"
        case .overBudget: return "overBudget"
        case .emptyResponseExhausted: return "emptyResponseExhausted"
        case .lengthExhausted: return "lengthExhausted"
        case .truncatedToolCallExhausted: return "truncatedToolCallExhausted"
        case .repetitionLoopExhausted: return "repetitionLoopExhausted"
        case .incompleteReasoningExhausted: return "incompleteReasoningExhausted"
        }
    }
}

/// The person's latest words in an eval run, read by tool calls that may run
/// off the main actor.
private final class EvalTurnText: @unchecked Sendable {
    private let lock = NSLock()
    private var text: String

    init(_ text: String) { self.text = text }

    var value: String { lock.withLock { text } }
    func set(_ text: String) { lock.withLock { self.text = text } }
}
