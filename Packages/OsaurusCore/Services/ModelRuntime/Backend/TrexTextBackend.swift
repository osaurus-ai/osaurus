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
        let loadConfiguration: TrexLM.LoadConfiguration
        var info: LocalLoadedModelInfo
        var maxBatchSize: Int
        var speculationEnabled: Bool
        var restoredTokenCount: UInt64 = 0
        var lastSpeculationSummary: String?
    }

    private var loaded: [String: LoadedEntry] = [:]
    private var loadingTasks: [String: Task<LoadedEntry, Error>] = [:]
    private var standaloneTokenizers: [String: TrexLM.StandaloneTokenizer] = [:]
    private var activeGenerationTasks: [String: [UUID: Task<Void, Never>]] = [:]
    private var protectedChains: Set<String> = []
    private var currentModelName: String?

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
    /// `BatchEngine` from Osaurus concurrency settings (`1` when continuous
    /// batching is disabled).
    public nonisolated static func resolvedMaxBatchSize(
        runtimeSettings: VMLXServerRuntimeSettings,
        override: Int? = nil
    ) -> Int {
        guard runtimeSettings.concurrency.continuousBatching else { return 1 }
        if let override, override > 0 { return override }
        let safetyPlan = runtimeSettings.resolvedMemorySafetyPlan()
        let resolved =
            safetyPlan.concurrency.maxConcurrentSequences
            ?? runtimeSettings.concurrency.maxConcurrentSequences
            ?? 1
        return max(1, resolved)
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
        case .metal, .nax:
            return "metal"
        case .cpu:
            return "auto"
        }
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
        let cachePolicy: TrexLM.LoadConfiguration.PrefixCache.Policy
        if !effectiveCache.prefix.enabled {
            cachePolicy = .off
        } else if effectiveCache.pagedKV.enabled && effectiveCache.blockDisk.enabled {
            cachePolicy = .ramThenSsd
        } else if effectiveCache.pagedKV.enabled && !effectiveCache.blockDisk.enabled {
            cachePolicy = .ram
        } else if !effectiveCache.pagedKV.enabled && effectiveCache.blockDisk.enabled {
            cachePolicy = .ssd
        } else {
            cachePolicy = .off
        }

        let baseDiskDir =
            effectiveDiskCacheDir ?? ModelRuntime.diskCacheDirectoryForDisplay(for: effectiveCache)
        let trexPrefixDir = trexPrefixCacheDirectory(baseDirectory: baseDiskDir)

        let ramTierEnabled = (cachePolicy == .ram || cachePolicy == .ramThenSsd)
        let ssdTierEnabled = (cachePolicy == .ssd || cachePolicy == .ramThenSsd)

        let ramMiB: UInt64
        if ramTierEnabled {
            let ramBytes = ModelRuntime.keepCacheInRAMResidentByteBudget(
                for: effectiveRuntime,
                explicitMemoryLimitMB: effectiveCache.prefix.memoryLimitMB,
                physicalMemoryBytes: physicalMemoryBytes
            )
            ramMiB = ramBytes > 0 ? max(1, UInt64(ramBytes) / 1_048_576) : 0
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
            extraStopStrings: request.stopSequences,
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
                        detail: detail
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
                        detail: progress.detail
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

        let loadConfig = Self.makeLoadConfiguration(
            modelId: request.modelId,
            modelName: request.modelName,
            directory: request.directory,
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
        let signature = Self.computeLoadSignature(
            directory: request.directory,
            backendSignature: backendSettings.trexLoadSignature,
            requestSignature: request.loadSignature,
            prefixCacheSignature: request.prefixCache.signature,
            loadConfiguration: loadConfig
        )

        if let existing = loaded[request.modelName] {
            if existing.loadSignature == signature
                && existing.directory.standardizedFileURL == request.directory.standardizedFileURL
            {
                currentModelName = request.modelName
                return existing
            }
            _ = await unload(modelName: request.modelName)
        }

        if let existingTask = loadingTasks[request.modelName] {
            return try await existingTask.value
        }

        let protected = self.protectedChains
        let task = Task<LoadedEntry, Error> {
            onProgress?(0.0)
            await MetalGate.shared.enterModelLoad(model: request.modelName)
            do {
                try Task.checkCancellation()
                let config = TrexLM.ModelConfiguration(directory: request.directory)
                let container = try await TrexLM.loadModelContainer(
                    from: request.directory,
                    configuration: config,
                    loadConfiguration: loadConfig
                )
                let batchEngine = await container.makeBatchEngine(maxBatchSize: effectiveMaxBatch)
                if !protected.isEmpty {
                    try? await container.setProtectedChains(Array(protected).sorted())
                }
                let modelInfo = container.info
                let telemetry = try? await container.memoryTelemetry()
                let inspection = try? TrexBundleInspector.shared.inspect(directory: request.directory)
                let residentBytes =
                    telemetry?.workingSetBytes
                    ?? telemetry?.gpuAllocatedBytes
                    ?? inspection?.gpuResidentWeightBytes
                    ?? 0
                let ssdBytes = inspection?.ssdResidentBytes ?? 0
                let specSummary = Self.extractSpeculationSummary(fromReceiptJSON: modelInfo.loadReceiptJson)
                let loadedInfo = LocalLoadedModelInfo(
                    modelId: request.modelId,
                    modelName: request.modelName,
                    directory: request.directory,
                    residentWeightBytes: residentBytes,
                    ssdResidentBytes: ssdBytes,
                    speculationSummary: specSummary,
                    loadReceiptJSON: modelInfo.loadReceiptJson
                )
                await MetalGate.shared.exitModelLoad(model: request.modelName)
                onProgress?(1.0)
                return LoadedEntry(
                    modelId: request.modelId,
                    modelName: request.modelName,
                    directory: request.directory,
                    container: container,
                    batchEngine: batchEngine,
                    loadSignature: signature,
                    loadConfiguration: loadConfig,
                    info: loadedInfo,
                    maxBatchSize: effectiveMaxBatch,
                    speculationEnabled: loadConfig.speculation != .off,
                    lastSpeculationSummary: specSummary
                )
            } catch {
                await MetalGate.shared.exitModelLoad(model: request.modelName)
                throw error
            }
        }
        loadingTasks[request.modelName] = task
        do {
            let entry = try await task.value
            loadingTasks.removeValue(forKey: request.modelName)
            loaded[request.modelName] = entry
            currentModelName = request.modelName
            trexLog.info(
                "Loaded TREX model=\(request.modelName, privacy: .public) residentBytes=\(entry.info.residentWeightBytes, privacy: .public)"
            )
            return entry
        } catch {
            loadingTasks.removeValue(forKey: request.modelName)
            throw error
        }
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
        do {
            if rawPrompt == nil {
                let userInput = try await Self.makeUserInput(from: request)
                preparedInput = try await entry.container.perform { ctx in
                    try await ctx.processor.prepare(input: userInput)
                }
            } else {
                preparedInput = nil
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

                if let promptCount = preparedInput?.promptTokenCount, promptCount >= 0 {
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
                        promptTokens: preparedInput?.promptTokenCount
                    )
                    let mapped = try Self.mapGenerationEvent(
                        event,
                        requestedThinkingBudget: requestedBudget,
                        modelName: modelName,
                        failureContext: failureCtx
                    )
                    for outEvent in mapped {
                        switch outEvent {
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
        let kwargsJSON = try encodeOptionalJSON(
            request.templateContext.isEmpty ? nil : request.templateContext.mapValues(\.chatTemplateValue)
        )
        let probeReq = TrexNextTokenProbeRequest(
            messages: trexMessages,
            prompt: request.rawPrompt,
            toolsJson: toolsJSON,
            toolChoiceJson: nil,
            thinking: request.thinking,
            reasoningEffort: request.reasoningEffort,
            templateKwargsJson: kwargsJSON,
            topK: UInt32(clamping: max(1, request.topK)),
            classes: [],
            warmPrefix: request.warmPrefix,
            rejectActiveReasoning: request.rejectActiveReasoning
        )
        let response = try await entry.container.probeNextToken(probeReq)
        return LocalNextTokenProbeResult(
            promptTokenCount: Int(clamping: response.promptTokens),
            topTokens: response.top.map { item in
                LocalTokenLogProb(
                    tokenId: Int(item.tokenId ?? 0),
                    token: item.token,
                    logProb: item.logprob
                )
            }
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
        let kwargsJSON = try encodeOptionalJSON(
            request.templateContext.isEmpty ? nil : request.templateContext.mapValues(\.chatTemplateValue)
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
            toolChoiceJson: nil,
            thinking: request.thinking,
            reasoningEffort: request.reasoningEffort,
            templateKwargsJson: kwargsJSON,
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
            result.ssdStreamedBytes &+= entry.info.ssdResidentBytes
            if let mem = try? await entry.container.memoryTelemetry() {
                result.activeGPUBytes &+= mem.gpuAllocatedBytes
                result.cachePoolBytes &+= mem.unusedBytes
                result.peakGPUBytes = max(result.peakGPUBytes, mem.processPeakFootprintBytes)
                result.residentWeightBytes &+= mem.workingSetBytes
                result.kvCacheRAMBytes &+= mem.checkpointBytes
            } else {
                result.residentWeightBytes &+= entry.info.residentWeightBytes
            }
            if let usage = try? await entry.container.cacheUsage() {
                result.kvCacheRAMBytes &+= usage.ramBytes
                if let ssd = usage.ssd {
                    result.kvCacheDiskBytes = max(result.kvCacheDiskBytes, ssd.usedBytes)
                }
            }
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
        for entry in targets {
            try await entry.container.clearPrefixCache()
        }
        if scope == .diskOnly || scope == .all {
            let cacheSettings = ServerRuntimeSettingsStore.snapshot().cache
            let baseDir = ModelRuntime.diskCacheDirectoryForDisplay(for: cacheSettings)
            let (_, staged) = SafeDiskCachePurge.stageClearTrexPrefixCache(in: baseDir)
            SafeDiskCachePurge.unlinkStaged(staged)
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
    public func updateDiskQuota(ssdMiB: UInt64?, ssdMaxPct: Float?) async {
        for entry in loaded.values {
            try? await entry.container.updateDiskQuota(ssdMiB: ssdMiB, ssdMaxPct: ssdMaxPct)
        }
    }

    public func updateMaxBatchSize(_ maxBatchSize: Int, modelName: String?) async {
        let clamped = max(1, maxBatchSize)
        for key in targetKeys(for: modelName) {
            guard var entry = loaded[key] else { continue }
            try? await entry.batchEngine.updateMaxBatchSize(clamped)
            entry.maxBatchSize = clamped
            loaded[key] = entry
        }
    }

    public func setSpeculationEnabled(_ enabled: Bool, modelName: String?) async {
        for key in targetKeys(for: modelName) {
            guard var entry = loaded[key] else { continue }
            try? await entry.container.setSpeculationEnabled(enabled)
            entry.speculationEnabled = enabled
            loaded[key] = entry
        }
    }

    public func cancel(modelName: String?) async {
        if let modelName, let key = matchingKey(for: modelName) {
            let tasks = activeGenerationTasks.removeValue(forKey: key)?.values ?? [:].values
            for task in tasks { task.cancel() }
            if let entry = loaded[key] {
                await entry.batchEngine.cancelActiveSoloGenerationAndWait()
            }
            return
        }
        let allTasks = activeGenerationTasks.values.flatMap(\.values)
        activeGenerationTasks.removeAll()
        for task in allTasks { task.cancel() }
        for entry in loaded.values {
            await entry.batchEngine.cancelActiveSoloGenerationAndWait()
        }
    }

    @discardableResult
    public func unload(modelName: String) async -> Bool {
        guard let key = matchingKey(for: modelName) else {
            if let loading = loadingTasks.removeValue(forKey: modelName) {
                loading.cancel()
            }
            return false
        }
        if let loading = loadingTasks.removeValue(forKey: key) {
            loading.cancel()
        }
        let tasks = activeGenerationTasks.removeValue(forKey: key)?.values ?? [:].values
        for task in tasks { task.cancel() }
        _ = await ModelLease.shared.waitForZero(key, timeoutSeconds: 5.0)
        guard let entry = loaded.removeValue(forKey: key) else { return false }
        if currentModelName == key { currentModelName = nil }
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
        for task in loading { task.cancel() }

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
        for entry in loaded.values {
            let prefix = entry.loadConfiguration.prefixCache
            let ramEnabled = prefix?.policy == .ram || prefix?.policy == .ramThenSsd
            let ssdEnabled = prefix?.policy == .ssd || prefix?.policy == .ramThenSsd
            let diskMaxGB: Double =
                prefix?.ssdMiB.map { Double($0) / 1024.0 } ?? 0
            let policy = ModelRuntime.ActiveCachePolicy(
                maxKVSize: entry.loadConfiguration.maxKVSize,
                longPromptMultiplier: 1.0,
                pagedRAMEnabled: ramEnabled,
                diskL2Enabled: ssdEnabled,
                diskL2MaxGB: diskMaxGB
            )
            let usage = try? await entry.container.cacheUsage()
            let ramStats: ModelRuntime.ResidentRAMStats? = usage.flatMap { u in
                guard u.ramBudgetBytes > 0 || u.ramBytes > 0 else { return nil }
                return ModelRuntime.ResidentRAMStats(
                    entries: Int(clamping: u.ramEntries),
                    bytes: Int(clamping: u.ramBytes),
                    hits: Int(clamping: u.hitsRam),
                    budgetBytes: Int(clamping: u.ramBudgetBytes)
                )
            }
            summaries.append(
                ModelRuntime.ModelCacheSummary(
                    name: entry.modelName,
                    bytes: Int64(clamping: entry.info.residentWeightBytes),
                    isCurrent: entry.modelName == currentModelName,
                    draftStrategyDescription: entry.speculationEnabled
                        ? (entry.lastSpeculationSummary ?? "trex:auto")
                        : "none",
                    nativeMTPDepth: nil,
                    dflash2BlockSize: nil,
                    nativeMTPStatus: entry.speculationEnabled ? "trex" : "off",
                    nativeMTPReason: nil,
                    cacheStats: nil,
                    cacheTopology: nil,
                    activeCachePolicy: policy,
                    generationDefaults: .empty,
                    cacheDiskDirectory: prefix?.directory,
                    residentRAMStats: ramStats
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
        return loaded.keys.first { $0.lowercased() == lower }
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
            resolvedDir = directory
        } else if let found = ModelManager.findInstalledMLXModel(named: modelName) {
            resolvedDir = found.localDirectory
        } else if let ext = ExternalModelLocator.path(forId: modelName) {
            resolvedDir = ext
        } else {
            throw TrexError.NotFound(
                message: "Model '\(modelName)' is not resident or installed locally",
                parameter: "model",
                remedy: "Load or install the model before probing."
            )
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

    private nonisolated static func extractSpeculationSummary(fromReceiptJSON json: String) -> String? {
        guard let data = json.data(using: .utf8),
            let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return nil }
        if let spec = root["speculation"] as? String, !spec.isEmpty {
            return spec
        }
        if let specObj = root["speculation"] as? [String: Any],
            let mode = specObj["mode"] as? String, !mode.isEmpty
        {
            return mode
        }
        return nil
    }

    private nonisolated static func computeLoadSignature(
        directory: URL,
        backendSignature: String,
        requestSignature: String,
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
            backendSignature,
            requestSignature,
            prefixCacheSignature,
            String(describing: loadConfiguration.memory),
            String(describing: loadConfiguration.speculation),
            loadConfiguration.specDraftPath ?? "",
            String(describing: loadConfiguration.ngramTables),
            loadConfiguration.accelerator ?? "",
            String(describing: loadConfiguration.tiedHead),
            loadConfiguration.kvQuant ?? "",
            prefixSig,
            loadConfiguration.maxKVSize.map(String.init) ?? "",
            String(loadConfiguration.batch),
            loadConfiguration.prefillChunk.map(String.init) ?? "",
            String(loadConfiguration.loadVision),
            String(loadConfiguration.loadAudio),
            loadConfiguration.contextLengthCap.map(String.init) ?? "",
        ].joined(separator: "|")
    }
}
#endif
