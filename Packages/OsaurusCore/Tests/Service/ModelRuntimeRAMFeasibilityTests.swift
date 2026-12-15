//
//  ModelRuntimeRAMFeasibilityTests.swift
//  Tests for the candidate-load RAM projection backing the chat input's
//  tight-fit disclaimer and send gate.
//

import Foundation
import Testing

@testable import OsaurusCore

@Suite("ModelRuntime RAM feasibility — projection + severity mapping")
struct ModelRuntimeRAMFeasibilityTests {

    private let gb: Int64 = 1024 * 1024 * 1024

    @Test("Host refusal overrides the earlier budget approval in runtime telemetry")
    func hostRefusalIsRecordedWithoutChangingSelectedBudget() {
        let earlier = ModelRuntime.MemorySafetyLoadDecision(modelName: "test-model",
            estimatedWorkingSetBytes: UInt64(4 * gb), resolvedLoadBudgetBytes: UInt64(8 * gb),
            allowed: true, displaySummary: "selected-budget", useMmapSafetensors: false,
            blockingIssues: [], timestamp: .distantPast)
        let refused = earlier.refusingHostCapacity("insufficient host capacity")
        #expect(!refused.allowed)
        #expect(refused.estimatedWorkingSetBytes == earlier.estimatedWorkingSetBytes)
        #expect(refused.resolvedLoadBudgetBytes == earlier.resolvedLoadBudgetBytes)
        #expect(refused.displaySummary == earlier.displaySummary)
        #expect(refused.blockingIssues == ["host.reclaimableMemory: insufficient host capacity"])
        #expect(refused.timestamp > earlier.timestamp)
    }

    @Test("Resident admission cannot borrow anonymous memory as reclaim slack")
    func materializedLoadRequiresWorkingSetAndHostReserve() {
        let required = ModelRuntime.materializedLoadRequiredAvailableBytes(
            loadFootprintBytes: 96 * gb, kvHeadroomBytes: 2 * gb,
            estimatedWorkingSetBytes: UInt64(103 * gb), inflightOtherBytes: 0,
            physicalBytes: 128 * gb)
        #expect(required == 106 * gb)
        // The old 10%-of-physical credit admitted this shortfall.
        #expect(!ModelRuntime.materializedLoadFits(requiredBytes: required, availableBytes: 105 * gb))
        #expect(ModelRuntime.materializedLoadFits(requiredBytes: required, availableBytes: 106 * gb))
        #expect(!ModelRuntime.materializedLoadFits(requiredBytes: required, availableBytes: 0))
        #expect(!ModelRuntime.materializedLoadFits(requiredBytes: nil, availableBytes: 128 * gb))
    }

    @Test("Resident admission reserves KV and competing cold loads on smaller hosts")
    func materializedLoadCountsKVAndInflightWithoutDoubleCountingResidents() {
        let required = ModelRuntime.materializedLoadRequiredAvailableBytes(
            loadFootprintBytes: 4 * gb, kvHeadroomBytes: 2 * gb,
            estimatedWorkingSetBytes: UInt64(5 * gb), inflightOtherBytes: 2 * gb,
            physicalBytes: 16 * gb)
        #expect(required == 11 * gb)
        #expect(!ModelRuntime.materializedLoadFits(requiredBytes: required, availableBytes: 10 * gb))
        #expect(ModelRuntime.materializedLoadFits(requiredBytes: required, availableBytes: 11 * gb))
    }

    @Test("Resident admission fails closed on missing estimates and arithmetic overflow")
    func materializedLoadRejectsInvalidAccounting() {
        #expect(ModelRuntime.materializedLoadRequiredAvailableBytes(
            loadFootprintBytes: 4 * gb, kvHeadroomBytes: gb, estimatedWorkingSetBytes: nil,
            inflightOtherBytes: 0, physicalBytes: 16 * gb) == nil)
        #expect(ModelRuntime.materializedLoadRequiredAvailableBytes(
            loadFootprintBytes: .max, kvHeadroomBytes: gb, estimatedWorkingSetBytes: 1,
            inflightOtherBytes: 0, physicalBytes: 128 * gb) == nil)
        #expect(ModelRuntime.materializedLoadRequiredAvailableBytes(
            loadFootprintBytes: gb, kvHeadroomBytes: 0, estimatedWorkingSetBytes: .max,
            inflightOtherBytes: 0, physicalBytes: 128 * gb) == nil)
    }

    @Test("Resident MiMo admission counts native payloads, auxiliary sidecars, and full KV layers")
    func residentMiMoAdmissionUsesPayloadAndTopology() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let config: [String: Any] = ["model_type": "mimo_v2",
            "attention_projection_layout": "fused_qkv",
            "quantization": ["mode": "affine", "gate": ["mode": "mxfp4"]],
            "num_hidden_layers": 2, "num_key_value_heads": 4,
            "head_dim": 192, "v_head_dim": 128, "swa_num_key_value_heads": 8,
            "swa_head_dim": 192, "swa_v_head_dim": 128,
            "hybrid_layer_pattern": [0, 1], "sliding_window": 128,
            "max_position_embeddings": 1_048_576, "torch_dtype": "bfloat16"]
        try VisionBundleFixture.writeJSON(config, to: directory.appendingPathComponent("config.json"))
        try VisionBundleFixture.writeWeights(["model.layers.0.weight", "model.mtp.weight", "visual.weight"],
            dtype: "U8", shape: [64], payloadBytesPerTensor: 64,
            to: directory.appendingPathComponent("model.safetensors"))
        let audio = directory.appendingPathComponent("audio_tokenizer")
        try FileManager.default.createDirectory(at: audio, withIntermediateDirectories: true)
        try VisionBundleFixture.writeWeights(["encoder.weight"], dtype: "U8", shape: [64],
            payloadBytesPerTensor: 64, to: audio.appendingPathComponent("model.safetensors"))
        #expect(LocalVisionEvidence.residentMiMoPayloadBytes(directory) == 192)
        let mix = ModelRuntime.attentionLayerMix(in: config)
        #expect(mix.declaredPerLayer && mix.fullAttention == 1 && mix.slidingAttention == 1)
        // One full layer at 1M positions: 4 heads * (192K + 128V) * 2 bytes.
        // One sliding layer: 8 heads * 320 * 2 bytes * 128 positions.
        let fullKV: Int64 = 1_048_576 * 4 * 320 * 2
        let slidingKV: Int64 = 128 * 8 * 320 * 2
        let expectedKV = fullKV + slidingKV
        #expect(ModelRuntime.estimatedKVHeadroomBytes(forWeights: 192,
            modelDirectory: directory, kvRetentionCap: nil) == expectedKV + expectedKV / 4)
        let estimate = try #require(ModelRuntime.estimatedMemorySafetyWorkingSetBytes(
            loadFootprintBytes: 100 * gb, physicalMemoryBytes: UInt64(128 * gb),
            modelDirectory: directory))
        #expect(estimate >= UInt64(2 * gb + 192))
        #expect(estimate < UInt64(10 * gb))
        // A truncated sidecar invalidates the specialized estimate; never undercount it.
        try Data([0]).write(to: audio.appendingPathComponent("model.safetensors"))
        #expect(LocalVisionEvidence.residentMiMoPayloadBytes(directory) == nil)
        #expect(ModelRuntime.estimatedMemorySafetyWorkingSetBytes(
            loadFootprintBytes: 100 * gb, physicalMemoryBytes: UInt64(128 * gb),
            modelDirectory: directory) == UInt64(125 * gb))
    }

    @Test("Resolved allocator cap cannot be overwritten by weight-scaled cache limit")
    func resolvedAllocatorCapWins() {
        let mib = 1024 * 1024
        #expect(
            ModelRuntime.effectiveMLXCacheLimit(
                dynamicLimit: 1024 * mib,
                configuredLimits: [128 * mib]
            ) == 128 * mib
        )
        #expect(
            ModelRuntime.effectiveMLXCacheLimit(
                dynamicLimit: 1024 * mib,
                configuredLimits: [nil]
            ) == 1024 * mib
        )
        #expect(
            ModelRuntime.effectiveMLXCacheLimit(
                dynamicLimit: 1024 * mib,
                configuredLimits: [1024 * mib, 128 * mib, nil]
            ) == 128 * mib
        )
        #expect(
            ModelRuntime.effectiveMLXCacheLimit(
                dynamicLimit: 0,
                configuredLimits: [128 * mib]
            ) == 0
        )
    }

    @Test("Resident working sets leave only remaining admission budget for buffer reuse")
    func allocatorReuseFitsAdmissionBudget() {
        let gib: UInt64 = 1 << 30
        // Measured resident multimodal payload plus the existing 2 GiB scratch
        // floor leaves less than 1 GiB, not another 8 GiB for freed buffers.
        let headroom = ModelRuntime.allocatorCacheBudgetHeadroom(
            workingSets: [106_924_363_672 + 2 * gib], budgets: [109_951_162_777])
        #expect(headroom == 879_315_457)
        for activeWindow in [false, true] {
            #expect(ModelRuntime.effectiveGenerationMLXCacheLimit(
                persistentLimit: Int(8 * gib), admittedMemoryLimit: 109_951_162_777,
                modelWeightsBytes: 106_924_363_672, physicalMemoryBytes: 128 * gib,
                requiresAdmittedCeiling: activeWindow, configuredLimits: [nil, headroom]
            ) == headroom)
        }
        // Ordinary smaller models keep their full dynamic reuse pool.
        let small = ModelRuntime.allocatorCacheBudgetHeadroom(
            workingSets: [10 * gib], budgets: [100 * gib])
        #expect(ModelRuntime.effectiveMLXCacheLimit(
            dynamicLimit: Int(8 * gib), configuredLimits: [small]) == Int(8 * gib))
        // Explicit user maxima still win over available capacity.
        #expect(ModelRuntime.effectiveMLXCacheLimit(
            dynamicLimit: Int(8 * gib), configuredLimits: [headroom, 64 << 20]) == 64 << 20)
    }

    @Test("Remaining-budget clamp never starves the admitted scratch floor")
    func allocatorCapKeepsAdmittedScratchFloor() {
        let floor = ModelRuntime.admittedAllocatorScratchFloorBytes
        // A working-set estimate that meets the budget leaves headroom 0; the
        // decode loop still gets the scratch the estimate already admitted.
        #expect(ModelRuntime.allocatorCacheCapFromHeadroom(0) == floor)
        #expect(ModelRuntime.allocatorCacheCapFromHeadroom(879_315_457) == floor)
        #expect(ModelRuntime.allocatorCacheCapFromHeadroom(8 << 30) == 8 << 30)
        #expect(ModelRuntime.allocatorCacheCapFromHeadroom(nil) == nil)
    }

    @Test("Shared allocator accounts for every resident once and handles unbounded plans")
    func allocatorBudgetComposition() {
        #expect(ModelRuntime.allocatorCacheBudgetHeadroom(
            workingSets: [60, 30], budgets: [100, 120]) == 10)
        #expect(ModelRuntime.allocatorCacheBudgetHeadroom(
            workingSets: [60, 30], budgets: [100, nil]) == 10)
        #expect(ModelRuntime.allocatorCacheBudgetHeadroom(
            workingSets: [100], budgets: [100]) == 0)
        #expect(ModelRuntime.allocatorCacheBudgetHeadroom(
            workingSets: [101], budgets: [100]) == 0)
        #expect(ModelRuntime.allocatorCacheBudgetHeadroom(
            workingSets: [.max, 1], budgets: [.max]) == 0)
        #expect(ModelRuntime.allocatorCacheBudgetHeadroom(
            workingSets: [0], budgets: [.max]) == Int.max)
        #expect(ModelRuntime.allocatorCacheBudgetHeadroom(
            workingSets: [60], budgets: [nil]) == nil)
        #expect(ModelRuntime.allocatorCacheBudgetHeadroom(
            workingSets: [60, nil], budgets: [100, 100]) == nil)
    }

    @Test("Admitted allocator ceiling is request-scoped")
    func admittedAllocatorCeilingIsRequestScoped() {
        let mib = 1024 * 1024
        let gib = 1024 * mib
        #expect(
            ModelRuntime.effectiveGenerationMLXCacheLimit(
                persistentLimit: 128 * mib,
                admittedMemoryLimit: 16 * 1024 * mib,
                modelWeightsBytes: Int64(21 * gib),
                physicalMemoryBytes: UInt64(128 * gib),
                requiresAdmittedCeiling: true
            ) == 7 * gib
        )
        #expect(
            ModelRuntime.effectiveGenerationMLXCacheLimit(
                persistentLimit: 128 * mib,
                admittedMemoryLimit: 16 * 1024 * mib,
                modelWeightsBytes: Int64(21 * gib),
                physicalMemoryBytes: UInt64(128 * gib),
                requiresAdmittedCeiling: false
            ) == 128 * mib
        )
    }

    @Test("Active allocator reuse stays proportional across Mac sizes")
    func activeAllocatorReuseStaysProportional() {
        let gib = 1024 * 1024 * 1024

        // A small Mac cannot turn all otherwise-admitted RAM into freed
        // buffers, even for a model whose weight-scaled allowance is larger.
        #expect(
            ModelRuntime.effectiveGenerationMLXCacheLimit(
                persistentLimit: 128 * 1024 * 1024,
                admittedMemoryLimit: 11 * gib,
                modelWeightsBytes: Int64(8 * gib),
                physicalMemoryBytes: UInt64(16 * gib),
                requiresAdmittedCeiling: true
            ) == 2 * gib
        )

        // A very large model on a large Mac is still capped at 16 GiB rather
        // than inheriting the whole 70%-of-RAM admission budget.
        #expect(
            ModelRuntime.effectiveGenerationMLXCacheLimit(
                persistentLimit: 128 * 1024 * 1024,
                admittedMemoryLimit: 96 * gib,
                modelWeightsBytes: Int64(95 * gib),
                physicalMemoryBytes: UInt64(128 * gib),
                requiresAdmittedCeiling: true
            ) == 16 * gib
        )

        // The admission result remains a hard upper bound on constrained
        // machines, including when the persistent allowance is larger.
        #expect(
            ModelRuntime.effectiveGenerationMLXCacheLimit(
                persistentLimit: 4 * gib,
                admittedMemoryLimit: 3 * gib,
                modelWeightsBytes: Int64(21 * gib),
                physicalMemoryBytes: UInt64(128 * gib),
                requiresAdmittedCeiling: true
            ) == 3 * gib
        )
    }

    @Test("Active reuse respects explicit caps across residents without treating defaults as caps")
    func activeAllocatorRespectsExplicitMaximum() {
        let mib = 1024 * 1024
        let gib = 1024 * mib
        let cases: [[Int?]] = [[128 * mib], [nil, 256 * mib, 128 * mib], [0], [-1]]
        for requiresCeiling in [false, true] {
            for caps in cases {
                let expected = max(0, caps.compactMap { $0 }.min()!)
                #expect(
                    ModelRuntime.effectiveGenerationMLXCacheLimit(
                        persistentLimit: gib,
                        admittedMemoryLimit: 16 * gib,
                        modelWeightsBytes: Int64(21 * gib),
                        physicalMemoryBytes: UInt64(128 * gib),
                        requiresAdmittedCeiling: requiresCeiling,
                        configuredLimits: caps
                    ) == expected
                )
            }
        }
        #expect(
            ModelRuntime.effectiveGenerationMLXCacheLimit(
                persistentLimit: 128 * mib,
                admittedMemoryLimit: 16 * gib,
                modelWeightsBytes: Int64(21 * gib),
                physicalMemoryBytes: UInt64(128 * gib),
                requiresAdmittedCeiling: true,
                configuredLimits: [nil]
            ) == 7 * gib
        )
        #expect(
            ModelRuntime.effectiveGenerationMLXCacheLimit(
                persistentLimit: 4 * gib,
                admittedMemoryLimit: 64 * mib,
                modelWeightsBytes: .max,
                physicalMemoryBytes: .max,
                requiresAdmittedCeiling: true,
                configuredLimits: [128 * mib]
            ) == 64 * mib
        )
    }

    @Test("Only decode paths that need large reusable intermediates use the admitted ceiling")
    func admittedAllocatorCeilingIsDecodePathDriven() {
        #expect(
            ModelRuntime.requiresAdmittedMLXAllocatorCeiling(
                isPlainDeepseekV4AffineJANG: false,
                usesNativeMTP: false
            ) == false
        )
        #expect(
            ModelRuntime.requiresAdmittedMLXAllocatorCeiling(
                isPlainDeepseekV4AffineJANG: true,
                usesNativeMTP: false
            )
        )
        #expect(
            ModelRuntime.requiresAdmittedMLXAllocatorCeiling(
                isPlainDeepseekV4AffineJANG: false,
                usesNativeMTP: true
            )
        )
        #expect(
            ModelRuntime.requiresAdmittedMLXAllocatorCeiling(
                isPlainDeepseekV4AffineJANG: false,
                usesNativeMTP: false,
                usesDFlash2: true
            )
        )
    }

    @Test("Memory safety bounds live hybrid companion snapshots")
    func memorySafetyBoundsSSMCompanionSnapshots() {
        #expect(ModelRuntime.ssmCompanionEntryLimit(for: .performance) == 50)
        #expect(ModelRuntime.ssmCompanionEntryLimit(for: .balanced) == 8)
        #expect(ModelRuntime.ssmCompanionEntryLimit(for: .safeAuto) == 2)
        #expect(ModelRuntime.ssmCompanionEntryLimit(for: .strict) == 1)
        #expect(ModelRuntime.ssmCompanionEntryLimit(for: .diagnosticDangerous) == 50)
    }

    /// Builds an assessment through the shared verdict math with synthetic
    /// byte counts. Thresholds come from the same store production uses, so
    /// expectations are computed from the resolved values rather than
    /// hardcoded 0.70/0.90.
    private func assess(
        footprint: Int64,
        kvHeadroom: Int64 = 0,
        resident: Int64 = 0,
        inflightOther: Int64 = 0,
        physical: Int64,
        available: Int64
    ) -> ModelRuntime.RAMFeasibility {
        ModelRuntime.buildRAMFeasibility(
            modelName: "test-model",
            incomingWeightsBytes: footprint,
            incomingLoadFootprintBytes: footprint,
            resident: resident,
            inflightOther: inflightOther,
            kvHeadroom: kvHeadroom,
            physical: physical,
            available: available,
            automaticMemoryLimitsDisabled: false
        )
    }

    // MARK: - Shared builder: verdict boundaries

    @Test("Comfortable fit is ok with severity none")
    func comfortableFitIsOK() {
        let physical = 100 * gb
        let thresholds = ServerRuntimeSettingsStore.modelLoadRAMThresholds()
        let softLimit = Int64(Double(physical) * thresholds.soft)

        // Half the soft limit projected, plenty of free pages.
        let f = assess(
            footprint: softLimit / 2,
            physical: physical,
            available: physical
        )

        #expect(f.verdict == .ok)
        #expect(f.loadPressureSeverity == .none)
        #expect(f.softLimitBytes == softLimit)
        #expect(f.hardLimitBytes == Int64(Double(physical) * thresholds.hard))
        #expect(f.projectedBytes == softLimit / 2)
        #expect(f.requiredAvailableBytes == softLimit / 2)
    }

    @Test("Crossing the soft threshold is tight / warn")
    func softThresholdCrossingWarns() {
        let physical = 100 * gb
        let thresholds = ServerRuntimeSettingsStore.modelLoadRAMThresholds()
        let softLimit = Int64(Double(physical) * thresholds.soft)
        let hardLimit = Int64(Double(physical) * thresholds.hard)

        // The soft threshold (0.80 of RAM) sits *above* the GPU working-set
        // budget (0.75 of RAM on machines over 36 GB), so a single model sized
        // at the soft limit is already past what Metal will keep resident.
        // `verdict` keys off physical memory and stays `.ok`; the UI severity
        // keys off the budget and warns.
        let atLimit = assess(footprint: softLimit, physical: physical, available: physical)
        #expect(atLimit.verdict == .ok)
        #expect(atLimit.exceedsGPUBudget)
        #expect(atLimit.loadPressureSeverity == .warn)

        // Well inside the GPU budget: neither signal fires.
        let comfortable = assess(footprint: softLimit / 2, physical: physical, available: physical)
        #expect(comfortable.verdict == .ok)
        #expect(!comfortable.exceedsGPUBudget)
        #expect(comfortable.loadPressureSeverity == .none)

        let justOver = assess(footprint: softLimit + 1, physical: physical, available: physical)
        #expect(justOver.verdict == .tight)
        #expect(justOver.loadPressureSeverity == .warn)
        #expect(justOver.projectedBytes <= hardLimit)
    }

    @Test("Crossing the hard ceiling blocks send")
    func hardCeilingCrossingBlocks() {
        let physical = 100 * gb
        let thresholds = ServerRuntimeSettingsStore.modelLoadRAMThresholds()
        let hardLimit = Int64(Double(physical) * thresholds.hard)

        let atLimit = assess(footprint: hardLimit, physical: physical, available: physical)
        #expect(atLimit.loadPressureSeverity == .warn)

        let justOver = assess(footprint: hardLimit + 1, physical: physical, available: physical)
        #expect(justOver.verdict == .tight)
        #expect(justOver.loadPressureSeverity == .block)
    }

    @Test("Low free pages alone stays advisory and shows no banner")
    func lowAvailableIsAdvisoryOnly() {
        let physical = 100 * gb
        let thresholds = ServerRuntimeSettingsStore.modelLoadRAMThresholds()
        let softLimit = Int64(Double(physical) * thresholds.soft)

        // Projection is comfortably inside both the soft limit and the GPU
        // budget, but immediately free pages are short. `verdict` records the
        // pressure for health/logs and the load is never blocked — but the
        // chat banner must stay silent: on macOS free pages are almost always
        // scarce (the compressor and file cache return memory on demand), and
        // warning here popped a disclaimer on every launch for models that fit
        // with room to spare.
        let f = assess(
            footprint: softLimit / 2,
            physical: physical,
            available: softLimit / 4
        )

        #expect(f.verdict == .tight)
        #expect(!f.exceedsGPUBudget)
        #expect(f.loadPressureSeverity == .none)
    }

    @Test("Shortfall within the on-demand reclaim slack stays ok")
    func shortfallWithinReclaimSlackStaysOK() {
        let physical = 100 * gb

        // Required exceeds the instantaneous free pages, but by less than
        // the 10%-of-physical slack macOS can reclaim on demand — no banner.
        let f = assess(
            footprint: 25 * gb,
            physical: physical,
            available: 20 * gb
        )

        #expect(f.verdict == .ok)
        #expect(f.loadPressureSeverity == .none)
    }

    @Test("Model larger than physical memory blocks regardless of thresholds")
    func modelLargerThanPhysicalBlocks() {
        let physical = 16 * gb
        let f = assess(
            footprint: 32 * gb,
            kvHeadroom: 2 * gb,
            physical: physical,
            available: physical
        )

        #expect(f.requiredAvailableBytes > f.physicalMemoryBytes)
        #expect(f.loadPressureSeverity == .block)
    }

    @Test("Resident and in-flight bytes count toward the projection")
    func residentAndInflightBytesCountTowardProjection() {
        let physical = 100 * gb
        let thresholds = ServerRuntimeSettingsStore.modelLoadRAMThresholds()
        let softLimit = Int64(Double(physical) * thresholds.soft)

        // Footprint alone fits; resident + in-flight pushes past soft.
        let footprint = softLimit / 2
        let f = assess(
            footprint: footprint,
            resident: softLimit / 2,
            inflightOther: 2,
            physical: physical,
            available: physical
        )

        #expect(f.projectedBytes == footprint + softLimit / 2 + 2)
        #expect(f.verdict == .tight)
        #expect(f.loadPressureSeverity == .warn)
    }

    // MARK: - Severity mapping is pure on the snapshot

    @Test("Severity mapping derives from bytes, not the stored verdict")
    func severityMappingUsesBytes() {
        // A snapshot hand-built with verdict .ok but bytes past the hard
        // limit must still block: the UI gate keys off the byte math so a
        // stale/incoherent verdict can't unblock sending.
        let f = ModelRuntime.RAMFeasibility(
            modelName: "m",
            verdict: .ok,
            incomingWeightsBytes: 95 * gb,
            incomingLoadFootprintBytes: 95 * gb,
            residentWeightsBytes: 0,
            kvHeadroomBytes: 0,
            projectedBytes: 95 * gb,
            physicalMemoryBytes: 100 * gb,
            availableMemoryBytes: 100 * gb,
            requiredAvailableBytes: 95 * gb,
            softLimitBytes: 70 * gb,
            hardLimitBytes: 90 * gb,
            automaticMemoryLimitsDisabled: false,
            // Isolate the byte math: no budget, so `exceedsGPUBudget` is false.
            gpuBudgetBytes: 0,
            timestamp: Date()
        )
        #expect(f.loadPressureSeverity == .block)

        // A `.tight` verdict driven only by scarce free pages must stay quiet.
        // macOS hands memory back from the compressor and file cache on
        // demand, so a small model on a busy Mac is not worth a banner.
        let lowAvailableOnly = ModelRuntime.RAMFeasibility(
            modelName: "m",
            verdict: .tight,
            incomingWeightsBytes: 10 * gb,
            incomingLoadFootprintBytes: 10 * gb,
            residentWeightsBytes: 0,
            kvHeadroomBytes: 0,
            projectedBytes: 10 * gb,
            physicalMemoryBytes: 100 * gb,
            availableMemoryBytes: 1 * gb,
            requiredAvailableBytes: 10 * gb,
            softLimitBytes: 70 * gb,
            hardLimitBytes: 90 * gb,
            automaticMemoryLimitsDisabled: false,
            gpuBudgetBytes: 75 * gb,
            timestamp: Date()
        )
        #expect(lowAvailableOnly.loadPressureSeverity == .none)
    }

    @Test("No Automatic Limits downgrades the send block to visible guidance")
    func noAutomaticLimitsDoesNotBlockSend() {
        let f = ModelRuntime.buildRAMFeasibility(
            modelName: "dangerous-test-model",
            incomingWeightsBytes: 110 * gb,
            incomingLoadFootprintBytes: 110 * gb,
            resident: 0,
            inflightOther: 0,
            kvHeadroom: 0,
            physical: 100 * gb,
            available: 20 * gb,
            automaticMemoryLimitsDisabled: true
        )

        #expect(f.automaticMemoryLimitsDisabled)
        #expect(f.loadPressureSeverity == .warn)
    }

    // MARK: - GPU working-set budget

    /// Reported against 0.21.10: an M1 Max with 64 GB running Qwen3.6-35B-A3B
    /// MXFP4 (~25.8 GB to load) got the RAM popup on every launch. The model
    /// uses barely half the GPU budget and is nowhere near the soft limit —
    /// only `lowAvailable` fired, because macOS keeps free pages scarce by
    /// design. Nothing here should warn.
    @Test("A comfortably-fitting model never warns just because free pages are scarce")
    func comfortableModelOnBusyMacStaysQuiet() {
        let physical = 64 * gb
        let weights = Int64(18.8 * Double(gb))
        let required = Int64(25.8 * Double(gb))
        let f = ModelRuntime.buildRAMFeasibility(
            modelName: "qwen3.6-35b-a3b-mxfp4-mtp",
            incomingWeightsBytes: weights,
            incomingLoadFootprintBytes: weights,
            resident: 0,
            inflightOther: 0,
            kvHeadroom: required - weights,
            physical: physical,
            // 77% "used" — an ordinary idle macOS desktop.
            available: Int64(0.23 * Double(physical)),
            automaticMemoryLimitsDisabled: false
        )
        #expect(f.requiredAvailableBytes == required)
        #expect(!f.exceedsGPUBudget)
        #expect(f.loadPressureSeverity == .none)
    }

    /// The Reddit report: a 35B MXFP8 bundle (~42.7 GB) on a 48 GB Mac. Free
    /// RAM looks ample and every physical-memory threshold is satisfied, but
    /// the weights don't fit the 36 GB GPU working set, so macOS pages them
    /// and decode collapses to about a character every ten seconds.
    @Test("A working set past the GPU budget warns even with RAM to spare")
    func exceedingGPUBudgetWarnsOnIdleMac() {
        let physical = 48 * gb
        let required = Int64(42.7 * Double(gb))
        let f = ModelRuntime.buildRAMFeasibility(
            modelName: "ornith-1.0-35b-mxfp8",
            incomingWeightsBytes: required,
            incomingLoadFootprintBytes: required,
            resident: 0,
            inflightOther: 0,
            kvHeadroom: 0,
            physical: physical,
            available: physical,
            automaticMemoryLimitsDisabled: false
        )
        #expect(f.exceedsGPUBudget)
        #expect(f.loadPressureSeverity == .warn)
    }

    /// Hy3-JANG_2K live case: 94.4 GB materialized footprint plus a ~34 GB
    /// worst-case KV headroom on a 128 GB Mac. The pack loads and decodes
    /// normally (phys_footprint ~96 GB, ~10 tok/s), but charging the full KV
    /// allowance against the hard ceiling disabled the send button with
    /// "needs ~128.3 GB". KV grows lazily under its own runtime cap — the
    /// block judgment uses the resident working set, not weights + max-KV.
    @Test("Worst-case KV headroom does not block a pack whose weights fit")
    func kvHeadroomDoesNotBlockFittingWeights() {
        let physical = 128 * gb
        let f = assess(
            footprint: Int64(94.4 * Double(gb)),
            kvHeadroom: 34 * gb,
            physical: physical,
            available: 100 * gb
        )
        #expect(f.loadPressureSeverity != .block)
    }

    @Test("A 48 GB Mac budgets 36 GB to the GPU")
    func gpuBudgetForFortyEightGigMac() {
        #expect(ModelRuntime.gpuBudgetBytes(physicalMemoryBytes: 48 * gb) == 36 * gb)
    }

    @Test("Strict admission estimate includes picker-equivalent runtime headroom")
    func strictAdmissionEstimateIncludesHeadroom() throws {
        let footprint = Int64(12.48 * Double(gb))
        let estimated = try #require(
            ModelRuntime.estimatedMemorySafetyWorkingSetBytes(
                loadFootprintBytes: footprint,
                physicalMemoryBytes: UInt64(128 * gb)
            )
        )

        #expect(Double(estimated) / Double(gb) > 15.59)
        #expect(Double(estimated) / Double(gb) < 15.61)
        #expect(
            ModelRuntime.estimatedMemorySafetyWorkingSetBytes(
                loadFootprintBytes: 0,
                physicalMemoryBytes: UInt64(128 * gb)
            ) == nil
        )
    }

    @Test("Admission error does not advertise an unproven cache codec")
    func admissionErrorUsesArchitectureNeutralAdvice() {
        let message = ModelRuntime.memorySafetyRequestEstimateMessage(
            estimatedWorkingSetBytes: 16_700_329_790,
            resolvedLoadBudgetBytes: 13_743_895_347
        )

        #expect(message.contains("~15.6 GB"))
        #expect(message.contains("~12.8 GB"))
        #expect(!message.localizedCaseInsensitiveContains("TurboQuant"))
        #expect(!message.localizedCaseInsensitiveContains("cache codec"))
    }

    // MARK: - projectedLoadFeasibility guards

    @Test("Unknown and empty model names project to nil")
    func unknownModelProjectsToNil() async {
        let missing = await ModelRuntime.shared.projectedLoadFeasibility(
            for: "osaurus-test-nonexistent-\(UUID().uuidString)"
        )
        #expect(missing == nil)

        let empty = await ModelRuntime.shared.projectedLoadFeasibility(for: "   ")
        #expect(empty == nil)
    }

    // MARK: - Projection suppression (resident / in-flight aliasing)

    @Test("Resident model suppresses the projection regardless of casing")
    func residentModelSuppressesProjection() {
        // The runtime caches under the canonical lowercased repo name; the
        // chat picker resolves a full catalog id down to the same canonical
        // form. Both must hit the resident check.
        #expect(
            ModelRuntime.isProjectionSuppressed(
                canonicalName: "qwen3.6-35b-a3b-mxfp4-mtp",
                residentNames: ["qwen3.6-35b-a3b-mxfp4-mtp"],
                inflightNames: []
            )
        )
        // Defensive: a cache key that kept original casing still matches.
        #expect(
            ModelRuntime.isProjectionSuppressed(
                canonicalName: "qwen3.6-35b-a3b-mxfp4-mtp",
                residentNames: ["Qwen3.6-35B-A3B-MXFP4-MTP"],
                inflightNames: []
            )
        )
    }

    @Test("In-flight load of the same model suppresses the projection")
    func inflightLoadSuppressesProjection() {
        #expect(
            ModelRuntime.isProjectionSuppressed(
                canonicalName: "qwen3.6-35b-a3b-mxfp4-mtp",
                residentNames: [],
                inflightNames: ["qwen3.6-35b-a3b-mxfp4-mtp"]
            )
        )
    }

    @Test("Other resident or in-flight models do not suppress the projection")
    func otherModelsDoNotSuppressProjection() {
        #expect(
            !ModelRuntime.isProjectionSuppressed(
                canonicalName: "qwen3.6-35b-a3b-mxfp4-mtp",
                residentNames: ["gemma-4-12b-qat"],
                inflightNames: ["llama-4-8b-4bit"]
            )
        )
        #expect(
            !ModelRuntime.isProjectionSuppressed(
                canonicalName: "qwen3.6-35b-a3b-mxfp4-mtp",
                residentNames: [],
                inflightNames: []
            )
        )
    }

    @Test("Only a user-typed allocator override clamps the session holder")
    func profileDefaultAllocatorCapDoesNotClamp() {
        // Profile defaults (Safe Auto / Strict resolve to 128 MiB) must reach
        // the holder as nil so the weight-scaled dynamic limit governs.
        #expect(
            ModelRuntime.explicitAllocatorCacheLimitBytes(
                customAllocatorCacheBytes: nil
            ) == nil
        )
        // An explicit user value still clamps.
        #expect(
            ModelRuntime.explicitAllocatorCacheLimitBytes(
                customAllocatorCacheBytes: 256 << 20
            ) == 256 << 20
        )
        // Values beyond Int.max saturate instead of trapping.
        #expect(
            ModelRuntime.explicitAllocatorCacheLimitBytes(
                customAllocatorCacheBytes: UInt64.max
            ) == Int.max
        )
    }
}
