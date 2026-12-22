//
//  LocalRuntimeBackendTests.swift
//  OsaurusCoreTests
//
//  Verifies local runtime choice resolution (OSAURUS_ENGINE env var >
//  per-model override > global setting > .automatic), compile-time TREX link
//  detection, UserDefaults persistence round-trip & forward-compatible decoding,
//  and Sendable value-type integrity across all local engine seam domains.
//

import Foundation
@preconcurrency import MLXLMCommon
import Testing

@testable import OsaurusCore

#if canImport(TrexLM)
import TrexLM
#endif

struct LocalRuntimeBackendTests {

    private func makeIsolatedDefaults() -> (defaults: UserDefaults, suiteName: String) {
        let suiteName = "ai.osaurus.tests.localRuntimeBackend.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        return (defaults, suiteName)
    }

    @Test func automaticResolvesToVMLXOnEveryPlatformUntilTrexIsTrusted() {
        #expect(LocalRuntimeBackendPolicy.trexTrustedPlatforms.isEmpty)
        for platform in LocalRuntimePlatform.allCases {
            #expect(LocalRuntimeBackendPolicy.automaticEngine(platform: platform) == .vmlx)
            let resolution = LocalRuntimeBackendPolicy.resolveDetailed(
                modelId: "org/model",
                modelName: "model",
                settings: LocalRuntimeBackendSettings(defaultChoice: .automatic),
                environment: [:],
                trexLinked: true,
                platform: platform
            )
            #expect(resolution.requested == .vmlx)
            #expect(resolution.effective == .vmlx)
            #expect(resolution.source == .automatic)
            #expect(!resolution.fellBackBecauseTrexUnlinked)
        }
    }

    @Test func precedenceOrderEnvOverPerModelOverGlobalOverAutomatic() {
        var settings = LocalRuntimeBackendSettings(defaultChoice: .automatic)

        // 4. Automatic fallback
        #expect(
            LocalRuntimeBackendPolicy.resolve(
                modelId: "org/a",
                modelName: "a",
                settings: settings,
                environment: [:],
                trexLinked: true
            ) == .vmlx
        )

        // 3. Global setting beats .automatic
        settings.defaultChoice = .trex
        let globalRes = LocalRuntimeBackendPolicy.resolveDetailed(
            modelId: "org/a",
            modelName: "a",
            settings: settings,
            environment: [:],
            trexLinked: true
        )
        #expect(globalRes.effective == .trex)
        #expect(globalRes.source == .globalSetting)

        // 2. Per-model override beats global setting (both modelId and modelName lookup)
        settings.modelOverrides["org/a"] = .vmlx
        settings.modelOverrides["short-b"] = .vmlx
        let perModelById = LocalRuntimeBackendPolicy.resolveDetailed(
            modelId: "org/a",
            modelName: "a",
            settings: settings,
            environment: [:],
            trexLinked: true
        )
        #expect(perModelById.effective == .vmlx)
        #expect(perModelById.source == .perModelOverride)

        let perModelByName = LocalRuntimeBackendPolicy.resolveDetailed(
            modelId: "org/short-b",
            modelName: "short-b",
            settings: settings,
            environment: [:],
            trexLinked: true
        )
        #expect(perModelByName.effective == .vmlx)
        #expect(perModelByName.source == .perModelOverride)

        // 1. OSAURUS_ENGINE env var beats per-model override AND global setting
        let envForcesTrex = LocalRuntimeBackendPolicy.resolveDetailed(
            modelId: "org/a",
            modelName: "a",
            settings: settings,
            environment: [LocalRuntimeBackendPolicy.envVarName: "  TREX \n"],
            trexLinked: true
        )
        #expect(envForcesTrex.effective == .trex)
        #expect(envForcesTrex.source == .environmentOverride)

        let envForcesVmlx = LocalRuntimeBackendPolicy.resolveDetailed(
            modelId: "org/unlisted",
            modelName: "unlisted",
            settings: settings,
            environment: [LocalRuntimeBackendPolicy.envVarName: "vmlx"],
            trexLinked: true
        )
        #expect(envForcesVmlx.effective == .vmlx)
        #expect(envForcesVmlx.source == .environmentOverride)

        // Unrecognized or empty env var is ignored and falls through to normal precedence
        let ignoredEnv = LocalRuntimeBackendPolicy.resolveDetailed(
            modelId: "org/unlisted",
            modelName: "unlisted",
            settings: settings,
            environment: [LocalRuntimeBackendPolicy.envVarName: "unknown-engine"],
            trexLinked: true
        )
        #expect(ignoredEnv.effective == .trex)
        #expect(ignoredEnv.source == .globalSetting)
    }

    @Test func trexSelectionFallsBackToVMLXWhenTrexIsNotLinked() {
        let settings = LocalRuntimeBackendSettings(
            defaultChoice: .trex,
            modelOverrides: ["org/a": .trex]
        )
        let fromPerModel = LocalRuntimeBackendPolicy.resolveDetailed(
            modelId: "org/a",
            modelName: "a",
            settings: settings,
            environment: [:],
            trexLinked: false
        )
        #expect(fromPerModel.requested == .trex)
        #expect(fromPerModel.effective == .vmlx)
        #expect(fromPerModel.source == .perModelOverride)
        #expect(fromPerModel.fellBackBecauseTrexUnlinked)

        let fromEnv = LocalRuntimeBackendPolicy.resolveDetailed(
            modelId: "org/a",
            modelName: "a",
            settings: LocalRuntimeBackendSettings(defaultChoice: .vmlx),
            environment: [LocalRuntimeBackendPolicy.envVarName: "trex"],
            trexLinked: false
        )
        #expect(fromEnv.requested == .trex)
        #expect(fromEnv.effective == .vmlx)
        #expect(fromEnv.source == .environmentOverride)
        #expect(fromEnv.fellBackBecauseTrexUnlinked)
    }

    @Test func isTrexLinkedMatchesCompileTimeAvailability() {
        #if canImport(TrexLM)
            #expect(LocalInferenceEngineChoice.isTrexLinked == true)
            #expect(LocalRuntimeBackends.isTrexLinked == true)
        #else
            #expect(LocalInferenceEngineChoice.isTrexLinked == false)
            #expect(LocalRuntimeBackends.isTrexLinked == false)
        #endif
    }

    @Test func userDefaultsPersistenceRoundTripAndForwardCompatibility() throws {
        let (defaults, suiteName) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = LocalRuntimeBackendStore(userDefaults: defaults)
        #expect(store.settings() == LocalRuntimeBackendSettings())

        store.update {
            $0.defaultChoice = .trex
            $0.trexMemory = .ssd
            $0.trexSpeculation = .off
            $0.trexNgramPlacement = .ram
            $0.trexAccelerator = .aneCoreml
        }
        store.setOverride(.vmlx, modelId: "org/a")
        store.setOverride(.trex, modelId: "org/b")

        // A fresh store pointing at the same UserDefaults suite must read back the exact values.
        let reloaded = LocalRuntimeBackendStore(userDefaults: defaults).settings()
        #expect(reloaded.defaultChoice == .trex)
        #expect(reloaded.trexMemory == .ssd)
        #expect(reloaded.trexSpeculation == .off)
        #expect(reloaded.trexNgramPlacement == .ram)
        #expect(reloaded.trexAccelerator == .aneCoreml)
        #expect(reloaded.modelOverrides == ["org/a": .vmlx, "org/b": .trex])
        #expect(reloaded.trexLoadSignature == "ssd/off/ram/ane-coreml")

        // Removing one override preserves the others.
        store.setOverride(nil, modelId: "org/a")
        let afterRemove = LocalRuntimeBackendStore(userDefaults: defaults).settings()
        #expect(afterRemove.modelOverrides == ["org/b": .trex])

        // Reset restores defaults and clears stored payload.
        store.reset()
        #expect(LocalRuntimeBackendStore(userDefaults: defaults).settings() == LocalRuntimeBackendSettings())

        // Forward-compatible decoding: unknown future enum values fall back per field
        // without discarding valid sibling fields.
        let futureJSON = Data(
            #"{"defaultChoice":"future_engine","trexMemory":"ram","trexNgramPlacement":"hbm","trexAccelerator":"metal","modelOverrides":{}}"#
                .utf8
        )
        defaults.set(futureJSON, forKey: LocalRuntimeBackendStore.defaultsKey)
        let tolerant = LocalRuntimeBackendStore(userDefaults: defaults).settings()
        #expect(tolerant.defaultChoice == .automatic)
        #expect(tolerant.trexMemory == .ram)
        #expect(tolerant.trexNgramPlacement == .auto)
        #expect(tolerant.trexAccelerator == .metal)
    }

    @Test func backendSeamDomainTypesPreservePayloads() {
        let chat = LocalChatMessage(
            role: .assistant,
            content: "hello",
            reasoningContent: "step 1",
            toolCalls: [.init(id: "call_1", name: "read_file", argumentsJSON: #"{"path":"README.md"}"#)],
            toolCallId: nil,
            mediaAttachments: [.imageURL(URL(fileURLWithPath: "/tmp/frame.png"))]
        )
        #expect(chat.mediaCount == 1)
        #expect(chat.toolCalls.first?.argumentsJSON == #"{"path":"README.md"}"#)

        let embed = LocalEmbeddingRequest(
            modelId: "mlx-community/Qwen3-Embedding-0.6B-4bit-DWQ",
            directory: URL(fileURLWithPath: "/tmp/embed"),
            texts: ["query text"],
            role: .query,
            pooling: .lastToken,
            dimensions: 512
        )
        #expect(embed.role == .query)
        #expect(embed.pooling == .lastToken)
        #expect(embed.dimensions == 512)

        let decision = LocalDecisionRequest(
            directory: URL(fileURLWithPath: "/tmp/decision"),
            state: .object(["screen": .string("home")]),
            question: .object(["type": .string("bool")])
        )
        #expect(decision.images.isEmpty)

        let nerSpan = LocalPrivacyNERSpan(
            category: .person,
            rawLabel: "PERSON",
            characterRange: 0 ..< 5,
            confidence: 0.98,
            unkFraction: 0.0
        )
        #expect(nerSpan.category == .person)

        let inspection = LocalBundleInspection(
            directory: URL(fileURLWithPath: "/tmp/model"),
            modelType: "deepseek_v4",
            format: .janght,
            supportedEngines: [.vmlx, .trex],
            modalities: LocalBundleModalities(text: true, vision: true),
            totalWeightBytes: 90_000_000_000,
            gpuResidentWeightBytes: 62_000_000_000,
            ssdResidentBytes: 28_000_000_000,
            routedExpertBytes: 50_000_000_000,
            speculation: LocalBundleSpeculationCapability(supportsNativeMTP: true, bundledDrafterKind: "dspark"),
            reasoning: LocalBundleReasoningCapability(supportsThinking: true, hasEnableThinkingKwarg: true, defaultThinkingOn: true)
        )
        #expect(inspection.ssdResidentBytes == 28_000_000_000)
        #expect(inspection.routedExpertBytes == 50_000_000_000)
        #expect(inspection.reasoning.isToggleableThinking)

        let telemetry = LocalMemoryTelemetry(
            activeGPUBytes: 4_000_000_000,
            residentWeightBytes: 6_000_000_000,
            wiredResidencyBytes: 3_000_000_000
        )
        #expect(telemetry.wiredResidencyBytes == 3_000_000_000)

        let loadReq = LocalModelLoadRequest(
            modelId: "org/model",
            modelName: "model",
            directory: URL(fileURLWithPath: "/tmp/model"),
            keepCacheInRAMOverride: true,
            allowCacheReconfigure: false
        )
        #expect(loadReq.keepCacheInRAMOverride == true)
        #expect(loadReq.allowCacheReconfigure == false)

        // New MoE + tool capability fields default safely and round-trip when set.
        #expect(inspection.supportsTools == true)
        #expect(inspection.toolCallSyntax == nil)
        #expect(inspection.isMoE == false)
        #expect(inspection.supportsExpertOffload == false)
        #expect(inspection.moeLayerCount == 0)
        #expect(inspection.expertsPerLayer == 0)
        #expect(inspection.expertsTopK == 0)
        #expect(inspection.expertStagingBytes == 0)

        let moeInspection = LocalBundleInspection(
            directory: URL(fileURLWithPath: "/tmp/moe"),
            modelType: "deepseek_v4",
            format: .janght,
            supportedEngines: [.trex],
            supportsTools: false,
            toolCallSyntax: nil,
            isMoE: true,
            supportsExpertOffload: true,
            moeLayerCount: 60,
            expertsPerLayer: 256,
            expertsTopK: 8,
            expertStagingBytes: 128_000_000
        )
        #expect(moeInspection.supportsTools == false)
        #expect(moeInspection.isMoE == true)
        #expect(moeInspection.supportsExpertOffload == true)
        #expect(moeInspection.moeLayerCount == 60)
        #expect(moeInspection.expertsPerLayer == 256)
        #expect(moeInspection.expertsTopK == 8)
        #expect(moeInspection.expertStagingBytes == 128_000_000)
    }

    #if canImport(TrexLM)
    @Test func trexBundleInspectorMapsDenseFormatToolsAndMoEFields() {
        #expect(TrexBundleInspector.mapFormat("dense") == .safetensors)

        let modalities = TrexModalities(
            text: .presentOnDisk,
            vision: .absent,
            video: .absent,
            audio: .absent,
            engram: .absent
        )
        let baseRaw = TrexBundleInspection(
            supported: true,
            blockReason: nil,
            modelType: "qwen3_moe",
            weightFormat: "dense",
            kind: "text",
            modalities: modalities,
            totalWeightBytes: 40_000_000_000,
            ssdResidentBytes: 0,
            routedExpertBytes: 30_000_000_000,
            isMoe: true,
            supportsExpertOffload: true,
            moeLayerCount: 48,
            expertsPerLayer: 128,
            expertsTopK: 8,
            expertStagingBytes: 64_000_000,
            supportsGrammar: true,
            supportsThinking: false,
            thinkingToggleable: false,
            preservesOmittedThinking: false,
            reasoningEfforts: [],
            toolCallSyntax: nil,
            speculationNativeMtp: false,
            speculationBundledDrafter: "lilicorr",
            contextLength: 32768,
            defaultSamplingJson: nil
        )
        let baseMapped = TrexBundleInspector.mapInspection(
            baseRaw,
            directory: URL(fileURLWithPath: "/tmp/qwen3-moe-base")
        )
        #expect(baseMapped.format == LocalBundleFormat.safetensors)
        #expect(baseMapped.supportsTools == false)
        #expect(baseMapped.toolCallSyntax == nil)
        #expect(baseMapped.isMoE == true)
        #expect(baseMapped.supportsExpertOffload == true)
        #expect(baseMapped.moeLayerCount == 48)
        #expect(baseMapped.expertsPerLayer == 128)
        #expect(baseMapped.expertsTopK == 8)
        #expect(baseMapped.expertStagingBytes == 64_000_000)

        var instructRaw = baseRaw
        instructRaw.toolCallSyntax = "json_xml"
        let instructMapped = TrexBundleInspector.mapInspection(
            instructRaw,
            directory: URL(fileURLWithPath: "/tmp/qwen3-moe-instruct")
        )
        #expect(instructMapped.supportsTools == true)
        #expect(instructMapped.toolCallSyntax == "json_xml")
    }
    #endif

    @Test func serverControllerReloadTriggersRespectTrexPrefillDepthAndVMLXOnlyFields() {
        let base = VMLXServerRuntimeSettings()

        var prefillChanged = base
        prefillChanged.concurrency.prefillStepSize = 1024
        #expect(ServerController.nonSpeculativeLoadInputsRequireRefresh(previous: base, next: prefillChanged))
        #expect(ServerController.trexNonSpeculativeLoadInputsRequireRefresh(previous: base, next: prefillChanged))

        var depthPrev = VMLXServerMTPSettings(mode: .forceOn, explicitDepth: 1)
        var depthNext = VMLXServerMTPSettings(mode: .forceOn, explicitDepth: 3)
        #expect(!ServerController.mtpLoadInputsChanged(previous: depthPrev, next: depthNext))
        #expect(
            ServerController.mtpLoadInputsChanged(
                previous: depthPrev,
                next: depthNext,
                includeTrexExplicitDepth: true
            )
        )
        depthPrev.explicitDepth = nil
        depthNext.explicitDepth = nil
        #expect(
            !ServerController.mtpLoadInputsChanged(
                previous: depthPrev,
                next: depthNext,
                includeTrexExplicitDepth: true
            )
        )

        // All 10 vMLX-only fields must NOT force a TREX cold reload when only TREX models are resident.
        var vmlxOnly = base
        vmlxOnly.multimodal.enableVideo.toggle()
        vmlxOnly.multimodal.requireMediaSaltForCache.toggle()
        vmlxOnly.performance = VMLXServerPerformanceSettings(deepseekV4ActivationQAT: true)
        vmlxOnly.memorySafety.keepModelInMemory.toggle()
        vmlxOnly.memorySafety.customAllocatorCacheBytes = 256 << 20
        vmlxOnly.memorySafety.failClosedWhenEstimateUnknown.toggle()
        vmlxOnly.cache.enableSSMReDerive.toggle()
        vmlxOnly.cache.storedKVCodec = .turboQuant
        vmlxOnly.cache.pagedKV.maxBlocks = 512
        vmlxOnly.cache.prefix.ttlMinutes = 15
        #expect(ServerController.nonSpeculativeLoadInputsRequireRefresh(previous: base, next: vmlxOnly))
        #expect(!ServerController.trexNonSpeculativeLoadInputsRequireRefresh(previous: base, next: vmlxOnly))

        // TREX-consumed changes still force a TREX reload.
        var tiedHead = base
        tiedHead.performance = VMLXServerPerformanceSettings(tiedHeadCodec: .q8)
        #expect(ServerController.trexNonSpeculativeLoadInputsRequireRefresh(previous: base, next: tiedHead))

        var audio = base
        audio.multimodal.enableAudio.toggle()
        #expect(ServerController.trexNonSpeculativeLoadInputsRequireRefresh(previous: base, next: audio))
    }

    @Test func ssdResidencyRecognizesGemma4EngramMarkersAndStandaloneNGramTableSidecar() throws {
        #expect(ModelSSDResidency.isSSDResidentTensor("model.embed_tokens_per_layer.weight"))
        #expect(ModelSSDResidency.isSSDResidentTensor("model.engram_table.weight"))
        #expect(ModelSSDResidency.isSSDResidentTensor("model.layers.0.engram.weight"))
        #expect(ModelSSDResidency.isSSDResidentTensor("model.layers.0.hash_embeddings.weight"))
        #expect(!ModelSSDResidency.isSSDResidentTensor("model.layers.0.mlp.gate_proj.weight"))

        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("osaurus-ngram-sidecar-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let config: [String: Any] = [
            "model_type": "qwen4_moe",
            "ngram_table": ["file": "ngram_table.bin"],
        ]
        try JSONSerialization.data(withJSONObject: config)
            .write(to: dir.appendingPathComponent("config.json"))
        let header: [String: Any] = [
            "model.layers.0.mlp.gate.weight": ["dtype": "U8", "shape": [16], "data_offsets": [0, 16]]
        ]
        let headerBytes = try JSONSerialization.data(withJSONObject: header)
        var headerLen = UInt64(headerBytes.count).littleEndian
        var safetensor = withUnsafeBytes(of: &headerLen) { Data($0) }
        safetensor.append(headerBytes)
        safetensor.append(Data(count: 16))
        try safetensor.write(to: dir.appendingPathComponent("model.safetensors"))
        try Data(count: 4096).write(to: dir.appendingPathComponent("ngram_table.bin"))

        #expect(ModelSSDResidency.localSSDResidentBytes(at: dir) == 4096)
    }
}
