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
import Testing

@testable import OsaurusCore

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
    }
}
