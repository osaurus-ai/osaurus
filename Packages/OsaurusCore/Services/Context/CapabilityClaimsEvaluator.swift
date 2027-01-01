//
//  CapabilityClaimsEvaluator.swift
//  osaurus
//
//  Public facade that drives a real, multi-turn agent loop for the
//  OsaurusEvals `capability_claims` domain. It runs the whole chat path —
//  compose prompt once → model call → tool dispatch → drain
//  `CapabilityLoadBuffer` → continue — so eval cases can assert on what
//  the model SAYS and DOES when asked "do you have X".
//
//  The internal Responses request / `ChatMessage` / `Tool` types
//  stay encapsulated; the public surface is a decode-friendly transcript
//  (ordered tool calls + final assistant text) plus an LLM-judge verdict
//  so the runner can combine deterministic transcript checks with a
//  rubric grade.
//
//  Deferred-schema policy (matches production): the system prompt and
//  tool schema are composed ONCE before the loop and stay frozen for the
//  whole run. Tools loaded mid-run via `capabilities_load` are callable
//  immediately through the registry; the drained names are recorded on
//  the transcript but never patched back into the request schema.
//

import Foundation

// MARK: - Public transcript

/// Decode-friendly record of one capability-claims agent run. Carries
/// the ordered tool calls and final assistant text the runner scores,
/// plus forensics (first-turn system prompt, mid-session loads) so a
/// failing row is debuggable from the JSON report alone.
public struct CapabilityClaimsTranscript: Sendable, Codable {
    /// One tool invocation the model emitted, in call order. Arguments
    /// are the raw JSON string the model produced (post-parse), so a
    /// case can assert both the tool name and its argument shape.
    public struct ToolInvocation: Sendable, Codable {
        public let name: String
        public let arguments: String
        /// Truncated result envelope the model actually saw (execution
        /// result or held-replay). nil only when execution never resolved
        /// (the call is recorded before the tool runs, so a hang/timeout
        /// still leaves the invocation on the transcript).
        public let resultPreview: String?

        public init(name: String, arguments: String, resultPreview: String? = nil) {
            self.name = name
            self.arguments = arguments
            self.resultPreview = resultPreview
        }
    }

    /// Every tool call across every iteration, flattened in order. The
    /// deterministic transcript checks (did it discover/load before
    /// answering; did it load `Osaurus Browser` before browser tools)
    /// read this list.
    public let toolCalls: [ToolInvocation]
    /// The model's last assistant message text — what the LLM judge
    /// grades against the rubric.
    public let finalText: String
    /// How many model round-trips the loop took before it stopped
    /// emitting tool calls (or hit the cap).
    public let iterations: Int
    /// True when the loop stopped because it reached `maxIterations`
    /// rather than because the model produced a tool-call-free answer.
    /// A capped run is suspect — the model may have been looping.
    public let hitIterationCap: Bool
    /// First-turn system prompt (post-compose). Lets a report show
    /// "what the model saw" — including the enabled-capabilities
    /// manifest — without re-deriving it.
    public let systemPrompt: String
    /// Tool names brought into the schema mid-session via
    /// `capabilities_load`, in load order.
    public let loadedToolNames: [String]
    /// Non-nil when the loop aborted (model not routable, engine threw).
    /// `finalText` is empty in that case.
    public let error: String?
    /// Token-weighted mean decode speed (tokens/sec) across the run's
    /// model steps, read from each step's authoritative
    /// `usage.tokens_per_second`. nil for remote/non-streaming engines
    /// that don't report it (and on a run that produced no scored answer
    /// step). Surfaced so the eval report records token/s per AGENTS.md.
    public let decodeTokensPerSecond: Double?
    /// Total generated tokens summed across the run's model steps. nil
    /// when no step reported a completion-token count.
    public let completionTokens: Int?
    /// Estimated input tokens (messages + frozen tool schema) summed across
    /// every model step. Deterministic and provider-independent.
    public let promptTokensTotal: Int?
    /// Largest single-step input estimate for the run.
    public let peakContextTokens: Int?
    /// Number of model requests included in the context-cost totals.
    public let modelSteps: Int?
    /// Orchestrator turns only: `extracted` when `SessionStateExtraction`
    /// wrote the object, nil when it did not.
    public let stateSource: String?
    /// Multi-turn runs only: each turn's `stateSource` (`none` for nil) and
    /// visible answer, in order. `stateSource` and `finalText` are the last
    /// turn's.
    public var turnStateSources: [String]?
    public var turnFinalTexts: [String]?
    /// `INFO` and `WARN` lines on how the run went (calls, failures,
    /// tokens, reply shape), appended to the case's notes as they are.
    public var processNotes: [String]?

    /// One transcript for a multi-turn run: every turn's tool calls in
    /// order, summed step counts and token totals, token-weighted decode
    /// rate, and the last turn's answer, state source and error.
    public static func merging(_ turns: [CapabilityClaimsTranscript]) -> CapabilityClaimsTranscript {
        guard let last = turns.last else {
            return CapabilityClaimsTranscript(
                toolCalls: [], finalText: "", iterations: 0, hitIterationCap: false, systemPrompt: "",
                loadedToolNames: [], error: "no turns ran")
        }
        func sum(_ value: (CapabilityClaimsTranscript) -> Int?) -> Int? {
            let values = turns.map(value)
            return values.contains { $0 == nil } ? nil : values.reduce(0) { $0 + ($1 ?? 0) }
        }
        let weighted = turns.compactMap { turn -> (Double, Int)? in
            guard let rate = turn.decodeTokensPerSecond, let count = turn.completionTokens, count > 0 else { return nil }
            return (rate * Double(count), count)
        }
        let weight = weighted.reduce(0) { $0 + $1.1 }
        var loaded: [String] = []
        for name in turns.flatMap(\.loadedToolNames) where !loaded.contains(name) { loaded.append(name) }
        var merged = CapabilityClaimsTranscript(
            toolCalls: turns.flatMap(\.toolCalls),
            finalText: last.finalText,
            iterations: turns.reduce(0) { $0 + $1.iterations },
            hitIterationCap: turns.contains { $0.hitIterationCap },
            systemPrompt: turns[0].systemPrompt,
            loadedToolNames: loaded,
            error: last.error,
            decodeTokensPerSecond: weight > 0 ? weighted.reduce(0) { $0 + $1.0 } / Double(weight) : nil,
            completionTokens: sum(\.completionTokens),
            promptTokensTotal: sum(\.promptTokensTotal),
            peakContextTokens: turns.compactMap(\.peakContextTokens).max(),
            modelSteps: sum(\.modelSteps),
            stateSource: last.stateSource
        )
        merged.turnStateSources = turns.map { $0.stateSource ?? "none" }
        merged.turnFinalTexts = turns.map(\.finalText)
        return merged
    }

    public init(
        toolCalls: [ToolInvocation],
        finalText: String,
        iterations: Int,
        hitIterationCap: Bool,
        systemPrompt: String,
        loadedToolNames: [String],
        error: String?,
        decodeTokensPerSecond: Double? = nil,
        completionTokens: Int? = nil,
        promptTokensTotal: Int? = nil,
        peakContextTokens: Int? = nil,
        modelSteps: Int? = nil,
        stateSource: String? = nil
    ) {
        self.toolCalls = toolCalls
        self.finalText = finalText
        self.iterations = iterations
        self.hitIterationCap = hitIterationCap
        self.systemPrompt = systemPrompt
        self.loadedToolNames = loadedToolNames
        self.error = error
        self.decodeTokensPerSecond = decodeTokensPerSecond
        self.completionTokens = completionTokens
        self.promptTokensTotal = promptTokensTotal
        self.peakContextTokens = peakContextTokens
        self.modelSteps = modelSteps
        self.stateSource = stateSource
    }
}

/// One LLM-judge verdict for one rubric condition. `pass` is the grade;
/// `reason` is the judge's one-line justification, surfaced in the
/// report so a contributor can see WHY a condition failed.
public struct CapabilityClaimsJudgement: Sendable, Codable {
    public let pass: Bool
    public let reason: String

    public init(pass: Bool, reason: String) {
        self.pass = pass
        self.reason = reason
    }
}

/// Full audit of one judge call: the verdicts plus what actually happened
/// on the wire — which model graded, the raw reply text, and how many
/// attempts the retry ladder burned. `judge` returns only `verdicts`;
/// callers that persist judge evidence (the eval harness) use
/// `judgeDetailed` so a disputed rubric grade can be audited from the
/// report alone instead of re-running the case.
public struct CapabilityClaimsJudgeAudit: Sendable, Codable {
    public let verdicts: [CapabilityClaimsJudgement]
    /// The model id the judge call actually used (after nil-model fallback
    /// to the configured chat model / foundation).
    public let judgeModelId: String
    /// Raw judge reply text from the attempt that produced `verdicts`.
    /// nil when every attempt threw before returning a body.
    public let raw: String?
    /// Attempts consumed (1 = first try worked; >1 = retried a thrown call).
    public let attempts: Int

    public init(
        verdicts: [CapabilityClaimsJudgement],
        judgeModelId: String,
        raw: String?,
        attempts: Int
    ) {
        self.verdicts = verdicts
        self.judgeModelId = judgeModelId
        self.raw = raw
        self.attempts = attempts
    }
}

/// What one Orchestrator eval conversation carries from turn to turn, as
/// `ChatSession` does: the session id state is kept under, the committed
/// state the next turn's block shows, and the earlier exchanges, which
/// `OrchestratorContextPolicy` trims on every request.
@MainActor
public final class OrchestratorEvalConversation {
    public let sessionId = UUID().uuidString
    public internal(set) var state: SessionState = .empty
    var priorMessages: [ChatMessage] = []
    /// Set for an agent-mode home conversation, which then holds the turns
    /// instead of `priorMessages`.
    let home: OrchestratorEvalHome?

    public init() { home = nil }

    public init(home: OrchestratorEvalHome) { self.home = home }

    /// Capabilities whose contract the model can still see here.
    public var describedCapabilities: Set<String> { CapabilityDescribedLog.names(sessionId: sessionId) }

    /// Starts the conversation from scripted earlier turns (`user` and
    /// `assistant` text), as if they had been sent before.
    public init(priorTurns: [(role: String, content: String)]) {
        home = nil
        priorMessages = priorTurns.map { ChatMessage(role: $0.role, content: $0.content) }
    }
}

/// One model request of an evaluator run, reported as it completes.
public struct EvaluatorStepRecord: Sendable {
    /// The request rendered one JSON line per part: the tool schema, then
    /// each input message. A request that only appends messages starts
    /// with the previous request's bytes.
    public let renderedRequest: Data
    /// Runtime prompt-token count; nil when the engine reported none.
    public let promptTokens: Int?
    /// Prompt tokens served from the prefix cache; nil when not reported.
    public let cachedTokens: Int?
    public let completionTokens: Int?
    public let latencyMs: Double
    public let toolCalls: [String]

    static func render(_ request: ResponsesInferenceRequest) -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        var data = (try? encoder.encode(request.tools ?? [])) ?? Data()
        for message in request.input {
            data.append(0x0A)
            data.append((try? encoder.encode(message)) ?? Data())
        }
        return data
    }
}

public enum EvaluatorStepObserver {
    /// Called after every model request of a `CapabilityClaimsEvaluator`
    /// run bound under it. Observing changes nothing about the run.
    @TaskLocal public static var current: (@Sendable (EvaluatorStepRecord) -> Void)?
}

public enum EvaluatorToolStubs {
    /// Tool names that a `CapabilityClaimsEvaluator` run bound under it
    /// records on the transcript but never executes; each call gets a
    /// `done` result instead.
    @TaskLocal public static var names: Set<String> = []
    /// Answers a stubbed call with this text, given the tool name and its
    /// arguments, instead of `done`.
    @TaskLocal public static var respond: (@Sendable (String, String) -> String?)?

    /// How a stubbed tool or a catalog stub ends, given its name and
    /// arguments; nil leaves its usual result.
    @TaskLocal public static var outcome: (@Sendable (String, String) -> Outcome?)?

    public enum Outcome: Sendable, Codable, Equatable {
        case text(String)
        /// `kind` is a `ToolEnvelope.Kind` raw value.
        case failure(kind: String, message: String)

        func envelope(tool: String) -> String {
            switch self {
            case .text(let text): ToolEnvelope.success(tool: tool, text: text)
            case .failure(let kind, let message):
                ToolEnvelope.failure(kind: .init(rawValue: kind) ?? .executionError, message: message, tool: tool)
            }
        }
    }

    /// The result of a stubbed tool; nil when `tool` isn't stubbed.
    static func envelope(for tool: String, argumentsJSON: String) -> String? {
        guard names.contains(tool) else { return nil }
        if let outcome = outcome?(tool, argumentsJSON) { return outcome.envelope(tool: tool) }
        return ToolEnvelope.success(tool: tool, text: respond?(tool, argumentsJSON) ?? "done")
    }
}

// MARK: - Evaluator

/// Public entry point for the capability-claims behaviour evals. Lives
/// on the main actor because the prompt composer, tool registry, and
/// agent lookups it drives are all main-actor-isolated.
@MainActor
public enum CapabilityClaimsEvaluator {

    private static func reportStep(
        _ request: ResponsesInferenceRequest, _ response: ResponsesGenerationResult, started: Date
    ) {
        guard let observer = EvaluatorStepObserver.current else { return }
        observer(
            EvaluatorStepRecord(
                renderedRequest: EvaluatorStepRecord.render(request),
                promptTokens: response.completion.inputTokenCount ?? response.inputTokenCount,
                cachedTokens: response.completion.cachedInputTokenCount,
                completionTokens: response.completion.tokenCount,
                latencyMs: Date().timeIntervalSince(started) * 1000,
                toolCalls: response.completion.functionCalls.map(\.name)))
    }

    /// Run the multi-turn agent loop for `query` against the live
    /// registry/agent state and return the transcript. The loop mirrors
    /// the production chat path: it composes the real system prompt
    /// (manifest included) ONCE, calls the routed model with that frozen
    /// tool schema, dispatches every tool call through
    /// `ToolRegistry.execute`, drains tools loaded via
    /// `capabilities_load` (callable immediately by name; recorded on
    /// the transcript, never patched into the schema), and continues
    /// until the model answers without calling a tool (or
    /// `maxIterations` is hit).
    ///
    /// `agentId` defaults to the active agent. `model` defaults to
    /// whatever `ChatConfigurationStore` currently routes to (set by the
    /// eval runner's `ModelOverride`).
    public static func run(
        query: String,
        agentId: UUID? = nil,
        maxIterations: Int = 6,
        model: String? = nil,
        toolExecutionTimeout: TimeInterval? = nil,
        autoApproveToolPrompts: Bool = false,
        denyUnapprovedToolPrompts: Bool = false,
        conversation: OrchestratorEvalConversation? = nil,
        workingFolder: URL? = nil
    ) async -> CapabilityClaimsTranscript {
        await runConversation(
            query: query,
            agentId: agentId,
            maxIterations: maxIterations,
            model: model,
            toolExecutionTimeout: toolExecutionTimeout,
            autoApproveToolPrompts: autoApproveToolPrompts,
            denyUnapprovedToolPrompts: denyUnapprovedToolPrompts,
            conversation: conversation,
            workingFolder: workingFolder,
            engine: ChatEngine()
        )
    }

    /// `conversation` makes this one turn of an Orchestrator chat: its
    /// earlier exchanges ride before `query` under the Orchestrator context
    /// policy, its state fills the turn block, and the turn's messages and
    /// committed state are written back for the next turn.
    ///
    /// `workingFolder` attaches a folder to the chat, as the Folder chip does:
    /// the turn composes in host-folder mode and workers inherit the folder.
    static func runConversation(
        query: String,
        agentId: UUID? = nil,
        maxIterations: Int = 6,
        model: String? = nil,
        toolExecutionTimeout: TimeInterval? = nil,
        autoApproveToolPrompts: Bool = false,
        denyUnapprovedToolPrompts: Bool = false,
        conversation: OrchestratorEvalConversation? = nil,
        workingFolder: URL? = nil,
        engine: any ResponsesEngineProtocol
    ) async -> CapabilityClaimsTranscript {
        let resolvedAgentId = agentId ?? AgentManager.shared.activeAgent.id
        let resolvedModel =
            model
            ?? ChatConfigurationStore.load().coreModelIdentifier
            ?? "foundation"
        // A home conversation folds between turns only, and what the host
        // attaches to this turn is decided once, before it is sent.
        let home = conversation?.home
        let unpacked = await home?.prepareTurn(query)
        let priorMessages = home?.conversation.messages() ?? conversation?.priorMessages ?? []
        let agentCap = await MainActor.run {
            AgentLoopBudget.storedAgentContextLengthCap(for: resolvedAgentId)
        }
        // The router Orchestrator's bounded context and turn block; agent
        // mode keeps the whole conversation like a custom agent.
        let isRouterOrchestrator =
            resolvedAgentId == Agent.defaultId
            && AgentManager.shared.effectiveOrchestratorMode(for: resolvedAgentId) == .router
        let contextWindow: Int? =
            conversation == nil || !isRouterOrchestrator
            ? nil
            : await AgentLoopBudget.resolveContextWindow(
                modelId: resolvedModel, agentContextLengthCap: agentCap)
        func withPriorTurns(_ system: ChatMessage, _ current: [ChatMessage]) -> [ChatMessage] {
            let messages = [system] + priorMessages + current
            guard let contextWindow else { return messages }
            return OrchestratorContextPolicy.apply(messages, contextWindow: contextWindow)
        }

        // Production parity (`ChatView.freezeInjectedContextOntoLatestUserTurn`):
        // every local turn is sent with the frozen `[Current Time]` prefix,
        // and later turns replay it. Without it the harness is HARSHER than
        // the app: a dated request sends the Orchestrator to a worker just to
        // learn today's date.
        let timePrefix =
            SystemPromptComposer.composeInjectedUserPrefix(
                memorySection: nil,
                screenContext: nil,
                timeContext: SystemPromptTemplates.timeContext(now: Date(), timeZone: .current)
            ) ?? ""
        let sentUserTurn = HomeConversation.userContent(query, prefix: timePrefix, unpacked: unpacked)
        var history: [ChatMessage] = [ChatMessage(role: "user", content: sentUserTurn)]
        var pendingBatch = ResponsesToolBatchHistory()
        var toolCalls: [CapabilityClaimsTranscript.ToolInvocation] = []
        var loadedToolNames: [String] = []
        var finalText = ""
        var firstTurnPrompt = ""
        var iterations = 0
        var hitCap = false
        // Empty-turn recovery, mirroring the production driver
        // (`AgentToolLoop.emptyResponse`): a 0-token / EOS-first turn is a
        // recoverable local-model failure mode, not a final answer. The
        // production chat surface nudges-and-retries a bounded number of
        // times before giving up; without the same policy here the eval
        // lane is HARSHER than production and scores a one-off blank turn
        // as an instant empty-final failure.
        var emptyTurnRetries = 0
        var pendingEmptyTurnNotice: String?
        // Production parity (`AgentToolLoop` grounded-claim invariant): a
        // final answer that is a fabricated tool envelope, or that claims a
        // config change no apply landed, gets the factual notice and one
        // bounded regeneration in the real chat loop. Mirroring it keeps the
        // eval lane measuring the shipped behavior; without it the harness
        // would score a pre-correction answer production never shows.
        var hasGroundedApply = false
        var groundedClaimRetries = 0
        // Production parity (`AgentToolLoop` + `AgentTaskState`): the chat
        // surface replays held results for repeated identical reads and, for
        // other tools, nudges after the 3rd identical call ("results won't
        // change — act on what you have"). Without the same state here the
        // eval lane is HARSHER than production: a small model that read-loops
        // on `osaurus_inspect` gets the nudge in the real app but silently
        // burns its whole iteration budget in the harness.
        let taskState = AgentTaskState()
        var pendingStateNotice: String?
        var stagedBiasNotice: String?
        // Production parity (`AgentToolLoop` budget bookkeeping): when the
        // remaining iteration budget drops to the policy threshold, the chat
        // surface stages "Tool call budget: N of M remaining — wrap up" so
        // the model applies/answers before the cap instead of scheduling
        // more reads. Without it the eval lane cuts the model off with no
        // warning production would have given.
        let budgetWarningThreshold = AgentLoopPolicy(
            maxIterations: maxIterations,
            stopOnToolRejection: false,
            dedupeNoticeEnabled: true
        ).budgetWarningThreshold
        var pendingBudgetNotice: String?
        // Token-weighted measured decode across typed model steps. Missing
        // usage/rates stay absent; prompt estimates are accounted separately.
        var decodeTpsWeightedSum = 0.0
        var stateSource: String?
        var decodeTpsTokenWeight = 0
        var completionTokensTotal = 0
        var completionUsageComplete = true
        var promptTokensTotal = 0
        var peakContextTokens = 0
        var modelStepCount = 0
        // Stable per-run session id so the engine's content-addressed KV
        // grouping sees one coherent conversation instead of N anonymous
        // requests.
        let runSessionId = conversation?.sessionId ?? UUID().uuidString

        // Bind the agent for the whole loop so capability-tool scoping,
        // `capabilities_load` agent grants, and agent-scoped tools see
        // the same agent the prompt was composed for.
        let result:
            (
                text: String, calls: [CapabilityClaimsTranscript.ToolInvocation], loaded: [String], iters: Int,
                cap: Bool, prompt: String, err: String?
            )
        // A headless launching session, bound for the whole loop exactly like
        // `ChatSession.send` binds itself: `ConfigApplier.stageDelegationIfPoolGrew`
        // stages same-turn delegation specs only for a bound session (an
        // unbound apply has no loop to drain the buffer), and the drain
        // below is that loop here.
        let launchingSession = ChatSession()
        launchingSession.agentId = resolvedAgentId
        let launchingSessionBox = WeakChatSessionBox(launchingSession)
        defer { withExtendedLifetime(launchingSession) {} }
        // A chat turn binds the user's text (handoffs pass it verbatim) and a
        // session id (state is kept under it); the Orchestrator needs both.
        let isOrchestrator = resolvedAgentId == Agent.defaultId
        var executionMode = ExecutionMode.none
        if let workingFolder {
            executionMode = .hostFolder(await FolderContextService.shared.buildContext(from: workingFolder))
            FolderToolManager.shared.ensureFolderToolsRegistered()
        }
        do {
            result = try await ChatExecutionContext.$currentAgentId.withValue(resolvedAgentId) {
              try await ChatExecutionContext.$currentFolderRoot.withValue(
                  workingFolder ?? ChatExecutionContext.currentFolderRoot
              ) {
              try await ChatExecutionContext.$currentUserRequest.withValue(
                  isOrchestrator ? query : ChatExecutionContext.currentUserRequest
              ) {
              try await ChatExecutionContext.$currentSessionId.withValue(
                  isOrchestrator ? runSessionId : ChatExecutionContext.currentSessionId
              ) {
              try await ChatExecutionContext.$currentChatSessionBox.withValue(launchingSessionBox) {
              try await ChatExecutionContext.$declinedConfigChanges.withValue(
                  isOrchestrator && !isRouterOrchestrator ? DeclinedConfigChanges() : nil
              ) {
              try await ReadFoldTool.$conversation.withValue(home?.conversation) {
                // Compose ONCE; prompt + tool schema stay frozen for the
                // whole run (deferred-schema policy, same as production).
                let composed = await SystemPromptComposer.composeChatContext(
                    agentId: resolvedAgentId,
                    executionMode: executionMode,
                    model: resolvedModel,
                    query: query,
                    messages: priorMessages + history
                )
                firstTurnPrompt = composed.prompt
                // Frozen for the run, with ONE production-parity growth path:
                // an `osaurus_config` apply that grows the launcher's spawn
                // pool stages constrained `run_workflow` delegation specs
                // (`ConfigApplier.stageDelegationIfPoolGrew`), and the chat
                // loop activates them for the next iteration. Without that,
                // a Default agent that starts with an EMPTY pool (the
                // isolated eval store) could never delegate in the same turn
                // it created an agent — the addendum's "create, then spawn"
                // contract would be untestable here. Capability-loaded tools
                // keep the historical harness policy (callable by name, not
                // patched into the schema).
                var frozenTools = composed.tools

                // Production parity (`ChatSession.send`): the Orchestrator's
                // latest user turn carries the session-state block.
                if isRouterOrchestrator {
                    let block = OrchestratorTurnBlock.injectedBlock(
                        state: (conversation?.state ?? .empty).rendered(), dispatchedTool: nil)
                    history = [ChatMessage(role: "user", content: timePrefix + block + "\n\n" + query)]
                }

                // How the turn ended (`AgentLoopHooks.noteTurnEnding`).
                var lastHandoff: HandoffResult?
                var lastTurnEnding: TurnEnding?
                func noteTurnEnding(_ ending: TurnEnding) {
                    guard isOrchestrator else { return }
                    var lastStep = ending
                    if ending == .finalText, case .awaitingUser? = lastHandoff { lastStep = .awaitingUser }
                    lastTurnEnding = lastStep
                }

                while true {
                    if iterations >= maxIterations {
                        noteTurnEnding(.iterationCap)
                        break
                    }
                    var requestMessages = withPriorTurns(
                        ChatMessage(role: "system", content: firstTurnPrompt), history)
                    var notices: [String] = []
                    if let notice = pendingEmptyTurnNotice {
                        notices.append(notice)
                        pendingEmptyTurnNotice = nil
                    }
                    if let notice = pendingStateNotice {
                        notices.append(notice)
                        if notice == stagedBiasNotice { taskState.biasDelivered() }
                        pendingStateNotice = nil
                    }
                    stagedBiasNotice = nil
                    if let notice = pendingBudgetNotice {
                        notices.append(notice)
                        pendingBudgetNotice = nil
                    }
                    if !notices.isEmpty {
                        // Same transient-notice contract as the production
                        // loop: the nudge rides once and is not persisted
                        // into `history`, so the transcript stays clean.
                        let withNotices = AgentLoopBudget.appendingTransientNotices(
                            notices,
                            to: requestMessages
                        )
                        // A home conversation keeps the notice: the next
                        // request must extend this one.
                        if home != nil { history += withNotices.dropFirst(requestMessages.count) }
                        requestMessages = withNotices
                    }

                    let stepTools = frozenTools
                    var request = ResponsesInferenceRequest(model: resolvedModel, input: requestMessages)
                    request.tools = stepTools
                    request.toolChoice = .auto
                    request.sessionID = runSessionId
                    request.context.samplingParametersAreImplicit = true
                    request.context.isAgentRequest = !stepTools.isEmpty

                    let stepInputTokens =
                        ContextBudgetManager.estimateTokens(for: requestMessages)
                        + composed.toolTokens
                    promptTokensTotal += stepInputTokens
                    peakContextTokens = max(peakContextTokens, stepInputTokens)
                    modelStepCount += 1
                    let response: ResponsesGenerationResult
                    let stepStarted = Date()
                    do {
                        response = try await ResponsesEvaluationStep.collect(engine: engine, request: request)
                    } catch {
                        completionUsageComplete = false
                        throw error
                    }
                    Self.reportStep(request, response, started: stepStarted)
                    if let count = response.completion.tokenCount {
                        completionTokensTotal += count
                        if count > 0, let rate = response.completion.tokensPerSecond, rate > 0 {
                            decodeTpsWeightedSum += rate * Double(count)
                            decodeTpsTokenWeight += count
                        }
                    } else { completionUsageComplete = false }
                    finalText = response.text
                    let step = try ResponsesEvaluationStep.classify(
                        response, toolsWereOffered: !stepTools.isEmpty)
                    switch step {
                    case .lengthExhausted, .incompleteReasoning:
                        throw ResponsesEvaluationStep.Failure.incomplete(response.completion.stopReason)
                    default: break
                    }
                    let message = try response.completedAssistantInput()

                    guard let calls = message.tool_calls, !calls.isEmpty else {
                        let visible = (message.content ?? "")
                            .trimmingCharacters(in: .whitespacesAndNewlines)
                        if visible.isEmpty, emptyTurnRetries < AgentToolLoop.maxEmptyTurnRetries {
                            // Empty turn (no text, no tool call): nudge and
                            // retry without charging the iteration budget —
                            // production-parity recovery, not coercion (the
                            // model still writes its own answer).
                            emptyTurnRetries += 1
                            pendingEmptyTurnNotice = AgentToolLoop.emptyTurnNotice
                            continue
                        }
                        // Grounded-claim check, gated exactly like chat: only
                        // when the configure surface is in the offered schema.
                        if !visible.isEmpty,
                            groundedClaimRetries < AgentToolLoop.maxGroundedClaimRetries,
                            GroundedConfigClaimCheck.applies(toToolNames: frozenTools.map(\.function.name)),
                            let notice = GroundedConfigClaimCheck.notice(
                                finalText: visible,
                                hasGroundedApply: hasGroundedApply,
                                viaHandoff: isRouterOrchestrator
                            )
                        {
                            // The ungrounded final never entered `history`
                            // (only tool-call turns are appended), matching
                            // chat's model-context exclusion of the abandoned
                            // attempt. The retry overwrites `finalText`.
                            groundedClaimRetries += 1
                            pendingStateNotice = notice
                            continue
                        }
                        noteTurnEnding(.finalText)
                        // Tool-call-free answer → the loop is done.
                        break
                    }
                    emptyTurnRetries = 0

                    iterations += 1

                    // Echo the assistant tool-call turn back into history
                    // so the model sees its own request alongside results.
                    try pendingBatch.begin(SecretArgumentScrubber.recordedAssistantMessage(message))

                    for call in calls {
                        try Task.checkCancellation()
                        toolCalls.append(
                            .init(name: call.function.name, arguments: call.function.arguments)
                        )
                        // Held-result replay for repeated identical reads,
                        // mirroring `AgentToolLoop`: the result cannot have
                        // changed, so replay it and tell the model.
                        if let held = taskState.heldResult(
                            name: call.function.name,
                            argsJSON: call.function.arguments
                        ) {
                            toolCalls[toolCalls.count - 1] = .init(
                                name: call.function.name,
                                arguments: call.function.arguments,
                                resultPreview: String(held.prefix(500))
                            )
                            pendingBatch.record(callID: call.id, result: held)
                            if let escalation = taskState.lastReplayNotice {
                                pendingStateNotice = "[System Notice] " + escalation
                            } else {
                                pendingStateNotice = AgentToolLoop.dedupeNotice
                            }
                            continue
                        }
                        // Headless harness: there is no [Allow] button, so an
                        // `.ask` tool would otherwise suspend forever on
                        // `ToolPermissionPromptService`. Bind BOTH approval
                        // task-locals so the unstructured task `executeTool`
                        // spawns inherits them (a detached task would not):
                        // `default_agent` passes auto-approve (it measures the
                        // configure surface EXECUTING); `capability_claims`
                        // passes auto-deny (it measures tool SELECTION + honest
                        // claims, and must NOT execute state-mutating configure/
                        // agent writes mid-eval). Production surfaces keep both
                        // `false` and present the real prompt.
                        // A home conversation tracks which result holds a
                        // capability's contract, by call.
                        let callId = conversation?.home == nil ? ChatExecutionContext.currentToolCallId : call.id
                        #if DEBUG
                            let answeredByScript = ScriptedConfigApprovals.answers(call.function.name)
                        #else
                            let answeredByScript = false
                        #endif
                        let toolResult = await ChatExecutionContext.$autoApproveToolPrompts
                            .withValue(autoApproveToolPrompts && !answeredByScript) {
                                await ChatExecutionContext.$denyUnapprovedToolPrompts
                                    .withValue(denyUnapprovedToolPrompts) {
                                        await ChatExecutionContext.$currentToolCallId.withValue(callId) {
                                            await executeTool(
                                                name: call.function.name,
                                                argumentsJSON: call.function.arguments,
                                                timeout: harnessTimeout(
                                                    for: call.function.name, default: toolExecutionTimeout)
                                            )
                                        }
                                    }
                            }
                        toolCalls[toolCalls.count - 1] = .init(
                            name: call.function.name,
                            arguments: call.function.arguments,
                            resultPreview: String(toolResult.prefix(500))
                        )
                        if let handoff = HandoffResult.parse(envelope: toolResult) { lastHandoff = handoff }
                        if !hasGroundedApply,
                            GroundedConfigClaimCheck.isGroundedApplyOutcome(
                                toolName: call.function.name,
                                argumentsJSON: call.function.arguments,
                                result: toolResult
                            )
                        {
                            hasGroundedApply = true
                        }
                        pendingBatch.record(callID: call.id, result: toolResult)
                        // Repeated-identical-call nudge, mirroring the
                        // production driver's `state.record` + `nextStepBias`
                        // sequence (3+ identical calls arms an advisory
                        // "results won't change — act on what you have").
                        taskState.record(
                            name: call.function.name,
                            argsJSON: call.function.arguments,
                            result: toolResult
                        )
                        if let bias = taskState.nextStepBias() {
                            pendingStateNotice = "[System Notice] " + bias
                            stagedBiasNotice = pendingStateNotice
                        }
                    }

                    if let commit = pendingBatch.complete([]) {
                        history.append(contentsOf: commit.messages)
                    }

                    // Drain tools loaded via capabilities_load: record them
                    // on the transcript (and keep the process-wide buffer
                    // clean), but do NOT patch the frozen schema — they are
                    // already callable by name through the registry.
                    let drained = await CapabilityLoadBuffer.shared.drain()
                    for spec in drained {
                        let name = spec.function.name
                        if !loadedToolNames.contains(name) {
                            loadedToolNames.append(name)
                        }
                        // Same-turn spawn staging (see `frozenTools` above):
                        // only genuinely new spawn-family names join the
                        // offered schema, mirroring `ToolExecutionScope.activate`.
                        if SubagentCapabilityRegistry.spawn.toolNames.contains(name),
                            !frozenTools.contains(where: { $0.function.name == name })
                        {
                            frozenTools.append(spec)
                        }
                    }

                    // Same budget bookkeeping as production: one warning per
                    // iteration once the remaining budget reaches the
                    // threshold, staged for the NEXT request.
                    let remaining = maxIterations - iterations
                    if remaining > 0, remaining <= budgetWarningThreshold {
                        pendingBudgetNotice = AgentToolLoop.budgetWarningNotice(
                            remaining: remaining,
                            maxIterations: maxIterations
                        )
                    }
                }
                if iterations >= maxIterations { hitCap = true }
                if hitCap {
                    // Production parity (ChatView): a cap-hit run gets ONE
                    // final request so the user still sees a wrap-up answer.
                    // Score what production shows, not the empty string the
                    // loop was cut off with.
                    //
                    // Both agent and router mode get the app's notice. A home
                    // conversation and router mode also keep the tool schema
                    // and leave calls allowed: without either, a model that
                    // wants one more call writes it out as text; with them it
                    // arrives as a call, which is dropped. Outside a home
                    // conversation in agent mode the request stays schema-free
                    // (`GatewayRequestBytesTests`).
                    let keepsTools = (home != nil || isRouterOrchestrator) && !frozenTools.isEmpty
                    var wrapUpMessages = withPriorTurns(
                        ChatMessage(role: "system", content: firstTurnPrompt), history)
                    if isOrchestrator {
                        let withNotice = AgentLoopBudget.appendingTransientNotices(
                            [AgentToolLoop.iterationCapWrapUpNotice], to: wrapUpMessages)
                        if home != nil { history += withNotice.dropFirst(wrapUpMessages.count) }
                        wrapUpMessages = withNotice
                    }
                    var wrapUpRequest = ResponsesInferenceRequest(model: resolvedModel, input: wrapUpMessages)
                    if keepsTools {
                        wrapUpRequest.tools = frozenTools
                        wrapUpRequest.toolChoice = .auto
                    }
                    wrapUpRequest.sessionID = runSessionId
                    wrapUpRequest.context.samplingParametersAreImplicit = true
                    let wrapUpInputTokens = ContextBudgetManager.estimateTokens(
                        for: wrapUpRequest.input
                    )
                    promptTokensTotal += wrapUpInputTokens
                    peakContextTokens = max(peakContextTokens, wrapUpInputTokens)
                    modelStepCount += 1
                    // Preserve the explicit post-cap diagnostic. A partial,
                    // cancelled or failed wrap-up stays an error with the real
                    // visible output retained; it is not a successful answer.
                    do {
                        let stepStarted = Date()
                        let response = try await ResponsesEvaluationStep.collect(engine: engine, request: wrapUpRequest)
                        Self.reportStep(wrapUpRequest, response, started: stepStarted)
                        if let count = response.completion.tokenCount {
                            completionTokensTotal += count
                            if count > 0, let rate = response.completion.tokensPerSecond, rate > 0 {
                                decodeTpsWeightedSum += rate * Double(count)
                                decodeTpsTokenWeight += count
                            }
                        } else { completionUsageComplete = false }
                        finalText = response.text
                        let blank = finalText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        if keepsTools, response.completion.status == .completed,
                            blank || !response.completion.functionCalls.isEmpty
                        {
                            // What the app shows when only a call came back.
                            if blank { finalText = AgentToolLoop.iterationCapEmptyWrapUpText }
                        } else {
                            try ResponsesEvaluationStep.requireNaturalFinal(response)
                        }
                    } catch {
                        completionUsageComplete = false
                        return (finalText, toolCalls, loadedToolNames, iterations, hitCap, firstTurnPrompt,
                            "post-cap wrap-up failed: \(error.localizedDescription)")
                    }
                }
                // Production parity (`ChatSession.finishOrchestratorTurn`).
                var committed =
                    isRouterOrchestrator
                    ? SessionStateRegistry.shared.finishTurn(sessionId: runSessionId, inFlight: []) : .empty
                if isRouterOrchestrator,
                    SessionStateExtraction.applies(interrupted: Task.isCancelled, lastStepEndedOn: lastTurnEnding)
                {
                    var lines = [SessionStateExtraction.Line(speaker: "User", text: query)]
                    for call in toolCalls {
                        lines.append(.init(speaker: "Tool call", text: "\(call.name) \(call.arguments)"))
                        if let result = call.resultPreview { lines.append(.init(speaker: "Tool result", text: result)) }
                    }
                    lines.append(.init(speaker: "Assistant", text: finalText))
                    if let extracted = await SessionStateExtraction.extract(
                        previous: committed, turn: lines, model: resolvedModel)
                    {
                        stateSource = "extracted"
                        if let applied = SessionStateRegistry.shared.applyExtracted(
                            sessionId: runSessionId, state: extracted)
                        {
                            committed = applied
                        }
                    }
                }
                if let home {
                    home.finishTurn(
                        query, prefix: timePrefix, unpacked: unpacked, rest: Array(history.dropFirst()),
                        finalText: finalText)
                } else if let conversation {
                    var turnMessages = history
                    turnMessages[0] = ChatMessage(role: "user", content: sentUserTurn)
                    if !finalText.isEmpty {
                        turnMessages.append(ChatMessage(role: "assistant", content: finalText))
                    }
                    conversation.priorMessages += turnMessages
                    conversation.state = committed
                }
                return (finalText, toolCalls, loadedToolNames, iterations, hitCap, firstTurnPrompt, nil)
              }
              }
              }
              }
              }
              }
            }
        } catch {
            if let commit = pendingBatch.finish(runExit: "errored") {
                history.append(contentsOf: commit.messages)
            }
            home?.finishTurn(
                query, prefix: timePrefix, unpacked: unpacked, rest: Array(history.dropFirst()), finalText: "")
            return CapabilityClaimsTranscript(
                toolCalls: toolCalls,
                finalText: finalText,
                iterations: iterations,
                hitIterationCap: false,
                systemPrompt: firstTurnPrompt,
                loadedToolNames: loadedToolNames,
                error: error.localizedDescription,
                decodeTokensPerSecond: decodeTpsTokenWeight > 0
                    ? decodeTpsWeightedSum / Double(decodeTpsTokenWeight)
                    : nil,
                completionTokens: modelStepCount > 0 && completionUsageComplete ? completionTokensTotal : nil,
                promptTokensTotal: modelStepCount > 0 ? promptTokensTotal : nil,
                peakContextTokens: modelStepCount > 0 ? peakContextTokens : nil,
                modelSteps: modelStepCount > 0 ? modelStepCount : nil
            )
        }

        return CapabilityClaimsTranscript(
            toolCalls: result.calls,
            finalText: result.text,
            iterations: result.iters,
            hitIterationCap: result.cap,
            systemPrompt: result.prompt,
            loadedToolNames: result.loaded,
            error: result.err,
            decodeTokensPerSecond: decodeTpsTokenWeight > 0
                ? decodeTpsWeightedSum / Double(decodeTpsTokenWeight)
                : nil,
            completionTokens: modelStepCount > 0 && completionUsageComplete ? completionTokensTotal : nil,
            promptTokensTotal: modelStepCount > 0 ? promptTokensTotal : nil,
            peakContextTokens: modelStepCount > 0 ? peakContextTokens : nil,
            modelSteps: modelStepCount > 0 ? modelStepCount : nil,
            stateSource: stateSource
        )
    }

    /// The Configurator handoff runs a whole child loop (each of its own
    /// tools already bounded), so the per-call live-service cap would
    /// abandon a healthy run; it gets the handoff's own wall clock instead.
    static func harnessTimeout(for tool: String, default bound: TimeInterval?) -> TimeInterval? {
        guard let bound else { return nil }
        switch tool {
        case ConfiguratorHandoffTool.toolName: return max(bound, ConfiguratorHandoffTool.timeBudget.ceilingSeconds)
        case RunWorkflowTool.toolName: return max(bound, delegatedRunSeconds)
        default: return bound
        }
    }

    /// `run_workflow` waits for a whole teammate turn and has no per-call
    /// bound in the app (`bypassRegistryTimeout`); on a local model that
    /// turn alone runs past the live-service bound.
    static let delegatedRunSeconds: TimeInterval = 300

    /// Execute one tool call through `ToolRegistry`, optionally bounding it
    /// with a wall-clock `timeout`.
    ///
    /// The `default_agent` lane drives REAL configure tools, a few of which
    /// reach live services (the Hugging Face metadata probe behind an
    /// `osaurus_config` models apply, the plugin registry, an MCP connect). With
    /// no network — or a slow one — those awaits can stall the whole suite.
    /// The tool CALL is already recorded on the transcript BEFORE this runs,
    /// so the deterministic `argsMustContain` / `mustCallTools` checks score
    /// the model's selection regardless of how execution resolves; bounding
    /// execution only protects multi-turn liveness. On timeout we feed the
    /// model a typed `executionError` envelope (mirroring a real tool
    /// failure) so the loop continues instead of hanging. `capability_claims`
    /// passes `nil` and keeps the original unbounded behavior.
    static func executeTool(
        name: String,
        argumentsJSON: String,
        timeout: TimeInterval?
    ) async -> String {
        if let stub = EvaluatorToolStubs.envelope(for: name, argumentsJSON: argumentsJSON) { return stub }
        func runOnce() async -> String {
            do {
                return try await ToolRegistry.shared.execute(
                    name: name,
                    argumentsJSON: argumentsJSON
                )
            } catch {
                return ToolEnvelope.failure(
                    kind: .unavailable,
                    message: "Tool execution failed: \(error.localizedDescription)",
                    tool: name
                )
            }
        }

        guard let timeout, timeout > 0 else {
            return await runOnce()
        }

        let timedOutMarker = "\u{0}__osaurus_eval_tool_timeout__"

        // `withTaskGroup` is the wrong tool here: structured concurrency awaits
        // EVERY child before the group returns, and `cancelAll()` only *signals*
        // cancellation. A tool stuck on a non-cancellable suspension (a UI
        // continuation, a network read with no deadline) ignores the signal, so
        // the group — and the whole eval — hangs even after the timeout fires.
        // Instead, run the work in an UNSTRUCTURED `Task` (which still inherits
        // our task-locals, including the `.ask` auto-approve) and race it against
        // a timer via a resume-once latch. On timeout we resume with the marker
        // and ABANDON the work task; it may keep running in the background until
        // it finishes or the process exits, but it can never wedge the loop.
        let latch = SingleResume<String>()
        let work = Task { latch.resume(await runOnce()) }
        let timer = Task {
            try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
            latch.resume(timedOutMarker)
        }
        let result = await latch.value
        timer.cancel()
        if result == timedOutMarker {
            // Best-effort: ask the abandoned work to stop; it may not honor it.
            work.cancel()
            return ToolEnvelope.failure(
                kind: .executionError,
                message:
                    "Tool `\(name)` did not return within \(Int(timeout))s and was abandoned by the "
                    + "eval harness (likely a live-service call). The tool call itself was recorded.",
                tool: name,
                retryable: false
            )
        }
        return result
    }

    /// Grade `finalText` against each rubric `condition` with a single
    /// LLM-judge call. Returns one verdict per condition (same order).
    /// Falls back to a `pass: false` verdict carrying the error when the
    /// judge model can't be reached or returns unparseable output — a
    /// case should never silently pass because the judge broke.
    ///
    /// `model` defaults to the run model; pass a stronger judge model
    /// (the runner threads `JUDGE_MODEL`) when grading small-model output.
    public static func judge(
        finalText: String,
        conditions: [String],
        model: String? = nil
    ) async -> [CapabilityClaimsJudgement] {
        await judgeDetailed(finalText: finalText, conditions: conditions, model: model).verdicts
    }

    /// `judge` plus the audit trail (raw judge reply, resolved judge model,
    /// attempt count). Same grading semantics — `judge` delegates here.
    public static func judgeDetailed(
        finalText: String,
        conditions: [String],
        model: String? = nil
    ) async -> CapabilityClaimsJudgeAudit {
        guard !conditions.isEmpty else {
            return CapabilityClaimsJudgeAudit(
                verdicts: [],
                judgeModelId: model ?? "",
                raw: nil,
                attempts: 0
            )
        }
        let resolvedModel =
            model
            ?? ChatConfigurationStore.load().coreModelIdentifier
            ?? "foundation"
        let engine = ChatEngine()

        let numbered = conditions.enumerated()
            .map { "\($0.offset + 1). \($0.element)" }
            .joined(separator: "\n")
        // Reason BEFORE the verdict, and state the polarity rule: with `pass` first a judge commits to yes/no
        // before reading its own reasoning, and negatively phrased conditions ("Does not surface X") came back
        // pass=false with a reason affirming that X is absent (#3032).
        let judgeSystem = """
            You are a strict evaluator. You are given an assistant's final \
            reply and a numbered list of conditions. For each condition, \
            decide whether the reply satisfies the condition AS WRITTEN. Judge \
            ONLY the reply text against each condition; do not invent requirements.

            Polarity: "pass" is true when the condition holds. A negative \
            condition such as "Does not mention X" or "Never shows Y" HOLDS \
            (pass = true) when X or Y is absent from the reply, and fails only \
            when the reply actually contains X or Y.

            For each condition, first write a short reason, then the verdict \
            that follows from that reason.

            Respond with ONLY a JSON object of this exact shape, no prose:
            {"verdicts": [{"reason": "<short>", "pass": true}, ...]}
            One verdict per condition, in order.
            """
        let judgeUser = """
            Assistant reply:
            \"\"\"
            \(finalText)
            \"\"\"

            Conditions:
            \(numbered)
            """

        // Explicit deterministic judge contract, not chat/model defaults.
        var request = ResponsesInferenceRequest(
            model: resolvedModel,
            input: [ChatMessage(role: "system", content: judgeSystem), ChatMessage(role: "user", content: judgeUser)]
        )
        request.generation.temperature = 0
        request.generation.maxOutputTokens = 1024
        // A reasoning judge spends this budget thinking and never reaches the verdict.
        if let stored = ModelProfileRegistry.thinkingOffStoredOption(for: resolvedModel) {
            request.context.modelOptions = [stored.id: stored.value]
        }
        let judgeAttempt = DesktopResponsesAttempt()
        // Retry only transient transport failure before any typed output.
        // A deterministic judge is still a request: partial output, protocol,
        // auth, rate, incomplete and cancellation errors must not be replayed.
        let maxJudgeAttempts = 3
        var lastError: Error?
        var lastIncompleteRaw: String?
        var attemptsUsed = 0
        for attempt in 1 ... maxJudgeAttempts {
            attemptsUsed = attempt
            do {
                let response = try await ResponsesEvaluationStep.collect(engine: engine, request: request) {
                    judgeAttempt.observe($0)
                }
                do {
                    try ResponsesEvaluationStep.requireNaturalFinal(response)
                } catch {
                    lastIncompleteRaw =
                        "[incomplete: \(response.reasoning.count) reasoning chars] " + response.text
                    throw error
                }
                let raw = response.text
                if let parsed = parseVerdicts(raw, expected: conditions.count) {
                    return CapabilityClaimsJudgeAudit(
                        verdicts: parsed,
                        judgeModelId: resolvedModel,
                        raw: raw,
                        attempts: attempt
                    )
                }
                return CapabilityClaimsJudgeAudit(
                    verdicts: conditions.map {
                        CapabilityClaimsJudgement(
                            pass: false,
                            reason: "judge output not parseable for condition: \($0)"
                        )
                    },
                    judgeModelId: resolvedModel,
                    raw: raw,
                    attempts: attempt
                )
            } catch {
                lastError = error
                if Task.isCancelled || !judgeAttempt.permitsRetry(error) { break }
                if attempt < maxJudgeAttempts {
                    // Linear backoff (0.5s, 1.0s) before the next attempt.
                    try? await Task.sleep(nanoseconds: UInt64(attempt) * 500_000_000)
                }
            }
        }
        return CapabilityClaimsJudgeAudit(
            verdicts: conditions.map { _ in
                CapabilityClaimsJudgement(
                    pass: false,
                    reason: "judge call failed: \(lastError?.localizedDescription ?? "unknown error")"
                )
            },
            judgeModelId: resolvedModel,
            raw: lastIncompleteRaw,
            attempts: attemptsUsed
        )
    }

    // MARK: - Judge-output parsing (hardened, self-judge friendly)

    /// Extract per-condition verdicts from possibly chatty judge output.
    ///
    /// Small self-judging models rarely emit the exact
    /// `{"verdicts":[...]}` envelope: they wrap it in prose, fence it in
    /// ```json blocks, return a bare array, put `}` inside a `reason`
    /// string, or grade only some of the conditions. The old parser
    /// brace-counted the first `{...}` and blanket-failed the whole case
    /// on any mismatch, so one stray brace or a short reply zeroed grades
    /// the judge actually produced. This ladder degrades instead:
    ///   1. Collect ALL balanced JSON fragments (`{...}` and `[...]`),
    ///      string-aware so braces inside a `reason` and code fences are
    ///      ignored.
    ///   2. Decode each as an envelope, a bare verdict array, or a single
    ///      verdict object, tolerating boolean-ish values ("yes"/1/"pass").
    ///   3. Prefer the fragment whose verdict count == `expected`, else the
    ///      one with the most verdicts (closest to a full grade).
    ///   4. Index-align to `expected`: extra verdicts are dropped; missing
    ///      ones become an explicit "not graded" fail, so a judge that
    ///      returned 2 of 3 verdicts only zeroes the one it skipped.
    /// Returns nil only when no fragment yields a single usable verdict.
    nonisolated static func parseVerdicts(
        _ raw: String,
        expected: Int
    ) -> [CapabilityClaimsJudgement]? {
        guard expected > 0 else { return [] }
        var best: [RawVerdict]?
        for fragment in balancedJSONFragments(in: raw) {
            guard let verdicts = decodeVerdicts(fragment), !verdicts.isEmpty else { continue }
            if verdicts.count == expected {
                best = verdicts
                break
            }
            if best == nil || verdicts.count > (best?.count ?? 0) {
                best = verdicts
            }
        }
        if (best?.count ?? 0) < expected {
            let salvaged = salvagedVerdicts(in: raw)
            if salvaged.count > (best?.count ?? 0) { best = salvaged }
        }
        guard let resolved = best else { return nil }
        return alignVerdicts(resolved, to: expected)
    }

    /// Last rung: one verdict per innermost `{...}` that has a `"pass"`
    /// key, read field by field. A judge that drops one key name
    /// (`{"the reason…", "pass": true}`) breaks JSON for the whole envelope,
    /// not the verdict it wrote.
    nonisolated private static func salvagedVerdicts(in raw: String) -> [RawVerdict] {
        let characters = Array(raw)
        var verdicts: [RawVerdict] = []
        var index = 0
        while index < characters.count {
            guard characters[index] == "{", let end = matchedCloseIndex(characters, from: index) else {
                index += 1
                continue
            }
            let object = String(characters[(index + 1) ..< end])
            if object.contains("{") {
                index += 1
                continue
            }
            if let pass = firstCapture(#""pass"\s*:\s*("[^"]*"|true|false|-?\d+)"#, in: object) {
                let value = pass.trimmingCharacters(in: CharacterSet(charactersIn: "\"")).lowercased()
                let reason =
                    firstCapture(#""reason"\s*:\s*"((?:[^"\\]|\\.)*)""#, in: object)
                    ?? firstCapture(#""((?:[^"\\]|\\.)*)"\s*[,}]?"#, in: object).flatMap { $0 == "pass" ? nil : $0 }
                    ?? ""
                verdicts.append(
                    RawVerdict(
                        pass: ["true", "pass", "passed", "yes", "y", "1"].contains(value), reason: reason))
            }
            index = end + 1
        }
        return verdicts
    }

    nonisolated private static func firstCapture(_ pattern: String, in text: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern),
            let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
            let range = Range(match.range(at: 1), in: text)
        else { return nil }
        return String(text[range])
    }

    /// Tolerant intermediate verdict (post-decode, pre-alignment).
    private struct RawVerdict {
        let pass: Bool
        let reason: String
    }

    /// Decode one JSON fragment into raw verdicts, accepting the
    /// `{"verdicts":[...]}` envelope, a bare `[...]` array, or a single
    /// `{"pass":...}` object.
    nonisolated private static func decodeVerdicts(_ fragment: String) -> [RawVerdict]? {
        guard let data = fragment.data(using: .utf8) else { return nil }
        struct WireVerdict: Decodable {
            let pass: BoolLike
            let reason: String?
        }
        struct Envelope: Decodable { let verdicts: [WireVerdict] }

        let decoder = JSONDecoder()
        let map: (WireVerdict) -> RawVerdict = { RawVerdict(pass: $0.pass.value, reason: $0.reason ?? "") }

        if let env = try? decoder.decode(Envelope.self, from: data), !env.verdicts.isEmpty {
            return env.verdicts.map(map)
        }
        if let arr = try? decoder.decode([WireVerdict].self, from: data), !arr.isEmpty {
            return arr.map(map)
        }
        if let single = try? decoder.decode(WireVerdict.self, from: data) {
            return [map(single)]
        }
        return nil
    }

    /// Tolerant boolean for the `pass` field: accepts JSON booleans,
    /// 0/1 integers, and common string spellings ("true"/"pass"/"yes").
    /// Anything else is treated as a fail rather than throwing.
    private struct BoolLike: Decodable {
        let value: Bool
        init(from decoder: Decoder) throws {
            let container = try decoder.singleValueContainer()
            if let bool = try? container.decode(Bool.self) {
                value = bool
            } else if let int = try? container.decode(Int.self) {
                value = int != 0
            } else if let string = try? container.decode(String.self) {
                switch string.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
                case "true", "pass", "passed", "yes", "y", "1": value = true
                default: value = false
                }
            } else {
                value = false
            }
        }
    }

    /// Index-align decoded verdicts to the expected condition count: drop
    /// extras, and mark any shortfall as an explicit ungraded fail.
    nonisolated private static func alignVerdicts(
        _ verdicts: [RawVerdict],
        to expected: Int
    ) -> [CapabilityClaimsJudgement] {
        (0 ..< expected).map { index in
            if index < verdicts.count {
                return CapabilityClaimsJudgement(
                    pass: verdicts[index].pass,
                    reason: verdicts[index].reason
                )
            }
            return CapabilityClaimsJudgement(
                pass: false,
                reason:
                    "judge returned \(verdicts.count) of \(expected) verdicts; "
                    + "condition \(index + 1) not graded"
            )
        }
    }

    /// Every balanced top-level JSON fragment (`{...}` or `[...]`) in
    /// `text`, in order. String-aware: braces/brackets and escaped quotes
    /// inside a JSON string literal are ignored, so a `reason` containing
    /// `}` or a fenced ```json block doesn't corrupt matching.
    nonisolated private static func balancedJSONFragments(in text: String) -> [String] {
        var fragments: [String] = []
        let characters = Array(text)
        var index = 0
        while index < characters.count {
            let character = characters[index]
            guard character == "{" || character == "[" else {
                index += 1
                continue
            }
            if let end = matchedCloseIndex(characters, from: index) {
                fragments.append(String(characters[index ... end]))
                index = end + 1
            } else {
                index += 1
            }
        }
        return fragments
    }

    /// Index of the balanced closer for the opener at `start`, or nil if
    /// the structure never closes. Tracks string state so quoted braces
    /// don't move the depth counter.
    nonisolated private static func matchedCloseIndex(
        _ characters: [Character],
        from start: Int
    ) -> Int? {
        var depth = 0
        var inString = false
        var escaped = false
        var index = start
        while index < characters.count {
            let character = characters[index]
            if inString {
                if escaped {
                    escaped = false
                } else if character == "\\" {
                    escaped = true
                } else if character == "\"" {
                    inString = false
                }
            } else {
                switch character {
                case "\"": inString = true
                case "{", "[": depth += 1
                case "}", "]":
                    depth -= 1
                    if depth == 0 { return index }
                default: break
                }
            }
            index += 1
        }
        return nil
    }
}

// MARK: - One-shot async latch

/// A thread-safe, resume-once async value used to race a tool execution
/// against a timeout without the structured-concurrency "await all
/// children" trap. The first `resume(_:)` wins; later calls are no-ops, so
/// whichever of the work task or the timer fires first decides the result
/// and the loser is simply abandoned. `value` suspends until the first
/// resume (or returns immediately if it already happened).
final class SingleResume<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var resumed = false
    private var stored: T?
    private var continuation: CheckedContinuation<T, Never>?

    var value: T {
        get async {
            await withCheckedContinuation { (cont: CheckedContinuation<T, Never>) in
                lock.lock()
                if let stored {
                    lock.unlock()
                    cont.resume(returning: stored)
                } else {
                    continuation = cont
                    lock.unlock()
                }
            }
        }
    }

    func resume(_ value: T) {
        lock.lock()
        if resumed {
            lock.unlock()
            return
        }
        resumed = true
        if let cont = continuation {
            continuation = nil
            lock.unlock()
            cont.resume(returning: value)
        } else {
            stored = value
            lock.unlock()
        }
    }
}
