//
//  TrexTextBackend.swift
//  osaurus
//
//  Production `LocalTextBackend` implementation backed by `TrexLM` (API v9).
//  Translates Osaurus runtime settings, chat/multimodal inputs, sampling/grammar/
//  cache/speculation controls, streaming events, probes, standalone tokenization,
//  and memory/cache lifecycle commands cleanly to the TREX native engine while
//  respecting `MetalGate` and `ModelLease`.
//

import CryptoKit
import Foundation
import MLXLMCommon
import os
import os.log

#if canImport(TrexLM)
import TrexLM

private let trexLog = Logger(subsystem: "ai.osaurus", category: "TrexTextBackend")

public actor TrexTextBackend: LocalTextBackend {
    public static let shared = TrexTextBackend()

    public nonisolated var engine: LocalInferenceEngine { .trex }

    // MARK: - Internal State

    private struct LoadedEntry {
        let modelId: String
        let modelName: String
        let directory: URL
        let container: TrexLM.ModelContainer
        let batchEngine: TrexLM.BatchEngine
        let loadSignature: String
        let backendWeightSignature: String
        let hadDraftHeadLoaded: Bool
        let loadedSpecDraftPath: String?
        let loadedSpecDepth: Int?
        let loadConfiguration: TrexLM.LoadConfiguration
        let initialDiskEntries: UInt64
        var info: LocalLoadedModelInfo
        var maxBatchSize: Int
        var speculationEnabled: Bool
        var restoredTokenCount: UInt64 = 0
        var diskStoreCount: UInt64 = 0
        var lastSpeculationSummary: String?
    }

    private struct LoadingTaskRecord {
        let id: UUID
        let signature: String
        let directory: URL
        let wantSpeculation: Bool
        let requestedDraftPath: String?
        let requestedSpecDepth: Int?
        let task: Task<LoadedEntry, Error>
        var waiterCount: Int
    }

    private var loaded: [String: LoadedEntry] = [:]
    private var loadingTasks: [String: LoadingTaskRecord] = [:]
    private var standaloneTokenizers: [String: TrexLM.StandaloneTokenizer] = [:]
    private var activeGenerationTasks: [String: [UUID: Task<Void, Never>]] = [:]
    private var protectedChains: Set<String> = []
    private var currentModelName: String?
    private var retiredCounters = ProcessLifetimeBatchCounters()
    private var hasRetiredCounters = false
    private var lastCacheRestore: CacheRestoreSummary?

    private init() {}

    // MARK: - Settings & Load Configuration Translation

    /// Subdirectory under the configured Osaurus disk-cache root reserved
    /// exclusively for TREX prefix cache files (isolated from vMLX SQLite
    /// `cache_index.db`).
    public nonisolated static let trexPrefixSubdirectoryName = "trex_prefix"

    /// Default automatic SSD quota percentage when neither explicit percent
    /// nor legacy GB cap is configured.
    public nonisolated static let defaultAutoSSDMaxPercent: Float = 30.0

    /// Resolves the TREX prefix-cache directory under `baseDirectory`.
    public nonisolated static func trexPrefixCacheDirectory(baseDirectory: URL) -> URL {
        baseDirectory.standardizedFileURL
            .appendingPathComponent(trexPrefixSubdirectoryName, isDirectory: true)
    }

    /// Resolves the maximum concurrent sequence admission limit for TREX's
    /// `BatchEngine` from Osaurus concurrency & memory-safety settings (`1`
    /// when continuous batching is disabled).
    public nonisolated static func resolvedMaxBatchSize(
        runtimeSettings: VMLXServerRuntimeSettings,
        override: Int? = nil
    ) -> Int {
        guard runtimeSettings.concurrency.continuousBatching else { return 1 }
        if let override, override > 0 { return min(max(1, override), 32) }
        let safetyPlan = ServerRuntimeSettingsStore.resolvedMemorySafetyPlan(for: runtimeSettings)
        let resolved =
            safetyPlan.concurrency.maxConcurrentSequences
            ?? runtimeSettings.concurrency.maxConcurrentSequences
            ?? 1
        return min(max(1, resolved), 32)
    }

    /// Maps `TrexAcceleratorMode` (plus optional explicit raw override such as
    /// `"ane-coreml"`) into TREX's load-time `accelerator` routing string.
    public nonisolated static func resolvedAcceleratorMode(
        _ mode: TrexAcceleratorMode,
        explicitOverride: String? = nil
    ) -> String {
        if let explicitOverride {
            let trimmed = explicitOverride.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if !trimmed.isEmpty {
                return trimmed
            }
        }
        switch mode {
        case .auto:
            return "auto"
        case .metal:
            return "metal"
        case .aneCoreml:
            return "ane-coreml"
        }
    }

    /// Returns `true` when `baseDir` can host a writable `trex_prefix` cache
    /// directory. Rejects `/dev/null` (used by `OSAURUS_EVALS_KV_REGIME=memory-only`)
    /// and any path whose existing directory or nearest existing ancestor is
    /// not a writable directory.
    public nonisolated static func isDiskCacheDirectoryUsable(_ baseDir: URL) -> Bool {
        let normalized = baseDir.standardizedFileURL
        let path = normalized.path
        if path == "/dev/null" || path.hasPrefix("/dev/null/") {
            return false
        }
        let fm = FileManager.default
        var isDir: ObjCBool = false
        if fm.fileExists(atPath: path, isDirectory: &isDir) {
            guard isDir.boolValue else { return false }
            return ModelRuntime.diskCacheProbeFailure(normalized) == nil
        }
        var ancestor = normalized.deletingLastPathComponent()
        while ancestor.path != "/" && !fm.fileExists(atPath: ancestor.path, isDirectory: &isDir) {
            let parent = ancestor.deletingLastPathComponent()
            if parent.path == ancestor.path { break }
            ancestor = parent
        }
        guard fm.fileExists(atPath: ancestor.path, isDirectory: &isDir),
            isDir.boolValue
        else { return false }
        return fm.isWritableFile(atPath: ancestor.path)
            && ModelRuntime.diskCacheProbeFailure(ancestor) == nil
    }

    /// Translates Osaurus `VMLXServerRuntimeSettings` and
    /// `LocalRuntimeBackendSettings` into a complete `TrexLM.LoadConfiguration`.
    /// Pure and side-effect-free so contract tests can verify every knob directly.
    public nonisolated static func makeLoadConfiguration(
        modelId: String,
        modelName: String,
        directory: URL,
        runtimeSettings: VMLXServerRuntimeSettings,
        backendSettings: LocalRuntimeBackendSettings,
        chatContextLengthCap: Int? = nil,
        keepCacheInRAMOverride: Bool? = nil,
        speculationEnabledOverride: Bool? = nil,
        explicitSpeculationMode: TrexLM.LoadConfiguration.Speculation? = nil,
        specDraftPathOverride: String? = nil,
        acceleratorOverride: String? = nil,
        maxBatchSizeOverride: Int? = nil,
        physicalMemoryBytes: UInt64 = ProcessInfo.processInfo.physicalMemory,
        effectiveDiskCacheDir: URL? = nil,
        prefillChunkOverride: Int? = nil
    ) -> TrexLM.LoadConfiguration {
        let safetyPlan = runtimeSettings.resolvedMemorySafetyPlan()
        let effectiveCache = ModelRuntime.effectiveCache(
            safetyPlan.cache,
            keepCacheInRAM: keepCacheInRAMOverride
        )
        var effectiveRuntime = runtimeSettings
        effectiveRuntime.cache = effectiveCache

        // 1. Memory placement profile
        let memory: TrexLM.MemoryMode = switch backendSettings.trexMemory {
        case .auto: .auto
        case .ram: .ram
        case .ssd: .ssd
        }

        // 2. Speculation mode + optional external draft model path
        let speculationOff =
            (speculationEnabledOverride == false)
            || runtimeSettings.mtp.mode == .off
            || backendSettings.trexSpeculation == .off
        let speculation: TrexLM.LoadConfiguration.Speculation
        if speculationOff {
            speculation = .off
        } else if let explicitSpeculationMode {
            speculation = explicitSpeculationMode
        } else {
            speculation = .auto
        }

        let rawDraftPath = specDraftPathOverride ?? runtimeSettings.mtp.dflash2DrafterPath
        let trimmedDraftPath = rawDraftPath?.trimmingCharacters(in: .whitespacesAndNewlines)
        let specDraftPath: String? =
            (!speculationOff && trimmedDraftPath?.isEmpty == false) ? trimmedDraftPath : nil
        let specDepth: Int? =
            (!speculationOff && runtimeSettings.mtp.mode == .forceOn)
            ? runtimeSettings.mtp.explicitDepth
            : nil

        // 3. N-gram / PLE / Engram table placement
        let ngramTables: TrexLM.LoadConfiguration.NgramPlacement = switch backendSettings.trexNgramPlacement {
        case .auto: .auto
        case .ssd: .ssd
        case .ram: .ram
        }

        // 4. Accelerator routing
        let accelerator = resolvedAcceleratorMode(
            backendSettings.trexAccelerator,
            explicitOverride: acceleratorOverride
        )

        // 5. Tied embedding / LM head codec
        let tiedHead: TrexLM.LoadConfiguration.TiedHead = switch runtimeSettings.effectivePerformance.tiedHeadCodec {
        case .fp16Passthrough: .passthrough
        case .q8: .q8
        case .q6: .q6
        case .q4: .q4
        }

        // 6. Live KV quantization codec
        let kvQuant: String = switch effectiveCache.liveKVCodec {
        case .engineSelected:
            "auto"
        case .int8:
            "q8"
        case .native, .none:
            "native"
        case .fp8:
            "fp8"
        case .turboQuant:
            (effectiveCache.turboQuantKeyBits == 2 && effectiveCache.turboQuantValueBits == 2)
                ? "tq2"
                : "tq4"
        }

        // 7. Prefix cache policy, isolated directory, RAM budget & SSD quota
        let baseDiskDir =
            effectiveDiskCacheDir ?? ModelRuntime.diskCacheDirectoryForDisplay(for: effectiveCache)
        let trexPrefixDir = trexPrefixCacheDirectory(baseDirectory: baseDiskDir)
        let diskRequested = effectiveCache.blockDisk.enabled
        let diskUsable = diskRequested && isDiskCacheDirectoryUsable(baseDiskDir)

        let cachePolicy: TrexLM.LoadConfiguration.PrefixCache.Policy
        if !effectiveCache.prefix.enabled {
            cachePolicy = .off
        } else if effectiveCache.pagedKV.enabled && diskUsable {
            cachePolicy = .ramThenSsd
        } else if effectiveCache.pagedKV.enabled {
            cachePolicy = .ram
        } else if diskUsable {
            cachePolicy = .ssd
        } else if diskRequested {
            // Disk tier was requested/enabled but the directory is unwritable
            // (e.g. `OSAURUS_EVALS_KV_REGIME=memory-only` under `/dev/null`):
            // cleanly downgrade to RAM-only without disabling prefix reuse.
            cachePolicy = .ram
        } else {
            cachePolicy = .off
        }

        let ramTierEnabled = (cachePolicy == .ram || cachePolicy == .ramThenSsd)
        let ssdTierEnabled = (cachePolicy == .ssd || cachePolicy == .ramThenSsd)

        let ramMiB: UInt64
        if ramTierEnabled {
            let ramBudgetRuntime = effectiveCache.pagedKV.enabled
                ? effectiveRuntime
                : ModelRuntime.effectiveCacheSettings(inheriting: effectiveRuntime, keepCacheInRAM: true)
            let ramBytes = ModelRuntime.keepCacheInRAMResidentByteBudget(
                for: ramBudgetRuntime,
                explicitMemoryLimitMB: effectiveCache.prefix.memoryLimitMB,
                physicalMemoryBytes: physicalMemoryBytes
            )
            ramMiB = ramBytes > 0 ? max(1, UInt64(ramBytes) / 1_048_576) : 512
        } else {
            ramMiB = 0
        }

        var ssdMiB: UInt64? = nil
        var ssdMaxPct: Float? = nil
        if ssdTierEnabled {
            if let pct = effectiveCache.blockDisk.maxSizePercent, pct.isFinite, pct > 0 {
                ssdMaxPct = Float(min(pct, 95.0))
            } else if let gb = effectiveCache.blockDisk.maxSizeGB, gb.isFinite, gb > 0 {
                ssdMiB = max(1, UInt64((gb * 1024.0).rounded()))
            } else {
                ssdMaxPct = defaultAutoSSDMaxPercent
            }
        }

        let prefixCache = TrexLM.LoadConfiguration.PrefixCache(
            policy: cachePolicy,
            directory: ssdTierEnabled ? trexPrefixDir : nil,
            ramMiB: ramMiB,
            ssdMiB: ssdMiB,
            sharedQuota: true,
            writeBehind: ssdTierEnabled,
            ssdMaxPct: ssdMaxPct
        )

        // 8. KV cap, concurrency/batching, prefill chunk, modalities & context cap
        let maxKVSize = safetyPlan.cache.defaultMaxKVSize ?? runtimeSettings.cache.defaultMaxKVSize
        let maxBatch = resolvedMaxBatchSize(
            runtimeSettings: runtimeSettings,
            override: maxBatchSizeOverride
        )
        // Setting `batch = true` in TREX forces continuous batching with
        // speculation disabled; enable it only when concurrency > 1 and
        // speculation is explicitly off so speculative decoding stays active
        // under default settings.
        let forceBatch = runtimeSettings.concurrency.continuousBatching && maxBatch > 1 && speculation == .off

        let prefillChunk =
            prefillChunkOverride
            ?? ModelPrefillTuningStore.tunedStepSize(for: modelName)
            ?? runtimeSettings.concurrency.prefillStepSize

        let loadVision = runtimeSettings.multimodal.vlmMode != .forceOff
        let loadAudio = loadVision && runtimeSettings.multimodal.enableAudio
        let resolvedContextCap = chatContextLengthCap.flatMap { $0 > 0 ? $0 : nil }

        return TrexLM.LoadConfiguration(
            memory: memory,
            speculation: speculation,
            prefixCache: prefixCache,
            prefillChunk: prefillChunk,
            ngramTables: ngramTables,
            batch: forceBatch,
            queueCapacity: 0,
            allowDownload: false,
            modelID: modelName,
            tiedHead: tiedHead,
            maxKVSize: maxKVSize,
            loadVision: loadVision,
            loadAudio: loadAudio,
            kvQuant: kvQuant,
            accelerator: accelerator,
            specDraftPath: specDraftPath,
            specDepth: specDepth,
            contextLengthCap: resolvedContextCap
        )
    }

    // MARK: - Request Translation (Inputs & Parameters)

    /// Derives a deterministic stateless conversation chain ID matching
    /// `MLXBatchAdapter.derivedConversationChainId` (`api-conv:<16-hex>`).
    public nonisolated static func derivedConversationChainId(
        modelName: String,
        messages: [LocalChatMessage]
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

    /// Converts an engine-neutral `LocalGenerationRequest` into `TrexLM.UserInput`,
    /// preserving reasoning history, raw tool-call JSON, images (downscaled via
    /// `LocalMediaCodecs.downscaleImageData`), video frames (extracted via
    /// `LocalMediaCodecs.extractVideoFrames`), and WAV/PCM audio.
    public nonisolated static func makeUserInput(
        from request: LocalGenerationRequest
    ) async throws -> TrexLM.UserInput {
        let chatMessages = try await makeTrexChatMessages(from: request.messages)
        let tools: [TrexLM.ToolSpec]? = request.tools?.map { tool in
            tool.mapValues { $0.chatTemplateValue }
        }
        var additionalContext: [String: any Sendable] = [:]
        for (key, value) in request.templateContext {
            // `enable_thinking` and `reasoning_effort` are hoisted to typed
            // `TrexLM.GenerateParameters` fields so they never double-apply.
            if key == "enable_thinking" || key == "reasoning_effort" { continue }
            additionalContext[key] = value.chatTemplateValue
        }
        return TrexLM.UserInput(
            chat: chatMessages,
            tools: tools,
            additionalContext: additionalContext.isEmpty ? nil : additionalContext
        )
    }

    /// Converts `[LocalChatMessage]` into `[TrexLM.Chat.Message]` with media
    /// normalization through `LocalMediaCodecs`.
    public nonisolated static func makeTrexChatMessages(
        from messages: [LocalChatMessage]
    ) async throws -> [TrexLM.Chat.Message] {
        var result: [TrexLM.Chat.Message] = []
        result.reserveCapacity(messages.count)
        for message in messages {
            var images: [TrexLM.UserInput.Image] = []
            var videos: [TrexLM.UserInput.Video] = []
            var audios: [TrexLM.UserInput.Audio] = []

            for attachment in message.mediaAttachments {
                switch attachment {
                case .imageData(let data, _):
                    let normalized = try LocalMediaCodecs.downscaleImageData(data)
                    images.append(.data(normalized.bytes, mimeType: normalized.mimeType))
                case .imageURL(let url):
                    if url.isFileURL {
                        let raw = try Data(contentsOf: url)
                        let normalized = try LocalMediaCodecs.downscaleImageData(raw)
                        images.append(.data(normalized.bytes, mimeType: normalized.mimeType))
                    } else {
                        images.append(.url(url))
                    }
                case .videoURL(let url):
                    let frames = try await LocalMediaCodecs.extractVideoFrames(from: url)
                    let trexFrames = frames.map {
                        TrexLM.UserInput.Image.data($0.bytes, mimeType: $0.mimeType)
                    }
                    videos.append(.frames(trexFrames))
                case .audioURL(let url):
                    audios.append(.url(url))
                case .audioData(let data, let sampleRate):
                    audios.append(makeTrexAudio(from: data, sampleRate: sampleRate))
                }
            }

            let role: TrexLM.Chat.Message.Role = switch message.role {
            case .system: .system
            case .developer: .developer
            case .user: .user
            case .assistant: .assistant
            case .tool: .tool
            }

            let toolCalls: [TrexLM.ToolCall]? =
                message.toolCalls.isEmpty
                ? nil
                : message.toolCalls.map { tc in
                    let decodedArgs =
                        (try? JSONDecoder().decode(
                            [String: TrexLM.JSONValue].self,
                            from: Data(tc.argumentsJSON.utf8)
                        )) ?? [:]
                    return TrexLM.ToolCall(
                        id: tc.id,
                        function: .init(
                            name: tc.name,
                            arguments: decodedArgs,
                            rawArgumentsJSON: tc.argumentsJSON
                        )
                    )
                }

            result.append(
                TrexLM.Chat.Message(
                    role: role,
                    content: message.content,
                    images: images,
                    videos: videos,
                    audios: audios,
                    reasoningContent: message.reasoningContent,
                    toolCalls: toolCalls,
                    toolCallId: message.toolCallId
                )
            )
        }
        return result
    }

    private nonisolated static func makeTrexAudio(
        from data: Data,
        sampleRate: Int
    ) -> TrexLM.UserInput.Audio {
        // Already RIFF/WAVE bytes — hand straight to TREX.
        if data.count >= 12,
            String(data: data.subdata(in: 0 ..< 4), encoding: .ascii) == "RIFF",
            String(data: data.subdata(in: 8 ..< 12), encoding: .ascii) == "WAVE"
        {
            return .data(data, format: "wav")
        }
        // Raw little-endian Float32 PCM buffer -> encode standard 44-byte RIFF/WAVE.
        if sampleRate > 0, !data.isEmpty, data.count % MemoryLayout<Float>.size == 0 {
            let sampleCount = data.count / MemoryLayout<Float>.size
            let samples: [Float] = data.withUnsafeBytes { raw in
                let typed = raw.bindMemory(to: UInt32.self)
                return (0 ..< sampleCount).map { idx in
                    Float(bitPattern: UInt32(littleEndian: typed[idx]))
                }
            }
            let wav = LocalMediaCodecs.encodePCMToWAV(samples: samples, sampleRate: sampleRate)
            return .data(wav, format: "wav")
        }
        return .data(data, format: "wav")
    }

    /// Translates all sampling, reasoning, structured-output, logprobs, tool
    /// constraints, choice priors, cache, and speculation fields from
    /// `LocalGenerationRequest` into `TrexLM.GenerateParameters`.
    public nonisolated static func makeGenerateParameters(
        from request: LocalGenerationRequest
    ) -> TrexLM.GenerateParameters {
        let resolvedIntent: TrexLM.CachePromptIntent
        if let explicitIntent = request.cacheIntent {
            switch explicitIntent {
            case .generation: resolvedIntent = .generation
            case .reusablePrefixWarmup: resolvedIntent = .reusablePrefixWarmup
            case .auxiliary: resolvedIntent = .auxiliary
            }
        } else {
            resolvedIntent = request.auxiliaryCacheIntent ? .auxiliary : .generation
        }

        let resolvedChainId: String? =
            nonEmptyTrimmed(request.conversationChainId)
            ?? nonEmptyTrimmed(request.sessionId)
            ?? derivedConversationChainId(modelName: request.modelName, messages: request.messages)

        let resolvedThinking: Bool? =
            request.thinking
            ?? {
                if case .bool(let b)? = request.templateContext["enable_thinking"] {
                    return b
                }
                return nil
            }()

        let resolvedReasoningEffort: String? =
            nonEmptyTrimmed(request.reasoningEffort)
            ?? {
                if case .string(let s)? = request.templateContext["reasoning_effort"] {
                    return nonEmptyTrimmed(s)
                }
                return nil
            }()

        let resolvedMaxTokens: Int? = request.sampling.maxTokens

        let toolConstraints: [TrexToolArgumentConstraint] = request.toolArgumentConstraints.map { c in
            TrexToolArgumentConstraint(
                tool: c.tool,
                schemaJson: c.schemaJSON,
                choicePrior: c.choicePrior.map {
                    TrexChoicePrior(
                        tool: $0.tool,
                        argument: $0.argument,
                        logWeight: $0.logWeight,
                        capNats: $0.capNats
                    )
                }
            )
        }

        let choicePriors: [TrexChoicePrior] = request.choicePriors.map {
            TrexChoicePrior(
                tool: $0.tool,
                argument: $0.argument,
                logWeight: $0.logWeight,
                capNats: $0.capNats
            )
        }

        let resolvedContextCap = request.contextLengthCap ?? request.admissionPositionLimit
        let filteredStopStrings = request.stopSequences.filter { !$0.isEmpty }

        return TrexLM.GenerateParameters(
            maxTokens: resolvedMaxTokens,
            temperature: request.sampling.temperature,
            topP: request.sampling.topP,
            topK: request.sampling.topK,
            minP: request.sampling.minP,
            randomSeed: request.sampling.seed,
            repetitionPenalty: request.sampling.repetitionPenalty,
            presencePenalty: request.sampling.presencePenalty,
            frequencyPenalty: request.sampling.frequencyPenalty,
            extraStopStrings: filteredStopStrings,
            cachePromptIntent: resolvedIntent,
            speculative: request.speculationEnabled,
            cacheChainId: resolvedChainId,
            cacheStableRoot: request.cacheStableRoot,
            responseFormatJson: request.responseFormatJSON,
            thinkingBudget: request.thinkingBudget,
            suppressedTokens: request.suppressedTokens,
            thinking: resolvedThinking,
            reasoningEffort: resolvedReasoningEffort,
            parallelToolCalls: request.parallelToolCalls,
            toolArgumentConstraints: toolConstraints,
            choicePriors: choicePriors,
            logprobs: request.logprobs,
            topLogprobs: request.topLogprobs,
            logitBias: request.logitBias,
            doSample: request.doSample,
            cacheSalt: request.cacheSalt,
            promptCacheKey: request.promptCacheKey,
            skipPrefixCache: request.skipPrefixCache,
            contextLengthCap: resolvedContextCap,
            ignoreEos: request.ignoreEos
        )
    }

    // MARK: - Event & Error Mapping (Pure / Testable)

    /// Maps a low-level FFI `TrexEvent` directly into zero or more Osaurus
    /// `ModelRuntimeEvent`s without dropping logprobs, tool-call progress,
    /// raw tool JSON, prefill progress, cache metadata, or reasoning-budget status.
    nonisolated static func mapTrexEvent(
        _ event: TrexEvent,
        requestedThinkingBudget: Int? = nil
    ) -> [ModelRuntimeEvent] {
        switch event {
        case .chunk(let text):
            guard !text.isEmpty else { return [] }
            return [.tokens(text)]
        case .reasoning(let text):
            guard !text.isEmpty else { return [] }
            return [.reasoning(text)]
        case .toolCallProgress(let text):
            guard !text.isEmpty else { return [] }
            return [.toolCallProgress(text)]
        case .toolCall(let call):
            return [.toolInvocation(name: call.name, argsJSON: call.argumentsJson)]
        case .prefillProgress(let stage, let completedUnits, let totalUnits, let detail):
            let mappedStage: PrefillProgressStage = switch stage {
            case "queued": .queued
            case "cacheLookup": .cacheLookup
            case "cacheRestore": .cacheRestore
            case "complete": .complete
            default: .prefill
            }
            return [
                .prefillProgress(
                    PrefillProgressState(
                        stage: mappedStage,
                        completedUnitCount: Int(clamping: completedUnits),
                        totalUnitCount: Int(clamping: totalUnits),
                        detail: normalizePrefillDetail(detail)
                    )
                )
            ]
        case .logprobs(let items):
            guard !items.isEmpty else { return [] }
            return [.logprobs(items.map(mapTokenLogprob))]
        case .info(let info):
            let stopReason: TrexLM.GenerateStopReason = switch info.finishReason {
            case .stop: .stop
            case .length: .length
            case .toolCalls: .toolCalls
            }
            let completionInfo = TrexLM.GenerateCompletionInfo(
                promptTokenCount: Int(clamping: info.promptTokens),
                generationTokenCount: Int(clamping: info.generationTokens),
                promptTime: info.promptTimeSeconds,
                generationTime: info.generationTimeSeconds,
                stopReason: stopReason,
                unclosedReasoning: info.unclosedReasoning,
                reasoningBudgetApplied: info.reasoningBudgetApplied,
                cachedTokenCount: Int(clamping: info.cachedTokens),
                cacheTier: info.cacheTier,
                cacheRestoreMs: info.cacheRestoreMs,
                cacheBytesRead: info.cacheBytesRead,
                cacheBytesWritten: info.cacheBytesWritten,
                speculation: info.speculation,
                prefillTime: info.prefillSeconds,
                receiptJSON: info.receiptJson,
                choicePriorsJson: info.choicePriorsJson
            )
            return mapCompletionInfo(completionInfo, requestedThinkingBudget: requestedThinkingBudget)
        }
    }

    /// Maps a `TrexLM.Generation` event from `TrexLM.BatchEngine` into
    /// `[ModelRuntimeEvent]`, throwing the preserved `TrexError` if `.info`
    /// carries a `generationFailure`.
    nonisolated static func mapGenerationEvent(
        _ event: TrexLM.Generation,
        requestedThinkingBudget: Int? = nil,
        modelName: String = "",
        failureContext: HandledGPUFailureContext = HandledGPUFailureContext()
    ) throws -> [ModelRuntimeEvent] {
        switch event {
        case .chunk(let text):
            guard !text.isEmpty else { return [] }
            return [.tokens(text)]
        case .reasoning(let text):
            guard !text.isEmpty else { return [] }
            return [.reasoning(text)]
        case .toolCallProgress(let text):
            guard !text.isEmpty else { return [] }
            return [.toolCallProgress(text)]
        case .toolCall(let call):
            let rawJSON: String
            if let raw = call.function.rawArgumentsJSON, !raw.isEmpty {
                rawJSON = raw
            } else if let encoded = try? JSONEncoder().encode(call.function.arguments),
                let text = String(data: encoded, encoding: .utf8)
            {
                rawJSON = text
            } else {
                rawJSON = "{}"
            }
            return [.toolInvocation(name: call.function.name, argsJSON: rawJSON)]
        case .prefillProgress(let progress):
            let stage: PrefillProgressStage = switch progress.stage {
            case .queued: .queued
            case .cacheLookup: .cacheLookup
            case .cacheRestore: .cacheRestore
            case .prefill: .prefill
            case .complete: .complete
            }
            return [
                .prefillProgress(
                    PrefillProgressState(
                        stage: stage,
                        completedUnitCount: progress.completedUnitCount,
                        totalUnitCount: progress.totalUnitCount,
                        detail: normalizePrefillDetail(progress.detail)
                    )
                )
            ]
        case .logprobs(let items):
            guard !items.isEmpty else { return [] }
            return [.logprobs(items.map(mapTokenLogprob))]
        case .info(let info):
            if let failure = info.generationFailure {
                let error = errorFromGenerationFailure(failure)
                if case let trexErr as TrexError = error, case .Backend = trexErr {
                    HandledGPUFailureReport.recordTrexBackendFailure(
                        trexErr,
                        stage: failure.stage.rawValue,
                        modelName: modelName,
                        promptTokens: info.promptTokenCount,
                        generatedTokens: info.generationTokenCount,
                        context: failureContext
                    )
                }
                throw error
            }
            return mapCompletionInfo(info, requestedThinkingBudget: requestedThinkingBudget)
        }
    }

    nonisolated static func normalizePrefillDetail(_ detail: String?) -> String? {
        guard let detail else { return nil }
        if detail.caseInsensitiveCompare("ssd") == .orderedSame {
            return "disk"
        }
        return detail
    }

    nonisolated static func mapCompletionInfo(
        _ info: TrexLM.GenerateCompletionInfo,
        requestedThinkingBudget: Int? = nil
    ) -> [ModelRuntimeEvent] {
        var out: [ModelRuntimeEvent] = []
        if info.promptTokenCount >= 0 {
            out.append(.inputTokenCount(info.promptTokenCount))
        }
        if requestedThinkingBudget != nil || info.reasoningBudgetApplied {
            out.append(
                .reasoningBudget(
                    ReasoningBudgetReport(
                        requestedTokens: requestedThinkingBudget ?? 0,
                        applied: info.reasoningBudgetApplied
                    )
                )
            )
        }
        if info.cachedTokenCount > 0 {
            let cached =
                info.promptTokenCount > 0
                ? min(info.cachedTokenCount, info.promptTokenCount)
                : info.cachedTokenCount
            out.append(.cachedInputTokenCount(cached))
        }

        let hasMetadata =
            info.cacheTier != nil
            || info.cacheRestoreMs != nil
            || info.cacheBytesRead > 0
            || info.cacheBytesWritten > 0
            || info.receiptJSON != nil
            || info.choicePriorsJson != nil
            || info.reasoningBudgetApplied
        if hasMetadata {
            out.append(
                .completionMetadata(
                    LocalCompletionMetadata(
                        cacheTier: info.cacheTier,
                        cacheRestoreMs: info.cacheRestoreMs,
                        cacheBytesRead: info.cacheBytesRead,
                        cacheBytesWritten: info.cacheBytesWritten,
                        receiptJSON: info.receiptJSON,
                        choicePriorsJSON: info.choicePriorsJson,
                        reasoningBudgetApplied: info.reasoningBudgetApplied
                    )
                )
            )
        }

        let stopReason = mapStopReason(info.stopReason)
        let promptTps = info.promptTokensPerSecond.isFinite ? info.promptTokensPerSecond : 0
        let genTps = info.tokensPerSecond.isFinite ? info.tokensPerSecond : 0
        out.append(
            .completionInfo(
                tokenCount: info.generationTokenCount,
                tokensPerSecond: genTps,
                unclosedReasoning: info.unclosedReasoning,
                stopReason: stopReason,
                promptTokensPerSecond: promptTps,
                mtp: mapSpeculationStats(info.speculation)
            )
        )
        return out
    }

    nonisolated static func mapStopReason(_ reason: TrexLM.GenerateStopReason) -> String {
        switch reason {
        case .stop: return "stop"
        case .length: return "length"
        case .toolCalls: return "tool_calls"
        case .cancelled: return "cancelled"
        }
    }

    nonisolated static func mapTokenLogprob(_ item: TrexTokenLogprob) -> LocalStreamTokenLogprob {
        LocalStreamTokenLogprob(
            tokenId: item.tokenId.map(Int.init),
            token: item.token,
            bytes: item.bytes,
            logprob: item.logprob,
            topLogprobs: item.topLogprobs.map { alt in
                LocalTopTokenLogprob(
                    tokenId: alt.tokenId.map(Int.init),
                    token: alt.token,
                    bytes: alt.bytes,
                    logprob: alt.logprob
                )
            }
        )
    }

    nonisolated static func mapSpeculationStats(_ stats: TrexSpeculationStats?) -> MTPStatsSummary? {
        guard let stats else { return nil }
        let depth = Int(clamping: stats.startHint ?? 0)
        let verifyCalls = Int(clamping: stats.cycles)
        let accepted = Int(clamping: stats.accepted)
        let emitted = Int(clamping: stats.emitted)
        let bonus = max(0, emitted - accepted)
        let rejected = max(0, Int(clamping: stats.proposed) - accepted)
        let avgCommitted: Double =
            stats.cycles > 0 ? Double(stats.emitted) / Double(stats.cycles) : 0
        return MTPStatsSummary(
            depth: depth,
            activeDepth: depth,
            verifyCalls: verifyCalls,
            acceptedDraftTokens: accepted,
            bonusTokens: bonus,
            rejectedTokens: rejected,
            arFallbackTokens: Int(clamping: stats.parkedTokens),
            adaptiveDownshifts: 0,
            adaptiveFallbackReason: stats.proposer.isEmpty ? nil : stats.proposer,
            avgCommittedPerVerify: avgCommitted
        )
    }

    /// Reconstructs a typed `TrexError` from a `TrexLM.GenerationFailure` code
    /// so HTTP status codes and wire envelopes stay exact across all protocols.
    nonisolated static func errorFromGenerationFailure(_ failure: TrexLM.GenerationFailure) -> Error {
        switch failure.code {
        case "invalid_argument":
            return TrexError.InvalidArgument(message: failure.cause, parameter: nil, remedy: "")
        case "unsupported":
            return TrexError.Unsupported(message: failure.cause, parameter: nil, remedy: "")
        case "invalid_model":
            return TrexError.InvalidModel(message: failure.cause, parameter: nil, remedy: "")
        case "not_found":
            return TrexError.NotFound(message: failure.cause, parameter: nil, remedy: "")
        case "backend_failure":
            return TrexError.Backend(message: failure.cause, parameter: nil, remedy: "")
        case "io_failure":
            return TrexError.Io(message: failure.cause, parameter: nil, remedy: "")
        case "queue_full":
            return TrexError.QueueFull(message: failure.cause, parameter: nil, remedy: "")
        case "cancelled":
            return TrexError.Cancelled(message: failure.cause, parameter: nil, remedy: "")
        case "server_error":
            return TrexError.Internal(message: failure.cause, parameter: nil, remedy: "")
        default:
            return TrexError.Internal(message: failure.cause, parameter: nil, remedy: "")
        }
    }

    // MARK: - Telemetry & Speculation Reuse Helpers (Pure / Testable)

    /// Computes actual model resident weight bytes from `TrexMemoryTelemetry`
    /// without ever reading `workingSetBytes` (macOS `MTLDevice.recommendedMaxWorkingSetSize`).
    public nonisolated static func computeResidentWeightBytes(
        telemetry: TrexMemoryTelemetry?,
        fallbackGPUWeightBytes: UInt64
    ) -> UInt64 {
        if let mem = telemetry {
            let loadTotal = mem.loadGpuAllocatedBytes &+ mem.expertRamBytes &+ mem.ngramRamBytes
            if loadTotal > 0 {
                return loadTotal
            }
            let liveTotal = mem.gpuAllocatedBytes &+ mem.expertRamBytes &+ mem.ngramRamBytes
            if liveTotal > 0 {
                return liveTotal
            }
            let delta =
                mem.loadFootprintAfterBytes > mem.loadFootprintBeforeBytes
                ? mem.loadFootprintAfterBytes - mem.loadFootprintBeforeBytes
                : 0
            if delta > 0 {
                return delta
            }
        }
        return fallbackGPUWeightBytes
    }

    /// Maps `TrexMemoryTelemetry` + `TrexCacheUsage` into engine-neutral
    /// `LocalMemoryTelemetry` without inverted fields (`workingSetBytes`,
    /// `checkpointBytes`, or `unusedBytes`).
    public nonisolated static func combineMemoryTelemetry(
        mem: TrexMemoryTelemetry?,
        usage: TrexCacheUsage?,
        fallbackResidentWeightBytes: UInt64,
        ssdStreamedBytes: UInt64
    ) -> LocalMemoryTelemetry {
        var result = LocalMemoryTelemetry()
        result.ssdStreamedBytes = ssdStreamedBytes
        if let mem {
            result.activeGPUBytes = mem.gpuAllocatedBytes
            result.cachePoolBytes = mem.hostStagingBytes
            result.peakGPUBytes = mem.processPeakFootprintBytes
            result.residentWeightBytes = computeResidentWeightBytes(
                telemetry: mem,
                fallbackGPUWeightBytes: fallbackResidentWeightBytes
            )
        } else {
            result.residentWeightBytes = fallbackResidentWeightBytes
        }
        if let usage {
            result.kvCacheRAMBytes = usage.ramBytes
            if let ssd = usage.ssd {
                result.kvCacheDiskBytes = ssd.usedBytes
            }
        }
        return result
    }

    /// Determines whether an already-loaded TREX entry can stay resident
    /// without unloading weights when a new request or settings edit arrives.
    /// Turning speculation Off <-> On on a draft-loaded container stays hot;
    /// changing drafter path/depth or enabling speculation when no draft head
    /// was loaded requires a reload.
    public nonisolated static func canReuseLoadedEntry(
        loadedSignature: String,
        loadedDirectory: URL,
        hadDraftHeadLoaded: Bool,
        loadedSpecDraftPath: String?,
        loadedSpecDepth: Int?,
        nextSignature: String,
        nextDirectory: URL,
        wantSpeculation: Bool,
        requestedDraftPath: String?,
        requestedSpecDepth: Int?
    ) -> Bool {
        guard loadedDirectory.standardizedFileURL == nextDirectory.standardizedFileURL,
            loadedSignature == nextSignature
        else { return false }
        if wantSpeculation {
            guard hadDraftHeadLoaded,
                loadedSpecDraftPath == requestedDraftPath,
                loadedSpecDepth == requestedSpecDepth
            else { return false }
        }
        return true
    }

    /// Converts TREX's layer topology into `ModelCacheTopologySnapshot` so
    /// summaries, diagnostics, and `/health` expose real layer counts & hybrid state.
    public nonisolated static func mapCacheTopology(
        _ topo: TrexCacheTopology
    ) -> ModelCacheTopologySnapshot {
        let totalLayers = Int(topo.layerCount)
        let kvLayers = Int(topo.kvLayerCount)
        let swaLayers = Int(topo.slidingWindowLayerCount)
        let recurrentLayers = Int(topo.recurrentLayerCount)
        let lowerQuant = topo.effectiveKvQuant
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        let isTurboQuant = lowerQuant.contains("tq")
        let isQuantized =
            !isTurboQuant
            && (lowerQuant.contains("q8") || lowerQuant.contains("fp8")
                || lowerQuant.contains("q4") || lowerQuant.contains("int8"))
        let plainKV = max(0, kvLayers - swaLayers)
        return ModelCacheTopologySnapshot(
            layerCount: totalLayers,
            kvLayerCount: (isTurboQuant || isQuantized) ? 0 : plainKV,
            quantizedKVLayerCount: isQuantized ? plainKV : 0,
            turboQuantKVLayerCount: isTurboQuant ? plainKV : 0,
            rotatingKVLayerCount: swaLayers,
            mambaLayerCount: recurrentLayers
        )
    }

    /// Extracts `tool_choice` / `tool_choice_name`, hoisted `enable_thinking` /
    /// `reasoning_effort`, and remaining `templateKwargsJson` from a probe's
    /// `templateContext`.
    public nonisolated static func extractProbeTemplateFields(
        from templateContext: [String: JSONValue],
        explicitThinking: Bool?,
        explicitReasoningEffort: String?
    ) throws -> (
        toolChoiceJSON: String?,
        templateKwargsJSON: String?,
        thinking: Bool?,
        reasoningEffort: String?
    ) {
        var remaining = templateContext
        var toolChoiceJSON: String?
        if let choiceVal = remaining.removeValue(forKey: "tool_choice") {
            let nameVal = remaining.removeValue(forKey: "tool_choice_name")?.stringValue
            switch (choiceVal, nameVal) {
            case (_, let name?) where !name.isEmpty:
                toolChoiceJSON = try encodeOptionalJSONStatic([
                    "type": "function",
                    "function": ["name": name],
                ])
            case (.string(let mode), _):
                toolChoiceJSON = String(decoding: try JSONEncoder().encode(mode), as: UTF8.self)
            case (.object, _):
                toolChoiceJSON = try encodeOptionalJSONStatic(choiceVal.chatTemplateValue)
            default:
                throw TrexError.InvalidArgument(
                    message: "tool_choice must be a string or object",
                    parameter: "tool_choice",
                    remedy: "Use \"auto\", \"none\", \"required\", or a function tool_choice object."
                )
            }
        } else if let nameVal = remaining.removeValue(forKey: "tool_choice_name")?.stringValue,
            !nameVal.isEmpty
        {
            toolChoiceJSON = try encodeOptionalJSONStatic([
                "type": "function",
                "function": ["name": nameVal],
            ])
        }

        let templateThinking: Bool? = {
            if case .bool(let b)? = remaining.removeValue(forKey: "enable_thinking") {
                return b
            }
            return nil
        }()
        let templateEffort: String? = {
            if case .string(let s)? = remaining.removeValue(forKey: "reasoning_effort") {
                return nonEmptyTrimmed(s)
            }
            return nil
        }()

        let resolvedThinking = explicitThinking ?? templateThinking
        let resolvedEffort = nonEmptyTrimmed(explicitReasoningEffort) ?? templateEffort
        let kwargsJSON = try encodeOptionalJSONStatic(
            remaining.isEmpty ? nil : remaining.mapValues(\.chatTemplateValue)
        )
        return (toolChoiceJSON, kwargsJSON, resolvedThinking, resolvedEffort)
    }

    // MARK: - LocalTextBackend: Load

    public func load(
        _ request: LocalModelLoadRequest,
        onProgress: (@Sendable (Double) -> Void)?
    ) async throws -> LocalLoadedModelInfo {
        let entry = try await ensureLoaded(request, keepCacheInRAMOverride: nil, onProgress: onProgress)
        return entry.info
    }

    private func ensureLoaded(
        _ request: LocalModelLoadRequest,
        keepCacheInRAMOverride: Bool?,
        onProgress: (@Sendable (Double) -> Void)?
    ) async throws -> LoadedEntry {
        try Task.checkCancellation()
        let runtimeSettings = ServerRuntimeSettingsStore.snapshot()
        let backendSettings = LocalRuntimeBackendStore.shared.settings()
        let chatCap = await MainActor.run { ChatConfigurationStore.load().contextLengthCap }
        let normalizedDir = request.directory.standardizedFileURL

        let loadConfig = Self.makeLoadConfiguration(
            modelId: request.modelId,
            modelName: request.modelName,
            directory: normalizedDir,
            runtimeSettings: runtimeSettings,
            backendSettings: backendSettings,
            chatContextLengthCap: chatCap,
            keepCacheInRAMOverride: keepCacheInRAMOverride,
            speculationEnabledOverride: request.speculationEnabled,
            maxBatchSizeOverride: request.maxBatchSize > 0 ? request.maxBatchSize : nil
        )
        let effectiveMaxBatch = Self.resolvedMaxBatchSize(
            runtimeSettings: runtimeSettings,
            override: request.maxBatchSize > 0 ? request.maxBatchSize : nil
        )
        let wantSpeculation = loadConfig.speculation != .off
        let requestedDraftPath = Self.nonEmptyTrimmed(runtimeSettings.mtp.dflash2DrafterPath)
        let requestedSpecDepth: Int? =
            (wantSpeculation && runtimeSettings.mtp.mode == .forceOn)
            ? runtimeSettings.mtp.explicitDepth
            : nil
        let signature = Self.computeLoadSignature(
            directory: normalizedDir,
            backendWeightSignature: backendSettings.trexWeightLoadSignature,
            prefixCacheSignature: request.prefixCache.signature,
            loadConfiguration: loadConfig
        )

        while true {
            try Task.checkCancellation()

            let existingKey =
                matchingKey(for: request.modelName)
                ?? loaded.first(where: { $0.value.directory == normalizedDir })?.key
            if let existingKey, var existing = loaded[existingKey] {
                if Self.canReuseLoadedEntry(
                    loadedSignature: existing.loadSignature,
                    loadedDirectory: existing.directory,
                    hadDraftHeadLoaded: existing.hadDraftHeadLoaded,
                    loadedSpecDraftPath: existing.loadedSpecDraftPath,
                    loadedSpecDepth: existing.loadedSpecDepth,
                    nextSignature: signature,
                    nextDirectory: normalizedDir,
                    wantSpeculation: wantSpeculation,
                    requestedDraftPath: wantSpeculation ? requestedDraftPath : nil,
                    requestedSpecDepth: requestedSpecDepth
                ) {
                    var updated = false
                    if existing.speculationEnabled != wantSpeculation {
                        try? await existing.container.setSpeculationEnabled(wantSpeculation)
                        existing.speculationEnabled = wantSpeculation
                        updated = true
                    }
                    if existing.maxBatchSize != effectiveMaxBatch {
                        try? await existing.batchEngine.updateMaxBatchSize(effectiveMaxBatch)
                        existing.maxBatchSize = effectiveMaxBatch
                        updated = true
                    }
                    if updated {
                        loaded[existingKey] = existing
                    }
                    currentModelName = existingKey
                    return existing
                }
                _ = await unload(modelName: existingKey)
                continue
            }

            if var existingRec = loadingTasks[request.modelName] {
                let matchesInFlight =
                    existingRec.directory == normalizedDir
                    && existingRec.signature == signature
                    && existingRec.wantSpeculation == wantSpeculation
                    && existingRec.requestedDraftPath == (wantSpeculation ? requestedDraftPath : nil)
                    && existingRec.requestedSpecDepth == requestedSpecDepth
                if matchesInFlight {
                    existingRec.waiterCount += 1
                    loadingTasks[request.modelName] = existingRec
                    return try await awaitLoadingTaskWaiter(
                        modelName: request.modelName,
                        loadID: existingRec.id,
                        task: existingRec.task
                    )
                }
                // Different signature or directory: supersede the in-flight load cleanly
                // and wait for it to release MetalGate before starting the new load.
                loadingTasks.removeValue(forKey: request.modelName)
                existingRec.task.cancel()
                _ = try? await existingRec.task.value
                continue
            }

            let loadID = UUID()
            let protected = self.protectedChains
            let backendWeightSig = backendSettings.trexWeightLoadSignature
            let task = Task<LoadedEntry, Error> {
                onProgress?(0.0)
                await MetalGate.shared.enterModelLoad(model: request.modelName)
                var exitedMetalGate = false
                var enteredCommit = false
                var container: TrexLM.ModelContainer?
                var batchEngine: TrexLM.BatchEngine?
                do {
                    try Task.checkCancellation()
                    let config = TrexLM.ModelConfiguration(directory: normalizedDir)
                    let loadedContainer = try await TrexLM.loadModelContainer(
                        from: normalizedDir,
                        configuration: config,
                        loadConfiguration: loadConfig
                    )
                    container = loadedContainer
                    let engine = await loadedContainer.makeBatchEngine(maxBatchSize: effectiveMaxBatch)
                    batchEngine = engine
                    if !protected.isEmpty {
                        try? await loadedContainer.setProtectedChains(Array(protected).sorted())
                    }
                    let modelInfo = loadedContainer.info
                    let telemetry = try? await loadedContainer.memoryTelemetry()
                    let usage = try? await loadedContainer.cacheUsage()
                    let inspection = try? TrexBundleInspector.shared.inspect(directory: normalizedDir)
                    let residentBytes = Self.computeResidentWeightBytes(
                        telemetry: telemetry,
                        fallbackGPUWeightBytes: inspection?.gpuResidentWeightBytes ?? 0
                    )
                    let ssdBytes = inspection?.ssdResidentBytes ?? 0
                    let specSummary = Self.extractSpeculationSummary(fromReceiptJSON: modelInfo.loadReceiptJson)
                    let loadedInfo = LocalLoadedModelInfo(
                        modelId: request.modelId,
                        modelName: request.modelName,
                        directory: normalizedDir,
                        residentWeightBytes: residentBytes,
                        ssdResidentBytes: ssdBytes,
                        speculationSummary: specSummary,
                        loadReceiptJSON: modelInfo.loadReceiptJson
                    )
                    await MetalGate.shared.exitModelLoad(model: request.modelName)
                    exitedMetalGate = true
                    try Task.checkCancellation()
                    onProgress?(1.0)
                    let entry = LoadedEntry(
                        modelId: request.modelId,
                        modelName: request.modelName,
                        directory: normalizedDir,
                        container: loadedContainer,
                        batchEngine: engine,
                        loadSignature: signature,
                        backendWeightSignature: backendWeightSig,
                        hadDraftHeadLoaded: wantSpeculation,
                        loadedSpecDraftPath: wantSpeculation ? requestedDraftPath : nil,
                        loadedSpecDepth: requestedSpecDepth,
                        loadConfiguration: loadConfig,
                        initialDiskEntries: usage?.ssd?.scopeEntries ?? 0,
                        info: loadedInfo,
                        maxBatchSize: effectiveMaxBatch,
                        speculationEnabled: wantSpeculation,
                        lastSpeculationSummary: specSummary
                    )
                    enteredCommit = true
                    return try await self.commitLoadedEntry(
                        modelName: request.modelName,
                        loadID: loadID,
                        entry: entry
                    )
                } catch {
                    if !exitedMetalGate {
                        await MetalGate.shared.exitModelLoad(model: request.modelName)
                    }
                    if !enteredCommit {
                        if let batchEngine {
                            await batchEngine.shutdown()
                        }
                        if let container {
                            try? await container.unload()
                        }
                    }
                    await self.failLoadingTask(modelName: request.modelName, loadID: loadID)
                    throw error
                }
            }
            loadingTasks[request.modelName] = LoadingTaskRecord(
                id: loadID,
                signature: signature,
                directory: normalizedDir,
                wantSpeculation: wantSpeculation,
                requestedDraftPath: wantSpeculation ? requestedDraftPath : nil,
                requestedSpecDepth: requestedSpecDepth,
                task: task,
                waiterCount: 1
            )
            return try await awaitLoadingTaskWaiter(
                modelName: request.modelName,
                loadID: loadID,
                task: task
            )
        }
    }

    private func awaitLoadingTaskWaiter(
        modelName: String,
        loadID: UUID,
        task: Task<LoadedEntry, Error>
    ) async throws -> LoadedEntry {
        let released = OSAllocatedUnfairLock<Bool>(initialState: false)
        if Task.isCancelled {
            let shouldRelease = released.withLock { flag -> Bool in
                if flag { return false }
                flag = true
                return true
            }
            if shouldRelease {
                releaseLoadingWaiter(modelName: modelName, loadID: loadID, cancelIfLast: true)
            }
            throw CancellationError()
        }
        do {
            let entry = try await withTaskCancellationHandler {
                try await task.value
            } onCancel: {
                let shouldRelease = released.withLock { flag -> Bool in
                    if flag { return false }
                    flag = true
                    return true
                }
                guard shouldRelease else { return }
                Task {
                    await self.releaseLoadingWaiter(
                        modelName: modelName,
                        loadID: loadID,
                        cancelIfLast: true
                    )
                }
            }
            let shouldRelease = released.withLock { flag -> Bool in
                if flag { return false }
                flag = true
                return true
            }
            if shouldRelease {
                releaseLoadingWaiter(modelName: modelName, loadID: loadID, cancelIfLast: false)
            }
            return entry
        } catch {
            let shouldRelease = released.withLock { flag -> Bool in
                if flag { return false }
                flag = true
                return true
            }
            if shouldRelease {
                releaseLoadingWaiter(modelName: modelName, loadID: loadID, cancelIfLast: true)
            }
            throw error
        }
    }

    private func releaseLoadingWaiter(
        modelName: String,
        loadID: UUID,
        cancelIfLast: Bool
    ) {
        guard var rec = loadingTasks[modelName], rec.id == loadID else { return }
        rec.waiterCount = max(0, rec.waiterCount - 1)
        if rec.waiterCount == 0 && cancelIfLast {
            loadingTasks.removeValue(forKey: modelName)
            rec.task.cancel()
        } else {
            loadingTasks[modelName] = rec
        }
    }

    private func commitLoadedEntry(
        modelName: String,
        loadID: UUID,
        entry: LoadedEntry
    ) async throws -> LoadedEntry {
        guard let rec = loadingTasks[modelName], rec.id == loadID else {
            // Load was superseded or cancelled while finishing; release the container cleanly.
            await entry.batchEngine.shutdown()
            try? await entry.container.unload()
            throw CancellationError()
        }
        loadingTasks.removeValue(forKey: modelName)
        loaded[modelName] = entry
        currentModelName = modelName
        trexLog.info(
            "Loaded TREX model=\(modelName, privacy: .public) residentBytes=\(entry.info.residentWeightBytes, privacy: .public)"
        )
        return entry
    }

    private func failLoadingTask(modelName: String, loadID: UUID) {
        if loadingTasks[modelName]?.id == loadID {
            loadingTasks.removeValue(forKey: modelName)
        }
    }

    public func loadingModelNames() async -> [String] {
        loadingTasks.keys.sorted()
    }

    // MARK: - LocalTextBackend: Generate

    func generate(
        _ request: LocalGenerationRequest
    ) async throws -> ModelRuntimeEventStream {
        try Task.checkCancellation()

        let loadRequest = LocalModelLoadRequest(
            modelId: request.modelId,
            modelName: request.modelName,
            directory: request.directory,
            prefixCache: request.prefixCache,
            maxBatchSize: request.maxBatchSize,
            speculationEnabled: request.speculationEnabled,
            interactive: request.interactive,
            suppressProgressUI: request.suppressProgressUI,
            loadSignature: LocalRuntimeBackendStore.shared.settings().trexLoadSignature
        )
        let entry = try await ensureLoaded(
            loadRequest,
            keepCacheInRAMOverride: request.keepCacheInRAM,
            onProgress: nil
        )
        await ModelLease.shared.acquire(request.modelName)

        let params = Self.makeGenerateParameters(from: request)
        let rawPrompt = request.rawPrompt
        let preparedInput: TrexLM.LMInput?
        let earlyPromptTokenCount: Int?
        do {
            if let rawPrompt {
                preparedInput = nil
                earlyPromptTokenCount = try? await entry.container.perform { ctx in
                    try ctx.tokenizer.encodeThrowing(text: rawPrompt, addSpecialTokens: true).count
                }
            } else {
                let userInput = try await Self.makeUserInput(from: request)
                preparedInput = try await entry.container.perform { ctx in
                    try await ctx.processor.prepare(input: userInput)
                }
                // `TrexInputProcessor.prepare(input:)` renders with empty
                // `GenerateParameters()`, omitting `thinking` and
                // `reasoningEffort`. Re-tokenize via `StandaloneTokenizer`
                // (`chatRequest(userInput, params)`) so early `inputTokenCount`
                // (used by `AnthropicSSEResponseWriter` `message_start`) matches
                // the exact prefill token count.
                if params.thinking != nil || params.reasoningEffort != nil,
                    let standalone = try? await loadStandaloneTokenizer(
                        modelName: request.modelName,
                        directory: request.directory
                    )
                {
                    let accurateCount = await Task.detached(priority: .userInitiated) {
                        try? standalone.chatPromptTokens(for: userInput, parameters: params).count
                    }.value
                    earlyPromptTokenCount = accurateCount ?? preparedInput?.promptTokenCount
                } else {
                    earlyPromptTokenCount = preparedInput?.promptTokenCount
                }
            }
        } catch {
            await ModelLease.shared.release(request.modelName)
            throw error
        }

        let (stream, continuation) = AsyncThrowingStream<ModelRuntimeEvent, Error>.makeStream()
        let genID = UUID()
        let modelName = request.modelName
        let suppressProgressUI = request.suppressProgressUI
        let requestedBudget = request.thinkingBudget
        let volumeKind = HandledGPUFailureReport.volumeKind(of: request.directory)
        let decodePath = entry.lastSpeculationSummary ?? (entry.speculationEnabled ? "trex:spec" : "trex:ar")

        let producerTask = Task<Void, Never> {
            var acquiredGate = false
            do {
                try await MetalGate.shared.enterGeneration(model: modelName)
                acquiredGate = true

                if let promptCount = earlyPromptTokenCount, promptCount >= 0 {
                    continuation.yield(.inputTokenCount(promptCount))
                }

                let upstream: AsyncStream<TrexLM.Generation>
                if let rawPrompt {
                    upstream = await entry.batchEngine.generate(prompt: rawPrompt, parameters: params)
                } else if let preparedInput {
                    upstream = await entry.batchEngine.generate(input: preparedInput, parameters: params)
                } else {
                    throw TrexError.InvalidArgument(
                        message: "Neither messages nor rawPrompt provided",
                        parameter: "messages",
                        remedy: "Provide chat messages or a raw prompt."
                    )
                }

                var firstOutputSeen = false
                var lastStage: String?
                var lastCompleted: Int?
                var lastTotal: Int?
                var restoredTokens: Int?
                var restoreDetail: String?
                var observedPromptTokens: Int = earlyPromptTokenCount ?? 0

                for await event in upstream {
                    if Task.isCancelled {
                        throw CancellationError()
                    }
                    if case .prefillProgress(let p) = event {
                        lastStage = p.stage.rawValue
                        lastCompleted = p.completedUnitCount
                        lastTotal = p.totalUnitCount
                        if p.stage == .cacheRestore {
                            restoredTokens = max(restoredTokens ?? 0, p.completedUnitCount)
                            restoreDetail = p.detail
                        }
                    }
                    let failureCtx = HandledGPUFailureContext(
                        decodePath: decodePath,
                        lastPrefillStage: lastStage,
                        prefillCompletedUnits: lastCompleted,
                        prefillTotalUnits: lastTotal,
                        restoredTokens: restoredTokens,
                        restoreDetail: restoreDetail,
                        modelVolumeKind: volumeKind,
                        promptTokens: earlyPromptTokenCount
                    )
                    let mapped = try Self.mapGenerationEvent(
                        event,
                        requestedThinkingBudget: requestedBudget,
                        modelName: modelName,
                        failureContext: failureCtx
                    )
                    for outEvent in mapped {
                        switch outEvent {
                        case .inputTokenCount(let count):
                            if count > 0 { observedPromptTokens = count }
                        case .prefillProgress(let state):
                            if !suppressProgressUI {
                                InferenceProgressManager.shared.prefillDidUpdateAsync(state)
                            } else {
                                WarmupProgressHub.shared.prefillDidUpdate(model: modelName, state: state)
                            }
                        case .tokens, .reasoning, .toolInvocation, .toolCallProgress:
                            if !firstOutputSeen {
                                firstOutputSeen = true
                                if !suppressProgressUI {
                                    InferenceProgressManager.shared.prefillDidFinishAsync()
                                } else {
                                    WarmupProgressHub.shared.finish(model: modelName)
                                }
                            }
                        case .cachedInputTokenCount(let cached):
                            self.recordRestoredTokens(UInt64(max(0, cached)), for: modelName)
                            restoredTokens = max(restoredTokens ?? 0, cached)
                        case .completionMetadata(let meta):
                            if meta.cacheBytesWritten > 0 {
                                self.recordDiskStore(for: modelName)
                            }
                            if let tier = meta.cacheTier, restoreDetail == nil {
                                restoreDetail = tier
                            }
                            if let receipt = meta.receiptJSON,
                                let summary = Self.extractSpeculationSummary(fromReceiptJSON: receipt)
                            {
                                self.recordSpeculationSummary(summary, for: modelName)
                            }
                        case .completionInfo(let tokenCount, let tokensPerSecond, _, _, _, let mtp):
                            ModelThroughputLedger.record(
                                model: modelName,
                                tokensPerSecond: tokensPerSecond,
                                tokens: tokenCount
                            )
                            if let proposer = mtp?.adaptiveFallbackReason, !proposer.isEmpty {
                                self.recordSpeculationSummary(proposer, for: modelName)
                            }
                            self.recordLastCacheRestore(
                                CacheRestoreSummary(
                                    modelName: modelName,
                                    restoredTokens: restoredTokens ?? 0,
                                    promptTokens: observedPromptTokens,
                                    detail: (restoredTokens ?? 0) > 0 ? restoreDetail : nil
                                )
                            )
                        default:
                            break
                        }
                        continuation.yield(outEvent)
                    }
                }
                continuation.finish()
            } catch is CancellationError {
                continuation.finish(throwing: CancellationError())
            } catch {
                continuation.finish(throwing: error)
            }

            if acquiredGate {
                await MetalGate.shared.exitGeneration(model: modelName)
            }
            await ModelLease.shared.release(modelName)
            self.clearActiveGeneration(modelName: modelName, id: genID)
            if !suppressProgressUI {
                InferenceProgressManager.shared.prefillDidFinishAsync()
            } else {
                WarmupProgressHub.shared.finish(model: modelName)
            }
        }

        activeGenerationTasks[modelName, default: [:]][genID] = producerTask
        continuation.onTermination = { @Sendable termination in
            if case .cancelled = termination {
                producerTask.cancel()
            }
        }

        return ModelRuntimeEventStream(
            events: stream,
            waitForProducerDrain: {
                await withTaskCancellationHandler {
                    await producerTask.value
                } onCancel: {
                    producerTask.cancel()
                }
            }
        )
    }

    // MARK: - Probes

    public func probeNextToken(
        _ request: LocalNextTokenProbeRequest
    ) async throws -> LocalNextTokenProbeResult {
        let entry = try await resolveEntryForProbe(
            modelName: request.modelName,
            directory: request.directory
        )
        let trexMessages: [TrexMessage]? =
            request.rawPrompt == nil
            ? try await makeRawTrexMessages(from: request.messages)
            : nil
        let toolsJSON = try encodeOptionalJSON(request.tools?.map { $0.mapValues(\.chatTemplateValue) })
        let templateFields = try Self.extractProbeTemplateFields(
            from: request.templateContext,
            explicitThinking: request.thinking,
            explicitReasoningEffort: request.reasoningEffort
        )
        let mappedClasses: [TrexTokenClass] = request.classes.map { cls in
            switch cls {
            case .toolCallStart: return .toolCallStart
            case .reasoningStart: return .reasoningStart
            case .endOfTurn: return .endOfTurn
            case .tokens(let ids): return .tokens(ids: ids.map { UInt32(clamping: max(0, $0)) })
            }
        }
        let probeReq = TrexNextTokenProbeRequest(
            messages: trexMessages,
            prompt: request.rawPrompt,
            toolsJson: toolsJSON,
            toolChoiceJson: templateFields.toolChoiceJSON,
            thinking: templateFields.thinking,
            reasoningEffort: templateFields.reasoningEffort,
            templateKwargsJson: templateFields.templateKwargsJSON,
            topK: UInt32(clamping: max(1, request.topK)),
            classes: mappedClasses,
            warmPrefix: request.warmPrefix,
            rejectActiveReasoning: request.rejectActiveReasoning
        )
        let response = try await entry.container.probeNextToken(probeReq)
        let mappedMasses: [LocalTokenClassMass] = response.classLogprob.map { mass in
            let localCls: LocalProbeTokenClass = switch mass.class {
            case .toolCallStart: .toolCallStart
            case .reasoningStart: .reasoningStart
            case .endOfTurn: .endOfTurn
            case .tokens(let ids): .tokens(ids.map { Int($0) })
            }
            return LocalTokenClassMass(
                tokenClass: localCls,
                logProb: mass.logprob,
                prob: mass.prob,
                tokenIds: mass.tokenIds.map { Int($0) }
            )
        }
        return LocalNextTokenProbeResult(
            promptTokenCount: Int(clamping: response.promptTokens),
            topTokens: response.top.map { item in
                LocalTokenLogProb(
                    tokenId: Int(item.tokenId ?? 0),
                    token: item.token,
                    logProb: item.logprob
                )
            },
            classLogprobs: mappedMasses,
            reasoningOpen: response.reasoningOpen,
            restoredTokenCount: Int(clamping: response.restoredTokens)
        )
    }

    public func probeChoice(
        _ request: LocalChoiceProbeRequest
    ) async throws -> LocalChoiceProbeResult {
        let entry = try await resolveEntryForProbe(
            modelName: request.modelName,
            directory: request.directory
        )
        let trexMessages: [TrexMessage]? =
            request.rawPrompt == nil
            ? try await makeRawTrexMessages(from: request.messages)
            : nil
        let toolsJSON = try encodeOptionalJSON(request.tools?.map { $0.mapValues(\.chatTemplateValue) })
        let templateFields = try Self.extractProbeTemplateFields(
            from: request.templateContext,
            explicitThinking: request.thinking,
            explicitReasoningEffort: request.reasoningEffort
        )
        let slot: TrexChoiceSlot
        if let tool = request.slotTool, !tool.isEmpty,
            let argument = request.slotArgument, !argument.isEmpty
        {
            slot = .toolArgument(tool: tool, argument: argument)
        } else {
            slot = .continuation
        }
        let probeReq = TrexChoiceProbeRequest(
            messages: trexMessages,
            prompt: request.rawPrompt,
            toolsJson: toolsJSON,
            toolChoiceJson: templateFields.toolChoiceJSON,
            thinking: templateFields.thinking,
            reasoningEffort: templateFields.reasoningEffort,
            templateKwargsJson: templateFields.templateKwargsJSON,
            candidates: request.choices,
            slot: slot,
            warmPrefix: request.warmPrefix,
            maxForwardSteps: request.maxForwardSteps.map { UInt32(clamping: $0) }
        )
        let response = try await entry.container.probeChoice(probeReq)
        let scores = response.candidates.map { candidate in
            LocalChoiceScore(
                choice: candidate.candidate,
                logProb: Float(candidate.rawLogprob),
                tokenCount: candidate.tokenIds.count
            )
        }
        let bestIndex: Int? = response.candidates.enumerated().max { lhs, rhs in
            lhs.element.prob < rhs.element.prob
        }?.offset
        return LocalChoiceProbeResult(
            promptTokenCount: Int(clamping: response.promptTokens),
            scores: scores,
            bestIndex: bestIndex
        )
    }

    // MARK: - Tokenization & Chat Templates (Resident OR Standalone CPU)

    public func tokenize(
        modelName: String,
        text: String,
        addSpecialTokens: Bool
    ) async throws -> [Int] {
        if let entry = matchingEntry(for: modelName) {
            return try await entry.container.perform { ctx in
                try ctx.tokenizer.encodeThrowing(text: text, addSpecialTokens: addSpecialTokens)
            }
        }
        let tokenizer = try await loadStandaloneTokenizer(modelName: modelName, directory: nil)
        return try tokenizer.encode(text, addSpecialTokens: addSpecialTokens)
    }

    public func applyChatTemplate(_ request: LocalChatTemplateRequest) async throws -> String {
        let userInput = try await Self.makeUserInput(
            from: LocalGenerationRequest(
                modelId: request.modelName,
                modelName: request.modelName,
                directory: request.directory ?? URL(fileURLWithPath: "/"),
                messages: request.messages,
                tools: request.tools,
                templateContext: request.templateContext
            )
        )
        if request.addGenerationPrompt, let entry = matchingEntry(for: request.modelName) {
            return try await entry.container.perform { ctx in
                try ctx.tokenizer.renderedPrompt(for: userInput)
            }
        }
        let tokenizer = try await loadStandaloneTokenizer(
            modelName: request.modelName,
            directory: request.directory
        )
        return try tokenizer.applyChatTemplate(
            for: userInput,
            parameters: TrexLM.GenerateParameters(),
            addGenerationPrompt: request.addGenerationPrompt
        )
    }

    private func loadStandaloneTokenizer(
        modelName: String,
        directory: URL?
    ) async throws -> TrexLM.StandaloneTokenizer {
        let resolvedDir: URL
        if let directory {
            resolvedDir = directory.standardizedFileURL
        } else if let found = ModelManager.findInstalledMLXModel(named: modelName) {
            resolvedDir = found.localDirectory.standardizedFileURL
        } else if let ext = ExternalModelLocator.path(forId: modelName) {
            resolvedDir = ext.standardizedFileURL
        } else {
            throw TrexError.NotFound(
                message: "Model directory not found for tokenizer: \(modelName)",
                parameter: "model",
                remedy: "Verify that the model is installed locally."
            )
        }
        let key = resolvedDir.path
        if let cached = standaloneTokenizers[key] {
            return cached
        }
        let tokenizer = try await TrexLM.StandaloneTokenizer.load(from: resolvedDir)
        standaloneTokenizers[key] = tokenizer
        return tokenizer
    }

    // MARK: - Telemetry, Cache, Concurrency & Speculation Controls

    public func cacheUsage(modelName: String?) async -> LocalPrefixCacheUsage {
        let targets = targetEntries(for: modelName)
        var aggregate = LocalPrefixCacheUsage()
        var totalRamBudget: UInt64 = 0
        var hasRamBudget = false
        var maxDiskBudget: UInt64 = 0
        var hasDiskBudget = false

        for entry in targets {
            aggregate.restoredTokenCount &+= entry.restoredTokenCount
            guard let usage = try? await entry.container.cacheUsage() else { continue }
            aggregate.ramBytes &+= usage.ramBytes
            aggregate.ramEntryCount += Int(clamping: usage.ramEntries)
            if usage.ramBudgetBytes > 0 {
                totalRamBudget &+= usage.ramBudgetBytes
                hasRamBudget = true
            }
            aggregate.hitCount &+=
                usage.hitsVram &+ usage.hitsRam &+ usage.hitsPending &+ usage.hitsSsd
            aggregate.missCount &+= usage.misses
            if let ssd = usage.ssd {
                aggregate.diskBytes = max(aggregate.diskBytes, ssd.usedBytes)
                aggregate.diskEntryCount += Int(clamping: ssd.scopeEntries)
                if ssd.quotaBytes > 0 {
                    maxDiskBudget = max(maxDiskBudget, ssd.quotaBytes)
                    hasDiskBudget = true
                }
                if aggregate.diskDirectory == nil, !ssd.directory.isEmpty {
                    aggregate.diskDirectory = URL(fileURLWithPath: ssd.directory)
                }
            }
        }
        if hasRamBudget { aggregate.ramBudgetBytes = totalRamBudget }
        if hasDiskBudget { aggregate.diskBudgetBytes = maxDiskBudget }
        return aggregate
    }

    public func memoryTelemetry(modelName: String?) async -> LocalMemoryTelemetry {
        let targets = targetEntries(for: modelName)
        var result = LocalMemoryTelemetry()
        for entry in targets {
            let mem = try? await entry.container.memoryTelemetry()
            let usage = try? await entry.container.cacheUsage()
            let combined = Self.combineMemoryTelemetry(
                mem: mem,
                usage: usage,
                fallbackResidentWeightBytes: entry.info.residentWeightBytes,
                ssdStreamedBytes: entry.info.ssdResidentBytes
            )
            result.activeGPUBytes &+= combined.activeGPUBytes
            result.cachePoolBytes &+= combined.cachePoolBytes
            result.peakGPUBytes = max(result.peakGPUBytes, combined.peakGPUBytes)
            result.residentWeightBytes &+= combined.residentWeightBytes
            result.kvCacheRAMBytes &+= combined.kvCacheRAMBytes
            result.kvCacheDiskBytes = max(result.kvCacheDiskBytes, combined.kvCacheDiskBytes)
            result.ssdStreamedBytes &+= combined.ssdStreamedBytes
        }
        return result
    }

    public func cacheTopology(modelName: String) async -> LocalCacheTopologySnapshot? {
        guard let entry = matchingEntry(for: modelName),
            let topo = try? await entry.container.cacheTopology()
        else { return nil }
        let bits = Self.kvBits(from: topo.effectiveKvQuant)
        let summary =
            "layers=\(topo.layerCount) kv=\(topo.kvLayerCount) swa=\(topo.slidingWindowLayerCount) recurrent=\(topo.recurrentLayerCount) quant=\(topo.effectiveKvQuant)"
        return LocalCacheTopologySnapshot(
            modelName: entry.modelName,
            layerCount: Int(topo.layerCount),
            kvLayerCount: Int(topo.kvLayerCount),
            recurrentLayerCount: Int(topo.recurrentLayerCount),
            slidingWindowLayerCount: Int(topo.slidingWindowLayerCount),
            kvQuantizationBits: bits,
            supportsExactDiskRestore: topo.kvLayerCount > 0,
            summary: summary
        )
    }

    public func clearPrefixCache(
        modelName: String?,
        scope: LocalPrefixCacheClearScope
    ) async throws {
        let targets = targetEntries(for: modelName)
        switch scope {
        case .ramOnly:
            for entry in targets {
                _ = try await entry.container.evictRamForPressure()
            }
        case .diskOnly:
            var roots = Set<URL>()
            let cacheSettings = ServerRuntimeSettingsStore.snapshot().cache
            roots.insert(ModelRuntime.diskCacheDirectoryForDisplay(for: cacheSettings).standardizedFileURL)
            for entry in targets {
                if let dir = entry.loadConfiguration.prefixCache?.directory {
                    let parent =
                        dir.lastPathComponent == Self.trexPrefixSubdirectoryName
                        ? dir.deletingLastPathComponent()
                        : dir
                    roots.insert(parent.standardizedFileURL)
                }
                if entry.loadConfiguration.prefixCache?.policy == .ssd {
                    try await entry.container.clearPrefixCache()
                }
            }
            for root in roots {
                let (_, staged) = SafeDiskCachePurge.stageClearTrexPrefixCache(in: root)
                SafeDiskCachePurge.unlinkStaged(staged)
            }
        case .all:
            var roots = Set<URL>()
            let cacheSettings = ServerRuntimeSettingsStore.snapshot().cache
            roots.insert(ModelRuntime.diskCacheDirectoryForDisplay(for: cacheSettings).standardizedFileURL)
            for entry in targets {
                if let dir = entry.loadConfiguration.prefixCache?.directory {
                    let parent =
                        dir.lastPathComponent == Self.trexPrefixSubdirectoryName
                        ? dir.deletingLastPathComponent()
                        : dir
                    roots.insert(parent.standardizedFileURL)
                }
                try await entry.container.clearPrefixCache()
            }
            for root in roots {
                let (_, staged) = SafeDiskCachePurge.stageClearTrexPrefixCache(in: root)
                SafeDiskCachePurge.unlinkStaged(staged)
            }
        }
    }

    @discardableResult
    public func evictRamForPressure(targetFreeBytes: UInt64?) async -> UInt64 {
        _ = targetFreeBytes
        var reclaimed: UInt64 = 0
        for entry in loaded.values {
            if let freed = try? await entry.container.evictRamForPressure() {
                reclaimed &+= freed
            }
        }
        return reclaimed
    }

    public func setProtectedChains(_ chainIds: Set<String>) async {
        protectedChains = chainIds
        let sorted = Array(chainIds).sorted()
        for entry in loaded.values {
            try? await entry.container.setProtectedChains(sorted)
        }
    }

    public func updateDiskQuota(budgetBytes: UInt64, directory: URL?) async {
        _ = directory
        let ssdMiB = max(1, budgetBytes / 1_048_576)
        for entry in loaded.values {
            try? await entry.container.updateDiskQuota(ssdMiB: ssdMiB, ssdMaxPct: nil)
        }
    }

    /// Hot-updates disk quota using explicit MiB or volume percentage.
    public func updateDiskQuota(ssdMiB: UInt64?, ssdMaxPct: Float?, directory: URL? = nil) async {
        _ = directory
        for entry in loaded.values {
            try? await entry.container.updateDiskQuota(ssdMiB: ssdMiB, ssdMaxPct: ssdMaxPct)
        }
    }

    public func updateMaxBatchSize(_ maxBatchSize: Int, modelName: String?) async {
        let clamped = min(max(1, maxBatchSize), 32)
        for key in targetKeys(for: modelName) {
            guard var entry = loaded[key] else { continue }
            try? await entry.batchEngine.updateMaxBatchSize(clamped)
            entry.maxBatchSize = clamped
            loaded[key] = entry
        }
    }

    public func batchCapacitySnapshot(modelName: String) async -> LocalBatchCapacitySnapshot? {
        guard let entry = matchingEntry(for: modelName) else { return nil }
        let snap = await entry.batchEngine.capacitySnapshot
        return LocalBatchCapacitySnapshot(
            modelName: entry.modelName,
            requestedMaximum: snap.requestedMaximum,
            architectureMaximum: snap.architectureMaximum,
            configuredMaximum: snap.configuredMaximum,
            activeCount: snap.activeCount,
            pendingCount: snap.pendingCount,
            nominalAvailableCount: snap.nominalAvailableCount,
            activeHighWatermark: snap.activeCountHighWatermark,
            isAcceptingRequests: snap.isAcceptingRequests,
            isShutdown: snap.isShutdown
        )
    }

    func diagnosticsSnapshot() async -> BatchDiagnosticsSnapshot? {
        guard !loaded.isEmpty || hasRetiredCounters else { return nil }
        var pending = 0
        var active = 0
        var highWatermark = 0
        var configuredCapacity = 0
        var nominalAvailableCapacity = 0
        var capacityRows: [String] = []
        var accepting = !loaded.isEmpty
        var cacheEnabled = 0
        var hybrid = 0
        var prefixHits = 0
        var prefixMisses = 0
        var pagedEvictions = 0
        var diskL2Hits = 0
        var diskL2Misses = 0
        var diskL2Stores = 0
        var diskL2PayloadBytes = 0
        var diskL2MaxBytes = 0
        var diskL2Evictions = 0
        var diskL2EvictedBytes = 0
        var diskL2FailedIndexWrites = 0
        var ssmHits = 0
        var ssmMisses = 0
        var nativeMTPCount = 0

        for entry in loaded.values {
            let cap = await entry.batchEngine.capacitySnapshot
            pending += cap.pendingCount
            active += cap.activeCount
            highWatermark = max(highWatermark, cap.activeCountHighWatermark)
            configuredCapacity += cap.configuredMaximum
            nominalAvailableCapacity += cap.nominalAvailableCount
            capacityRows.append("\(entry.modelName): \(cap.configuredMaximum)")
            if !cap.isAcceptingRequests { accepting = false }
            if entry.speculationEnabled { nativeMTPCount += 1 }

            let topo = try? await entry.container.cacheTopology()
            let isHybrid = (topo?.recurrentLayerCount ?? 0) > 0
            if isHybrid { hybrid += 1 }

            if let usage = try? await entry.container.cacheUsage() {
                cacheEnabled += 1
                let totalHits = Int(clamping: usage.hitsVram &+ usage.hitsRam &+ usage.hitsPending &+ usage.hitsSsd)
                let misses = Int(clamping: usage.misses)
                prefixHits += totalHits
                prefixMisses += misses
                pagedEvictions += Int(clamping: usage.ramEvictions)
                diskL2Hits += Int(clamping: usage.hitsSsd)
                if usage.ssd != nil {
                    diskL2Misses += misses
                }
                let observedDiskEntries =
                    (usage.ssd?.scopeEntries ?? 0) &+ usage.pendingEntries &+ usage.evictedEntries
                let deltaDiskWrites =
                    observedDiskEntries > entry.initialDiskEntries
                    ? observedDiskEntries - entry.initialDiskEntries
                    : 0
                diskL2Stores += Int(clamping: max(entry.diskStoreCount, deltaDiskWrites))
                if let ssd = usage.ssd {
                    diskL2PayloadBytes = max(diskL2PayloadBytes, Int(clamping: ssd.usedBytes))
                    diskL2MaxBytes = max(diskL2MaxBytes, Int(clamping: ssd.quotaBytes))
                }
                diskL2Evictions += Int(clamping: usage.evictedEntries)
                diskL2EvictedBytes += Int(clamping: usage.evictedBytes)
                diskL2FailedIndexWrites += Int(clamping: usage.writeFailures)
                if isHybrid {
                    ssmHits += totalHits
                    ssmMisses += misses
                }
            }
        }

        let live = BatchDiagnosticsSnapshot(
            pendingCount: pending,
            activeCount: active,
            activeHighWatermark: highWatermark,
            configuredEngineCapacity: configuredCapacity,
            nominalAvailableCapacity: nominalAvailableCapacity,
            engineCapacitySummary: capacityRows.sorted().joined(separator: ", "),
            decodeSplitCount: 0,
            turboQuantCompressions: 0,
            isAcceptingRequests: accepting,
            loadedModelCount: loaded.count,
            nativeMTPModelCount: nativeMTPCount,
            nativeMTPDepthSummary: nil,
            cacheEnabledModelCount: cacheEnabled,
            hybridModelCount: hybrid,
            pagedIncompatibleModelCount: 0,
            prefixHits: prefixHits,
            prefixMisses: prefixMisses,
            pagedEvictions: pagedEvictions,
            diskL2Hits: diskL2Hits,
            diskL2Misses: diskL2Misses,
            diskL2Stores: diskL2Stores,
            ssmCompanionHits: ssmHits,
            ssmCompanionMisses: ssmMisses,
            ssmCompanionReDerives: 0,
            diskL2PayloadBytes: diskL2PayloadBytes,
            diskL2MaxBytes: diskL2MaxBytes,
            diskL2Evictions: diskL2Evictions,
            diskL2EvictedBytes: diskL2EvictedBytes,
            diskL2QuotaPasses: 0,
            diskL2LastQuotaPassMs: 0,
            diskL2FailedIndexWrites: diskL2FailedIndexWrites,
            diskL2PressureEventSeq: 0,
            diskL2PressureKind: nil,
            diskL2PressureChainId: nil,
            lastCacheRestore: lastCacheRestore
        )
        return retiredCounters.mergingCounters(into: live)
    }

    public func setSpeculationEnabled(_ enabled: Bool, modelName: String?) async {
        for key in targetKeys(for: modelName) {
            guard var entry = loaded[key] else { continue }
            try? await entry.container.setSpeculationEnabled(enabled)
            entry.speculationEnabled = enabled
            loaded[key] = entry
        }
    }

    func modelsRequiringReloadForSpeculativeChange(
        speculationEnabled: Bool,
        draftPath: String?,
        specDepth: Int?
    ) async -> [String] {
        let normalizedDraft = Self.nonEmptyTrimmed(draftPath)
        var toReload: [String] = []
        for (key, var entry) in loaded {
            let canKeep = Self.canReuseLoadedEntry(
                loadedSignature: entry.loadSignature,
                loadedDirectory: entry.directory,
                hadDraftHeadLoaded: entry.hadDraftHeadLoaded,
                loadedSpecDraftPath: entry.loadedSpecDraftPath,
                loadedSpecDepth: entry.loadedSpecDepth,
                nextSignature: entry.loadSignature,
                nextDirectory: entry.directory,
                wantSpeculation: speculationEnabled,
                requestedDraftPath: speculationEnabled ? normalizedDraft : nil,
                requestedSpecDepth: speculationEnabled ? specDepth : nil
            )
            if canKeep {
                if entry.speculationEnabled != speculationEnabled {
                    try? await entry.container.setSpeculationEnabled(speculationEnabled)
                    entry.speculationEnabled = speculationEnabled
                    loaded[key] = entry
                }
            } else {
                toReload.append(key)
            }
        }
        // Cancel any in-flight loads whose speculation target changed.
        for (key, rec) in loadingTasks {
            if rec.wantSpeculation != speculationEnabled
                || rec.requestedDraftPath != (speculationEnabled ? normalizedDraft : nil)
                || rec.requestedSpecDepth != (speculationEnabled ? specDepth : nil)
            {
                loadingTasks.removeValue(forKey: key)
                rec.task.cancel()
            }
        }
        return toReload.sorted()
    }

    func modelsRequiringReloadForBackendSettingsChange(
        backendSettings: LocalRuntimeBackendSettings,
        speculationEnabled: Bool,
        draftPath: String?,
        specDepth: Int?
    ) async -> [String] {
        let targetWeightSig = backendSettings.trexWeightLoadSignature
        let normalizedDraft = Self.nonEmptyTrimmed(draftPath)
        var toReload: [String] = []
        for (key, var entry) in loaded {
            if entry.backendWeightSignature != targetWeightSig {
                toReload.append(key)
                continue
            }
            let canKeep = Self.canReuseLoadedEntry(
                loadedSignature: entry.loadSignature,
                loadedDirectory: entry.directory,
                hadDraftHeadLoaded: entry.hadDraftHeadLoaded,
                loadedSpecDraftPath: entry.loadedSpecDraftPath,
                loadedSpecDepth: entry.loadedSpecDepth,
                nextSignature: entry.loadSignature,
                nextDirectory: entry.directory,
                wantSpeculation: speculationEnabled,
                requestedDraftPath: speculationEnabled ? normalizedDraft : nil,
                requestedSpecDepth: speculationEnabled ? specDepth : nil
            )
            if canKeep {
                if entry.speculationEnabled != speculationEnabled {
                    try? await entry.container.setSpeculationEnabled(speculationEnabled)
                    entry.speculationEnabled = speculationEnabled
                    loaded[key] = entry
                }
            } else {
                toReload.append(key)
            }
        }
        return toReload.sorted()
    }

    public func cancel(modelName: String?) async {
        if let modelName {
            if let loadKey = matchingLoadingKey(for: modelName),
                let rec = loadingTasks.removeValue(forKey: loadKey)
            {
                rec.task.cancel()
            }
            if let key = matchingKey(for: modelName) {
                let tasks = activeGenerationTasks.removeValue(forKey: key)?.values ?? [:].values
                for task in tasks { task.cancel() }
                if let entry = loaded[key] {
                    await entry.batchEngine.cancelActiveSoloGenerationAndWait()
                }
            }
            return
        }
        let allLoading = Array(loadingTasks.values)
        loadingTasks.removeAll()
        for rec in allLoading { rec.task.cancel() }
        let allTasks = activeGenerationTasks.values.flatMap(\.values)
        activeGenerationTasks.removeAll()
        for task in allTasks { task.cancel() }
        for entry in loaded.values {
            await entry.batchEngine.cancelActiveSoloGenerationAndWait()
        }
    }

    @discardableResult
    public func unload(modelName: String) async -> Bool {
        if let loadKey = matchingLoadingKey(for: modelName),
            let rec = loadingTasks.removeValue(forKey: loadKey)
        {
            rec.task.cancel()
        }
        guard let key = matchingKey(for: modelName) else {
            return false
        }
        let tasks = activeGenerationTasks.removeValue(forKey: key)?.values ?? [:].values
        for task in tasks { task.cancel() }
        _ = await ModelLease.shared.waitForZero(key, timeoutSeconds: 5.0)
        guard let entry = loaded.removeValue(forKey: key) else { return false }
        if currentModelName == key { currentModelName = nil }
        // Capture final monotonic counters before teardown so CacheProof &
        // diagnostics retain deltas across reloads (`reloadModelOnNewSession`).
        await retireCounters(for: entry)
        await MetalGate.shared.enterModelTeardown(model: key)
        await entry.batchEngine.shutdown()
        try? await entry.container.unload()
        await MetalGate.shared.exitModelTeardown(model: key)
        trexLog.info("Unloaded TREX model=\(key, privacy: .public)")
        return true
    }

    public func unloadAll() async {
        let loading = Array(loadingTasks.values)
        loadingTasks.removeAll()
        for rec in loading { rec.task.cancel() }

        let keys = Array(loaded.keys)
        for key in keys {
            _ = await unload(modelName: key)
        }
        standaloneTokenizers.removeAll()
        currentModelName = nil
    }

    public func residentModelNames() async -> [String] {
        loaded.keys.sorted()
    }

    public func shutdown() async {
        await cancel(modelName: nil)
        await unloadAll()
    }

    // MARK: - Runtime Diagnostics Bridge

    /// Builds `ModelRuntime.ModelCacheSummary` rows for resident TREX models so
    /// `/health`, `/admin/cache-stats`, and UI status surfaces display them
    /// alongside vMLX models.
    func runtimeCacheSummaries() async -> [ModelRuntime.ModelCacheSummary] {
        var summaries: [ModelRuntime.ModelCacheSummary] = []
        let currentCacheSettings = ServerRuntimeSettingsStore.snapshot().cache
        for entry in loaded.values {
            let prefix = entry.loadConfiguration.prefixCache
            let ramEnabled = prefix?.policy == .ram || prefix?.policy == .ramThenSsd
            let ssdEnabled = prefix?.policy == .ssd || prefix?.policy == .ramThenSsd
            let liveTelemetry = try? await entry.container.memoryTelemetry()
            let residentBytes = Self.computeResidentWeightBytes(
                telemetry: liveTelemetry,
                fallbackGPUWeightBytes: entry.info.residentWeightBytes
            )
            let usage = try? await entry.container.cacheUsage()
            let topo = try? await entry.container.cacheTopology()
            let mappedTopology = topo.map(Self.mapCacheTopology)
            let cacheDiskDirectory: URL? = {
                if let ssdDir = usage?.ssd?.directory, !ssdDir.isEmpty {
                    return URL(fileURLWithPath: ssdDir)
                }
                return prefix?.directory
            }()
            let diskMaxGB: Double = {
                if let quotaBytes = usage?.ssd?.quotaBytes, quotaBytes > 0 {
                    return Double(quotaBytes) / 1_073_741_824.0
                }
                if let ssdMiB = prefix?.ssdMiB, ssdMiB > 0 {
                    return Double(ssdMiB) / 1024.0
                }
                if ssdEnabled, let dir = cacheDiskDirectory {
                    let root =
                        dir.lastPathComponent == Self.trexPrefixSubdirectoryName
                        ? dir.deletingLastPathComponent()
                        : dir
                    let cap = ModelRuntime.diskCacheCap(for: currentCacheSettings, directory: root)
                    if cap.capBytes > 0 {
                        return cap.capGB
                    }
                }
                return 0
            }()
            let policy = ModelRuntime.ActiveCachePolicy(
                maxKVSize: entry.loadConfiguration.maxKVSize,
                longPromptMultiplier: 1.0,
                pagedRAMEnabled: ramEnabled,
                diskL2Enabled: ssdEnabled,
                diskL2MaxGB: diskMaxGB
            )
            let ramStats: ModelRuntime.ResidentRAMStats? = usage.flatMap { u in
                guard u.ramBudgetBytes > 0 || u.ramBytes > 0 else { return nil }
                return ModelRuntime.ResidentRAMStats(
                    entries: Int(clamping: u.ramEntries),
                    bytes: Int(clamping: u.ramBytes),
                    hits: Int(clamping: u.hitsRam),
                    budgetBytes: Int(clamping: u.ramBudgetBytes)
                )
            }
            let activeSpecSummary: String? = {
                guard entry.speculationEnabled else { return nil }
                if let summary = entry.lastSpeculationSummary?.trimmingCharacters(in: .whitespacesAndNewlines),
                    !summary.isEmpty
                {
                    let lower = summary.lowercased()
                    if lower == "off" || lower == "none" || lower == "disabled" || lower == "ar" || lower == "auto" {
                        return nil
                    }
                    return summary
                }
                if entry.loadedSpecDraftPath != nil {
                    return "trex:dflash2"
                }
                return nil
            }()
            let draftDescription: String = activeSpecSummary ?? "none"
            summaries.append(
                ModelRuntime.ModelCacheSummary(
                    name: entry.modelName,
                    bytes: Int64(clamping: residentBytes),
                    isCurrent: entry.modelName == currentModelName,
                    draftStrategyDescription: draftDescription,
                    nativeMTPDepth: nil,
                    dflash2BlockSize: nil,
                    nativeMTPStatus: activeSpecSummary != nil ? "trex" : "off",
                    nativeMTPReason: nil,
                    cacheStats: nil,
                    cacheTopology: mappedTopology,
                    activeCachePolicy: policy,
                    generationDefaults: LocalGenerationDefaults.defaults(forModelId: entry.modelId),
                    cacheDiskDirectory: cacheDiskDirectory,
                    residentRAMStats: ramStats,
                    engineLabel: "TREX"
                )
            )
        }
        return summaries.sorted { lhs, rhs in
            if lhs.isCurrent != rhs.isCurrent { return lhs.isCurrent }
            return lhs.name < rhs.name
        }
    }

    // MARK: - Private Helpers

    private func matchingKey(for modelName: String) -> String? {
        if loaded[modelName] != nil { return modelName }
        let lower = modelName.lowercased()
        if let direct = loaded.keys.first(where: { $0.lowercased() == lower }) {
            return direct
        }
        let suffix = lower.split(separator: "/").last.map(String.init) ?? lower
        return loaded.first(where: { (_, entry) in
            let entryIdLower = entry.modelId.lowercased()
            let entrySuffix = entryIdLower.split(separator: "/").last.map(String.init) ?? entryIdLower
            return entryIdLower == lower || entrySuffix == suffix
        })?.key
    }

    private func matchingLoadingKey(for modelName: String) -> String? {
        if loadingTasks[modelName] != nil { return modelName }
        let lower = modelName.lowercased()
        return loadingTasks.keys.first { $0.lowercased() == lower }
    }

    private func matchingEntry(for modelName: String) -> LoadedEntry? {
        matchingKey(for: modelName).flatMap { loaded[$0] }
    }

    private func targetKeys(for modelName: String?) -> [String] {
        if let modelName {
            return matchingKey(for: modelName).map { [$0] } ?? []
        }
        return Array(loaded.keys)
    }

    private func targetEntries(for modelName: String?) -> [LoadedEntry] {
        targetKeys(for: modelName).compactMap { loaded[$0] }
    }

    private func resolveEntryForProbe(
        modelName: String,
        directory: URL?
    ) async throws -> LoadedEntry {
        if let existing = matchingEntry(for: modelName) {
            return existing
        }
        let resolvedDir: URL
        if let directory {
            resolvedDir = directory.standardizedFileURL
        } else if let found = ModelManager.findInstalledMLXModel(named: modelName) {
            resolvedDir = found.localDirectory.standardizedFileURL
        } else if let ext = ExternalModelLocator.path(forId: modelName) {
            resolvedDir = ext.standardizedFileURL
        } else {
            throw TrexError.NotFound(
                message: "Model '\(modelName)' is not resident or installed locally",
                parameter: "model",
                remedy: "Load or install the model before probing."
            )
        }
        if let residentByDir = loaded.values.first(where: { $0.directory == resolvedDir }) {
            return residentByDir
        }
        let loadRequest = LocalModelLoadRequest(
            modelId: modelName,
            modelName: modelName,
            directory: resolvedDir
        )
        return try await ensureLoaded(loadRequest, keepCacheInRAMOverride: nil, onProgress: nil)
    }

    private func clearActiveGeneration(modelName: String, id: UUID) {
        activeGenerationTasks[modelName]?.removeValue(forKey: id)
        if activeGenerationTasks[modelName]?.isEmpty == true {
            activeGenerationTasks.removeValue(forKey: modelName)
        }
    }

    private func recordRestoredTokens(_ count: UInt64, for modelName: String) {
        guard let key = matchingKey(for: modelName), var entry = loaded[key] else { return }
        entry.restoredTokenCount &+= count
        loaded[key] = entry
    }

    private func recordDiskStore(for modelName: String) {
        guard let key = matchingKey(for: modelName), var entry = loaded[key] else { return }
        entry.diskStoreCount &+= 1
        loaded[key] = entry
    }

    private func recordSpeculationSummary(_ summary: String, for modelName: String) {
        guard let key = matchingKey(for: modelName), var entry = loaded[key] else { return }
        entry.lastSpeculationSummary = summary
        loaded[key] = entry
    }

    private func recordLastCacheRestore(_ summary: CacheRestoreSummary) {
        lastCacheRestore = summary
    }

    private func retireCounters(for entry: LoadedEntry) async {
        let cap = await entry.batchEngine.capacitySnapshot
        let topo = try? await entry.container.cacheTopology()
        let isHybrid = (topo?.recurrentLayerCount ?? 0) > 0
        let usage = try? await entry.container.cacheUsage()
        let totalHits = usage.map {
            Int(clamping: $0.hitsVram &+ $0.hitsRam &+ $0.hitsPending &+ $0.hitsSsd)
        } ?? 0
        let misses = usage.map { Int(clamping: $0.misses) } ?? 0
        let observedDiskEntries = usage.map {
            ($0.ssd?.scopeEntries ?? 0) &+ $0.pendingEntries &+ $0.evictedEntries
        } ?? 0
        let deltaDiskWrites =
            observedDiskEntries > entry.initialDiskEntries
            ? observedDiskEntries - entry.initialDiskEntries
            : 0
        let stores = Int(clamping: max(entry.diskStoreCount, deltaDiskWrites))
        retiredCounters.absorb(
            ProcessLifetimeBatchCounters(
                activeHighWatermark: cap.activeCountHighWatermark,
                prefixHits: totalHits,
                prefixMisses: misses,
                pagedEvictions: usage.map { Int(clamping: $0.ramEvictions) } ?? 0,
                diskL2Hits: usage.map { Int(clamping: $0.hitsSsd) } ?? 0,
                diskL2Misses: (usage?.ssd != nil ? misses : 0),
                diskL2Stores: stores,
                ssmCompanionHits: isHybrid ? totalHits : 0,
                ssmCompanionMisses: isHybrid ? misses : 0,
                diskL2Evictions: usage.map { Int(clamping: $0.evictedEntries) } ?? 0,
                diskL2EvictedBytes: usage.map { Int(clamping: $0.evictedBytes) } ?? 0,
                diskL2FailedIndexWrites: usage.map { Int(clamping: $0.writeFailures) } ?? 0
            )
        )
        hasRetiredCounters = true
    }

    private func makeRawTrexMessages(from messages: [LocalChatMessage]) async throws -> [TrexMessage] {
        let chatMessages = try await Self.makeTrexChatMessages(from: messages)
        return try chatMessages.enumerated().map { index, msg in
            let role: TrexRole = switch msg.role {
            case .system: .system
            case .developer: .developer
            case .user: .user
            case .assistant: .assistant
            case .tool: .tool
            }
            let toolCalls = try (msg.toolCalls ?? []).enumerated().map { i, call in
                TrexToolCall(
                    id: call.id ?? "call_\(index)_\(i)",
                    name: call.function.name,
                    argumentsJson: try call.function.rawArgumentsJSON
                        ?? String(decoding: JSONEncoder().encode(call.function.arguments), as: UTF8.self)
                )
            }
            let images: [TrexImage] = try msg.images.map { img in
                switch img {
                case .url(let url):
                    return TrexImage(bytes: try Data(contentsOf: url), mimeType: nil)
                case .data(let data, let mime):
                    return TrexImage(bytes: data, mimeType: mime)
                }
            }
            let videos: [TrexVideo] = try msg.videos.map { vid in
                switch vid {
                case .frames(let frames):
                    return TrexVideo(
                        frames: try frames.map { frame in
                            switch frame {
                            case .url(let url): return TrexImage(bytes: try Data(contentsOf: url), mimeType: nil)
                            case .data(let data, let mime): return TrexImage(bytes: data, mimeType: mime)
                            }
                        }
                    )
                case .url(let url):
                    let data = try Data(contentsOf: url)
                    return TrexVideo(frames: [TrexImage(bytes: data, mimeType: nil)])
                }
            }
            let audios: [TrexAudio] = try msg.audios.map { aud in
                switch aud {
                case .url(let url):
                    let ext = url.pathExtension.lowercased()
                    return TrexAudio(bytes: try Data(contentsOf: url), format: ext.isEmpty ? nil : ext)
                case .data(let data, let format):
                    return TrexAudio(bytes: data, format: format)
                case .samples(let samples, let sampleRate):
                    let wav = LocalMediaCodecs.encodePCMToWAV(samples: samples, sampleRate: sampleRate)
                    return TrexAudio(bytes: wav, format: "wav")
                }
            }
            return TrexMessage(
                role: role,
                content: msg.content,
                reasoning: msg.reasoningContent,
                toolCalls: toolCalls,
                toolCallId: msg.toolCallId,
                name: nil,
                images: images,
                audios: audios,
                videos: videos
            )
        }
    }

    private func encodeOptionalJSON(_ object: Any?) throws -> String? {
        try Self.encodeOptionalJSONStatic(object)
    }

    private nonisolated static func encodeOptionalJSONStatic(_ object: Any?) throws -> String? {
        guard let object else { return nil }
        guard JSONSerialization.isValidJSONObject(object) else {
            throw TrexError.InvalidArgument(
                message: "Probe payload is not valid JSON",
                parameter: "probe",
                remedy: "Provide JSON-serializable tools and template kwargs."
            )
        }
        let data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        return String(decoding: data, as: UTF8.self)
    }

    private nonisolated static func nonEmptyTrimmed(_ value: String?) -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private nonisolated static func kvBits(from effectiveKvQuant: String) -> Int? {
        let lower = effectiveKvQuant.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if lower.contains("tq2") || lower == "q2" { return 2 }
        if lower.contains("tq4") || lower == "q4" { return 4 }
        if lower.contains("q8") || lower.contains("fp8") || lower.contains("int8") { return 8 }
        if lower.contains("f16") || lower.contains("bf16") || lower == "native" { return 16 }
        if lower.contains("f32") { return 32 }
        return nil
    }

    nonisolated static func extractSpeculationSummary(fromReceiptJSON json: String) -> String? {
        guard let data = json.data(using: .utf8),
            let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return nil }
        if let spec = root["speculation"] as? String, !spec.isEmpty {
            return spec
        }
        if let specObj = root["speculation"] as? [String: Any] {
            for key in ["effective", "proposer", "mode"] {
                if let val = specObj[key] as? String, !val.isEmpty {
                    return val
                }
            }
        }
        return nil
    }

    /// Computes the weight-level load signature (excluding hot-toggleable
    /// `speculationEnabled` and `specDraftPath`/`specDepth`, which are checked
    /// explicitly by `canReuseLoadedEntry`).
    public nonisolated static func computeLoadSignature(
        directory: URL,
        backendWeightSignature: String,
        prefixCacheSignature: String,
        loadConfiguration: TrexLM.LoadConfiguration
    ) -> String {
        let prefixSig: String
        if let pc = loadConfiguration.prefixCache {
            prefixSig =
                "\(pc.policy):\(pc.directory?.path ?? ""):\(pc.ramMiB ?? 0):\(pc.ssdMiB ?? 0):\(pc.ssdMaxPct ?? 0)"
        } else {
            prefixSig = "none"
        }
        return [
            directory.standardizedFileURL.path,
            backendWeightSignature,
            prefixCacheSignature,
            String(describing: loadConfiguration.memory),
            String(describing: loadConfiguration.ngramTables),
            loadConfiguration.accelerator ?? "",
            String(describing: loadConfiguration.tiedHead),
            loadConfiguration.kvQuant ?? "",
            prefixSig,
            loadConfiguration.maxKVSize.map(String.init) ?? "",
            loadConfiguration.prefillChunk.map(String.init) ?? "",
            String(loadConfiguration.loadVision),
            String(loadConfiguration.loadAudio),
            loadConfiguration.contextLengthCap.map(String.init) ?? "",
        ].joined(separator: "|")
    }
}
#endif
