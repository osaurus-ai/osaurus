//
//  MLXBatchAdapter.swift
//  osaurus
//
//  Single MLX entry point: routes each request through `BatchEngine.generate`,
//  which emits authoritative `.chunk(String)` / `.reasoning(String)` /
//  `.toolCall(ToolCall)` / `.info(GenerateCompletionInfo)` events. Reasoning,
//  tool-call extraction, and text-level stop matching are all owned by the
//  library — osaurus passes `stopSequences` as `GenerateParameters.extraStopStrings`
//  and forwards every event through `GenerationEventMapper`.
//
//  Osaurus no longer parses tool calls, reasoning, or stop sequences at the
//  app layer — see `GenerationEventMapper` for the trivial `Generation` →
//  `ModelRuntimeEvent` bridge that replaced the old token-level
//  `StreamAccumulator` and app-side `StopSequenceBuffer`.
//
//  Cache coordinator: captured automatically by `container.makeBatchEngine`.
//  Multi-turn KV reuse, mediaSalt for VLMs, sliding-window cache support —
//  all handled inside the engine. We do not need to plumb anything cache-
//  related through this layer.
//

import CoreImage
import CryptoKit
import Foundation
import MLX
@preconcurrency import MLXLMCommon
import MLXRandom
import MLXVLM  // MediaProcessing for image downscaling
import os.log

private let batchAdapterLog = Logger(subsystem: "ai.osaurus", category: "BatchAdapter")

struct MLXBatchAdapter {
    /// "No request-level ceiling": the adaptive top rung is vmlx's runtime top rung for the loaded model (its
    /// verifier capability, `NativeMTPDepthPolicy.runtimeTopRung`). Equal to vmlx-swift's
    /// `NativeMTPDepthPolicy.adaptiveToRuntimeCeiling` (`.adaptive(maximumDepth: .max)`).
    static let nativeMTPAdaptiveNoHostCeiling = Int.max

    /// No hard draft depth: Adaptive governs the draft depth. An explicit depth button pins it
    /// (`.fixed`, the user's own choice); every other selection is Adaptive up to the runtime's top rung, which
    /// vmlx resolves per request from the loaded model. The app sets no ceiling of its own: the former
    /// `min(draftTokenLimit ?? 5, 5)` capped every model at depth 5, including a LiLiCorr block drafter whose
    /// blocks verify 7 drafts. `draftTokenLimit` is not a ceiling either: no product control sets it (the
    /// composer, Settings, the admin API and import all clear it through
    /// `NativeMTPSelectionDefault.adaptiveSelection`), so a value here is a stale default, and vmlx's launch
    /// resolver already applies it to the START depth only (`resolvedMTPLaunch`), and validates it there.
    static func nativeMTPDepthPolicy(
        _ settings: VMLXServerMTPSettings
    ) -> NativeMTPDepthPolicy {
        if settings.mode == .off
            || (settings.mode == .forceOn && settings.explicitDepth != nil)
        {
            return .fixed
        }
        return .adaptive(maximumDepth: nativeMTPAdaptiveNoHostCeiling)
    }

    /// Native MTP is tuned for real chat prefixes, not tiny cold-start
    /// prompts. A 19-token cold user-only prompt reproduced a native-MTP loop
    /// while the same request decoded correctly with AR greedy fallback.
    static let nativeMTPTinyPromptMinimumTokens = 24

    /// Aggregate live diagnostics across every resolved
    /// `BatchEngine`. Used by the Server settings pages to render
    /// the concurrency live readout without exposing
    /// `BatchEngine`/`Registry` to UI code.
    static func snapshotDiagnostics() async -> BatchDiagnosticsSnapshot? {
        await Registry.shared.snapshotDiagnostics()
    }

    /// Exact per-model engine capacity for subagent scheduling diagnostics.
    /// The returned values come from one vMLX actor turn; callers must not
    /// treat `nominalAvailableCount` as a reservation because another request
    /// may submit immediately after this observation.
    static func capacitySnapshot(
        for modelName: String,
        reconcilingTo configuredMaximum: Int? = nil
    ) async -> ModelBatchCapacitySnapshot? {
        await Registry.shared.capacitySnapshot(
            for: modelName,
            reconcilingTo: configuredMaximum
        )
    }

    /// Exact live cache-class transitions keyed by the model name used to
    /// create each BatchEngine. Unlike the aggregate compression counter,
    /// these snapshots prove how many layers converted and which mixed-cache
    /// layers remained native.
    static func turboQuantCacheTransitionsSnapshot() async
        -> [String: TurboQuantCacheTransitionSnapshot]
    {
        await Registry.shared.turboQuantCacheTransitionsSnapshot()
    }

    static func lastEffectiveGenerationSettingsSnapshot() async -> [String: EffectiveGenerationSettings] {
        await Registry.shared.lastEffectiveGenerationSettingsSnapshot()
    }

    /// Record the native-MTP runtime stats for the just-finished real turn,
    /// keyed by model. Completion-time (unlike `EffectiveGenerationSettings`,
    /// which is submit-time) so it can show what the ADAPTIVE controller
    /// actually settled on — e.g. a request that asked for depth 3 but ran
    /// depth 1 because acceptance collapsed. Captured for turns that
    /// produced native-MTP tokens. A failed/cancelled turn without stats clears
    /// only its own model's stale readout. Successful non-MTP and background
    /// turns leave it unchanged.
    static func recordLastMTPStats(modelName: String, stats: MTPStatsSummary?) async {
        await Registry.shared.recordLastMTPStats(modelName: modelName, stats: stats)
    }

    static func lastMTPStatsSnapshot() async -> [String: MTPStatsSummary] {
        await Registry.shared.lastMTPStatsSnapshot()
    }

    /// Record how much of the just-prefilled real request came back from a
    /// cache tier. Reported by the runtime's own `.cacheRestore` progress
    /// event, so a cold request records zero restored tokens rather than
    /// leaving the previous request's figure in place. Read back through
    /// `snapshotDiagnostics()`.
    static func recordLastCacheRestore(_ summary: CacheRestoreSummary) async {
        await Registry.shared.recordLastCacheRestore(summary)
    }

    /// Result handed back to `ModelRuntime`. The `Generation` stream is
    /// consumed by `GenerationEventMapper`, which translates the upstream
    /// events into `ModelRuntimeEvent`. The producer task exists so callers
    /// can cancel the underlying `BatchEngine` request via Swift's standard
    /// task-cancellation mechanism.
    struct PreparedStream {
        let stream: AsyncStream<Generation>
        let promptTokens: [Int]
        let genTask: Task<Void, Never>
        /// Nil when the request carried no thinking budget.
        var reasoningBudget: ReasoningBudgetReport? = nil
    }

    struct AudioPreencodeResult {
        let chat: [MLXLMCommon.Chat.Message]
        let inputCount: Int
        let convertedCount: Int
        let alreadyPreencodedCount: Int
    }

    struct EffectiveGenerationSettings: Equatable, Sendable {
        let stage: String
        let temperature: Float
        var maxTokens: Int
        let topP: Float
        let topK: Int
        let minP: Float
        let repetitionPenalty: Float?
        /// Resolved presence/frequency penalties, so the Live Activity readout
        /// can show what actually applied. Without them here the value would be
        /// enforced but invisible — the shape that let this gap go unnoticed.
        let presencePenalty: Float?
        let frequencyPenalty: Float?
        /// What actually drafts this request: `nativeMTP`, `dflash2`, or nil for
        /// ordinary decoding. Resolved, not requested — the Mode picker is an
        /// input to this, never a description of it.
        let draftStrategy: String?
        /// Why native MTP is NOT running when the user asked for it.
        ///
        /// Surface the actual load/request eligibility reason, rather than
        /// making a requested depth appear active when the engine runs AR.
        let mtpFallbackReason: String?
        let compiledBatchDecode: Bool
        /// The bundle snapshot used for this request. Readouts must not try to
        /// rediscover it by the short serving name after resolution or unload.
        var modelDefaults: LocalGenerationDefaults.Defaults = .empty
        /// Retained API diagnostic fields. Native MTP no longer substitutes
        /// a sampler, so both remain false for this resolver.
        var mtpGreedyEnforced: Bool = false
        var samplerWasChanged: Bool = false
    }

    static func effectiveGenerationSettings(
        modelName: String,
        generation: GenerationParameters,
        runtimeDefaults: VMLXServerGenerationDefaults,
        maxBatchSize: Int,
        modelDefaults: LocalGenerationDefaults.Defaults,
        draftStrategy: MLXLMCommon.DraftStrategy? = nil,
        nativeMTPFallbackReason: String? = nil,
        nativeMTPRequestFallback: Bool = false,
        cacheTopology: ModelCacheTopologySnapshot? = nil,
        thinkingEnabled: Bool? = nil,
        stage: String = "resolved"
    ) -> EffectiveGenerationSettings {
        // INVARIANT: mode defaults come from the bundle and follow the same
        // resolved thinking flag as the template. Explicit sampling still wins.
        let modelDefaults = modelDefaults.resolvingThinking(thinkingEnabled)
        let defaultTemperature: Float? = {
            if modelDefaults.doSample == false {
                return 0
            }
            return modelDefaults.temperature
        }()
        let engineDefaults = MLXLMCommon.GenerateParameters()

        // Explicit request and user settings outrank shipped defaults.
        // Osaurus must not invent a sampler override for speculation.
        let runtimeTopP: Float? = runtimeDefaults.topP.map { Float($0) }
        let runtimeMinP: Float? = runtimeDefaults.minP.map { Float($0) }
        let runtimeTopK: Int? = runtimeDefaults.topK
        let runtimeTemperature: Float? = runtimeDefaults.temperature.map { Float($0) }
        let runtimeMaxTokens: Int? = runtimeDefaults.maxTokens
        let runtimeRepetitionPenalty: Float? = runtimeDefaults.repetitionPenalty.map { Float($0) }
        let repetitionPenalty = Self.effectiveRepetitionPenalty(
            modelName: modelName,
            generation: generation,
            modelDefault: modelDefaults.repetitionPenalty,
            runtimeDefault: runtimeRepetitionPenalty
        )

        // Merge order: per-request → THE USER'S Sampling Defaults → model-shipped
        // defaults → vmlx engine defaults.
        //
        // The user's settings used to sit BEHIND the model's shipped defaults,
        // which made them inert: 83 of 95 bundles in a real local library ship
        // `temperature`/`top_p`/`top_k` in generation_config.json, so setting a
        // temperature in Settings changed nothing on almost every model. The
        // field was editable, saved, and had no effect — the same shape as the
        // context-length setting that could not constrain anything.
        //
        // A blank field really is absent, not zero: a persisted `generation`
        // block from a real run contains only `streamInterval` and
        // `diffusionMaxDenoisingSteps`. So a non-nil runtime value here is
        // always something the user deliberately chose, and deliberate choices
        // outrank a bundle's suggestion. Per-request still wins over both.
        let resolved = EffectiveGenerationSettings(
            stage: stage,
            temperature: generation.temperature
                ?? runtimeTemperature
                ?? defaultTemperature
                ?? engineDefaults.temperature,
            maxTokens: generation.maxTokensExplicit
                ? generation.maxTokens
                : (runtimeMaxTokens ?? modelDefaults.maxTokens ?? generation.maxTokens),
            topP: generation.topPOverride ?? runtimeTopP ?? modelDefaults.topP ?? engineDefaults.topP,
            topK: generation.topKOverride ?? runtimeTopK ?? modelDefaults.topK ?? engineDefaults.topK,
            minP: generation.minPOverride ?? runtimeMinP ?? modelDefaults.minP ?? engineDefaults.minP,
            repetitionPenalty: repetitionPenalty,
            presencePenalty: generation.presencePenalty ?? modelDefaults.presencePenalty,
            frequencyPenalty: generation.frequencyPenalty ?? modelDefaults.frequencyPenalty,
            draftStrategy: draftStrategy.flatMap {
                if case .dspark(let path) = $0,
                    VMLXServerRuntimeSettings.declaresHyV4FlashInlineDFly2Drafter(path)
                {
                    return "dfly2"
                }
                return $0.kindName
            },
            mtpFallbackReason: nativeMTPFallbackReason,
            compiledBatchDecode: nativeMTPRequestFallback
                ? false
                : shouldEnableCompiledBatchDecode(
                    modelName: modelName,
                    maxBatchSize: maxBatchSize,
                    cacheTopology: cacheTopology
                ),
            modelDefaults: modelDefaults
        )
        return resolved
    }

    static func recordPendingEffectiveGenerationSettings(
        modelName: String,
        modelId: String,
        generation: GenerationParameters,
        runtimeDefaults: VMLXServerGenerationDefaults,
        maxBatchSize: Int
    ) async {
        // `last_effective_generation` is user/API request telemetry. Chat
        // prefill warm-ups deliberately submit `temperature=0, maxTokens=1`
        // after a visible turn; letting that housekeeping request overwrite
        // the row makes the admin endpoint describe the warm-up instead of
        // the generation the user just observed.
        guard shouldRecordAsLastEffectiveGeneration(generation) else { return }
        let modelDefaults = LocalGenerationDefaults.defaults(forModelId: modelId)
        let effective = Self.effectiveGenerationSettings(
            modelName: modelName,
            generation: generation,
            runtimeDefaults: runtimeDefaults,
            maxBatchSize: maxBatchSize,
            modelDefaults: modelDefaults,
            thinkingEnabled: thinkingEnabledForSampling(
                generation: generation,
                modelName: modelName,
                modelDefaults: modelDefaults
            ),
            stage: "pending_preload"
        )
        await Registry.shared.recordEffectiveGenerationSettings(
            modelName: modelName,
            settings: effective
        )
    }

    /// Output budget for a chat step with no explicit, user, or bundle cap:
    /// the positions left after the prompt in the chat window (bundle
    /// context lowered by Context Window Cap), further bounded by the loaded
    /// coordinator's KV cap. The KV cap
    /// only rolls the window for long prompts, so without this bound a long
    /// output on a short prompt would grow KV past the memory-safety plan.
    /// nil (keep the resolved value) when a request, runtime setting, or
    /// bundle `max_new_tokens` set the cap, the window is unknown, or the
    /// prompt already fills it.
    static func contextDerivedOutputTokens(
        generation: GenerationParameters, runtimeMaxTokens: Int?, bundleMaxTokens: Int?,
        promptTokens: Int, chatContextWindow: Int?, kvRetentionCap: Int?
    ) -> Int? {
        guard generation.implicitOutputFillsContext, !generation.maxTokensExplicit,
            runtimeMaxTokens == nil, bundleMaxTokens == nil,
            let window = CodexCLIConfiguration.effectiveContextWindow(
                bundleContextLength: chatContextWindow, kvRetentionCap: kvRetentionCap),
            promptTokens >= 0, window > promptTokens
        else { return nil }
        return window - promptTokens
    }

    static func shouldRecordAsLastEffectiveGeneration(
        _ generation: GenerationParameters
    ) -> Bool {
        // Auxiliary generations (follow-up suggestions at 0.4/256, titles at
        // 0.2/96, compaction…) run right after the user's turn and used to
        // overwrite the row: the Live Activity readout then showed
        // "temp 0.4 · max 256" for a chat turn that actually ran the bundle's
        // 0.7 / 16384 (observed live 2026-09-05). Same rule as the warm-up.
        !generation.warmupPrefill && !generation.auxiliaryCacheIntent
    }

    static func effectiveDraftStrategy(
        generation: GenerationParameters,
        draftStrategy: MLXLMCommon.DraftStrategy?,
        promptTokenCount: Int? = nil,
        disableNativeMTP: Bool = false
    ) -> MLXLMCommon.DraftStrategy? {
        guard draftStrategy?.usesNativeMTP == true else {
            return draftStrategy
        }
        if disableNativeMTP {
            return nil
        }
        // Preserve the resolved sampler. The engine selects greedy or exact
        // sampled verification; capability fallback must not alter sampling.
        if let promptTokenCount,
            promptTokenCount < nativeMTPTinyPromptMinimumTokens
        {
            return nil
        }
        return draftStrategy
    }

    static func nativeMTPFallbackReason(
        requestedNativeMTP: Bool = false,
        requestedDraftStrategy: MLXLMCommon.DraftStrategy?,
        effectiveDraftStrategy: MLXLMCommon.DraftStrategy?,
        promptTokenCount: Int,
        coldWarmup: Bool,
        reasoningBudgetArmed: Bool = false,
        loadResolutionReason: String? = nil
    ) -> String? {
        guard requestedNativeMTP || requestedDraftStrategy?.usesNativeMTP == true else {
            return nil
        }
        // A fallback reason describes a strategy that was requested but did
        // not run. Sampling no longer drops native MTP: the submit path keeps
        // it active and resolves its running sampler separately. Reporting
        // `explicit_sampling` while `native_mtp:dN` actually executes makes
        // the eval/API telemetry internally contradictory.
        guard effectiveDraftStrategy?.usesNativeMTP != true else { return nil }
        if requestedDraftStrategy?.usesNativeMTP == true, reasoningBudgetArmed {
            return "reasoning_budget"
        }
        if requestedDraftStrategy?.usesNativeMTP == true, coldWarmup {
            return "cold_warmup"
        }
        if requestedDraftStrategy?.usesNativeMTP == true,
            promptTokenCount < nativeMTPTinyPromptMinimumTokens
        {
            return "tiny_prompt"
        }
        return loadResolutionReason
    }

    private static func effectiveRepetitionPenalty(
        modelName: String,
        generation: GenerationParameters,
        modelDefault: Float?,
        runtimeDefault: Float?
    ) -> Float? {
        if let explicit = generation.repetitionPenalty {
            return explicit
        }

        // Same precedence correction as the other sampler fields: the user's
        // Sampling Default outranks the bundle's shipped one. Behind the
        // model's value it was inert on any bundle that ships a penalty.
        let resolved = runtimeDefault ?? modelDefault
        return resolved
    }

    /// Process-wide gate for the single-slot runtime path. With
    /// `maxBatchSize == 1`, vmlx can route through its TokenIterator-backed
    /// solo fast path. There is no batching upside to overlapping a second
    /// prompt-prep/eval against an active solo decode, and MLX/Metal command
    /// encoders are not safe to drive concurrently across solo engines.
    actor SoloGenerationGate {
        private var busy = false
        private struct Waiter {
            let id: UUID
            let continuation: CheckedContinuation<Bool, Never>
        }
        private var waiters: [Waiter] = []

        struct Lease: @unchecked Sendable {
            fileprivate let gate: SoloGenerationGate

            func release() async {
                await gate.release()
            }
        }

        func acquire(modelName: String) async -> Lease? {
            guard !Task.isCancelled else { return nil }
            if !busy {
                busy = true
                return Lease(gate: self)
            }

            let id = UUID()
            let acquired = await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    if Task.isCancelled {
                        continuation.resume(returning: false)
                    } else {
                        waiters.append(Waiter(id: id, continuation: continuation))
                    }
                }
            } onCancel: {
                Task { await self.cancelWaiter(id) }
            }
            return acquired ? Lease(gate: self) : nil
        }

        private func cancelWaiter(_ id: UUID) {
            guard let index = waiters.firstIndex(where: { $0.id == id }) else { return }
            let waiter = waiters.remove(at: index)
            waiter.continuation.resume(returning: false)
        }

        private func release() {
            guard busy else { return }
            if !waiters.isEmpty {
                let next = waiters.removeFirst()
                next.continuation.resume(returning: true)
            } else {
                busy = false
            }
        }
    }

    // MARK: - Per-model engine cache

    /// Per-process cache of `BatchEngine` instances keyed by model name.
    ///
    /// Engines are heavyweight: they hold a captured `ModelContext` and run a
    /// background scheduling task. Creating one per request would defeat the
    /// continuous-batching point — the whole reason `BatchEngine` exists is
    /// to share a single forward pass across overlapping requests, which can
    /// only happen if those requests submit into the *same* engine instance.
    actor Registry {
        static let shared = Registry()
        private let soloGate = SoloGenerationGate()

        /// Single-flight cache for the per-model `BatchEngine` instance.
        /// Coalesces concurrent first-fetch callers onto the same
        /// creation `Task` so the registry never returns two `BatchEngine`
        /// objects bound to the same MLX `ModelContainer`. Two engines
        /// on one container would put concurrent producers on the shared
        /// GPU command queue, which surfaces as a Metal completion-queue
        /// abort. See `TaskCoalescer` for the construction-order
        /// invariant the coalescer enforces.
        private let coalescer = TaskCoalescer<BatchEngine>()
        private var nativeMTPWarmModels: Set<String> = []
        private var lastEffectiveGenerationSettings: [String: EffectiveGenerationSettings] = [:]
        /// Last native-MTP runtime stats per model, captured at completion.
        /// Populated only for turns the native-MTP iterator produced, so a
        /// non-MTP family never appears here. A failed/cancelled turn without
        /// stats removes that model's previous value rather than misattributing it.
        private var lastMTPStats: [String: MTPStatsSummary] = [:]
        /// Cache restore of the most recent real request, across models.
        private var lastCacheRestore: CacheRestoreSummary?
        /// Counters from engines and cache coordinators that have left the
        /// live resident set. Before this accumulator, switching model A to B
        /// made process-level diagnostics decrease because A simply vanished
        /// from the aggregate. Eval and `spawn_batch` before/after subtraction
        /// then emitted impossible negative cache deltas.
        private var processLifetimeCounters = ProcessLifetimeBatchCounters()
        private var hasRetiredDiagnostics = false

        /// Returns the cached engine for `modelName`, creating it on first
        /// use from the supplied `ModelContainer`. The container's existing
        /// cache coordinator is captured automatically by `makeBatchEngine`.
        ///
        /// `BatchEngine.maxBatchSize` is mutable at runtime as of vmlx
        /// `b9da180` via `BatchEngine.updateMaxBatchSize(_:)`. When a later
        /// request asks for a different `maxBatchSize` than the cached
        /// engine's, we hot-resize the existing engine instead of rebuilding
        /// (which would have raced in-flight callers holding the cached
        /// handle). vmlx's `updateMaxBatchSize` is fail-closed: an
        /// `engineShutdown` throw means the engine has been torn down and
        /// the next caller will create a fresh one through the coalescer.
        ///
        /// Submitting to a shut-down engine returns a `.cancelled` info
        /// event from vmlx (`b9da180`), so even if a stale handle leaks
        /// past this gate the upstream stream finishes cleanly instead of
        /// restarting GPU work.
        func engine(
            for modelName: String,
            container: ModelContainer,
            maxBatchSize: Int
        ) async -> BatchEngine {
            let engine = await makeAndRegister(
                modelName: modelName,
                maxBatchSize: maxBatchSize
            ) {
                await container.makeBatchEngine(maxBatchSize: maxBatchSize)
            }
            // `BatchEngine.maxBatchSize` is actor-isolated; the await
            // suspends the registry actor while we read it. Subsequent
            // callers see the engine in `coalescer` already and won't
            // race the read.
            let cached = await engine.maxBatchSize
            if cached != maxBatchSize {
                do {
                    try await engine.updateMaxBatchSize(maxBatchSize)
                    batchAdapterLog.info(
                        "registry: hot-resized BatchEngine for \(modelName, privacy: .public) maxBatchSize=\(cached, privacy: .public) → \(maxBatchSize, privacy: .public)"
                    )
                } catch BatchEngineConfigurationError.engineShutdown {
                    // The cached engine was torn down between calls. Leaving
                    // it in `values` would loop here forever (every future
                    // call would resize-fail-and-return the same dead
                    // handle). Evict it so the coalescer's next first-fetch
                    // builds a fresh engine. The dispose step is a defensive
                    // shutdown — vmlx makes shutdown idempotent, and
                    // tombstoning across the dispose blocks racers from
                    // building a fresh BatchEngine on the same
                    // `ModelContainer` while teardown completes.
                    batchAdapterLog.notice(
                        "registry: cached BatchEngine for \(modelName, privacy: .public) is shut down; evicting and rebuilding at maxBatchSize=\(maxBatchSize, privacy: .public)"
                    )
                    let removed = await coalescer.remove(modelName) { engine in
                        await engine.shutdown()
                    }
                    if let removed {
                        await recordRetiredEngineCounters(removed)
                    }
                    // Rebuild via the same path. The new engine is
                    // constructed with `maxBatchSize` directly, so the
                    // resize check on the recursive call sees a match and
                    // skips `updateMaxBatchSize`.
                    return await self.engine(
                        for: modelName,
                        container: container,
                        maxBatchSize: maxBatchSize
                    )
                } catch {
                    // Other errors (e.g. `invalidMaxBatchSize` from a
                    // caller bug) leave the cached engine intact — it's
                    // still serving requests at its construction value, and
                    // the next valid resize call will succeed.
                    batchAdapterLog.notice(
                        "registry: BatchEngine for \(modelName, privacy: .public) rejected updateMaxBatchSize(\(maxBatchSize, privacy: .public)) — \(String(describing: error), privacy: .public). Engine continues at cached \(cached, privacy: .public)."
                    )
                }
            }
            return engine
        }

        /// Test seam. Coalesces a concurrent first-fetch using a custom
        /// `factory`, returning whatever the factory produces. Production
        /// callers go through `engine(for:container:maxBatchSize:)`. The
        /// `maxBatchSize` argument is only used in the log line.
        internal func makeAndRegister(
            modelName: String,
            maxBatchSize: Int,
            factory: @Sendable @escaping () async -> BatchEngine
        ) async -> BatchEngine {
            let engine = await coalescer.value(for: modelName, factory: factory)
            batchAdapterLog.info(
                "registry: ready BatchEngine for \(modelName, privacy: .public) maxBatchSize=\(maxBatchSize, privacy: .public)"
            )
            return engine
        }

        /// Diagnostic accessor. Test-only; production callers do not need
        /// to inspect the coalescer's internal state. `draining` reports
        /// engines whose in-flight creation has been claimed by a
        /// concurrent `shutdownEngine` / `shutdownAll` but whose factory
        /// has not yet completed.
        internal func registrySnapshot() async -> (resolved: Int, inFlight: Int, draining: Int) {
            await coalescer.snapshot()
        }

        func recordEffectiveGenerationSettings(
            modelName: String,
            settings: EffectiveGenerationSettings
        ) {
            lastEffectiveGenerationSettings[modelName] = settings
        }

        func lastEffectiveGenerationSettingsSnapshot() -> [String: EffectiveGenerationSettings] {
            lastEffectiveGenerationSettings
        }

        func recordLastMTPStats(modelName: String, stats: MTPStatsSummary?) {
            lastMTPStats[modelName] = stats
        }

        func lastMTPStatsSnapshot() -> [String: MTPStatsSummary] {
            lastMTPStats
        }

        func recordLastCacheRestore(_ summary: CacheRestoreSummary) {
            lastCacheRestore = summary
        }

        func turboQuantCacheTransitionsSnapshot() async
            -> [String: TurboQuantCacheTransitionSnapshot]
        {
            let entries = await coalescer.resolvedEntries()
            var result: [String: TurboQuantCacheTransitionSnapshot] = [:]
            for (modelName, engine) in entries {
                if let transition = await engine.lastTurboQuantCacheTransitionForDiagnostics {
                    result[modelName] = transition
                }
            }
            return result
        }

        /// Read one resolved engine's atomic capacity state. Registry keys are
        /// canonical installed-model names; matching is case-insensitive only
        /// to tolerate filesystem/product-name casing, never by a potentially
        /// ambiguous repository tail.
        func capacitySnapshot(
            for requestedModelName: String,
            reconcilingTo requestedMaximum: Int? = nil
        ) async -> ModelBatchCapacitySnapshot? {
            let entries = await coalescer.resolvedEntries()
            guard
                let entry = entries.first(where: {
                    $0.0.caseInsensitiveCompare(requestedModelName) == .orderedSame
                })
            else {
                return nil
            }
            if let requestedMaximum {
                let current = await entry.1.maxBatchSize
                if current != requestedMaximum {
                    do {
                        try await entry.1.updateMaxBatchSize(requestedMaximum)
                    } catch BatchEngineConfigurationError.engineShutdown {
                        let removed = await coalescer.remove(entry.0) { engine in
                            await engine.shutdown()
                        }
                        if let removed {
                            await recordRetiredEngineCounters(removed)
                        }
                        return nil
                    } catch {
                        let detail =
                            "capacity reconcile: \(entry.0) could not apply "
                            + "maxBatchSize=\(requestedMaximum): \(String(describing: error))"
                        batchAdapterLog.error("\(detail, privacy: .public)")
                    }
                }
            }
            let snapshot = await entry.1.capacitySnapshot
            if snapshot.isShutdown {
                let removed = await coalescer.remove(entry.0) { engine in
                    await engine.shutdown()
                }
                if let removed {
                    await recordRetiredEngineCounters(removed)
                }
                return nil
            }
            return ModelBatchCapacitySnapshot(
                modelName: entry.0,
                requestedMaximum: snapshot.requestedMaximum,
                architectureMaximum: snapshot.architectureMaximum,
                configuredMaximum: snapshot.configuredMaximum,
                activeCount: snapshot.activeCount,
                pendingCount: snapshot.pendingCount,
                nominalAvailableCount: snapshot.nominalAvailableCount,
                activeHighWatermark: snapshot.activeCountHighWatermark,
                isAcceptingRequests: snapshot.isAcceptingRequests,
                isShutdown: snapshot.isShutdown
            )
        }

        /// Aggregate live BatchEngine diagnostics across every resolved
        /// engine in the registry, folding monotonic counters from retired
        /// engines/model residencies forward for the rest of this process.
        /// Occupancy, capacity, and loaded-model topology remain live-only.
        /// Used by the Server settings pages, APIs, delegation diagnostics,
        /// and eval harness. Returns `nil` only before any engine has existed.
        func snapshotDiagnostics() async -> BatchDiagnosticsSnapshot? {
            let entries = await coalescer.resolvedEntries()
            guard !entries.isEmpty || hasRetiredDiagnostics else { return nil }

            var pending = 0
            var active = 0
            var highWatermark = 0
            var configuredCapacity = 0
            var nominalAvailableCapacity = 0
            var capacityRows: [String] = []
            var decodeSplit = 0
            var turbo = 0
            var accepting = true
            let modelSummaries = await ModelRuntime.shared.cachedModelSummaries()
            var nativeDepths = Set<Int>()
            var cacheEnabled = 0
            var hybrid = 0
            var pagedIncompatible = 0
            var prefixHits = 0
            var prefixMisses = 0
            var pagedEvictions = 0
            var diskL2Hits = 0
            var diskL2Misses = 0
            var diskL2Stores = 0
            // Root-wide gauges: every model's DiskCache reads the SAME
            // cacheDir/cache_index.db with no modelKey predicate, so each
            // reports the identical whole-root figure. MAX, never sum --
            // summing would multiply the reported size by the model count.
            var diskL2PayloadBytes = 0
            var diskL2MaxBytes = 0
            // Per-instance counters, so these genuinely accumulate.
            var diskL2Evictions = 0
            var diskL2EvictedBytes = 0
            var diskL2QuotaPasses = 0
            var diskL2FailedIndexWrites = 0
            var diskL2PressureEventSeq = 0
            // DispatchTime.uptimeNanoseconds is process-wide. Select readings
            // by that clock; the summed report count is not an event identity.
            var diskL2LastQuotaPassMs = 0.0
            var diskL2PressureKind: String?
            var diskL2PressureChainId: String?
            var diskL2PressureTick: UInt64 = 0
            var diskL2QuotaTick: UInt64 = 0
            var diskRoots: [URL: (bytes: Int, cap: Int)] = [:]
            var ssmHits = 0
            var ssmMisses = 0
            var ssmReDerives = 0
            for summary in modelSummaries {
                if let depth = summary.nativeMTPDepth {
                    nativeDepths.insert(depth)
                }
                guard let stats = summary.cacheStats else { continue }
                cacheEnabled += 1
                if stats.isHybrid { hybrid += 1 }
                if stats.isPagedIncompatible { pagedIncompatible += 1 }
                if let pagedStats = stats.pagedStats {
                    prefixHits += pagedStats.cacheHits
                    prefixMisses += pagedStats.cacheMisses
                    pagedEvictions += pagedStats.evictions
                }
                if let diskStats = stats.diskStats {
                    diskL2Hits += diskStats.hits
                    diskL2Misses += diskStats.misses
                    diskL2Stores += diskStats.stores
                    if let directory = summary.cacheDiskDirectory {
                        let root = directory.standardizedFileURL.resolvingSymlinksInPath()
                        let prior = diskRoots[root] ?? (bytes: 0, cap: 0)
                        diskRoots[root] = (
                            max(prior.bytes, diskStats.currentPayloadBytes),
                            max(prior.cap, diskStats.maxSizeBytes)
                        )
                    }
                    diskL2Evictions += diskStats.evictions
                    diskL2EvictedBytes = Self.saturatingSum(
                        diskL2EvictedBytes,
                        Int(clamping: diskStats.evictedBytes)
                    )
                    diskL2QuotaPasses += diskStats.quotaPasses
                    diskL2FailedIndexWrites += diskStats.failedIndexWrites
                    diskL2PressureEventSeq = Self.saturatingSum(
                        diskL2PressureEventSeq,
                        Int(clamping: diskStats.pressureEventSeq)
                    )
                    if diskStats.lastQuotaPassTick > diskL2QuotaTick {
                        diskL2QuotaTick = diskStats.lastQuotaPassTick
                        diskL2LastQuotaPassMs = diskStats.lastQuotaPassMs
                    }
                    if let event = diskStats.lastPressureEvent,
                        diskStats.lastPressureEventTick > diskL2PressureTick
                    {
                        diskL2PressureKind = event.kind.rawValue
                        diskL2PressureChainId = event.chainId
                        diskL2PressureTick = diskStats.lastPressureEventTick
                    }
                }
                ssmHits += stats.ssmStats.hits
                ssmMisses += stats.ssmStats.misses
                ssmReDerives += stats.ssmStats.reDerives
            }
            for usage in diskRoots.values {
                diskL2PayloadBytes = Self.saturatingSum(diskL2PayloadBytes, usage.bytes)
                diskL2MaxBytes = Self.saturatingSum(diskL2MaxBytes, usage.cap)
            }
            for (modelName, engine) in entries {
                let capacity = await engine.capacitySnapshot
                pending += capacity.pendingCount
                active += capacity.activeCount
                highWatermark = max(
                    highWatermark,
                    capacity.activeCountHighWatermark
                )
                configuredCapacity += capacity.configuredMaximum
                nominalAvailableCapacity += capacity.nominalAvailableCount
                capacityRows.append("\(modelName): \(capacity.configuredMaximum)")
                decodeSplit += await engine.decodeCompatibilitySplitCountForDiagnostics
                turbo += await engine.turboQuantCompressionCountForDiagnostics
                if !capacity.isAcceptingRequests {
                    accepting = false
                }
            }
            let live = BatchDiagnosticsSnapshot(
                pendingCount: pending,
                activeCount: active,
                activeHighWatermark: highWatermark,
                configuredEngineCapacity: configuredCapacity,
                nominalAvailableCapacity: nominalAvailableCapacity,
                engineCapacitySummary: capacityRows.sorted().joined(separator: ", "),
                decodeSplitCount: decodeSplit,
                turboQuantCompressions: turbo,
                isAcceptingRequests: accepting,
                loadedModelCount: modelSummaries.count,
                nativeMTPModelCount: modelSummaries.filter { $0.nativeMTPDepth != nil }.count,
                nativeMTPDepthSummary: nativeDepths.sorted().map { "d\($0)" }.joined(separator: ", "),
                cacheEnabledModelCount: cacheEnabled,
                hybridModelCount: hybrid,
                pagedIncompatibleModelCount: pagedIncompatible,
                prefixHits: prefixHits,
                prefixMisses: prefixMisses,
                pagedEvictions: pagedEvictions,
                diskL2Hits: diskL2Hits,
                diskL2Misses: diskL2Misses,
                diskL2Stores: diskL2Stores,
                ssmCompanionHits: ssmHits,
                ssmCompanionMisses: ssmMisses,
                ssmCompanionReDerives: ssmReDerives,
                diskL2PayloadBytes: diskL2PayloadBytes,
                diskL2MaxBytes: diskL2MaxBytes,
                diskL2Evictions: diskL2Evictions,
                diskL2EvictedBytes: diskL2EvictedBytes,
                diskL2QuotaPasses: diskL2QuotaPasses,
                diskL2LastQuotaPassMs: diskL2LastQuotaPassMs,
                diskL2FailedIndexWrites: diskL2FailedIndexWrites,
                diskL2PressureEventSeq: diskL2PressureEventSeq,
                diskL2PressureKind: diskL2PressureKind,
                diskL2PressureChainId: diskL2PressureChainId,
                lastCacheRestore: lastCacheRestore
            )
            return processLifetimeCounters.mergingCounters(into: live)
        }

        private static func saturatingSum(_ lhs: Int, _ rhs: Int) -> Int {
            let (sum, overflow) = lhs.addingReportingOverflow(max(0, rhs))
            return overflow ? Int.max : sum
        }

        /// Fold one container's final cache-coordinator counters into the
        /// process lifetime after `ModelRuntime` has removed that holder from
        /// its live dictionary. The call ordering prevents a transient double
        /// count: until removal the counters are in the live summary; after
        /// removal they are represented here.
        func recordRetiredCacheCounters(_ counters: ProcessLifetimeBatchCounters) {
            processLifetimeCounters.absorb(counters)
            hasRetiredDiagnostics = true
        }

        private func recordRetiredEngineCounters(_ engine: BatchEngine) async {
            let capacity = await engine.capacitySnapshot
            let counters = ProcessLifetimeBatchCounters(
                activeHighWatermark: capacity.activeCountHighWatermark,
                decodeSplitCount: await engine.decodeCompatibilitySplitCountForDiagnostics,
                turboQuantCompressions:
                    await engine.turboQuantCompressionCountForDiagnostics
            )
            processLifetimeCounters.absorb(counters)
            hasRetiredDiagnostics = true
        }

        /// Shut down and remove the engine for `modelName`. Safe to call
        /// when no engine exists. Pending requests on the engine receive a
        /// `.cancelled` info event before the actor exits.
        ///
        /// Uses the coalescer's `dispose:` variant so the
        /// `engine.shutdown()` call runs INSIDE the `draining[key]`
        /// tombstone window. A racing `value(for:)` for the same model
        /// waits for the shutdown to complete before its post-drain fresh
        /// factory builds a new `BatchEngine` — preventing two engines on
        /// one `ModelContainer` (the Metal-abort scenario the registry
        /// exists to prevent).
        func shutdownEngine(for modelName: String) async {
            nativeMTPWarmModels.remove(modelName)
            let removed = await coalescer.remove(modelName) { engine in
                await engine.shutdown()
                batchAdapterLog.info(
                    "registry: shutdown BatchEngine for \(modelName, privacy: .public)"
                )
            }
            if let removed {
                await recordRetiredEngineCounters(removed)
            }
        }

        /// Shut down every cached engine. Used by `ModelRuntime.clearAll()`.
        /// Drains in-flight creations and resolved entries through the
        /// coalescer's `dispose:` variant so per-key tombstones stay set
        /// across the per-engine `shutdown()` — same race protection as
        /// `shutdownEngine(for:)`, applied to every cached entry.
        func shutdownAll() async {
            nativeMTPWarmModels.removeAll()
            let removed = await coalescer.removeAll { modelName, engine in
                await engine.shutdown()
                batchAdapterLog.info(
                    "registry: shutdown BatchEngine for \(modelName, privacy: .public)"
                )
            }
            for (_, engine) in removed {
                await recordRetiredEngineCounters(engine)
            }
        }

        func acquireSoloLease(for modelName: String) async -> SoloGenerationGate.Lease? {
            await soloGate.acquire(modelName: modelName)
        }

        func consumeNativeMTPColdWarmup(modelName: String, requested: Bool) -> Bool {
            guard requested else { return false }
            if nativeMTPWarmModels.contains(modelName) {
                return false
            }
            nativeMTPWarmModels.insert(modelName)
            batchAdapterLog.info(
                "native MTP cold warmup: first request for \(modelName, privacy: .public) uses AR before enabling native MTP"
            )
            return true
        }

        func isNativeMTPWarm(modelName: String) -> Bool {
            nativeMTPWarmModels.contains(modelName)
        }

        /// Un-warms a model whose load-time warmup generation failed after
        /// it had already consumed the cold-warmup flag, so the next real
        /// request runs the AR warmup exactly as it would have without the
        /// load-time attempt.
        func resetNativeMTPWarmup(modelName: String) {
            nativeMTPWarmModels.remove(modelName)
        }

    }

    // MARK: - Native MTP load-time warmup

    /// Escape hatch in case a family surfaces a first-generation issue that
    /// the two-token warmup does not absorb:
    ///   defaults write ai.osaurus ai.osaurus.mtp.disableLoadWarmup -bool true
    static let mtpLoadWarmupDisabledKey = "ai.osaurus.mtp.disableLoadWarmup"

    /// The prompt is intentionally well above `nativeMTPTinyPromptMinimumTokens`.
    /// A short prompt such as "Hi" consumes the AR cold flag but the following
    /// request still cannot enter native MTP, so it never builds the D3 verifier
    /// buffer working set that determines first-user-request speed.
    static let nativeMTPLoadWarmupPrompt = """
        Count from one through thirty two, one number per line, with no explanation. \
        This hidden deterministic request initializes native speculative decoding \
        and its verifier buffers before the first visible user request begins.
        """
    static let nativeMTPLoadWarmupVerifierTokens = 8

    /// Runs the native-MTP cold warmup at model-load time instead of on the
    /// user's first request. The registry's cold-warmup rule forces the first
    /// generation per model into plain AR mode. We therefore need two bounded
    /// generations through the regular `generate` path: an AR bootstrap that
    /// consumes the flag, followed by a real native-MTP generation that runs
    /// the D3 verifier and materializes its hot Metal buffers. The historical
    /// single two-token "Hi" generation performed only the AR half and never
    /// executed native MTP at all.
    ///
    /// Failure is non-fatal and self-healing: the warm flag is reset so the
    /// next real request performs the AR warmup exactly as before.
    static func warmupNativeMTPAtLoad(
        modelName: String,
        container: ModelContainer,
        modelDefaults: LocalGenerationDefaults.Defaults,
        draftStrategy: MLXLMCommon.DraftStrategy?,
        runtime: RuntimeConfig,
        maxBatchSize: Int
    ) async {
        if case .uno(let adapterPath, _)? = draftStrategy {
            await warmupUnoAtLoad(
                modelName: modelName, container: container, adapterPath: adapterPath,
                maxBatchSize: maxBatchSize)
            return
        }
        // DeepSeek-V4.1 dSpark (`.dspark`) is deliberately not warmed here. Its head (~8.9 GB) is
        // attached by vmlx on the first request that can use it and stays resident after, so a load
        // warmup would only move that cost earlier, at the price of committing it before any request:
        // a V4.1 JANG_2K bundle is ~206 GB resident on a 256 GB Mac, and the warmup generation also
        // allocates its own KV and verify activations on top. Lazily, a session that never runs a
        // dSpark-eligible request (media prefill, `VMLX_DSV41_DSPARK=0`, sampled with
        // `VMLX_DSV41_DSPARK_SAMPLED=0`) never pays for the head. The first dSpark request therefore
        // includes the head load.
        if draftStrategy?.usesDFlash2 == true {
            await warmupDFlash2AtLoad(
                modelName: modelName, container: container, modelDefaults: modelDefaults,
                draftStrategy: draftStrategy, runtime: runtime, maxBatchSize: maxBatchSize)
            return
        }
        guard draftStrategy?.usesNativeMTP == true else { return }
        guard !UserDefaults.standard.bool(forKey: mtpLoadWarmupDisabledKey) else { return }
        guard await !Registry.shared.isNativeMTPWarm(modelName: modelName) else { return }

        let startedAt = CFAbsoluteTimeGetCurrent()
        do {
            func runWarmup(maxTokens: Int) async throws {
                let prepared = try await generate(
                    modelName: modelName,
                    container: container,
                    modelDefaults: modelDefaults,
                    buildChat: {
                        [MLXLMCommon.Chat.Message(role: .user, content: nativeMTPLoadWarmupPrompt)]
                    },
                    buildToolsSpec: { nil },
                    generation: GenerationParameters(
                        temperature: 0,
                        maxTokens: maxTokens,
                        auxiliaryCacheIntent: true
                    ),
                    toolChoice: nil,
                    stopSequences: [],
                    draftStrategy: draftStrategy,
                    runtime: runtime,
                    maxBatchSize: maxBatchSize
                )
                for await _ in prepared.stream {}
            }

            // Phase 1 is deliberately AR: consumeNativeMTPColdWarmup disables
            // MTP for the first generation after every model load.
            try await runWarmup(maxTokens: 2)
            // Phase 2 sees the warm flag and must actually exercise the native
            // verifier. Eight output tokens cover at least two D3 verifier
            // steps without adding material load latency.
            try await runWarmup(maxTokens: nativeMTPLoadWarmupVerifierTokens)
            let elapsedMs = Int((CFAbsoluteTimeGetCurrent() - startedAt) * 1000)
            batchAdapterLog.info(
                "native MTP load warmup: AR bootstrap plus verifier warmup completed for \(modelName, privacy: .public) in \(elapsedMs, privacy: .public)ms; first user request decodes with MTP"
            )
        } catch {
            // The failed generation may already have consumed the warm flag;
            // reset it so the request path's AR warmup applies unchanged.
            await Registry.shared.resetNativeMTPWarmup(modelName: modelName)
            batchAdapterLog.notice(
                "native MTP load warmup failed for \(modelName, privacy: .public): \(String(describing: error), privacy: .public) — falling back to first-request AR warmup"
            )
        }
    }

    /// Whether a generation takes the model's solo lease before it is submitted.
    ///
    /// A drafted request whose speculation runs on the engine's exclusive solo path takes it even
    /// under continuous batching (maxBatchSize > 1), so a second such request on the same model (a
    /// spawned subagent, a parallel delegation) queues behind the first and drafts too, instead of
    /// being cancelled (DFlash 2) or demoted to plain autoregressive decode (DeepSeek-V4.1 dSpark;
    /// vmlx `BatchEngine.generate` drops `.dspark` when the solo path is busy). Ordinary batched
    /// requests take no lease and still share the engine; the engine decodes a drafted request
    /// autoregressively if it arrives while batched slots are active.
    ///
    /// Covers native MTP, DFlash 2 (including MiniCPM's DSpark drafter, which runs on the
    /// DFlash 2 path), DeepSeek-V4.1's bundled dSpark head (`DraftStrategy.dspark`), Uno,
    /// and block diffusion — all of which execute on `BatchEngine`'s exclusive solo path.
    static func requiresSoloLease(maxBatchSize: Int, draftStrategy: MLXLMCommon.DraftStrategy?) -> Bool {
        maxBatchSize == 1
            || draftStrategy?.usesNativeMTP == true
            || draftStrategy?.usesDFlash2 == true
            || draftStrategy?.usesDSpark == true
            || draftStrategy?.usesUno == true
            || draftStrategy?.usesBlockDiffusion == true
    }

    /// DFlash 2 / DSpark: one short drafted generation right after load. The engine loads the
    /// drafter lazily on the first drafted request and builds each verify width's graph on first use,
    /// so without this the first chat paid it: MiniCPM-V 4.7 35B-A3B JANGH2, first image turn TTFT
    /// 4.8 s and 16 tok/s against 0.7 s and 81 tok/s for AR; later turns are unaffected.
    static let dflash2LoadWarmupTokens = 48

    private static func warmupDFlash2AtLoad(
        modelName: String,
        container: ModelContainer,
        modelDefaults: LocalGenerationDefaults.Defaults,
        draftStrategy: MLXLMCommon.DraftStrategy?,
        runtime: RuntimeConfig,
        maxBatchSize: Int
    ) async {
        guard !UserDefaults.standard.bool(forKey: mtpLoadWarmupDisabledKey) else { return }
        let alreadyPrewarmed = await container.perform { context in
            DFlash2Warmup.isPrewarmed(model: context.model)
        }
        if alreadyPrewarmed {
            batchAdapterLog.info(
                "DFlash 2 load warmup: already prewarmed during model load for \(modelName, privacy: .public); skipping duplicate warmup"
            )
            PrefillDebugLog.shared.log("==DFLASH2 WARMUP-SKIPPED-ALREADY-PREWARMED model=\(modelName)")
            return
        }
        let startedAt = CFAbsoluteTimeGetCurrent()
        do {
            let prepared = try await generate(
                modelName: modelName,
                container: container,
                modelDefaults: modelDefaults,
                buildChat: {
                    [MLXLMCommon.Chat.Message(role: .user, content: nativeMTPLoadWarmupPrompt)]
                },
                buildToolsSpec: { nil },
                generation: GenerationParameters(
                    temperature: 0,
                    maxTokens: dflash2LoadWarmupTokens,
                    auxiliaryCacheIntent: true
                ),
                toolChoice: nil,
                stopSequences: [],
                draftStrategy: draftStrategy,
                runtime: runtime,
                maxBatchSize: maxBatchSize
            )
            for await _ in prepared.stream {}
            let elapsedMs = Int((CFAbsoluteTimeGetCurrent() - startedAt) * 1000)
            batchAdapterLog.info(
                "DFlash 2 load warmup: drafter loaded and verify graphs built for \(modelName, privacy: .public) in \(elapsedMs, privacy: .public)ms"
            )
            PrefillDebugLog.shared.log("==DFLASH2 WARMUP-DONE model=\(modelName) wallMs=\(elapsedMs)")
        } catch {
            batchAdapterLog.notice(
                "DFlash 2 load warmup failed for \(modelName, privacy: .public): \(String(describing: error), privacy: .public) — the first request loads the drafter instead"
            )
        }
    }

    /// Uno (bundled self-speculation adapter): install the adapter and compile the speculative
    /// shapes right after load, so chats never stall on a kernel compile (on K2 Horizon the first
    /// 8+-row forward compiles the lane matmul, ~1.8 s on an M5 Max and longer on older chips; the
    /// first long-context block compiles the multi-row attention's long variant). Runs in small
    /// steps (`UnoWarmup.steps`), each under the same solo lease and exclusive Metal gate as a
    /// generation, released between steps: a message sent during warm-up waits for at most one step
    /// (~1 s), never the whole warm-up (all at once delayed the first message by 4.7 s). Steps not
    /// reached before a request simply compile on use.
    private static func warmupUnoAtLoad(
        modelName: String,
        container: ModelContainer,
        adapterPath: URL,
        maxBatchSize: Int
    ) async {
        guard !UserDefaults.standard.bool(forKey: mtpLoadWarmupDisabledKey) else { return }
        let startedAt = CFAbsoluteTimeGetCurrent()
        PrefillDebugLog.shared.log("==UNO WARMUP-START model=\(modelName) adapter=\(adapterPath.path)")
        var done: [String] = []
        for step in UnoWarmup.steps(adapterDirectory: adapterPath) {
            if Task.isCancelled { break }
            let lease = maxBatchSize == 1
                ? await Registry.shared.acquireSoloLease(for: modelName) : nil
            do {
                try await MetalGate.shared.enterMediaPrep(model: modelName)
            } catch {
                await lease?.release()
                break
            }
            do {
                let ms = try await container.perform { context in
                    try UnoWarmup.prepare(
                        step: step, model: context.model, adapterDirectory: adapterPath)
                }
                done.append("\(step)=\(ms.map(String.init) ?? "skip")")
            } catch {
                batchAdapterLog.notice(
                    "Uno load warmup step \(String(describing: step), privacy: .public) failed for \(modelName, privacy: .public): \(String(describing: error), privacy: .public) — compiles on use"
                )
                await MetalGate.shared.exitMediaPrep(model: modelName)
                await lease?.release()
                break
            }
            await MetalGate.shared.exitMediaPrep(model: modelName)
            await lease?.release()
        }
        let wallMs = Int((CFAbsoluteTimeGetCurrent() - startedAt) * 1000)
        PrefillDebugLog.shared.log(
            "==UNO WARMUP-DONE model=\(modelName) steps=\(done.joined(separator: ",")) wallMs=\(wallMs)")
        batchAdapterLog.info(
            "Uno load warmup for \(modelName, privacy: .public): \(done.joined(separator: ","), privacy: .public) in \(wallMs, privacy: .public) ms"
        )
    }

    // MARK: - Image preprocessing

    private static let maxImageSize = CGSize(width: 1024, height: 1024)

    private static func downscaleIfNeeded(_ image: CIImage) -> CIImage {
        let scale = min(MediaProcessing.bestFitScale(image.extent.size, in: maxImageSize), 1.0)
        guard scale < 1.0 else { return image }
        return image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
    }

    /// Downscale CIImage attachments to a sane upper bound before tokenization.
    /// Pre-existing `URL` / `array` cases pass through untouched.
    ///
    /// Preserves media plus `reasoningContent`, `toolCalls`, `toolCallId`, and
    /// `contentParts` through the rebuild. Dropping any of these fields silently
    /// unwinds the structured handoff set up by `ModelRuntime.makeMLXChatMessages`:
    /// ZAYA, Nemotron-H/Omni, MiniMax, and DSV4 templates read
    /// `message.reasoning_content`; MiniMax and other templates read
    /// `message.tool_calls[i]`; omni/VL processors read media arrays; the
    /// DeepSeek-V4.1 vision prompt and MiMo V2.6 read `contentParts` to keep
    /// text and media in the order the client sent them (without it they put
    /// every image before the text).
    private static func preprocessImages(in chat: [MLXLMCommon.Chat.Message]) -> [MLXLMCommon.Chat.Message] {
        chat.map { message in
            let processedImages = message.images.map { userInputImage -> UserInput.Image in
                switch userInputImage {
                case .ciImage(let ciImage):
                    return .ciImage(downscaleIfNeeded(ciImage))
                default:
                    return userInputImage
                }
            }
            return MLXLMCommon.Chat.Message(
                role: message.role,
                content: message.content,
                images: processedImages,
                videos: message.videos,
                audios: message.audios,
                reasoningContent: message.reasoningContent,
                toolCalls: message.toolCalls,
                toolCallId: message.toolCallId,
                contentParts: message.contentParts
            )
        }
    }

    static func preencodeAudioSources(
        in chat: [MLXLMCommon.Chat.Message],
        encode: (MLXLMCommon.UserInput.Audio) throws -> MLXLMCommon.UserInput.Audio?
    ) rethrows -> AudioPreencodeResult {
        var inputCount = 0
        var convertedCount = 0
        var alreadyPreencodedCount = 0

        let mapped = try chat.map { message in
            guard !message.audios.isEmpty else { return message }
            var updated = message
            updated.audios = try message.audios.map { audio in
                inputCount += 1
                if case .preEncoded = audio {
                    alreadyPreencodedCount += 1
                    return audio
                }
                if let encoded = try encode(audio) {
                    convertedCount += 1
                    return encoded
                }
                return audio
            }
            return updated
        }

        return AudioPreencodeResult(
            chat: mapped,
            inputCount: inputCount,
            convertedCount: convertedCount,
            alreadyPreencodedCount: alreadyPreencodedCount
        )
    }

    private static func preencodeNemotronOmniAudioIfPossible(
        in chat: [MLXLMCommon.Chat.Message],
        modelName: String,
        model: any LanguageModel,
        trace: TTFTTrace?
    ) throws -> [MLXLMCommon.Chat.Message] {
        guard ModelFamilyNames.isNemotronOmniFamily(modelName),
            let omni = model as? NemotronHOmni
        else {
            return chat
        }

        let startedAt = CFAbsoluteTimeGetCurrent()
        let result = try preencodeAudioSources(in: chat) { audio in
            try preencodedAudio(audio, using: omni)
        }
        guard result.inputCount > 0 else { return result.chat }

        let elapsedMs = Int((CFAbsoluteTimeGetCurrent() - startedAt) * 1000)
        trace?.set("omni_audio_preencode_input_count", result.inputCount)
        trace?.set("omni_audio_preencode_converted_count", result.convertedCount)
        trace?.set("omni_audio_preencode_existing_count", result.alreadyPreencodedCount)
        trace?.set("omni_audio_preencode_ms", elapsedMs)
        trace?.mark("omni_audio_preencode_done")
        batchAdapterLog.info(
            "preencodeAudio: model=\(modelName, privacy: .public) input=\(result.inputCount, privacy: .public) converted=\(result.convertedCount, privacy: .public) existing=\(result.alreadyPreencodedCount, privacy: .public) ms=\(elapsedMs, privacy: .public)"
        )
        return result.chat
    }

    static func preencodedAudio(
        _ audio: MLXLMCommon.UserInput.Audio,
        using omni: NemotronHOmni
    ) throws -> MLXLMCommon.UserInput.Audio? {
        let samples16k: [Float]
        switch audio {
        case .url(let url):
            samples16k = try nemotronOmniLoadAudioFile(
                url,
                targetSampleRate: Double(omni.config.soundSampleRate)
            )
        case .samples(let samples, let sampleRate):
            samples16k =
                sampleRate == omni.config.soundSampleRate
                ? samples
                : linearResamplePCM(
                    samples,
                    fromRate: sampleRate,
                    toRate: omni.config.soundSampleRate
                )
        case .array(let array, let sampleRate):
            let samples = array.reshaped([-1]).asType(.float32).asArray(Float.self)
            samples16k =
                sampleRate == omni.config.soundSampleRate
                ? samples
                : linearResamplePCM(
                    samples,
                    fromRate: sampleRate,
                    toRate: omni.config.soundSampleRate
                )
        case .preEncoded:
            return nil
        }

        let embedding = omni.extractAudioEmbeds(waveform: samples16k)
        MLX.eval(embedding)
        return .preEncoded(
            samples: samples16k,
            sampleRate: omni.config.soundSampleRate,
            embedding: embedding
        )
    }

    // MARK: - Thinking template context

    static func thinkingEnabledForSampling(
        generation: GenerationParameters,
        modelName: String,
        modelDefaults: LocalGenerationDefaults.Defaults,
        usesChatTemplate: Bool = true
    ) -> Bool? {
        guard usesChatTemplate else { return nil }
        let context = additionalContext(for: generation, modelName: modelName)
        if context.keys.contains("enable_thinking") {
            return context["enable_thinking"] as? Bool
        }
        if let effort = (context["reasoning_effort"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
            !effort.isEmpty
        {
            return !Self.isDirectRailReasoningEffort(effort)
        }
        return modelDefaults.defaultThinkingEnabled
    }

    static func additionalContext(
        for generation: GenerationParameters,
        modelName: String,
        toolChoice: ToolChoiceOption? = nil,
        toolChoiceName: String? = nil
    ) -> [String: any Sendable] {
        // Start with the complete request dictionary. Explicit typed reasoning
        // and tool controls below win; omission leaves bundle defaults intact.
        var context = generation.templateKwargs?.mapValues(\.templateContextValue) ?? [:]
        if generation.templateKwargs?.isEmpty == false {
            context[ChatTemplateParameters.explicitContextKey] = true
        }
        if toolChoiceRequiresLocalCall(toolChoice) {
            context["tool_choice"] = "required"
        }
        if let toolChoiceName,
            !toolChoiceName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        {
            context["tool_choice_name"] = toolChoiceName
        }
        let normalizedReasoningEffort: String? = {
            guard let effort = generation.modelOptions["reasoningEffort"]?.stringValue else {
                return nil
            }
            let normalized = effort.trimmingCharacters(in: .whitespacesAndNewlines)
            return normalized.isEmpty ? nil : normalized
        }()
        let disableThinking = generation.modelOptions["disableThinking"]?.boolValue
        let directRailReasoningEffort = Self.isDirectRailReasoningEffort(normalizedReasoningEffort)
        let hasPositiveReasoningEffort =
            normalizedReasoningEffort != nil && !directRailReasoningEffort

        // The effort value the template-kwarg branches below are allowed to
        // send. Bundles stamp their accepted set
        // (`jang_config.reasoning.supported_reasoning_efforts`; Qwen3.8 =
        // low/medium/xhigh and its template raise_exceptions on anything
        // else, so forwarding the app ladder verbatim hard-fails the render):
        //   • declared levels → the request snapped onto them (high→xhigh,
        //     max→xhigh, minimal→low; ties round up)
        //   • declared block without a level set → nil, the kwarg is omitted
        //     (the model has no effort control; enable_thinking still applies)
        //   • no declaration → the request unchanged (legacy behavior)
        // Unknown strings pass through un-snapped so the template's own
        // typed raise (which names the valid set) surfaces instead of a
        // silent coerce. DSV4/Hy3 keep their dedicated normalizers above
        // this mechanism and never consult it.
        let dispatchReasoningEffort: String? = {
            guard hasPositiveReasoningEffort, let requested = normalizedReasoningEffort else {
                return nil
            }
            switch DeclaredReasoningEffort.control(forModelId: modelName) {
            case .levels(let levels, let defaultLevel):
                return DeclaredReasoningEffort.snapped(
                    requested,
                    ontoLevels: levels,
                    defaultLevel: defaultLevel
                ) ?? requested
            case .modeKwargs:
                // Mode bundles receive their declared kwargs below, including
                // a native reasoning_effort transport when the bundle uses it.
                return nil
            case .fixedNativeEffort:
                // The bundle exposes no picker, but its engine still owns a
                // strict native effort contract. Preserve explicit input so
                // incompatible requests are rejected there instead of ignored.
                return requested
            case .noEffortControl:
                return nil
            case nil:
                return requested
            }
        }()

        // `preserve_thinking` (Qwen3.8+): whether historical `<think>` blocks
        // stay in the rendered prompt. Sent only on an explicit option AND a
        // bundle that declares the kwarg — the template default (true) stays
        // authoritative otherwise. Note for cache work: flipping this changes
        // every historical assistant message, so it re-keys the entire prefix.
        if let preserveThinking = generation.modelOptions["preserveThinking"]?.boolValue,
            DeclaredReasoningEffort.preserveThinking(forModelId: modelName) != nil
        {
            context["preserve_thinking"] = preserveThinking
        }

        // Omission means the bundle/template default, including on required
        // tool turns. Do not close reasoning to compensate for a failed run.
        guard normalizedReasoningEffort != nil || disableThinking != nil else {
            return context
        }

        // Declared reasoning modes (Nemotron 3.5): send exactly the kwargs the
        // bundle declares for the selected mode. Off = the declared `off` mode
        // (else `enable_thinking: false`); an effort snaps onto the declared
        // levels (high = on, medium = medium); the plain toggle selects the
        // declared default when thinking is on.
        if case .modeKwargs(let levels, let defaultLevel, let kwargs)? =
            DeclaredReasoningEffort.control(forModelId: modelName)
        {
            let level: String?
            if disableThinking == true || directRailReasoningEffort {
                level = "none"
            } else if let requested = normalizedReasoningEffort, hasPositiveReasoningEffort {
                level = DeclaredReasoningEffort.mode(
                    forNativeEffort: requested,
                    control: .modeKwargs(levels, defaultLevel: defaultLevel, kwargs: kwargs))
                    ?? DeclaredReasoningEffort.snapped(
                        requested, ontoLevels: levels, defaultLevel: defaultLevel)
            } else {
                level = defaultLevel ?? levels.last
            }
            if let level, let declared = kwargs[level] {
                for (key, value) in declared { context[key] = value.sendable }
                // Strip opposing keys seeded from stale `templateKwargs` so templates with strict
                // mutual-exclusion checks (e.g. Qwen4's `enable_thinking` vs `reasoning_effort`)
                // receive only the declared mode's contract.
                if declared["enable_thinking"] == nil, declared["reasoning_effort"] != nil {
                    context.removeValue(forKey: "enable_thinking")
                } else if declared["reasoning_effort"] == nil,
                    case .bool(false) = declared["enable_thinking"]
                {
                    context.removeValue(forKey: "reasoning_effort")
                }
            } else if level == "none" {
                if let floorLevel = kwargs["low"] ?? levels.first.flatMap({ kwargs[$0] }),
                    kwargs["none"] == nil
                {
                    // Non-disabling effort ladder (e.g. Muse Glimmer 1.5): map off/disable to the
                    // lowest declared level instead of injecting `enable_thinking: false`.
                    for (key, value) in floorLevel { context[key] = value.sendable }
                    context.removeValue(forKey: "enable_thinking")
                } else {
                    context["enable_thinking"] = false
                    context.removeValue(forKey: "reasoning_effort")
                }
            }
            return context
        }

        // V4.1 from the bundle's `model_type` (as prompt rendering decides), so a
        // renamed V4.1 bundle still gets V4.1 controls; the name is the fallback.
        let isDSV41 = DSV41ModelDetection.isDSV41(modelId: modelName)
        if DSV4ReasoningProfile.matches(modelId: modelName) || isDSV41 {
            guard normalizedReasoningEffort != nil || disableThinking != nil else {
                return context
            }
            // DeepSeek-V4.1: an explicit thinking-off request selects the chat rail
            // even when an effort is also present (a profile default or a stale
            // option must not reopen thinking). DSV4-0731 keeps effort precedence.
            if disableThinking == true, isDSV41 {
                context["enable_thinking"] = false
                return context
            }
            if let normalizedReasoningEffort {
                // V4.1 accepts the full low/medium/high/xhigh/max ladder; 0731 only low/high/max.
                let effort =
                    isDSV41
                    ? DSV41ReasoningProfile.normalizedEffort(normalizedReasoningEffort)
                    : DSV4ReasoningProfile.normalizedEffort(normalizedReasoningEffort)
                if let effort {
                    switch effort {
                    case "instruct":
                        context["enable_thinking"] = false
                    default:
                        context["enable_thinking"] = true
                        context["reasoning_effort"] = effort
                    }
                } else {
                    // Preserve invalid explicit values so vmlx's DSV4 policy
                    // rejects them with its typed error. Never downgrade an
                    // unknown effort to Off or silently coerce it to High.
                    context["enable_thinking"] = true
                    context["reasoning_effort"] = normalizedReasoningEffort.lowercased()
                }
            } else if let disableThinking {
                // The legacy on/off toggle selects the mode only. When it is
                // on, omit an effort so the bundle's declared default (low for
                // DSV4-0731) remains authoritative.
                context["enable_thinking"] = !disableThinking
            }
            return context
        }

        if Hy4ReasoningProfile.matches(modelId: modelName) {
            if disableThinking == true {
                context["reasoning_effort"] = "no_think"
            } else if let normalizedReasoningEffort {
                context["reasoning_effort"] = Hy4ReasoningProfile.normalizedEffort(
                    normalizedReasoningEffort
                )
            } else if let disableThinking {
                context["reasoning_effort"] = disableThinking ? "no_think" : "high"
            }
            context.removeValue(forKey: "enable_thinking")
            return context
        }

        if Hy3ReasoningProfile.matches(modelId: modelName) {
            if let normalizedReasoningEffort {
                context["reasoning_effort"] = Hy3ReasoningProfile.normalizedEffort(
                    normalizedReasoningEffort
                )
            } else if let disableThinking {
                context["reasoning_effort"] = disableThinking ? "no_think" : "high"
            }
            return context
        }

        if ModelFamilyNames.isLingFamily(modelName) {
            if let disableThinking {
                context["enable_thinking"] = !disableThinking
            } else if normalizedReasoningEffort != nil {
                context["enable_thinking"] = hasPositiveReasoningEffort
            }
            return context
        }

        if ModelFamilyNames.isZayaVLFamily(modelName) {
            return context
        }

        // Muse Glimmer reads `reasoning_strength`, not `reasoning_effort`, and
        // has no thinking tags at all — so `enable_thinking` has nothing to
        // switch and `reasoning_effort` is never looked at. Sending either one
        // leaves the template on its own `high` default, which is why the
        // reasoning card appeared to do nothing: every turn reasoned at high
        // regardless of the setting.
        //
        // The model's level set is low / medium / high / **xhigh** — four, not
        // three — and `xhigh` is the one intended for coding and agentic work.
        // "Off" maps to `low` rather than dropping the line, because there is
        // no way to disable reasoning on this family; omitting it would silently
        // restore `high`, i.e. the opposite of what the user asked for.
        if ModelFamilyNames.isMuseGlimmerFamily(modelName) {
            guard disableThinking != nil || normalizedReasoningEffort != nil else {
                // Leave unset so Muse Glimmer 1.0 uses its native `high` default and
                // Muse Glimmer 1.5 uses its native `xhigh` default from the bundle template.
                return context
            }
            let level: String
            if disableThinking == true {
                level = "low"
            } else {
                switch normalizedReasoningEffort?.lowercased() {
                case "none", "off", "minimal", "no_think", "low": level = "low"
                case "medium": level = "medium"
                case "xhigh", "max", "highest": level = "xhigh"
                case "high": level = "high"
                case .some(let other) where !other.isEmpty: level = other
                default: level = "high"
                }
            }
            context["reasoning_strength"] = level
            context["reasoning_effort"] = level
            context.removeValue(forKey: "enable_thinking")
            return context
        }

        if let disableThinking {
            if disableThinking || directRailReasoningEffort {
                context["enable_thinking"] = false
                context.removeValue(forKey: "reasoning_effort")
            } else {
                context["enable_thinking"] = true
                if let dispatchReasoningEffort {
                    context["reasoning_effort"] = dispatchReasoningEffort
                } else if let seededEffort = context["reasoning_effort"] as? String,
                    Self.isDirectRailReasoningEffort(seededEffort)
                {
                    context.removeValue(forKey: "reasoning_effort")
                }
            }
            return context
        }
        if hasPositiveReasoningEffort {
            if let dispatchReasoningEffort {
                context["reasoning_effort"] = dispatchReasoningEffort
            }
            context["enable_thinking"] = true
        }
        if directRailReasoningEffort {
            context["enable_thinking"] = false
            context.removeValue(forKey: "reasoning_effort")
            return context
        }
        return context
    }

    /// Build the request-local decoding-time tool-choice constraint for vmlx-swift.
    /// Returns `nil` for `auto`, `none`, omitted `tool_choice`, or when `jsonSchema`
    /// is active so ordinary generation remains untouched.
    static func makeToolChoiceConstraint(
        toolChoice: ToolChoiceOption?,
        jsonSchema: String?
    ) -> MLXLMCommon.ToolChoiceConstraint? {
        guard jsonSchema == nil, let toolChoice else { return nil }
        switch toolChoice {
        case .required:
            return .required
        case .function(let target):
            let name = target.function.name.trimmingCharacters(in: .whitespacesAndNewlines)
            return name.isEmpty ? nil : .function(name)
        case .auto, .none:
            return nil
        }
    }

    private static func toolChoiceRequiresLocalCall(_ toolChoice: ToolChoiceOption?) -> Bool {
        guard let toolChoice else { return false }
        switch toolChoice {
        case .required, .function(_):
            return true
        case .auto, .none:
            return false
        }
    }

    private static func requiredToolChoiceName(
        toolChoice: ToolChoiceOption?,
        toolsSpec: [[String: any Sendable]]?
    ) -> String? {
        guard let toolChoice else { return nil }
        switch toolChoice {
        case .function(let target):
            return target.function.name
        case .required:
            guard let toolsSpec, toolsSpec.count == 1 else { return nil }
            let tool = toolsSpec[0]
            let function = (tool["function"] as? [String: any Sendable]) ?? tool
            return function["name"] as? String
        case .auto, .none:
            return nil
        }
    }

    private static func isDirectRailReasoningEffort(_ value: String?) -> Bool {
        DeclaredReasoningEffort.isOffEffort(value)
    }

    /// Compiled B=1 decode eligibility. Architecture-driven when the REAL
    /// cache topology is known (the loaded container's per-layer cache list):
    /// any SSM/Arrays/ZayaCCA companion, DSV4 hybrid-pool layer, or composite
    /// `CacheList` layer means vmlx's generic compile stages can't trace the
    /// slot (`CacheFamily` `.mamba` / `.zayaCCA` / `.heterogeneous` are not
    /// compile-eligible), so requesting it only buys a per-iterator
    /// `eval(cache)` + failed promotion. DSV4's model-native compiled gate and
    /// SwiGLU micrographs remain automatic; this policy only rejects the
    /// incompatible whole-forward cache trace. The
    /// name matcher remains the fallback for call sites that run before the
    /// container is loaded (`pending_preload` stage) and as a belt for
    /// families with known non-topology denials.
    static func shouldEnableCompiledBatchDecode(
        modelName: String,
        maxBatchSize: Int,
        cacheTopology: ModelCacheTopologySnapshot? = nil
    ) -> Bool {
        if let cacheTopology,
            cacheTopology.requiresSSMCompanionState
                || cacheTopology.hybridPoolLayerCount > 0
                || cacheTopology.cacheListLayerCount > 0
        {
            return false
        }
        return maxBatchSize == 1
            && !ModelFamilyNames.isDSV4Family(modelName)
            && !Hy4ReasoningProfile.matches(modelId: modelName)
            && !Hy3ReasoningProfile.matches(modelId: modelName)
            && !ModelFamilyNames.isMiniMaxFamily(modelName)
            && !ModelFamilyNames.isStepFamily(modelName)
            && !ModelRuntime.isKnownHybridModel(name: modelName)
    }

    // MARK: - Submission

    /// Sendable box for a chat snapshot built once before the prep gate.
    ///
    /// `MLXLMCommon.Chat.Message` is not `Sendable`, but the snapshot is
    /// immutable and only read from the downstream `buildChat` closure —
    /// same rationale as `ModelRuntime.ChatMessageBox`.
    private final class PrepChatBox: @unchecked Sendable {
        let messages: [MLXLMCommon.Chat.Message]
        init(_ messages: [MLXLMCommon.Chat.Message]) { self.messages = messages }

        /// Media attachments mean `prepareInput` will run GPU evals (audio
        /// pre-encode, VLM media encode) on the submitting thread.
        var hasMedia: Bool {
            messages.contains {
                !($0.images.isEmpty && $0.videos.isEmpty && $0.audios.isEmpty)
            }
        }
    }

    /// Tokenize the chat + tools, fetch (or create) the per-model
    /// `BatchEngine`, and submit one request via `engine.generate`. Returns
    /// the resulting `Generation` stream wrapped with cancellation plumbing.
    static func generate(
        modelName: String,
        modelId: String? = nil,
        container: ModelContainer,
        modelDefaults: LocalGenerationDefaults.Defaults,
        buildChat: @Sendable () -> [MLXLMCommon.Chat.Message],
        buildToolsSpec: @Sendable () -> [[String: any Sendable]]?,
        buildRawPrompt: (@Sendable () -> String)? = nil,
        generation: GenerationParameters,
        toolChoice: ToolChoiceOption?,
        stopSequences: [String],
        draftStrategy: MLXLMCommon.DraftStrategy?,
        nativeMTPRequested: Bool = false,
        nativeMTPLoadResolutionReason: String? = nil,
        runtime: RuntimeConfig,
        maxBatchSize: Int,
        onEngineDrained: @Sendable @escaping () async -> Void = {}
    ) async throws -> PreparedStream {
        let trace = generation.ttftTrace
        trace?.mark("batch_prepare_start")
        // Prefill diagnostics: a generation step's clock starts HERE. The
        // solo-lease acquire below blocks until the PREVIOUS step's producer
        // task has released — and that release happens only after vmlx's
        // post-generation disk-cache store. So `LEASE-ACQUIRED waitMs` measures
        // exactly how long this step waited on the prior step's KV store.
        let genEnterAt = CFAbsoluteTimeGetCurrent()
        PrefillDebugLog.shared.log(
            "==GEN GENERATE-ENTER model=\(modelName) maxBatch=\(maxBatchSize)"
        )
        let soloLease: SoloGenerationGate.Lease?
        if Self.requiresSoloLease(maxBatchSize: maxBatchSize, draftStrategy: draftStrategy) {
            soloLease = await Registry.shared.acquireSoloLease(for: modelName)
        } else {
            soloLease = nil
        }
        if Task.isCancelled {
            if let soloLease { await soloLease.release() }
            throw CancellationError()
        }
        PrefillDebugLog.shared.log(
            "==GEN LEASE-ACQUIRED model=\(modelName) "
                + "waitMs=\(Int((CFAbsoluteTimeGetCurrent() - genEnterAt) * 1000)) "
                + "solo=\(soloLease != nil)"
        )

        // `prepareInput` can run a GPU eval on THIS submit thread before the
        // generation gate is taken below — notably the Nemotron-Omni audio
        // pre-encode (`MLX.eval` in `preencodedAudio`) and any media encoder
        // that materializes during `UserInputProcessor.prepare`. Those evals
        // happen OUTSIDE the `BatchEngine` actor loop, so under the shared
        // `gen:` owner they could encode concurrently with an in-flight
        // decode or another request's prep on the shared Metal command queue
        // (the driver-assert crash class the gate exists to prevent). So:
        // media-bearing prep takes the gate EXCLUSIVELY; text-only prep does
        // no GPU encode (CPU tokenization + data-backed arrays) and keeps the
        // shared generation owner, preserving same-model batching. Either
        // acquire is fully balanced before the generation gate below; the
        // brief window between them is eval-free.
        // Snapshot the chat once up front (empty on the raw-prompt path,
        // where `prepareInput` never invokes its chat builder). The box keeps
        // the snapshot Sendable, and passing a box-backed closure below —
        // rather than rebinding the non-escaping `buildChat` parameter —
        // avoids both a second `buildChat()` call and an escaping-parameter
        // diagnostic.
        let prepChat = PrepChatBox(buildRawPrompt == nil ? buildChat() : [])
        let prepIsExclusive = prepChat.hasMedia
        let prepared: PreparedInput
        do {
            // Cancellation-aware: a Stop while another producer holds the GPU
            // throws here instead of parking this request behind the gate. No
            // gate is held on the throw path, so only the solo lease unwinds.
            if prepIsExclusive {
                try await MetalGate.shared.enterMediaPrep(model: modelName)
            } else {
                try await MetalGate.shared.enterGeneration(model: modelName)
            }
        } catch {
            if let soloLease { await soloLease.release() }
            throw error
        }
        func exitPrepGate() async {
            if prepIsExclusive {
                await MetalGate.shared.exitMediaPrep(model: modelName)
            } else {
                await MetalGate.shared.exitGeneration(model: modelName)
            }
        }
        let canonicalModelId = modelId ?? modelName
        do {
            prepared = try await prepareInput(
                modelName: modelName,
                modelId: canonicalModelId,
                container: container,
                buildChat: { prepChat.messages },
                buildToolsSpec: buildToolsSpec,
                buildRawPrompt: buildRawPrompt,
                generation: generation,
                toolChoice: toolChoice,
                cacheStableSystemPrefix: buildRawPrompt == nil
                    ? generation.cacheStableSystemPrefix : nil,
                trace: trace
            )
            await exitPrepGate()
        } catch {
            await exitPrepGate()
            if let soloLease { await soloLease.release() }
            throw error
        }

        // Timeline breadcrumb for diagnosing main-thread hangs that surface with an
        // unsymbolicated native (MLX/Metal) stack: records what inference was in flight.
        // Identifiers and counts only, never prompt content.
        CrashReportingService.recordBreadcrumb(
            category: "inference.generate",
            message: "begin model=\(modelName) input_tokens=\(prepared.promptTokens.count) batch=\(maxBatchSize)"
        )

        let engine = await Registry.shared.engine(
            for: modelName,
            container: container,
            maxBatchSize: maxBatchSize
        )

        // Honor the model's shipped generation defaults when the OpenAI-wire
        // request omits a field. This mirrors vmlx's direct-engine
        // `GenerateParameters(generationConfig:fallback:)` behavior for the
        // local app path instead of inventing osaurus-specific defaults.
        // This snapshot was read from the exact directory used to load the
        // container. A short-name lookup here loses defaults when two orgs
        // install the same repo name, despite full-ID loading being valid.
        let nativeMTPColdWarmup = await Registry.shared.consumeNativeMTPColdWarmup(
            modelName: modelName,
            requested: draftStrategy?.usesNativeMTP == true
        )
        // vmlx decodes an armed thinking budget autoregressively: a drafted
        // token would bypass the per-token ceiling.
        let reasoningBudgetArmed = prepared.reasoningBudgetArmed == true
        let effectiveDraftStrategy = Self.effectiveDraftStrategy(
            generation: generation,
            draftStrategy: draftStrategy,
            promptTokenCount: prepared.promptTokens.count,
            disableNativeMTP: nativeMTPColdWarmup || reasoningBudgetArmed
        )
        let nativeMTPFallbackReason = Self.nativeMTPFallbackReason(
            requestedNativeMTP: nativeMTPRequested,
            requestedDraftStrategy: draftStrategy,
            effectiveDraftStrategy: effectiveDraftStrategy,
            promptTokenCount: prepared.promptTokens.count,
            coldWarmup: nativeMTPColdWarmup,
            reasoningBudgetArmed: reasoningBudgetArmed,
            loadResolutionReason: nativeMTPLoadResolutionReason
        )
        let nativeMTPRequestFallback =
            draftStrategy?.usesNativeMTP == true && effectiveDraftStrategy == nil
        // Fetched BEFORE the effective settings so compiled-decode
        // eligibility can key off the container's REAL per-layer cache
        // shape (hybrid companion slots deny compile) rather than only the
        // name matcher; also reused for the KV-mode resolution below.
        let cacheTopology = await container.cacheTopologySnapshot()
        var effective = Self.effectiveGenerationSettings(
            modelName: modelName,
            generation: generation,
            runtimeDefaults: runtime.generation,
            maxBatchSize: maxBatchSize,
            modelDefaults: modelDefaults,
            draftStrategy: effectiveDraftStrategy,
            nativeMTPFallbackReason: nativeMTPFallbackReason,
            nativeMTPRequestFallback: nativeMTPRequestFallback,
            cacheTopology: cacheTopology,
            thinkingEnabled: Self.thinkingEnabledForSampling(
                generation: generation,
                modelName: canonicalModelId,
                modelDefaults: modelDefaults,
                usesChatTemplate: buildRawPrompt == nil
            ),
            stage: "submitted_to_batch_engine"
        )
        if generation.implicitOutputFillsContext {
            let currentAgentId = ChatExecutionContext.currentAgentId
            let agentCap = await MainActor.run {
                AgentLoopBudget.storedAgentContextLengthCap(for: currentAgentId)
            }
            let window = await AgentLoopBudget.resolveContextWindowResolution(
                modelId: canonicalModelId,
                agentContextLengthCap: agentCap
            )
            if let derived = Self.contextDerivedOutputTokens(
                generation: generation,
                runtimeMaxTokens: runtime.generation.maxTokens,
                bundleMaxTokens: effective.modelDefaults.maxTokens,
                promptTokens: prepared.promptTokens.count,
                chatContextWindow: window.source == .metadataFallback ? nil : window.tokens,
                kvRetentionCap: container.cacheCoordinator?.config.defaultMaxKVSize
            ) {
                effective.maxTokens = derived
            }
        }
        do {
            effective.maxTokens = try AdmissionPositionLimit.resolveOutputTokens(
                promptTokens: prepared.promptTokens.count,
                outputTokens: effective.maxTokens,
                limit: generation.admissionPositionLimit,
                isExplicit: (generation.maxTokensExplicit && !generation.admissionOutputTokensAreImplicit)
                    || runtime.generation.maxTokens != nil
            )
        } catch {
            if let soloLease { await soloLease.release() }
            throw error
        }
        if Self.shouldRecordAsLastEffectiveGeneration(generation) {
            await Registry.shared.recordEffectiveGenerationSettings(
                modelName: modelName,
                settings: effective
            )
        }
        var mlxParams = ModelRuntime.makeGenerateParameters(
            temperature: effective.temperature,
            maxTokens: effective.maxTokens,
            topP: effective.topP,
            topK: effective.topK,
            minP: effective.minP,
            suppressTokens: effective.modelDefaults.suppressTokens ?? [],
            repetitionPenalty: effective.repetitionPenalty,
            // Use the same resolved mode and request precedence as the other
            // sampler fields; never re-read the unselected bundle snapshot.
            presencePenalty: effective.presencePenalty,
            frequencyPenalty: effective.frequencyPenalty,
            randomSeed: generation.seed,
            stopSequences: stopSequences,
            draftStrategy: effectiveDraftStrategy,
            enableCompiledBatchDecode: effective.compiledBatchDecode,
            // Optimal prefill chunking is model-architecture-dependent (a
            // 4× spread was measured between a small dense model and a 35B
            // MoE on the same machine), so a per-model measured value from
            // `osaurus bench --tune-prefill` beats the server-wide setting;
            // the setting remains the fallback, then the architecture's own
            // measured recommendation, then vmlx's default.
            prefillStepSize: ModelPrefillTuningStore.tunedStepSize(for: modelName)
                ?? runtime.concurrency.prefillStepSize
                ?? container.recommendedPrefillStepSize,
            modelName: modelName
        )
        mlxParams.nativeMTPDepthPolicy = Self.nativeMTPDepthPolicy(runtime.mtp)
        // The chat this request belongs to. The engine tags every disk-cache
        // row it stores with it, so the quota pass evicts OTHER chats' rows
        // first and reports when it had to take this chat's. Subagent runs
        // carry their own session id and so count as their own chats.
        // For stateless OpenAI/Anthropic API callers that omit `session_id`,
        // derive a stable chain id from `(model, first system, first user)` so
        // multi-turn chats share one protected chain instead of colliding with
        // unrelated conversations or treating each turn as a brand-new chat.
        mlxParams.cacheChainId =
            generation.sessionId
            ?? Self.derivedConversationChainId(modelName: modelName, messages: prepChat.messages)

        // The engine chooses greedy or exact-p/q speculation from the resolved
        // sampler. MTP eligibility may fall back to AR, never alter sampling.

        // Do not invent a reasoning budget from `max_tokens`. A wire client
        // choosing a finite output cap did not ask Osaurus to mask the model's
        // reasoning tokens or force a close token. Besides changing model
        // output, that hidden processor makes native MTP ineligible because a
        // drafted token could bypass the per-token budget. Explicit reasoning
        // controls belong on an explicit API field; absent one, the bundle
        // template and generation config remain authoritative.
        // The explicit field is the caller's thinking budget. It is set only
        // when it can arm, so a model with no reasoning close token keeps its
        // normal decode path (including native MTP) untouched.
        if reasoningBudgetArmed {
            mlxParams.requestedReasoningBudgetTokens = generation.reasoningBudgetTokens
        }
        // Block-diffusion speed/quality budget (DiffusionGemma): server
        // setting, default 16 (seeded by ServerRuntimeSettingsStore).
        // nil = bundle's generation_config.json value. Ignored by
        // autoregressive models.
        mlxParams.diffusionMaxDenoisingSteps =
            runtime.generation.diffusionMaxDenoisingSteps
        let effectiveCache = ModelRuntime.effectiveCacheSettings(
            inheriting: ServerRuntimeSettingsStore.snapshot(),
            keepCacheInRAM: generation.keepCacheInRAM
        ).cache
        let effectiveKVMode = container.cacheCoordinator?.config.defaultKVMode
            ?? ModelRuntime.defaultKVMode(
                for: effectiveCache,
                modelName: modelName,
                cacheTopology: cacheTopology
            )
        if case .none = mlxParams.kvMode {
            mlxParams.kvMode = effectiveKVMode
        }

        // Per-request determinism now rides `GenerateParameters.randomSeed`
        // (set above): vmlx builds each request's sampler around its own
        // seeded `RandomState`, which is the only state sampling consults.
        // The previous global `MLXRandom.seed()` call was a sampling no-op
        // AND leaked deterministic state into unrelated global-RNG
        // consumers (diffusion decode, image latents), so it is gone.

        let isInteractiveMainChat =
            generation.requestSource == .chatUI
            && !generation.auxiliaryCacheIntent
            && ChatExecutionContext.currentSessionSource != .delegation

        await MainActor.run {
            ChatWindowManager.shared.syncProtectedDiskCacheChains(
                including: isInteractiveMainChat ? generation.sessionId : nil
            )
            if !generation.suppressProgressUI {
                InferenceProgressManager.shared.prefillWillStart(
                    tokenCount: prepared.promptTokens.count
                )
            } else {
                WarmupProgressHub.shared.prefillWillStart(
                    model: modelName,
                    tokenCount: prepared.promptTokens.count
                )
            }
        }

        // Prefill diagnostics: snapshot the cumulative cache counters BEFORE the
        // step alongside the fully-tokenized prompt size. The matching STEP-STATS
        // line (from GenerationEventMapper) reports vmlx's actual promptTokenCount;
        // if it is smaller than tokenizedPrompt here, the KV prefix was reused.
        if PrefillDebugLog.shared.isEnabled {
            let before = await MLXBatchAdapter.snapshotDiagnostics()
            let cacheStr =
                before.map {
                    "cacheBefore{prefixHits=\($0.prefixHits) prefixMisses=\($0.prefixMisses) "
                        + "diskL2Hits=\($0.diskL2Hits) diskL2Misses=\($0.diskL2Misses) "
                        + "diskL2Stores=\($0.diskL2Stores)}"
                } ?? "cacheBefore{unavailable}"
            // Prefix-divergence: how many leading tokens match the previous
            // step. lcp≈min means this step prefix-extends (reuse possible); a
            // small lcp means early divergence → cold re-prefill. The tool/role
            // fields explain WHY a step diverged (e.g. the <tools> block
            // appearing/disappearing, or the last message flipping role).
            let (lcp, prevCount) = PrefillDebugLog.shared.recordPromptTokens(
                prepared.promptTokens,
                model: modelName
            )
            let toolsCount = buildToolsSpec()?.count ?? 0
            let lastRole = buildChat().last.map { "\($0.role)" } ?? "none"
            PrefillDebugLog.shared.log(
                "---- STEP-BEGIN model=\(modelName) "
                    + "tokenizedPrompt=\(prepared.promptTokens.count) "
                    + "lcpVsPrev=\(lcp)/\(prevCount) "
                    + "toolsInSpec=\(toolsCount) toolChoice=\(String(describing: toolChoice)) "
                    + "lastMsgRole=\(lastRole) prefillStep=\(mlxParams.prefillStepSize) \(cacheStr)"
            )
        }

        // `engine.generate` returns `AsyncStream<Generation>` directly with
        // reasoning + tool-call extraction handled inside vmlx. We re-wrap
        // it so we can attach a producer `Task` for cancellation.
        //
        // Important: the solo lease is held until the upstream stream is
        // actually done. Current vmlx emits terminal `.info` after its
        // post-generation disk-cache store, but stream completion remains the
        // ownership boundary; relying on an event's relative order would let
        // future producer cleanup overlap the next request's `prepareInput`.
        trace?.mark("batch_submit")
        CrashReportingService.recordBreadcrumb(
            category: "inference.generate",
            message: "submit model=\(modelName) batch=\(maxBatchSize)"
        )
        // Take the Metal gate's SHARED (generation) lock BEFORE submitting the
        // slot, so an external MLX user — the Model2Vec embedder behind
        // capability/memory search — cannot start a GPU eval while this
        // generation is in flight. Concurrent generations share the lock and
        // keep batching; only embedding is exclusive. Released by the producer
        // task once the upstream stream has fully drained, which (per the note
        // above) is AFTER vmlx's post-`.info` cache-store eval.
        //
        // Cancellation-aware: a Stop while a foreign producer holds the GPU
        // throws instead of parking this request. No gate is held on the
        // throw path — only the solo lease needs unwinding.
        do {
            try await MetalGate.shared.enterGeneration(model: modelName)
        } catch {
            if let soloLease { await soloLease.release() }
            throw error
        }
        mlxParams.jsonSchema = generation.jsonSchema
        mlxParams.toolChoiceConstraint = Self.makeToolChoiceConstraint(
            toolChoice: toolChoice, jsonSchema: generation.jsonSchema)
        let upstream = await engine.generate(
            input: prepared.input,
            parameters: mlxParams
        )

        let (outStream, continuation) = AsyncStream<Generation>.makeStream()
        // Prefill diagnostics: clock the producer from submit. The upstream
        // loop drains only AFTER vmlx's post-`.info` disk-cache store, so
        // `STREAM-DRAINED postSubmitMs` = this step's decode + KV store, and the
        // lease (which the next step waits on) releases right after.
        let producerSubmitAt = CFAbsoluteTimeGetCurrent()
        // Relay attribution, captured as plain values so the producer task
        // does not hold the whole parameter struct.
        let relaySessionId = generation.sessionId
        let relayActivitySource = generation.activitySource
        let relayAuxiliary = generation.auxiliaryCacheIntent
        let producerTask = Task<Void, Never> {
            var terminalInfo: Generation?
            await withTaskCancellationHandler {
                for await event in upstream {
                    if case .info(let info) = event {
                        // `.info` is terminal to every public consumer. Hold
                        // it until the upstream producer, disk/cache commit,
                        // and allocator teardown have all completed; yielding
                        // it here lets an immediate follow-up request enter
                        // ModelRuntime before this request closes its allocator
                        // window, suppressing the required inter-request clear.
                        //
                        // The OUTPUT is complete right now, though — and the
                        // post-`.info` cache store behind this hold measured
                        // 9.5–15 s on a 96 GB bundle. Announce output
                        // completion on the relay so the chat can stop its
                        // cursor at the last letter; the run's ordering
                        // (lease, allocator window, send gate) is untouched.
                        // Scoped to the producing request so a chat only
                        // accepts completions for its own session (see
                        // `Completion.matches`).
                        GenerationOutputRelay.shared.announce(
                            modelName: modelName,
                            generationTokens: info.generationTokenCount,
                            sessionId: relaySessionId,
                            activitySource: relayActivitySource,
                            auxiliary: relayAuxiliary
                        )
                        terminalInfo = event
                        continue
                    }
                    if !Task.isCancelled {
                        continuation.yield(event)
                    }
                    // A closed tool envelope is not a completed response.
                    // Keep decoding: subsequent chunks may contain more calls
                    // in the same batch. Only real consumer cancellation below
                    // may cancel the producer; the engine owns EOS/token limits.
                }
            } onCancel: {
                // Breaking a wrapping AsyncStream's consumer is not itself an
                // awaited drain boundary. Cancel the direct B=1 producer now;
                // the operation body awaits the same idempotent drain below
                // before it releases the process-wide solo/Metal gates.
                guard soloLease != nil else { return }
                Task {
                    await engine.cancelActiveSoloGenerationAndWait()
                }
            }
            if Task.isCancelled, soloLease != nil {
                await engine.cancelActiveSoloGenerationAndWait()
            }
            // The upstream loop has fully drained (success or cancellation).
            // Finish the wrapper and release the solo lease *inline* —
            // `await`ed, not in a detached `Task` — so the lease is provably
            // released before this producer task completes. The old
            // `defer { Task { await soloLease.release() } }` released on an
            // unordered future hop, leaving a window where the next solo
            // request could enter `prepareInput` while this one's Metal
            // cache-store was still materializing.
            PrefillDebugLog.shared.log(
                "==GEN STREAM-DRAINED model=\(modelName) "
                    + "postSubmitMs=\(Int((CFAbsoluteTimeGetCurrent() - producerSubmitAt) * 1000)) "
                    + "(decode + post-gen disk store)"
            )
            // This callback owns request-scoped allocator teardown. It must
            // run before the wrapped stream finishes and before the solo
            // lease is released: otherwise an immediately-following HTTP or
            // chat request can increment the allocator-window refcount while
            // this request is between engine drain and outer-task cleanup.
            // That race suppresses the inter-request cache return and leaves
            // the next D3 verifier competing with the prior working set.
            await onEngineDrained()
            if let terminalInfo {
                continuation.yield(terminalInfo)
            }
            continuation.finish()
            if let soloLease {
                await soloLease.release()
            }
            PrefillDebugLog.shared.log(
                "==GEN LEASE-RELEASED model=\(modelName) "
                    + "postSubmitMs=\(Int((CFAbsoluteTimeGetCurrent() - producerSubmitAt) * 1000))"
            )
            // Release the Metal gate's shared lock now that this generation's
            // GPU work (including the post-`.info` cache store) is fully done,
            // letting any waiting embedder run. Paired with the
            // `enterGeneration(model:)` taken before `engine.generate` above;
            // the producer task always runs to completion, so the pair always
            // balances.
            await MetalGate.shared.exitGeneration(model: modelName)
        }

        continuation.onTermination = { @Sendable _ in
            producerTask.cancel()
        }

        batchAdapterLog.info(
            "submit: model=\(modelName, privacy: .public) promptTokens=\(prepared.promptTokens.count, privacy: .public) temperature=\(effective.temperature, privacy: .public) topP=\(effective.topP, privacy: .public) topK=\(effective.topK, privacy: .public) minP=\(effective.minP, privacy: .public) maxTokens=\(effective.maxTokens, privacy: .public) draftStrategy=\(effectiveDraftStrategy.map(ModelRuntime.describeDraftStrategy) ?? "none", privacy: .public) nativeMTPFallback=\(nativeMTPFallbackReason ?? "none", privacy: .public) compiledBatchDecodeRequested=\(effective.compiledBatchDecode, privacy: .public) reasoningBudget=\(generation.reasoningBudgetTokens.map(String.init) ?? "none", privacy: .public) reasoningBudgetArmed=\(reasoningBudgetArmed, privacy: .public)"
        )

        return PreparedStream(
            stream: outStream,
            promptTokens: prepared.promptTokens,
            genTask: producerTask,
            reasoningBudget: generation.reasoningBudgetTokens.map {
                ReasoningBudgetReport(requestedTokens: $0, applied: reasoningBudgetArmed)
            }
        )
    }

    // MARK: - Tokenization

    struct PreparedInput: @unchecked Sendable {
        let input: LMInput
        let promptTokens: [Int]
        /// Whether vmlx can enforce the request's thinking budget on this
        /// prompt; nil when no budget was requested.
        var reasoningBudgetArmed: Bool? = nil
    }

    /// Mirrors the engine's own submit-time resolution (same 64-token prompt
    /// tail, same `ReasoningBudget.arm`), so the report and the decode-path
    /// telemetry agree with what vmlx actually enforces.
    static func reasoningBudgetArms(
        tokenCount: Int,
        promptTokens: [Int],
        tokenizer: any MLXLMCommon.Tokenizer
    ) -> Bool {
        let tail = promptTokens.isEmpty
            ? nil
            : tokenizer.decode(tokenIds: Array(promptTokens.suffix(64)), skipSpecialTokens: false)
        return MLXLMCommon.ReasoningBudget.arm(
            tokenizer: tokenizer, promptTail: tail, tokenCount: tokenCount) != nil
    }

    /// Prepare a warm-up prompt as the send-invariant prefix of the NEXT
    /// real send's rendering.
    ///
    /// The warm-up payload is history-only (system + completed turns); the
    /// real send appends a user turn whose text is unknown at warm-up time.
    /// Rendering the history alone is not template-safe: some native
    /// templates require a user query (Ornith / qwen3_5 raises
    /// `'No user query found in messages.'`) and the tokenizer bridge then
    /// silently substitutes a built-in fallback template — the warm-up
    /// stores KV for a byte sequence the real send never renders, and the
    /// cache misses in full. Index-sensitive templates (reasoning replay
    /// keyed off the last user index) have the same divergence in milder
    /// form.
    ///
    /// Instead, render the history PLUS a probe user turn twice with two
    /// different probe texts, and keep the longest common token prefix.
    /// Whatever the template renders identically for both probes is by
    /// construction independent of the user text — the exact prefix the
    /// real send extends (system + tools + completed turns + the user-turn
    /// header). No template shape is assumed and nothing user-text-derived
    /// can leak into the stored prefix: any divergent token ends the LCP.
    ///
    /// Returns nil (caller falls back to
    /// ``truncatingToCanonicalCacheBoundary``) when the chat carries media,
    /// already ends in a user turn, a probe render fails, or the two probe
    /// renders share no usable prefix.
    static func prepareWarmupInputAtSendInvariantPrefix(
        chat: [MLXLMCommon.Chat.Message],
        toolsSpec: [[String: any Sendable]]?,
        additionalContext: [String: any Sendable],
        cacheStableSystemPrefix: String?,
        processor: any MLXLMCommon.UserInputProcessor
    ) async -> LMInput? {
        let hasMedia = chat.contains {
            !$0.images.isEmpty || !$0.videos.isEmpty || !$0.audios.isEmpty
        }
        guard !hasMedia else { return nil }

        var probeStableBoundaries: [[Int]] = []
        var probeScopeSalt: String?
        let prefix = await warmupSendInvariantPrefixTokens(chat: chat) { probeText in
            var probeChat = chat
            probeChat.append(.user(probeText))
            let input = MLXLMCommon.UserInput(
                chat: probeChat,
                processing: .init(),
                tools: toolsSpec,
                additionalContext: additionalContext,
                cacheStableSystemPrefix: cacheStableSystemPrefix
            )
            guard let prepared = try? await processor.prepare(input: input),
                !prepared.hasMediaContent
            else { return nil }
            probeStableBoundaries.append(prepared.cacheStablePrefixTokenCounts)
            probeScopeSalt = prepared.cacheScopeSalt
            return prepared.text.tokenIds
                ?? MLXCacheIOLock.withSerializedMLXCacheIO {
                    prepared.text.tokens.asArray(Int.self)
                }
        }

        guard let prefix else {
            batchAdapterLog.info(
                "warmupPrefill: probe renders unavailable or share no prefix; falling back to canonical boundary truncation"
            )
            return nil
        }

        // The scope salt must come from the PREPARED probe render, not from
        // the raw request context: `prepare()` merges the bundle-declared
        // reasoning defaults (generation_config / chat-config, e.g. DSV4-0731's
        // enable_thinking=true + effort=low) into additionalContext BEFORE
        // salting. Recomputing from the raw context here salted the warm-up
        // as scope=nil while every real send salted as its merged scope —
        // a different disk content hash over identical token bytes, so the
        // send could never restore what the warm-up stored and re-prefilled
        // the same prefix again (the "first turn prefills 2-3x" symptom,
        // every model family with a declared reasoning default).
        let scopeSalt = probeScopeSalt ?? MLXLMCommon.cacheScopeSalt(from: additionalContext)
        let stableBoundaries =
            probeStableBoundaries.count == 2
            ? agreedWarmupStableBoundaries(
                probeA: probeStableBoundaries[0],
                probeB: probeStableBoundaries[1],
                invariantPrefixCount: prefix.count
            )
            : []
        let cacheBoundaries = warmupCacheBoundaryLists(
            stableBoundaries: stableBoundaries
        )
        batchAdapterLog.info(
            "warmupPrefill: truncated prompt to send-invariant prefix of \(prefix.count, privacy: .public) tokens; stable boundaries \(stableBoundaries, privacy: .public)"
        )
        // Prompt tokens are batch-shaped [1, N] by processor contract (see
        // `truncatingToCanonicalCacheBoundary`).
        return LMInput(
            tokens: MLXArray(prefix).expandedDimensions(axis: 0),
            tokenIds: prefix,
            cacheScopeSalt: scopeSalt,
            cachePrefixTokenCounts: cacheBoundaries.all,
            cacheStablePrefixTokenCounts: cacheBoundaries.stable,
            cachePromptIntent: .reusablePrefixWarmup,
            toolSchemas: toolsSpec
        )
    }

    /// vMLX stores boundaries by iterating `cachePrefixTokenCounts`; the
    /// stable list is metadata that selects the safe re-derive path. A stable
    /// warm-up boundary must therefore be present in both lists or it can be
    /// preferred for lookup but is never persisted.
    static func warmupCacheBoundaryLists(
        stableBoundaries: [Int]
    ) -> (all: [Int], stable: [Int]) {
        let stable = Array(Set(stableBoundaries.filter { $0 > 0 })).sorted()
        return (all: stable, stable: stable)
    }

    /// Keep only stable cache boundaries independently derived by both probe
    /// renders and contained strictly inside their send-invariant prefix.
    /// A one-probe-only boundary is discarded: warm-up must not persist a
    /// supposedly cross-chat checkpoint unless both template renders agree.
    static func agreedWarmupStableBoundaries(
        probeA: [Int],
        probeB: [Int],
        invariantPrefixCount: Int
    ) -> [Int] {
        guard invariantPrefixCount > 1 else { return [] }
        let agreed = Set(probeA).intersection(probeB)
        return agreed.filter { $0 > 0 && $0 < invariantPrefixCount }.sorted()
    }

    /// Token-level core of ``prepareWarmupInputAtSendInvariantPrefix``:
    /// render the history plus two different probe user turns and return
    /// their longest common token prefix. Returns nil when the history
    /// already ends in a user turn (the next send would not simply append
    /// one), a probe render fails, or the renders share no usable prefix.
    static func warmupSendInvariantPrefixTokens(
        chat: [MLXLMCommon.Chat.Message],
        renderProbe: (String) async -> [Int]?
    ) async -> [Int]? {
        guard chat.last?.role != .user else { return nil }
        // Probe texts start with different characters so their first content
        // tokens differ and the LCP ends exactly at the user-turn header.
        guard let probeA = await renderProbe("0"),
            let probeB = await renderProbe("z"),
            let boundary = warmupSendInvariantBoundary(probeA: probeA, probeB: probeB)
        else { return nil }
        return Array(probeA.prefix(boundary))
    }

    /// Longest common token prefix of the two probe renders, or nil when it
    /// is unusable: empty (renders diverge immediately — nothing stable to
    /// store) or covering an entire probe render (the probes failed to
    /// diverge, so the boundary cannot be proven to exclude probe-derived
    /// tokens or the generation prompt).
    static func warmupSendInvariantBoundary(probeA: [Int], probeB: [Int]) -> Int? {
        let n = min(probeA.count, probeB.count)
        var lcp = 0
        while lcp < n, probeA[lcp] == probeB[lcp] { lcp += 1 }
        guard lcp > 0, lcp < probeA.count, lcp < probeB.count else { return nil }
        return lcp
    }

    /// Truncate a warm-up prompt to the processor's canonical history cache
    /// boundary (the render WITHOUT the generation prompt).
    ///
    /// The engine stores a finished request's KV under its exact prompt token
    /// sequence, and a later request can only restore a stored sequence that
    /// is a true token-prefix of its own prompt. A warm-up rendered with the
    /// generation prompt ends in tokens (e.g. Gemma 4's `<|turn>model\n`)
    /// that the real send does NOT contain at that position, so nothing it
    /// stored could ever be restored. Full-attention models recover via the
    /// engine's trimmed history-boundary entry, but sliding-window models
    /// (RotatingKVCache) are not trimmable once the prompt exceeds the
    /// window and the boundary rederive is skipped for disk-backed cache
    /// topologies — for them the warm-up prompt itself must end at the
    /// boundary.
    ///
    /// The boundary comes from the processor's own `cachePrefixTokenCounts`
    /// when populated (LLM factory prompts). VLM processors (e.g. Gemma 4)
    /// don't compute it, so the fallback derives the generation-prompt token
    /// suffix from the model's own template — a tiny probe render with and
    /// without the generation prompt — and strips it from the prompt tail.
    /// Both paths are verified against the actual tokens; no per-family
    /// template strings are hardcoded. Truncating is always cache-safe: the
    /// engine keys stored KV by the exact token sequence it prefilled, so a
    /// shorter prompt simply stores a shorter (still content-verified)
    /// prefix. Prompts with media content or without a derivable boundary
    /// pass through unchanged.
    static func truncatingToCanonicalCacheBoundary(
        _ input: LMInput,
        tokenizer: (any MLXLMCommon.Tokenizer)? = nil,
        additionalContext: [String: any Sendable]? = nil
    ) -> LMInput {
        guard !input.hasMediaContent else { return input }
        let tokens =
            input.text.tokenIds
            ?? MLXCacheIOLock.withSerializedMLXCacheIO {
                input.text.tokens.asArray(Int.self)
            }
        let boundary = warmupCacheBoundary(
            tokens: tokens,
            cachePrefixTokenCounts: input.cachePrefixTokenCounts,
            tokenizer: tokenizer,
            additionalContext: additionalContext
        )
        guard let boundary else {
            batchAdapterLog.info(
                "warmupPrefill: no cache boundary derivable; prefilling full prompt (\(tokens.count, privacy: .public) tokens)"
            )
            return input
        }
        let prefix = Array(tokens.prefix(boundary))
        batchAdapterLog.info(
            "warmupPrefill: truncated prompt to cache boundary \(boundary, privacy: .public)/\(tokens.count, privacy: .public) tokens"
        )
        // Prompt tokens are batch-shaped [1, N] by processor contract; model
        // prepare paths subscript with a leading batch index and trap on a
        // flat [N] array.
        return LMInput(
            tokens: MLXArray(prefix).expandedDimensions(axis: 0),
            tokenIds: prefix,
            cacheScopeSalt: input.cacheScopeSalt,
            cachePrefixTokenCounts: [],
            cachePromptIntent: .reusablePrefixWarmup,
            toolSchemas: input.toolSchemas
        )
    }

    /// Compute where a warm-up prompt should stop so the stored KV prefix is
    /// extendable by the real send. Prefers the processor's canonical
    /// boundary; falls back to stripping a tokenizer-derived
    /// generation-prompt suffix. Returns nil when no boundary can be proven
    /// against the actual tokens.
    static func warmupCacheBoundary(
        tokens: [Int],
        cachePrefixTokenCounts: [Int],
        tokenizer: (any MLXLMCommon.Tokenizer)?,
        additionalContext: [String: any Sendable]?
    ) -> Int? {
        if let canonical = cachePrefixTokenCounts.max(),
            canonical > 0, canonical < tokens.count
        {
            return canonical
        }
        if let suffix = generationPromptTokenSuffix(
            tokenizer: tokenizer,
            additionalContext: additionalContext
        ),
            tokens.count > suffix.count,
            Array(tokens.suffix(suffix.count)) == suffix
        {
            return tokens.count - suffix.count
        }
        return nil
    }

    /// Derive the template's generation-prompt token suffix (e.g. Gemma 4's
    /// `<|turn>model\n`) by rendering a minimal probe conversation with and
    /// without the generation prompt and diffing the tails. Returns nil when
    /// the tokenizer doesn't support generation-prompt control or the two
    /// renders don't share the expected prefix relationship (in which case
    /// the caller skips truncation — never guesses).
    ///
    /// `additionalContext` is forwarded so flags that alter the generation
    /// prompt itself (e.g. thinking openers appended after the assistant
    /// header) produce the same suffix the real prompt was rendered with.
    private static func generationPromptTokenSuffix(
        tokenizer: (any MLXLMCommon.Tokenizer)?,
        additionalContext: [String: any Sendable]?
    ) -> [Int]? {
        guard
            let controllable = tokenizer as? any MLXLMCommon.GenerationPromptControllableTokenizer
        else { return nil }
        let probe: [[String: any Sendable]] = [["role": "user", "content": "x"]]
        guard
            let with = try? controllable.applyChatTemplate(
                messages: probe,
                tools: nil,
                additionalContext: additionalContext,
                addGenerationPrompt: true
            ),
            let without = try? controllable.applyChatTemplate(
                messages: probe,
                tools: nil,
                additionalContext: additionalContext,
                addGenerationPrompt: false
            ),
            with.count > without.count,
            Array(with.prefix(without.count)) == without
        else { return nil }
        return Array(with.dropFirst(without.count))
    }

    /// A successfully rendered template is not evidence that attached images
    /// survived preprocessing. Some processors return text-only input when a
    /// template omits its image placeholders. Refuse that result before cache
    /// lookup or generation, independently of the model's name or architecture.
    static func validatePreparedImages(requestedImageCount: Int, input: LMInput) throws {
        guard requestedImageCount > 0 else { return }
        guard let image = input.image, image.pixels.size > 0 else {
            throw NSError(
                domain: "MLXBatchAdapter",
                code: 6,
                userInfo: [
                    NSLocalizedDescriptionKey:
                        "Image preprocessing produced no image pixels for \(requestedImageCount) attached image(s). Check the installed model's processor and chat template."
                ]
            )
        }
    }

    /// Preserve typed request refusals for HTTP and streaming error mapping.
    /// Other preparation failures retain their existing diagnostic wrapper.
    static func templatePreparationError(_ error: Error) -> Error {
        if error is K2HorizonTemplateContract.ContractError { return error }
        let detail =
            (error as? LocalizedError)?.errorDescription
            ?? String(describing: error)
        return NSError(
            domain: "MLXBatchAdapter",
            code: 1,
            userInfo: [NSLocalizedDescriptionKey: "Chat template error: \(detail)"]
        )
    }

    /// `prepareInput` for a probe: the generation path's rendering, with no
    /// raw prompt, tool choice, or trace.
    static func prepareProbeInput(
        modelName: String,
        modelId: String?,
        container: ModelContainer,
        buildChat: @Sendable () -> [MLXLMCommon.Chat.Message],
        buildToolsSpec: @Sendable () -> [[String: any Sendable]]?,
        generation: GenerationParameters
    ) async throws -> PreparedInput {
        try await prepareInput(
            modelName: modelName, modelId: modelId, container: container, buildChat: buildChat,
            buildToolsSpec: buildToolsSpec, generation: generation, toolChoice: nil,
            cacheStableSystemPrefix: generation.cacheStableSystemPrefix, trace: nil)
    }

    private static func prepareInput(
        modelName: String,
        modelId: String? = nil,
        container: ModelContainer,
        buildChat: @Sendable () -> [MLXLMCommon.Chat.Message],
        buildToolsSpec: @Sendable () -> [[String: any Sendable]]?,
        buildRawPrompt: (@Sendable () -> String)? = nil,
        generation: GenerationParameters,
        toolChoice: ToolChoiceOption?,
        cacheStableSystemPrefix: String?,
        trace: TTFTTrace?
    ) async throws -> PreparedInput {
        let canonicalModelId = modelId ?? modelName
        try DeclaredReasoningEffort.validateModeRequest(modelId: canonicalModelId, options: generation.modelOptions)
        // Heap-allocated outbox so the throwing closure can hand a value back
        // across the actor boundary.
        final class OutBox: @unchecked Sendable {
            var result: PreparedInput?
            var performEnteredAt: CFAbsoluteTime?
            var chatBuiltAt: CFAbsoluteTime?
            var toolsBuiltAt: CFAbsoluteTime?
            var contextBuiltAt: CFAbsoluteTime?
            var processorDoneAt: CFAbsoluteTime?
            var tokenArrayDoneAt: CFAbsoluteTime?
            var chatCount = 0
            var toolCount = 0
            var imageCount = 0
            var videoCount = 0
            var audioCount = 0
            var contextKeys: [String] = []
            var contextSummary = ""
            var promptTokenCount = 0
        }
        let box = OutBox()
        let prepareStartedAt = CFAbsoluteTimeGetCurrent()

        try await container.perform { (context: MLXLMCommon.ModelContext) in
            box.performEnteredAt = CFAbsoluteTimeGetCurrent()
            trace?.mark("batch_container_perform_entered")
            var lmInput: LMInput
            if let buildRawPrompt {
                // Raw completion path (OpenAI-legacy `/v1/completions`, e.g.
                // FIM autocomplete): tokenize the prompt verbatim and bypass
                // the chat template, so tokens like `<|fim_prefix|>` reach the
                // model exactly as the client sent them. The chat / media /
                // tools building is skipped entirely.
                let raw = buildRawPrompt()
                let now = CFAbsoluteTimeGetCurrent()
                box.chatBuiltAt = now
                box.toolsBuiltAt = now
                box.contextBuiltAt = now
                trace?.mark("batch_tokenization_start")
                let promptTokens = context.tokenizer.encode(text: raw)
                lmInput = LMInput(tokens: MLXArray(promptTokens))
                box.processorDoneAt = CFAbsoluteTimeGetCurrent()
                trace?.mark("batch_tokenization_done")
            } else {
                var chat = preprocessImages(in: buildChat())
                chat = try preencodeNemotronOmniAudioIfPossible(
                    in: chat,
                    modelName: modelName,
                    model: context.model,
                    trace: trace
                )
                box.chatBuiltAt = CFAbsoluteTimeGetCurrent()
                box.chatCount = chat.count
                box.imageCount = chat.reduce(0) { $0 + $1.images.count }
                box.videoCount = chat.reduce(0) { $0 + $1.videos.count }
                box.audioCount = chat.reduce(0) { $0 + $1.audios.count }
                let toolsSpec = buildToolsSpec()
                box.toolsBuiltAt = CFAbsoluteTimeGetCurrent()
                box.toolCount = toolsSpec?.count ?? 0
                let requiredToolName = requiredToolChoiceName(
                    toolChoice: toolChoice,
                    toolsSpec: toolsSpec
                )

                // Reasoning template context. Only explicit request controls are
                // translated into model-specific template kwargs; omitted controls
                // leave the model template/default contract untouched.
                let additionalContext = additionalContext(
                    for: generation,
                    modelName: canonicalModelId,
                    toolChoice: toolChoice,
                    toolChoiceName: requiredToolName
                )
                box.contextBuiltAt = CFAbsoluteTimeGetCurrent()
                box.contextKeys = additionalContext.keys.sorted()
                box.contextSummary = Self.safeContextSummary(additionalContext)
                let userInput = MLXLMCommon.UserInput(
                    chat: chat,
                    processing: .init(),
                    tools: toolsSpec,
                    additionalContext: additionalContext,
                    cacheStableSystemPrefix: cacheStableSystemPrefix
                )

                trace?.mark("batch_tokenization_start")
                do {
                    // Warm-up prompts must be rendered exactly like the next
                    // real send, then cut to the send-invariant prefix. The
                    // probe path appends a synthetic user turn before
                    // rendering, because several native templates (e.g.
                    // Ornith / qwen3_5's `raise_exception('No user query
                    // found in messages.')`) refuse a history-only message
                    // list — the tokenizer bridge then silently renders with
                    // a built-in fallback template whose bytes share nothing
                    // with the real send, so the stored KV can never be
                    // restored. See `prepareWarmupInputAtSendInvariantPrefix`.
                    if generation.warmupPrefill,
                        let probeTruncated = await Self.prepareWarmupInputAtSendInvariantPrefix(
                            chat: chat,
                            toolsSpec: toolsSpec,
                            additionalContext: additionalContext,
                            cacheStableSystemPrefix: cacheStableSystemPrefix,
                            processor: context.processor
                        )
                    {
                        lmInput = probeTruncated
                    } else {
                        let prepared = try await context.processor.prepare(input: userInput)
                        try Self.validatePreparedImages(requestedImageCount: box.imageCount, input: prepared)
                        lmInput = prepared.withToolSchemas(toolsSpec)
                        if generation.warmupPrefill {
                            lmInput = Self.truncatingToCanonicalCacheBoundary(
                                lmInput,
                                tokenizer: context.tokenizer,
                                additionalContext: additionalContext
                            )
                        }
                    }
                } catch {
                    throw Self.templatePreparationError(error)
                }
                box.processorDoneAt = CFAbsoluteTimeGetCurrent()
                trace?.mark("batch_tokenization_done")
            }

            if toolChoiceRequiresLocalCall(toolChoice) {
                lmInput = lmInput.withCacheRestorePolicy(.freshRequiredToolSelection)
            }
            // Internal utility one-shots (title/follow-ups/memory/transcript
            // cleanup) never persist prompt boundaries — their prompts embed
            // per-turn content and are never resumed. Warm-up prefill keeps
            // its own dedicated intent.
            if generation.auxiliaryCacheIntent, !generation.warmupPrefill {
                lmInput = lmInput.withCachePromptIntent(.auxiliary)
            }

            let tokens =
                lmInput.text.tokenIds
                ?? MLXCacheIOLock.withSerializedMLXCacheIO {
                    lmInput.text.tokens.asArray(Int.self)
                }
            box.tokenArrayDoneAt = CFAbsoluteTimeGetCurrent()
            box.promptTokenCount = tokens.count
            guard !tokens.isEmpty else {
                throw NSError(
                    domain: "MLXBatchAdapter",
                    code: 2,
                    userInfo: [NSLocalizedDescriptionKey: "Tokenizer produced no tokens for the given input"]
                )
            }

            if let schema = generation.jsonSchema {
                var schemaParameters = MLXLMCommon.GenerateParameters()
                schemaParameters.jsonSchema = schema
                do {
                    try MLXLMCommon.validateStructuredOutputRequest(
                        input: lmInput, parameters: schemaParameters, context: context)
                } catch {
                    throw ChatEngine.EngineError(
                        kind: .invalidStructuredOutput(
                            Self.structuredOutputRejectionMessage(for: error.localizedDescription)))
                }
            }
            box.result = PreparedInput(
                input: lmInput,
                promptTokens: tokens,
                reasoningBudgetArmed: generation.reasoningBudgetTokens.map {
                    Self.reasoningBudgetArms(tokenCount: $0, promptTokens: tokens, tokenizer: context.tokenizer)
                })
        }

        let doneAt = CFAbsoluteTimeGetCurrent()
        func ms(_ start: CFAbsoluteTime?, _ end: CFAbsoluteTime?) -> Int {
            guard let start, let end else { return -1 }
            return Int((end - start) * 1000)
        }
        let contextKeyString = box.contextKeys.joined(separator: ",")
        let totalPrepareMs = Int((doneAt - prepareStartedAt) * 1000)
        trace?.set("prompt_prepare_ms", totalPrepareMs)
        trace?.set("processor_prepare_ms", ms(box.contextBuiltAt, box.processorDoneAt))
        trace?.set("token_array_ms", ms(box.processorDoneAt, box.tokenArrayDoneAt))
        trace?.set("chat_message_count", box.chatCount)
        trace?.set("chat_image_count", box.imageCount)
        trace?.set("chat_video_count", box.videoCount)
        trace?.set("chat_audio_count", box.audioCount)
        batchAdapterLog.info(
            "prepareInput: model=\(modelName, privacy: .public) totalMs=\(totalPrepareMs, privacy: .public) waitForContainerMs=\(ms(prepareStartedAt, box.performEnteredAt), privacy: .public) chatBuildMs=\(ms(box.performEnteredAt, box.chatBuiltAt), privacy: .public) toolsBuildMs=\(ms(box.chatBuiltAt, box.toolsBuiltAt), privacy: .public) contextMs=\(ms(box.toolsBuiltAt, box.contextBuiltAt), privacy: .public) processorPrepareMs=\(ms(box.contextBuiltAt, box.processorDoneAt), privacy: .public) tokenArrayMs=\(ms(box.processorDoneAt, box.tokenArrayDoneAt), privacy: .public) chat=\(box.chatCount, privacy: .public) tools=\(box.toolCount, privacy: .public) images=\(box.imageCount, privacy: .public) videos=\(box.videoCount, privacy: .public) audios=\(box.audioCount, privacy: .public) promptTokens=\(box.promptTokenCount, privacy: .public) contextKeys=\(contextKeyString, privacy: .public) context=\(box.contextSummary, privacy: .public)"
        )

        guard let prepared = box.result else {
            throw NSError(
                domain: "MLXBatchAdapter",
                code: 3,
                userInfo: [NSLocalizedDescriptionKey: "Prepared input missing after container.perform"]
            )
        }
        return prepared
    }

    static func structuredOutputRejectionMessage(for detail: String) -> String {
        guard !detail.contains("json_object") else { return detail }
        let suffix = #"For JSON with this configuration, use response_format {"type": "json_object"}."#
        if detail.hasSuffix(".") {
            return "\(detail) \(suffix)"
        }
        return "\(detail). \(suffix)"
    }

    private static func safeContextSummary(_ context: [String: any Sendable]) -> String {
        context.keys.sorted().compactMap { key in
            guard
                key == "enable_thinking" || key == "reasoning_effort" || key == "tool_choice"
                    || key == "tool_choice_name" || key == "preserve_thinking"
                    || key == "medium_effort" || key == "tool_call_format"
            else {
                return nil
            }
            let value = context[key]
            if let bool = value as? Bool {
                return "\(key)=\(bool)"
            }
            if let string = value as? String {
                return "\(key)=\(string)"
            }
            return "\(key)=<\(type(of: value))>"
        }.joined(separator: ",")
    }

    /// Derives a deterministic conversation chain identifier for stateless API
    /// requests that did not supply an explicit `session_id`, keyed on the model
    /// plus the conversation's opening system and first user messages.
    static func derivedConversationChainId(
        modelName: String,
        messages: [Chat.Message]
    ) -> String? {
        guard !messages.isEmpty else { return nil }
        let firstSystem = messages.first(where: { $0.role == .system })?.content ?? ""
        guard let firstUser = messages.first(where: { $0.role == .user })?.content,
            !firstUser.isEmpty
        else { return nil }
        var hasher = SHA256()
        hasher.update(data: Data(modelName.utf8))
        hasher.update(data: Data([0x1F]))
        hasher.update(data: Data(firstSystem.utf8))
        hasher.update(data: Data([0x1F]))
        hasher.update(data: Data(firstUser.utf8))
        let digest = hasher.finalize()
        let hex = digest.prefix(8).map { String(format: "%02x", $0) }.joined()
        return "api-conv:\(hex)"
    }

}
