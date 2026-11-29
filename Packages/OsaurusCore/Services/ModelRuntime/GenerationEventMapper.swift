//
//  GenerationEventMapper.swift
//  osaurus
//
//  Bridge from vmlx-swift `Generation` events to osaurus's typed
//  `ModelRuntimeEvent`. Reasoning stripping, tool-call extraction, AND
//  text-level stop-sequence matching all live inside `BatchEngine.generate`,
//  so this layer is purely a translation step:
//
//    .chunk(text)     -> .tokens(text)         (pure user-visible answer)
//    .reasoning(text) -> .reasoning(text)      (chain-of-thought delta)
//    .prefillProgress -> .prefillProgress(...) (prompt-processing progress)
//    .toolCall(call)  -> .toolInvocation(...)  (parsed tool envelope)
//    .info(info)      -> .completionInfo(...)  (final stats / stopReason)
//
//  Stop sequences are enforced by the library via
//  `GenerateParameters.extraStopStrings` — when one matches, the engine
//  emits the safe prefix as `.chunk`, halts generation, and finishes the
//  stream with `.info(stopReason: .stop)`. Osaurus never inspects chunk
//  text for stop-sequence matches.
//

import Foundation
import MLX
@preconcurrency import MLXLMCommon
import os.log

private let mapperSignposter = OSSignposter(subsystem: "ai.osaurus", category: "Generation")
private let mapperLog = Logger(subsystem: "ai.osaurus", category: "Generation")

enum GenerationEventMapper {

    /// Per-request facts the mapper cannot observe from the event stream
    /// but a handled GPU failure report needs: the decode path the request
    /// was resolved to, and where the model bundle lives. Identifiers only.
    struct FailureRequestContext: Sendable {
        /// `ModelRuntime.describeDraftStrategy` of the request's strategy.
        var decodePath: String? = nil
        /// The native-MTP depth the request asked for, when it is one.
        var configuredDepth: Int? = nil
        /// `HandledGPUFailureReport.volumeKind(of:)` of the bundle directory.
        var modelVolumeKind: String? = nil
        /// Request-correlated disk-fetch figures, if available. A process-wide
        /// latest sample cannot be assigned to this request without identity.
        var diskRestoreSample: (@Sendable () -> (bytes: Int64, ms: Double)?)? = nil

        init(
            decodePath: String? = nil, configuredDepth: Int? = nil,
            modelVolumeKind: String? = nil,
            diskRestoreSample: (@Sendable () -> (bytes: Int64, ms: Double)?)? = nil
        ) {
            self.decodePath = decodePath
            self.configuredDepth = configuredDepth
            self.modelVolumeKind = modelVolumeKind
            self.diskRestoreSample = diskRestoreSample
        }
    }

    /// Map a `Generation` stream into the typed `ModelRuntimeEvent` stream
    /// callers (HTTP handlers, ChatView, plugin runners) consume.
    ///
    /// - Parameter modelName: The resolved model id; used for telemetry only.
    ///   Family-specific reasoning repair belongs in the vmlx parser/template
    ///   path, not in this translation layer. If a no-thinking request still
    ///   emits `.reasoning`, Osaurus keeps that signal visible for root-cause
    ///   debugging instead of merging or suppressing it.
    static func map(
        events: AsyncStream<Generation>,
        modelName: String = "",
        promptTokenCount: Int? = nil,
        reasoningBudget: ReasoningBudgetReport? = nil,
        trace: TTFTTrace? = nil,
        suppressProgressUI: Bool = false,
        /// Whether this generation's completion-time MTP stats should become
        /// the model's "Speculative decoding last run" readout. Callers pass
        /// false for housekeeping generations (`loadIntent == .background`:
        /// follow-up suggestions, chat titles, distillation) — those run
        /// seconds after the user's real turn and would silently overwrite
        /// the exact adaptive-downshift readout the panel exists to show.
        recordMTPLastRun: Bool = true,
        /// What a failure report should say about this request beyond what
        /// the event stream shows (decode path, model volume).
        failureRequestContext: FailureRequestContext = FailureRequestContext(),
        onConsumerCancellation: @escaping @Sendable () -> Void = {},
        /// Fired exactly once, at the FIRST real output event (chunk,
        /// reasoning, tool call, or tool-call progress). This is the
        /// boundary the swap-attribution window closes on: prefill and
        /// TTFT work happen before it, decode after.
        onFirstModelOutput: @escaping @Sendable () -> Void = {},
        /// Fired when this mapper consumes authoritative terminal stats. The
        /// MLX adapter holds them until producer drain; direct streams may differ.
        onCompletionInfo: @escaping @Sendable () -> Void = {},
        /// Injectable diagnostic sink. The default writes only this model's
        /// actual stats (or removes its stale value when stats are unavailable).
        /// Awaited before the terminal is surfaced; no global test observer.
        recordMTPStats: @escaping @Sendable (String, MTPStatsSummary?) async -> Void = {
            await MLXBatchAdapter.recordLastMTPStats(modelName: $0, stats: $1)
        },
        /// Injectable sink; the default reports only whitelisted native GPU
        /// failures and obeys the existing crash-reporting consent gate.
        reportFailure: @escaping @Sendable (GenerationFailure, String, Int, Int, HandledGPUFailureContext) -> Void = {
            CrashReportingService.recordHandledGPUFailure(
                $0, modelName: $1, promptTokens: $2, generatedTokens: $3, context: $4)
        }
    ) -> AsyncThrowingStream<ModelRuntimeEvent, Error> {
        let (stream, continuation) = AsyncThrowingStream<ModelRuntimeEvent, Error>.makeStream()
        let task = Task {
            if let promptTokenCount, promptTokenCount >= 0 {
                continuation.yield(.inputTokenCount(promptTokenCount))
            }
            if let reasoningBudget {
                continuation.yield(.reasoningBudget(reasoningBudget))
            }
            let interval = mapperSignposter.beginInterval(
                "generation",
                id: mapperSignposter.makeSignpostID()
            )
            let startedAt = CFAbsoluteTimeGetCurrent()
            var firstChunk = true
            var finalTokenCount: Int?
            var sawCompletionInfo = false
            var reportedFailure = false
            var sawReasoning = false
            var estimatedTextTokens = 0
            var markedFirstModelOutput = false
            var terminalInfoAt: CFAbsoluteTime?
            // Prefill diagnostics: log only on stage CHANGE so we see the
            // cacheRestore→prefill split (how many tokens were restored from
            // cache vs freshly processed) without a line per progress tick.
            var lastPrefillStage: String?
            var lastPrefillOperation: String?
            // The last progress figures and the restore's wall time, for a
            // handled GPU failure report: the same preparation-stage facts a
            // Sentry event could not say (`HandledGPUFailureContext`).
            var lastPrefillCompleted: Int?
            var lastPrefillTotal: Int?
            var cacheLookupAt: CFAbsoluteTime?
            var cacheRestoreMs: Int?
            // Decode diagnostics: first-output wall-clock + whether this step
            // ended in a tool call. Tool-call steps tear down the stream before
            // vmlx emits `.info`, so STEP-STATS never fires for them — the
            // STEP-DECODE line at stream end covers those steps instead.
            var firstOutputAt: CFAbsoluteTime?
            var sawToolCall = false
            // What the runtime's `.cacheRestore` event reported for this
            // request. Zero restored tokens is a cold request.
            var cacheRestoredTokens = 0
            var cacheRestoreCountKnown = false
            var cacheRestoreDetail: String?
            var prefillPromptTokens = max(0, promptTokenCount ?? 0)
            var recordedCacheRestore = false

            // Everything the handled-failure report can say about this
            // request at the moment the failure arrives. Counts and
            // identifiers only; a figure that was never observed is nil.
            func failureContext() -> HandledGPUFailureContext {
                let sample = failureRequestContext.diskRestoreSample?()
                return HandledGPUFailureContext(
                    decodePath: failureRequestContext.decodePath,
                    configuredDepth: failureRequestContext.configuredDepth,
                    lastPrefillStage: lastPrefillStage,
                    lastPrefillOperation: lastPrefillOperation,
                    prefillCompletedUnits: lastPrefillCompleted,
                    prefillTotalUnits: lastPrefillTotal,
                    // Lookup start does not distinguish an eventual cold miss
                    // from a failure inside restore. Only a restore report or
                    // the initial cold-prefill event establishes the count.
                    restoredTokens: cacheRestoreCountKnown ? cacheRestoredTokens : nil,
                    restoreDetail: cacheRestoredTokens > 0 ? cacheRestoreDetail : nil,
                    cacheRestoreMs: cacheRestoreMs,
                    diskRestoreBytes: sample?.bytes,
                    diskRestoreMs: sample.map { Int($0.ms.rounded()) },
                    modelVolumeKind: failureRequestContext.modelVolumeKind,
                    promptTokens: promptTokenCount.flatMap { $0 >= 0 ? $0 : nil })
            }

            // Park the restore where a Settings poll can read it, once per
            // request: at the first output, when prefill is over and the
            // figure is final, or at stream end for a request that produced
            // none. Same gate as the MTP readout, so warm-up prefills and
            // background housekeeping do not overwrite the user's turn.
            func recordCacheRestoreOnce() {
                guard !recordedCacheRestore else { return }
                recordedCacheRestore = true
                guard recordMTPLastRun, !suppressProgressUI else { return }
                let summary = CacheRestoreSummary(
                    modelName: modelName,
                    restoredTokens: cacheRestoredTokens,
                    promptTokens: prefillPromptTokens,
                    detail: cacheRestoredTokens > 0 ? cacheRestoreDetail : nil
                )
                Task { await MLXBatchAdapter.recordLastCacheRestore(summary) }
            }

            func markFirstModelOutput() {
                guard !markedFirstModelOutput else { return }
                markedFirstModelOutput = true
                recordCacheRestoreOnce()
                firstOutputAt = CFAbsoluteTimeGetCurrent()
                let ms = Int((CFAbsoluteTimeGetCurrent() - startedAt) * 1000)
                trace?.set("first_token_ms", ms)
                trace?.mark("first_model_output")
                onFirstModelOutput()
            }

            // Route the "prefill is done" signal to the surface that started
            // it: the global HUD for real requests, the per-model warm-up
            // side channel for suppressed (background warm-up) requests.
            func reportPrefillFinished() {
                if !suppressProgressUI {
                    InferenceProgressManager.shared.prefillDidFinishAsync()
                } else {
                    WarmupProgressHub.shared.finish(model: modelName)
                }
            }

            for await event in events {
                if case .info(let info) = event {
                    onCompletionInfo()
                    let firstCompletionInfo = !sawCompletionInfo
                    sawCompletionInfo = true
                    terminalInfoAt = CFAbsoluteTimeGetCurrent()
                    finalTokenCount = info.generationTokenCount
                    logCompletionInfo(info)
                    let mtp = Self.mtpSummary(from: info)
                    // Record this request's actual partial stats before surfacing
                    // a failure. Missing stats on failure/cancellation invalidate
                    // only this model's previous readout; they are not evidence
                    // that its earlier successful MTP run describes this one.
                    // Await the actor write so a surfaced terminal cannot race
                    // an unstructured diagnostic update. Late cleanup info must
                    // not replace the first terminal's diagnostic.
                    if firstCompletionInfo, recordMTPLastRun, !suppressProgressUI,
                        mtp != nil || info.generationFailure != nil || info.stopReason == .cancelled
                    {
                        await recordMTPStats(modelName, mtp)
                    }
                    if let failure = info.generationFailure {
                        if !reportedFailure {
                            reportedFailure = true
                            reportFailure(
                                failure, modelName, info.promptTokenCount, info.generationTokenCount,
                                failureContext())
                        }
                        // Preserve the engine's originating diagnostic. A
                        // preparation error is not an empty user cancellation.
                        continuation.finish(throwing: failure)
                        continue
                    }
                    if info.promptTokenCount >= 0, info.promptTokenCount != promptTokenCount {
                        continuation.yield(.inputTokenCount(info.promptTokenCount))
                    }
                    // Prefix-cache reuse for the usage block: what `.cacheRestore`
                    // reported, never more than the prompt itself.
                    if cacheRestoredTokens > 0 {
                        let promptTokens = info.promptTokenCount > 0
                            ? info.promptTokenCount : prefillPromptTokens
                        let cached = promptTokens > 0
                            ? min(cacheRestoredTokens, promptTokens) : cacheRestoredTokens
                        continuation.yield(.cachedInputTokenCount(cached))
                    }
                    continuation.yield(
                        .completionInfo(
                            tokenCount: info.generationTokenCount,
                            tokensPerSecond: info.tokensPerSecond,
                            unclosedReasoning: info.unclosedReasoning,
                            stopReason: Self.openAIStopReason(from: info.stopReason),
                            promptTokensPerSecond: info.promptTokensPerSecond,
                            mtp: mtp
                        )
                    )
                    // `.info` is vmlx's authoritative logical completion.
                    // Finish the user-facing stream now, but keep this mapper
                    // task draining `events`. The adapter's producer still owns
                    // the model lease and Metal gate until synchronous cache
                    // serialization has fully drained, so a subsequent request
                    // queues safely instead of racing it.
                    continuation.finish()
                    continue
                }

                if Task.isCancelled { break }
                switch event {
                case .chunk(let text):
                    guard !text.isEmpty else { continue }
                    markFirstModelOutput()
                    if firstChunk {
                        firstChunk = false
                        reportPrefillFinished()
                    }
                    estimatedTextTokens += max(1, text.count / 4)
                    continuation.yield(.tokens(text))

                case .reasoning(let text):
                    guard !text.isEmpty else { continue }
                    markFirstModelOutput()
                    sawReasoning = true
                    estimatedTextTokens += max(1, text.count / 4)
                    // Reasoning-capable families (DSV4-Flash thinking,
                    // Qwen 3.5 / 3.6 thinking-on, etc.) can stream
                    // `.reasoning` deltas for many seconds before the
                    // first `.chunk`. Marking prefill done on the
                    // first non-empty event of either kind keeps the
                    // "loading model" / spinner UI honest — the model
                    // IS producing output, just on a different
                    // channel.
                    if firstChunk {
                        firstChunk = false
                        reportPrefillFinished()
                    }
                    continuation.yield(.reasoning(text))

                case .prefillProgress(let progress):
                    let state = PrefillProgressState(
                        stage: PrefillProgressStage(rawValue: progress.stage.rawValue) ?? .prefill,
                        completedUnitCount: progress.completedUnitCount,
                        totalUnitCount: progress.totalUnitCount,
                        detail: progress.detail
                    )
                    if !suppressProgressUI {
                        InferenceProgressManager.shared.prefillDidUpdateAsync(state)
                    } else {
                        WarmupProgressHub.shared.prefillDidUpdate(model: modelName, state: state)
                    }
                    prefillPromptTokens = max(prefillPromptTokens, state.totalUnitCount)
                    lastPrefillCompleted = state.completedUnitCount
                    lastPrefillTotal = state.totalUnitCount
                    lastPrefillOperation = HandledGPUFailureReport.whitelistedPrefillOperation(state.detail)
                    if state.stage == .cacheLookup, cacheLookupAt == nil {
                        cacheLookupAt = CFAbsoluteTimeGetCurrent()
                    }
                    if state.stage == .cacheRestore {
                        cacheRestoreCountKnown = true
                        cacheRestoredTokens = max(cacheRestoredTokens, state.completedUnitCount)
                        // Preserve the normal cache readout. The failure
                        // report applies its own export-only allowlist.
                        cacheRestoreDetail = state.detail
                        // The runtime reports the restore AFTER its eval, so
                        // lookup -> restore is the read plus the restore.
                        if cacheRestoreMs == nil, let cacheLookupAt {
                            cacheRestoreMs = Int(((CFAbsoluteTimeGetCurrent() - cacheLookupAt) * 1000).rounded())
                        }
                    }
                    if state.stage == .prefill, state.completedUnitCount == 0, !cacheRestoreCountKnown {
                        cacheRestoreCountKnown = true
                    }
                    if state.stage.rawValue != lastPrefillStage {
                        lastPrefillStage = state.stage.rawValue
                        PrefillDebugLog.shared.log(
                            "     STEP-PREFILL stage=\(state.stage.rawValue) "
                                + "completed=\(state.completedUnitCount)/\(state.totalUnitCount)"
                                + (state.detail.map { " detail=\($0)" } ?? "")
                        )
                    }
                    continuation.yield(.prefillProgress(state))

                case .toolCall(let call):
                    sawToolCall = true
                    markFirstModelOutput()
                    let argsJSON = serializeArguments(
                        call.function.arguments,
                        rawArgumentsJSON: call.function.rawArgumentsJSON,
                        argumentOrder: call.function.argumentOrder,
                        toolName: call.function.name
                    )
                    continuation.yield(
                        .toolInvocation(name: call.function.name, argsJSON: argsJSON)
                    )

                case .toolCallProgress(let envelopeDelta):
                    // Raw envelope preview while the call is still being
                    // written. Keeps the stream alive during a long file-write
                    // call (which otherwise buffers silently until it closes)
                    // so the chat can render progress instead of a frozen
                    // indicator. Marks first output so the prefill spinner
                    // clears — the model IS producing, just inside a tool
                    // envelope. The parsed call still lands as `.toolInvocation`.
                    guard !envelopeDelta.isEmpty else { continue }
                    markFirstModelOutput()
                    if firstChunk {
                        firstChunk = false
                        InferenceProgressManager.shared.prefillDidFinishAsync()
                    }
                    continuation.yield(.toolCallProgress(envelopeDelta))

                case .info:
                    continue

                @unknown default:
                    // Forward-compat: unknown future cases are skipped
                    // so a library bump cannot leak raw markers to the UI.
                    continue
                }
            }

            if !sawCompletionInfo {
                mapperLog.notice(
                    "generation stream ended without vmlx completion info; terminal usage unknown model=\(modelName, privacy: .public) cancelled=\(Task.isCancelled, privacy: .public) diagnosticEstimatedTokens=\(estimatedTextTokens, privacy: .public) unclosedReasoning=\(sawReasoning, privacy: .public)"
                )
                // EOF is not a model stop or measured usage. The typed
                // Responses adapter rejects EOF without logical completion;
                // an explicitly cancelled mapper retains cancellation instead.
                if Task.isCancelled {
                    if recordMTPLastRun, !suppressProgressUI {
                        await recordMTPStats(modelName, nil)
                    }
                    continuation.finish(throwing: CancellationError())
                }
            }

            let durationMs = Int((CFAbsoluteTimeGetCurrent() - startedAt) * 1000)
            mapperSignposter.endInterval(
                "generation",
                interval,
                "\(finalTokenCount.map(String.init) ?? "unknown", privacy: .public) tokens"
            )
            mapperLog.info(
                "[perf] generation durationMs=\(durationMs, privacy: .public) tokenCount=\(finalTokenCount.map(String.init) ?? "unknown", privacy: .public)"
            )

            // Decode diagnostics: per-step decode timing for EVERY step,
            // including tool-call steps that never reach `.info`. ttftMs is
            // prefill+queue time to first output; decodeMs/decodeTps cover the
            // generation itself. A missing terminal event leaves both token
            // count and decode rate unknown; chunk estimates are diagnostic only.
            let nowEnd = CFAbsoluteTimeGetCurrent()
            let logicalEnd = terminalInfoAt ?? nowEnd
            let ttftMs = firstOutputAt.map { Int(($0 - startedAt) * 1000) }
            let decodeMs = firstOutputAt.map { Int((logicalEnd - $0) * 1000) }
            let decodeTps: Double? = finalTokenCount.flatMap { count in
                guard let decodeMs, decodeMs > 0 else { return nil }
                return Double(count) / (Double(decodeMs) / 1000.0)
            }
            if let decodeTps, let finalTokenCount {
                ModelThroughputLedger.record(model: modelName, tokensPerSecond: decodeTps, tokens: finalTokenCount)
            }
            let logicalTotalMs = Int((logicalEnd - startedAt) * 1000)
            let cleanupDrainMs = max(0, Int((nowEnd - logicalEnd) * 1000))
            PrefillDebugLog.shared.log(
                "     STEP-DECODE endedInToolCall=\(sawToolCall) "
                    + "ttftMs=\(ttftMs.map(String.init) ?? "?") decodeMs=\(decodeMs.map(String.init) ?? "?") "
                    + "genTokens=\(finalTokenCount.map(String.init) ?? "unknown") "
                    + "decodeTps=\(decodeTps.map { String(format: "%.1f", $0) } ?? "unknown") totalMs=\(durationMs)"
            )

            PrefillDebugLog.shared.log(
                "     STEP-DRAIN logicalTotalMs=\(logicalTotalMs) cleanupDrainMs=\(cleanupDrainMs)"
            )
            recordCacheRestoreOnce()
            reportPrefillFinished()
            continuation.finish()
        }
        continuation.onTermination = { @Sendable termination in
            if case .cancelled = termination {
                task.cancel()
                // Cancelling the mapper task alone relies on several nested
                // AsyncStream termination handlers eventually reaching the
                // runtime producer. The caller owns the direct per-request
                // generation wrapper, so let it cancel that exact task now and
                // release its ModelLease before a residency handoff restores.
                onConsumerCancellation()
            }
        }
        return stream
    }

    // MARK: - Helpers

    /// One log line + one signpost event per completion. Pulled out of
    /// `map` so the per-event switch reads as the wire-format translation
    /// it actually is.
    /// Project vmlx's per-generation MTP stats into the transportable
    /// summary, or nil when native MTP did not produce these tokens.
    /// `acceptedByDepth[n]` counts verify cycles that accepted exactly `n`
    /// draft tokens, so the accepted-token total is Σ n·count.
    private static func mtpSummary(from info: GenerateCompletionInfo) -> MTPStatsSummary? {
        guard let mtp = info.nativeMTPStats else { return nil }
        let accepted = mtp.acceptedByDepth.enumerated().reduce(0) { $0 + $1.offset * $1.element }
        return MTPStatsSummary(
            depth: mtp.depth,
            activeDepth: mtp.activeDepth,
            verifyCalls: mtp.verifyCalls,
            acceptedDraftTokens: accepted,
            bonusTokens: mtp.bonusTokens,
            rejectedTokens: mtp.rejectedTokens,
            arFallbackTokens: mtp.arFallbackTokens,
            adaptiveDownshifts: mtp.adaptiveDownshifts,
            adaptiveFallbackReason: mtp.adaptiveFallbackReason,
            avgCommittedPerVerify: mtp.avgCommittedPerVerify
        )
    }

    private static func logCompletionInfo(_ info: GenerateCompletionInfo) {
        mapperLog.info(
            "[perf] mlxStats promptTokens=\(info.promptTokenCount, privacy: .public) promptTps=\(info.promptTokensPerSecond, privacy: .public) promptMs=\(Int(info.promptTime * 1000), privacy: .public) genTokens=\(info.generationTokenCount, privacy: .public) genTps=\(info.tokensPerSecond, privacy: .public) genMs=\(Int(info.generateTime * 1000), privacy: .public) stop=\(String(describing: info.stopReason), privacy: .public) unclosedReasoning=\(info.unclosedReasoning, privacy: .public)"
        )

        // Whether native MTP actually ran. vmlx populates `nativeMTPStats` ONLY
        // when the native-MTP iterator was the one that produced these tokens;
        // every other path (plain AR, dFlash-2) leaves it nil. Nothing in the
        // app read this field, so a turn that requested MTP and was silently
        // excluded by `canUseNativeMTP` — bounded KV window, media in the
        // input, or any sampler whose logits depend on sampled history — was
        // indistinguishable from one where MTP ran and simply didn't help.
        // Both just showed a tok/s number. That made every MTP measurement
        // unfalsifiable, so it is logged before anything else is measured.
        //
        // `nativeMTP=off` does NOT by itself mean the gate rejected the turn —
        // it means native MTP did not produce these tokens, which also covers
        // "not requested". Distinguishing REQUESTED-but-excluded from
        // not-requested needs the gate itself to report its reason, and the
        // gate lives in vmlx (`GenerateParameters.canUseNativeMTP`). This line
        // makes the effect observable; the reason is still a vmlx-side gap.
        if let mtp = info.nativeMTPStats {
            let accepted = mtp.acceptedByDepth.map(String.init).joined(separator: "/")
            mapperLog.info(
                "[perf] decodePath=nativeMTP depth=\(mtp.depth, privacy: .public) activeDepth=\(mtp.activeDepth, privacy: .public) verifyCalls=\(mtp.verifyCalls, privacy: .public) acceptedByDepth=\(accepted, privacy: .public) avgCommittedPerVerify=\(mtp.avgCommittedPerVerify, privacy: .public) avgAcceptProb=\(mtp.avgAcceptProbability, privacy: .public) bonus=\(mtp.bonusTokens, privacy: .public) rejected=\(mtp.rejectedTokens, privacy: .public) arFallbackTokens=\(mtp.arFallbackTokens, privacy: .public) downshifts=\(mtp.adaptiveDownshifts, privacy: .public) fallbackReason=\(mtp.adaptiveFallbackReason ?? "-", privacy: .public) verifier=\(mtp.verifierMode, privacy: .public) cacheMode=\(mtp.cacheMode, privacy: .public)"
            )
            PrefillDebugLog.shared.log(
                "     STEP-MTP   depth=\(mtp.depth) active=\(mtp.activeDepth) "
                    + "verifyCalls=\(mtp.verifyCalls) acceptedByDepth=\(accepted) "
                    + "avgCommitted=\(String(format: "%.2f", mtp.avgCommittedPerVerify)) "
                    + "avgAcceptProb=\(String(format: "%.3f", mtp.avgAcceptProbability)) "
                    + "arFallback=\(mtp.arFallbackTokens) downshifts=\(mtp.adaptiveDownshifts) "
                    + "fallbackReason=\(mtp.adaptiveFallbackReason ?? "-") "
                    + "verifier=\(mtp.verifierMode) cacheMode=\(mtp.cacheMode)"
            )
        } else {
            // Nil native-MTP statistics cannot distinguish AR from DFlash2.
            mapperLog.info("[perf] nativeMTP=off decodePath=unreported")
            PrefillDebugLog.shared.log("     STEP-MTP   nativeMTP=off decodePath=unreported")
        }

        // Prefill diagnostics: vmlx's actual processed-prompt count + prefill
        // timing for this step, then the cumulative cache counters AFTER it.
        // Compare promptTokens here against the STEP-BEGIN tokenizedPrompt: a
        // smaller value means the KV prefix was reused rather than re-prefilled.
        let promptTokens = info.promptTokenCount
        let promptTps = info.promptTokensPerSecond
        let promptMs = Int(info.promptTime * 1000)
        let genTokens = info.generationTokenCount
        let genTps = info.tokensPerSecond
        // Kernel wire-limit rejections since the previous step (rootless sysctl). Non-zero means the model's
        // GPU working set did not fit macOS's wired-memory budget during this step — the Allosaurus-on-48GB
        // failure (0.2 tok/s with plenty of free RAM and a green pressure graph). See vmlx-swift #608.
        let wireRejections = WireRejectionTracker.delta()
        if let wireRejections, wireRejections > 0 {
            mapperLog.warning(
                "[perf] wire-limit rejections=\(wireRejections, privacy: .public) this step: the model's GPU working set exceeds the macOS wired-memory budget"
            )
        }
        PrefillDebugLog.shared.log(
            "     STEP-STATS promptTokens=\(promptTokens) promptMs=\(promptMs) "
                + "promptTps=\(String(format: "%.1f", promptTps)) genTokens=\(genTokens) "
                + "genTps=\(String(format: "%.1f", genTps)) stop=\(String(describing: info.stopReason)) "
                + "wireRejections=\(wireRejections.map(String.init) ?? "unknown")"
        )
        if PrefillDebugLog.shared.isEnabled {
            Task.detached {
                guard let after = await MLXBatchAdapter.snapshotDiagnostics() else { return }
                PrefillDebugLog.shared.log(
                    "     STEP-END   cacheAfter{prefixHits=\(after.prefixHits) "
                        + "prefixMisses=\(after.prefixMisses) diskL2Hits=\(after.diskL2Hits) "
                        + "diskL2Misses=\(after.diskL2Misses) diskL2Stores=\(after.diskL2Stores)}"
                )
            }
        }
        mapperSignposter.emitEvent(
            "mlxStats",
            id: .exclusive,
            "prompt: \(info.promptTokenCount, privacy: .public) tok \(info.promptTokensPerSecond, privacy: .public) tok/s | gen: \(info.generationTokenCount, privacy: .public) tok \(info.tokensPerSecond, privacy: .public) tok/s"
        )
    }

    private static func openAIStopReason(from stopReason: GenerateStopReason) -> String {
        switch stopReason {
        case .stop:
            return "stop"
        case .length:
            return "length"
        case .cancelled:
            return "cancelled"
        }
    }

    /// Serialize a normalized/coerced tool-argument dictionary while preserving
    /// the top-level key order recorded in `rawJSON` (via vMLX's
    /// `ToolCall.Function`). Nested values stay `.osaurusCanonical`; falls back
    /// to canonical sorted keys whenever the key sets do not match cleanly.
    static func serializeJSONObjectPreservingTopLevelKeyOrder(
        _ dictionary: [String: Any],
        rawJSON: String
    ) -> String? {
        guard JSONSerialization.isValidJSONObject(dictionary) else { return nil }
        if let order = MLXLMCommon.ToolCall.Function(
            name: "",
            arguments: [:],
            rawArgumentsJSON: rawJSON
        ).argumentOrder,
            order.count == dictionary.count,
            Set(order).count == order.count,
            Set(order) == Set(dictionary.keys),
            let members = try? order.map({ key -> String in
                let data = try JSONSerialization.data(
                    withJSONObject: [key: dictionary[key]!],
                    options: .osaurusCanonical
                )
                let object = String(decoding: data, as: UTF8.self)
                return String(object.dropFirst().dropLast())
            })
        {
            return "{" + members.joined(separator: ",") + "}"
        }
        guard let data = try? JSONSerialization.data(withJSONObject: dictionary, options: .osaurusCanonical)
        else { return nil }
        return String(data: data, encoding: .utf8)
    }

    /// Convert vmlx's `[String: JSONValue]` argument map to a compact JSON
    /// string suitable for `ModelRuntimeEvent.toolInvocation(argsJSON:)`.
    /// On serialization failure, returns a structured error envelope so the
    /// model and the executor both see something they can react to instead
    /// of silently swallowing the argument set.
    private static func serializeArguments(
        _ arguments: [String: MLXLMCommon.JSONValue],
        rawArgumentsJSON: String?,
        argumentOrder: [String]?,
        toolName: String
    ) -> String {
        // Native parsers can preserve the exact JSON member order emitted by
        // the model. Reuse it only when it still decodes to the same typed
        // values; otherwise fall through to the canonical safe serializer.
        // This keeps DSV4's next-turn DSML history byte-stable without making
        // raw protocol text authoritative for tool execution.
        if let rawArgumentsJSON,
            let rawData = rawArgumentsJSON.data(using: .utf8),
            let decoded = try? JSONDecoder().decode(
                [String: MLXLMCommon.JSONValue].self,
                from: rawData
            ),
            decoded == arguments
        {
            return rawArgumentsJSON
        }

        let anyDict = arguments.mapValues { $0.anyValue }
        // Pre-validate the dictionary: `JSONSerialization.data(...)` raises
        // an Objective-C `NSException` (not a Swift `Error`) when given
        // non-finite Doubles, NaN, or other invalid values — Swift `catch`
        // cannot intercept it and the process aborts. Checking
        // `isValidJSONObject` first ensures we always exit through the
        // structured envelope path instead of crashing the runtime.
        guard JSONSerialization.isValidJSONObject(anyDict) else {
            mapperLog.error(
                "[tools] arguments for \(toolName, privacy: .public) failed JSON validation (non-finite number, unsupported type, or non-string key)"
            )
            return errorEnvelope(toolName: toolName)
        }
        do {
            // XML dialects supply typed values plus emitted parameter order,
            // not raw JSON. Retain that order on the app's JSON-string wire
            // so persisted tool history can reconstruct the native prefix.
            // A stale or incomplete sidecar must never drop arguments.
            if let argumentOrder,
                argumentOrder.count == arguments.count,
                Set(argumentOrder).count == argumentOrder.count,
                Set(argumentOrder) == Set(arguments.keys)
            {
                let members = try argumentOrder.map { key -> String in
                    let data = try JSONSerialization.data(
                        withJSONObject: [key: anyDict[key]!], options: .osaurusCanonical)
                    let object = String(decoding: data, as: UTF8.self)
                    return String(object.dropFirst().dropLast())
                }
                return "{" + members.joined(separator: ",") + "}"
            }
            // Sorted keys: replayed verbatim into the next turn's
            // `tool_calls[].function.arguments`; unstable ordering would
            // invalidate the local KV prefix cache. See
            // `JSONDeterminism.swift`.
            let data = try JSONSerialization.data(withJSONObject: anyDict, options: .osaurusCanonical)
            if let json = String(data: data, encoding: .utf8) {
                return json
            }
            mapperLog.error(
                "[tools] arguments for \(toolName, privacy: .public) serialised to non-UTF8 data"
            )
        } catch {
            mapperLog.error(
                "[tools] failed to serialise arguments for \(toolName, privacy: .public): \(error.localizedDescription, privacy: .public)"
            )
        }
        return errorEnvelope(toolName: toolName)
    }

    /// Structured error envelope returned by `serializeArguments` on every
    /// failure path. Wire shape is intentionally a valid JSON object so MCP
    /// (and any other downstream tool runner) can detect the failure by
    /// looking for the `_error` field — `MCPProviderTool` already does so.
    private static func errorEnvelope(toolName: String) -> String {
        "{\"_error\":\"argument_serialization_failed\",\"_tool\":\"\(toolName)\"}"
    }
}


/// Process-wide delta of `vm.add_wire_count_over_global_limit` between generation steps.
enum WireRejectionTracker {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var last: Int?

    /// Rejections since the previous call; `nil` when the counter cannot be read (unknown, never a limit).
    static func delta() -> Int? {
        guard let now = SystemWireBudget.snapshot().wireLimitRejections else { return nil }
        lock.lock(); defer { lock.unlock() }
        defer { last = now }
        guard let last else { return 0 }
        return max(0, now - last)
    }
}
