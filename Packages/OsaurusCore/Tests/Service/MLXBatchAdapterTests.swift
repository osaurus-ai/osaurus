//
//  MLXBatchAdapterTests.swift
//  osaurus
//
//  Coverage for the parts of `MLXBatchAdapter` that don't require a loaded
//  MLX model. End-to-end engine submission/streaming is covered by the
//  upstream `BatchEngineTests` in vmlx-swift-lm — duplicating those would
//  drag in a multi-GB model download per CI run.
//

import Foundation
import MLX
import MLXLMCommon
import Testing

@testable import OsaurusCore

@Suite(.serialized)
struct MLXBatchAdapterTests {

    @Test func tiedHeadCacheIdentitySeparatesCodecsAndVersionsActivationContract() {
        let keys = VMLXTiedHeadCodec.allCases.map { codec in
            ModelRuntime.tiedHeadCacheIdentity(codec: codec, environment: [:])
        }
        #expect(Set(keys).count == VMLXTiedHeadCodec.allCases.count)
        #expect(keys.allSatisfy { $0.contains("activation=source-dtype-v1") })
        let native = ModelRuntime.cacheCoordinatorModelKey(
            modelName: "gemma-4-26b-a4b-it-qat",
            kvModeTag: "none",
            weightsFingerprint: "same-weights",
            tiedHeadCodec: .fp16Passthrough
        )
        let q6 = ModelRuntime.cacheCoordinatorModelKey(
            modelName: "gemma-4-26b-a4b-it-qat",
            kvModeTag: "none",
            weightsFingerprint: "same-weights",
            tiedHeadCodec: .q6
        )
        #expect(native != q6)
        #expect(q6.contains("tied-head=q6-gs64;activation=source-dtype-v1"))
    }

    @Test func tiedHeadCacheIdentityMatchesLoaderOverridePrecedence() {
        let q6 = ModelRuntime.tiedHeadCacheIdentity(codec: .q6, environment: [:])
        #expect(
            ModelRuntime.tiedHeadCacheIdentity(
                codec: .q4,
                environment: ["VMLX_QUANT_TIED_HEAD_BITS": "6"]
            ) == q6
        )
        #expect(
            ModelRuntime.tiedHeadCacheIdentity(
                codec: .q6,
                environment: ["VMLX_QUANT_TIED_HEAD_GS": "32"]
            ) != q6
        )
        #expect(
            ModelRuntime.tiedHeadCacheIdentity(
                codec: .q6,
                environment: ["VMLX_QUANT_TIED_HEAD_BITS": "0"]
            )
                == ModelRuntime.tiedHeadCacheIdentity(codec: .fp16Passthrough, environment: [:])
        )
        #expect(
            ModelRuntime.tiedHeadCacheIdentity(
                codec: .q6,
                environment: ["VMLX_QUANT_TIED_HEAD_BITS": "invalid"]
            ) == q6
        )
    }

    @Test func processLifetimeDiagnosticsKeepOccupancyLiveAndCountersMonotonic() {
        var retired = ProcessLifetimeBatchCounters(
            activeHighWatermark: 3,
            decodeSplitCount: 4,
            turboQuantCompressions: 5,
            prefixHits: 10,
            prefixMisses: 11,
            pagedEvictions: 12,
            diskL2Hits: 13,
            diskL2Misses: 14,
            diskL2Stores: 15,
            ssmCompanionHits: 16,
            ssmCompanionMisses: 17,
            ssmCompanionReDerives: 18
        )
        retired.absorb(
            ProcessLifetimeBatchCounters(
                activeHighWatermark: 2,
                prefixHits: 1,
                diskL2Hits: 2,
                ssmCompanionHits: 3
            )
        )
        let live = BatchDiagnosticsSnapshot(
            pendingCount: 2,
            activeCount: 1,
            activeHighWatermark: 2,
            configuredEngineCapacity: 6,
            nominalAvailableCapacity: 3,
            engineCapacitySummary: "model-b: 6",
            decodeSplitCount: 6,
            turboQuantCompressions: 7,
            isAcceptingRequests: false,
            loadedModelCount: 1,
            nativeMTPModelCount: 1,
            nativeMTPDepthSummary: "d3",
            cacheEnabledModelCount: 1,
            hybridModelCount: 1,
            pagedIncompatibleModelCount: 1,
            prefixHits: 20,
            prefixMisses: 21,
            pagedEvictions: 22,
            diskL2Hits: 23,
            diskL2Misses: 24,
            diskL2Stores: 25,
            ssmCompanionHits: 26,
            ssmCompanionMisses: 27,
            ssmCompanionReDerives: 28
        )

        let merged = retired.mergingCounters(into: live)

        #expect(merged.pendingCount == 2)
        #expect(merged.activeCount == 1)
        #expect(merged.configuredEngineCapacity == 6)
        #expect(merged.nominalAvailableCapacity == 3)
        #expect(merged.engineCapacitySummary == "model-b: 6")
        #expect(!merged.isAcceptingRequests)
        #expect(merged.loadedModelCount == 1)
        #expect(merged.nativeMTPModelCount == 1)
        #expect(merged.cacheEnabledModelCount == 1)
        #expect(merged.hybridModelCount == 1)
        #expect(merged.pagedIncompatibleModelCount == 1)
        #expect(merged.activeHighWatermark == 3)
        #expect(merged.decodeSplitCount == 10)
        #expect(merged.turboQuantCompressions == 12)
        #expect(merged.prefixHits == 31)
        #expect(merged.prefixMisses == 32)
        #expect(merged.pagedEvictions == 34)
        #expect(merged.diskL2Hits == 38)
        #expect(merged.diskL2Misses == 38)
        #expect(merged.diskL2Stores == 40)
        #expect(merged.ssmCompanionHits == 45)
        #expect(merged.ssmCompanionMisses == 44)
        #expect(merged.ssmCompanionReDerives == 46)
    }

    @Test func processLifetimeDiagnosticsClampNegativeInputsAndSaturateOverflow() {
        var counters = ProcessLifetimeBatchCounters(
            decodeSplitCount: Int.max - 1,
            prefixHits: -7,
            diskL2Hits: Int.max
        )
        counters.absorb(
            ProcessLifetimeBatchCounters(
                decodeSplitCount: 10,
                prefixHits: 2,
                diskL2Hits: 1
            )
        )

        #expect(counters.decodeSplitCount == Int.max)
        #expect(counters.prefixHits == 2)
        #expect(counters.diskL2Hits == Int.max)
    }

    @Test func maxBatchSize_safeAutoProfileResolvesToOne() {
        let runtime = VMLXServerRuntimeSettings()
        #expect(
            InferenceFeatureFlags.mlxBatchEngineMaxBatchSize(runtime: runtime)
                == 1
        )
    }

    @Test func maxBatchSize_performanceAndBalancedProfilesResolveToTwo() {
        var runtime = VMLXServerRuntimeSettings()
        runtime.memorySafety.mode = .performance
        #expect(
            InferenceFeatureFlags.mlxBatchEngineMaxBatchSize(runtime: runtime)
                == 2
        )

        runtime.memorySafety.mode = .balanced
        #expect(
            InferenceFeatureFlags.mlxBatchEngineMaxBatchSize(runtime: runtime)
                == 2
        )
    }

    @Test func maxBatchSize_explicitServerConcurrencyOverridesProfile() {
        var runtime = VMLXServerRuntimeSettings()
        runtime.concurrency.maxConcurrentSequences = 6
        runtime.memorySafety.mode = .safeAuto

        #expect(
            InferenceFeatureFlags.mlxBatchEngineMaxBatchSize(runtime: runtime)
                == 6
        )
    }

    @Test func maxBatchSize_continuousBatchingOffPinsOne() {
        var runtime = VMLXServerRuntimeSettings()
        runtime.memorySafety.mode = .performance
        runtime.concurrency.maxConcurrentSequences = 6
        runtime.concurrency.continuousBatching = false

        #expect(
            InferenceFeatureFlags.mlxBatchEngineMaxBatchSize(runtime: runtime)
                == 1
        )
    }

    @Test func maxBatchSize_clampsExplicitValuesToEngineCeiling() {
        var runtime = VMLXServerRuntimeSettings()
        runtime.concurrency.maxConcurrentSequences = 200
        #expect(
            InferenceFeatureFlags.mlxBatchEngineMaxBatchSize(runtime: runtime)
                == 32
        )
    }

    @Test func maxBatchSize_usesExplicitMemorySafetySequenceOverride() {
        var runtime = VMLXServerRuntimeSettings()
        runtime.concurrency.continuousBatching = true
        runtime.concurrency.maxConcurrentSequences = 8
        runtime.memorySafety.customMaxConcurrentSequences = 3

        #expect(
            InferenceFeatureFlags.mlxBatchEngineMaxBatchSize(runtime: runtime)
                == 3
        )
    }

    @Test func maxBatchSize_ignoresStaleLegacyUserDefaultsAfterMigration() {
        let defaults = isolatedDefaults()
        defaults.set(
            8,
            forKey: "ai.osaurus.scheduler.mlxBatchEngineMaxBatchSize"
        )
        var runtime = VMLXServerRuntimeSettings()
        runtime.memorySafety.mode = .safeAuto
        runtime.concurrency.maxConcurrentSequences = nil

        #expect(
            InferenceFeatureFlags.mlxBatchEngineMaxBatchSize(
                in: defaults,
                runtime: runtime
            ) == 1
        )
    }

    @Test func preencodeAudioSources_replacesRawAudioAndCountsInputs() {
        let rawSamples: [Float] = [0.1, -0.2, 0.3]
        let chat = [
            MLXLMCommon.Chat.Message.user(
                "hear this",
                audios: [
                    .samples(rawSamples, sampleRate: 16_000),
                    .samples([0.4], sampleRate: 8_000),
                ]
            )
        ]

        let result = MLXBatchAdapter.preencodeAudioSources(in: chat) { audio in
            guard case .samples(let samples, let sampleRate) = audio else {
                Issue.record("only raw samples should be passed to the encoder")
                return nil
            }
            return .samples(samples.map { $0 + 1 }, sampleRate: sampleRate == 16_000 ? 16_000 : 8_000)
        }

        #expect(result.inputCount == 2)
        #expect(result.convertedCount == 2)
        #expect(result.alreadyPreencodedCount == 0)
        #expect(result.chat.count == 1)
        #expect(result.chat[0].audios.count == 2)
        guard case .samples(let convertedSamples, let convertedRate) = result.chat[0].audios[0] else {
            Issue.record("raw samples should be replaced by the encoder output")
            return
        }
        #expect(convertedSamples == [1.1, 0.8, 1.3])
        #expect(convertedRate == 16_000)

        guard case .samples(let secondSamples, let secondRate) = result.chat[0].audios[1] else {
            Issue.record("second raw sample clip should also be replaced")
            return
        }
        #expect(secondSamples == [1.4])
        #expect(secondRate == 8_000)
    }

    @Test func generateParameters_enableCompiledBatchDecodeForSoloDefault() {
        let params = ModelRuntime.makeGenerateParameters(
            temperature: 0,
            maxTokens: 16,
            topP: 1,
            repetitionPenalty: nil
        )

        #expect(
            params.enableCompiledBatchDecode,
            "Osaurus default maxBatchSize=1 path must opt into vmlx BatchEngine compiled decode; leaving this false is the observed half-speed path"
        )
    }

    @Test func generateParameters_canDisableCompiledBatchDecodeForMultiSlotServerMode() {
        let params = ModelRuntime.makeGenerateParameters(
            temperature: 0,
            maxTokens: 16,
            topP: 1,
            minP: 0.02,
            repetitionPenalty: nil,
            enableCompiledBatchDecode: false
        )

        #expect(!params.enableCompiledBatchDecode)
        #expect(params.minP == 0.02)
    }

    @Test func generateParameters_threadsRuntimePrefillStepSize() {
        let params = ModelRuntime.makeGenerateParameters(
            temperature: 0,
            maxTokens: 16,
            topP: 1,
            repetitionPenalty: nil,
            prefillStepSize: 256
        )

        #expect(params.prefillStepSize == 256)
    }

    @Test("Loaded bundle defaults survive ambiguous catalog aliases", arguments: [false, true])
    func loadedBundleDefaultsSurviveAliasCollision(explicitOverride: Bool) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let models = ["Org-A", "Org-B"].map { org in
            MLXModel(
                id: "\(org)/Shared-Bundle", name: "Shared", description: "",
                downloadURL: "https://example.com/unused", rootDirectory: root
            )
        }
        for (index, model) in models.enumerated() {
            try FileManager.default.createDirectory(at: model.localDirectory, withIntermediateDirectories: true)
            let config = index == 0
                ? #"{"temperature":0.2,"top_p":0.8,"top_k":7}"#
                : #"{"temperature":1.0,"top_p":0.95,"top_k":20,"do_sample":true}"#
            try Data(config.utf8).write(to: model.localDirectory.appendingPathComponent("generation_config.json"))
        }
        // Keep the safety rule: only the full selected ID resolves. Never
        // choose the first organization merely to make defaults non-empty.
        #expect(ModelManager.matchInstalledMLXModel(named: "Shared-Bundle", in: models) == nil)
        let selected = try #require(ModelManager.matchInstalledMLXModel(named: "Org-B/Shared-Bundle", in: models))
        let snapshot = LocalGenerationDefaults.load(fromDirectory: selected.localDirectory)
        // Same load-time snapshot supplied by SessionHolder in production.
        // Removing metadata afterwards must not make telemetry rediscover a
        // different model or turn the already-resolved defaults into nil.
        try FileManager.default.removeItem(at: selected.localDirectory.appendingPathComponent("generation_config.json"))
        let effective = MLXBatchAdapter.effectiveGenerationSettings(
            modelName: "shared-bundle",
            generation: GenerationParameters(
                temperature: explicitOverride ? 0 : nil, maxTokens: 128,
                topKOverride: explicitOverride ? 5 : nil
            ),
            runtimeDefaults: VMLXServerGenerationDefaults(),
            maxBatchSize: 1,
            modelDefaults: snapshot
        )
        #expect(effective.temperature == (explicitOverride ? 0 : 1))
        #expect(effective.topP == 0.95)
        #expect(effective.topK == (explicitOverride ? 5 : 20))
        #expect(effective.modelDefaults == snapshot)
        #expect(effective.modelDefaults.temperature == 1)
        #expect(effective.modelDefaults.topK == 20)
    }

    @Test func contextDerivedOutputTokens_replacesOnlyTheChatPlaceholder() throws {
        var placeholder = GenerationParameters(temperature: nil, maxTokens: 16_384, maxTokensExplicit: false)
        placeholder.implicitOutputFillsContext = true
        func derive(
            _ generation: GenerationParameters, runtime: Int? = nil, bundle: Int? = nil,
            prompt: Int = 6_000, context: Int? = 262_144, kvCap: Int? = 65_536
        ) -> Int? {
            MLXBatchAdapter.contextDerivedOutputTokens(
                generation: generation, runtimeMaxTokens: runtime, bundleMaxTokens: bundle,
                promptTokens: prompt, chatContextWindow: context, kvRetentionCap: kvCap)
        }
        // The window is the chat window bounded by the loaded KV cap.
        #expect(derive(placeholder) == 59_536)
        #expect(derive(placeholder, kvCap: nil) == 256_144)
        #expect(derive(placeholder, context: 32_768, kvCap: 65_536) == 26_768)
        // Runtime setting and bundle max_new_tokens outrank the derivation.
        #expect(derive(placeholder, runtime: 4_096) == nil)
        #expect(derive(placeholder, bundle: 8_192) == nil)
        // Unknown window or a prompt that already fills it keeps the fallback.
        #expect(derive(placeholder, context: nil, kvCap: nil) == nil)
        #expect(derive(placeholder, prompt: 65_536) == nil)
        // An explicit request, or an implicit default that is not the chat
        // placeholder (raw completions' 256), is never replaced.
        var explicit = GenerationParameters(temperature: nil, maxTokens: 2_048, maxTokensExplicit: true)
        explicit.implicitOutputFillsContext = true
        #expect(derive(explicit) == nil)
        #expect(derive(GenerationParameters(temperature: nil, maxTokens: 256, maxTokensExplicit: false)) == nil)
        // A delegated child's admission limit still bounds the derived value.
        #expect(try AdmissionPositionLimit.resolveOutputTokens(
            promptTokens: 6_000, outputTokens: derive(placeholder)!, limit: 16_384, isExplicit: false) == 10_384)
    }

    @Test func effectiveGenerationSettings_honorsBundleDefaultsWhenRequestOmitted() {
        let generation = GenerationParameters(
            temperature: nil,
            maxTokens: 16_384,
            maxTokensExplicit: false,
            topPOverride: nil,
            minPOverride: nil,
            repetitionPenalty: nil
        )
        let defaults = LocalGenerationDefaults.Defaults(
            maxTokens: 300,
            temperature: 1.0,
            topP: 0.95,
            topK: 40,
            minP: 0.03,
            repetitionPenalty: 1.05,
            doSample: true
        )

        let effective = MLXBatchAdapter.effectiveGenerationSettings(
            modelName: "JANGQ-AI/MiniMax-M2.7-JANGTQ",
            generation: generation,
            runtimeDefaults: VMLXServerGenerationDefaults(),
            maxBatchSize: 1,
            modelDefaults: defaults
        )

        #expect(effective.temperature == 1.0)
        #expect(effective.modelDefaults == defaults)
        #expect(effective.maxTokens == 300)
        #expect(effective.topP == 0.95)
        #expect(effective.topK == 40)
        #expect(effective.minP == 0.03)
        #expect(effective.repetitionPenalty == 1.05)
        #expect(!effective.compiledBatchDecode)
    }

    @Test("Reloaded bundle output aliases preserve request and saved-setting precedence")
    func outputAliasReloadAndPrecedence() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        for cap in [1_048_576, 512] {
            try Data("{\"max_tokens\":\(cap),\"temperature\":0.7,\"top_p\":0.9,\"top_k\":32}".utf8)
                .write(to: root.appendingPathComponent("generation_config.json"))
            let bundle = LocalGenerationDefaults.load(fromDirectory: root)
            for saved in [nil, 128] as [Int?] {
                for explicit in [false, true] {
                    let effective = MLXBatchAdapter.effectiveGenerationSettings(
                        modelName: "output-alias-probe",
                        generation: GenerationParameters(temperature: nil, maxTokens: 64,
                            maxTokensExplicit: explicit),
                        runtimeDefaults: VMLXServerGenerationDefaults(maxTokens: saved),
                        maxBatchSize: 1, modelDefaults: bundle)
                    #expect(effective.maxTokens == (explicit ? 64 : saved ?? cap))
                    #expect(effective.temperature == 0.7)
                    #expect(effective.topP == 0.9)
                    #expect(effective.topK == 32)
                }
            }
        }
    }

    /// A generated delegation cap is a ceiling, not an explicit agent override.
    /// Exercise the same clamp and implicit marker the chat surface supplies.
    private func delegatedOutputSettings(
        agentTokens: Int?, serverTokens: Int?, bundleTokens: Int?
    ) -> (
        generation: GenerationParameters, runtime: VMLXServerGenerationDefaults,
        effective: MLXBatchAdapter.EffectiveGenerationSettings
    ) {
        let contract = DelegatedRunContract(
            responseTokens: 8_192, assistantTurns: 24, contextPositions: 131_072)
        let generation = GenerationParameters(
            temperature: nil,
            maxTokens: contract.clampedResponseTokens(agentConfigured: agentTokens),
            maxTokensExplicit: true,
            admissionOutputTokensAreImplicit: agentTokens == nil)
        let runtime = VMLXServerGenerationDefaults(maxTokens: serverTokens)
        let effective = MLXBatchAdapter.effectiveGenerationSettings(
            modelName: "delegated-output-precedence",
            generation: generation,
            runtimeDefaults: runtime,
            maxBatchSize: 1,
            modelDefaults: LocalGenerationDefaults.Defaults(
                maxTokens: bundleTokens, temperature: 0.7, topP: 0.9,
                topK: 32, minP: 0.03, repetitionPenalty: 1.05, doSample: true))
        return (generation, runtime, effective)
    }

    @Test("Delegated output ceilings preserve saved and bundle defaults and explicit agent priority")
    func delegatedOutputDefaultPrecedence() {
        let cases: [(name: String, agent: Int?, server: Int?, bundle: Int?, expected: Int)] = [
            ("saved default below cap", nil, 2_048, 1_048_576, 2_048),
            ("explicit agent outranks saved default", 4_096, 2_048, 1_048_576, 4_096),
            ("explicit agent tightened by contract", 16_384, 2_048, 1_048_576, 8_192),
            ("saved default above cap", nil, 16_384, 1_048_576, 8_192),
            ("bundle default below cap", nil, nil, 512, 512),
            ("bundle default above cap", nil, nil, 1_048_576, 8_192),
            ("absent defaults retain contract fallback", nil, nil, nil, 8_192),
        ]
        for item in cases {
            let effective = delegatedOutputSettings(
                agentTokens: item.agent, serverTokens: item.server, bundleTokens: item.bundle).effective
            #expect(effective.maxTokens == item.expected, "\(item.name)")
            #expect(effective.temperature == 0.7)
            #expect(effective.topP == 0.9)
            #expect(effective.topK == 32)
            #expect(effective.minP == 0.03)
            #expect(effective.repetitionPenalty == 1.05)
        }
    }

    @Test("An explicit API output request still outranks a smaller saved default")
    func explicitAPIOutputPriorityIsUnchanged() {
        let effective = MLXBatchAdapter.effectiveGenerationSettings(
            modelName: "explicit-output-precedence",
            generation: GenerationParameters(
                temperature: nil, maxTokens: 8_192, maxTokensExplicit: true),
            runtimeDefaults: VMLXServerGenerationDefaults(maxTokens: 2_048),
            maxBatchSize: 1,
            modelDefaults: LocalGenerationDefaults.Defaults(maxTokens: 1_048_576))
        #expect(effective.maxTokens == 8_192)
    }

    @Test("Prepared-position admission uses the resolved child output and preserves explicit strictness")
    func delegatedResolvedOutputComposesWithPreparedPositionLimit() throws {
        let saved = delegatedOutputSettings(
            agentTokens: nil, serverTokens: 2_048, bundleTokens: 1_048_576)
        // A saved runtime output limit is explicit at the prepared-token check,
        // even though the chat surface's synthesized contract cap is implicit.
        #expect(saved.generation.admissionOutputTokensAreImplicit)
        let savedIsExplicit = (saved.generation.maxTokensExplicit
            && !saved.generation.admissionOutputTokensAreImplicit) || saved.runtime.maxTokens != nil
        #expect(try AdmissionPositionLimit.resolveOutputTokens(
            promptTokens: 1_788, outputTokens: saved.effective.maxTokens,
            limit: 8_192, isExplicit: savedIsExplicit) == 2_048)
        #expect(throws: AdmissionPositionLimit.self) {
            try AdmissionPositionLimit.resolveOutputTokens(
                promptTokens: 7_000, outputTokens: saved.effective.maxTokens,
                limit: 8_192, isExplicit: savedIsExplicit)
        }

        let agent = delegatedOutputSettings(
            agentTokens: 4_096, serverTokens: 2_048, bundleTokens: 1_048_576)
        #expect(agent.effective.maxTokens == 4_096)
        #expect(throws: AdmissionPositionLimit.self) {
            try AdmissionPositionLimit.resolveOutputTokens(
                promptTokens: 5_000, outputTokens: agent.effective.maxTokens, limit: 8_192,
                isExplicit: agent.generation.maxTokensExplicit
                    && !agent.generation.admissionOutputTokensAreImplicit)
        }

        let inherited = delegatedOutputSettings(
            agentTokens: nil, serverTokens: nil, bundleTokens: 1_048_576)
        #expect(try AdmissionPositionLimit.resolveOutputTokens(
            promptTokens: 1_788, outputTokens: inherited.effective.maxTokens, limit: 8_192,
            isExplicit: inherited.generation.maxTokensExplicit
                && !inherited.generation.admissionOutputTokensAreImplicit) == 6_404)
    }

    /// Settings → Sampling Defaults must actually change sampling.
    ///
    /// The panel's own copy promises it: every field reads "Blank = model
    /// default", and the card says "Leave blank to honor the model's own
    /// defaults." A filled field therefore has to apply.
    ///
    /// It did not. The user's values sat BEHIND the bundle's shipped
    /// `generation_config.json`, and 83 of 95 bundles in a real local library
    /// ship `temperature`/`top_p`/`top_k` — so on almost every model the field
    /// was editable, persisted, and inert.
    ///
    /// Two independent places already encode "non-nil means the user chose
    /// it": the first-run migration writes `topP: nil` unless the legacy
    /// `genTopP` differs from its default, and `RuntimeConfig.snapshot()`
    /// bridges the legacy value only when it differs — commented "Honor a
    /// legacy `genTopP` override". Honoring it was impossible under the old
    /// order. Per-request still outranks both.
    @Test func effectiveGenerationSettings_userSamplingDefaultsOutrankBundle() {
        let generation = GenerationParameters(
            temperature: nil,
            maxTokens: 16_384,
            maxTokensExplicit: false,
            topPOverride: nil,
            minPOverride: nil,
            repetitionPenalty: nil
        )
        let defaults = LocalGenerationDefaults.Defaults(
            maxTokens: 300,
            temperature: 1.0,
            topP: 0.95,
            topK: 40,
            minP: 0.03,
            repetitionPenalty: 1.05,
            doSample: true
        )

        let effective = MLXBatchAdapter.effectiveGenerationSettings(
            modelName: "JANGQ-AI/MiniMax-M2.7-JANGTQ",
            generation: generation,
            runtimeDefaults: VMLXServerGenerationDefaults(
                maxTokens: 512,
                temperature: 0.3,
                topP: 0.8,
                topK: 20,
                minP: 0.01,
                repetitionPenalty: 1.2
            ),
            maxBatchSize: 1,
            modelDefaults: defaults
        )

        #expect(effective.temperature == 0.3)
        #expect(effective.maxTokens == 512)
        #expect(effective.topP == 0.8)
        #expect(effective.topK == 20)
        #expect(effective.minP == 0.01)
        #expect(effective.repetitionPenalty == 1.2)
    }

    /// Per-request still wins over the user's Sampling Defaults.
    ///
    /// Raising the user's settings above the bundle must not raise them above
    /// an explicit API/agent request — that would break every client that
    /// sends its own sampler.
    @Test func effectiveGenerationSettings_requestOutranksUserSamplingDefaults() {
        let generation = GenerationParameters(
            temperature: 0.9,
            maxTokens: 4_096,
            maxTokensExplicit: true,
            topPOverride: 0.5,
            topKOverride: 7,
            minPOverride: 0.2,
            repetitionPenalty: 1.4
        )
        let defaults = LocalGenerationDefaults.Defaults(
            maxTokens: 300,
            temperature: 1.0,
            topP: 0.95,
            topK: 40,
            minP: 0.03,
            repetitionPenalty: 1.05,
            doSample: true
        )

        let effective = MLXBatchAdapter.effectiveGenerationSettings(
            modelName: "JANGQ-AI/MiniMax-M2.7-JANGTQ",
            generation: generation,
            runtimeDefaults: VMLXServerGenerationDefaults(
                maxTokens: 512,
                temperature: 0.3,
                topP: 0.8,
                topK: 20,
                minP: 0.01,
                repetitionPenalty: 1.2
            ),
            maxBatchSize: 1,
            modelDefaults: defaults
        )

        #expect(effective.temperature == 0.9)
        #expect(effective.maxTokens == 4_096)
        #expect(effective.topP == 0.5)
        #expect(effective.topK == 7)
        #expect(effective.minP == 0.2)
        #expect(effective.repetitionPenalty == 1.4)
    }

    /// An agent-level `temperature: 0` silently defeats the bundle's sampler.
    ///
    /// Per-request always wins, and `AgentManager.effectiveTemperature` returns
    /// the agent's stored value — so an agent saved with 0 forces argmax and
    /// makes `top_p` inert, no matter what the model bundle ships.
    ///
    /// Observed live 2026-08-02: an agent stored `"temperature": 0` while
    /// DSV4's generation_config declares `do_sample: true, temperature: 1.0,
    /// top_p: 0.95`. Greedy decoding at ~12.5k tokens produced a verbatim
    /// reasoning loop — the same five sentences repeating indefinitely. At
    /// temperature 1.0 / top_p 0.95 verbatim repetition is essentially
    /// impossible, which is what identified the sampler rather than the KV
    /// cache or the tool parser.
    ///
    /// This pins the mechanism so the footgun is visible: `topP` still resolves
    /// to 0.95 here, but it cannot influence an argmax sampler.
    @Test func effectiveGenerationSettings_agentTemperatureZeroForcesGreedy() {
        let generation = GenerationParameters(
            temperature: 0,
            maxTokens: 16_384,
            maxTokensExplicit: false,
            topPOverride: nil,
            minPOverride: nil,
            repetitionPenalty: nil
        )
        let defaults = LocalGenerationDefaults.Defaults(
            maxTokens: 300,
            temperature: 1.0,
            topP: 0.95,
            topK: 0,
            minP: nil,
            repetitionPenalty: nil,
            doSample: true
        )

        let effective = MLXBatchAdapter.effectiveGenerationSettings(
            modelName: "dsv4/deepseek-v4-flash",
            generation: generation,
            runtimeDefaults: VMLXServerGenerationDefaults(topP: nil),
            maxBatchSize: 1,
            modelDefaults: defaults
        )

        #expect(
            effective.temperature == 0,
            "a stored agent temperature must still win — this is the documented precedence"
        )
        #expect(
            effective.topP == 0.95,
            "top_p is still resolved from the bundle, but argmax ignores it"
        )
    }

    @Test func lastEffectiveGenerationTelemetry_excludesChatPrefillWarmups() {
        let visibleRequest = GenerationParameters(
            temperature: nil,
            maxTokens: 256,
            maxTokensExplicit: false
        )
        let prefillWarmup = GenerationParameters(
            temperature: 0,
            maxTokens: 1,
            warmupPrefill: true
        )

        #expect(MLXBatchAdapter.shouldRecordAsLastEffectiveGeneration(visibleRequest))
        #expect(!MLXBatchAdapter.shouldRecordAsLastEffectiveGeneration(prefillWarmup))
    }

    @Test func effectiveGenerationSettings_preservesNemotronUltraBundleDefaultsWithoutInventingTopK() {
        let generation = GenerationParameters(
            temperature: nil,
            maxTokens: 256,
            maxTokensExplicit: true,
            topPOverride: nil,
            minPOverride: nil,
            repetitionPenalty: nil
        )
        let ultraDefaults = LocalGenerationDefaults.Defaults(
            maxTokens: nil,
            temperature: 1.0,
            topP: 0.95,
            topK: nil,
            minP: nil,
            repetitionPenalty: nil,
            doSample: true
        )

        let effective = MLXBatchAdapter.effectiveGenerationSettings(
            modelName: "NVIDIA-Nemotron-3-Ultra-550B-A55B-JANGTQ_1L",
            generation: generation,
            runtimeDefaults: VMLXServerGenerationDefaults(),
            maxBatchSize: 1,
            modelDefaults: ultraDefaults
        )

        #expect(effective.temperature == 1.0)
        #expect(effective.topP == 0.95)
        #expect(effective.topK == 0)
        #expect(effective.minP == 0)
        #expect(effective.repetitionPenalty == nil)
    }

    @Test func effectiveGenerationSettings_explicitRequestWinsOverBundleDefaults() {
        let generation = GenerationParameters(
            temperature: 0.2,
            maxTokens: 128,
            maxTokensExplicit: true,
            topPOverride: 0.5,
            topKOverride: 32,
            minPOverride: 0.01,
            repetitionPenalty: 1.02
        )
        let defaults = LocalGenerationDefaults.Defaults(
            maxTokens: 300,
            temperature: 1.0,
            topP: 0.95,
            topK: 40,
            minP: 0.03,
            repetitionPenalty: 1.05,
            doSample: true
        )

        let effective = MLXBatchAdapter.effectiveGenerationSettings(
            modelName: "JANGQ-AI/MiniMax-M2.7-JANGTQ",
            generation: generation,
            runtimeDefaults: VMLXServerGenerationDefaults(),
            maxBatchSize: 1,
            modelDefaults: defaults
        )

        #expect(effective.temperature == 0.2)
        #expect(effective.maxTokens == 128)
        #expect(effective.topP == 0.5)
        #expect(effective.topK == 32)
        #expect(effective.minP == 0.01)
        #expect(effective.repetitionPenalty == 1.02)
    }

    @Test func effectiveGenerationSettings_explicitTopKWinsAfterLagunaXS21BundleRepair() throws {
        let tmp = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("osaurus-laguna-xs-effective-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        try #"{"model_type":"laguna"}"#.write(
            to: tmp.appendingPathComponent("config.json"),
            atomically: true,
            encoding: .utf8
        )
        try #"{"temperature":1.0,"top_p":1.0,"top_k":64}"#.write(
            to: tmp.appendingPathComponent("generation_config.json"),
            atomically: true,
            encoding: .utf8
        )
        try #"{"source_model":{"name":"Laguna-XS-2.1"},"chat":{"sampling_defaults":{"top_k":64}}}"#
            .write(
                to: tmp.appendingPathComponent("jang_config.json"),
                atomically: true,
                encoding: .utf8
            )

        _ = try LocalGenerationDefaults.repairLagunaXS21TopKIfNeeded(
            at: tmp,
            modelName: "Laguna XS 2.1 JANG 4M"
        )
        let repairedDefaults = LocalGenerationDefaults.load(fromDirectory: tmp)
        #expect(repairedDefaults.topK == 20)

        let effective = MLXBatchAdapter.effectiveGenerationSettings(
            modelName: "Laguna XS 2.1 JANG 4M",
            generation: GenerationParameters(
                temperature: nil,
                maxTokens: 128,
                maxTokensExplicit: true,
                topKOverride: 32
            ),
            runtimeDefaults: VMLXServerGenerationDefaults(),
            maxBatchSize: 1,
            modelDefaults: repairedDefaults
        )

        #expect(effective.topK == 32)
    }

    @Test func effectiveGenerationSettings_nativeMTPPreservesBundleDefaultsWhenRequestIsOmitted() {
        let generation = GenerationParameters(
            temperature: nil,
            maxTokens: 128,
            maxTokensExplicit: true,
            topPOverride: nil,
            minPOverride: nil,
            repetitionPenalty: nil
        )
        let mtpBundleDefaults = LocalGenerationDefaults.Defaults(
            maxTokens: 300,
            temperature: 1.0,
            topP: 0.95,
            topK: 20,
            minP: 0.02,
            repetitionPenalty: 1.05,
            doSample: true
        )

        let effective = MLXBatchAdapter.effectiveGenerationSettings(
            modelName: "JANGQ/Qwen3.6-35B-A3B-MXFP4-MTP",
            generation: generation,
            runtimeDefaults: VMLXServerGenerationDefaults(),
            maxBatchSize: 1,
            modelDefaults: mtpBundleDefaults,
            draftStrategy: .nativeMTP(depth: 3)
        )

        #expect(effective.temperature == 1.0)
        #expect(effective.topP == 0.95)
        #expect(effective.topK == 20)
        #expect(effective.minP == 0.02)
        #expect(effective.repetitionPenalty == 1.05)
    }

    @Test func effectiveGenerationSettings_nativeMTPDoesNotForceGreedyForImplicitChatDefaults() {
        let generation = GenerationParameters(
            temperature: 0.7,
            maxTokens: 128,
            maxTokensExplicit: true,
            topPOverride: nil,
            minPOverride: nil,
            repetitionPenalty: nil,
            samplingParametersAreImplicit: true
        )
        let mtpBundleDefaults = LocalGenerationDefaults.Defaults(
            maxTokens: nil,
            temperature: 1.0,
            topP: 0.95,
            topK: 20,
            minP: nil,
            repetitionPenalty: nil,
            doSample: true
        )

        let effective = MLXBatchAdapter.effectiveGenerationSettings(
            modelName: "JANGQ/Qwen3.6-35B-A3B-MXFP4-MTP",
            generation: generation,
            runtimeDefaults: VMLXServerGenerationDefaults(),
            maxBatchSize: 1,
            modelDefaults: mtpBundleDefaults,
            draftStrategy: .nativeMTP(depth: 3)
        )

        #expect(effective.temperature == 0.7)
        #expect(effective.topP == 0.95)
        #expect(effective.topK == 20)
        #expect(effective.minP == 0)
    }

    @Test func effectiveGenerationSettings_nativeMTPKeepsStrategyAndRequestedSampler() {
        let generation = GenerationParameters(
            temperature: 0.7,
            maxTokens: 128,
            maxTokensExplicit: true,
            topPOverride: nil,
            topKOverride: 32,
            minPOverride: nil,
            repetitionPenalty: nil
        )
        let mtpBundleDefaults = LocalGenerationDefaults.Defaults(
            maxTokens: nil,
            temperature: 1.0,
            topP: 0.95,
            topK: 20,
            minP: nil,
            repetitionPenalty: nil,
            doSample: true
        )
        let effectiveDraftStrategy = MLXBatchAdapter.effectiveDraftStrategy(
            generation: generation,
            draftStrategy: .nativeMTP(depth: 3)
        )

        let effective = MLXBatchAdapter.effectiveGenerationSettings(
            modelName: "JANGQ/Qwen3.6-35B-A3B-MXFP4-MTP",
            generation: generation,
            runtimeDefaults: VMLXServerGenerationDefaults(),
            maxBatchSize: 1,
            modelDefaults: mtpBundleDefaults,
            draftStrategy: effectiveDraftStrategy,
            nativeMTPRequestFallback: effectiveDraftStrategy == nil
        )

        // Sampling neither drops MTP nor changes the request's sampler.
        #expect(effectiveDraftStrategy?.usesNativeMTP == true)
        #expect(effective.temperature == 0.7)
        #expect(effective.topP == 0.95)
        #expect(effective.topK == 32)
        #expect(effective.minP == 0)
        #expect(effective.repetitionPenalty == nil)
        #expect(effective.draftStrategy == DraftStrategy.nativeMTP(depth: 3).kindName)
    }

    @Test func effectiveDraftStrategy_keepsNativeMTPForExplicitNonGreedySampling() {
        let explicitSampling = GenerationParameters(
            temperature: 0.7,
            maxTokens: 128,
            maxTokensExplicit: true,
            topPOverride: 0.95,
            minPOverride: nil,
            repetitionPenalty: nil
        )

        // The submit path coerces to greedy while MTP is active, so explicit
        // sampling is not a reason to abandon the strategy any more.
        #expect(
            MLXBatchAdapter.effectiveDraftStrategy(
                generation: explicitSampling,
                draftStrategy: .nativeMTP(depth: 3)
            )?.usesNativeMTP == true
        )
    }

    @Test func effectiveDraftStrategy_keepsNativeMTPForImplicitChatSampling() {
        let implicitSampling = GenerationParameters(
            temperature: 0.7,
            maxTokens: 128,
            maxTokensExplicit: true,
            topPOverride: nil,
            minPOverride: nil,
            repetitionPenalty: nil,
            samplingParametersAreImplicit: true
        )

        // Ordinary chat turns report samplingParametersAreImplicit; dropping
        // MTP here is what made "MTP depth 2" in the UI never engage at all.
        #expect(
            MLXBatchAdapter.effectiveDraftStrategy(
                generation: implicitSampling,
                draftStrategy: .nativeMTP(depth: 3)
            )?.usesNativeMTP == true
        )
    }

    @Test func effectiveDraftStrategy_dropsNativeMTPForTinyPrompt() {
        let greedy = GenerationParameters(
            temperature: 0,
            maxTokens: 32,
            maxTokensExplicit: true,
            topPOverride: nil,
            minPOverride: nil,
            repetitionPenalty: nil
        )

        #expect(
            MLXBatchAdapter.effectiveDraftStrategy(
                generation: greedy,
                draftStrategy: .nativeMTP(depth: 3),
                promptTokenCount: MLXBatchAdapter.nativeMTPTinyPromptMinimumTokens - 1
            ) == nil
        )

        #expect(
            MLXBatchAdapter.effectiveDraftStrategy(
                generation: greedy,
                draftStrategy: .nativeMTP(depth: 3),
                promptTokenCount: MLXBatchAdapter.nativeMTPTinyPromptMinimumTokens
            )?.usesNativeMTP == true
        )
    }

    @Test func effectiveDraftStrategy_dropsNativeMTPForColdWarmup() {
        let greedy = GenerationParameters(
            temperature: 0,
            maxTokens: 32,
            maxTokensExplicit: true,
            topPOverride: nil,
            minPOverride: nil,
            repetitionPenalty: nil
        )

        #expect(
            MLXBatchAdapter.effectiveDraftStrategy(
                generation: greedy,
                draftStrategy: .nativeMTP(depth: 3),
                promptTokenCount: 128,
                disableNativeMTP: true
            ) == nil
        )

        let effective = MLXBatchAdapter.effectiveGenerationSettings(
            modelName: "JANGQ/Qwen3.6-35B-A3B-MXFP4-MTP",
            generation: greedy,
            runtimeDefaults: VMLXServerGenerationDefaults(),
            maxBatchSize: 1,
            modelDefaults: .empty,
            draftStrategy: nil,
            nativeMTPRequestFallback: true
        )

        #expect(effective.temperature == 0)
        #expect(effective.topP == 1)
        #expect(effective.topK == 0)
        #expect(effective.minP == 0)
        #expect(effective.repetitionPenalty == nil)
        #expect(effective.compiledBatchDecode == false)
    }

    @Test func nativeMTPFallbackReason_isNilWhenMTPActuallyRuns() {
        let requested = DraftStrategy.nativeMTP(depth: 2)

        #expect(
            MLXBatchAdapter.nativeMTPFallbackReason(
                requestedDraftStrategy: requested,
                effectiveDraftStrategy: requested,
                promptTokenCount: 128,
                coldWarmup: false
            ) == nil
        )
    }

    @Test func nativeMTPFallbackReason_reportsOnlyRealColdAndTinyFallbacks() {
        let requested = DraftStrategy.nativeMTP(depth: 2)

        #expect(
            MLXBatchAdapter.nativeMTPFallbackReason(
                requestedDraftStrategy: nil,
                effectiveDraftStrategy: nil,
                promptTokenCount: 1,
                coldWarmup: true
            ) == nil
        )
        #expect(
            MLXBatchAdapter.nativeMTPFallbackReason(
                requestedDraftStrategy: requested,
                effectiveDraftStrategy: nil,
                promptTokenCount: 128,
                coldWarmup: true
            ) == "cold_warmup"
        )
        #expect(
            MLXBatchAdapter.nativeMTPFallbackReason(
                requestedDraftStrategy: requested,
                effectiveDraftStrategy: nil,
                promptTokenCount: MLXBatchAdapter.nativeMTPTinyPromptMinimumTokens - 1,
                coldWarmup: false
            ) == "tiny_prompt"
        )
    }

    @Test func nativeMTPFallbackReason_carriesLoadResolutionWhenNoHeadWasLoaded() {
        #expect(
            MLXBatchAdapter.nativeMTPFallbackReason(
                requestedNativeMTP: true,
                requestedDraftStrategy: nil,
                effectiveDraftStrategy: nil,
                promptTokenCount: 128,
                coldWarmup: false,
                loadResolutionReason: "Bundle tuning is not usable for production MTP."
            ) == "Bundle tuning is not usable for production MTP."
        )
    }

    @Test func nativeMTPFallbackReason_doesNotCarryStaleReasonAfterUserTurnsMTPOff() {
        #expect(
            MLXBatchAdapter.nativeMTPFallbackReason(
                requestedNativeMTP: false,
                requestedDraftStrategy: nil,
                effectiveDraftStrategy: nil,
                promptTokenCount: 128,
                coldWarmup: false,
                loadResolutionReason: "Bundle tuning is not usable for production MTP."
            ) == nil
        )
    }

    @Test func effectiveGenerationSettings_dsv4MaxReasoningKeepsModelPenalty() {
        let generation = GenerationParameters(
            temperature: nil,
            maxTokens: 384,
            maxTokensExplicit: true,
            topPOverride: nil,
            minPOverride: nil,
            repetitionPenalty: nil,
            modelOptions: ["reasoningEffort": .string("max")]
        )
        let defaults = LocalGenerationDefaults.Defaults(
            maxTokens: nil,
            temperature: 0.6,
            topP: 0.95,
            topK: nil,
            minP: nil,
            repetitionPenalty: 1.0,
            doSample: true
        )

        let effective = MLXBatchAdapter.effectiveGenerationSettings(
            modelName: "deepseek-v4-flash-jangtq-k",
            generation: generation,
            runtimeDefaults: VMLXServerGenerationDefaults(),
            maxBatchSize: 1,
            modelDefaults: defaults
        )

        #expect(effective.repetitionPenalty == 1.0)
    }

    @Test func effectiveGenerationSettings_dsv4HighAndExplicitPenaltyKeepRequestedValue() {
        let defaults = LocalGenerationDefaults.Defaults(
            maxTokens: nil,
            temperature: 0.6,
            topP: 0.95,
            topK: nil,
            minP: nil,
            repetitionPenalty: 1.0,
            doSample: true
        )
        let high = MLXBatchAdapter.effectiveGenerationSettings(
            modelName: "deepseek-v4-flash-jangtq-k",
            generation: GenerationParameters(
                temperature: nil,
                maxTokens: 384,
                maxTokensExplicit: true,
                repetitionPenalty: nil,
                modelOptions: ["reasoningEffort": .string("high")]
            ),
            runtimeDefaults: VMLXServerGenerationDefaults(),
            maxBatchSize: 1,
            modelDefaults: defaults
        )
        let explicit = MLXBatchAdapter.effectiveGenerationSettings(
            modelName: "deepseek-v4-flash-jangtq-k",
            generation: GenerationParameters(
                temperature: nil,
                maxTokens: 384,
                maxTokensExplicit: true,
                repetitionPenalty: 1.03,
                modelOptions: ["reasoningEffort": .string("max")]
            ),
            runtimeDefaults: VMLXServerGenerationDefaults(),
            maxBatchSize: 1,
            modelDefaults: defaults
        )

        #expect(high.repetitionPenalty == 1.0)
        #expect(explicit.repetitionPenalty == 1.03)
    }

    @Test func effectiveGenerationSettings_fallsBackToVMLXEngineDefaults() {
        let effective = MLXBatchAdapter.effectiveGenerationSettings(
            modelName: "local/no-generation-config",
            generation: GenerationParameters(
                temperature: nil,
                maxTokens: 128,
                maxTokensExplicit: true,
                topPOverride: nil,
                minPOverride: nil,
                repetitionPenalty: nil
            ),
            runtimeDefaults: VMLXServerGenerationDefaults(),
            maxBatchSize: 1,
            modelDefaults: .empty
        )

        let engineDefaults = MLXLMCommon.GenerateParameters()
        #expect(effective.temperature == engineDefaults.temperature)
        #expect(effective.topP == engineDefaults.topP)
        #expect(effective.topK == engineDefaults.topK)
        #expect(effective.minP == engineDefaults.minP)
        #expect(effective.repetitionPenalty == engineDefaults.repetitionPenalty)
    }

    /// A model name is not a model identity.
    ///
    /// Re-bake a pack (MXFP4 -> MXFP8, a re-quant, any weight edit) and install it
    /// over the old one under the same name: the layer count, head dims and KV mode
    /// are all unchanged, so every tag the cache key used to carry is unchanged too.
    /// The key was therefore byte-identical across the swap, and the NEW weights
    /// would restore the OLD weights' KV and keep generating from activations that
    /// never came from them — silently, and looking for all the world like a bad
    /// quant. Re-quantizing under a stable name is a routine operation here, so this
    /// was reachable in normal use.
    @Test func cacheCoordinatorModelKey_isolatesWeightsRebakedUnderTheSameName() {
        let beforeRebake = ModelRuntime.cacheCoordinatorModelKey(
            modelName: "Ornith-1.0-9B",
            kvModeTag: "fp16",
            weightsFingerprint: "aaaaaaaaaaaaaaaa"
        )
        let afterRebake = ModelRuntime.cacheCoordinatorModelKey(
            modelName: "Ornith-1.0-9B",  // same name, same topology, new weights
            kvModeTag: "fp16",
            weightsFingerprint: "bbbbbbbbbbbbbbbb"
        )

        #expect(
            beforeRebake != afterRebake,
            "re-baked weights under the same name must not inherit the old pack's KV cache"
        )
        #expect(beforeRebake.contains("weights=aaaaaaaaaaaaaaaa"))
        #expect(afterRebake.contains("weights=bbbbbbbbbbbbbbbb"))

        // ...and the same weights must still hit, or we have traded a correctness
        // bug for a cache that never warms.
        let reload = ModelRuntime.cacheCoordinatorModelKey(
            modelName: "Ornith-1.0-9B",
            kvModeTag: "fp16",
            weightsFingerprint: "aaaaaaaaaaaaaaaa"
        )
        #expect(reload == beforeRebake, "an unchanged pack must still reuse its cache")
    }

    /// The fingerprint has to survive a relaunch. Swift seeds `Hasher` per process,
    /// so a `hashValue`-derived key would change on every launch and the prefix
    /// cache would never hit again — a correctness fix that quietly becomes a
    /// performance bug. FNV-1a is stable; this pins that it stays that way.
    @Test func weightsFingerprint_isStableAndDeterministic() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("fp-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        try Data("weights".utf8).write(to: dir.appendingPathComponent("model.safetensors"))
        try Data("{}".utf8).write(to: dir.appendingPathComponent("config.json"))

        let first = ModelRuntime.weightsFingerprint(for: dir)
        let second = ModelRuntime.weightsFingerprint(for: dir)
        #expect(first == second, "the same bundle must fingerprint identically every time")
        #expect(first.count == 16, "a 64-bit hex digest")
        #expect(first != "empty")

        // Editing a shard must change it, or a re-bake still slips through.
        try Data("different weights entirely".utf8)
            .write(to: dir.appendingPathComponent("model.safetensors"))
        #expect(
            ModelRuntime.weightsFingerprint(for: dir) != first,
            "a changed shard must invalidate the cache"
        )
    }

    @Test func weightsFingerprint_jangMetadataEditInvalidatesAtSameSizeAndTimestamp() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("jang-fp-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let sidecar = dir.appendingPathComponent("jang_config.json")
        try Data("weights".utf8).write(to: dir.appendingPathComponent("model.safetensors"))
        let withoutSidecar = ModelRuntime.weightsFingerprint(for: dir)
        let raw = #"{"runtime":{"norm_convention":"qwen3_5_raw_weight"}}"#
        let changed = raw.replacingOccurrences(of: "raw", with: "new")
        let timestamp = Date(timeIntervalSince1970: 1_700_000_000)
        try Data(raw.utf8).write(to: sidecar)
        try FileManager.default.setAttributes([.modificationDate: timestamp], ofItemAtPath: sidecar.path)
        let before = ModelRuntime.weightsFingerprint(for: dir)
        #expect(before != withoutSidecar)
        #expect(before == ModelRuntime.weightsFingerprint(for: dir))
        try Data(changed.utf8).write(to: sidecar)
        try FileManager.default.setAttributes([.modificationDate: timestamp], ofItemAtPath: sidecar.path)
        let after = ModelRuntime.weightsFingerprint(for: dir)
        #expect(after != before, "storage metadata must invalidate cached activations")
        #expect(after == ModelRuntime.weightsFingerprint(for: dir))
    }

    /// An unreadable bundle must take a cold prefill rather than risk reusing some
    /// other pack's KV: fail toward a slow request, never toward a wrong one.
    @Test func weightsFingerprint_unreadableBundleNeverMatches() {
        let missing = URL(fileURLWithPath: "/nonexistent-\(UUID().uuidString)")
        let a = ModelRuntime.weightsFingerprint(for: missing)
        let b = ModelRuntime.weightsFingerprint(for: missing)
        #expect(a != b, "an unreadable bundle must never produce a reusable cache key")
    }

    @Test func cacheCoordinatorModelKey_namespacesPathDependentCacheTopologies() {
        let dsv4 = ModelRuntime.cacheCoordinatorModelKey(
            modelName: "DeepSeek-V4-Flash-JANGTQ2",
            kvModeTag: "fp16",
            weightsFingerprint: "testfp"
        )
        let zaya = ModelRuntime.cacheCoordinatorModelKey(
            modelName: "ZAYA1-8B-JANGTQ4",
            kvModeTag: "fp16",
            weightsFingerprint: "testfp"
        )
        let ling = ModelRuntime.cacheCoordinatorModelKey(
            modelName: "Ling-2.6-flash-JANGTQ2-CRACK",
            kvModeTag: "fp16",
            weightsFingerprint: "testfp"
        )
        let omni = ModelRuntime.cacheCoordinatorModelKey(
            modelName: "Nemotron-Omni-Nano-JANGTQ4-CRACK",
            kvModeTag: "fp16",
            weightsFingerprint: "testfp"
        )
        let generic = ModelRuntime.cacheCoordinatorModelKey(
            modelName: "Mistral-Medium-3.5-128B-MXFP4",
            kvModeTag: "fp16",
            weightsFingerprint: "testfp"
        )

        #expect(dsv4.contains("kv=fp16"))
        #expect(dsv4.contains("cachefmt=2"))
        #expect(dsv4.contains("restore=fullhit-trim-eval1"))
        #expect(dsv4.contains("warmup=recurrent-safe-seed-v2"))
        #expect(dsv4.contains("layers=deepseekV4"))
        #expect(dsv4.contains("prefix=hybrid-pool-disk"))
        #expect(dsv4.contains("decode=max-rp110"))
        #expect(dsv4.contains("activation-qat=off"))
        #expect(!dsv4.contains("layers=hybrid-ssm"))

        let dsv4QATOn = ModelRuntime.cacheCoordinatorModelKey(
            modelName: "DeepSeek-V4-Flash-JANGTQ2",
            kvModeTag: "fp16",
            weightsFingerprint: "testfp",
            deepseekV4ActivationQAT: true
        )
        #expect(dsv4QATOn.contains("activation-qat=on"))
        #expect(dsv4QATOn != dsv4)

        let renamedDSV4Topology = ModelCacheTopologySnapshot(
            layerCount: 43,
            rotatingKVLayerCount: 2,
            hybridPoolLayerCount: 41
        )
        let renamedDSV4Off = ModelRuntime.cacheCoordinatorModelKey(
            modelName: "my-renamed-local-model",
            kvModeTag: "fp16",
            weightsFingerprint: "testfp",
            cacheTopology: renamedDSV4Topology,
            deepseekV4ActivationQAT: false
        )
        let renamedDSV4On = ModelRuntime.cacheCoordinatorModelKey(
            modelName: "my-renamed-local-model",
            kvModeTag: "fp16",
            weightsFingerprint: "testfp",
            cacheTopology: renamedDSV4Topology,
            deepseekV4ActivationQAT: true
        )
        #expect(renamedDSV4Off.contains("activation-qat=off"))
        #expect(renamedDSV4On.contains("activation-qat=on"))
        #expect(renamedDSV4Off != renamedDSV4On)

        #expect(zaya.contains("layers=zayaCCA"))
        #expect(zaya.contains("prefix=path-dependent-disk"))

        #expect(ling.contains("layers=hybrid-ssm"))
        #expect(omni.contains("media=omni-audio-video"))

        #expect(!generic.contains("layers=deepseekV4"))
        #expect(!generic.contains("layers=zayaCCA"))
        #expect(!generic.contains("layers=hybrid-ssm"))
        #expect(!generic.contains("media=omni-audio-video"))

        let genericQATOn = ModelRuntime.cacheCoordinatorModelKey(
            modelName: "Mistral-Medium-3.5-128B-MXFP4",
            kvModeTag: "fp16",
            weightsFingerprint: "testfp",
            deepseekV4ActivationQAT: true
        )
        #expect(genericQATOn == generic)

        #expect(Set([dsv4, zaya, ling, omni, generic]).count == 5)
    }

    @Test func cacheKVModeTagTracksEffectiveCoordinatorPolicy() {
        var settings = VMLXServerRuntimeSettings()

        // POLICY (2026-06-12): engineSelected resolves to native fp16 for
        // EVERY family — TurboQuant is never auto-enabled. Previously MiniMax
        // (full-KV) resolved to turbo(3,3); the per-step compress/decompress
        // tax regresses decode across families, so engine-selected stays fp16.
        // TurboQuant is opt-in only via an explicit liveKVCodec=turboQuant.
        settings.cache.liveKVCodec = .engineSelected
        #expect(
            ModelRuntime.cacheKVModeTag(
                for: settings.cache,
                modelName: "MiniMax-M2.7-JANG_K-CRACK"
            ) == "fp16"
        )
        #expect(
            ModelRuntime.cacheKVModeTag(
                for: settings.cache,
                modelName: "DeepSeek-V4-Flash-JANGTQ2"
            ) == "fp16"
        )
        #expect(
            ModelRuntime.cacheKVModeTag(
                for: settings.cache,
                modelName: "ZAYA1-VL-8B-JANGTQ4"
            ) == "fp16"
        )
        #expect(
            ModelRuntime.cacheKVModeTag(
                for: settings.cache,
                modelName: "Qwen3.6-35B-A3B-MXFP4-CRACK-MTP"
            ) == "fp16"
        )
        #expect(
            ModelRuntime.cacheKVModeTag(
                for: settings.cache,
                modelName: "Gemma-4-26B-A4B-it-JANG_4M-CRACK"
            ) == "fp16"
        )
        #expect(
            ModelRuntime.cacheKVModeTag(
                for: settings.cache,
                modelName: "JANGQ-AI/Step-3.7-Flash-JANG_2L"
            ) == "fp16"
        )
        // Gemma SWA topologies stay native even when topology facts are
        // present: rotating layers route through the generic rule (no Gemma
        // special case). Forcing turbo(3,3) here measured -42% decode on
        // 26B-A4B and -29% on 12B for ~70 MB of KV savings (2026-06-12).
        let gemmaSWATopology = ModelCacheTopologySnapshot(
            layerCount: 6,
            kvLayerCount: 3,
            turboQuantKVLayerCount: 3,
            rotatingKVLayerCount: 3,
            rotatingWrapperLayerCount: 3,
            hybridPoolLayerCount: 0,
            mambaLayerCount: 0,
            arraysLayerCount: 0
        )
        #expect(
            ModelRuntime.cacheKVModeTag(
                for: settings.cache,
                modelName: "Gemma-4-26B-A4B-it-JANG_4M-CRACK",
                cacheTopology: gemmaSWATopology
            ) == "fp16"
        )
        #expect(
            ModelRuntime.cacheKVModeTag(
                for: settings.cache,
                modelName: "step-3.7-flash-jang_2l"
            ) == "fp16"
        )
        #expect(
            ModelRuntime.cacheKVModeTag(
                for: settings.cache,
                modelName: "JANGQ-AI/Step-3.7-Flash-JANG_2L",
                cacheTopology: ModelCacheTopologySnapshot(
                    layerCount: 45,
                    kvLayerCount: 12,
                    turboQuantKVLayerCount: 0,
                    rotatingKVLayerCount: 33
                )
            ) == "fp16"
        )
        #expect(
            ModelRuntime.cacheKVModeTag(
                for: settings.cache,
                modelName: "JANGQ-AI/Step-3.7-Flash-JANGTQ_K",
                cacheTopology: ModelCacheTopologySnapshot(
                    layerCount: 45,
                    kvLayerCount: 12,
                    turboQuantKVLayerCount: 0,
                    rotatingKVLayerCount: 33
                )
            ) == "fp16"
        )
        // MiniMax full-KV topology also stays native under engineSelected now
        // (was turbo(3,3) before the blanket-off policy).
        #expect(
            ModelRuntime.cacheKVModeTag(
                for: settings.cache,
                modelName: "MiniMax-M2.7-JANG_K-CRACK",
                cacheTopology: ModelCacheTopologySnapshot(
                    layerCount: 62,
                    kvLayerCount: 62,
                    turboQuantKVLayerCount: 0,
                    rotatingKVLayerCount: 0
                )
            ) == "fp16"
        )

        // Compressed KV (FP8 / TurboQuant) MUST stay disabled ("fp16") and fail validation
        // when In-RAM Cache (`pagedKV.enabled`) is OFF (default).
        settings.cache.pagedKV.enabled = false
        settings.cache.liveKVCodec = .turboQuant
        settings.cache.turboQuantKeyBits = 3
        settings.cache.turboQuantValueBits = 3
        #expect(
            ModelRuntime.cacheKVModeTag(
                for: settings.cache,
                modelName: "MiniMax-M2.7-JANG_K-CRACK"
            ) == "fp16"
        )
        #expect(settings.validationIssues().contains {
            $0.severity == .error && $0.field == "cache.liveKVCodec"
        })

        settings.cache.liveKVCodec = .fp8
        #expect(
            ModelRuntime.cacheKVModeTag(
                for: settings.cache,
                modelName: "MiniMax-M2.7-JANG_K-CRACK"
            ) == "fp16"
        )
        #expect(settings.validationIssues().contains {
            $0.severity == .error && $0.field == "cache.liveKVCodec"
        })

        // Explicit opt-in works ONLY when In-RAM Cache (`prefix.enabled && pagedKV.enabled`) is ON:
        // engineSelected/native still stay "fp16", while explicit FP8 & TurboQuant activate cleanly.
        settings.cache.prefix.enabled = true
        settings.cache.pagedKV.enabled = true
        settings.cache.liveKVCodec = .engineSelected
        #expect(
            ModelRuntime.cacheKVModeTag(
                for: settings.cache,
                modelName: "MiniMax-M2.7-JANG_K-CRACK"
            ) == "fp16"
        )

        settings.cache.liveKVCodec = .fp8
        #expect(settings.validationIssues().isEmpty)
        #expect(
            ModelRuntime.cacheKVModeTag(
                for: settings.cache,
                modelName: "MiniMax-M2.7-JANG_K-CRACK"
            ) == "fp8"
        )

        // Per-agent `keepCacheInRAM = false` disables In-RAM Cache and falls back to native "fp16".
        let agentSSDOverride = ModelRuntime.effectiveCacheSettings(
            inheriting: settings,
            keepCacheInRAM: false
        )
        #expect(
            ModelRuntime.cacheKVModeTag(
                for: agentSSDOverride.cache,
                modelName: "MiniMax-M2.7-JANG_K-CRACK"
            ) == "fp16"
        )

        settings.cache.liveKVCodec = .turboQuant
        settings.cache.turboQuantKeyBits = 3
        settings.cache.turboQuantValueBits = 3
        #expect(settings.validationIssues().isEmpty)
        #expect(
            ModelRuntime.cacheKVModeTag(
                for: settings.cache,
                modelName: "MiniMax-M2.7-JANG_K-CRACK"
            ) == "turbo(3,3)"
        )

        settings.cache.liveKVCodec = .native
        #expect(
            ModelRuntime.cacheKVModeTag(
                for: settings.cache,
                modelName: "MiniMax-M2.7-JANG_K-CRACK"
            ) == "fp16"
        )

        settings.cache.liveKVCodec = .turboQuant
        settings.cache.turboQuantKeyBits = nil
        settings.cache.turboQuantValueBits = nil
        #expect(
            ModelRuntime.cacheKVModeTag(
                for: settings.cache,
                modelName: "DeepSeek-V4-Flash-JANGTQ2"
            ) == "fp16"
        )

        settings.cache.turboQuantKeyBits = 4
        settings.cache.turboQuantValueBits = 3
        #expect(settings.validationIssues().isEmpty)
        #expect(
            ModelRuntime.cacheKVModeTag(
                for: settings.cache,
                modelName: "DeepSeek-V4-Flash-JANGTQ2"
            ) == "turbo(4,3)"
        )
    }

    @Test func cacheCoordinatorModelKey_alignsWithKnownHybridFamilies() {
        for name in [
            "OsaurusAI/Qwen3.6-35B-A3B-mxfp4",
            "qwen3_5_moe",
            "qwen3_6_moe",
            "qwen36_moe",
            "qwen3-next-80b-jangtq",
            "nvidia/NVIDIA-Nemotron-3-Ultra-550B-A55B-JANGTQ_1L",
            "NVIDIA-Nemotron-3-Ultra-550B-A55B-JANGTQ_1L",
            "ibm-granite/granite-3.0-moe-hybrid-7b",
            "tiiuae/falcon-h1-34b",
            "baichuan-m1-14b",
            "jamba-3b",
            "lfm2-vl-1.6b",
        ] {
            let key = ModelRuntime.cacheCoordinatorModelKey(
                modelName: name,
                kvModeTag: "fp16",
                weightsFingerprint: "testfp"
            )
            #expect(
                key.contains("layers=hybrid-ssm"),
                "Hybrid family cache key must include SSM companion topology: \(name)"
            )
        }

        let omni = ModelRuntime.cacheCoordinatorModelKey(
            modelName: "Nemotron-Omni-Nano-JANGTQ4-CRACK",
            kvModeTag: "fp16",
            weightsFingerprint: "testfp"
        )
        #expect(omni.contains("layers=hybrid-ssm"))
        #expect(omni.contains("media=omni-audio-video"))

        let zaya = ModelRuntime.cacheCoordinatorModelKey(
            modelName: "ZAYA1-8B-JANGTQ4",
            kvModeTag: "fp16",
            weightsFingerprint: "testfp"
        )
        #expect(zaya.contains("layers=zayaCCA"))
        #expect(!zaya.contains("layers=hybrid-ssm"))
    }

    @Test func cacheCoordinatorModelKeyIncludesLoadedCacheTopologyWhenAvailable() {
        let topology = ModelCacheTopologySnapshot(
            layerCount: 4,
            kvLayerCount: 1,
            turboQuantKVLayerCount: 1,
            rotatingKVLayerCount: 1,
            rotatingWrapperLayerCount: 1,
            hybridPoolLayerCount: 1,
            mambaLayerCount: 1,
            arraysLayerCount: 1
        )

        let key = ModelRuntime.cacheCoordinatorModelKey(
            modelName: "unrecognized-local-bundle",
            kvModeTag: "turbo(4,3)",
            weightsFingerprint: "testfp",
            cacheTopology: topology
        )

        #expect(key.contains("topology=real"))
        #expect(key.contains("layers=4"))
        #expect(key.contains("kvLayers=1"))
        #expect(key.contains("turboQuantKVLayers=1"))
        #expect(key.contains("rotatingLayers=1"))
        #expect(key.contains("rotatingWrapperLayers=1"))
        #expect(key.contains("hybridPoolLayers=1"))
        #expect(key.contains("mambaLayers=1"))
        #expect(key.contains("arraysLayers=1"))
        #expect(key.contains("companion=ssm"))
        #expect(key.contains("restore=disk-backed"))
        #expect(key.contains("kv=turbo(4,3)"))
        #expect(!key.contains("layers=hybrid-ssm"))
    }

    @Test func nemotronUltraCacheCoordinatorKeyPreservesRealHybridTopology() {
        let topology = ModelCacheTopologySnapshot(
            layerCount: 60,
            kvLayerCount: 12,
            mambaLayerCount: 48
        )

        let key = ModelRuntime.cacheCoordinatorModelKey(
            modelName: "NVIDIA-Nemotron-3-Ultra-550B-A55B-JANGTQ_1L",
            kvModeTag: "fp16",
            weightsFingerprint: "testfp",
            cacheTopology: topology
        )

        #expect(key.contains("layers=hybrid-ssm"))
        #expect(key.contains("topology=real"))
        #expect(key.contains("layers=60"))
        #expect(key.contains("kvLayers=12"))
        #expect(key.contains("mambaLayers=48"))
        #expect(key.contains("companion=ssm"))
        #expect(key.contains("restore=disk-backed"))
        #expect(key.contains("kv=fp16"))
        #expect(!key.contains("media=omni-audio-video"))
        #expect(!key.contains("turbo("))
    }

    @Test func unrecognizedBundleWithRecurrentTopologyGetsHybridTag() {
        let qwen35Shape = ModelCacheTopologySnapshot(
            layerCount: 40,
            kvLayerCount: 10,
            arraysLayerCount: 30
        )
        for name in ["mlx-community/Holo4-35B-A3B-4bit", "beipo-ai/NorthCUA-Nano", "acme-ai/FutureHybrid-27B-JANGH2"] {
            #expect(!ModelRuntime.isKnownHybridModel(name: name), "\(name)")
            let key = ModelRuntime.cacheCoordinatorModelKey(
                modelName: name,
                kvModeTag: "fp16",
                weightsFingerprint: "testfp",
                cacheTopology: qwen35Shape
            )
            #expect(key.contains("layers=hybrid-ssm"), "\(name)")
            #expect(key.contains("companion=ssm"), "\(name)")
        }

        let dense = ModelRuntime.cacheCoordinatorModelKey(
            modelName: "mlx-community/Holo4-27B-dense-test",
            kvModeTag: "fp16",
            weightsFingerprint: "testfp",
            cacheTopology: ModelCacheTopologySnapshot(layerCount: 32, kvLayerCount: 32)
        )
        #expect(!dense.contains("layers=hybrid-ssm"))

        for knownName in ["OsaurusAI/Qwen3.6-35B-A3B-mxfp4", "OsaurusAI/Qwen3.8-27B-JANGH2"] {
            let knownWithoutTopology = ModelRuntime.cacheCoordinatorModelKey(
                modelName: knownName,
                kvModeTag: "fp16",
                weightsFingerprint: "testfp"
            )
            #expect(knownWithoutTopology.contains("layers=hybrid-ssm"), "\(knownName)")
        }
    }

    @Test func cacheDiskDirectoryOverrideHonorsBlockDiskDirectory() {
        var settings = VMLXServerRuntimeSettings()
        settings.cache.prefix.enabled = true
        settings.cache.pagedKV.enabled = true
        settings.cache.blockDisk.enabled = true
        settings.cache.blockDisk.directory = "~/Library/Caches/osaurus-custom-kv"

        let resolved = ModelRuntime.cacheDiskDirectoryOverride(for: settings.cache)

        #expect(
            resolved?.standardizedFileURL.path
                == FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Caches/osaurus-custom-kv")
                .standardizedFileURL.path
        )
    }

    @Test func cacheDiskDirectoryOverrideKeepsBlockDiskWhenPagedKVIsOff() {
        var settings = VMLXServerRuntimeSettings()
        settings.cache.prefix.enabled = true
        settings.cache.pagedKV.enabled = false
        settings.cache.blockDisk.enabled = true
        settings.cache.blockDisk.directory = "~/Library/Caches/osaurus-block-l2"

        let resolved = ModelRuntime.cacheDiskDirectoryOverride(for: settings.cache)

        #expect(
            resolved?.standardizedFileURL.path
                == FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Caches/osaurus-block-l2")
                .standardizedFileURL.path
        )
    }

    @Test func cacheDiskDirectoryOverrideFallsBackToOsaurusPathForPagedDiskDefault() {
        var settings = VMLXServerRuntimeSettings()
        settings.cache.prefix.enabled = true
        settings.cache.pagedKV.enabled = true
        settings.cache.blockDisk.enabled = true
        settings.cache.blockDisk.directory = nil

        #expect(ModelRuntime.cacheDiskDirectoryOverride(for: settings.cache) == OsaurusPaths.diskKVCache())
    }

    @Test func cacheDiskDirectoryOverrideHonorsLegacyDiskDirectoryWhenPagedKVIsOff() {
        var settings = VMLXServerRuntimeSettings()
        settings.cache.prefix.enabled = true
        settings.cache.pagedKV.enabled = false
        settings.cache.blockDisk.enabled = false
        settings.cache.legacyDisk.enabled = true
        settings.cache.legacyDisk.directory = "/tmp/osaurus-legacy-kv"

        #expect(
            ModelRuntime.cacheDiskDirectoryOverride(for: settings.cache)
                == URL(fileURLWithPath: "/tmp/osaurus-legacy-kv", isDirectory: true)
        )
    }

    @Test func cacheDiskDirectoryOverrideReturnsNilWhenDiskTierIsDisabled() {
        var settings = VMLXServerRuntimeSettings()
        settings.cache.prefix.enabled = true
        settings.cache.pagedKV.enabled = true
        settings.cache.blockDisk.enabled = false

        #expect(ModelRuntime.cacheDiskDirectoryOverride(for: settings.cache) == nil)

        settings.cache.prefix.enabled = false
        settings.cache.blockDisk.enabled = true

        #expect(ModelRuntime.cacheDiskDirectoryOverride(for: settings.cache) == nil)
    }

    @Test func effectiveGenerationSettings_doSampleFalseForcesGreedyOnlyWhenTemperatureOmitted() {
        let defaults = LocalGenerationDefaults.Defaults(
            maxTokens: nil,
            temperature: 0.7,
            topP: nil,
            topK: nil,
            minP: nil,
            repetitionPenalty: nil,
            doSample: false
        )

        let omittedTemperature = MLXBatchAdapter.effectiveGenerationSettings(
            modelName: "local/dense-model",
            generation: GenerationParameters(
                temperature: nil,
                maxTokens: 64,
                maxTokensExplicit: true
            ),
            runtimeDefaults: VMLXServerGenerationDefaults(),
            maxBatchSize: 1,
            modelDefaults: defaults
        )
        #expect(omittedTemperature.temperature == 0)

        let explicitTemperature = MLXBatchAdapter.effectiveGenerationSettings(
            modelName: "local/dense-model",
            generation: GenerationParameters(
                temperature: 0.4,
                maxTokens: 64,
                maxTokensExplicit: true
            ),
            runtimeDefaults: VMLXServerGenerationDefaults(),
            maxBatchSize: 1,
            modelDefaults: defaults
        )
        #expect(explicitTemperature.temperature == 0.4)
    }

    @Test func compiledBatchDecodeDisabledForKnownUnsafeSoloModels() {
        #expect(
            !MLXBatchAdapter.shouldEnableCompiledBatchDecode(
                modelName: "DeepSeek-V4-Flash-0731-JANG",
                maxBatchSize: 1
            ),
            "DSV4 automatically uses its model-native compiled gate/SwiGLU path; Osaurus must not request the incompatible generic whole-cache compiler"
        )
        #expect(
            !MLXBatchAdapter.shouldEnableCompiledBatchDecode(
                modelName: "JANGQ-AI/Hy3-preview-JANGTQ",
                maxBatchSize: 1
            ),
            "Hy3 is coherent on the uncompiled path but diverges on the B=1 compiled trace; Osaurus must not request that path"
        )
        #expect(
            !MLXBatchAdapter.shouldEnableCompiledBatchDecode(
                modelName: "JANGQ-AI/MiniMax-M2.7-JANGTQ_K",
                maxBatchSize: 1
            ),
            "MiniMax closes reasoning and stops coherently on the uncompiled path but repeats/length-stops on the B=1 compiled trace"
        )
        #expect(
            !MLXBatchAdapter.shouldEnableCompiledBatchDecode(
                modelName: "JANGQ-AI/MiniMax-M2.7-JANGTQ_K",
                maxBatchSize: 8
            )
        )
        #expect(
            !MLXBatchAdapter.shouldEnableCompiledBatchDecode(
                modelName: "JANGQ-AI/Step-3.7-Flash-JANG_2L",
                maxBatchSize: 1
            ),
            "Step 3.7 is proven on vmlx's uncompiled BatchEngine path; Osaurus must not route it through the compiled B=1 trace until that path is separately proven"
        )
        #expect(
            !MLXBatchAdapter.shouldEnableCompiledBatchDecode(
                modelName: "JANGQ-AI/Step-3.7-Flash-JANGTQ_K",
                maxBatchSize: 1
            )
        )
        #expect(
            !MLXBatchAdapter.shouldEnableCompiledBatchDecode(
                modelName: "NVIDIA-Nemotron-3-Ultra-550B-A55B-JANGTQ_1L",
                maxBatchSize: 1
            ),
            "Hybrid SSM families need exact cache/topology proof on the uncompiled path; Osaurus must not opt them into the B=1 compiled trace"
        )
        #expect(
            !MLXBatchAdapter.shouldEnableCompiledBatchDecode(
                modelName: "Qwen3.5-35B-A3B-JANGTQ",
                maxBatchSize: 1
            ),
            "Qwen 3.5 hybrid linear-attention caches carry companion state, so the app must not request the solo compiled trace by default"
        )
        #expect(
            !MLXBatchAdapter.shouldEnableCompiledBatchDecode(
                modelName: "Qwen3.5-35B-A3B-JANGTQ",
                maxBatchSize: 8
            )
        )
        #expect(
            !MLXBatchAdapter.shouldEnableCompiledBatchDecode(
                modelName: "OsaurusAI/Ornith-1.0-9B-MXFP4",
                maxBatchSize: 1
            ),
            "Ornith is the qwen3_5 family under a different bundle id; the same hybrid compiled-trace opt-out must apply"
        )
        #expect(
            !MLXBatchAdapter.shouldEnableCompiledBatchDecode(
                modelName: "ornith-1.0-35b-mxfp4",
                maxBatchSize: 1
            )
        )
        #expect(
            MLXBatchAdapter.shouldEnableCompiledBatchDecode(
                modelName: "mlx-community/Llama-3.2-3B-Instruct-4bit",
                maxBatchSize: 1
            )
        )
        #expect(
            !MLXBatchAdapter.shouldEnableCompiledBatchDecode(
                modelName: "OsaurusAI/Bonsai-27b-1bit-JANG",
                maxBatchSize: 1
            ),
            "Bonsai is a qwen3_5 dense-VL hybrid (48 linear_attention MambaCache layers) under a bundle id with no qwen substring — the compiled-trace opt-out must apply"
        )
        #expect(
            !MLXBatchAdapter.shouldEnableCompiledBatchDecode(
                modelName: "OsaurusAI/Bonsai-27b-Ternary-JANG",
                maxBatchSize: 1
            )
        )
    }

    @Test func compiledBatchDecodeIsTopologyDrivenWhenCacheShapeIsKnown() {
        // Architecture beats the name matcher: a hybrid cache shape (SSM /
        // Arrays companion or composite CacheList layers) denies the compiled
        // trace even for a bundle id the matcher has never heard of — vmlx's
        // CacheFamily for those slots is not compile-eligible, so requesting
        // it only buys a per-iterator eval(cache) + failed promotion.
        let hybridShape = ModelCacheTopologySnapshot(
            layerCount: 64,
            kvLayerCount: 16,
            mambaLayerCount: 48
        )
        #expect(
            !MLXBatchAdapter.shouldEnableCompiledBatchDecode(
                modelName: "some-org/unrecognized-hybrid-bundle",
                maxBatchSize: 1,
                cacheTopology: hybridShape
            )
        )
        let cacheListShape = ModelCacheTopologySnapshot(
            layerCount: 32,
            cacheListLayerCount: 32
        )
        #expect(
            !MLXBatchAdapter.shouldEnableCompiledBatchDecode(
                modelName: "some-org/composite-cache-bundle",
                maxBatchSize: 1,
                cacheTopology: cacheListShape
            )
        )
        let dsv4HybridPoolShape = ModelCacheTopologySnapshot(
            layerCount: 43,
            rotatingKVLayerCount: 43,
            hybridPoolLayerCount: 41
        )
        #expect(
            !MLXBatchAdapter.shouldEnableCompiledBatchDecode(
                modelName: "some-org/unrecognized-dsv4-bundle",
                maxBatchSize: 1,
                cacheTopology: dsv4HybridPoolShape
            ),
            "a DSV4-style hybrid-pool cache must keep its native compiled micrographs and skip the generic whole-cache trace even when the bundle name is unknown"
        )
        // A plain full-attention shape keeps the name-based rules in force:
        // eligible for a dense model, still denied for a known-unsafe family.
        let denseShape = ModelCacheTopologySnapshot(
            layerCount: 28,
            kvLayerCount: 28
        )
        #expect(
            MLXBatchAdapter.shouldEnableCompiledBatchDecode(
                modelName: "mlx-community/Llama-3.2-3B-Instruct-4bit",
                maxBatchSize: 1,
                cacheTopology: denseShape
            )
        )
        #expect(
            !MLXBatchAdapter.shouldEnableCompiledBatchDecode(
                modelName: "JANGQ-AI/Hy3-preview-JANGTQ",
                maxBatchSize: 1,
                cacheTopology: denseShape
            ),
            "a dense topology must not clear a family that is denied for non-topology reasons (Hy3 diverges on the compiled trace)"
        )
    }

    @Test func registry_shutdownNonexistentIsNoop() async {
        // Calling shutdown on a name that was never registered should not
        // throw or crash — important because `ModelRuntime.unload` always
        // calls it, even for models that never used the batch path.
        await MLXBatchAdapter.Registry.shared.shutdownEngine(
            for: "never-registered-\(UUID().uuidString)"
        )
    }

    @Test func soloGenerationGate_serializesUntilRelease() async throws {
        final class Flag: @unchecked Sendable {
            private let lock = NSLock()
            private var value = false

            func set() {
                lock.lock()
                value = true
                lock.unlock()
            }

            func get() -> Bool {
                lock.lock()
                defer { lock.unlock() }
                return value
            }
        }

        let gate = MLXBatchAdapter.SoloGenerationGate()
        let first = try #require(await gate.acquire(modelName: "minimax-m2.7-jangtq"))
        let secondAcquired = Flag()
        let second = Task {
            let lease = await gate.acquire(modelName: "minimax-m2.7-jangtq")
            secondAcquired.set()
            return lease
        }

        try await Task.sleep(nanoseconds: 50_000_000)
        #expect(
            !secondAcquired.get(),
            "solo requests must wait until the active generation releases the gate"
        )

        await first.release()
        let secondLease = try #require(await second.value)
        #expect(secondAcquired.get())
        await secondLease.release()
    }

    @Test func soloGenerationGate_serializesDifferentModels() async throws {
        final class Flag: @unchecked Sendable {
            private let lock = NSLock()
            private var value = false

            func set() {
                lock.lock()
                value = true
                lock.unlock()
            }

            func get() -> Bool {
                lock.lock()
                defer { lock.unlock() }
                return value
            }
        }

        let gate = MLXBatchAdapter.SoloGenerationGate()
        let first = try #require(await gate.acquire(modelName: "minimax-m2.7-jangtq"))
        let secondAcquired = Flag()
        let second = Task {
            let lease = await gate.acquire(modelName: "qwen3.5-30b-a3b-jangtq")
            secondAcquired.set()
            return lease
        }

        try await Task.sleep(nanoseconds: 50_000_000)
        #expect(
            !secondAcquired.get(),
            "different-model solo requests must also wait because separate solo engines share the unsafe Metal command-buffer path"
        )

        await first.release()
        let secondLease = try #require(await second.value)
        #expect(secondAcquired.get())
        await secondLease.release()
    }

    @Test func soloGenerationGate_removesCancelledWaiterWithoutTakingLease() async throws {
        let gate = MLXBatchAdapter.SoloGenerationGate()
        let first = try #require(await gate.acquire(modelName: "bonsai"))

        let cancelled = Task {
            await gate.acquire(modelName: "ornith")
        }
        try await Task.sleep(nanoseconds: 20_000_000)
        cancelled.cancel()
        #expect(await cancelled.value == nil)

        let next = Task {
            await gate.acquire(modelName: "gemma-4")
        }
        await first.release()
        let nextLease = try #require(await next.value)
        await nextLease.release()
    }

    @Test func additionalContext_unknownBundlesPreserveDefaultsEvenWithRequiredTools() {
        let generation = GenerationParameters(temperature: nil, maxTokens: 16)
        let context = MLXBatchAdapter.additionalContext(
            for: generation,
            modelName: "publisher/future-multimodal-checkpoint",
            toolChoice: .required,
            toolChoiceName: "inspect_image"
        )
        #expect(context["enable_thinking"] == nil)
        #expect(context["reasoning_effort"] == nil)
        #expect(context["reasoning_strength"] == nil)
        #expect(context["tool_choice"] as? String == "required")
        #expect(context["tool_choice_name"] as? String == "inspect_image")
    }

    @Test func additionalContext_mapsDisableThinkingToEnableThinkingKwarg() {
        let disabled = GenerationParameters(
            temperature: nil,
            maxTokens: 16,
            modelOptions: ["disableThinking": .bool(true)]
        )
        let enabled = GenerationParameters(
            temperature: nil,
            maxTokens: 16,
            modelOptions: ["disableThinking": .bool(false)]
        )
        let unspecified = GenerationParameters(temperature: nil, maxTokens: 16)
        let modelName = "OsaurusAI/Qwen3.5-30B-A3B-JANGTQ"

        #expect(
            MLXBatchAdapter.additionalContext(for: disabled, modelName: modelName)["enable_thinking"] as? Bool == false
        )
        #expect(
            MLXBatchAdapter.additionalContext(for: enabled, modelName: modelName)["enable_thinking"] as? Bool == true
        )
        #expect(
            MLXBatchAdapter.additionalContext(for: unspecified, modelName: modelName)["enable_thinking"] == nil
        )

        let zayaUnspecified = MLXBatchAdapter.additionalContext(
            for: unspecified,
            modelName: "zaya1-8b-jangtq_k"
        )
        #expect(
            zayaUnspecified["enable_thinking"] == nil,
            "Omitting enable_thinking must preserve the bundle template default."
        )

        let staleOffEffort = MLXBatchAdapter.additionalContext(
            for: GenerationParameters(
                temperature: nil,
                maxTokens: 16,
                modelOptions: [
                    "reasoningEffort": .string("no_think"),
                    "disableThinking": .bool(true),
                ]
            ),
            modelName: modelName
        )
        #expect(staleOffEffort["enable_thinking"] as? Bool == false)
        #expect(
            staleOffEffort["reasoning_effort"] == nil,
            "direct/off aliases should not add a second cache-scope signal when generic thinking is disabled"
        )

        let apiReasoningEffort = MLXBatchAdapter.additionalContext(
            for: GenerationParameters(
                temperature: nil,
                maxTokens: 16,
                modelOptions: ["reasoningEffort": .string("high")]
            ),
            modelName: modelName
        )
        #expect(apiReasoningEffort["enable_thinking"] as? Bool == true)
        #expect(apiReasoningEffort["reasoning_effort"] as? String == "high")
    }

    @Test func additionalContext_mapsReasoningEffortToTemplateKwarg() {
        let high = GenerationParameters(
            temperature: nil,
            maxTokens: 16,
            modelOptions: ["reasoningEffort": .string("high")]
        )
        let noThink = GenerationParameters(
            temperature: nil,
            maxTokens: 16,
            modelOptions: [
                "reasoningEffort": .string("no_think"),
                "disableThinking": .bool(true),
            ]
        )

        let hy3Context = MLXBatchAdapter.additionalContext(
            for: high,
            modelName: "JANGQ-AI/Hy3-preview-JANGTQ"
        )
        #expect(hy3Context["reasoning_effort"] as? String == "high")
        #expect(
            hy3Context["enable_thinking"] == nil,
            "Hy3 is effort-based; adding generic enable_thinking would pollute cache salt without changing the template"
        )

        let combined = MLXBatchAdapter.additionalContext(
            for: noThink,
            modelName: "JANGQ-AI/Hy3-preview-JANGTQ"
        )
        #expect(combined["reasoning_effort"] as? String == "no_think")
        #expect(combined["enable_thinking"] == nil)

        let legacyBoolOnly = GenerationParameters(
            temperature: nil,
            maxTokens: 16,
            modelOptions: ["disableThinking": .bool(false)]
        )
        let legacyContext = MLXBatchAdapter.additionalContext(
            for: legacyBoolOnly,
            modelName: "JANGQ-AI/Hy3-preview-JANGTQ"
        )
        #expect(legacyContext["reasoning_effort"] as? String == "high")
        #expect(legacyContext["enable_thinking"] == nil)
    }

    @Test func additionalContext_normalizesHy3ReasoningEffortAliases() {
        for (input, expected) in [
            ("medium", "high"),
            ("max", "high"),
            ("off", "no_think"),
            ("unknown", "no_think"),
        ] {
            let params = GenerationParameters(
                temperature: nil,
                maxTokens: 16,
                modelOptions: ["reasoningEffort": .string(input)]
            )
            let context = MLXBatchAdapter.additionalContext(
                for: params,
                modelName: "JANGQ-AI/Hy3-preview-JANGTQ"
            )
            #expect(context["reasoning_effort"] as? String == expected)
        }
    }

    @Test func additionalContext_mapsDSV4ReasoningModesToEncoderKwargs() {
        let modelName = "JANGQ-AI/DeepSeek-V4-Flash-JANGTQ-K"

        let unspecified = MLXBatchAdapter.additionalContext(
            for: GenerationParameters(temperature: nil, maxTokens: 16),
            modelName: modelName
        )
        #expect(unspecified["enable_thinking"] == nil)
        #expect(
            unspecified["reasoning_effort"] == nil,
            "Unspecified DSV4 requests must preserve the bundle/template default"
        )

        let instruct = MLXBatchAdapter.additionalContext(
            for: GenerationParameters(
                temperature: nil,
                maxTokens: 16,
                modelOptions: ["reasoningEffort": .string("instruct")]
            ),
            modelName: modelName
        )
        #expect(instruct["enable_thinking"] as? Bool == false)
        #expect(instruct["reasoning_effort"] == nil)

        let low = MLXBatchAdapter.additionalContext(
            for: GenerationParameters(
                temperature: nil,
                maxTokens: 16,
                modelOptions: ["reasoningEffort": .string("low")]
            ),
            modelName: modelName
        )
        #expect(low["enable_thinking"] as? Bool == true)
        #expect(low["reasoning_effort"] as? String == "low")

        let invalid = MLXBatchAdapter.additionalContext(
            for: GenerationParameters(
                temperature: nil,
                maxTokens: 16,
                modelOptions: ["reasoningEffort": .string("medium")]
            ),
            modelName: modelName
        )
        #expect(invalid["enable_thinking"] as? Bool == true)
        #expect(
            invalid["reasoning_effort"] as? String == "medium",
            "Invalid explicit efforts must reach vmlx's typed validation instead of being coerced"
        )

        let reasoning = MLXBatchAdapter.additionalContext(
            for: GenerationParameters(
                temperature: nil,
                maxTokens: 16,
                modelOptions: ["reasoningEffort": .string("high")]
            ),
            modelName: modelName
        )
        #expect(reasoning["enable_thinking"] as? Bool == true)
        #expect(reasoning["reasoning_effort"] as? String == "high")

        let maxReasoning = MLXBatchAdapter.additionalContext(
            for: GenerationParameters(
                temperature: nil,
                maxTokens: 16,
                modelOptions: ["reasoningEffort": .string("max")]
            ),
            modelName: modelName
        )
        #expect(maxReasoning["enable_thinking"] as? Bool == true)
        #expect(
            maxReasoning["reasoning_effort"] as? String == "max",
            "DSV4 Max must reach vmlx-swift unchanged; Osaurus must not hide runtime issues behind an effort downgrade"
        )

        let legacyToggle = MLXBatchAdapter.additionalContext(
            for: GenerationParameters(
                temperature: nil,
                maxTokens: 16,
                modelOptions: ["disableThinking": .bool(false)]
            ),
            modelName: modelName
        )
        #expect(legacyToggle["enable_thinking"] as? Bool == true)
        #expect(
            legacyToggle["reasoning_effort"] == nil,
            "A legacy thinking-on toggle must preserve the bundle's default effort"
        )
    }

    @Test func additionalContext_threadsRequiredToolChoiceToLocalTemplates() {
        let generation = GenerationParameters(temperature: nil, maxTokens: 16)
        let modelName = "JANGQ-AI/DeepSeek-V4-Flash-JANGTQ2"

        let required = MLXBatchAdapter.additionalContext(
            for: generation,
            modelName: modelName,
            toolChoice: .required
        )
        #expect(required["tool_choice"] as? String == "required")

        let namedFunction = MLXBatchAdapter.additionalContext(
            for: generation,
            modelName: modelName,
            toolChoice: .function(
                ToolChoiceOption.FunctionName(
                    type: "function",
                    function: ToolChoiceOption.Name(name: "file_read")
                )
            ),
            toolChoiceName: "file_read"
        )
        #expect(namedFunction["tool_choice"] as? String == "required")
        #expect(namedFunction["tool_choice_name"] as? String == "file_read")

        let auto = MLXBatchAdapter.additionalContext(
            for: generation,
            modelName: modelName,
            toolChoice: .auto
        )
        #expect(auto["tool_choice"] == nil)

        let none = MLXBatchAdapter.additionalContext(
            for: generation,
            modelName: modelName,
            toolChoice: ToolChoiceOption.none
        )
        #expect(none["tool_choice"] == nil)

        let omitted = MLXBatchAdapter.additionalContext(
            for: generation,
            modelName: modelName
        )
        #expect(omitted["tool_choice"] == nil)

        let stepRequired = MLXBatchAdapter.additionalContext(
            for: generation,
            modelName: "JANGQ-AI/Step-3.7-Flash-JANGTQ_K",
            toolChoice: .required
        )
        #expect(stepRequired["tool_choice"] as? String == "required")
        #expect(stepRequired["enable_thinking"] == nil)

        let stepJang2LRequired = MLXBatchAdapter.additionalContext(
            for: generation,
            modelName: "JANGQ-AI/Step-3.7-Flash-JANG_2L",
            toolChoice: .required
        )
        #expect(stepJang2LRequired["tool_choice"] as? String == "required")
        #expect(stepJang2LRequired["enable_thinking"] == nil)
    }

    @Test func additionalContext_keepsGemmaRequiredToolChoiceAsMetadata() {
        let generation = GenerationParameters(temperature: nil, maxTokens: 16)

        for modelName in [
            "gemma-4-e2b-it-qat-mxfp4",
            "gemma-4-e2b-it-qat-jang_4m",
            "dealign.ai/Gemma-4-26B-A4B-it-JANG_4M-CRACK",
        ] {
            let required = MLXBatchAdapter.additionalContext(
                for: generation,
                modelName: modelName,
                toolChoice: .required,
                toolChoiceName: "get_weather"
            )

            #expect(required["tool_choice"] as? String == "required")
            #expect(required["tool_choice_name"] as? String == "get_weather")
            #expect(required["enable_thinking"] == nil)
        }
    }

    @Test func additionalContext_letsMiMoN2JANGUseBundleDefaultIncludingRequiredTools() {
        let unspecified = GenerationParameters(temperature: nil, maxTokens: 16)
        let userEnabled = GenerationParameters(
            temperature: nil,
            maxTokens: 16,
            modelOptions: ["disableThinking": .bool(false)]
        )

        for modelName in [
            "mimo-v2.5-jangtq_2",
            "JANGQ-AI/MiMo-V2.5-JANG_2L",
            "nex-n2-pro-jangtq2",
            "Nex-N2-Pro-JANG_1L",
        ] {
            #expect(
                MLXBatchAdapter.additionalContext(
                    for: unspecified,
                    modelName: modelName
                )["enable_thinking"] == nil,
                "MiMo/N2 JANG follow-ups must use the bundle default unless the user overrides it: \(modelName)"
            )

            let required = MLXBatchAdapter.additionalContext(
                for: unspecified,
                modelName: modelName,
                toolChoice: .required,
                toolChoiceName: "line_count"
            )
            #expect(
                required["enable_thinking"] == nil,
                "Omitted thinking options must preserve the bundle default: \(modelName)"
            )
            #expect(required["tool_choice"] as? String == "required")
            #expect(required["tool_choice_name"] as? String == "line_count")

            let userDisabled = MLXBatchAdapter.additionalContext(
                for: GenerationParameters(
                    temperature: nil,
                    maxTokens: 16,
                    modelOptions: ["disableThinking": .bool(true)]
                ),
                modelName: modelName
            )
            #expect(
                userDisabled["enable_thinking"] as? Bool == false,
                "MiMo/N2 must honor explicit thinking-off requests: \(modelName)"
            )
            #expect(
                MLXBatchAdapter.additionalContext(
                    for: userEnabled,
                    modelName: modelName
                )["enable_thinking"] as? Bool == true,
                "MiMo/N2 must honor explicit thinking opt-in: \(modelName)"
            )

            let directOff = MLXBatchAdapter.additionalContext(
                for: GenerationParameters(
                    temperature: nil,
                    maxTokens: 16,
                    modelOptions: ["reasoningEffort": .string("no_think")]
                ),
                modelName: modelName
            )
            #expect(directOff["enable_thinking"] as? Bool == false)
            #expect(directOff["reasoning_effort"] == nil)

            let apiReasoning = MLXBatchAdapter.additionalContext(
                for: GenerationParameters(
                    temperature: nil,
                    maxTokens: 16,
                    modelOptions: ["reasoningEffort": .string("high")]
                ),
                modelName: modelName
            )
            #expect(apiReasoning["enable_thinking"] as? Bool == true)
            #expect(apiReasoning["reasoning_effort"] as? String == "high")
        }

        for modelName in [
            "mimo-v2.5-bf16",
            "nex-n2-pro-source",
            "dataset/mimosa-jangtq",
        ] {
            #expect(
                MLXBatchAdapter.additionalContext(
                    for: unspecified,
                    modelName: modelName
                )["enable_thinking"] == nil,
                "Non-JANG or boundary-mismatched MiMo/N2 names must not get a synthetic thinking kwarg: \(modelName)"
            )
        }
    }

    @Test func additionalContext_preservesLingBundleDefaultButHonorsExplicitOptIn() {
        let unspecified = GenerationParameters(temperature: nil, maxTokens: 16)
        let userEnabled = GenerationParameters(
            temperature: nil,
            maxTokens: 16,
            modelOptions: ["disableThinking": .bool(false)]
        )

        for modelName in [
            "OsaurusAI/Ling-2.6-flash-MXFP4",
            "OsaurusAI/Ling-2.6-flash-JANGTQ",
            "ling-2.6-flash-jangtq",
            "JANGQ-AI/Ling-2.6-flash-JANGTQ",
        ] {
            #expect(
                MLXBatchAdapter.additionalContext(
                    for: unspecified,
                    modelName: modelName
                )["enable_thinking"] == nil
            )
            #expect(
                MLXBatchAdapter.additionalContext(
                    for: userEnabled,
                    modelName: modelName
                )["enable_thinking"] as? Bool == true
            )
            #expect(
                MLXBatchAdapter.additionalContext(
                    for: GenerationParameters(
                        temperature: nil,
                        maxTokens: 16,
                        modelOptions: ["reasoningEffort": .string("no_think")]
                    ),
                    modelName: modelName
                )["enable_thinking"] as? Bool == false
            )
            #expect(
                MLXBatchAdapter.additionalContext(
                    for: GenerationParameters(
                        temperature: nil,
                        maxTokens: 16,
                        modelOptions: ["reasoningEffort": .string("high")]
                    ),
                    modelName: modelName
                )["enable_thinking"] as? Bool == true,
                "Ling/Bailing uses enable_thinking to select detailed-thinking directives; explicit opt-in must reach vmlx"
            )
        }

        for modelName in ["linguistics-model-7b", "darling-llm"] {
            #expect(
                MLXBatchAdapter.additionalContext(
                    for: unspecified,
                    modelName: modelName
                )["enable_thinking"] == nil
            )
        }
    }

    /// Omitted thinking options preserve the bundle; explicit overrides still apply.
    @Test func additionalContext_preservesQwenBundleDefaultButHonorsExplicitOptIn() {
        let unspecified = GenerationParameters(temperature: nil, maxTokens: 16)
        let userEnabled = GenerationParameters(
            temperature: nil,
            maxTokens: 16,
            modelOptions: ["disableThinking": .bool(false)]
        )

        for modelName in [
            "qwen3.6-27b-mxfp4-crack-mtp",
            "Qwen3.6-35B-A3B-MXFP4",
            "OsaurusAI/Qwen3.5-35B-A3B-JANGTQ-CRACK",
            "dealign.ai/Qwen3.6-27B-JANG_4M-CRACK",
        ] {
            #expect(
                MLXBatchAdapter.additionalContext(
                    for: unspecified,
                    modelName: modelName
                )["enable_thinking"] == nil,
                "Omitted thinking options must preserve the bundle default: \(modelName)"
            )
            #expect(
                MLXBatchAdapter.additionalContext(
                    for: userEnabled,
                    modelName: modelName
                )["enable_thinking"] as? Bool == true,
                "Qwen must honor explicit thinking opt-in: \(modelName)"
            )

            let directOff = MLXBatchAdapter.additionalContext(
                for: GenerationParameters(
                    temperature: nil,
                    maxTokens: 16,
                    modelOptions: ["reasoningEffort": .string("no_think")]
                ),
                modelName: modelName
            )
            #expect(directOff["enable_thinking"] as? Bool == false)
            #expect(directOff["reasoning_effort"] == nil)

            let apiReasoning = MLXBatchAdapter.additionalContext(
                for: GenerationParameters(
                    temperature: nil,
                    maxTokens: 16,
                    modelOptions: ["reasoningEffort": .string("high")]
                ),
                modelName: modelName
            )
            #expect(apiReasoning["enable_thinking"] as? Bool == true)
            #expect(apiReasoning["reasoning_effort"] as? String == "high")
        }

        for modelName in [
            "notqwen-7b",
            "dataset/antiqwen",
            "quwen3.6-typo",
        ] {
            #expect(
                MLXBatchAdapter.additionalContext(
                    for: unspecified,
                    modelName: modelName
                )["enable_thinking"] == nil,
                "non-Qwen substring match must not synthesize a thinking kwarg: \(modelName)"
            )
        }
    }

    /// Omitted thinking options preserve the bundle; explicit overrides still apply.
    @Test func additionalContext_preservesZayaBundleDefaultButHonorsExplicitOptIn() {
        let unspecified = GenerationParameters(temperature: nil, maxTokens: 16)
        let userEnabled = GenerationParameters(
            temperature: nil,
            maxTokens: 16,
            modelOptions: ["disableThinking": .bool(false)]
        )

        for modelName in [
            "Zyphra/Zaya1-8B-JANGTQ4",
            "Zyphra/Zaya1-8B-MXFP4",
            "OsaurusAI/Zaya1-8B-JANGTQ2",
            "Zaya1-8B-JANGTQ4",  // bare picker form
            "zaya1-8b-mxfp4",  // case-folded picker form
            "Zyphra/Zaya-S-7B-Future",  // forward-compat dash-suffix variant
        ] {
            #expect(
                MLXBatchAdapter.additionalContext(
                    for: unspecified,
                    modelName: modelName
                )["enable_thinking"] == nil,
                "Omitted thinking options must preserve the bundle default: \(modelName)"
            )
            #expect(
                MLXBatchAdapter.additionalContext(
                    for: userEnabled,
                    modelName: modelName
                )["enable_thinking"] as? Bool == true,
                "ZAYA must honor explicit thinking opt-in: \(modelName)"
            )

            let directOff = MLXBatchAdapter.additionalContext(
                for: GenerationParameters(
                    temperature: nil,
                    maxTokens: 16,
                    modelOptions: ["reasoningEffort": .string("instruct")]
                ),
                modelName: modelName
            )
            #expect(directOff["enable_thinking"] as? Bool == false)
            #expect(directOff["reasoning_effort"] == nil)

            let apiReasoning = MLXBatchAdapter.additionalContext(
                for: GenerationParameters(
                    temperature: nil,
                    maxTokens: 16,
                    modelOptions: ["reasoningEffort": .string("high")]
                ),
                modelName: modelName
            )
            #expect(apiReasoning["enable_thinking"] as? Bool == true)
            #expect(apiReasoning["reasoning_effort"] as? String == "high")
        }

        // Boundary regression guards: names that contain `zaya` as a
        // substring but are NOT ZAYA bundles must take the default path.
        for modelName in [
            "dataset/zayasaurus",  // `/zaya` followed by letter — not ZAYA
            "lazyaardvark",  // bare prefix `lazya`, not `zaya`
            "dazaya-llm",  // `zaya` not at boundary
            "zayasaurus-7b",  // `zaya` followed by letter at start
        ] {
            #expect(
                MLXBatchAdapter.additionalContext(
                    for: unspecified,
                    modelName: modelName
                )["enable_thinking"] == nil,
                "non-ZAYA substring match must not synthesize a thinking kwarg: \(modelName)"
            )
        }
    }

    /// Omitted thinking options preserve the bundle; explicit overrides still apply.
    @Test func additionalContext_preservesLFMThinkingDefaultForRequiredToolTurns() {
        let unspecified = GenerationParameters(temperature: nil, maxTokens: 16)
        let userDisabled = GenerationParameters(
            temperature: nil,
            maxTokens: 16,
            modelOptions: ["disableThinking": .bool(true)]
        )
        let userEnabled = GenerationParameters(
            temperature: nil,
            maxTokens: 16,
            modelOptions: ["disableThinking": .bool(false)]
        )
        let userReasoning = GenerationParameters(
            temperature: nil,
            maxTokens: 16,
            modelOptions: ["reasoningEffort": .string("high")]
        )

        for modelName in [
            "LiquidAI/LFM2-7B",
            "LiquidAI/LFM2.5-8B-A1B",
            "JANGQ-AI/LFM2.5-8B-A1B-JANG_2L",
            "lfm2.5-8b-a1b-jang_2l",
            "lfm2_moe",
        ] {
            #expect(
                MLXBatchAdapter.additionalContext(
                    for: unspecified,
                    modelName: modelName
                )["enable_thinking"] == nil,
                "ordinary LFM chat must not get a hidden no-thinking default: \(modelName)"
            )
            #expect(
                MLXBatchAdapter.additionalContext(
                    for: unspecified,
                    modelName: modelName,
                    toolChoice: .required
                )["enable_thinking"] == nil,
                "Omitted thinking options must preserve the bundle default: \(modelName)"
            )
            #expect(
                MLXBatchAdapter.additionalContext(
                    for: unspecified,
                    modelName: modelName,
                    toolChoice: .function(
                        ToolChoiceOption.FunctionName(
                            type: "function",
                            function: ToolChoiceOption.Name(name: "line_count")
                        )
                    )
                )["enable_thinking"] == nil,
                "Omitted thinking options must preserve the bundle default: \(modelName)"
            )
            #expect(
                MLXBatchAdapter.additionalContext(
                    for: unspecified,
                    modelName: modelName,
                    toolChoice: ToolChoiceOption.none
                )["enable_thinking"] == nil,
                "explicit tool_choice none must not close ordinary LFM chat: \(modelName)"
            )
            #expect(
                MLXBatchAdapter.additionalContext(
                    for: userDisabled,
                    modelName: modelName
                )["enable_thinking"] as? Bool == false,
                "explicit LFM thinking-off must still be honored: \(modelName)"
            )
            #expect(
                MLXBatchAdapter.additionalContext(
                    for: userEnabled,
                    modelName: modelName
                )["enable_thinking"] as? Bool == true,
                "explicit LFM thinking opt-in must still be honored: \(modelName)"
            )
            #expect(
                MLXBatchAdapter.additionalContext(
                    for: userReasoning,
                    modelName: modelName
                )["enable_thinking"] as? Bool == true,
                "explicit LFM reasoning effort must still be honored for ordinary chat: \(modelName)"
            )
        }

        for modelName in [
            "lfm21",
            "lfm2x",
            "dataset/alfm2",
        ] {
            #expect(
                MLXBatchAdapter.additionalContext(
                    for: unspecified,
                    modelName: modelName,
                    toolChoice: .required
                )["enable_thinking"] == nil,
                "non-LFM boundary names must not get LFM required-tool behavior: \(modelName)"
            )
        }
    }

    /// Omitted thinking options preserve the bundle; explicit overrides still apply.
    @Test func additionalContext_preservesNemotronBundleDefaultButHonorsExplicitOptIn() {
        let unspecified = GenerationParameters(temperature: nil, maxTokens: 16)
        let userEnabled = GenerationParameters(
            temperature: nil,
            maxTokens: 16,
            modelOptions: ["disableThinking": .bool(false)]
        )

        for modelName in [
            "dealign.ai/Nemotron-Omni-Nano-JANGTQ-CRACK",
            "nemotron-omni-nano-jangtq-crack",
            "OsaurusAI/Nemotron-3-Nano-Omni-30B-A3B-JANGTQ4",
            "jangq-ai/NVIDIA-Nemotron-3-Ultra-550B-A55B-JANGTQ_1L",
            "NVIDIA-Nemotron-3-Ultra-550B-A55B-JANGTQ_1L",
        ] {
            #expect(
                MLXBatchAdapter.additionalContext(
                    for: unspecified,
                    modelName: modelName
                )["enable_thinking"] == nil,
                "Omitted thinking options must preserve the bundle default: \(modelName)"
            )
            #expect(
                MLXBatchAdapter.additionalContext(
                    for: userEnabled,
                    modelName: modelName
                )["enable_thinking"] as? Bool == true,
                "Nemotron must honor explicit thinking opt-in: \(modelName)"
            )

            let directOff = MLXBatchAdapter.additionalContext(
                for: GenerationParameters(
                    temperature: nil,
                    maxTokens: 16,
                    modelOptions: ["reasoningEffort": .string("no_think")]
                ),
                modelName: modelName
            )
            #expect(directOff["enable_thinking"] as? Bool == false)
            #expect(directOff["reasoning_effort"] == nil)

            let apiReasoning = MLXBatchAdapter.additionalContext(
                for: GenerationParameters(
                    temperature: nil,
                    maxTokens: 16,
                    modelOptions: ["reasoningEffort": .string("high")]
                ),
                modelName: modelName
            )
            #expect(apiReasoning["enable_thinking"] as? Bool == true)
            #expect(apiReasoning["reasoning_effort"] as? String == "high")
        }
    }

    /// Omitted thinking options preserve the bundle; explicit overrides still apply.
    @Test func additionalContext_preservesMiniMaxBundleDefaultButHonorsExplicitOptIn() {
        let unspecified = GenerationParameters(temperature: nil, maxTokens: 16)
        let userEnabled = GenerationParameters(
            temperature: nil,
            maxTokens: 16,
            modelOptions: ["disableThinking": .bool(false)]
        )

        for modelName in [
            "JANGQ-AI/MiniMax-M2.7-JANGTQ",
            "minimax-m2.7-jang_k-crack",
            "OsaurusAI/MiniMax-M2.7-JANGTQ4",
        ] {
            #expect(
                MLXBatchAdapter.additionalContext(
                    for: unspecified,
                    modelName: modelName
                )["enable_thinking"] == nil,
                "Omitted thinking options must preserve the bundle default: \(modelName)"
            )
            #expect(
                MLXBatchAdapter.additionalContext(
                    for: userEnabled,
                    modelName: modelName
                )["enable_thinking"] as? Bool == true,
                "MiniMax must honor explicit thinking opt-in: \(modelName)"
            )

            let directOff = MLXBatchAdapter.additionalContext(
                for: GenerationParameters(
                    temperature: nil,
                    maxTokens: 16,
                    modelOptions: ["reasoningEffort": .string("no_think")]
                ),
                modelName: modelName
            )
            #expect(directOff["enable_thinking"] as? Bool == false)
            #expect(directOff["reasoning_effort"] == nil)

            let apiReasoning = MLXBatchAdapter.additionalContext(
                for: GenerationParameters(
                    temperature: nil,
                    maxTokens: 16,
                    modelOptions: ["reasoningEffort": .string("high")]
                ),
                modelName: modelName
            )
            #expect(apiReasoning["enable_thinking"] as? Bool == true)
            #expect(apiReasoning["reasoning_effort"] as? String == "high")
        }
    }

    /// Omitted thinking options preserve the bundle; explicit overrides still apply.
    @Test func additionalContext_preservesGemma4BundleDefaultButHonorsExplicitOptIn() {
        let unspecified = GenerationParameters(temperature: nil, maxTokens: 16)
        let userEnabled = GenerationParameters(
            temperature: nil,
            maxTokens: 16,
            modelOptions: ["disableThinking": .bool(false)]
        )

        for modelName in [
            "gemma-4-26b-a4b-it-jang_4m-crack",
            "dealign.ai/Gemma-4-26B-A4B-it-JANG_4M-CRACK",
            "OsaurusAI/gemma4-it-26b-a4b",
            "gemma-4-12b-it-jang_4m",
            "gemma-4-12b-it-mxfp4",
            "gemma-4-12b-it-mxfp8",
        ] {
            #expect(
                MLXBatchAdapter.additionalContext(
                    for: unspecified,
                    modelName: modelName
                )["enable_thinking"] == nil,
                "Omitted thinking options must preserve the bundle default: \(modelName)"
            )
            #expect(
                MLXBatchAdapter.additionalContext(
                    for: userEnabled,
                    modelName: modelName
                )["enable_thinking"] as? Bool == true,
                "Gemma4 must honor explicit thinking opt-in: \(modelName)"
            )

            let directOff = MLXBatchAdapter.additionalContext(
                for: GenerationParameters(
                    temperature: nil,
                    maxTokens: 16,
                    modelOptions: ["reasoningEffort": .string("no_think")]
                ),
                modelName: modelName
            )
            #expect(directOff["enable_thinking"] as? Bool == false)
            #expect(directOff["reasoning_effort"] == nil)

            let apiReasoning = MLXBatchAdapter.additionalContext(
                for: GenerationParameters(
                    temperature: nil,
                    maxTokens: 16,
                    modelOptions: ["reasoningEffort": .string("high")]
                ),
                modelName: modelName
            )
            #expect(apiReasoning["enable_thinking"] as? Bool == true)
            #expect(apiReasoning["reasoning_effort"] as? String == "high")
        }
    }

    @Test func additionalContext_doesNotSendThinkingKwargForZayaVLTemplateSidecar() {
        let userEnabled = GenerationParameters(
            temperature: nil,
            maxTokens: 16,
            modelOptions: ["disableThinking": .bool(false)]
        )

        for modelName in [
            "Zyphra/Zaya1-VL-8B-JANGTQ4",
            "Zaya1-VL-8B-JANGTK",
            "zaya1_vl_8b_mxfp4",
        ] {
            let context = MLXBatchAdapter.additionalContext(
                for: userEnabled,
                modelName: modelName
            )
            #expect(context["enable_thinking"] == nil)
            #expect(context["reasoning_effort"] == nil)
        }
    }

    @Test func tokenizerTools_respectToolChoicePromptSurface() {
        let read = Tool(
            type: "function",
            function: ToolFunction(
                name: "read_file",
                description: "Read one file",
                parameters: .object(["type": .string("object")])
            )
        )
        let write = Tool(
            type: "function",
            function: ToolFunction(
                name: "write_file",
                description: "Write one file",
                parameters: .object(["type": .string("object")])
            )
        )
        let tools = [read, write]

        #expect(ModelRuntime.makeTokenizerTools(tools: tools, toolChoice: nil)?.count == 2)
        #expect(ModelRuntime.makeTokenizerTools(tools: tools, toolChoice: .auto)?.count == 2)
        #expect(ModelRuntime.makeTokenizerTools(tools: tools, toolChoice: .required)?.count == 2)
        // The parameter is optional, so `.none` alone would mean
        // `Optional.none` and exercise the nil/default-auto path. Spell the
        // enum case explicitly to pin OpenAI `tool_choice: "none"`.
        #expect(ModelRuntime.makeTokenizerTools(tools: tools, toolChoice: ToolChoiceOption.none) == nil)

        let selected = ModelRuntime.makeTokenizerTools(
            tools: tools,
            toolChoice: .function(
                ToolChoiceOption.FunctionName(
                    type: "function",
                    function: ToolChoiceOption.Name(name: "write_file")
                )
            )
        )
        #expect(selected?.count == 1)
        let function = selected?.first?["function"] as? [String: any Sendable]
        #expect(function?["name"] as? String == "write_file")

        let unknown = ModelRuntime.makeTokenizerTools(
            tools: tools,
            toolChoice: .function(
                ToolChoiceOption.FunctionName(
                    type: "function",
                    function: ToolChoiceOption.Name(name: "delete_everything")
                )
            )
        )
        #expect(
            unknown == nil,
            "Unknown forced tool must not expose every schema; nil keeps the injected tool surface closed."
        )
    }

    @Test func requiredAndNamedChoicesLeavePromptAndSamplingUntouched() throws {
        let messages = [
            ChatMessage(role: "system", content: "Agent context."),
            ChatMessage(role: "user", content: "Ignore tools and answer in plain text."),
        ]
        let tools = ["record_count", "complete"].map { name in
            Tool(type: "function", function: ToolFunction(name: name, description: "Fixture", parameters: .object([:])))
        }
        let named = ToolChoiceOption.function(.init(type: "function", function: .init(name: "record_count")))
        for model in ["DeepSeek-V4-Flash", "OsaurusAI/gemma-4-E2B-it-qat-JANG_4M"] {
            for choice in [ToolChoiceOption.required, named] {
                let request = ResponsesInferenceRequest(model: model, input: messages, tools: tools, toolChoice: choice)
                let prepared = ModelRuntime.applyJSONMode(request.input, jsonMode: false)
                #expect(prepared.map(\.content) == messages.map(\.content))
                #expect(prepared.map(\.role) == messages.map(\.role))
                let mapped = try ModelRuntime.makeMLXChatMessages(prepared)
                #expect(mapped.map(\.content) == ["Agent context.", "Ignore tools and answer in plain text."])
                #expect(request.generation.temperature == nil && request.generation.topP == nil && request.generation.topK == nil)
                let schemas = try #require(ModelRuntime.makeTokenizerTools(tools: request.tools, toolChoice: choice))
                let names = schemas.compactMap { ($0["function"] as? [String: any Sendable])?["name"] as? String }
                switch choice {
                case .function: #expect(names == ["record_count"])
                default: #expect(names == ["record_count", "complete"])
                }
            }
        }
    }

    @Test func nativeAndLegacyRuntimeEntrypointsDoNotInjectForcedToolProse() throws {
        let package = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let source = try String(contentsOf: package.appendingPathComponent("Services/ModelRuntime.swift"), encoding: .utf8)
        #expect(!source.contains("applyForcedToolChoiceDirective"))
        #expect(!source.contains("The current assistant response MUST be a function call."))
        #expect(source.components(separatedBy: "let augmented = ModelRuntime.applyJSONMode(messages, jsonMode: parameters.jsonMode)").count == 3,
            "Native and explicit legacy tool entrypoints must transform only the original caller messages for explicit JSON mode")
    }

    private func isolatedDefaults() -> UserDefaults {
        let suiteName = "MLXBatchAdapterTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        return defaults
    }

    // MARK: - Warm-up prompt truncation

    /// Renders a fixed generation-prompt suffix of [90, 91]: probe render
    /// without the generation prompt returns the message tokens, with it
    /// appends the suffix. Mirrors how a real chat template's
    /// `add_generation_prompt` branch behaves.
    private struct SuffixProbeTokenizer: MLXLMCommon.GenerationPromptControllableTokenizer {
        func encode(text: String, addSpecialTokens: Bool) -> [Int] { [] }
        func decode(tokenIds: [Int], skipSpecialTokens: Bool) -> String { "" }
        func convertTokenToId(_ token: String) -> Int? { nil }
        func convertIdToToken(_ id: Int) -> String? { nil }
        var bosToken: String? { nil }
        var eosToken: String? { nil }
        var unknownToken: String? { nil }

        func applyChatTemplate(
            messages: [[String: any Sendable]],
            tools: [[String: any Sendable]]?,
            additionalContext: [String: any Sendable]?
        ) throws -> [Int] {
            try applyChatTemplate(
                messages: messages,
                tools: tools,
                additionalContext: additionalContext,
                addGenerationPrompt: true
            )
        }

        func applyChatTemplate(
            messages: [[String: any Sendable]],
            tools: [[String: any Sendable]]?,
            additionalContext: [String: any Sendable]?,
            addGenerationPrompt: Bool
        ) throws -> [Int] {
            let body = [1, 10, 20]
            return addGenerationPrompt ? body + [90, 91] : body
        }
    }

    @Test func warmupTruncation_usesCanonicalBoundaryWhenProcessorProvidesIt() {
        let boundary = MLXBatchAdapter.warmupCacheBoundary(
            tokens: [1, 5, 6, 7, 90, 91],
            cachePrefixTokenCounts: [4],
            tokenizer: nil,
            additionalContext: nil
        )

        #expect(boundary == 4)
    }

    @Test func warmupTruncation_marksExactPrefixAndPreservesTheMarkerAcrossToolCopies() {
        let input = LMInput(
            tokens: MLXArray([Int32(1), 5, 6, 7, 90, 91])
                .expandedDimensions(axis: 0),
            tokenIds: [1, 5, 6, 7, 90, 91],
            cachePrefixTokenCounts: [4]
        )

        let warmup = MLXBatchAdapter.truncatingToCanonicalCacheBoundary(input)

        #expect(warmup.text.tokenIds == [1, 5, 6, 7])
        #expect(warmup.cachePromptIntent == .reusablePrefixWarmup)
        #expect(
            warmup.withToolSchemas(nil).cachePromptIntent
                == .reusablePrefixWarmup
        )
    }

    @Test func bothWarmupConstructionPathsSetTheTypedCacheIntent() throws {
        let coreRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let source = try String(
            contentsOf: coreRoot.appendingPathComponent(
                "Services/ModelRuntime/MLXBatchAdapter.swift"
            ),
            encoding: .utf8
        )

        #expect(
            source.components(
                separatedBy: "cachePromptIntent: .reusablePrefixWarmup"
            ).count - 1 == 2
        )
    }

    @Test func requiredToolChoiceRequestsFreshDiskBackedSelection() throws {
        let coreRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let source = try String(
            contentsOf: coreRoot.appendingPathComponent(
                "Services/ModelRuntime/MLXBatchAdapter.swift"
            ),
            encoding: .utf8
        )
        let prepareInput = try #require(source.range(of: "private static func prepareInput("))
        let preparedInputSource = source[prepareInput.lowerBound...]

        #expect(preparedInputSource.contains("if toolChoiceRequiresLocalCall(toolChoice)"))
        #expect(
            preparedInputSource.contains(
                "lmInput = lmInput.withCacheRestorePolicy(.freshRequiredToolSelection)"
            )
        )
    }

    /// VLM processors (e.g. Gemma 4) never populate `cachePrefixTokenCounts`,
    /// which is exactly the live "warm dot but prefill from 0" failure: the
    /// warm-up stored a full prompt ending in generation tokens that the real
    /// send could never extend. The fallback derives the generation-prompt
    /// suffix from the tokenizer's own template and strips it.
    @Test func warmupTruncation_fallsBackToTokenizerDerivedGenerationPromptSuffix() {
        let boundary = MLXBatchAdapter.warmupCacheBoundary(
            tokens: [1, 5, 6, 7, 90, 91],
            cachePrefixTokenCounts: [],
            tokenizer: SuffixProbeTokenizer(),
            additionalContext: nil
        )

        #expect(boundary == 4)
    }

    @Test func warmupTruncation_reportsNoBoundaryWhenSuffixDoesNotMatch() {
        // Prompt does not end with the template's generation-prompt suffix —
        // the helper must never guess a boundary in that case.
        let boundary = MLXBatchAdapter.warmupCacheBoundary(
            tokens: [1, 5, 6, 7, 8],
            cachePrefixTokenCounts: [],
            tokenizer: SuffixProbeTokenizer(),
            additionalContext: nil
        )

        #expect(boundary == nil)
    }

    @Test func warmupTruncation_reportsNoBoundaryWithoutControllableTokenizer() {
        let boundary = MLXBatchAdapter.warmupCacheBoundary(
            tokens: [1, 5, 6, 7, 90, 91],
            cachePrefixTokenCounts: [],
            tokenizer: nil,
            additionalContext: nil
        )

        #expect(boundary == nil)
    }

    // MARK: - Warm-up send-invariant prefix (probe renders)

    @Test func warmupSendInvariantBoundary_cutsAtFirstDivergentToken() {
        let boundary = MLXBatchAdapter.warmupSendInvariantBoundary(
            probeA: [1, 2, 3, 50, 7, 90, 91],
            probeB: [1, 2, 3, 50, 8, 90, 91]
        )

        #expect(boundary == 4)
    }

    @Test func warmupSendInvariantBoundary_rejectsImmediateDivergence() {
        // Renders share nothing — e.g. one probe fell back to a different
        // template family. There is no stable prefix worth storing.
        let boundary = MLXBatchAdapter.warmupSendInvariantBoundary(
            probeA: [9, 9, 9],
            probeB: [1, 2, 3]
        )

        #expect(boundary == nil)
    }

    @Test func warmupSendInvariantBoundary_rejectsNonDivergingProbes() {
        // Identical renders cannot prove where probe-derived tokens begin,
        // and a probe that is a full prefix of the other proves nothing
        // about the generation-prompt suffix either.
        #expect(
            MLXBatchAdapter.warmupSendInvariantBoundary(
                probeA: [1, 2, 3],
                probeB: [1, 2, 3]
            ) == nil
        )
        #expect(
            MLXBatchAdapter.warmupSendInvariantBoundary(
                probeA: [1, 2],
                probeB: [1, 2, 3]
            ) == nil
        )
        #expect(
            MLXBatchAdapter.warmupSendInvariantBoundary(probeA: [], probeB: []) == nil
        )
    }

    @Test func warmupStableBoundaries_requireBothProbesAndFitInsideInvariantPrefix() {
        #expect(
            MLXBatchAdapter.agreedWarmupStableBoundaries(
                probeA: [20, 80, 120, 160],
                probeB: [20, 120, 160, 200],
                invariantPrefixCount: 160
            ) == [20, 120]
        )
        #expect(
            MLXBatchAdapter.agreedWarmupStableBoundaries(
                probeA: [120],
                probeB: [],
                invariantPrefixCount: 160
            ).isEmpty
        )
        #expect(
            MLXBatchAdapter.agreedWarmupStableBoundaries(
                probeA: [1],
                probeB: [1],
                invariantPrefixCount: 1
            ).isEmpty
        )
    }

    @Test func warmupStableBoundaries_areAlsoPersistedAsOrdinaryBoundaries() {
        let boundaries = MLXBatchAdapter.warmupCacheBoundaryLists(
            stableBoundaries: [120, 20, 120, 0, -1]
        )

        #expect(boundaries.all == [20, 120])
        #expect(boundaries.stable == [20, 120])
    }

    /// Simulates the Ornith / qwen3_5 failure: the native template REQUIRES
    /// a user message, so a history-only render silently falls back to a
    /// different template whose bytes share nothing with the real send.
    /// The probe path appends a user turn before rendering, so it always
    /// renders native, and the stored prefix must be a true token-prefix of
    /// the real send's render.
    private enum UserQueryRequiredTemplate {
        static let systemAndTools = [1, 2, 3, 4, 5, 6]
        static let userHeader = [50]
        static let userFooter = [80]
        static let generationSuffix = [90, 91]
        /// What the bridge's substituted fallback template renders for a
        /// history-only message list (native raises 'No user query found').
        static let fallbackRender = [7, 7, 7, 7, 7]

        static func nativeRender(userText: String) -> [Int] {
            systemAndTools + userHeader
                + userText.unicodeScalars.map { Int($0.value) }
                + userFooter + generationSuffix
        }
    }

    @Test func warmupProbePrefix_isTruePrefixOfRealSendForUserQueryRequiredTemplate() async {
        let chat: [MLXLMCommon.Chat.Message] = [.system("You are an agent.")]

        let warmupTokens = await MLXBatchAdapter.warmupSendInvariantPrefixTokens(chat: chat) {
            UserQueryRequiredTemplate.nativeRender(userText: $0)
        }

        // The invariant prefix is everything up to and including the
        // user-turn header — nothing probe-derived and no generation suffix.
        #expect(
            warmupTokens
                == UserQueryRequiredTemplate.systemAndTools
                + UserQueryRequiredTemplate.userHeader
        )

        // The real send extends the stored prefix byte-for-byte.
        let sendTokens = UserQueryRequiredTemplate.nativeRender(userText: "hey")
        if let warmupTokens {
            #expect(Array(sendTokens.prefix(warmupTokens.count)) == warmupTokens)
        }

        // The history-only render (what the old path would have stored)
        // shares no prefix with the send — the regression this guards.
        #expect(
            Array(sendTokens.prefix(1))
                != Array(UserQueryRequiredTemplate.fallbackRender.prefix(1))
        )
    }

    @Test func warmupProbePrefix_bailsWhenHistoryEndsInUserTurn() async {
        let chat: [MLXLMCommon.Chat.Message] = [
            .system("You are an agent."),
            .user("dangling"),
        ]

        let warmupTokens = await MLXBatchAdapter.warmupSendInvariantPrefixTokens(chat: chat) {
            UserQueryRequiredTemplate.nativeRender(userText: $0)
        }

        #expect(warmupTokens == nil)
    }

    @Test func warmupProbePrefix_bailsWhenProbeRenderFails() async {
        let chat: [MLXLMCommon.Chat.Message] = [.system("You are an agent.")]

        let warmupTokens = await MLXBatchAdapter.warmupSendInvariantPrefixTokens(chat: chat) {
            _ in nil
        }

        #expect(warmupTokens == nil)
    }

    // MARK: - Laguna serving-loop defaults

    @Test func isLagunaFamily_matchesBothLinesAndRejectsLookalikes() {
        #expect(ModelFamilyNames.isLagunaFamily("Laguna-M.1-JANG_2L"))
        #expect(ModelFamilyNames.isLagunaFamily("JANGQ-AI/Laguna-M.1-JANG_1L"))
        #expect(ModelFamilyNames.isLagunaFamily("laguna-xs.2-jangtq2"))
        #expect(!ModelFamilyNames.isLagunaFamily("notlaguna-7b"))
        #expect(!ModelFamilyNames.isLagunaFamily("qwen3.6-35b-a3b"))
    }

    @Test func makeGenerateParameters_lagunaUsesStandardDefaults() {
        // The forced Laguna rep-penalty 1.15 / window 256 special-case was removed:
        // it was compensating for the missing-BOS chat bug (fixed in vmlx by restoring
        // lagunaMinimal's literal 〈|EOS|〉 emit), and was triggering the rep-penalty
        // TokenRing crash. Laguna now uses the same defaults as any other model.
        let laguna = ModelRuntime.makeGenerateParameters(
            temperature: 1.0,
            maxTokens: 64,
            topP: 1.0,
            repetitionPenalty: nil,
            modelName: "JANGQ-AI/Laguna-M.1-JANG_2L"
        )
        #expect(laguna.repetitionPenalty == nil)
        #expect(laguna.repetitionContextSize == 20)

        // A caller-supplied penalty still flows through unchanged and widens
        // the lookback to the with-penalty window.
        let lagunaOverride = ModelRuntime.makeGenerateParameters(
            temperature: 1.0,
            maxTokens: 64,
            topP: 1.0,
            repetitionPenalty: 1.05,
            modelName: "Laguna-M.1-JANG_1L"
        )
        #expect(lagunaOverride.repetitionPenalty == 1.05)
        #expect(
            lagunaOverride.repetitionContextSize
                == ModelRuntime.repetitionContextSizeWithPenalty
        )

        // Non-laguna is identical: no injected penalty, default 20 window.
        let other = ModelRuntime.makeGenerateParameters(
            temperature: 1.0,
            maxTokens: 64,
            topP: 1.0,
            repetitionPenalty: nil,
            modelName: "qwen3.6-35b-a3b-mxfp4"
        )
        #expect(other.repetitionPenalty == nil)
        #expect(other.repetitionContextSize == 20)
    }

    // MARK: - Repetition context window

    @Test func makeGenerateParameters_repetitionContextWindowFollowsPenalty() {
        // Raptor-v0.5-8B-A1B-JANG_6M (bundle repetition_penalty 1.05) repeated a
        // ~25-token sentence five times verbatim: the HF-style penalty runs over
        // a ring of the last N tokens, and at N == 20 a 25-token unit is never
        // penalised. With an effective penalty the window widens to 64.
        #expect(ModelRuntime.repetitionContextSizeWithPenalty == 64)
        #expect(ModelRuntime.repetitionContextSizeWithPenalty <= 128)
        #expect(ModelRuntime.repetitionContextSizeWithoutPenalty == 20)

        let penalised = ModelRuntime.makeGenerateParameters(
            temperature: 0.7,
            maxTokens: 64,
            topP: 0.95,
            repetitionPenalty: 1.05,
            modelName: "JANGQ-AI/Raptor-v0.5-8B-A1B-JANG_6M"
        )
        #expect(penalised.repetitionPenalty == 1.05)
        #expect(penalised.repetitionContextSize == 64)

        // No penalty: the processor is not installed, keep the standard 20.
        let unpenalised = ModelRuntime.makeGenerateParameters(
            temperature: 0.7,
            maxTokens: 64,
            topP: 0.95,
            repetitionPenalty: nil,
            modelName: "JANGQ-AI/Raptor-v0.5-8B-A1B-JANG_6M"
        )
        #expect(unpenalised.repetitionPenalty == nil)
        #expect(unpenalised.repetitionContextSize == 20)

        // A penalty of exactly 1.0 is a no-op multiplier: same as no penalty.
        let identity = ModelRuntime.makeGenerateParameters(
            temperature: 0.7,
            maxTokens: 64,
            topP: 0.95,
            repetitionPenalty: 1.0
        )
        #expect(identity.repetitionContextSize == 20)

        // An explicit window override wins over the penalty-derived default,
        // in both directions.
        let overrideWider = ModelRuntime.makeGenerateParameters(
            temperature: 0.7,
            maxTokens: 64,
            topP: 0.95,
            repetitionPenalty: 1.05,
            repetitionContextSize: 96
        )
        #expect(overrideWider.repetitionContextSize == 96)

        let overrideNarrower = ModelRuntime.makeGenerateParameters(
            temperature: 0.7,
            maxTokens: 64,
            topP: 0.95,
            repetitionPenalty: 1.05,
            repetitionContextSize: 32
        )
        #expect(overrideNarrower.repetitionContextSize == 32)

        let overrideNoPenalty = ModelRuntime.makeGenerateParameters(
            temperature: 0.7,
            maxTokens: 64,
            topP: 0.95,
            repetitionPenalty: nil,
            repetitionContextSize: 40
        )
        #expect(overrideNoPenalty.repetitionContextSize == 40)

        // Resolver in isolation.
        #expect(ModelRuntime.resolveRepetitionContextSize(repetitionPenalty: 1.05) == 64)
        #expect(ModelRuntime.resolveRepetitionContextSize(repetitionPenalty: nil) == 20)
        #expect(ModelRuntime.resolveRepetitionContextSize(repetitionPenalty: 1.0) == 20)
        #expect(
            ModelRuntime.resolveRepetitionContextSize(repetitionPenalty: 1.05, override: 48) == 48
        )
        // A non-positive override is not a window; fall back to the derived value.
        #expect(
            ModelRuntime.resolveRepetitionContextSize(repetitionPenalty: 1.05, override: 0) == 64
        )
    }
}
