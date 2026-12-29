//
//  ServerRuntimeSettingsStoreTests.swift
//  osaurusTests
//
//  Coverage for `ServerRuntimeSettingsStore` — the canonical
//  persistence path for the vmlx `VMLXServerRuntimeSettings`
//  contract used by the Server → Settings tab.
//

import Foundation
import os
@preconcurrency import MLXLMCommon
import Testing

@testable import OsaurusCore

@Suite(.serialized)
struct ServerRuntimeSettingsStoreTests {
    @Test @MainActor func mtpChoiceTracksExplicitSaveButNotLegacyNormalization() async throws {
        let defaults = UserDefaults.standard
        let keys = [NativeMTPSelectionDefault.userChoseKey, NativeMTPSelectionDefault.familyDefaultKey]
        let saved = keys.map { defaults.object(forKey: $0) }
        defer {
            for (key, value) in zip(keys, saved) { defaults.set(value, forKey: key) }
        }
        // No awaits inside each isolated store operation. Exercise both cold
        // read routes that can normalize and write the legacy Off default.
        for viaSnapshot in [false, true] {
            let dir = try makeTempDirectory()
            try await withOverriddenDirectory(dir) {
                for key in keys { defaults.removeObject(forKey: key) }
                var legacy = VMLXServerRuntimeSettings()
                legacy.schemaVersion = nil
                legacy.mtp = .init(mode: .off)
                try JSONEncoder().encode(legacy).write(
                    to: dir.appendingPathComponent("server-runtime.json"), options: .atomic)
                ServerRuntimeSettingsStore.invalidateSnapshot()
                let automatic = try #require(
                    viaSnapshot ? ServerRuntimeSettingsStore.snapshot() : ServerRuntimeSettingsStore.load())
                #expect(automatic.mtp.mode == .off)
                #expect(!defaults.bool(forKey: NativeMTPSelectionDefault.userChoseKey))

                var selected = automatic
                selected.mtp = .init(mode: .off)
                ServerRuntimeSettingsStore.saveFamilyMTPDefault(selected)
                #expect(defaults.bool(forKey: NativeMTPSelectionDefault.familyDefaultKey))
                #expect(!defaults.bool(forKey: NativeMTPSelectionDefault.userChoseKey))
                var explicitAuto = automatic
                explicitAuto.mtp.mode = .auto
                ServerRuntimeSettingsStore.save(explicitAuto)
                #expect(defaults.bool(forKey: NativeMTPSelectionDefault.userChoseKey))
                #expect(!defaults.bool(forKey: NativeMTPSelectionDefault.familyDefaultKey))
            }
        }
    }

    @Test @MainActor func legacyNativeDepthsMigrateThroughLoadSaveAndSnapshot() async throws {
        let defaults = UserDefaults.standard
        let keys = [NativeMTPSelectionDefault.userChoseKey, NativeMTPSelectionDefault.familyDefaultKey]
        let saved = keys.map { defaults.object(forKey: $0) }
        defer { for (key, value) in zip(keys, saved) { defaults.set(value, forKey: key) } }
        let dir = try makeTempDirectory()
        try await withOverriddenDirectory(dir) {
            defaults.set(true, forKey: NativeMTPSelectionDefault.userChoseKey)
            defaults.set(false, forKey: NativeMTPSelectionDefault.familyDefaultKey)
            for mode in [VMLXMTPServerMode.off, .auto, .forceOn] {
                for depth in 1...3 {
                    var original = VMLXServerRuntimeSettings()
                    original.generation.diffusionMaxDenoisingSteps = 16
                    original.mtp = .init(mode: mode, draftTokenLimit: depth, explicitDepth: depth)
                    try writeSettings(original, to: dir)
                    ServerRuntimeSettingsStore.invalidateSnapshot()
                    let loaded = try #require(ServerRuntimeSettingsStore.load())
                    #expect(loaded.mtp == NativeMTPSelectionDefault.adaptiveSelection(original.mtp))
                    #expect(loaded.generation == original.generation)
                    ServerRuntimeSettingsStore.save(original)
                    ServerRuntimeSettingsStore.invalidateSnapshot()
                    #expect(ServerRuntimeSettingsStore.snapshot().mtp == loaded.mtp)
                    #expect(try #require(ServerRuntimeSettingsStore.load()).mtp == loaded.mtp)
                }
            }
        }
    }

    @Test @MainActor func coldUnrelatedSaveDoesNotClaimLegacyMTPChoice() async throws {
        let defaults = UserDefaults.standard
        let keys = [NativeMTPSelectionDefault.userChoseKey, NativeMTPSelectionDefault.familyDefaultKey]
        let saved = keys.map { defaults.object(forKey: $0) }
        defer { for (key, value) in zip(keys, saved) { defaults.set(value, forKey: key) } }
        for mode in [VMLXMTPServerMode.forceOn, .off] {
            let dir = try makeTempDirectory()
            try await withOverriddenDirectory(dir) {
                defaults.set(false, forKey: NativeMTPSelectionDefault.userChoseKey)
                defaults.set(true, forKey: NativeMTPSelectionDefault.familyDefaultKey)
                var settings = VMLXServerRuntimeSettings()
                settings.mtp = .init(mode: mode, explicitDepth: 3)
                try writeSettings(settings, to: dir)
                ServerRuntimeSettingsStore.invalidateSnapshot()
                settings.network.port = (settings.network.port ?? ServerConfiguration.default.port) + 1
                ServerRuntimeSettingsStore.save(settings)
                #expect(!defaults.bool(forKey: NativeMTPSelectionDefault.userChoseKey))
                #expect(defaults.bool(forKey: NativeMTPSelectionDefault.familyDefaultKey))
                ServerRuntimeSettingsStore.invalidateSnapshot()
                let loaded = try #require(ServerRuntimeSettingsStore.load())
                #expect(loaded.network.port == settings.network.port)
                #expect(loaded.mtp.mode == .familyDefault)
                #expect(loaded.mtp.explicitDepth == nil)
                #expect(loaded.mtp.draftTokenLimit == nil)
            }
        }
    }

    @Test @MainActor func apiOnlyColdLoadRetiresOwnedD3WithoutChatSelection() async throws {
        let defaults = UserDefaults.standard
        let keys = [NativeMTPSelectionDefault.userChoseKey, NativeMTPSelectionDefault.familyDefaultKey]
        let saved = keys.map { defaults.object(forKey: $0) }
        defer {
            for (key, value) in zip(keys, saved) { defaults.set(value, forKey: key) }
        }
        let dir = try makeTempDirectory()
        try await withOverriddenDirectory(dir) {
            defaults.set(false, forKey: NativeMTPSelectionDefault.userChoseKey)
            defaults.set(true, forKey: NativeMTPSelectionDefault.familyDefaultKey)
            var settings = VMLXServerRuntimeSettings()
            settings.mtp = .init(mode: .forceOn, explicitDepth: 3)
            try writeSettings(settings, to: dir)
            ServerRuntimeSettingsStore.invalidateSnapshot()
            #expect(ServerRuntimeSettingsStore.snapshot().mtp.mode == .familyDefault)
            #expect(try #require(ServerRuntimeSettingsStore.load()).mtp.mode == .familyDefault)
            settings.mtp = .init(mode: .auto)
            ServerRuntimeSettingsStore.save(settings)
            ServerRuntimeSettingsStore.invalidateSnapshot()
            #expect(ServerRuntimeSettingsStore.snapshot().mtp.mode == .auto)
        }
    }

    @Test @MainActor func loadOrMigrate_buildsFromLegacyOnFirstRun() async throws {
        let dir = try makeTempDirectory()
        try await withOverriddenDirectory(dir) {
            // Override the legacy server.json directory too so the
            // migration source is the in-repo defaults rather than
            // whatever the developer machine has persisted at
            // `~/.osaurus/config/server.json`.
            let previousLegacy = ServerConfigurationStore.overrideDirectory
            ServerConfigurationStore.overrideDirectory = dir
            defer { ServerConfigurationStore.overrideDirectory = previousLegacy }

            // No file present yet — loadOrMigrate should derive the
            // settings from the legacy `server.json` defaults +
            // `UserDefaults` and persist them.
            let migrated = ServerRuntimeSettingsStore.loadOrMigrate()
            #expect(migrated.network.port == ServerConfiguration.default.port)
            #expect(migrated.network.host == "127.0.0.1")
            // The default disk-cache topology mirrors what
            // `ModelRuntime.buildCacheCoordinatorConfig` used to hardcode.
            #expect(migrated.cache.prefix.enabled == true)
            #expect(migrated.cache.pagedKV.enabled == false)
            #expect(migrated.cache.blockDisk.enabled == true)
            #expect(migrated.cache.legacyDisk.enabled == false)
            #expect(migrated.cache.liveKVCodec == .engineSelected)
            #expect(migrated.cache.prefix.memoryPercent == nil)
            // nil: the seed leaves the default KV cap to the RAM-safety slider
            // (safe_auto resolves to 65536 in vmlx, so the effective out-of-box
            // cap is unchanged, but the slider now governs it).
            #expect(migrated.cache.defaultMaxKVSize == nil)
            #expect(migrated.cache.longPromptMultiplier == 2.0)
            #expect(migrated.cache.enableSSMReDerive == true)
            #expect(migrated.mtp.mode == .familyDefault)
            #expect(migrated.memorySafety.mode == .safeAuto)
            #expect(migrated.memorySafety.slider == 2)
            #expect(migrated.concurrency.smeltMode == .disabled)

            // File should now exist.
            let url = dir.appendingPathComponent("server-runtime.json")
            #expect(FileManager.default.fileExists(atPath: url.path))
            #expect(
                FileManager.default.fileExists(
                    atPath: dir.appendingPathComponent(
                        ".server-runtime-memory-safety-cache-defaults-v4-migrated"
                    ).path
                )
            )
        }
    }

    @Test @MainActor func snapshotColdFallbackUsesMigratedOsaurusDefaults() async throws {
        let dir = try makeTempDirectory()
        try await withOverriddenDirectory(dir) {
            let previousLegacy = ServerConfigurationStore.overrideDirectory
            ServerConfigurationStore.overrideDirectory = dir
            defer { ServerConfigurationStore.overrideDirectory = previousLegacy }

            let snapshot = ServerRuntimeSettingsStore.snapshot()

            #expect(snapshot.network.port == ServerConfiguration.default.port)
            #expect(snapshot.cache.prefix.enabled == true)
            #expect(snapshot.cache.pagedKV.enabled == false)
            #expect(snapshot.cache.blockDisk.enabled == true)
            #expect(snapshot.cache.legacyDisk.enabled == false)
            #expect(snapshot.cache.liveKVCodec == .engineSelected)
            #expect(snapshot.cache.prefix.memoryPercent == nil)
            // nil: slider governs the default KV cap (see migrate test above).
            #expect(snapshot.cache.defaultMaxKVSize == nil)
            #expect(snapshot.cache.longPromptMultiplier == 2.0)
            #expect(snapshot.cache.enableSSMReDerive == true)
            #expect(snapshot.mtp.mode == .familyDefault)
            #expect(snapshot.memorySafety.mode == .safeAuto)
            #expect(snapshot.memorySafety.slider == 2)
            #expect(snapshot.concurrency.smeltMode == .disabled)
        }
    }

    @Test func noAutomaticLimitsRemovesOnlyImplicitCaps() {
        var settings = VMLXServerRuntimeSettings()
        settings.memorySafety.mode = .diagnosticDangerous
        settings.cache.prefix.memoryPercent = nil
        settings.cache.defaultMaxKVSize = nil
        settings.concurrency.maxConcurrentSequences = nil

        let plan = ServerRuntimeSettingsStore.resolvedMemorySafetyPlan(for: settings)

        #expect(plan.loadConfiguration.memoryLimit == .unlimited)
        #expect(plan.loadConfiguration.maxResidentBytes == .unlimited)
        #expect(plan.resolvedLoadBudgetBytes == nil)
        #expect(plan.cache.prefix.memoryPercent == nil)
        #expect(plan.cache.defaultMaxKVSize == nil)
        #expect(plan.concurrency.maxConcurrentSequences == nil)
        #expect(plan.displaySummary.contains("load_cap=unlimited"))
        #expect(plan.displaySummary.contains("load_allocator_cap=unlimited"))
        #expect(plan.displaySummary.contains("inference_allocator=runtime_managed"))
        #expect(plan.displaySummary.contains("max_concurrent=default"))
        #expect(plan.displaySummary.contains("kv_cap=unlimited"))
    }

    @Test func allocatorSummarySeparatesProfileLoadCapFromInferenceReuse() {
        for mode in [VMLXMemorySafetyMode.safeAuto, .strict] {
            var settings = VMLXServerRuntimeSettings()
            settings.memorySafety.mode = mode
            let plan = ServerRuntimeSettingsStore.resolvedMemorySafetyPlan(for: settings)
            #expect(plan.loadConfiguration.maxResidentBytes == .absolute(128 << 20))
            #expect(settings.memorySafety.customAllocatorCacheBytes == nil)
            #expect(plan.displaySummary.contains("load_allocator_cap=134217728"))
            #expect(plan.displaySummary.contains("inference_allocator=runtime_managed"))
            #expect(!plan.displaySummary.contains(" allocator_cap="))
            // A profile's load allowance must not be mislabeled as the
            // persistent inference maximum. Keep the existing runtime policy.
            let runtimeCap = ModelRuntime.explicitAllocatorCacheLimitBytes(
                customAllocatorCacheBytes: settings.memorySafety.customAllocatorCacheBytes)
            #expect(runtimeCap == nil)
            #expect(ModelRuntime.effectiveMLXCacheLimit(
                dynamicLimit: 5_421_024_670, configuredLimits: [runtimeCap]) == 5_421_024_670)
        }
    }

    @Test func allocatorSummaryRetainsTheExplicitCustomReuseTarget() {
        let custom: UInt64 = 64 << 20
        for mode in [VMLXMemorySafetyMode.safeAuto, .strict, .diagnosticDangerous] {
            var settings = VMLXServerRuntimeSettings()
            settings.memorySafety.mode = mode
            settings.memorySafety.customAllocatorCacheBytes = custom
            let plan = ServerRuntimeSettingsStore.resolvedMemorySafetyPlan(for: settings)
            #expect(plan.loadConfiguration.maxResidentBytes == .absolute(custom))
            #expect(plan.displaySummary.contains("load_allocator_cap=67108864"))
            #expect(plan.displaySummary.contains("inference_allocator=custom_max:67108864"))
            #expect(!plan.displaySummary.contains("inference_allocator=runtime_managed"))
            let runtimeCap = ModelRuntime.explicitAllocatorCacheLimitBytes(
                customAllocatorCacheBytes: settings.memorySafety.customAllocatorCacheBytes)
            #expect(runtimeCap == Int(custom))
            #expect(ModelRuntime.effectiveMLXCacheLimit(
                dynamicLimit: 5_421_024_670, configuredLimits: [runtimeCap]) == Int(custom))
        }
    }

    @Test func batchEngineCapacityMatchesResolvedMemorySafetyConcurrency() {
        var settings = VMLXServerRuntimeSettings()
        settings.memorySafety.mode = .performance
        settings.concurrency.maxConcurrentSequences = nil

        let performancePlan =
            ServerRuntimeSettingsStore.resolvedMemorySafetyPlan(
                for: settings
            )
        #expect(performancePlan.concurrency.maxConcurrentSequences == 2)
        #expect(
            ServerRuntimeSettingsStore.resolvedBatchEngineMaxBatchSize(
                for: settings
            ) == 2
        )

        settings.memorySafety.mode = .balanced
        #expect(
            ServerRuntimeSettingsStore.resolvedBatchEngineMaxBatchSize(
                for: settings
            ) == 2
        )

        settings.concurrency.maxConcurrentSequences = 7
        settings.memorySafety.customMaxConcurrentSequences = 3
        #expect(
            ServerRuntimeSettingsStore.resolvedBatchEngineMaxBatchSize(
                for: settings
            ) == 3
        )

        settings.concurrency.continuousBatching = false
        #expect(
            ServerRuntimeSettingsStore.resolvedBatchEngineMaxBatchSize(
                for: settings
            ) == 1
        )
    }

    @Test func noAutomaticLimitsDisablesOsaurusOwnedPercentageGates() {
        var settings = VMLXServerRuntimeSettings()
        settings.memorySafety.mode = .diagnosticDangerous
        settings.memorySafety.customPhysicalMemoryFraction = nil

        #expect(ServerRuntimeSettingsStore.automaticMemoryLimitsDisabled(for: settings))
        #expect(ServerRuntimeSettingsStore.modelLoadRAMThresholds(for: settings).soft == 1.0)
        #expect(ServerRuntimeSettingsStore.modelLoadRAMThresholds(for: settings).hard == 1.0)
        #expect(
            ModelRuntime.flexibleResidentBudgetBytes(
                physicalMemoryBytes: 128 << 30,
                automaticMemoryLimitsDisabled: true
            ) == .max
        )
        #expect(ModelRuntime.cacheStorePolicy(for: settings).headroomFraction == 1.0)
    }

    @Test func explicitPhysicalFractionKeepsAUserSelectedLimit() {
        var settings = VMLXServerRuntimeSettings()
        settings.memorySafety.mode = .diagnosticDangerous
        settings.memorySafety.customPhysicalMemoryFraction = 0.82

        #expect(!ServerRuntimeSettingsStore.automaticMemoryLimitsDisabled(for: settings))
    }

    @Test func noAutomaticLimitsPreservesExplicitOverrides() {
        var settings = VMLXServerRuntimeSettings()
        settings.memorySafety.mode = .diagnosticDangerous
        settings.memorySafety.customPhysicalMemoryFraction = 0.82
        settings.memorySafety.customAllocatorCacheBytes = 256 << 20
        settings.memorySafety.customDefaultMaxKVSize = 32_768
        settings.memorySafety.customMaxConcurrentSequences = 3
        settings.cache.prefix.memoryPercent = 12

        let plan = ServerRuntimeSettingsStore.resolvedMemorySafetyPlan(for: settings)

        #expect(plan.loadConfiguration.memoryLimit == .fraction(0.82))
        #expect(plan.loadConfiguration.maxResidentBytes == .absolute(256 << 20))
        #expect(plan.resolvedLoadBudgetBytes != nil)
        #expect(plan.cache.prefix.memoryPercent == 12)
        #expect(plan.cache.defaultMaxKVSize == 32_768)
        #expect(plan.concurrency.maxConcurrentSequences == 3)
    }

    @Test func legacyMemorySafetyKVCapMigratesToTheSingleCacheOwner() {
        var settings = VMLXServerRuntimeSettings()
        settings.cache.defaultMaxKVSize = 16_384
        settings.memorySafety.customDefaultMaxKVSize = 98_304

        let canonical =
            ServerRuntimeSettingsStore.canonicalizedContextAndKVPolicy(
                settings
            )

        // The legacy Memory Safety field had higher runtime precedence than
        // the Cache field, so preserving user behavior means it wins exactly
        // once during migration and is then cleared.
        #expect(canonical.cache.defaultMaxKVSize == 98_304)
        #expect(canonical.memorySafety.customDefaultMaxKVSize == nil)
        #expect(
            ServerRuntimeSettingsStore.resolvedKVRetentionCap(
                for: canonical
            ) == 98_304
        )
    }

    @Test func canonicalPolicyKeepsUnusedSmeltPathDisabled() {
        var settings = VMLXServerRuntimeSettings()
        settings.concurrency.smeltMode = .ssdStreaming

        let canonical =
            ServerRuntimeSettingsStore.canonicalizedContextAndKVPolicy(
                settings
            )

        #expect(canonical.concurrency.smeltMode == .disabled)
    }

    @Test func resolvedKVRetentionCapUsesProfileUnlessCacheOverridesIt() {
        var safeAuto = VMLXServerRuntimeSettings()
        safeAuto.memorySafety.mode = .safeAuto
        safeAuto.cache.defaultMaxKVSize = nil
        safeAuto.memorySafety.customDefaultMaxKVSize = nil
        #expect(
            ServerRuntimeSettingsStore.resolvedKVRetentionCap(
                for: safeAuto
            ) == 65_536
        )

        safeAuto.cache.defaultMaxKVSize = 24_576
        #expect(
            ServerRuntimeSettingsStore.resolvedKVRetentionCap(
                for: safeAuto
            ) == 24_576
        )

        var diagnostic = VMLXServerRuntimeSettings()
        diagnostic.memorySafety.mode = .diagnosticDangerous
        diagnostic.cache.defaultMaxKVSize = nil
        diagnostic.memorySafety.customDefaultMaxKVSize = nil
        #expect(
            ServerRuntimeSettingsStore.resolvedKVRetentionCap(
                for: diagnostic
            ) == nil
        )
    }

    @Test @MainActor func saveCanonicalizesAndPersistsLegacyKVOwnership() async throws {
        let dir = try makeTempDirectory()
        try await withOverriddenDirectory(dir) {
            var settings = VMLXServerRuntimeSettings()
            settings.cache.defaultMaxKVSize = 8_192
            settings.memorySafety.customDefaultMaxKVSize = 49_152

            ServerRuntimeSettingsStore.save(settings)
            ServerRuntimeSettingsStore.invalidateSnapshot()
            let loaded = try #require(ServerRuntimeSettingsStore.load())

            #expect(loaded.cache.defaultMaxKVSize == 49_152)
            #expect(loaded.memorySafety.customDefaultMaxKVSize == nil)

            let persisted = try JSONDecoder().decode(
                VMLXServerRuntimeSettings.self,
                from: Data(
                    contentsOf: dir.appendingPathComponent(
                        "server-runtime.json"
                    )
                )
            )
            #expect(persisted.cache.defaultMaxKVSize == 49_152)
            #expect(persisted.memorySafety.customDefaultMaxKVSize == nil)
        }
    }

    @Test func bundleSpecificPlanReportsItsActualRaisedLoadBudget() throws {
        let physical: UInt64 = 128 << 30
        let weights: UInt64 = 94 << 30
        let facts = LoadBundleFacts(
            totalSafetensorsBytes: weights,
            isRouted: true,
            physicalMemory: physical,
            modelType: "hy_v3",
            weightFormat: "jang-affine-mixed"
        )

        let plan = ServerRuntimeSettingsStore.resolvedMemorySafetyPlan(
            for: VMLXServerRuntimeSettings(),
            baseLoadConfiguration: .osaurusProduction,
            bundleFacts: facts
        )
        guard case .fraction(let actualFraction) = plan.loadConfiguration.memoryLimit else {
            Issue.record("Near-RAM Safe Auto plan must resolve to a fractional load budget.")
            return
        }
        let expectedBudget = UInt64(Double(physical) * actualFraction)

        #expect(!plan.loadConfiguration.useMmapSafetensors)
        #expect(plan.resolvedLoadBudgetBytes == expectedBudget)
        #expect(plan.displaySummary.contains("load_cap=0.79"))
    }

    @Test func runningSandboxVMIsTakenOutOfTheLoadBudget() throws {
        let sandbox: UInt64 = 4 << 30
        var settings = VMLXServerRuntimeSettings()
        settings.memorySafety.mode = .strict
        let baseline = ServerRuntimeSettingsStore.resolvedMemorySafetyPlan(for: settings, sandboxVMBytes: 0)
        let budget = try #require(baseline.resolvedLoadBudgetBytes)
        let shared = ServerRuntimeSettingsStore.resolvedMemorySafetyPlan(for: settings, sandboxVMBytes: sandbox)
        #expect(shared.resolvedLoadBudgetBytes == budget - sandbox)
        #expect(shared.warnings.contains { $0.contains("sandbox VM") })

        // A request that fits alone is refused when it can't fit beside the VM.
        let request = VMLXMemoryRequestEstimate(workingSetBytes: budget - (1 << 30))
        let alone = ServerRuntimeSettingsStore.resolvedMemorySafetyPlan(
            for: settings, request: request, sandboxVMBytes: 0)
        #expect(alone.blockingIssues.isEmpty)
        let beside = ServerRuntimeSettingsStore.resolvedMemorySafetyPlan(
            for: settings, request: request, sandboxVMBytes: sandbox)
        #expect(beside.blockingIssues.contains { $0.field == "memorySafety.requestEstimate" })

        // The diagnostic mode promises no automatic caps.
        settings.memorySafety.mode = .diagnosticDangerous
        let diagnostic = ServerRuntimeSettingsStore.resolvedMemorySafetyPlan(
            for: settings, request: request, sandboxVMBytes: sandbox)
        #expect(!diagnostic.warnings.contains { $0.contains("sandbox VM") })
    }

    @Test(arguments: [false, true])
    @MainActor func load_movesLegacyImplicitPrefixCapUnderMemorySafety(snapshotFirst: Bool) async throws {
        let dir = try makeTempDirectory()
        var oldDefault = VMLXServerRuntimeSettings()
        oldDefault.cache.pagedKV.enabled = true
        oldDefault.cache.liveKVCodec = .none
        oldDefault.cache.enableSSMReDerive = false
        oldDefault.cache.defaultMaxKVSize = 65_536
        // Publish the historical fixture before making its directory globally
        // visible. A background snapshot of an empty directory legitimately
        // writes fresh-install markers, which would make a later 15% value an
        // explicit choice instead of this test's unmigrated legacy default.
        try writeSettings(oldDefault, to: dir)

        try await withOverriddenDirectory(dir) {
            ServerRuntimeSettingsStore.invalidateSnapshot()
            if snapshotFirst {
                #expect(ServerRuntimeSettingsStore.snapshot().cache.prefix.memoryPercent == nil)
            }
            let loaded = try #require(ServerRuntimeSettingsStore.load())

            #expect(loaded.cache.prefix.memoryPercent == nil)
            #expect(
                FileManager.default.fileExists(
                    atPath: dir.appendingPathComponent(
                        ".server-runtime-memory-safety-cache-defaults-v4-migrated"
                    ).path
                )
            )
        }
    }

    @Test @MainActor func load_preservesExplicitPrefixCap() async throws {
        let dir = try makeTempDirectory()
        try await withOverriddenDirectory(dir) {
            var explicit = ServerRuntimeSettingsStore.migratedFromLegacy(
                serverConfiguration: .default,
                userDefaults: throwawayDefaults()
            )
            explicit.cache.prefix.memoryPercent = 12
            try writeSettings(explicit, to: dir)

            ServerRuntimeSettingsStore.invalidateSnapshot()
            let loaded = try #require(ServerRuntimeSettingsStore.load())

            #expect(loaded.cache.prefix.memoryPercent == 12)
        }
    }

    @Test @MainActor func freshInstall_preservesLaterExplicitFifteenPercentCap() async throws {
        let dir = try makeTempDirectory()
        try await withOverriddenDirectory(dir) {
            var settings = ServerRuntimeSettingsStore.migratedFromLegacy(
                serverConfiguration: .default,
                userDefaults: throwawayDefaults()
            )
            settings.cache.prefix.memoryPercent = 15
            try writeSettings(settings, to: dir)

            ServerRuntimeSettingsStore.invalidateSnapshot()
            let loaded = try #require(ServerRuntimeSettingsStore.load())

            #expect(loaded.cache.prefix.memoryPercent == 15)
        }
    }

    @Test @MainActor func save_thenLoadReturnsSameValue() async throws {
        let dir = try makeTempDirectory()
        try await withOverriddenDirectory(dir) {
            var settings = VMLXServerRuntimeSettings()
            settings.network.port = 4242
            settings.network.host = "0.0.0.0"
            settings.network.corsOrigins = ["https://example.com"]
            settings.generation.temperature = 0.42
            // Set an explicit non-default diffusion budget so the one-time
            // diffusion-defaults seed migration is a no-op here; this asserts
            // an explicit user value round-trips and is not clobbered on load.
            // (The seed only fills a nil field once, on first launch.)
            settings.generation.diffusionMaxDenoisingSteps = 24
            // Set an explicit (non-fp16) tied-head codec so the one-time q6
            // tied-head-default seed is a no-op here; this asserts an explicit
            // user codec round-trips and is not clobbered on load.
            settings.performance = VMLXServerPerformanceSettings(
                tiedHeadCodec: .q8,
                compiledDecode: false,
                deepseekV4ActivationQAT: true
            )
            settings.concurrency.maxConcurrentSequences = 5
            settings.concurrency.smeltMode = .disabled
            settings.cache.defaultMaxKVSize = 16_384
            settings.memorySafety.mode = .strict
            settings.memorySafety.slider = 3

            ServerRuntimeSettingsStore.save(settings)
            ServerRuntimeSettingsStore.invalidateSnapshot()
            let loaded = ServerRuntimeSettingsStore.load()

            // `save` stamps the current schema version, because anything the
            // app writes IS current-schema. Without that, the next `load` would
            // re-run the one-time migrations over settings the user had just
            // chosen — re-applying the 10% disk-cache reset on top of a
            // deliberate share. So the round trip preserves every field and
            // additionally guarantees the value comes back already migrated.
            var expected = settings
            expected.schemaVersion = VMLXServerRuntimeSettings.contractVersion

            #expect(loaded == expected)
            #expect(ServerRuntimeSettingsStore.snapshot() == expected)
            #expect(
                loaded?.schemaVersion == VMLXServerRuntimeSettings.contractVersion,
                "a saved value must not come back needing migration")
        }
    }

    @Test @MainActor func load_seedsQ6TiedHeadDefault() async throws {
        // Fresh install (no codec ever chosen) should default the tied-head
        // codec to q6 — the GGUF-parity head bandwidth point and the largest
        // safe out-of-box Gemma 4 QAT speed lever.
        let dir = try makeTempDirectory()
        try await withOverriddenDirectory(dir) {
            var settings = VMLXServerRuntimeSettings()
            settings.network.port = 4242
            // performance left nil (never configured)
            ServerRuntimeSettingsStore.save(settings)
            ServerRuntimeSettingsStore.invalidateSnapshot()

            let loaded = try #require(ServerRuntimeSettingsStore.load())
            #expect(loaded.effectivePerformance.tiedHeadCodec == .q6)
            // compiled decode stays OFF by default (correctness gate #1173).
            #expect(loaded.effectivePerformance.compiledDecode == false)
            #expect(loaded.effectivePerformance.deepseekV4ActivationQAT == false)
        }
    }

    @Test func oldPerformanceJSON_defaultsDSV4ActivationQATOff() throws {
        let data = Data(
            #"{"tiedHeadCodec":"q6","compiledDecode":false}"#.utf8)
        let decoded = try JSONDecoder().decode(
            VMLXServerPerformanceSettings.self, from: data)

        #expect(decoded.tiedHeadCodec == .q6)
        #expect(decoded.compiledDecode == false)
        #expect(decoded.deepseekV4ActivationQAT == false)
    }

    @Test @MainActor func load_preservesOldPersistedMTPOff() async throws {
        let dir = try makeTempDirectory()
        try await withOverriddenDirectory(dir) {
            var oldDefault = VMLXServerRuntimeSettings()
            oldDefault.mtp.mode = .off
            try writeSettings(oldDefault, to: dir)

            ServerRuntimeSettingsStore.invalidateSnapshot()
            let loaded = try #require(ServerRuntimeSettingsStore.load())
            #expect(loaded.mtp.mode == .off)
            let repaired = try #require(ServerRuntimeSettingsStore.load())
            #expect(repaired.mtp.mode == .off)
            let data = try Data(contentsOf: dir.appendingPathComponent("server-runtime.json"))
            let persisted = try JSONDecoder().decode(VMLXServerRuntimeSettings.self, from: data)
            #expect(persisted.mtp.mode == .off)

            ServerRuntimeSettingsStore.invalidateSnapshot()
            let snapshot = ServerRuntimeSettingsStore.snapshot()
            #expect(snapshot.mtp.mode == .off)
        }
    }

    @Test @MainActor func load_preservesExplicitNonDefaultMTPOff() async throws {
        let dir = try makeTempDirectory()
        try await withOverriddenDirectory(dir) {
            var explicitOff = VMLXServerRuntimeSettings()
            explicitOff.mtp.mode = .off
            explicitOff.mtp.draftTokenLimit = 2
            try writeSettings(explicitOff, to: dir)

            ServerRuntimeSettingsStore.invalidateSnapshot()
            let loaded = try #require(ServerRuntimeSettingsStore.load())
            #expect(loaded.mtp.mode == .off)
            #expect(loaded.mtp.draftTokenLimit == nil) // Native depth controls retire even while Off.
        }
    }

    @Test(arguments: [false, true])
    @MainActor func load_repairsLegacyCacheDefaultsWithoutEnablingTurboQuant(snapshotFirst: Bool) async throws {
        let dir = try makeTempDirectory()
        var oldDefault = VMLXServerRuntimeSettings()
        oldDefault.cache.pagedKV.enabled = true
        oldDefault.cache.liveKVCodec = .none
        oldDefault.cache.enableSSMReDerive = false
        oldDefault.cache.defaultMaxKVSize = 65536
        oldDefault.cache.longPromptMultiplier = 2.0
        try writeSettings(oldDefault, to: dir)

        try await withOverriddenDirectory(dir) {
            if snapshotFirst { _ = ServerRuntimeSettingsStore.snapshot() }

            ServerRuntimeSettingsStore.invalidateSnapshot()
            let loaded = try #require(ServerRuntimeSettingsStore.load())
            #expect(loaded.cache.liveKVCodec == .engineSelected)
            #expect(loaded.cache.pagedKV.enabled == false)
            #expect(loaded.cache.enableSSMReDerive == true)

            let data = try Data(contentsOf: dir.appendingPathComponent("server-runtime.json"))
            let persisted = try JSONDecoder().decode(VMLXServerRuntimeSettings.self, from: data)
            #expect(persisted.cache.liveKVCodec == .engineSelected)
            #expect(persisted.cache.pagedKV.enabled == false)
            #expect(persisted.cache.enableSSMReDerive == true)
            #expect(
                FileManager.default.fileExists(
                    atPath: dir.appendingPathComponent(".server-runtime-cache-defaults-v2-migrated").path
                )
            )

            ServerRuntimeSettingsStore.invalidateSnapshot()
            let snapshot = ServerRuntimeSettingsStore.snapshot()
            #expect(snapshot.cache.liveKVCodec == .engineSelected)
            #expect(snapshot.cache.pagedKV.enabled == false)
            #expect(snapshot.cache.enableSSMReDerive == true)
        }
    }

    @Test @MainActor func load_preservesExplicitCacheNoneAfterMigrationMarker() async throws {
        let dir = try makeTempDirectory()
        try await withOverriddenDirectory(dir) {
            var explicitNone = VMLXServerRuntimeSettings()
            explicitNone.cache.liveKVCodec = .none
            explicitNone.cache.enableSSMReDerive = false
            explicitNone.cache.defaultMaxKVSize = 65536
            explicitNone.cache.longPromptMultiplier = 2.0
            try writeSettings(explicitNone, to: dir)
            try Data().write(
                to: dir.appendingPathComponent(".server-runtime-cache-defaults-v2-migrated"),
                options: [.atomic]
            )
            try Data().write(
                to: dir.appendingPathComponent(".server-runtime-live-kv-codec-int8-default-v5-migrated"),
                options: [.atomic]
            )

            ServerRuntimeSettingsStore.invalidateSnapshot()
            let loaded = try #require(ServerRuntimeSettingsStore.load())
            #expect(loaded.cache.liveKVCodec == .none)
            #expect(loaded.cache.enableSSMReDerive == false)
        }
    }

    @Test @MainActor func load_preservesAutoMigratedEngineSelectedCacheDefault() async throws {
        let dir = try makeTempDirectory()
        try await withOverriddenDirectory(dir) {
            var autoMigrated = VMLXServerRuntimeSettings()
            autoMigrated.cache.liveKVCodec = .engineSelected
            autoMigrated.cache.enableSSMReDerive = true
            autoMigrated.cache.defaultMaxKVSize = 65536
            autoMigrated.cache.longPromptMultiplier = 2.0
            autoMigrated.cache.legacyDisk = VMLXDiskCacheSettings(
                enabled: false,
                maxSizeGB: nil,
                directory: nil
            )
            autoMigrated.cache.blockDisk = VMLXBlockDiskCacheSettings(
                enabled: true,
                maxSizeGB: nil,
                directory: nil
            )
            try writeSettings(autoMigrated, to: dir)
            try Data().write(
                to: dir.appendingPathComponent(".server-runtime-cache-defaults-v2-migrated"),
                options: [.atomic]
            )
            try Data().write(
                to: dir.appendingPathComponent(".server-runtime-live-kv-codec-int8-default-v5-migrated"),
                options: [.atomic]
            )

            ServerRuntimeSettingsStore.invalidateSnapshot()
            let loaded = try #require(ServerRuntimeSettingsStore.load())
            #expect(loaded.cache.liveKVCodec == .engineSelected)
            #expect(loaded.cache.enableSSMReDerive == true)

            let data = try Data(contentsOf: dir.appendingPathComponent("server-runtime.json"))
            let persisted = try JSONDecoder().decode(VMLXServerRuntimeSettings.self, from: data)
            #expect(persisted.cache.liveKVCodec == .engineSelected)
        }
    }

    @Test @MainActor func load_preservesExplicitEngineSelectedWithoutMigrationMarker() async throws {
        let dir = try makeTempDirectory()
        try await withOverriddenDirectory(dir) {
            var explicitEngineSelected = VMLXServerRuntimeSettings()
            explicitEngineSelected.cache.liveKVCodec = .engineSelected
            explicitEngineSelected.cache.enableSSMReDerive = true
            try writeSettings(explicitEngineSelected, to: dir)

            ServerRuntimeSettingsStore.invalidateSnapshot()
            let loaded = try #require(ServerRuntimeSettingsStore.load())
            #expect(loaded.cache.liveKVCodec == .engineSelected)
        }
    }

    @Test(arguments: [false, true])
    @MainActor func load_repairsOldEngineSelectedPagedCacheDefaultToOff(snapshotFirst: Bool) async throws {
        let dir = try makeTempDirectory()
        var oldDefault = VMLXServerRuntimeSettings()
        oldDefault.cache.pagedKV.enabled = true
        oldDefault.cache.liveKVCodec = .engineSelected
        oldDefault.cache.enableSSMReDerive = true
        oldDefault.cache.defaultMaxKVSize = 65536
        oldDefault.cache.longPromptMultiplier = 2.0
        oldDefault.cache.legacyDisk = VMLXDiskCacheSettings(
            enabled: false,
            maxSizeGB: nil,
            directory: nil
        )
        oldDefault.cache.blockDisk = VMLXBlockDiskCacheSettings(
            enabled: true,
            maxSizeGB: nil,
            directory: nil
        )
        try writeSettings(oldDefault, to: dir)

        try await withOverriddenDirectory(dir) {
            if snapshotFirst { _ = ServerRuntimeSettingsStore.snapshot() }

            ServerRuntimeSettingsStore.invalidateSnapshot()
            let loaded = try #require(ServerRuntimeSettingsStore.load())
            #expect(loaded.cache.pagedKV.enabled == false)
            #expect(loaded.cache.liveKVCodec == .engineSelected)
            #expect(loaded.cache.blockDisk.enabled == true)

            let data = try Data(contentsOf: dir.appendingPathComponent("server-runtime.json"))
            let persisted = try JSONDecoder().decode(VMLXServerRuntimeSettings.self, from: data)
            #expect(persisted.cache.pagedKV.enabled == false)
            #expect(
                FileManager.default.fileExists(
                    atPath: dir.appendingPathComponent(".server-runtime-paged-cache-default-off-v3-migrated").path
                )
            )
        }
    }

    @Test func migratedFromLegacy_projectsCorsAndPort() async throws {
        var legacy = ServerConfiguration.default
        legacy.port = 9000
        legacy.exposeToNetwork = true
        legacy.allowedOrigins = ["https://a.example", "https://b.example"]
        legacy.genTopP = 0.42

        let migrated = ServerRuntimeSettingsStore.migratedFromLegacy(
            serverConfiguration: legacy,
            userDefaults: throwawayDefaults()
        )

        #expect(migrated.network.port == 9000)
        #expect(migrated.network.host == "0.0.0.0")
        #expect(migrated.network.corsOrigins == ["https://a.example", "https://b.example"])
        // Only non-default top-p values flow into the runtime store.
        // Float → Double round-trips through `Float`, so we compare
        // against the rounded value rather than the literal 0.42.
        let topP = try #require(migrated.generation.topP)
        #expect(abs(topP - 0.42) < 1e-5)
    }

    @Test func migratedFromLegacy_seedsConcurrencyFromUserDefaults() async throws {
        let defaults = throwawayDefaults()
        defaults.set(6, forKey: "ai.osaurus.scheduler.mlxBatchEngineMaxBatchSize")

        let migrated = ServerRuntimeSettingsStore.migratedFromLegacy(
            serverConfiguration: .default,
            userDefaults: defaults
        )

        #expect(migrated.concurrency.maxConcurrentSequences == 6)
    }

    @Test func resetDefaults_doesNotResurrectLegacyConcurrency() async throws {
        let defaults = throwawayDefaults()
        defaults.set(6, forKey: "ai.osaurus.scheduler.mlxBatchEngineMaxBatchSize")

        let migrated = ServerRuntimeSettingsStore.migratedFromLegacy(
            serverConfiguration: .default,
            userDefaults: defaults
        )
        let reset = ServerRuntimeSettingsStore.resetDefaults()

        #expect(migrated.concurrency.maxConcurrentSequences == 6)
        #expect(reset.concurrency.maxConcurrentSequences == nil)
        #expect(
            ServerRuntimeSettingsStore.resolvedBatchEngineMaxBatchSize(
                for: reset
            ) == 1
        )
    }

    @Test @MainActor
    func retiredLegacyConcurrencyDoesNotReturnAfterCanonicalFileLoss() async throws {
        let dir = try makeTempDirectory()
        let key = "ai.osaurus.scheduler.mlxBatchEngineMaxBatchSize"
        let defaults = throwawayDefaults()

        try await withOverriddenDirectory(dir) {
            let previousLegacy = ServerConfigurationStore.overrideDirectory
            ServerConfigurationStore.overrideDirectory = dir
            defer { ServerConfigurationStore.overrideDirectory = previousLegacy }

            var canonical = VMLXServerRuntimeSettings()
            canonical.concurrency.maxConcurrentSequences = 3
            ServerRuntimeSettingsStore.save(canonical)

            defaults.set(6, forKey: key)
            try FileManager.default.removeItem(
                at: dir.appendingPathComponent("server-runtime.json")
            )
            ServerRuntimeSettingsStore.invalidateSnapshot()

            let recovered = ServerRuntimeSettingsStore.loadOrMigrate(
                userDefaults: defaults
            )
            #expect(recovered.concurrency.maxConcurrentSequences == nil)

            try Data("not-json".utf8).write(
                to: dir.appendingPathComponent("server-runtime.json"),
                options: [.atomic]
            )
            ServerRuntimeSettingsStore.invalidateSnapshot()

            let recoveredAfterCorruption = ServerRuntimeSettingsStore.loadOrMigrate(
                userDefaults: defaults
            )
            #expect(recoveredAfterCorruption.concurrency.maxConcurrentSequences == nil)
        }
    }

    @Test func projectIntoLegacy_mirrorsRuntimeChangesIntoServerConfiguration() async throws {
        let base = ServerConfiguration.default
        var settings = VMLXServerRuntimeSettings()
        settings.network.port = 8080
        settings.network.host = "0.0.0.0"
        settings.network.corsOrigins = ["*", "https://app.example"]
        settings.generation.topP = 0.85

        let projected = ServerRuntimeSettingsStore.projectIntoLegacy(
            settings,
            base: base
        )

        #expect(projected.port == 8080)
        #expect(projected.exposeToNetwork == true)
        // The "*" sentinel is dropped — legacy uses an empty array
        // to mean "no extra origins beyond the implicit loopback".
        #expect(projected.allowedOrigins == ["https://app.example"])
        #expect(abs(projected.genTopP - 0.85) < 1e-5)
    }

    @Test func projectIntoLegacy_clearsLegacyTopPWhenRuntimeTopPIsModelDefault() async throws {
        var base = ServerConfiguration.default
        base.genTopP = 0.42

        var settings = VMLXServerRuntimeSettings()
        settings.generation.topP = nil

        let projected = ServerRuntimeSettingsStore.projectIntoLegacy(
            settings,
            base: base
        )

        #expect(projected.genTopP == ServerConfiguration.default.genTopP)
    }

    @Test(arguments: [false, true], [false, true])
    @MainActor func delayedColdReadCannotOverwriteANewerSave(
        viaSnapshot: Bool,
        needsNormalization: Bool
    ) async throws {
        let dir = try makeTempDirectory()
        try await withOverriddenDirectory(dir) {
            let defaults = UserDefaults.standard
            let choiceKeys = [NativeMTPSelectionDefault.userChoseKey, NativeMTPSelectionDefault.familyDefaultKey]
            let previousChoices = choiceKeys.map { defaults.object(forKey: $0) }
            defer { for (key, value) in zip(choiceKeys, previousChoices) { defaults.set(value, forKey: key) } }

            var initial = VMLXServerRuntimeSettings()
            initial.network.port = 1200
            ServerRuntimeSettingsStore.save(initial)
            initial = try #require(ServerRuntimeSettingsStore.load())
            if needsNormalization {
                initial.memorySafety.customDefaultMaxKVSize = 4096
                try writeSettings(initial, to: dir)
            }
            ServerRuntimeSettingsStore.invalidateSnapshot()
            let readReady = AsyncStream<Void>.makeStream()
            let releaseRead = DispatchSemaphore(value: 0)
            let reader = Task.detached {
                let pause: @Sendable () -> Void = {
                    readReady.continuation.yield(())
                    readReady.continuation.finish()
                    releaseRead.wait()
                }
                return viaSnapshot
                    ? ServerRuntimeSettingsStore.snapshot(afterReading: pause)
                    : ServerRuntimeSettingsStore.load(afterReading: pause)
            }
            defer { releaseRead.signal() }
            for await _ in readReady.stream { break }
            var selected = initial
            selected.network.port = 1338
            selected.cache.defaultMaxKVSize = 8192
            selected.memorySafety.customDefaultMaxKVSize = nil
            selected.memorySafety.customAllocatorCacheBytes = 536_870_912
            selected.cache.blockDisk.maxSizeGB = 3
            selected.cache.blockDisk.maxSizePercent = nil
            selected.mtp.mode = .off
            ServerRuntimeSettingsStore.save(selected)
            let expected = ServerRuntimeSettingsStore.snapshot()
            releaseRead.signal()
            let observed = await reader.value
            let disk = try JSONDecoder().decode(
                VMLXServerRuntimeSettings.self,
                from: Data(contentsOf: dir.appendingPathComponent("server-runtime.json"))
            )
            #expect(observed == expected)
            #expect(disk == expected)
            #expect(ServerRuntimeSettingsStore.snapshot() == expected)
            #expect(disk.network.port == 1338)
            #expect(disk.cache.defaultMaxKVSize == 8192)
            #expect(disk.memorySafety.customAllocatorCacheBytes == 536_870_912)
            #expect(disk.mtp.mode == .off)
        }
    }

    @Test @MainActor func outgoingFixtureReadCannotPublishIntoANewDirectory() async throws {
        let first = try makeTempDirectory()
        let second = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: second) }
        try await withOverriddenDirectory(first) {
            let defaults = UserDefaults.standard
            let choiceKeys = [NativeMTPSelectionDefault.userChoseKey, NativeMTPSelectionDefault.familyDefaultKey]
            let previousChoices = choiceKeys.map { defaults.object(forKey: $0) }
            defer { for (key, value) in zip(choiceKeys, previousChoices) { defaults.set(value, forKey: key) } }

            var original = VMLXServerRuntimeSettings()
            original.network.port = 1200
            original.memorySafety.customDefaultMaxKVSize = 4096
            try writeSettings(original, to: first)
            ServerRuntimeSettingsStore.invalidateSnapshot()
            let readReady = AsyncStream<Void>.makeStream()
            let releaseRead = DispatchSemaphore(value: 0)
            let reader = Task.detached {
                ServerRuntimeSettingsStore.load(afterReading: {
                    readReady.continuation.yield(())
                    readReady.continuation.finish()
                    releaseRead.wait()
                })
            }
            defer { releaseRead.signal() }
            for await _ in readReady.stream { break }
            ServerRuntimeSettingsStore.overrideDirectory = second
            var newer = VMLXServerRuntimeSettings()
            newer.network.port = 2444
            ServerRuntimeSettingsStore.save(newer)
            let expected = ServerRuntimeSettingsStore.snapshot()
            releaseRead.signal()
            #expect(await reader.value == expected)
            let firstDisk = try JSONDecoder().decode(
                VMLXServerRuntimeSettings.self,
                from: Data(contentsOf: first.appendingPathComponent("server-runtime.json"))
            )
            let secondDisk = try JSONDecoder().decode(
                VMLXServerRuntimeSettings.self,
                from: Data(contentsOf: second.appendingPathComponent("server-runtime.json"))
            )
            #expect(firstDisk == original)
            #expect(secondDisk == expected)
            #expect(ServerRuntimeSettingsStore.snapshot() == expected)
        }
    }

    @Test @MainActor func inMemoryOverrideWinsOverAnAlreadyCapturedDiskRead() async throws {
        let dir = try makeTempDirectory()
        try await withOverriddenDirectory(dir) {
            let defaults = UserDefaults.standard
            let choiceKeys = [NativeMTPSelectionDefault.userChoseKey, NativeMTPSelectionDefault.familyDefaultKey]
            let previousChoices = choiceKeys.map { defaults.object(forKey: $0) }
            defer { for (key, value) in zip(choiceKeys, previousChoices) { defaults.set(value, forKey: key) } }

            var original = VMLXServerRuntimeSettings()
            original.network.port = 1200
            ServerRuntimeSettingsStore.save(original)
            // Establish the canonical disk baseline before testing a process-only
            // override. A legitimate pending cold reader may otherwise finish
            // the initial one-time migrations after the raw save's byte capture.
            _ = try #require(ServerRuntimeSettingsStore.load())
            let persisted = try Data(contentsOf: dir.appendingPathComponent("server-runtime.json"))
            ServerRuntimeSettingsStore.invalidateSnapshot()
            let readReady = AsyncStream<Void>.makeStream()
            let releaseRead = DispatchSemaphore(value: 0)
            let reader = Task.detached {
                ServerRuntimeSettingsStore.snapshot(afterReading: {
                    readReady.continuation.yield(())
                    readReady.continuation.finish()
                    releaseRead.wait()
                })
            }
            defer { releaseRead.signal() }
            for await _ in readReady.stream { break }
            var overridden = original
            overridden.network.port = 3555
            ServerRuntimeSettingsStore.overrideSnapshotInMemory(overridden)
            releaseRead.signal()
            #expect(await reader.value == overridden)
            #expect(ServerRuntimeSettingsStore.snapshot() == overridden)
            #expect(try Data(contentsOf: dir.appendingPathComponent("server-runtime.json")) == persisted)
        }
    }

    @Test @MainActor func failedSaveKeepsTheLastPublishedSnapshot() async throws {
        let dir = try makeTempDirectory()
        try await withOverriddenDirectory(dir) {
            var original = VMLXServerRuntimeSettings()
            original.network.port = 1200
            ServerRuntimeSettingsStore.save(original)
            let expected = ServerRuntimeSettingsStore.snapshot()
            let url = dir.appendingPathComponent("server-runtime.json")
            try FileManager.default.removeItem(at: url)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
            var changed = original
            changed.network.port = 1338
            ServerRuntimeSettingsStore.save(changed)
            #expect(ServerRuntimeSettingsStore.snapshot() == expected)
        }
    }

    @Test @MainActor func saveObserversCanCompleteACrossThreadReadBeforeReturning() async throws {
        let dir = try makeTempDirectory()
        try await withOverriddenDirectory(dir) {
            ServerRuntimeSettingsStore.save(VMLXServerRuntimeSettings())
            var selected = try #require(ServerRuntimeSettingsStore.load())
            let finished = DispatchSemaphore(value: 0)
            let observerReadCompleted = OSAllocatedUnfairLock(initialState: false)
            let token = NotificationCenter.default.addObserver(
                forName: ServerRuntimeSettingsStore.didSaveNotification,
                object: nil,
                queue: nil
            ) { _ in
                DispatchQueue.global().async {
                    _ = ServerRuntimeSettingsStore.load()
                    finished.signal()
                }
                let completed = finished.wait(timeout: .now() + 10) == .success
                observerReadCompleted.withLock { $0 = completed }
            }
            defer { NotificationCenter.default.removeObserver(token) }
            selected.network.port = 1338
            ServerRuntimeSettingsStore.save(selected)
            #expect(observerReadCompleted.withLock { $0 })
        }
    }

    // MARK: - Helpers

    private func makeTempDirectory() throws -> URL {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent(
                "osaurus-runtime-settings-tests-\(UUID().uuidString)",
                isDirectory: true
            )
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func throwawayDefaults() -> UserDefaults {
        let suite = "ai.osaurus.test.runtime.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return defaults
    }

    private func writeSettings(
        _ settings: VMLXServerRuntimeSettings,
        to dir: URL
    ) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(settings)
            .write(to: dir.appendingPathComponent("server-runtime.json"), options: [.atomic])
    }

    @MainActor
    private func withOverriddenDirectory(
        _ dir: URL,
        _ body: @MainActor @Sendable () async throws -> Void
    ) async throws {
        try await ServerConfigStoreTestLock.shared.run {
            let previous = ServerRuntimeSettingsStore.overrideDirectory
            ServerRuntimeSettingsStore.overrideDirectory = dir
            ServerRuntimeSettingsStore.invalidateSnapshot()
            defer {
                ServerRuntimeSettingsStore.overrideDirectory = previous
                ServerRuntimeSettingsStore.invalidateSnapshot()
                try? FileManager.default.removeItem(at: dir)
            }
            try await body()

        }
    }
}
