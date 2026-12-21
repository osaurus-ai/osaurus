//
//  CacheProofEvaluator.swift
//  OsaurusCore
//
//  Driver for the `cache_proof` eval domain: telemetry becomes scored.
//  Runs prefix-sharing turns through the real ChatEngine streaming path,
//  optionally crossing fresh chat/session boundaries, and snapshots
//  `ModelRuntime.batchDiagnosticsSnapshot()` before
//  and after, so the harness can assert the KV-prefix / SSM-companion /
//  disk-L2 deltas that are telemetry-only everywhere else.
//
//  Lives in OsaurusCore (not the evals kit) because typed Responses events
//  are an internal runtime surface and the snapshot topology fields
//  (hybrid model counts) drive the AGENTS.md cache rules: a KV hit alone
//  is not a pass on hybrid-SSM models.
//

import Foundation
@preconcurrency import MLXLMCommon

/// One typed prefill-progress frame observed on the production streaming path.
///
/// The stage is stored as its wire value so this public proof artifact does
/// not expose the app-internal UI enum. Keeping every frame lets the eval
/// distinguish a real monotonic restore → prefill → complete lifecycle from a
/// single aggregate cache-hit counter.
public struct CacheProofProgressEvent: Sendable, Codable, Equatable {
    public let stage: String
    public let completedUnitCount: Int
    public let totalUnitCount: Int
    public let detail: String?

    public init(
        stage: String,
        completedUnitCount: Int,
        totalUnitCount: Int,
        detail: String?
    ) {
        self.stage = stage
        self.completedUnitCount = completedUnitCount
        self.totalUnitCount = totalUnitCount
        self.detail = detail
    }
}

/// Structured per-turn proof emitted by the real local streaming path.
///
/// `cacheRestoredTokens` and `remainingPrefillTokens` come from vMLX's
/// `.prefillProgress(stage: .cacheRestore, ...)` event. They are intentionally
/// not inferred from aggregate counters or parsed from debug logs.
public struct CacheProofTurnMetrics: Sendable, Codable {
    public let turnNumber: Int
    public let sessionNumber: Int
    public let ttftMs: Double?
    public let prefillTokensPerSecond: Double?
    public let promptTokenCount: Int?
    public let cacheRestoredTokens: Int?
    public let remainingPrefillTokens: Int?
    public let cacheRestoreDetail: String?
    public let stopReason: String?
    public let unclosedReasoning: Bool
    public let visibleCharacterCount: Int
    public let reasoningCharacterCount: Int
    /// Every typed progress frame in stream order. Optional so transcripts
    /// recorded before this field was introduced remain decodable.
    public let prefillProgressEvents: [CacheProofProgressEvent]?
    /// This turn's authoritative typed runtime decode rate. Optional so older
    /// recorded transcripts remain decodable. Sustained-speed gates compare
    /// the final turn's value against the first turn's.
    public let decodeTokensPerSecond: Double?
    /// Optional for compatibility with older saved diagnostic transcripts.
    public let modelResponseID: String?
    public let terminalStatus: String?
    public let completionTokenCount: Int?
    /// True means tool history was synthesized by the cache-shape fixture.
    /// It is not evidence of actual tool execution or model tool choice.
    public let scriptedToolDiagnostic: Bool?
    public let originalFunctionCallIDs: [String]?
    public let cachedInputTokenCount: Int?
    /// Native producer drain, legacy closure and no observed fence are distinct.
    public let producerDrainStatus: String?

    public init(
        turnNumber: Int,
        sessionNumber: Int,
        ttftMs: Double?,
        prefillTokensPerSecond: Double?,
        promptTokenCount: Int?,
        cacheRestoredTokens: Int?,
        remainingPrefillTokens: Int?,
        cacheRestoreDetail: String?,
        stopReason: String?,
        unclosedReasoning: Bool,
        visibleCharacterCount: Int,
        reasoningCharacterCount: Int,
        prefillProgressEvents: [CacheProofProgressEvent]? = nil,
        decodeTokensPerSecond: Double? = nil,
        modelResponseID: String? = nil,
        terminalStatus: String? = nil,
        completionTokenCount: Int? = nil,
        scriptedToolDiagnostic: Bool? = nil,
        originalFunctionCallIDs: [String]? = nil,
        cachedInputTokenCount: Int? = nil,
        producerDrainStatus: String? = nil
    ) {
        self.turnNumber = turnNumber
        self.sessionNumber = sessionNumber
        self.ttftMs = ttftMs
        self.prefillTokensPerSecond = prefillTokensPerSecond
        self.promptTokenCount = promptTokenCount
        self.cacheRestoredTokens = cacheRestoredTokens
        self.remainingPrefillTokens = remainingPrefillTokens
        self.cacheRestoreDetail = cacheRestoreDetail
        self.stopReason = stopReason
        self.unclosedReasoning = unclosedReasoning
        self.visibleCharacterCount = visibleCharacterCount
        self.reasoningCharacterCount = reasoningCharacterCount
        self.prefillProgressEvents = prefillProgressEvents
        self.decodeTokensPerSecond = decodeTokensPerSecond
        self.modelResponseID = modelResponseID
        self.terminalStatus = terminalStatus
        self.completionTokenCount = completionTokenCount
        self.scriptedToolDiagnostic = scriptedToolDiagnostic
        self.originalFunctionCallIDs = originalFunctionCallIDs
        self.cachedInputTokenCount = cachedInputTokenCount
        self.producerDrainStatus = producerDrainStatus
    }
}

/// The scoreable counter deltas of one cache-proof run, plus the topology
/// facts the harness needs to apply the right rule set.
public struct CacheProofTranscript: Sendable, Codable {
    /// Per-turn visible text (post reasoning/stats/tool-hint filtering) —
    /// kept so a failing case shows WHAT the model said, not just counters.
    public let visibleTurns: [String]
    /// Non-nil when a turn failed; completed turns are kept.
    public let error: String?
    /// Non-nil when the host cannot produce cache telemetry at all (no
    /// local MLX engine resolved after the run — remote/foundation route).
    /// The harness maps this to SKIP with this exact reason.
    public let skipReason: String?
    /// Counter deltas across the conversation (after − before; before is
    /// zeroed when no engine existed yet, which is the common cold case).
    public let kvPrefixHitsDelta: Int
    public let kvPrefixMissesDelta: Int
    public let ssmCompanionHitsDelta: Int
    public let ssmCompanionMissesDelta: Int
    public let ssmCompanionReDerivesDelta: Int
    public let diskL2HitsDelta: Int
    public let diskL2MissesDelta: Int
    public let diskL2StoresDelta: Int
    /// True when the resolved engine set contains a hybrid-SSM model —
    /// the harness must then require companion hits, not just KV hits.
    public let hybridTopology: Bool
    /// Last observed terminal turn's reported decode speed. Missing rates
    /// remain nil instead of borrowing an earlier turn's measurement.
    public let decodeTokensPerSecond: Double?
    /// Physical footprint (MB) sampled after each observed turn, in turn
    /// order. The multi-turn growth signal: a bounded companion/KV plan
    /// shows a plateau here; monotonic growth back toward the model's
    /// on-disk size is the Bonsai-class failure this exists to catch.
    /// Empty when the probe failed (treat as "not measured").
    public let footprintAfterTurnMb: [Double]
    /// Per-turn cache/prefill/terminal metrics from the same stream that
    /// produced `visibleTurns`.
    public let turnMetrics: [CacheProofTurnMetrics]?
    /// Exact top-level safetensors bytes when the tested bundle's vMLX load
    /// contract requires those weights to be resident. Nil means either the
    /// bundle is mmap-capable or the requirement could not be established.
    /// This is applicability evidence for an absolute peak-vs-budget gate;
    /// it is not a measured footprint and never replaces the growth gate.
    public let requiredResidentSafetensorsBytes: UInt64?
    /// Stable source attribution for `requiredResidentSafetensorsBytes`.
    public let requiredResidentSafetensorsAttribution: String?

    public init(
        visibleTurns: [String],
        error: String? = nil,
        skipReason: String? = nil,
        kvPrefixHitsDelta: Int = 0,
        kvPrefixMissesDelta: Int = 0,
        ssmCompanionHitsDelta: Int = 0,
        ssmCompanionMissesDelta: Int = 0,
        ssmCompanionReDerivesDelta: Int = 0,
        diskL2HitsDelta: Int = 0,
        diskL2MissesDelta: Int = 0,
        diskL2StoresDelta: Int = 0,
        hybridTopology: Bool = false,
        decodeTokensPerSecond: Double? = nil,
        footprintAfterTurnMb: [Double] = [],
        turnMetrics: [CacheProofTurnMetrics] = [],
        requiredResidentSafetensorsBytes: UInt64? = nil,
        requiredResidentSafetensorsAttribution: String? = nil
    ) {
        self.visibleTurns = visibleTurns
        self.error = error
        self.skipReason = skipReason
        self.kvPrefixHitsDelta = kvPrefixHitsDelta
        self.kvPrefixMissesDelta = kvPrefixMissesDelta
        self.ssmCompanionHitsDelta = ssmCompanionHitsDelta
        self.ssmCompanionMissesDelta = ssmCompanionMissesDelta
        self.ssmCompanionReDerivesDelta = ssmCompanionReDerivesDelta
        self.diskL2HitsDelta = diskL2HitsDelta
        self.diskL2MissesDelta = diskL2MissesDelta
        self.diskL2StoresDelta = diskL2StoresDelta
        self.hybridTopology = hybridTopology
        self.decodeTokensPerSecond = decodeTokensPerSecond
        self.footprintAfterTurnMb = footprintAfterTurnMb
        self.turnMetrics = turnMetrics
        self.requiredResidentSafetensorsBytes = requiredResidentSafetensorsBytes
        self.requiredResidentSafetensorsAttribution =
            requiredResidentSafetensorsAttribution
    }
}

/// Driver for the `cache_proof` eval domain. MainActor because engine
/// construction and config-store reads are main-actor-isolated.
@MainActor
public enum CacheProofEvaluator {

    /// This explicit fixture replaces the model's actual calls with scripted
    /// cache-shape calls. Opaque/native provider Items cannot be replayed with
    /// those substituted identities; ordinary turns keep the full snapshot.
    static func scriptedDiagnosticAssistant(
        _ response: ResponsesGenerationResult, calls: [ToolCall]?
    ) -> ChatMessage {
        ChatMessage(
            role: "assistant", content: response.text.isEmpty ? nil : response.text,
            tool_calls: calls, tool_call_id: nil,
            reasoning_content: response.reasoning.isEmpty ? nil : response.reasoning
        )
    }


    /// Run `queries` as consecutive user turns and return the diagnostics
    /// deltas across the whole exchange. By default turn 2+ shares turn 1's
    /// prefix in one conversation. `startNewSessionBeforeTurns` clears
    /// history and rotates the session id before the listed one-based turns,
    /// measuring reuse across fresh chats. `reloadModelOnNewSession` also
    /// drains/unloads the model at those boundaries, so disk-read proofs
    /// cannot be satisfied by a still-pending writer's in-memory payload.
    /// Ordinary conversations and scripted tool continuations do not wait
    /// for disk writes or unload their model.
    ///
    /// `thinkingPerTurn`, when provided, sets the request's documented
    /// `enable_thinking` switch per turn (index-aligned with the turn
    /// order; missing indices leave the model default in force). This is
    /// the hybrid-SSM boundary stressor: toggling Thinking mid-conversation
    /// invalidates/re-derives companion states, the exact path the bounded
    /// companion LRU (`ssmCompanionEntryLimit`) must keep from re-growing
    /// to the model's full on-disk size.
    /// Deterministic scripted tool loop: when `toolResultFollowUps` is
    /// non-nil, every entry after the first query is sent as a TOOL-CALL
    /// CONTINUATION instead of a user turn — the history gains a scripted
    /// assistant `tool_calls` message plus a `role:"tool"` result whose
    /// content is the entry's payload, exactly the request shape the agent
    /// loop produces between tool executions. Every request in the run also
    /// carries the probe tool's schema so the chat template renders the
    /// same tool contract on each rendering (the assistant-continuation LCP
    /// layer depends on that). This measures cache write/reuse PER TOOL
    /// CALL without depending on the model choosing to call a tool.
    public static func run(
        queries: [String],
        model: String? = nil,
        maxTokens: Int = 128,
        thinkingPerTurn: [Bool]? = nil,
        systemPrompt: String? = nil,
        systemPromptsPerSession: [String]? = nil,
        startNewSessionBeforeTurns: [Int] = [],
        reloadModelOnNewSession: Bool = false,
        toolResultFollowUps: [String]? = nil
    ) async -> CacheProofTranscript {
        await runConversation(
            queries: queries,
            model: model,
            maxTokens: maxTokens,
            thinkingPerTurn: thinkingPerTurn,
            systemPrompt: systemPrompt,
            systemPromptsPerSession: systemPromptsPerSession,
            startNewSessionBeforeTurns: startNewSessionBeforeTurns,
            toolResultFollowUps: toolResultFollowUps,
            engine: ChatEngine(),
            prepareNewSession: reloadModelOnNewSession ? unloadForDiskSession : nil
        )
    }

    private static func unloadForDiskSession(model: String) async throws {
        guard let installed = ModelManager.findInstalledModel(named: model) else {
            throw NSError(domain: "CacheProofSession", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "No installed local model for disk-session reload: \(model)"
            ])
        }
        let unloaded = await ModelRuntime.shared.unload(
            name: installed.name, leaseDrainTimeoutSeconds: 30
        )
        let resident = await ModelRuntime.shared.cachedModelSummaries()
        guard unloaded, !resident.contains(where: { $0.name == installed.name }) else {
            throw NSError(domain: "CacheProofSession", code: 2, userInfo: [
                NSLocalizedDescriptionKey: "Model did not drain/unload for disk-session reload: \(installed.name)"
            ])
        }
    }

    static func runConversation(
        queries: [String],
        model: String? = nil,
        maxTokens: Int = 128,
        thinkingPerTurn: [Bool]? = nil,
        systemPrompt: String? = nil,
        systemPromptsPerSession: [String]? = nil,
        startNewSessionBeforeTurns: [Int] = [],
        toolResultFollowUps: [String]? = nil,
        engine: any ResponsesEngineProtocol,
        prepareNewSession: (@MainActor (String) async throws -> Void)? = nil
    ) async -> CacheProofTranscript {
        let resolvedModel =
            model
            ?? ChatConfigurationStore.load().coreModelIdentifier
            ?? "foundation"
        let residentRequirement = residentSafetensorsRequirement(
            for: resolvedModel
        )
        var sessionId = UUID().uuidString
        var sessionNumber = 1
        let sessionBoundaryTurns = Set(startNewSessionBeforeTurns)

        let before = await ModelRuntime.batchDiagnosticsSnapshot()

        func freshHistory(for sessionNumber: Int) -> [ChatMessage] {
            let sessionPrompt: String?
            if let systemPromptsPerSession,
                systemPromptsPerSession.indices.contains(sessionNumber - 1)
            {
                sessionPrompt = systemPromptsPerSession[sessionNumber - 1]
            } else {
                sessionPrompt = systemPrompt
            }
            guard let sessionPrompt, !sessionPrompt.isEmpty else { return [] }
            return [ChatMessage(role: "system", content: sessionPrompt)]
        }

        var history = freshHistory(for: sessionNumber)
        var visibleTurns: [String] = []
        var runError: String?
        var lastDecodeTps: Double?
        var footprintAfterTurnMb: [Double] = []
        var turnMetrics: [CacheProofTurnMetrics] = []

        // Scripted tool loop: `queries` becomes [initial query] and each
        // follow-up is delivered as a tool continuation below.
        let toolFollowUps = toolResultFollowUps ?? []
        let scriptedToolLoop = toolResultFollowUps != nil
        let effectiveQueries = scriptedToolLoop
            ? [queries.first ?? ""] + toolFollowUps
            : queries
        let probeTool = Tool(
            type: "function",
            function: ToolFunction(
                name: "eval_probe",
                description:
                    "Deterministic evaluation probe. Returns pre-scripted data for the current step.",
                parameters: .object([
                    "type": .string("object"),
                    "properties": .object([
                        "step": .object(["type": .string("integer")])
                    ]),
                    "required": .array([.string("step")]),
                ])
            )
        )

        for (turnIndex, query) in effectiveQueries.enumerated() {
            let turnNumber = turnIndex + 1
            if turnNumber > 1, sessionBoundaryTurns.contains(turnNumber) {
                do {
                    try await prepareNewSession?(resolvedModel)
                } catch {
                    runError = "turn \(turnNumber) new-session preparation failed: \(error.localizedDescription)"
                    break
                }
                sessionId = UUID().uuidString
                sessionNumber += 1
                history = freshHistory(for: sessionNumber)
            }
            if scriptedToolLoop, turnIndex > 0 {
                // The continuation request shape the agent loop produces
                // between tool executions: the previous assistant reply
                // (appended below with its scripted `tool_calls`) is
                // followed by the tool's result message.
                history.append(
                    ChatMessage(
                        role: "tool",
                        content: query,
                        tool_calls: nil,
                        tool_call_id: "call_eval_probe_\(turnIndex)",
                        reasoning_content: nil
                    )
                )
            } else {
                history.append(ChatMessage(role: "user", content: query))
            }
            var request = ResponsesInferenceRequest(model: resolvedModel, input: history)
            // Explicit short cache-shape diagnostic budget, not a quality or
            // natural-completion qualification of this model family.
            request.generation.maxOutputTokens = maxTokens
            request.tools = scriptedToolLoop ? [probeTool] : nil
            request.sessionID = sessionId
            request.context.samplingParametersAreImplicit = true
            request.context.isAgentRequest = scriptedToolLoop
            if let thinkingPerTurn, turnIndex < thinkingPerTurn.count {
                request.generation.enableThinking = thinkingPerTurn[turnIndex]
            }
            var visible = ""
            var reasoning = ""
            let turnStartedAt = CFAbsoluteTimeGetCurrent()
            var firstModelOutputAt: CFAbsoluteTime?
            var promptTokenCount: Int?
            var cacheRestoredTokens: Int?
            var cacheRestoreDetail: String?
            var prefillTokensPerSecond: Double?
            var turnDecodeTps: Double?
            var stopReason: String?
            var unclosedReasoning = false
            var prefillProgressEvents: [CacheProofProgressEvent] = []
            var modelResponse: ResponsesGenerationResult?
            var observedCompletion: ResponsesGenerationCompletion?
            do {
                let response = try await ResponsesEvaluationStep.collect(
                    engine: engine, request: request, endAt: .streamEnd
                ) { event in
                    if firstModelOutputAt == nil, event.isGeneratedOutput {
                        firstModelOutputAt = CFAbsoluteTimeGetCurrent()
                    }
                    switch event {
                    case .prefillProgress(let progress):
                        prefillProgressEvents.append(CacheProofProgressEvent(
                            stage: progress.stage.rawValue,
                            completedUnitCount: progress.completedUnitCount,
                            totalUnitCount: progress.totalUnitCount, detail: progress.detail
                        ))
                        if progress.stage == .cacheRestore, progress.completedUnitCount > 0 {
                            cacheRestoredTokens = max(cacheRestoredTokens ?? 0, progress.completedUnitCount)
                            cacheRestoreDetail = progress.detail
                        }
                    case .inputTokenCount(let count): promptTokenCount = count
                    case .responseCompleted(let terminal):
                        observedCompletion = terminal
                        turnDecodeTps = terminal.tokensPerSecond
                        prefillTokensPerSecond = terminal.promptTokensPerSecond
                        stopReason = terminal.stopReason
                        unclosedReasoning = terminal.unclosedReasoning
                    case .outputTextDelta(let text): visible += text
                    case .reasoningDelta(let text): reasoning += text
                    default: break
                    }
                }
                modelResponse = response
                visible = response.text
                reasoning = response.reasoning
                promptTokenCount = response.inputTokenCount
                turnDecodeTps = response.completion.tokensPerSecond
                lastDecodeTps = turnDecodeTps
                prefillTokensPerSecond = response.completion.promptTokensPerSecond
                stopReason = response.completion.stopReason
                unclosedReasoning = response.completion.unclosedReasoning
                switch response.completion.status {
                case .cancelled:
                    runError = "turn \(turnNumber) cancelled by upstream model/provider"
                case .incomplete:
                    runError = "turn \(turnNumber) is an incomplete cache diagnostic (\(stopReason ?? "unknown reason")); not a natural-completion pass"
                case .completed:
                    if unclosedReasoning || stopReason == "length" {
                        runError = "turn \(turnNumber) ended with unfinished reasoning/output; not a completion pass"
                    }
                }
                if !scriptedToolLoop, !response.completion.functionCalls.isEmpty {
                    runError = "turn \(turnNumber) produced unexpected tool calls: \(response.completion.functionCalls.map(\.name).joined(separator: ","))"
                }
            } catch {
                lastDecodeTps = turnDecodeTps
                runError = "turn \(turnNumber)/\(effectiveQueries.count) failed: \(error)"
            }
            visibleTurns.append(visible)
            let remainingPrefillTokens: Int?
            if let promptTokenCount, let cacheRestoredTokens {
                remainingPrefillTokens = max(0, promptTokenCount - cacheRestoredTokens)
            } else {
                remainingPrefillTokens = nil
            }
            turnMetrics.append(
                CacheProofTurnMetrics(
                    turnNumber: turnNumber,
                    sessionNumber: sessionNumber,
                    ttftMs: firstModelOutputAt.map {
                        max(0, ($0 - turnStartedAt) * 1000)
                    },
                    prefillTokensPerSecond: prefillTokensPerSecond,
                    promptTokenCount: promptTokenCount,
                    cacheRestoredTokens: cacheRestoredTokens,
                    remainingPrefillTokens: remainingPrefillTokens,
                    cacheRestoreDetail: cacheRestoreDetail,
                    stopReason: stopReason,
                    unclosedReasoning: unclosedReasoning,
                    visibleCharacterCount: visible.count,
                    reasoningCharacterCount: reasoning.count,
                    prefillProgressEvents: prefillProgressEvents,
                    decodeTokensPerSecond: turnDecodeTps,
                    modelResponseID: observedCompletion?.responseID,
                    terminalStatus: observedCompletion.map { String(describing: $0.status) }
                        ?? (runError == nil ? nil : "stream_failed"),
                    completionTokenCount: observedCompletion?.tokenCount,
                    scriptedToolDiagnostic: scriptedToolLoop,
                    originalFunctionCallIDs: observedCompletion?.functionCalls.map(\.callID),
                    cachedInputTokenCount: observedCompletion?.cachedInputTokenCount,
                    producerDrainStatus: modelResponse.map { response in
                        switch response.drainStatus {
                        case .nativeProducerDrained: return "native_producer_drained"
                        case .compatibilityStreamClosed: return "compatibility_stream_closed"
                        case .notObserved: return "not_observed"
                        }
                    }
                )
            )
            if let footprint = ProcessMemoryProbe.currentPhysFootprintMB() {
                footprintAfterTurnMb.append(footprint)
            }
            // Keep failed/capped rows diagnostic and stop before inventing a
            // completed history turn or feeding another request from it.
            if runError != nil { break }
            guard let modelResponse else { break }
            if scriptedToolLoop {
                let nextCall: [ToolCall]? = turnIndex + 1 < effectiveQueries.count ? [ToolCall(
                    id: "call_eval_probe_\(turnIndex + 1)", type: "function",
                    function: ToolCallFunction(name: "eval_probe", arguments: "{\"step\": \(turnIndex + 1)}")
                )] : nil
                history.append(scriptedDiagnosticAssistant(modelResponse, calls: nextCall))
            } else {
                do { history.append(try modelResponse.completedAssistantInput()) }
                catch { runError = "turn \(turnNumber) history projection failed: \(error)"; break }
            }

        }

        let after = await ModelRuntime.batchDiagnosticsSnapshot()
        guard let after else {
            // No engine ever resolved: the route never touched a local engine,
            // so there is no cache telemetry to score.
            return CacheProofTranscript(
                visibleTurns: visibleTurns,
                error: runError,
                skipReason: runError == nil
                    ? "no local engine resolved for '\(resolvedModel)'; cache telemetry unavailable" : nil,
                decodeTokensPerSecond: lastDecodeTps,
                footprintAfterTurnMb: footprintAfterTurnMb,
                turnMetrics: turnMetrics,
                requiredResidentSafetensorsBytes: residentRequirement?.bytes,
                requiredResidentSafetensorsAttribution: residentRequirement?.attribution
            )
        }

        func delta(_ path: KeyPath<BatchDiagnosticsSnapshot, Int>) -> Int {
            after[keyPath: path] - (before?[keyPath: path] ?? 0)
        }

        return CacheProofTranscript(
            visibleTurns: visibleTurns,
            error: runError,
            kvPrefixHitsDelta: delta(\.prefixHits),
            kvPrefixMissesDelta: delta(\.prefixMisses),
            ssmCompanionHitsDelta: delta(\.ssmCompanionHits),
            ssmCompanionMissesDelta: delta(\.ssmCompanionMisses),
            ssmCompanionReDerivesDelta: delta(\.ssmCompanionReDerives),
            diskL2HitsDelta: delta(\.diskL2Hits),
            diskL2MissesDelta: delta(\.diskL2Misses),
            diskL2StoresDelta: delta(\.diskL2Stores),
            hybridTopology: after.hybridModelCount > 0,
            decodeTokensPerSecond: lastDecodeTps,
            footprintAfterTurnMb: footprintAfterTurnMb,
            turnMetrics: turnMetrics,
            requiredResidentSafetensorsBytes: residentRequirement?.bytes,
            requiredResidentSafetensorsAttribution: residentRequirement?.attribution
        )
    }

    private static func residentSafetensorsRequirement(
        for model: String
    ) -> (bytes: UInt64, attribution: String)? {
        guard let installed = ModelManager.findInstalledMLXModel(named: model)
        else { return nil }
        if LocalRuntimeBackendStore.shared.resolvedEngine(
            for: .text,
            modelId: installed.id,
            modelName: installed.name
        ) == .trex {
            // `requiredResidentSafetensorsBytes` reflects vMLX's mmap-vs-resident
            // safetensors contract; TREX manages residency/expert streaming independently.
            return nil
        }
        let facts = LoadBundleFacts.inspect(bundleURL: installed.localDirectory)
        guard facts.requiresResidentSafetensors,
            facts.totalSafetensorsBytes > 0
        else { return nil }
        return (
            facts.totalSafetensorsBytes,
            "vmlx_load_bundle_facts_requires_resident_safetensors"
        )
    }
}
