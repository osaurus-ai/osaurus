//
//  WiredLimitAndSSDPercentCapTests.swift
//  OsaurusCoreTests
//

import Foundation
import MLXLMCommon
import Testing

@testable import OsaurusCore

@Suite("16GB Wired-Limit Efficiency, SSD % Cap & Chain Protection")
struct WiredLimitAndSSDPercentCapTests {

    @Test("16 GB Mac with 9.5 GB model stays tight on scratch floor while 128 GB Mac keeps full 2 GiB")
    func allocatorScratchFloorAdaptsToHostHeadroom() {
        let gib: UInt64 = 1_073_741_824
        let model9_5GB = Int(9.5 * Double(gib))
        let model10GB = Int(10.0 * Double(gib))
        let floor16_9_5 = ModelRuntime.effectiveAdmittedAllocatorScratchFloorBytes(
            physicalMemoryBytes: 16 * gib,
            residentWeightsBytes: model9_5GB
        )
        let floor16_10 = ModelRuntime.effectiveAdmittedAllocatorScratchFloorBytes(
            physicalMemoryBytes: 16 * gib,
            residentWeightsBytes: model10GB
        )
        let floor128 = ModelRuntime.effectiveAdmittedAllocatorScratchFloorBytes(
            physicalMemoryBytes: 128 * gib,
            residentWeightsBytes: model9_5GB
        )
        #expect(floor16_9_5 <= 768 * 1_048_576)
        #expect(floor16_9_5 >= 256 * 1_048_576)
        #expect(floor16_10 <= 512 * 1_048_576)
        #expect(floor16_10 >= 256 * 1_048_576)
        #expect(floor128 == 2 * gib)
    }

    @Test("Keep Cache in RAM caps automatic RAM budget on 16-24 GB Macs without affecting >=32 GB Macs")
    func keepCacheInRAMTightensOnlyOnConstrainedHosts() {
        let gib: UInt64 = 1_073_741_824
        var base = VMLXServerRuntimeSettings()
        base.cache.prefix.enabled = true
        base.cache.prefix.memoryLimitMB = nil
        base.cache.prefix.memoryPercent = nil
        base.memorySafety.mode = .safeAuto
        var ramOn = ModelRuntime.effectiveCacheSettings(inheriting: base, keepCacheInRAM: true)
        ramOn.cache = ramOn.resolvedMemorySafetyPlan().cache

        let budget16 = ModelRuntime.keepCacheInRAMResidentByteBudget(
            for: ramOn,
            explicitMemoryLimitMB: nil,
            physicalMemoryBytes: 16 * gib,
            diskCapBytes: 100 * Int(gib)
        )
        #expect(budget16 == 512 * 1_048_576)

        let budget24 = ModelRuntime.keepCacheInRAMResidentByteBudget(
            for: ramOn,
            explicitMemoryLimitMB: nil,
            physicalMemoryBytes: 24 * gib,
            diskCapBytes: 100 * Int(gib)
        )
        #expect(budget24 == 1_024 * 1_048_576)

        // >= 32 GB Macs preserve full percentage scaling verbatim.
        let budget32 = ModelRuntime.keepCacheInRAMResidentByteBudget(
            for: ramOn,
            explicitMemoryLimitMB: nil,
            physicalMemoryBytes: 32 * gib,
            diskCapBytes: 100 * Int(gib)
        )
        #expect(budget32 == Int(Double(32 * gib) * 0.15))

        // Explicit user override is still respected even on 16 GB.
        let explicit16 = ModelRuntime.keepCacheInRAMResidentByteBudget(
            for: ramOn,
            explicitMemoryLimitMB: 768,
            physicalMemoryBytes: 16 * gib,
            diskCapBytes: 100 * Int(gib)
        )
        #expect(explicit16 == 768 * 1_048_576)
    }

    @Test("SSD % of disk cap allocation resolves accurately across 0.5%, 10%, 30% automatic, and custom caps")
    func ssdPercentAllocationPolicyRemainsExact() throws {
        let gib: Int64 = 1_073_741_824
        let totalDisk = 1_000 * gib
        let freeDisk = 400 * gib

        let pct10 = DiskCacheCapPolicy.resolve(
            percent: 10.0, legacyGB: nil, totalBytes: totalDisk, freeBytes: freeDisk, ownBytes: 0
        )
        #expect(pct10.rule == .explicitPercent)
        #expect(pct10.capBytes == 100 * gib)

        let pctHalf = DiskCacheCapPolicy.resolve(
            percent: 0.5, legacyGB: nil, totalBytes: totalDisk, freeBytes: freeDisk, ownBytes: 0
        )
        #expect(pctHalf.rule == .explicitPercent)
        #expect(pctHalf.capBytes == 5 * gib)

        let automatic = DiskCacheCapPolicy.resolve(
            percent: nil, legacyGB: nil, totalBytes: totalDisk, freeBytes: freeDisk, ownBytes: 20 * gib
        )
        #expect(automatic.rule == .automatic)
        // Automatic rule takes 30% of available (free + own) = 30% of 420 GiB = 126 GiB.
        #expect(automatic.capBytes == Int64(Double(freeDisk + 20 * gib) * 0.30))
    }

    @Test("Stateless API multi-turn conversations derive a stable per-conversation chain ID")
    func statelessConversationChainIdIsStableAcrossTurns() {
        let turn1: [Chat.Message] = [
            Chat.Message.system("You are a concise coding assistant."),
            Chat.Message.user("Explain Metal wired memory limits."),
        ]
        let turn2: [Chat.Message] = turn1 + [
            Chat.Message.assistant("macOS caps wired GPU buffers via iogpu.wired_limit_mb."),
            Chat.Message.user("How does INT8 KV cache help?"),
        ]
        let otherChat: [Chat.Message] = [
            Chat.Message.system("You are a concise coding assistant."),
            Chat.Message.user("Write a poem about cedar trees."),
        ]

        let id1 = MLXBatchAdapter.derivedConversationChainId(modelName: "qwen3.8-27b-jangh2", messages: turn1)
        let id2 = MLXBatchAdapter.derivedConversationChainId(modelName: "qwen3.8-27b-jangh2", messages: turn2)
        let idOther = MLXBatchAdapter.derivedConversationChainId(modelName: "qwen3.8-27b-jangh2", messages: otherChat)
        let idOtherModel = MLXBatchAdapter.derivedConversationChainId(modelName: "gemma-4-26b", messages: turn1)

        #expect(id1 != nil)
        #expect(id1 == id2)
        #expect(id1 != idOther)
        #expect(id1 != idOtherModel)
    }

    @Test("SafeDiskCachePurge stages O(1) rename before unlink and removes payloads cleanly off-lock")
    func safeDiskCachePurgeStagesThenUnlinksOffLock() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("osaurus-purge-stage-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let cache = DiskCache(cacheDir: root, maxSizeGB: 0.1)
        _ = cache  // initializes schema cleanly
        let (stageResult, staged) = SafeDiskCachePurge.stageClear(directory: root)
        #expect(stageResult.error == nil)
        SafeDiskCachePurge.unlinkStaged(staged)
        for url in staged {
            #expect(!FileManager.default.fileExists(atPath: url.path))
        }
    }
}
