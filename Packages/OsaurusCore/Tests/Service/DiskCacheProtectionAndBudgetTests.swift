//
//  DiskCacheProtectionAndBudgetTests.swift
//  OsaurusCoreTests
//

import Foundation
import MLXLMCommon
import Testing

@testable import OsaurusCore

@Suite("SSD cache protection & RAM resident budget", .serialized)
struct DiskCacheProtectionAndBudgetTests {

    @Test("Keep Cache in RAM scales with Memory Safety memoryPercent instead of stalling at 512 MB")
    func keepCacheInRAMScalesWithProfileMemoryPercent() {
        let host128GB: UInt64 = 128 * 1_073_741_824
        let host32GB: UInt64 = 32 * 1_073_741_824
        let host64GB: UInt64 = 64 * 1_073_741_824

        // Default pagedKV OFF stays 0 regardless of host size or profile.
        // Mirror ServerRuntimeSettingsStore defaults where prefix.memoryPercent is nil
        // so the Memory Safety profile supplies 10% (strict), 15% (safeAuto/balanced),
        // or 20% (performance).
        var base = VMLXServerRuntimeSettings()
        base.cache.prefix.enabled = true
        base.cache.prefix.memoryLimitMB = nil
        base.cache.prefix.memoryPercent = nil
        base.cache.pagedKV.enabled = false
        base.memorySafety.mode = .safeAuto
        var safeAutoOff = base
        safeAutoOff.cache = base.resolvedMemorySafetyPlan().cache
        #expect(
            ModelRuntime.keepCacheInRAMResidentByteBudget(
                for: safeAutoOff,
                explicitMemoryLimitMB: base.cache.prefix.memoryLimitMB,
                physicalMemoryBytes: host128GB
            ) == 0
        )

        // Default safeAuto + Keep Cache in RAM ON: profile fills memoryLimitMB=128
        // and memoryPercent=15. With no explicit user MB limit, budget must follow 15%.
        var ramOn = ModelRuntime.effectiveCacheSettings(inheriting: base, keepCacheInRAM: true)
        ramOn.cache = ramOn.resolvedMemorySafetyPlan().cache
        #expect(ramOn.cache.prefix.memoryLimitMB == 128)
        #expect(ramOn.cache.prefix.memoryPercent == 15)
        let safeAuto128 = ModelRuntime.keepCacheInRAMResidentByteBudget(
            for: ramOn,
            explicitMemoryLimitMB: nil,
            physicalMemoryBytes: host128GB,
            diskCapBytes: 400 * 1_073_741_824
        )
        #expect(safeAuto128 == Int(Double(host128GB) * 0.15))

        // Strict (10% of 32 GB) and Performance (20% of 64 GB) scale cleanly.
        var strict = ModelRuntime.effectiveCacheSettings(inheriting: base, keepCacheInRAM: true)
        strict.memorySafety.mode = .strict
        strict.cache = strict.resolvedMemorySafetyPlan().cache
        let strict32 = ModelRuntime.keepCacheInRAMResidentByteBudget(
            for: strict,
            explicitMemoryLimitMB: nil,
            physicalMemoryBytes: host32GB,
            diskCapBytes: 100 * 1_073_741_824
        )
        #expect(strict32 == Int(Double(host32GB) * 0.10))

        var perf = ModelRuntime.effectiveCacheSettings(inheriting: base, keepCacheInRAM: true)
        perf.memorySafety.mode = .performance
        perf.cache = perf.resolvedMemorySafetyPlan().cache
        let perf64 = ModelRuntime.keepCacheInRAMResidentByteBudget(
            for: perf,
            explicitMemoryLimitMB: nil,
            physicalMemoryBytes: host64GB,
            diskCapBytes: 200 * 1_073_741_824
        )
        #expect(perf64 == Int(Double(host64GB) * 0.20))

        // Explicit user memoryLimitMB overrides percentage.
        let explicit = ModelRuntime.keepCacheInRAMResidentByteBudget(
            for: ramOn,
            explicitMemoryLimitMB: 2048,
            physicalMemoryBytes: host128GB,
            diskCapBytes: 400 * 1_073_741_824
        )
        #expect(explicit == 2048 * 1_048_576)

        // Tiny SSD disk cap bounds the resident RAM tier so RAM never exceeds disk.
        let tinyDiskCap = 256 * 1_048_576
        let boundedByDisk = ModelRuntime.keepCacheInRAMResidentByteBudget(
            for: ramOn,
            explicitMemoryLimitMB: nil,
            physicalMemoryBytes: host128GB,
            diskCapBytes: tinyDiskCap
        )
        #expect(boundedByDisk == tinyDiskCap)
    }

    @Test("Context compaction summary requests mark auxiliaryCacheIntent so SSD chain tip is untouched")
    func contextCompactionSetsAuxiliaryCacheIntent() {
        let sid = UUID()
        let local = ContextCompactionService.summaryParameters(
            sessionId: sid,
            requestSource: .chatUI,
            remote: false
        )
        #expect(local.auxiliaryCacheIntent == true)
        #expect(local.sessionId == sid.uuidString)

        let remote = ContextCompactionService.summaryParameters(
            sessionId: sid,
            requestSource: .chatUI,
            remote: true
        )
        #expect(remote.auxiliaryCacheIntent == true)
    }

    @Test("Protected main-chat chains propagate to CacheCoordinator and clear when synced empty")
    @MainActor
    func protectedDiskCacheChainsSyncCleanly() {
        let original = ModelRuntime.protectedDiskCacheChains
        defer { ModelRuntime.setProtectedDiskCacheChains(original) }

        let sessionId = UUID().uuidString
        ChatWindowManager.shared.syncProtectedDiskCacheChains(including: sessionId)
        #expect(ModelRuntime.protectedDiskCacheChains.contains(sessionId))
        #expect(CacheCoordinator.protectedChains.contains(sessionId))

        ChatWindowManager.shared.syncProtectedDiskCacheChains(including: nil)
        #expect(!ModelRuntime.protectedDiskCacheChains.contains(sessionId))
    }
}
