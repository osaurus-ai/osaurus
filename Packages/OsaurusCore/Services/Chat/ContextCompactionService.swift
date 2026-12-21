//
//  ContextCompactionService.swift
//  osaurus
//
//  LLM-powered context compaction for chat sessions.
//
//  When a conversation outgrows the context window, this service asks the
//  compaction model to summarize the oldest turns. The result is a
//  `ConversationSummary` that replaces the covered turns in the OUTBOUND
//  message array only — the visible transcript is never rewritten. The
//  deterministic trimmer (`ContextBudgetManager` + `CompactionWatermark`)
//  remains the safety net beneath this: it still runs on whatever the
//  summary didn't reclaim.
//
//  Model resolution (`effectiveModelIdentifier`): the user-configured
//  compaction model (Models → Model Defaults → Compaction Model) wins; when none is
//  set, the chat's CURRENT model summarizes. Falling back to the resident
//  chat model means auto compaction never has to interrupt a send with a
//  model picker, and — because the target is the invoking parent —
//  `SubagentResidency` runs it in place with no swap or background-load
//  refusal. Remote models are allowed either way; they pass through the
//  Privacy Filter via `RemoteProviderService`. Only when NEITHER is known
//  do callers surface the model-selection dialog.
//

import Foundation
import os

private let logger = Logger(subsystem: "ai.osaurus", category: "context_compaction")

// MARK: - Errors / phases / UI state

enum ContextCompactionError: Error, LocalizedError, Equatable {
    /// No compaction model configured AND no chat model to fall back to —
    /// the caller should open the model-selection dialog.
    case needsModelSelection
    /// A model is configured but the router can't serve it right now.
    case modelUnavailable(String)
    /// The conversation is too short (or already fully covered by an
    /// existing summary) for compaction to reclaim anything.
    case nothingToCompact
    /// The model returned an empty/blank summary.
    case emptySummary
    /// A summary that costs at least as much context cannot reclaim anything.
    case summaryNotSmaller
    /// The summary hit the output limit before it finished; a partial summary
    /// is never applied over the conversation (#3036).
    case truncatedSummary(model: String, remote: Bool = false)
    case timedOut
    case phaseTimedOut(model: String, phase: CompactionDeadline.Phase, seconds: Int)
    /// The summarize request itself failed. Carries the model that ran so
    /// the dialog names it — the configured compaction model routes every
    /// chat's summary to the same provider, regardless of the chat model.
    case requestFailed(model: String, message: String)

    var errorDescription: String? {
        switch self {
        case .needsModelSelection:
            return "No compaction model is configured and no chat model is selected"
        case .modelUnavailable(let model):
            return "Compaction model '\(model)' is not available"
        case .nothingToCompact:
            return "Nothing to compact yet — the recent conversation is already as small as it can get"
        case .emptySummary:
            return "The compaction model returned an empty summary"
        case .summaryNotSmaller:
            return "The summary would not reduce context usage, so no conversation history was replaced"
        case .truncatedSummary(let model, let remote):
            if remote {
                return "'\(model)' hit its output limit before finishing the summary, so nothing was replaced. If it is a reasoning model, its server may be ignoring the request to turn reasoning off"
            }
            return "'\(model)' hit its output limit before finishing the summary, so nothing was replaced. Try a dedicated non-reasoning compaction model in Settings if this persists"
        case .timedOut:
            return "Context compaction timed out"
        case .phaseTimedOut(let model, let phase, let seconds):
            return "Context compaction timed out while \(phase.description) (\(seconds)s limit; model: \(model)). No summary was applied."
        case .requestFailed(let model, let message):
            return "Compaction model '\(model)' failed: \(message)"
        }
    }
}

/// Live progress phases surfaced in the compaction dialog / popover.
enum ContextCompactionPhase: Equatable, Sendable {
    case preparing
    case waitingForLocalWork
    case preparingModel
    case summarizing
    case restoringModel
    case applying

    var label: String {
        switch self {
        case .preparing: return L("Analyzing conversation…")
        case .waitingForLocalWork: return L("Waiting for other local work…")
        case .preparingModel: return L("Preparing the compaction model…")
        case .summarizing: return L("Summarizing older messages…")
        case .restoringModel: return L("Restoring the chat model…")
        case .applying: return L("Applying summary…")
        }
    }

    /// Coarse progress fraction for the dialog's progress bar.
    var progressFraction: Double {
        switch self {
        case .preparing: return 0.15
        case .waitingForLocalWork: return 0.2
        case .preparingModel: return 0.35
        case .summarizing: return 0.55
        case .restoringModel: return 0.85
        case .applying: return 0.9
        }
    }
}

/// Session-scoped compaction UI state, published by `ChatSession` and
/// rendered by the Context Budget popover and the compaction dialog.
enum ContextCompactionUIState: Equatable {
    case idle
    /// No model configured — the first-run dialog is asking the user to
    /// pick one before compaction can proceed.
    case needsModelSelection
    case running(ContextCompactionPhase)
    case completed(savedTokens: Int)
    case failed(message: String)

    var isRunning: Bool {
        if case .running = self { return true }
        return false
    }
}

// MARK: - Service

/// Stateless orchestration for one compaction run: boundary selection,
/// prompt assembly, model routing (through the same `ModelServiceRouter`
/// the rest of the app uses, so remote models get the Privacy Filter and
/// residency policy for free), and Insights tracing.
@MainActor
final class ContextCompactionService {
    static let shared = ContextCompactionService()

    private let localServices: [ModelService] = [FoundationModelService(), MLXService.shared]

    /// Recent user turns that preferably stay verbatim: the covered span ends
    /// at the second-from-last user turn, so the current exchange plus one
    /// full prior exchange survive in full. When that cut covers nothing
    /// (a conversation of only two exchanges), the boundary falls back to
    /// the last user turn — keeping just the current exchange — provided the
    /// covered span is token-heavy (see `minimumCoveredTokens`).
    static let recentUserTurnsToKeep = 2

    /// A covered span is worth an inference call when it has at least this
    /// many turns…
    static let minimumCoveredTurns = 4

    /// …or, for short-but-huge conversations (e.g. a pasted document plus a
    /// long answer), at least this many estimated tokens. Without this, a
    /// two-exchange chat sitting at 96% of the budget had no compactable
    /// span at all.
    static let minimumCoveredTokens = 4_000

    static let autoCompactionUsageThreshold = 0.85

    nonisolated private static let minimumSummaryMaxTokens = 1024
    nonisolated private static let defaultSummaryMaxTokens = 8192
    nonisolated private static let reasoningSummaryMaxTokens = 16384
    nonisolated private static let maximumSummaryMaxTokens = 32768
    nonisolated private static let summaryTemperature: Double = 0.2
    private static let timeoutSeconds: TimeInterval = 180

    private init() {}

    // MARK: Configuration

    static func configuredModelIdentifier() -> String? {
        ChatConfigurationStore.load().compactionModelIdentifier
    }

    /// The model a compaction run will actually use: the configured
    /// compaction model when set, otherwise `fallback` (the chat's current
    /// model). Nil only when neither is known — the one case that still
    /// needs the model-selection dialog. Blank strings count as unset.
    static func effectiveModelIdentifier(
        configured: String? = configuredModelIdentifier(),
        fallback: String?
    ) -> String? {
        if let configured, !configured.trimmingCharacters(in: .whitespaces).isEmpty {
            return configured
        }
        if let fallback, !fallback.trimmingCharacters(in: .whitespaces).isEmpty {
            return fallback
        }
        return nil
    }

    /// True when a run would use `fallback` rather than an explicit
    /// compaction model — drives the "uses the current chat model" copy in
    /// the Context Budget popover.
    static func usesChatModelFallback(configured: String? = configuredModelIdentifier()) -> Bool {
        guard let configured else { return true }
        return configured.trimmingCharacters(in: .whitespaces).isEmpty
    }

    /// Persist the user's model choice from the first-run dialog
    /// (load-modify-write, same contract as the Settings screen).
    static func saveConfiguredModel(identifier: String) {
        var cfg = ChatConfigurationStore.load()
        let parts = identifier.split(separator: "/", maxSplits: 1)
        if parts.count == 2 {
            cfg.compactionModelProvider = String(parts[0])
            cfg.compactionModelName = String(parts[1])
        } else {
            cfg.compactionModelProvider = nil
            cfg.compactionModelName = identifier
        }
        ChatConfigurationStore.save(cfg)
    }

    // MARK: Boundary selection

    /// Index into `turns` such that `turns[0..<cut]` is the span a new
    /// summary would cover, or nil when compaction has nothing useful to do.
    ///
    /// The cut preferably lands ON a user turn, so the covered span ends at
    /// a completed exchange and can never split an assistant tool-call from
    /// its tool results. The preferred cut is the second-from-last user turn
    /// (current exchange + one full prior exchange stay verbatim); when that
    /// covers nothing — a conversation of only two exchanges — the cut falls
    /// back to the last user turn, keeping just the current exchange.
    ///
    /// A span is accepted when it has enough turns (`minimumCoveredTurns`)
    /// OR enough estimated tokens (`minimumCoveredTokens`) — the token rule
    /// is what makes short-but-huge conversations (pasted documents, long
    /// generations) compactable. An existing summary only grows: when the
    /// cut wouldn't cover more turns than the current summary already does,
    /// there is nothing to compact.
    ///
    /// Last resort: when no user-turn cut yields a new span (e.g. a
    /// single-exchange chat whose only user message carries a huge pasted
    /// document, or the token weight sits in the current exchange itself),
    /// the whole transcript becomes coverable — `cut == turns.count` — as
    /// long as the last turn is a completed assistant reply and the turns
    /// NOT already covered by the existing summary are themselves
    /// token-heavy. The token gate on the *new* span is what keeps this
    /// from re-summarizing every ordinary exchange at high utilization.
    static func compactionCutIndex(
        turns: [ChatTurn],
        existingSummary: ConversationSummary?,
        afterToolBatch: Bool = false
    ) -> Int? {
        let toolBatchStart = afterToolBatch ? completedToolBatchStart(in: turns) : nil
        if afterToolBatch, toolBatchStart == nil { return nil }
        let userIndices = turns.enumerated()
            .filter { $0.element.role == .user }
            .map(\.offset)
        guard let lastUserIndex = userIndices.last else { return nil }

        let preferred: Int? =
            userIndices.count >= recentUserTurnsToKeep
            ? userIndices[userIndices.count - recentUserTurnsToKeep] : nil

        // The last-user-turn fallback only exists for the "preferred covers
        // nothing" case. When a non-empty preferred span merely fails the
        // size gate (or an existing summary already covers it), returning
        // the fallback here would silently erode the keep-two-exchanges
        // contract and make every new exchange re-trigger summarization at
        // high utilization.
        let cut: Int
        if let preferred, preferred > 0 {
            cut = preferred
        } else {
            cut = lastUserIndex
        }
        let alreadyCovered = existingSummary?.coveredTurnIds.count ?? 0
        if cut > 0,
            cut > alreadyCovered,
            cut >= minimumCoveredTurns
                || ContextBudgetManager.estimateTokens(for: Array(turns[0 ..< cut]))
                    >= minimumCoveredTokens
        {
            return cut
        }

        // INVARIANT: a tool-loop cut never separates calls from their results.
        // Prefer leaving the latest complete batch verbatim when there is a
        // token-heavy prefix before it. A fully drained heavy batch can itself
        // be covered by the last-resort cut below.
        if afterToolBatch,
            let batchStart = toolBatchStart,
            batchStart > alreadyCovered,
            ContextBudgetManager.estimateTokens(for: Array(turns[alreadyCovered..<batchStart]))
                >= minimumCoveredTokens
        {
            return batchStart
        }

        // A first bulk tool result can fill the window by itself. Once every
        // result is recorded, the entire completed batch is a safe last-resort
        // cut too (like a completed assistant exchange below). Requiring the
        // newest batch to survive verbatim would make this case uncompactionable.
        if afterToolBatch,
            turns.count > alreadyCovered,
            ContextBudgetManager.estimateTokens(for: Array(turns[alreadyCovered...]))
                >= minimumCoveredTokens
        {
            return turns.count
        }

        // Whole-transcript last resort (see doc comment above).
        guard turns.last?.role == .assistant,
            turns.count > alreadyCovered,
            ContextBudgetManager.estimateTokens(for: Array(turns[alreadyCovered...]))
                >= minimumCoveredTokens
        else { return nil }
        return turns.count
    }

    /// Returns the assistant call turn only when every slot in the trailing
    /// batch has exactly one matching result. Partial/parallel batches and
    /// output placeholders are not safe compaction boundaries.
    static func completedToolBatchStart(in turns: [ChatTurn]) -> Int? {
        guard turns.last?.role == .tool,
            let start = turns.lastIndex(where: { $0.role != .tool }),
            turns[start].role == .assistant,
            let calls = turns[start].toolCalls, !calls.isEmpty
        else { return nil }
        let callIDs = calls.map(\.id)
        let resultIDs = turns[(start + 1)...].compactMap(\.toolCallId)
        guard Set(callIDs).count == calls.count,
            resultIDs.count == turns.count - start - 1,
            resultIDs.count == calls.count,
            Set(resultIDs) == Set(callIDs)
        else { return nil }
        return start
    }

    /// Whether the summary's covered turns still line up with the live
    /// transcript: the covered ids must be exactly the transcript's prefix,
    /// in order. Edits, regenerations, or deletions that touch covered
    /// turns break this and invalidate the summary. Covering the ENTIRE
    /// transcript is legal — the whole-transcript last-resort cut produces
    /// that state, and the next user message simply extends the transcript
    /// past the covered prefix.
    static func summaryIsValid(_ summary: ConversationSummary, for turns: [ChatTurn]) -> Bool {
        guard !summary.summaryText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
            !summary.coveredTurnIds.isEmpty,
            summary.coveredTurnIds.count <= turns.count
        else { return false }
        for (index, coveredId) in summary.coveredTurnIds.enumerated() {
            guard turns[index].id == coveredId else { return false }
        }
        return true
    }

    /// The summarize request's generation parameters.
    ///
    /// Summaries turn reasoning off whenever the model's template or declared
    /// reasoning contract supports an off mode, and otherwise select the lowest
    /// declared effort tier (e.g. `low`) so compaction does not spend the output
    /// budget on `high`/`xhigh` reasoning. Local MLX requests omit `temperature`
    /// so the model bundle's own sampling recipe (for example Qwen4's instruct
    /// mode `temperature=0.7, presence_penalty=1.5`) stays coherent instead of
    /// colliding with a hardcoded low temperature. Output headroom honors the
    /// user's configured server output limit (up to 32768 tokens, bounded by a
    /// quarter of the effective context window) and defaults to 8192 tokens with
    /// reasoning off (16384 when reasoning cannot be disabled), while
    /// `validatedSummary` still requires the summary to shrink the covered span.
    /// Complete-output validation rejects truncation on every route.
    nonisolated static func summaryParameters(
        sessionId: UUID?, requestSource: RequestSource, remote: Bool,
        localThinkingCapability: LocalReasoningCapability.Capability = .none,
        localReasoningControl: DeclaredReasoningEffort.Control? = nil,
        modelId: String? = nil,
        contextWindow: Int? = nil,
        runtimeMaxTokens: Int? = nil
    ) -> GenerationParameters {
        let modelOptions: [String: ModelOptionValue]
        let thinkingDisabled: Bool

        if remote {
            modelOptions = ["disableThinking": .bool(true)]
            thinkingDisabled = true
        } else {
            switch localReasoningControl {
            case .modeKwargs(let levels, _, let kwargs)?:
                if kwargs["none"] != nil {
                    modelOptions = ["disableThinking": .bool(true)]
                    thinkingDisabled = true
                } else if let lowest = levels.first {
                    modelOptions = ["reasoningEffort": .string(lowest)]
                    thinkingDisabled = false
                } else {
                    modelOptions = [:]
                    thinkingDisabled = false
                }
            case .levels(let levels, _)?:
                if localThinkingCapability.isToggleableThinking {
                    modelOptions = ["disableThinking": .bool(true)]
                    thinkingDisabled = true
                } else if let lowest = levels.first {
                    modelOptions = ["reasoningEffort": .string(lowest)]
                    thinkingDisabled = false
                } else {
                    modelOptions = [:]
                    thinkingDisabled = false
                }
            case .fixedNativeEffort?:
                modelOptions = [:]
                thinkingDisabled = false
            case .noEffortControl?, nil:
                if localThinkingCapability.isToggleableThinking {
                    modelOptions = ["disableThinking": .bool(true)]
                    thinkingDisabled = true
                } else if let modelId,
                    DSV4ReasoningProfile.matches(modelId: modelId)
                        || DSV41ModelDetection.isDSV41(modelId: modelId)
                        || Hy3ReasoningProfile.matches(modelId: modelId)
                        || ModelFamilyNames.isLingFamily(modelId) {
                    modelOptions = ["disableThinking": .bool(true)]
                    thinkingDisabled = true
                } else if let modelId, ModelFamilyNames.isMuseGlimmerFamily(modelId) {
                    modelOptions = ["reasoningEffort": .string("low")]
                    thinkingDisabled = false
                } else {
                    modelOptions = [:]
                    thinkingDisabled = false
                }
            }
        }

        let reasoningRemainsActive: Bool = {
            guard !remote, !thinkingDisabled else { return false }
            if localThinkingCapability.supportsThinking { return true }
            if let localReasoningControl {
                switch localReasoningControl {
                case .levels, .modeKwargs, .fixedNativeEffort: return true
                case .noEffortControl: break
                }
            }
            if let modelId, ModelFamilyNames.isMuseGlimmerFamily(modelId) { return true }
            return false
        }()

        let baseMaxTokens = reasoningRemainsActive
            ? Self.reasoningSummaryMaxTokens
            : Self.defaultSummaryMaxTokens
        let targetMaxTokens: Int
        if let runtimeMaxTokens, runtimeMaxTokens > baseMaxTokens {
            targetMaxTokens = min(runtimeMaxTokens, Self.maximumSummaryMaxTokens)
        } else {
            targetMaxTokens = baseMaxTokens
        }
        let maxTokens: Int
        if let contextWindow, contextWindow > 0 {
            maxTokens = max(Self.minimumSummaryMaxTokens, min(targetMaxTokens, contextWindow / 4))
        } else {
            maxTokens = targetMaxTokens
        }

        return GenerationParameters(
            temperature: remote ? Float(Self.summaryTemperature) : nil,
            maxTokens: maxTokens,
            modelOptions: modelOptions,
            sessionId: sessionId?.uuidString,
            requestSource: requestSource,
            // The scoped handoff, not a general interactive eviction, owns
            // any parent swap. Unrelated residents remain protected.
            loadIntent: .background,
            // Compaction is a one-shot summarization prompt; persisting it under
            // the chat's sessionId would clobber the main chat's resume tip on SSD.
            auxiliaryCacheIntent: true,
            requireCompleteOutput: true
        )
    }

    // MARK: Run

    struct RunResult {
        let summary: ConversationSummary
    }

    /// Run one compaction pass over `turns`. The model is the configured
    /// compaction model, else the chat's current model
    /// (`invocation.parentModelName`). Throws
    /// `ContextCompactionError.needsModelSelection` when neither is known
    /// (drives the model-selection dialog) and `.nothingToCompact` when the
    /// conversation is too short.
    func summarize(
        turns: [ChatTurn],
        existingSummary: ConversationSummary?,
        sessionId: UUID?,
        invocation: ModelJobInvocation,
        agentId: UUID,
        afterToolBatch: Bool = false,
        onPhase: @escaping @MainActor (ContextCompactionPhase) -> Void
    ) async throws -> ConversationSummary {
        onPhase(.preparing)

        guard
            let modelId = Self.effectiveModelIdentifier(fallback: invocation.parentModelName)
        else {
            throw ContextCompactionError.needsModelSelection
        }
        guard let cut = Self.compactionCutIndex(
            turns: turns, existingSummary: existingSummary, afterToolBatch: afterToolBatch)
        else {
            throw ContextCompactionError.nothingToCompact
        }

        let covered = Array(turns[0 ..< cut])
        let coveredIds = covered.map(\.id)

        // Resolve the model before building the prompt so an unavailable
        // model fails fast with a clear message.
        let remoteServices: [ModelService] = RemoteProviderManager.shared.connectedServices()
        let route = ModelServiceRouter.resolve(
            requestedModel: modelId,
            services: localServices,
            remoteServices: remoteServices
        )
        guard case .service(let service, _) = route else {
            throw ContextCompactionError.modelUnavailable(modelId)
        }

        // Prompt budget: leave room for the response + instructions inside
        // the compaction model's effective window (respecting agent cap and
        // local KV retention cap so compaction prompts do not overflow a
        // tighter local window).
        let isLocalMLX = service is MLXService
        let agentContextCap = AgentManager.shared.effectiveGenerationSettings(
            for: agentId)?.contextLengthCap
        let resolvedWindow = await AgentLoopBudget.resolveContextWindow(
            modelId: modelId,
            agentContextLengthCap: agentContextCap
        )
        let window: Int
        if isLocalMLX {
            window = CodexCLIConfiguration.effectiveContextWindow(
                bundleContextLength: resolvedWindow,
                kvRetentionCap: ServerRuntimeSettingsStore.resolvedKVRetentionCap()
            ) ?? resolvedWindow
        } else {
            window = resolvedWindow
        }
        let transcriptCharBudget = max(
            8_000,
            min((window / 2) * TokenEstimator.charsPerToken, 240_000)
        )
        let transcript = Self.renderTranscript(
            covered: covered,
            existingSummary: existingSummary,
            charBudget: transcriptCharBudget
        )

        let messages = [
            ChatMessage(role: "system", content: Self.systemPrompt),
            ChatMessage(role: "user", content: Self.userPrompt(transcript: transcript)),
        ]
        let remoteConn = ChatEngine.remoteConnectionInfo(for: service, runAsRemoteAgent: false, model: modelId)
        let localThinkingCapability = isLocalMLX
            ? await LocalReasoningCapability.resolveForDispatch(modelId: modelId) : .none
        let localReasoningControl = isLocalMLX
            ? await DeclaredReasoningEffort.resolveForDispatch(modelId: modelId) : nil
        let localRuntimeMaxTokens = isLocalMLX
            ? ServerRuntimeSettingsStore.snapshot().generation.maxTokens : nil
        let params = Self.summaryParameters(
            sessionId: sessionId,
            requestSource: invocation.source?.inferenceSource ?? .chatUI,
            remote: remoteConn != nil,
            localThinkingCapability: localThinkingCapability,
            localReasoningControl: localReasoningControl,
            modelId: modelId,
            contextWindow: window,
            runtimeMaxTokens: localRuntimeMaxTokens
        )

        let generationTimeout = Self.timeoutSeconds
        let phaseRelay = CompactionPhaseRelay(publish: onPhase)
        defer { phaseRelay.invalidate() }
        let startedAt = Date()
        // Activity-log attribution: where the transcript went (local model or
        // which cloud provider), the real post-scrub wire bytes, and the
        // Privacy Filter outcome. The probe is only attached for remote sends.
        let wireProbe: WireTransportProbe? = remoteConn != nil ? WireTransportProbe() : nil
        let logContext = InsightsLogContext(
            source: invocation.source?.inferenceSource ?? .chatUI,
            sessionId: sessionId,
            agentId: agentId,
            connection: remoteConn?.info,
            probe: wireProbe
        )
        let summary: ConversationSummary
        do {
            let generatedText = try await ConversationResidencyHoldContext.withDetachedHold {
                try await CompactionDeadline.run(
                    waitingSeconds: SubagentAdmission.defaultWaitTimeoutSeconds
                ) { enter in
                    try await AuxiliaryModelHandoff.run(
                        targetModelName: modelId,
                        invocation: invocation,
                        sessionID: sessionId,
                        agentID: agentId,
                        operationName: "context_compaction",
                        onPhase: { phase, budget in
                            let stage: CompactionDeadline.Phase
                            switch phase {
                            case .waiting: stage = .waiting
                            case .preparing: stage = .preparing
                            case .running: stage = .generating
                            case .restoring: stage = .restoring
                            }
                            enter(stage, budget ?? generationTimeout)
                            logger.info("Compaction phase: \(stage.description, privacy: .public)")
                            Task { @MainActor in phaseRelay.receive(stage) }
                        }
                    ) {
                        if let wireProbe {
                            return try await WireTransportProbe.$current.withValue(wireProbe) {
                                try await service.generateOneShot(
                                    messages: messages,
                                    parameters: params,
                                    requestedModel: modelId
                                )
                            }
                        }
                        return try await service.generateOneShot(
                            messages: messages,
                            parameters: params,
                            requestedModel: modelId
                        )
                    }
                }
            }
            summary = try Self.validatedSummary(
                generatedText, covered: covered, modelId: modelId)
        } catch let error as CompactionDeadline.Expired {
            let failure = ContextCompactionError.phaseTimedOut(
                model: modelId, phase: error.phase, seconds: Int(error.seconds.rounded()))
            Self.logToInsights(
                model: modelId, messages: messages, response: nil,
                startedAt: startedAt, temperature: params.temperature, maxTokens: params.maxTokens,
                error: failure.localizedDescription, context: logContext)
            throw failure
        } catch is CancellationError {
            throw CancellationError()
        } catch RemoteProviderServiceError.outputTruncated {
            Self.logToInsights(
                model: modelId, messages: messages, response: nil,
                startedAt: startedAt, temperature: params.temperature, maxTokens: params.maxTokens,
                error: "truncated at output limit", context: logContext)
            throw ContextCompactionError.truncatedSummary(model: modelId, remote: true)
        } catch MLXService.OneShotError.outputTruncated {
            Self.logToInsights(
                model: modelId, messages: messages, response: nil,
                startedAt: startedAt, temperature: params.temperature, maxTokens: params.maxTokens,
                error: "truncated at output limit", context: logContext)
            throw ContextCompactionError.truncatedSummary(model: modelId, remote: false)
        } catch ContextCompactionError.emptySummary {
            Self.logToInsights(
                model: modelId, messages: messages, response: nil,
                startedAt: startedAt, temperature: params.temperature, maxTokens: params.maxTokens,
                error: ContextCompactionError.emptySummary.localizedDescription,
                context: logContext)
            throw ContextCompactionError.emptySummary
        } catch ContextCompactionError.summaryNotSmaller {
            Self.logToInsights(
                model: modelId, messages: messages, response: nil,
                startedAt: startedAt, temperature: params.temperature, maxTokens: params.maxTokens,
                error: ContextCompactionError.summaryNotSmaller.localizedDescription,
                context: logContext)
            throw ContextCompactionError.summaryNotSmaller
        } catch {
            Self.logToInsights(
                model: modelId, messages: messages, response: nil,
                startedAt: startedAt, temperature: params.temperature, maxTokens: params.maxTokens,
                error: error.localizedDescription, context: logContext)
            throw ContextCompactionError.requestFailed(
                model: modelId,
                message: error.localizedDescription
            )
        }

        Self.logToInsights(
            model: modelId, messages: messages, response: summary.summaryText,
            startedAt: startedAt, temperature: params.temperature, maxTokens: params.maxTokens,
            error: nil, context: logContext)

        onPhase(.applying)
        logger.info(
            "Compacted \(coveredIds.count) turns via \(modelId, privacy: .public): ~\(summary.savedTokensEstimate) tokens reclaimed"
        )
        return summary
    }

    /// INVARIANT: validate before reporting success or applying a summary.
    /// Failed, empty or non-shrinking output never replaces outbound history.
    static func validatedSummary(
        _ responseText: String, covered: [ChatTurn], modelId: String
    ) throws -> ConversationSummary {
        let summaryText = responseText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !summaryText.isEmpty else { throw ContextCompactionError.emptySummary }
        guard !covered.isEmpty else { throw ContextCompactionError.nothingToCompact }
        let coveredTokens = ContextBudgetManager.estimateTokens(for: covered)
        let candidate = ConversationSummary(
            summaryText: summaryText,
            coveredTurnIds: covered.map(\.id),
            modelIdentifier: modelId,
            savedTokensEstimate: 0
        )
        let summaryTokens = ContextBudgetManager.estimateTokens(for: candidate.contextMessageText)
        guard summaryTokens < coveredTokens else { throw ContextCompactionError.summaryNotSmaller }
        return ConversationSummary(
            id: candidate.id,
            summaryText: summaryText,
            coveredTurnIds: candidate.coveredTurnIds,
            createdAt: candidate.createdAt,
            modelIdentifier: modelId,
            savedTokensEstimate: coveredTokens - summaryTokens
        )
    }

    // MARK: Prompt

    private static let systemPrompt = """
        You are a conversation compaction engine. You produce a dense, factual summary of \
        the older portion of a chat between a user and an AI assistant so that the \
        conversation can continue with the summary in place of those messages.

        Requirements:
        - Preserve the user's original task/request and any explicit constraints verbatim where possible.
        - Record key facts, decisions, and answers established so far.
        - Record important tool activity as outcomes (what was searched/read/written and what was found), not step-by-step logs.
        - Record the current state of any in-progress work and what remains to be done.
        - Do NOT invent details. If something was truncated or unclear, say so.
        - Write in compact prose or terse bullet points, keeping the summary concise (aim for under ~800 words) so it finishes cleanly within the output budget. No preamble, no closing remarks — output only the summary.
        """

    private static func userPrompt(transcript: String) -> String {
        """
        Summarize the following conversation excerpt (oldest part of an ongoing chat):

        ---
        \(transcript)
        ---

        Output only the summary.
        """
    }

    /// Render the covered turns as a role-labelled transcript. When an
    /// earlier summary exists, its text stands in for the turns it covers
    /// (no point re-feeding already-compacted content). Per-turn tool
    /// results are clipped, and the whole transcript is head/tail clipped
    /// to `charBudget` so a huge history can't blow the compaction model's
    /// own window.
    static func renderTranscript(
        covered: [ChatTurn],
        existingSummary: ConversationSummary?,
        charBudget: Int
    ) -> String {
        let previouslyCovered = existingSummary.map { Set($0.coveredTurnIds) } ?? []
        var lines: [String] = []
        if let existing = existingSummary {
            lines.append("[Summary of even earlier conversation]:\n\(existing.summaryText)")
        }

        for turn in covered {
            if previouslyCovered.contains(turn.id) || !ChatSession.isModelVisible(turn) { continue }
            switch turn.role {
            case .user:
                // The send path prepends attached-document text to the user
                // message (`buildUserMessageText`), so the model's answers
                // are grounded in it — the summary must see it too or a
                // "pasted document + one question" chat summarizes down to
                // just the question. Per-document clip is generous; the
                // whole-transcript charBudget clip below is the real cap.
                var parts: [String] = []
                for doc in turn.attachments.filter(\.isDocument) {
                    guard let text = doc.loadDocumentContent(), !text.isEmpty else { continue }
                    let name = doc.filename ?? "attachment"
                    parts.append(
                        "[User attached document \"\(name)\"]:\n\(clip(text, to: 60_000))"
                    )
                }
                parts.append("[User]: \(clip(turn.content, to: 4_000))")
                lines.append(parts.joined(separator: "\n\n"))
            case .assistant:
                var parts: [String] = []
                if !turn.contentIsBlank {
                    parts.append("[Assistant]: \(clip(turn.content, to: 4_000))")
                }
                for call in turn.toolCalls ?? [] {
                    parts.append(
                        "[Assistant called tool `\(call.function.name)` with: \(clip(call.function.arguments, to: 400))]"
                    )
                }
                if parts.isEmpty { continue }
                lines.append(parts.joined(separator: "\n"))
            case .tool:
                if let recovery = RetainedToolResultStore.compactionContext(turn.content) {
                    lines.append("[Tool result recovery metadata]: \(recovery)")
                }
                lines.append("[Tool result]: \(clip(turn.content, to: 1_200))")
            case .system:
                continue
            }
        }

        let transcript = lines.joined(separator: "\n\n")
        guard transcript.count > charBudget else { return transcript }
        // Keep the head (original task) and the tail (most recent covered
        // context); drop the middle with an explicit marker.
        let headBudget = charBudget / 4
        let tailBudget = charBudget - headBudget
        let head = String(transcript.prefix(headBudget))
        let tail = String(transcript.suffix(tailBudget))
        return head + "\n\n[… middle of excerpt omitted for length …]\n\n" + tail
    }

    private static func clip(_ text: String, to limit: Int) -> String {
        guard text.count > limit else { return text }
        return String(text.prefix(limit)) + "… [truncated]"
    }

    // MARK: Insights

    /// Record the compaction inference in Insights under a dedicated path
    /// so it is traceable alongside normal chat/API traffic. Token counts
    /// are UI-estimated (same convention as remote chat turns).
    /// Attribution captured before the compaction send so every outcome
    /// (success, timeout, error) logs the same facts.
    private struct InsightsLogContext {
        let source: RequestSource
        let sessionId: UUID?
        let agentId: UUID?
        let connection: RequestConnectionInfo?
        let probe: WireTransportProbe?
    }

    private static func logToInsights(
        model: String,
        messages: [ChatMessage],
        response: String?,
        startedAt: Date,
        temperature: Float?,
        maxTokens: Int,
        error: String?,
        context: InsightsLogContext
    ) {
        let requestBody: String? = {
            let payload: [String: Any] = [
                "model": model,
                "purpose": "context_compaction",
                "messages": messages.map { ["role": $0.role, "content": $0.content ?? ""] },
            ]
            guard
                let data = try? JSONSerialization.data(
                    withJSONObject: payload, options: [.prettyPrinted, .sortedKeys])
            else { return nil }
            return String(decoding: data, as: UTF8.self)
        }()

        let inputTokens = messages.reduce(0) { $0 + TokenEstimator.estimate($1.content) }
        let wire = context.probe?.snapshot()
        InsightsService.logInference(
            source: context.source,
            model: model,
            inputTokens: inputTokens,
            outputTokens: response.map { TokenEstimator.estimate($0) },
            inputTokenSource: .estimated,
            outputTokenSource: .estimated,
            durationMs: Date().timeIntervalSince(startedAt) * 1000,
            temperature: temperature,
            maxTokens: maxTokens,
            errorMessage: error,
            requestBody: requestBody,
            responseBody: response,
            wireRequestBody: wire?.request,
            wireResponseBody: (wire?.response.isEmpty ?? true) ? nil : wire?.response,
            wireResponseTruncated: wire?.truncated,
            connection: context.connection,
            path: "/internal/compaction",
            privacy: context.probe?.privacyOutcome,
            agentId: context.agentId,
            agentName: context.agentId.flatMap { AgentManager.agentDisplayName(for: $0) },
            sessionId: context.sessionId
        )
    }
}
